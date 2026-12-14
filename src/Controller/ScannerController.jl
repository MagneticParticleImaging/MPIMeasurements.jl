export MeasurementConfig, startup, highPowerOn, highPowerOff, configure, isConfigured, activeConfig,
  prepare, unprepare, arm, disarm, startAcquisition, finishAcquisition, acknowledgeFault, errorId,
  stateSeq, stateChannel, waitForState, awaitWindowClosed, attachController!, attachScanner!,
  runSequence, ScannerCommandError, AcquisitionAbortedException

"""
    ScannerCommandError(command, result, state, message)

The controller refused `command` (e.g. `:arm`) without effect. `result` gives the reason: `1`
transition not allowed in this state, `2` interlock open, `3` invalid parameter, `4` unknown
command, `6` device not ready, `7` blocked by a rule of the controller, `8` the sender does not
own the controller, `9` not configured, `10` device communication failed, `11` a shutdown is
running. `state` is the state after the refusal.
"""
struct ScannerCommandError <: Exception
  command::Symbol
  result::Int
  state::ScannerState
  message::String
end
Base.showerror(io::IO, e::ScannerCommandError) =
  print(io, "ScannerCommandError: `$(e.command)` refused in state $(e.state) (result $(e.result)): $(e.message)")

"""
    AcquisitionAbortedException(errorId)

A trigger window ended without its own `finishAcquisition`: the controller stopped it (e.g. its
deadline expired) or the scanner was disarmed while the window ran. `errorId` is the reason the
controller reports, `0` for a `disarm`.
"""
struct AcquisitionAbortedException <: Exception
  errorId::Int
end
Base.showerror(io::IO, e::AcquisitionAbortedException) =
  print(io, "AcquisitionAbortedException: the scanner stopped the trigger window (error ID $(e.errorId))")

"""
    MeasurementConfig(scanner, sequence)

Configuration of a measurement as the controller needs it: the device IDs of the amplifiers
that the channels of `sequence` need (`getRequiredAmplifiers`), sorted, each with the power
supply mode of its device parameters (`nothing` for amplifiers without one). Sequences that need
the same amplifiers give equal configurations.
"""
struct MeasurementConfig
  amplifiers::Vector{Pair{String, Union{AmplifierPowerSupplyMode, Nothing}}}
end
MeasurementConfig(scanner::MPIScanner, sequence::Sequence) = MeasurementConfig(getRequiredAmplifiers(scanner, sequence))
function MeasurementConfig(amps::Vector{<:Amplifier})
  entries = Pair{String, Union{AmplifierPowerSupplyMode, Nothing}}[deviceID(amp) => configuredPowerSupplyMode(amp) for amp in amps]
  return MeasurementConfig(sort!(entries; by = first))
end
configuredPowerSupplyMode(amp::Amplifier) = hasproperty(amp.params, :powerSupplyMode) ? amp.params.powerSupplyMode : nothing

==(a::MeasurementConfig, b::MeasurementConfig) = a.amplifiers == b.amplifiers
hash(cfg::MeasurementConfig, h::UInt) = hash(cfg.amplifiers, hash(MeasurementConfig, h))

"Device IDs of the amplifiers of `cfg`."
amplifierIDs(cfg::MeasurementConfig) = first.(cfg.amplifiers)

"""
    createController(params)

Controller from the section `[Controller]` of the scanner configuration `params`; the key
`type` names the controller type. Without the section, a `VirtualScannerController` with its
defaults.
"""
function createController(params::Dict{String, Any})
  haskey(params, "Controller") || return VirtualScannerController()
  p = copy(params["Controller"])
  haskey(p, "type") || throw(ScannerConfigurationError("The section `[Controller]` of the scanner configuration has no `type`."))
  typeName = pop!(p, "type")
  T = getConcreteType(ScannerController, typeName)
  isnothing(T) && throw(ScannerConfigurationError("The controller type `$typeName` is unknown. Maybe the type is defined in another package that needs to be loaded first?"))
  return T(p)
end

"""
    attachController!(device, controller)

Called for every device of a scanner after its construction and before `checkDependencies`
and `init`. Devices that use the controller add a method.
"""
attachController!(device::Device, controller::ScannerController) = nothing

"""
    attachScanner!(controller, scanner)

Gives `controller` access to the devices of `scanner`. Throws a `ScannerConfigurationError`
if the DAQ of the scanner does not use the trigger source the controller expects
(`expectedTriggerSource`).
"""
function attachScanner!(c::ScannerController, scanner::MPIScanner)
  daq = getDAQ(scanner)
  if !isnothing(daq) && triggerSource(daq) != expectedTriggerSource(c)
    throw(ScannerConfigurationError("The DAQ `$(deviceID(daq))` uses the $(triggerSource(daq)) trigger, but the controller $(nameof(typeof(c))) expects the $(expectedTriggerSource(c)) trigger."))
  end
  c.scanner = scanner
  return c
end

Base.close(c::ScannerController) = nothing

"""
    resetDAQ(controller, daq) -> Bool

Restarts the hardware of `daq` (switches its power off and on) and returns `true` once the restart
has been issued; the DAQ boots afterwards. Returns `false` if `controller` cannot restart it.
"""
resetDAQ(::ScannerController, ::Device) = false

scanner(c::ScannerController) = c.scanner
getDAQ(c::ScannerController) = isnothing(scanner(c)) ? nothing : getDAQ(scanner(c))

state(c::ScannerController) = status(c).state
"Counter of the state of `c`; it increases with every change of state."
stateSeq(c::ScannerController) = status(c).seq
"Reason of the last shutdown of `c` without a command, `0` for none."
errorId(c::ScannerController) = status(c).errorId

const STATE_CHANNEL_SIZE = 64

"""
    stateChannel(controller)

Channel with every change of the `ScannerStatus` of `controller`. It holds the latest
$STATE_CHANNEL_SIZE changes; when it is full, the oldest one is dropped.
"""
function stateChannel end

# Puts `s` into `channel`; drops the oldest entry if the channel is full, so that a change of
# state never blocks
function publishStatus!(channel::Channel{ScannerStatus}, s::ScannerStatus)
  lock(channel) do
    isopen(channel) || return
    Base.n_avail(channel) >= STATE_CHANNEL_SIZE && take!(channel)
    put!(channel, s)
  end
  return nothing
end

windowOpen(c::ScannerController) = @atomic c.window.open

# Only one trigger window at a time
function openWindow!(c::ScannerController)
  (@atomicreplace c.window.open false => true).success ||
    throw(IllegalStateException("Another trigger window of the scanner is open."))
  return nothing
end
closeWindow!(c::ScannerController) = (@atomic c.window.open = false; nothing)

# Whether the last trigger window ended without its own `finishAcquisition`
windowAborted(c::ScannerController) = !(@atomic c.window.finished)

"""
    awaitWindowClosed(controller; timeout = Second(10))
    awaitWindowClosed(scanner; timeout = Second(10))

Waits until no trigger window is open; throws if one is still open after `timeout`.
"""
function awaitWindowClosed(c::ScannerController; timeout::Period = Second(10))
  seconds = Dates.value(convert(Millisecond, timeout)) / 1000
  timedwait(() -> !windowOpen(c), seconds; pollint = 0.01) == :ok && return nothing
  error("A trigger window of the scanner is still open after $timeout.")
end

"""
    acquisitionTimeout(controller)

Deadline of a trigger window, from its start: the duration of the window that the last
`setup` of the DAQ prepared, ramps included, plus `timeoutMargin(controller)`. `nothing`
without a DAQ.
"""
function acquisitionTimeout(c::ScannerController)
  daq = getDAQ(c)
  return isnothing(daq) ? nothing : windowDuration(daq) + timeoutMargin(c)
end

"""
    configure(controller, cfg::MeasurementConfig)

Configures the measurement: the amplifiers that `arm` switches on.
"""
configure(c::ScannerController, cfg::MeasurementConfig) = _configure(c, cfg)

"""
    arm(controller)

Disables the robots, then switches on the power and the configured amplifiers (`SC_READY`). If
that fails, the robots are enabled again. Throws an `IllegalStateException` while a trigger
window is open.
"""
function arm(c::ScannerController)
  windowOpen(c) && throw(IllegalStateException("A trigger window is still open: the previous measurement still cleans up."))
  _disableRobots(c)
  try
    _arm(c)
  catch
    # A refused `arm` of an armed scanner keeps the robots disabled
    atLeast(state(c), SC_READY) || _enableRobots(c)
    rethrow()
  end
  return nothing
end

"""
    disarm(controller; target = SC_SYSTEM_ON)

Ends a running trigger window with a ramp, switches off the amplifiers and the power and changes
to `target` (`SC_SYSTEM_ON` or `SC_PREPARED`), then enables the robots. Every device is switched
off even if another one fails; the first error is thrown afterwards. Does nothing but enable
the robots if the scanner is not armed, and throws an `IllegalStateException` in `SC_UNKNOWN`,
where the shutdown cannot be confirmed.
"""
function disarm(c::ScannerController; target::ScannerState = SC_SYSTEM_ON)
  target in (SC_SYSTEM_ON, SC_PREPARED) || throw(ArgumentError("`disarm` changes to SC_SYSTEM_ON or SC_PREPARED, not to $target."))
  try
    s = state(c)
    s == SC_UNKNOWN && throw(IllegalStateException("The state of the scanner is unknown; its shutdown cannot be confirmed."))
    s in (SC_READY, SC_ACQUIRING) && _disarm(c; target)
  finally
    _enableRobots(c)
  end
  return nothing
end

"""
    startAcquisition(controller)

Starts a trigger window in `SC_READY`: puts the DAQ into acquisition mode, switches off the
temperature control and switches the trigger on (`SC_ACQUIRING`). Returns the `stateSeq` of
`SC_ACQUIRING`. Throws an `IllegalStateException` if a robot is enabled. If switching on fails,
`finishAcquisition` with `aborted = true` leaves the trigger off.
"""
function startAcquisition(c::ScannerController)
  s = state(c)
  s == SC_READY || throw(ScannerCommandError(:startAcquisition, 1, s, "A trigger window starts only in SC_READY."))
  _robotsDisabled(c) || throw(IllegalStateException("A robot is enabled; no trigger window starts while a robot can move."))
  daq = getDAQ(c)
  timeout = acquisitionTimeout(c)
  @atomic c.window.finished = false
  isnothing(daq) || enterAcquisitionMode(daq)
  try
    _disableTemperatureControl(c)
    return _startAcquisition(c, timeout)
  catch
    finishAcquisition(c; aborted = true)
    rethrow()
  end
end

"""
    finishAcquisition(controller; aborted = false)

Ends a trigger window in any state: switches the trigger off (`SC_ACQUIRING` → `SC_READY`), with
`aborted` after ramping down the running sequence, then puts the DAQ into configuration mode.
After a regular window the temperature control is switched on again; after an aborted one it
stays off.
"""
function finishAcquisition(c::ScannerController; aborted::Bool = false)
  try
    finished = _finishAcquisition(c; aborted)
    @atomic c.window.finished = finished
  finally
    try
      daq = getDAQ(c)
      isnothing(daq) || enterConfigurationMode(daq)
    finally
      aborted || _enableTemperatureControl(c)
    end
  end
  return nothing
end

"""
    runSequence(f, controller)
    runSequence(f, scanner)

One trigger window: `startAcquisition`, then `f()` while the sequence of the last `setup` runs,
then wait for the end of the sequence (ramps included) and `finishAcquisition`. Returns the
result of `f`. If `f` fails, the window ends with `finishAcquisition(controller; aborted =
true)` without waiting for the end of the sequence, and the error is thrown.

If the controller stops the window (e.g. its deadline expired, or `disarm` from another task),
the producer of the DAQ is interrupted (`interruptProducer`) and an
`AcquisitionAbortedException` is thrown, also when all data was read already.
"""
function runSequence(f, c::ScannerController)
  daq = getDAQ(c)
  openWindow!(c)
  started = false
  try
    seqStart = startAcquisition(c)
    started = true
    completed = false
    result = try
      r = watchAcquisition(c, seqStart, () -> isnothing(daq) || interruptProducer(daq)) do
        x = f()
        isnothing(daq) || waitForSequenceEnd(daq)
        x
      end
      completed = true
      r
    finally
      finishAcquisition(c; aborted = !completed)
    end
    windowAborted(c) && throw(AcquisitionAbortedException(errorId(c)))
    return result
  catch e
    if started && windowAborted(c) && !(e isa AcquisitionAbortedException)
      # Errors of `f` after the controller stopped the window follow from the interrupted producer
      @debug "Error in the trigger window that the controller stopped" exception = e
      throw(AcquisitionAbortedException(errorId(c)))
    end
    rethrow()
  finally
    closeWindow!(c)
  end
end

# Runs `f` and calls `interrupt` once the state of `c` changes after `seqStart` to a state other
# than `SC_ACQUIRING`. Waits for a newer `stateSeq` instead of a change of state, so that a short
# state in between cannot be missed.
function watchAcquisition(f, c::ScannerController, seqStart::Integer, interrupt)
  done = Threads.Atomic{Bool}(false)
  watcher = Threads.@spawn begin
    while !done[]
      s = status(c)
      if s.seq > seqStart
        if s.state != SC_ACQUIRING
          try
            interrupt()
          catch e
            @error "Could not interrupt the producer of a stopped trigger window" exception = (e, catch_backtrace())
          end
        end
        break
      end
      sleep(0.01)
    end
  end
  try
    return f()
  finally
    done[] = true
    wait(watcher)
  end
end

"""
    runSequence(channel::Channel, controller)

One trigger window that writes the receive data of the window as chunks to `channel`
(`streamRxData!`). Returns the sample position at which the sequence ends.
"""
function runSequence(channel::Channel, c::ScannerController)
  daq = getDAQ(c)
  isnothing(daq) && throw(ScannerConfigurationError("The scanner has no DAQ to read a trigger window from."))
  runSequence(() -> streamRxData!(channel, daq, numFramesToRead(daq)), c)
  return getTiming(daq).finish
end

"""
    runSequence(buffer::StorageBuffer, controller)

One trigger window whose receive data goes into `buffer`: reads in the calling task and drains
the chunks into `buffer` on the consumer thread of the scanner. When it returns, `buffer` holds
all data of the window. Errors of reading and of the buffer are thrown.
"""
function runSequence(buffer::StorageBuffer, c::ScannerController)
  daq = getDAQ(c)
  isnothing(daq) && throw(ScannerConfigurationError("The scanner has no DAQ to read a trigger window from."))
  channel = Channel{channelType(daq)}(32)
  consumer = @tspawnat scanner(c).generalParams.consumerThreadID drain!(buffer, channel)
  # A failed consumer closes the channel, so that the producer does not block on a full channel
  bind(channel, consumer)
  try
    return runSequence(channel, c)
  finally
    close(channel)
    wait(consumer)
  end
end

runSequence(f, scanner::MPIScanner) = runSequence(f, scanner.controller)
runSequence(x::Union{Channel, StorageBuffer}, scanner::MPIScanner) = runSequence(x, scanner.controller)

function _disableRobots(c::ScannerController)
  isnothing(scanner(c)) && return
  foreach(disable, getRobots(scanner(c)))
end

# Enables every robot, also when one fails, and throws the first error afterwards
function _enableRobots(c::ScannerController)
  isnothing(scanner(c)) && return
  errors = Exception[]
  for robot in getRobots(scanner(c))
    try
      enable(robot)
    catch e
      push!(errors, e)
    end
  end
  throwFirst(errors, "Could not enable a robot")
end

# Whether no robot of the scanner can move
_robotsDisabled(c::ScannerController) = isnothing(scanner(c)) || all(robot -> state(robot) ∉ (READY, MOVING), getRobots(scanner(c)))

function _disableTemperatureControl(c::ScannerController)
  isnothing(scanner(c)) && return
  tempControl = getTemperatureController(scanner(c))
  isnothing(tempControl) || disableControl(tempControl)
end

function _enableTemperatureControl(c::ScannerController)
  isnothing(scanner(c)) && return
  tempControl = getTemperatureController(scanner(c))
  isnothing(tempControl) || enableControl(tempControl)
end

# Logs all but the first of `errors` and throws the first
function throwFirst(errors::Vector{Exception}, message::AbstractString)
  isempty(errors) && return
  for e in errors[2:end]
    @error message exception = e
  end
  throw(first(errors))
end

# The state functions of a scanner delegate to its controller
state(scanner::MPIScanner) = state(scanner.controller)
stateSeq(scanner::MPIScanner) = stateSeq(scanner.controller)
errorId(scanner::MPIScanner) = errorId(scanner.controller)
stateChannel(scanner::MPIScanner) = stateChannel(scanner.controller)
awaitWindowClosed(scanner::MPIScanner; timeout::Period = Second(10)) = awaitWindowClosed(scanner.controller; timeout)
startup(scanner::MPIScanner) = startup(scanner.controller)
highPowerOn(scanner::MPIScanner) = highPowerOn(scanner.controller)
highPowerOff(scanner::MPIScanner) = highPowerOff(scanner.controller)
isConfigured(scanner::MPIScanner) = isConfigured(scanner.controller)
activeConfig(scanner::MPIScanner) = activeConfig(scanner.controller)
prepare(scanner::MPIScanner) = prepare(scanner.controller)
unprepare(scanner::MPIScanner) = unprepare(scanner.controller)
arm(scanner::MPIScanner) = arm(scanner.controller)
disarm(scanner::MPIScanner; target::ScannerState = SC_SYSTEM_ON) = disarm(scanner.controller; target)
startAcquisition(scanner::MPIScanner) = startAcquisition(scanner.controller)
finishAcquisition(scanner::MPIScanner; aborted::Bool = false) = finishAcquisition(scanner.controller; aborted)
acknowledgeFault(scanner::MPIScanner) = acknowledgeFault(scanner.controller)

"""
    configure(scanner, sequence)

Configures the controller of `scanner` for a measurement of `sequence` (the target sequence of
the user, with nominal field strengths): selects the amplifiers that `arm` switches on. Does
nothing if the same `MeasurementConfig` is active already; otherwise only allowed in
`SC_SYSTEM_ON`.
"""
function configure(scanner::MPIScanner, sequence::Sequence)
  validateSequence(scanner, sequence)
  cfg = MeasurementConfig(scanner, sequence)
  c = scanner.controller
  isConfigured(c) && activeConfig(c) == cfg && return nothing
  return configure(c, cfg)
end

"""
    validateSequence(scanner, sequence)

Checks `sequence` against the limits of `scanner` before a measurement. It checks nothing yet;
the limits of the coils are not defined.
"""
validateSequence(scanner::MPIScanner, sequence::Sequence) = nothing

"""
    waitForState(scanner, s; timeout = Second(30))

Waits until the scanner is in state `s`; throws if it is not after `timeout`.
"""
function waitForState(scanner::MPIScanner, s::ScannerState; timeout::Period = Second(30))
  seconds = Dates.value(convert(Millisecond, timeout)) / 1000
  timedwait(() -> state(scanner) == s, seconds; pollint = 0.05) == :ok && return nothing
  error("The scanner `$(name(scanner))` did not reach the state $s within $timeout; its state is $(state(scanner)).")
end
