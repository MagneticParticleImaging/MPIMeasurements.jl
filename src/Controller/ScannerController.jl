export MeasurementConfig, startup, highPowerOn, highPowerOff, configure, isConfigured, activeConfig,
  prepare, unprepare, arm, disarm, startAcquisition, finishAcquisition, acknowledgeFault, errorId,
  waitForState, attachController!, attachScanner!, runSequence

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

scanner(c::ScannerController) = c.scanner
getDAQ(c::ScannerController) = isnothing(scanner(c)) ? nothing : getDAQ(scanner(c))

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
that fails, the robots are enabled again.
"""
function arm(c::ScannerController)
  _disableRobots(c)
  try
    _arm(c)
  catch
    _enableRobots(c)
    rethrow()
  end
  return nothing
end

"""
    disarm(controller; target = SC_SYSTEM_ON)

Switches off the amplifiers and the power and changes to `target`, then enables the robots.
Every device is switched off even if another one fails; the first error is thrown afterwards.
"""
function disarm(c::ScannerController; target::ScannerState = SC_SYSTEM_ON)
  try
    _disarm(c; target)
  finally
    _enableRobots(c)
  end
  return nothing
end

"""
    startAcquisition(controller)

Starts a trigger window: puts the DAQ into acquisition mode, switches off the temperature
control and switches the trigger on (`SC_ACQUIRING`). If that fails, `finishAcquisition` with
`aborted = true` leaves the trigger off.
"""
function startAcquisition(c::ScannerController)
  daq = getDAQ(c)
  timeout = acquisitionTimeout(c)
  isnothing(daq) || enterAcquisitionMode(daq)
  try
    _disableTemperatureControl(c)
    _startAcquisition(c, timeout)
  catch
    finishAcquisition(c; aborted = true)
    rethrow()
  end
  return nothing
end

"""
    finishAcquisition(controller; aborted = false)

Ends a trigger window in any state: switches the trigger off (`SC_ACQUIRING` → `SC_READY`), then
puts the DAQ into configuration mode. After a regular window the temperature control is
switched on again; after an aborted one it stays off.
"""
function finishAcquisition(c::ScannerController; aborted::Bool = false)
  try
    _finishAcquisition(c; aborted)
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
"""
function runSequence(f, c::ScannerController)
  daq = getDAQ(c)
  startAcquisition(c)
  completed = false
  try
    result = f()
    isnothing(daq) || waitForSequenceEnd(daq)
    completed = true
    return result
  finally
    finishAcquisition(c; aborted = !completed)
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
errorId(scanner::MPIScanner) = errorId(scanner.controller)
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
the user, with nominal field strengths): selects the amplifiers that `arm` switches on.
"""
configure(scanner::MPIScanner, sequence::Sequence) = configure(scanner.controller, MeasurementConfig(scanner, sequence))

"""
    waitForState(scanner, s; timeout = Second(30))

Waits until the scanner is in state `s`; throws if it is not after `timeout`.
"""
function waitForState(scanner::MPIScanner, s::ScannerState; timeout::Period = Second(30))
  seconds = Dates.value(convert(Millisecond, timeout)) / 1000
  timedwait(() -> state(scanner) == s, seconds; pollint = 0.05) == :ok && return nothing
  error("The scanner `$(name(scanner))` did not reach the state $s within $timeout; its state is $(state(scanner)).")
end
