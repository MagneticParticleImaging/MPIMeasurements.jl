export VirtualScannerController

"`errorId` of a `VirtualScannerController` after the deadline of a trigger window expired."
const ERROR_ACQUISITION_TIMEOUT = 1

"""
    VirtualScannerController(; highPowerOnAtStartup = true, timeoutMargin = 10.0)

Controller that switches the devices of the scanner itself: the AC power of the surveillance
unit and the configured amplifiers in `arm` and `disarm`, the software trigger of the DAQ in
`startAcquisition` and `finishAcquisition`. It allows the transitions of the state machine of a
scanner and refuses all others with a `ScannerCommandError`.

Leaving `ScannerState.ACQUIRING` switches the trigger off. Except for a regular `finishAcquisition`, the
running sequence is ramped down before (`rampDown`; if that fails, the error is logged and the
trigger is switched off without ramp). A trigger window that has not finished when its deadline
expires (window duration plus `timeoutMargin` in s, see `acquisitionTimeout`) is stopped like
a `disarm` to `ScannerState.SYSTEM_ON`, with `errorId` $ERROR_ACQUISITION_TIMEOUT.

`startup` goes through `ScannerState.BOOTING` to `ScannerState.STANDBY` and, with `highPowerOnAtStartup`, on to
`ScannerState.SYSTEM_ON`. A DAQ is restarted (`resetDAQ`) by the surveillance unit among its dependencies, if
that unit can restart it. Without a scanner (before `attachScanner!`) or without the devices, the
transitions only change the state.
"""
mutable struct VirtualScannerController <: ScannerController
  @atomic status::ScannerStatus
  config::Union{MeasurementConfig, Nothing}
  # The software trigger may be on: set before switching it on, cleared once it is off
  triggerOn::Bool
  # Deadline of the running trigger window
  deadline::Union{Timer, Nothing}
  const highPowerOnAtStartup::Bool
  const timeoutMargin::Float64
  # Held by every transition, also during slow device commands; `state` reads without it
  const lock::ReentrantLock
  const stateChannel::Channel{ScannerStatus}
  const window::TriggerWindow
  scanner::Union{MPIScanner, Nothing}

  function VirtualScannerController(; highPowerOnAtStartup::Bool = true, timeoutMargin::Real = 10.0)
    return new(ScannerStatus(ScannerState.UNKNOWN, 0, 0), nothing, false, nothing, highPowerOnAtStartup, timeoutMargin,
      ReentrantLock(), Channel{ScannerStatus}(STATE_CHANNEL_SIZE), TriggerWindow(), nothing)
  end
end

function VirtualScannerController(params::Dict{String, Any})
  known = ("highPowerOnAtStartup", "timeoutMargin")
  unknown = setdiff(keys(params), known)
  isempty(unknown) || throw(ScannerConfigurationError(
    "The section `[Controller]` of the VirtualScannerController has the unknown parameters $(join(sort(collect(unknown)), ", ")); known are $(join(known, ", "))."))
  return VirtualScannerController(; (Symbol(key) => value for (key, value) in params)...)
end

status(c::VirtualScannerController) = @atomic c.status
stateChannel(c::VirtualScannerController) = c.stateChannel
activeConfig(c::VirtualScannerController) = c.config
isConfigured(c::VirtualScannerController) = !isnothing(c.config)
timeoutMargin(c::VirtualScannerController) = c.timeoutMargin * u"s"
expectedTriggerSource(::VirtualScannerController) = :internal

function resetDAQ(::VirtualScannerController, daq::Device)
  hasDependency(daq, SurveillanceUnit) || return false
  su = dependency(daq, SurveillanceUnit)
  hasResetDAQ(su) || return false
  resetDAQ(su)
  return true
end

function Base.close(c::VirtualScannerController)
  lock(c.lock) do
    isnothing(c.deadline) || close(c.deadline)
    c.deadline = nothing
  end
  close(c.stateChannel)
  return nothing
end

# Changes the state and publishes it; keeps the `errorId` unless a `reason` is given
function setState!(c::VirtualScannerController, s::ScannerState.T; reason::Int = errorId(c))
  next = ScannerStatus(s, stateSeq(c) + 1, reason)
  @atomic c.status = next
  publishStatus!(c.stateChannel, next)
  return nothing
end

function requireState(c::VirtualScannerController, command::Symbol, allowed)
  s = state(c)
  s in allowed || throw(ScannerCommandError(command, 1, s, "Allowed in $(join(allowed, ", "))."))
  return nothing
end

function startup(c::VirtualScannerController)
  lock(c.lock) do
    state(c) in (ScannerState.UNKNOWN, ScannerState.CONTROL_ONLY, ScannerState.BOOTING) || return
    setState!(c, ScannerState.BOOTING)
    setState!(c, ScannerState.STANDBY)
    c.highPowerOnAtStartup && setState!(c, ScannerState.SYSTEM_ON)
  end
  return nothing
end

function highPowerOn(c::VirtualScannerController)
  lock(c.lock) do
    requireState(c, :highPowerOn, (ScannerState.STANDBY,))
    setState!(c, ScannerState.SYSTEM_ON)
  end
  return nothing
end

function highPowerOff(c::VirtualScannerController)
  lock(c.lock) do
    requireState(c, :highPowerOff, (ScannerState.SYSTEM_ON, ScannerState.PREPARED, ScannerState.READY, ScannerState.ACQUIRING))
    try
      disarm(c)
    finally
      c.config = nothing
      setState!(c, ScannerState.STANDBY)
    end
  end
  return nothing
end

function prepare(c::VirtualScannerController)
  lock(c.lock) do
    requireState(c, :prepare, (ScannerState.SYSTEM_ON,))
    isConfigured(c) || throw(ScannerCommandError(:prepare, 9, state(c), "The measurement is not configured."))
    setState!(c, ScannerState.PREPARED)
  end
  return nothing
end

function unprepare(c::VirtualScannerController)
  lock(c.lock) do
    requireState(c, :unprepare, (ScannerState.PREPARED,))
    setState!(c, ScannerState.SYSTEM_ON)
  end
  return nothing
end

function acknowledgeFault(c::VirtualScannerController)
  lock(c.lock) do
    requireState(c, :acknowledgeFault, (ScannerState.FAULT,))
    setState!(c, ScannerState.STANDBY)
  end
  return nothing
end

function _configure(c::VirtualScannerController, cfg::MeasurementConfig)
  lock(c.lock) do
    requireState(c, :configure, (ScannerState.SYSTEM_ON,))
    c.config = cfg
  end
  return nothing
end

function configuredAmplifiers(c::VirtualScannerController)
  (isnothing(scanner(c)) || isnothing(c.config)) && return Amplifier[]
  return Amplifier[getDevice(scanner(c), id) for id in amplifierIDs(c.config)]
end

surveillanceUnit(c::VirtualScannerController) = isnothing(scanner(c)) ? nothing : getSurveillanceUnit(scanner(c))

# Switches off every amplifier and then the AC power, also when one of them fails; returns the errors
function switchOffDevices(su, amps::Vector{<:Amplifier})
  errors = Exception[]
  for amp in amps
    try
      turnOff(amp)
    catch e
      push!(errors, e)
    end
  end
  try
    isnothing(su) || disableACPower(su)
  catch e
    push!(errors, e)
  end
  return errors
end

# Switches the trigger off, with `ramp` after ramping down the running sequence, and stops the
# deadline; returns the errors. A failed ramp-down is only logged.
function triggerOff!(c::VirtualScannerController; ramp::Bool)
  isnothing(c.deadline) || close(c.deadline)
  c.deadline = nothing
  daq = getDAQ(c)
  errors = Exception[]
  (isnothing(daq) || !c.triggerOn) && return errors
  if ramp
    try
      rampDown(daq)
    catch e
      @error "Could not ramp down the sequence; the trigger is switched off without ramp" exception = (e, catch_backtrace())
    end
  end
  try
    softwareTrigger!(daq, false)
    c.triggerOn = false
  catch e
    push!(errors, e)
  end
  return errors
end

# Ends a running trigger window with a ramp, switches off the devices and changes to `target`
# with the `errorId` `reason`; throws the first error afterwards
function shutdown!(c::VirtualScannerController, target::ScannerState.T; reason::Int = errorId(c))
  errors = triggerOff!(c; ramp = state(c) == ScannerState.ACQUIRING)
  append!(errors, switchOffDevices(surveillanceUnit(c), configuredAmplifiers(c)))
  setState!(c, target; reason)
  throwFirst(errors, "Could not switch off a device of the scanner")
end

function _arm(c::VirtualScannerController)
  lock(c.lock) do
    requireState(c, :arm, (ScannerState.SYSTEM_ON, ScannerState.PREPARED))
    isConfigured(c) || throw(ScannerCommandError(:arm, 9, state(c), "The measurement is not configured."))
    su = surveillanceUnit(c)
    amps = configuredAmplifiers(c)
    try
      isnothing(su) || enableACPower(su)
      turnOn(amps)
    catch
      for e in switchOffDevices(su, amps)
        @error "Could not switch off a device after a failed `arm`" exception = e
      end
      rethrow()
    end
    setState!(c, ScannerState.READY; reason = 0)
  end
  return nothing
end

function _disarm(c::VirtualScannerController; target::ScannerState.T = ScannerState.SYSTEM_ON)
  lock(c.lock) do
    state(c) in (ScannerState.READY, ScannerState.ACQUIRING) || return
    shutdown!(c, target)
  end
  return nothing
end

function _startAcquisition(c::VirtualScannerController, timeout)
  lock(c.lock) do
    requireState(c, :startAcquisition, (ScannerState.READY,))
    daq = getDAQ(c)
    if !isnothing(daq)
      c.triggerOn = true
      softwareTrigger!(daq, true)
    end
    setState!(c, ScannerState.ACQUIRING)
    seq = stateSeq(c)
    isnothing(timeout) || (c.deadline = Timer(_ -> acquisitionDeadline(c, seq), ustrip(u"s", timeout)))
    return seq
  end
end

# Stops the trigger window that started with `seq` like a `disarm`, if it still runs when its
# deadline expires
function acquisitionDeadline(c::VirtualScannerController, seq::Int)
  try
    lock(c.lock) do
      s = status(c)
      (s.state == ScannerState.ACQUIRING && s.seq == seq) || return
      @warn "The trigger window did not end within its deadline; the scanner is disarmed."
      shutdown!(c, ScannerState.SYSTEM_ON; reason = ERROR_ACQUISITION_TIMEOUT)
    end
  catch e
    @error "Could not stop the trigger window after its deadline" exception = (e, catch_backtrace())
  end
  return nothing
end

function _finishAcquisition(c::VirtualScannerController; aborted::Bool = false)
  lock(c.lock) do
    acquiring = state(c) == ScannerState.ACQUIRING
    errors = triggerOff!(c; ramp = aborted && acquiring)
    acquiring && setState!(c, ScannerState.READY)
    throwFirst(errors, "Could not switch off the trigger")
    return acquiring
  end
end
