export VirtualScannerController

"""
    VirtualScannerController(; highPowerOnAtStartup = true, timeoutMargin = 10.0)

Controller that switches the devices of the scanner itself: the AC power of the surveillance unit and the configured amplifiers in `arm` and `disarm`, the
software trigger of the DAQ in `startAcquisition` and `finishAcquisition`. Leaving
`SC_ACQUIRING` always switches the trigger off first.

`startup` goes through `SC_BOOTING` to `SC_STANDBY` and, with `highPowerOnAtStartup`, on to
`SC_SYSTEM_ON`. `timeoutMargin` (in s) is added to the window duration for the deadline of a
trigger window (`acquisitionTimeout`); the controller does not monitor the deadline.

Without a scanner (before `attachScanner!`) or without the devices, the transitions only change
the state.
"""
mutable struct VirtualScannerController <: ScannerController
  @atomic state::ScannerState
  errorId::Int
  config::Union{MeasurementConfig, Nothing}
  const highPowerOnAtStartup::Bool
  const timeoutMargin::Float64
  # Held by every transition, also during slow device commands; `state` reads without it
  const lock::ReentrantLock
  scanner::Union{MPIScanner, Nothing}

  function VirtualScannerController(; highPowerOnAtStartup::Bool = true, timeoutMargin::Real = 10.0)
    return new(SC_UNKNOWN, 0, nothing, highPowerOnAtStartup, timeoutMargin, ReentrantLock(), nothing)
  end
end

function VirtualScannerController(params::Dict{String, Any})
  known = ("highPowerOnAtStartup", "timeoutMargin")
  unknown = setdiff(keys(params), known)
  isempty(unknown) || throw(ScannerConfigurationError(
    "The section `[Controller]` of the VirtualScannerController has the unknown parameters $(join(sort(collect(unknown)), ", ")); known are $(join(known, ", "))."))
  return VirtualScannerController(; (Symbol(key) => value for (key, value) in params)...)
end

state(c::VirtualScannerController) = @atomic c.state
errorId(c::VirtualScannerController) = c.errorId
activeConfig(c::VirtualScannerController) = c.config
isConfigured(c::VirtualScannerController) = !isnothing(c.config)
timeoutMargin(c::VirtualScannerController) = c.timeoutMargin * u"s"
expectedTriggerSource(::VirtualScannerController) = :internal

# Changes the state; leaving `SC_ACQUIRING` switches the trigger off first
function setState!(c::VirtualScannerController, s::ScannerState)
  if state(c) == SC_ACQUIRING && s != SC_ACQUIRING
    daq = getDAQ(c)
    isnothing(daq) || softwareTrigger!(daq, false)
  end
  @atomic c.state = s
  return nothing
end

function startup(c::VirtualScannerController)
  lock(c.lock) do
    state(c) in (SC_UNKNOWN, SC_CONTROL_ONLY, SC_BOOTING) || return
    setState!(c, SC_BOOTING)
    setState!(c, SC_STANDBY)
    c.highPowerOnAtStartup && setState!(c, SC_SYSTEM_ON)
  end
  return nothing
end

highPowerOn(c::VirtualScannerController) = lock(() -> setState!(c, SC_SYSTEM_ON), c.lock)

function highPowerOff(c::VirtualScannerController)
  lock(c.lock) do
    state(c) in (SC_READY, SC_ACQUIRING) && disarm(c)
    c.config = nothing
    setState!(c, SC_STANDBY)
  end
  return nothing
end

prepare(c::VirtualScannerController) = lock(() -> setState!(c, SC_PREPARED), c.lock)
unprepare(c::VirtualScannerController) = lock(() -> setState!(c, SC_SYSTEM_ON), c.lock)
acknowledgeFault(c::VirtualScannerController) = lock(() -> setState!(c, SC_STANDBY), c.lock)

function _configure(c::VirtualScannerController, cfg::MeasurementConfig)
  lock(() -> c.config = cfg, c.lock)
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

function _arm(c::VirtualScannerController)
  lock(c.lock) do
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
    setState!(c, SC_READY)
  end
  return nothing
end

function _disarm(c::VirtualScannerController; target::ScannerState = SC_SYSTEM_ON)
  lock(c.lock) do
    errors = Exception[]
    try
      state(c) == SC_ACQUIRING && setState!(c, SC_READY)
    catch e
      push!(errors, e)
    end
    append!(errors, switchOffDevices(surveillanceUnit(c), configuredAmplifiers(c)))
    @atomic c.state = target
    throwFirst(errors, "Could not switch off a device in `disarm`")
  end
  return nothing
end

function _startAcquisition(c::VirtualScannerController, timeout)
  lock(c.lock) do
    daq = getDAQ(c)
    isnothing(daq) || softwareTrigger!(daq, true)
    setState!(c, SC_ACQUIRING)
  end
  return nothing
end

function _finishAcquisition(c::VirtualScannerController; aborted::Bool = false)
  lock(c.lock) do
    if state(c) == SC_ACQUIRING
      setState!(c, SC_READY)
    else
      daq = getDAQ(c)
      isnothing(daq) || softwareTrigger!(daq, false)
    end
  end
  return nothing
end
