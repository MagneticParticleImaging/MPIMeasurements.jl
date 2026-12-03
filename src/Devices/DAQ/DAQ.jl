import Base: setindex!, getindex

export AbstractDAQ, DAQParams, SinkImpedance, SINK_FIFTY_OHM, SINK_HIGH, DAQTxChannelSettings, DAQChannelParams, DAQTxChannelParams, DAQRxChannelParams,
       createDAQChannels, createDAQParams, startTx, stopTx, setTxParams, readData,
       numRxChannelsTotal, numTxChannelsTotal, numRxChannelsActive, numTxChannelsActive,
       currentPeriod, getDAQ, getDAQs,
       channelIdx, limitPeak, sinkImpedance, allowedWaveforms, isWaveformAllowed,
       feedbackChannelID, feedbackTransferFunction, transferFunction, hasTransferFunction, calibration

abstract type AbstractDAQ <: Device end
abstract type DAQParams <: DeviceParams end

@enum SinkImpedance begin
  SINK_FIFTY_OHM
  SINK_HIGH
end

@enum TxValueRange begin
  #POSITIVE
  #NEGATIVE
  BOTH
  HBRIDGE
end

struct DAQTxChannelSettings
  "Applied channel voltage. Dimensions are (components, channels, periods)."
  amplitudes::Array{typeof(1.0u"V"), 3}
  "Applied channel phase. Dimensions are (components, channels, periods)."
  phases::Array{typeof(1.0u"rad"), 3}
  "Minimum time for changing phase and amplitude to the given settings"
  changeTime::typeof(1.0u"s")
  "Channel mapping from ID to index."
  mapping::Dict{String, Integer}

  function DAQTxChannelSettings(amplitudes, phases, changeTime, mapping)
    if size(amplitudes) != size(phases) || size(amplitudes, 2) != length(mapping)
      error("The sizes of `phases` and `amplitudes` as well as the number of channels have to match.")
    end

    if changeTime < 0.0u"s"
      error("The change time can only be positive.")
    end

    return new(amplitudes, phases, changeTime, mapping)
  end
end

numChannels(settings::DAQTxChannelSettings) = size(settings.amplitudes, 2)
channelIDs(settings::DAQTxChannelSettings) = keys(settings.mapping)
amplitudes(settings::DAQTxChannelSettings) = settings.amplitudes
amplitudes(settings::DAQTxChannelSettings, channelID::String) = settings.amplitudes[:, mapping[channelID], :]
phases(settings::DAQTxChannelSettings) = settings.phases
phases(settings::DAQTxChannelSettings, channelID::String) = settings.phases[:, mapping[channelID], :]
changeTime(settings::DAQTxChannelSettings) = settings.changeTime

abstract type DAQChannelParams end
abstract type TxChannelParams <: DAQChannelParams end
abstract type RxChannelParams <: DAQChannelParams end

Base.@kwdef struct DAQHBridge{N}
  channelID::Union{String, Vector{String}}
  manual::Bool = false
  deadTime::typeof(1.0u"s") = 0.0u"s"
  level::Matrix{typeof(1.0u"V")} # Can this be simplified by a convention for h-bridges?
end
negativeLevel(bridge::DAQHBridge) = bridge.level[:, 1]
positiveLevel(bridge::DAQHBridge) = bridge.level[:, 2]
level(bridge::DAQHBridge, x::Number) = signbit(x) ? negativeLevel(bridge) : positiveLevel(bridge)
manual(bridge::DAQHBridge) = bridge.manual
deadTime(bridge::DAQHBridge) = bridge.deadTime
id(bridge::DAQHBridge) = bridge.channelID

function createDAQChannels(::Type{DAQHBridge}, dict::Dict{String, Any})
  splattingDict = Dict{Symbol, Any}()
  splattingDict[:channelID] = dict["channelID"] isa Vector ? dict["channelID"] : [dict["channelID"]]
  N = length(splattingDict[:channelID])
  splattingDict[:level] = reshape(uparse.(dict["level"]), N, :)

  if haskey(dict, "manual")
    splattingDict[:manual] = dict["manual"]
  end

  if haskey(dict, "deadTime")
    splattingDict[:deadTime] = uparse(dict["deadTime"])
  end
  return DAQHBridge{N}(;splattingDict...)
end

"""
Parameters for a general DAQTxChannel

$FIELDS
"""
Base.@kwdef mutable struct DAQTxChannelParams <: TxChannelParams
  channelIdx::Int64
  limitPeak::typeof(1.0u"V")
  limitSlewRate::typeof(1.0u"V/s") = 1000.0u"V/µs" # default is basically no limit
  sinkImpedance::SinkImpedance = SINK_HIGH
  allowedWaveforms::Vector{Waveform} = [WAVEFORM_SINE]
  feedbackChannelID::Union{String, Nothing} = nothing
  "optional, can be either a filename to a .h5 file in the TransferFunctions folder, a single (complex) value with unit or a table that maps frequencies to values, see [`MPIMeasurements.parse_into_tf`](@ref)"
  calibration::Union{TransferFunction, String, Nothing} = nothing
end

"""
Parameters for a general DAQRxChannel
  
$FIELDS
"""
Base.@kwdef mutable struct DAQRxChannelParams <: RxChannelParams
  "required, Integer, channel idx of the corresponding DAQ"
  channelIdx::Int64
  "optional, can be either a filename to a .h5 file in the TransferFunctions folder, a single (complex) value with unit or a table that maps frequencies to values, see [`MPIMeasurements.parse_into_tf`](@ref)"
  transferFunction::Union{TransferFunction, String, Nothing} = nothing
end

function createDAQChannel(::Type{DAQTxChannelParams}, dict::Dict{String,Any})
  splattingDict = Dict{Symbol, Any}()
  splattingDict[:channelIdx] = dict["channel"]
  splattingDict[:limitPeak] = uparse(dict["limitPeak"])

  if haskey(dict, "limitSlewRate")
    splattingDict[:limitSlewRate] = uparse(dict["limitSlewRate"])
  end

  if haskey(dict, "sinkImpedance")
    splattingDict[:sinkImpedance] = dict["sinkImpedance"] == "FIFTY_OHM" ? SINK_FIFTY_OHM : SINK_HIGH
  end

  if haskey(dict, "allowedWaveforms")
    splattingDict[:allowedWaveforms] = toWaveform.(dict["allowedWaveforms"])
  end

  if haskey(dict, "feedbackChannelID")
    splattingDict[:feedbackChannelID] = dict["feedbackChannelID"]
  end

  if haskey(dict, "calibration")
    splattingDict[:calibration] = parse_into_tf(dict["calibration"])
  end

  return DAQTxChannelParams(;splattingDict...)
end

function createDAQChannel(::Type{DAQRxChannelParams}, dict::Dict{String,Any})
  splattingDict = Dict{Symbol, Any}()
  splattingDict[:channelIdx] = dict["channel"]

  if haskey(dict, "transferFunction")
    splattingDict[:transferFunction] = parse_into_tf(dict["transferFunction"])
  end

  return DAQRxChannelParams(;splattingDict...)
end

"Create DAQ channel description from device dict part."
function createDAQChannels(dict::Dict{String, Any})
  channels = Dict{String, DAQChannelParams}()
  for (key, value) in dict
    if value["type"] == "tx"
      channels[key] = createDAQChannel(DAQTxChannelParams, value)
    elseif value["type"] == "rx"
      channels[key] = createDAQChannel(DAQRxChannelParams, value)
    elseif value["type"] == "txSlow"
      channels[key] = createDAQChannel(RedPitayaLUTChannelParams, value)
    end
  end

  return channels
end

# Generic case
function createDAQChannels(::Type{T}, dict::Dict{String, Any}) where {T <: DAQParams}
  return createDAQChannels(dict)
end

"Create the params struct from a dict. Typically called during scanner instantiation."
function createDAQParams(DAQType::Type{T}, dict::Dict{String, Any}) where {T <: DAQParams}
  # Extract all main section fields which means excluding `channels`
  mainSectionFields = [string(field) for field in fieldnames(DAQType) if field != :channels]

  # Split between main section fields and channels, which are dictionaries
  channelDict = Dict{String, Any}()
  mainDict = Dict{String, Any}()
  for (key, value) in dict
    if value isa Dict && !(key in mainSectionFields)
      channelDict[key] = value
    else
      mainDict[key] = value
    end
  end

  splattingDict = dict_to_splatting(mainDict)
  splattingDict[:channels] = createDAQChannels(DAQType, channelDict)
  # TODO: check if DAQ type can actually support all types of channels
  try
    return DAQType(;splattingDict...)
  catch e
    if e isa UndefKeywordError
      throw(ScannerConfigurationError("The required field `$(e.var)` is missing in your configuration "*
                                      "for a device with the params type `$DAQType`."))
    elseif e isa MethodError
      @error "Error during creation of DAQ:" exception=(e, catch_backtrace())
      throw(ScannerConfigurationError("The available values in the parameters do not match "*
                                      "with the params type `$DAQType`. Please check "*
                                      "the causing stacktrace."))
    else
      rethrow()
    end
  end
end

#include("Control.jl")
#include("Plotting.jl")
#include("Parameters.jl")

@mustimplement setTxParams(daq::AbstractDAQ, sequence::Sequence)
@mustimplement currentFrame(daq::AbstractDAQ)
@mustimplement readDataPeriods(daq::AbstractDAQ, startPeriod, numPeriods)
@mustimplement refToField(daq::AbstractDAQ, d::Int64)

@mustimplement setSequenceParams(daq::AbstractDAQ, sequence::Sequence) # Needs to be able to update seqeuence parameters
@mustimplement prepareSequence(daq::AbstractDAQ, sequence::Sequence) # Sequence can be prepared before started
@mustimplement prepareTx(daq::AbstractDAQ, sequence::Sequence; allowControlLoop = true) # Tx can be set outside of producer

#### Trigger window ####
# A trigger window is one run of the sequence set up by `setup`: `enterAcquisitionMode`, trigger
# on, the sequence runs while a producer reads its data, trigger off, `enterConfigurationMode`.
# Outside of a trigger window the DAQ is in its configuration mode.

"""
    setup(daq::AbstractDAQ, sequence::Sequence)

Configure receive and transmit channels, calibration and timing of the DAQ for `sequence`. Only
called outside of a trigger window.
"""
@mustimplement setup(daq::AbstractDAQ, sequence::Sequence)

"""
    enterAcquisitionMode(daq::AbstractDAQ)

Make the DAQ ready to run the sequence of the last [`setup`](@ref) as soon as the trigger is set.
"""
function enterAcquisitionMode end
@mustimplement enterAcquisitionMode(daq::AbstractDAQ)

"""
    enterConfigurationMode(daq::AbstractDAQ)

Return to the configuration mode once the trigger is off. Returns when the sequence has stopped,
can be called more than once and does not change the trigger. Afterwards, `currentSample` throws
an error that contains "is not running".
"""
function enterConfigurationMode end
@mustimplement enterConfigurationMode(daq::AbstractDAQ)

"""
    softwareTrigger!(daq::AbstractDAQ, on::Bool)

Set (`true`) or remove (`false`) the trigger of the DAQ itself. Removing it stops the sequence
immediately, without ramp. The default throws, for DAQs that only run on an external trigger.
"""
softwareTrigger!(daq::AbstractDAQ, on::Bool) = error("The DAQ `$(deviceID(daq))` of type $(typeof(daq)) has no software trigger.")

"""
    triggerSource(daq::AbstractDAQ)

Return `:internal` if the DAQ runs its sequences on [`softwareTrigger!`](@ref), or `:external` if
it waits for a trigger signal from outside. The default is `:internal`.
"""
triggerSource(daq::AbstractDAQ) = :internal

"""
    startTx(daq::AbstractDAQ; isControlStep = false)

Start a trigger window: [`enterAcquisitionMode`](@ref), then set the software trigger. A DAQ with a
counter trigger does not use it for a control step (`isControlStep = true`).
"""
function startTx(daq::AbstractDAQ; isControlStep = false)
  enterAcquisitionMode(daq)
  softwareTrigger!(daq, true)
end

"""
    stopTx(daq::AbstractDAQ)

End a trigger window: remove the software trigger, then [`enterConfigurationMode`](@ref).
"""
function stopTx(daq::AbstractDAQ)
  softwareTrigger!(daq, false)
  enterConfigurationMode(daq)
end

"""
    endSequence(daq::AbstractDAQ, endSample)

Wait until `currentSample(daq)` has reached `endSample`, then [`stopTx`](@ref).
"""
function endSequence(daq::AbstractDAQ, endSample)
  waitForSample(daq, endSample)
  stopTx(daq)
end

"""
    getTiming(daq::AbstractDAQ)

Return the timing of the prepared sequence as the named tuple `(start, down, finish)` of sample
positions counted from the trigger: the fields ramp up from `0` to `start`, the measurement runs
from `start` to `down` and the fields ramp down from `down` to `finish`.
"""
function getTiming end
@mustimplement getTiming(daq::AbstractDAQ)

"""
    currentSample(daq::AbstractDAQ)

Return the number of samples since the trigger. Throws an error that contains "is not running"
when the DAQ has no running sequence.
"""
function currentSample end
@mustimplement currentSample(daq::AbstractDAQ)

"""
    sampleRate(daq::AbstractDAQ)

Return the number of samples per second in which [`getTiming`](@ref) and [`currentSample`](@ref)
count, for the sequence of the last [`setup`](@ref).
"""
function sampleRate end
@mustimplement sampleRate(daq::AbstractDAQ)

"""
    windowDuration(daq::AbstractDAQ)

Return the duration of a trigger window for the sequence of the last [`setup`](@ref), including
the ramps.
"""
windowDuration(daq::AbstractDAQ) = upreferred(getTiming(daq).finish / sampleRate(daq))

"""
    rampDown(daq::AbstractDAQ)

Ramp down the fields of the running sequence before its regular end, wait until the ramp-down
is done and return the reached sample position. Also returns once the trigger is off, throws if
the DAQ does not respond and may run in parallel to the producer in another task.
"""
function rampDown end
@mustimplement rampDown(daq::AbstractDAQ)

# Polls `currentSample`; the `sleep` lets other tasks run and ends the wait with the error of
# `currentSample` once the sequence is stopped or the DAQ does not respond.
function waitForSample(daq::AbstractDAQ, sample)
  while currentSample(daq) < sample
    sleep(0.01)
  end
end

"""
    waitForMeasurement(daq::AbstractDAQ)

Wait until the running sequence has reached its measurement part, i.e. `currentSample(daq)` has
reached the `start` of [`getTiming`](@ref).
"""
waitForMeasurement(daq::AbstractDAQ) = waitForSample(daq, getTiming(daq).start)

"""
    waitForSequenceEnd(daq::AbstractDAQ)

Wait until the running sequence has ended including its ramp-down, i.e. `currentSample(daq)` has
reached the `finish` of [`getTiming`](@ref).
"""
waitForSequenceEnd(daq::AbstractDAQ) = waitForSample(daq, getTiming(daq).finish)

"""
    inMeasurement(daq::AbstractDAQ)

Return whether the running sequence is in its measurement part, between the `start` and the
`down` of [`getTiming`](@ref).
"""
function inMeasurement(daq::AbstractDAQ)
  timing = getTiming(daq)
  return timing.start <= currentSample(daq) < timing.down
end

@mustimplement numTxChannelsTotal(daq::AbstractDAQ)
@mustimplement numRxChannelsTotal(daq::AbstractDAQ)
@mustimplement numTxChannelsActive(daq::AbstractDAQ)
@mustimplement numRxChannelsActive(daq::AbstractDAQ)
@mustimplement numRxChannelsReference(daq::AbstractDAQ)
@mustimplement numRxChannelsMeasurement(daq::AbstractDAQ)
@mustimplement numComponentsMax(daq::AbstractDAQ)
@mustimplement canPostpone(daq::AbstractDAQ)
@mustimplement canConvolute(daq::AbstractDAQ)
@mustimplement channel(daq::AbstractDAQ, channelID::AbstractString)

getDAQs(scanner::MPIScanner) = getDevices(scanner, AbstractDAQ)
getDAQ(scanner::MPIScanner) = getDevice(scanner, AbstractDAQ)

# function dataConversionFactor(daq::AbstractDAQ) #default
#   factor = zeros(2, numRxChannels(daq))
#   factor[1,:] = 1.0
#   factor[2,:] = 0.0
#   return factor
# end

channelIdx(channel::DAQChannelParams) = channel.channelIdx
channelIdx(daq::AbstractDAQ, channelID::AbstractString) = channelIdx(channel(daq, channelID))
channelIdx(daq::AbstractDAQ, channelIDs::Vector{<:AbstractString}) = [channelIdx(channel(daq, channelID)) for channelID in channelIDs]

limitPeak(channel::DAQTxChannelParams) = channel.limitPeak
limitPeak(daq::AbstractDAQ, channelID::AbstractString) = limitPeak(channel(daq, channelID))

sinkImpedance(channel::DAQTxChannelParams) = channel.sinkImpedance
sinkImpedance(daq::AbstractDAQ, channelID::AbstractString) = sinkImpedance(channel(daq, channelID))

allowedWaveforms(channel::DAQTxChannelParams) = channel.allowedWaveforms
allowedWaveforms(daq::AbstractDAQ, channelID::AbstractString) = allowedWaveforms(channel(daq, channelID))

isWaveformAllowed(channel::DAQTxChannelParams, waveform::Waveform) = waveform in allowedWaveforms(channel)
isWaveformAllowed(daq::AbstractDAQ, channelID::AbstractString, waveform::Waveform) = isWaveformAllowed(channel(daq, channelID), waveform)

feedbackChannelID(channel::DAQTxChannelParams) = channel.feedbackChannelID
feedbackChannelID(daq::AbstractDAQ, channelID::AbstractString) = feedbackChannelID(channel(daq, channelID))

feedbackChannel(daq::AbstractDAQ, channel_::DAQTxChannelParams) = channel(daq, feedbackChannelID(channel_))
feedbackChannel(daq::AbstractDAQ, channelID::AbstractString) = feedbackChannel(daq, channel(daq,channelID))

feedbackTransferFunction(daq::AbstractDAQ, channel::DAQTxChannelParams) = transferFunction(daq, feedbackChannel(daq, channel))
feedbackTransferFunction(daq::AbstractDAQ, channelID::AbstractString) = feedbackTransferFunction(daq, channel(daq, channelID))

hasTransferFunction(channel::DAQRxChannelParams) = !isnothing(channel.transferFunction)
hasTransferFunction(daq::AbstractDAQ, channelID::AbstractString) = hasTransferFunction(channel(daq,channelID))

function splitTFName(name::AbstractString)
  if endswith(name, r"\.h5:\d+")
    tmp = rsplit(name, ":"; limit=2)
    return tmp[1], parse(Int, tmp[2])
  else
    return name, nothing
  end
end
transferFunction(::AbstractDAQ, ::Nothing) = nothing
transferFunction(daq::AbstractDAQ, channelID::AbstractString) = transferFunction(daq, channel(daq, channelID))
function transferFunction(dev::Union{MPIScanner, AbstractDAQ}, channel::DAQRxChannelParams)
  if isa(channel.transferFunction, String)
    filename, tfChannel = splitTFName(channel.transferFunction)
    channel.transferFunction = TransferFunction(joinpath(configDir(dev), "TransferFunctions", filename), channels = tfChannel)
  else
    channel.transferFunction
  end
end

calibration(daq::AbstractDAQ, channelID::AbstractString) = calibration(daq, channel(daq,channelID))
function calibration(dev::Union{MPIScanner, AbstractDAQ}, channel::DAQTxChannelParams)
  if isa(channel.calibration, String)
    filename, tfChannel = splitTFName(channel.calibration)
    channel.calibration = TransferFunction(joinpath(configDir(dev), "TransferFunctions", filename), channels = tfChannel)
  else
    channel.calibration
  end
end

calibration(dev::Device, channelID::AbstractString, frequencies) = calibration.([dev], [channelID], frequencies)
calibration(daq::AbstractDAQ, channelID::AbstractString, frequency::Real) = calibration(daq, channel(daq, channelID), frequency)
calibration(dev::Union{MPIScanner, AbstractDAQ}, channel::DAQTxChannelParams, frequency::Real) = calibration(dev, channel)(frequency)

export applyForwardCalibration!, applyForwardCalibration

function applyForwardCalibration(seq::Sequence, device::Device)
  seqCopy = deepcopy(seq)
  applyForwardCalibration!(seqCopy, device)
  return seqCopy
end

function applyForwardCalibration!(seq::Sequence, device::Device)

  for channel in periodicElectricalTxChannels(seq) 
    off = offset(channel)
    if dimension(off) != dimension(1.0u"V")
      isnothing(calibration(device, id(channel))) && throw(ScannerConfigurationError("An offset value in channel $(id(channel)) requires calibration but no calibration is configured on the DAQ channel!"))
      offsetVolts = off*abs(calibration(device, id(channel), 0)) # use DC value for offsets
      offset!(channel, uconvert(u"V",offsetVolts))
    end

    for comp in components(channel)
      amp = amplitude(comp)
      pha = phase(comp)
      if dimension(amp) != dimension(1.0u"V")
        isnothing(calibration(device, id(channel))) && throw(ScannerConfigurationError("An amplitude value in channel $(id(channel)) requires calibration but no calibration is configured on the DAQ channel!"))
        f_comp = ustrip(u"Hz", txBaseFrequency(seq)) / divider(comp)
        complex_comp = (amp*exp(im*pha)) * calibration(device, id(channel), f_comp)
        amplitude!(comp, uconvert(u"V",abs(complex_comp)))
        phase!(comp, angle(complex_comp)u"rad")
        if comp isa ArbitraryElectricalComponent
          N = length(values(comp))
          f_awg = rfftfreq(N, f_comp*N)
          calib = calibration(device, id(channel), f_awg) ./ (abs.(calibration(device, id(channel), f_comp))*exp.(im*range(0,length(f_awg)-1).*angle(calibration(device, id(channel),f_comp)))) # since amplitude and phase are already calibrated for the base frequency, here we need to remove that factor
          calib = ustrip.(NoUnits, calib)
          values!(comp, irfft(rfft(values(comp)).*calib, N))
        end
      end
    end
  end
  
  for lutChannel in acyclicElectricalTxChannels(seq)
    if lutChannel isa StepwiseElectricalChannel
      values = lutChannel.values
      if dimension(values[1]) != dimension(1.0u"V")
        isnothing(calibration(device, id(lutChannel))) && throw(ScannerConfigurationError("A value in channel $(id(lutChannel)) requires calibration but no calibration is configured on the DAQ channel!"))
        values = values.*calibration(device, id(lutChannel))
        lutChannel.values = values
      end
    elseif lutChannel isa ContinuousElectricalChannel
      amp = lutChannel.amplitude
      off = lutChannel.offset
      if dimension(amp) != dimension(1.0u"V")
        isnothing(calibration(device, id(lutChannel))) && throw(ScannerConfigurationError("An amplitude value in channel $(id(lutChannel)) requires calibration but no calibration is configured on the DAQ channel!"))
        amp = amp*calibration(device, id(lutChannel))
        lutChannel.amplitude = amp
      end
      if dimension(off) != dimension(1.0u"V")
        isnothing(calibration(device, id(lutChannel))) && throw(ScannerConfigurationError("An offset value in channel $(id(lutChannel)) requires calibration but no calibration is configured on the DAQ channel!"))
        off = off*calibration(device, id(lutChannel))
        lutChannel.offset = off
      end
    end
  end
  
  nothing
end



#### Measurement Related Functions ####
# The producer started by `startProducer` writes elements of type `channelType(daq)` to the
# channel. The consumer pushes them into the buffer created by `AsyncBuffer(buffer, daq)`, which
# turns them into frames containing all receive channels of the DAQ (samples × channels ×
# periods × frames) and pushes these frames to its target `buffer`. A `FrameSplitterBuffer`
# takes the columns `rxChannelIndicesMeasurement(daq)` and `rxChannelIndicesReference(daq)` of
# these frames.

"""
    readData(daq::AbstractDAQ, startFrame, numFrames)

Return the frames `startFrame:startFrame+numFrames-1` of the running sequence, counted from 1 at
`getTiming(daq).start`, as an `Array{Float32, 4}` in volts (samples × all receive channels ×
periods × frames; the channels as in [`rxChannelIndicesMeasurement`](@ref) and
[`rxChannelIndicesReference`](@ref)). Blocks until the frames are acquired. Throws if data was
overwritten or corrupted. Only called while the trigger is on.
"""
function readData end
@mustimplement readData(daq::AbstractDAQ, startFrame, numFrames)

"""
    numFramesToRead(daq::AbstractDAQ)

Number of frames that [`startProducer`](@ref) reads for the sequence of the last `setup`, frame
averages included.
"""
function numFramesToRead end
@mustimplement numFramesToRead(daq::AbstractDAQ)

"""
    startProducer(channel::Channel, daq::AbstractDAQ, numFrames)

Write the receive data of `numFrames` frames of the running sequence to `channel` in chunks of
type `channelType(daq)`; return `nothing` once all frames are written. Does not start Tx and
does not start a task.

The default reads the frames with [`readData`](@ref) in chunks of about 0.1 s.
"""
function startProducer(channel::Channel, daq::AbstractDAQ, numFrames)
  frameDuration = windowDuration(daq) / numFrames
  framesPerChunk = max(1, min(numFrames, floor(Int, 0.1 / ustrip(u"s", frameDuration))))
  for startFrame in 1:framesPerChunk:numFrames
    put!(channel, readData(daq, startFrame, min(framesPerChunk, numFrames - startFrame + 1)))
  end
  return nothing
end

"""
    interruptProducer(daq::AbstractDAQ)

Make a running [`startProducer`](@ref) return or throw within bounded time. Only called once the
sequence is ramped down or its data is no longer needed, so it may stop the sequence. After the
next [`enterConfigurationMode`](@ref) the DAQ is fully usable again.
"""
function interruptProducer end
@mustimplement interruptProducer(daq::AbstractDAQ)

# Type of the chunks that `startProducer` writes to the channel
channelType(daq::AbstractDAQ) = Array{Float32, 4}
# First buffer of a chain: turns the chunks of `startProducer` into frames for `buffer`. The
# chunks of the default `startProducer` are frames already.
AsyncBuffer(buffer::StorageBuffer, daq::AbstractDAQ) = buffer
@mustimplement push!(buffer::AsyncBuffer, chunk) # Adds channel element to buffer, pushes complete frames to the target and returns the result of that push
@mustimplement sinks!(buffer::AsyncBuffer, sinks::Vector{SinkBuffer}) # Collects the sinks of the target

"""
    rxChannelIndicesMeasurement(daq::AbstractDAQ)

Columns of the measurement channels in the frames that the buffer from
`AsyncBuffer(buffer, daq)` passes on, in the order of the receive channels of the sequence of
the last `setup`.
"""
function rxChannelIndicesMeasurement end
@mustimplement rxChannelIndicesMeasurement(daq::AbstractDAQ)

"""
    rxChannelIndicesReference(daq::AbstractDAQ)

Columns of the reference (feedback) channels in the frames that the buffer from
`AsyncBuffer(buffer, daq)` passes on.
"""
function rxChannelIndicesReference end
@mustimplement rxChannelIndicesReference(daq::AbstractDAQ)

# Starts Tx, writes the data of all frames of the sequence of the last `setup` to `channel` and
# returns the sample position at which the sequence ends; stops Tx if producing fails
function asyncProducer(channel::Channel, daq::AbstractDAQ; isControlStep=false)
  startTx(daq; isControlStep)
  try
    startProducer(channel, daq, numFramesToRead(daq))
  catch
    try
      stopTx(daq)
    catch e
      @error "Could not stop Tx after the producer failed" exception=(e, catch_backtrace())
    end
    rethrow()
  end
  return getTiming(daq).finish
end

include("RedPitayaDAQ.jl")
include("SimpleSimulatedDAQ.jl")