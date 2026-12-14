export RampingMode, NONE, HOLD, STARTUP
@enum RampingMode NONE HOLD STARTUP

export RedPitayaDAQParams
"""
Parameters for a DAQ of type `RedPitayaDAQ`

$(FIELDS)
"""
Base.@kwdef mutable struct RedPitayaDAQParams <: DAQParams
  "All configured channels of this DAQ device."
  channels::Dict{String, DAQChannelParams}
  "IPs of the Red Pitayas"
  ips::Vector{String}
  "Trigger mode of the Red Pitayas. Default: `ALL_INTERNAL`."
  triggerMode::RedPitayaDAQServer.ClusterTriggerSetup = ALL_INTERNAL
  "Time to wait after a reset has been issued."
  resetWaittime::typeof(1.0u"s") = 45u"s"
  "Time in which the connection to the Red Pitayas is retried, before a restart (`resetDAQ` of the controller) and after it. Red Pitayas that are still booting do not cause a restart."
  connectTimeout::typeof(1.0u"s") = 60u"s"
  rampingMode::RampingMode = HOLD
  rampingFraction::Float32 = 1.0
  "Allow the RP sequence steps to be shortened to avoid wasted time with short ramp times and long steps. Each step is divided into an integer number of equally long steps, chosen such that a ramp wastes at most 0.1 s if possible."
  allowRampTimeOptimization::Bool = false
  "Flag for using the counter trigger"
  useCounterTrigger::Bool = false
  "Source type of the counter trigger"
  counterTriggerSourceType::CounterTriggerSourceType =  COUNTER_TRIGGER_DIO
  "DIO pin used for the counter trigger"
  counterTriggerSourceChannel::DIOPins = DIO7_P
end

"""
Parameters for a TxChannel of type RedPitayaLUTChannel

$(FIELDS)
"""
Base.@kwdef struct RedPitayaLUTChannelParams <: TxChannelParams
  channelIdx::Int64
  calibration::Union{typeof(1.0u"V/T"), typeof(1.0u"V/A"), Nothing} = nothing
  range::TxValueRange = BOTH
  hbridge::Union{DAQHBridge, Nothing} = nothing
  switchTime::typeof(1.0u"s") = 0.0u"s"
  switchEnable::Bool = true
end

calibration(dev::Device, channel::RedPitayaLUTChannelParams) = channel.calibration

function createDAQChannel(::Type{RedPitayaLUTChannelParams}, dict::Dict{String, Any})
  splattingDict = Dict{Symbol, Any}()
  splattingDict[:channelIdx] = dict["channel"]
  if haskey(dict, "calibration")
    calib = uparse.(dict["calibration"])

    if unit(upreferred(calib)) == upreferred(u"V/T")
      calib = calib .|> u"V/T"
    elseif unit(upreferred(calib)) == upreferred(u"V/A")
      calib = calib .|> u"V/A"
    else
      error("The values have to be either given as a V/T or in V/A. You supplied the type `$(eltype(calib))`.")
    end
    splattingDict[:calibration] = calib
  end

  if haskey(dict, "hbridge")
    splattingDict[:hbridge] = createDAQChannels(DAQHBridge, dict["hbridge"])
  end

  if haskey(dict, "range")
    splattingDict[:range] = dict["range"]
  end

  if haskey(dict, "switchTime")
    splattingDict[:switchTime] = uparse(dict["switchTime"])
  end

  if haskey(dict, "switchEnable")
    splattingDict[:switchEnable] = dict["switchEnable"]
  end
  return RedPitayaLUTChannelParams(; splattingDict...)
end

"Create the params struct from a dict. Typically called during scanner instantiation."
function RedPitayaDAQParams(dict::Dict{String, Any})
  return createDAQParams(RedPitayaDAQParams, dict)
end

export RedPitayaDAQ
Base.@kwdef mutable struct RedPitayaDAQ <: AbstractDAQ
  @add_device_fields RedPitayaDAQParams

  "Reference to the Red Pitaya cluster"
  rpc::Union{RedPitayaCluster, Nothing} = nothing
  rpv::Union{RedPitayaClusterView, Nothing} = nothing

  rxChanIDs::Vector{String} = []
  refChanIDs::Vector{String} = []
  # Sequence and Ramping
  acqSeq::Union{Vector{AbstractSequence}, Nothing} = nothing
  rampingChannel::Set{Int64} = Set()
  samplesPerStep::Int32 = 0
  decimation::Int32 = 64
  samplingPoints::Int = 1
  sampleAverages::Int = 1
  acqPeriodsPerPatch::Int = 1
  acqNumFrames::Int = 1
  acqNumFrameAverages::Int = 1
  acqNumAverages::Int = 1

  "Reference counter for the counter trigger"
  referenceCounter::Integer = 0
  "Samples prior to acquisition for the counter trigger"
  presamples::Integer = 0
  "Whether the next trigger window uses the counter trigger, see `enableCounterTrigger!`"
  counterTriggerRequested::Bool = false
  "Set by `enterAcquisitionMode`, reset by `enterConfigurationMode`."
  acquisitionMode::Bool = false
  "Controller of the scanner, which restarts the Red Pitayas"
  controller::Union{ScannerController, Nothing} = nothing
end

attachController!(daq::RedPitayaDAQ, c::ScannerController) = (daq.controller = c; nothing)

function _init(daq::RedPitayaDAQ)
  # With an external trigger, the FPGA bypasses the counter trigger
  if daq.params.useCounterTrigger && daq.params.triggerMode != ALL_INTERNAL
    throw(ScannerConfigurationError("The counter trigger of the DAQ `$(deviceID(daq))` only works with `triggerMode = ALL_INTERNAL`, not with $(daq.params.triggerMode)."))
  end

  # force all calibration transfer functions to be read from disk
  for channelID in keys(daq.params.channels)
    if isa(channel(daq, channelID), DAQTxChannelParams)
      calibration(daq, channelID)
    elseif isa(channel(daq, channelID), DAQRxChannelParams)
      transferFunction(daq, channelID)
    end
  end

  # Restart the Red Pitayas if they do not answer
  daq.rpc = try
    connectCluster(daq)
  catch
    if isnothing(daq.controller) || !resetDAQ(daq.controller, daq)
      @error "The Red Pitayas of the DAQ `$(deviceID(daq))` did not answer within $(daq.params.connectTimeout), and the controller of the scanner cannot restart them."
      rethrow()
    end
    @info "The Red Pitayas of the DAQ `$(deviceID(daq))` did not answer within $(daq.params.connectTimeout) and were restarted; waiting $(daq.params.resetWaittime)."

    sleep(ustrip(u"s", daq.params.resetWaittime))
    connectCluster(daq)
  end

  switchOffLeftoverTrigger!(daq)

  if usesCounterTrigger(daq)
    counterTrigger_reset!(daq.rpc)
    counterTrigger_sourceType!(daq.rpc, daq.params.counterTriggerSourceType)
    counterTrigger_sourceChannel!(daq.rpc, daq.params.counterTriggerSourceChannel)
    DIODirection!(master(daq.rpc), daq.params.counterTriggerSourceChannel, DIO_IN)
    counterTrigger_enabled!(daq.rpc, true)
  end

  daq.present = true
end

# Connects to the Red Pitayas with the configured trigger mode; retries until `connectTimeout`
# has passed and then throws the last error
function connectCluster(daq::RedPitayaDAQ)
  deadline = time() + ustrip(u"s", daq.params.connectTimeout)
  waiting = false
  while true
    try
      return RedPitayaCluster(daq.params.ips, triggerMode = daq.params.triggerMode)
    catch e
      time() >= deadline && rethrow()
      waiting || @info "The Red Pitayas of the DAQ `$(deviceID(daq))` do not answer yet; retrying for up to $(daq.params.connectTimeout)." exception = e
      waiting = true
      sleep(1.0)
    end
  end
end

neededDependencies(::RedPitayaDAQ) = []
optionalDependencies(::RedPitayaDAQ) = [TxDAQController, SurveillanceUnit]

Base.close(daq::RedPitayaDAQ) = daq.rpc

channel(daq::RedPitayaDAQ, channelID::AbstractString) = daq.params.channels[channelID]

# Methods of RedPitayaDAQServer's functions, which also have methods for `RedPitayaCluster`
import RedPitayaDAQServer: decimation, decimation!

export decimation
decimation(daq::RedPitayaDAQ) = daq.decimation

export decimation!
function decimation!(daq::RedPitayaDAQ, decimation)
  if !(iseven(decimation) && 8 <= decimation <= 8192)
    throw(ScannerConfigurationError("The decimation has to be an even integer from 8 to 8192 for the Red Pitaya. Tried to set $decimation"))
  end
  daq.decimation = decimation
end

export usesCounterTrigger
usesCounterTrigger(daq::RedPitayaDAQ) = daq.params.useCounterTrigger

export referenceCounter
referenceCounter(daq::RedPitayaDAQ) = daq.referenceCounter

export referenceCounter!
referenceCounter!(daq::RedPitayaDAQ, referenceCounter) = daq.referenceCounter = referenceCounter

export presamples
presamples(daq::RedPitayaDAQ) = daq.presamples

export presamples!
presamples!(daq::RedPitayaDAQ, presamples) = daq.presamples = presamples

export counterTrigger_lastCounter
counterTrigger_lastCounter(daq::RedPitayaDAQ) = RedPitayaDAQServer.counterTrigger_lastCounter(daq.rpc)

#### Sequence ####
function setSequenceParams(daq::RedPitayaDAQ, sequence::Sequence)
  setRampingParams(daq, sequence)
  daq.acqPeriodsPerPatch = acqNumPeriodsPerPatch(sequence)
  acyclic = acyclicElectricalTxChannels(sequence)
  if length(acyclic) > 0
    setAcyclicParams(daq, acyclic)
  else
    setPeriodicParams(daq)
  end
end

function setRampingParams(daq::RedPitayaDAQ, sequence::Sequence)
  daq.rampingChannel = Set()
  # Create mapping from field to channel
  txChannels = [channel for channel in daq.params.channels if channel[2] isa TxChannelParams]
  idxMap = Dict{String, Union{Int64, Nothing}}()
  for channel in txChannels
    m = nothing
    idx = channel[2].channelIdx
    if channel[2] isa DAQTxChannelParams
      m = idx
    elseif channel[2] isa RedPitayaLUTChannelParams
      # Map to fast DAC
      if (idx -1) % 6 < 2
        m = Int64(idx - (ceil(idx/6) - 1) * 4)
      end
    end
    idxMap[channel[1]] = m
  end

  # Get max ramp time for each channel
  rampMap = Dict{Int64, Float64}()
  for field in fields(sequence)
    rampUp = ustrip(u"s", safeStartInterval(field))
    rampDown = ustrip(u"s", safeEndInterval(field))
    if rampUp != rampDown
      throw(ScannerConfigurationError("Field $(id(field)) has different ramp-up and ramp-down intervals which is not supported."))
    end
    if rampUp != 0.0
      for channel in electricalTxChannels(field)
        if !haskey(idxMap, id(channel))
          throw(ScannerConfigurationError("No tx channel defined for field channel $(id(channel))"))
        end
        idx = idxMap[id(channel)]
        if !isnothing(idx)
          rampMap[idx] = max(get(rampMap, idx, 0.0), rampUp)
        end
      end
    end
  end

  # Set ramp time per channel
  execute!(daq.rpc) do batch
    for (idx, val) in rampMap
      @add_batch batch rampingDAC!(daq.rpc, idx, val)
      @add_batch batch enableRamping!(daq.rpc, idx, true)
      push!(daq.rampingChannel, idx)
    end
  end
end

function setPeriodicParams(daq)
  # Atm sequences with no acyclic params have 1 period per patch -> periodsPerFrame patches
  # Alternative solution could be 1 patch per frame, but then measurements would again be multiples of frames
  # Or divide the frame in a number of patches based on the ramping time
  luts = Array{Union{Nothing, Array{Float64}}}(nothing, length(daq.rpc))
  enableLuts = Array{Union{Nothing, Array{Bool}}}(nothing, length(daq.rpc))
  for i = 1:length(daq.rpc)
    luts[i] = createEmptyLUT(periodsPerFrame(daq.rpc))
    enableLuts[i] = createEmptyEnable(periodsPerFrame(daq.rpc))
  end
  setSequenceParams(daq, luts, enableLuts)
end

function setAcyclicParams(daq, seqChannels::Vector{AcyclicElectricalTxChannel})
  luts = Array{Union{Nothing, Array{Float64}}}(nothing, length(daq.rpc))
  enableLuts = Array{Union{Nothing, Array{Bool}}}(nothing, length(daq.rpc))

  # Pair LUT/txSlow Channel with acyclic seq channel
  lutChannels = [channel for channel in daq.params.channels if channel[2] isa RedPitayaLUTChannelParams]
  channelMapping = []
  for channel in seqChannels
    index = findfirst(x-> id(channel) == x[1], lutChannels)
    if !isnothing(index)
      push!(channelMapping, (lutChannels[index][2], channel))
    else
      throw(ScannerConfigurationError("No txSlow Channel defined for Field channel $(id(channel))"))
    end
  end

  # Prepare base value & enable arrays
  emptyLUT = createEmptyLUT(seqChannels)
  emptyEnable = createEmptyEnable(seqChannels)
  # Insert each RP value & enable "values" into the respective arrays
  for rp in 1:length(daq.rpc)
    rpLut = copy(emptyLUT)
    rpEnable = copy(emptyEnable)
    start = (rp - 1) * 6 + 1
    currentPossibleChannels = collect(start:start+5)
    currentMapping = [(lut, seq) for (lut, seq) in channelMapping if lut.channelIdx in currentPossibleChannels]
    if !isempty(currentMapping)
      createLUT!(rpLut, start, currentMapping)
      createEnableLUT!(rpEnable, start, currentMapping)
    end
    luts[rp] = rpLut
    enableLuts[rp] = rpEnable
  end
  setSequenceParams(daq, luts, enableLuts)
end

# The Red Pitaya server updates the sequence values in software and cannot keep up with more than
# this many sequence steps per second.
const maxSequenceStepRate = 10e3

"""
    sequenceSamplesPerStep(samplesPerFrame, stepsPerRepetition)

Return the number of samples per sequence step such that `stepsPerRepetition` steps fill a frame
of `samplesPerFrame` samples exactly. Throw a `SequenceConfigurationError` if the frame cannot be
divided into steps of equal integer length.
"""
function sequenceSamplesPerStep(samplesPerFrame, stepsPerRepetition)
  samplesPerStep, remainder = divrem(samplesPerFrame, stepsPerRepetition)
  if remainder != 0
    throw(SequenceConfigurationError("A frame of $samplesPerFrame samples cannot be divided into " *
      "$stepsPerRepetition sequence steps of equal length (remainder $remainder samples)."))
  end
  return samplesPerStep
end

"""
    rampWaste(rampTime, timePerStep)

Return the time in seconds by which the whole sequence steps used for a ramp of `rampTime` seconds
exceed the ramp time.
"""
rampWaste(rampTime, timePerStep) = ceil(rampTime/timePerStep)*timePerStep - rampTime

"""
    rampOptimizationFactor(samplesPerStep, samplingRate, rampTime; maxStepRate = maxSequenceStepRate)

Return the factor by which sequence steps of `samplesPerStep` samples are subdivided to reduce the
time wasted per ramp of `rampTime` seconds (see [`rampWaste`](@ref)).

Only divisors `f > 1` of `samplesPerStep` are admissible, so that the subdivided steps still fill a
frame exactly, and only those for which the step rate `f*samplingRate/samplesPerStep` does not
exceed `maxStepRate`. The result is the smallest admissible divisor whose waste is at most
0.1 s; if there is none, it is the admissible divisor with the smallest waste. The
result is `1` if no admissible divisor wastes less time than the steps without subdivision.
"""
function rampOptimizationFactor(samplesPerStep, samplingRate, rampTime; maxStepRate = maxSequenceStepRate)
  timePerStep = samplesPerStep/samplingRate
  bestFactor = 1
  bestWaste = rampWaste(rampTime, timePerStep)
  maxFactor = min(samplesPerStep, floor(Int, maxStepRate*timePerStep))
  for f in 2:maxFactor
    samplesPerStep % f == 0 || continue
    waste = rampWaste(rampTime, timePerStep/f)
    if waste <= 0.1
      return f
    elseif waste < bestWaste
      bestFactor, bestWaste = f, waste
    end
  end
  return bestFactor
end

"""
    repeatSteps(lut, f)

Repeat every step (column) of `lut` `f` times; `nothing` stays `nothing`.
"""
repeatSteps(lut, f) = repeat(lut, inner = (1, f))
repeatSteps(::Nothing, f) = nothing

function setSequenceParams(daq::RedPitayaDAQ, luts::Vector{<:Union{Nothing, Array{Float64}}}, enableLuts::Vector{<:Union{Nothing, Array{Bool}}}, stepsPerRepetition::Int = div(periodsPerFrame(daq.rpc), daq.acqPeriodsPerPatch))
  if length(luts) != length(daq.rpc)
    throw(DimensionMismatch("$(length(luts)) LUTs do not match $(length(daq.rpc)) RedPitayas"))
  end
  if length(enableLuts) != length(daq.rpc)
    throw(DimensionMismatch("$(length(enableLuts)) enableLUTs do not match $(length(daq.rpc)) RedPitayas"))
  end
  # Restrict to sequences of equal length, not a requirement of RedPitayaDAQServer, but of MPIMeasurements for simplicity
  sizes = map(x-> size(x, 2) , filter(!isnothing, luts))
  if !isempty(sizes)
    if minimum(sizes) != maximum(sizes)
      throw(DimensionMismatch("LUTs do not have equal amount of steps"))
    end
  else
    @debug "There are no LUTs to set."
  end

  samplesPerStep = sequenceSamplesPerStep(samplesPerPeriod(daq.rpc) * periodsPerFrame(daq.rpc), stepsPerRepetition)

  rampingSteps = 0
  fractionSteps = 0
  # The ramping steps are part of the LUT sequences; without LUTs there is nothing to ramp
  if !isempty(daq.rampingChannel) && !isempty(sizes)
    result = execute!(daq.rpc) do batch
      for i in daq.rampingChannel
        @add_batch batch rampingDAC(daq.rpc, i)
      end
    end
    rampTime = maximum([maximum(filter(!isnothing, x)) for x in result])
    samplingRate = 125e6/decimation(daq)
    timePerStep = samplesPerStep/samplingRate
    waste = rampWaste(rampTime, timePerStep)
    if daq.params.allowRampTimeOptimization && waste > 0.1
      f = rampOptimizationFactor(samplesPerStep, samplingRate, rampTime)
      if f == 1
        @warn "The configured sequence steps waste $(waste)s per ramp up/down. The step size is not decreased, since no integer divisor of the $samplesPerStep samples per step reduces this waste at a step rate of at most $(maxSequenceStepRate) steps per second." maxlog=10
      else
        @warn "The configured sequence steps would waste $(waste)s per ramp up/down, decreasing the step size by a factor of $f to waste $(rampWaste(rampTime, timePerStep/f))s!" maxlog=10
        luts = repeatSteps.(luts, f)
        enableLuts = repeatSteps.(enableLuts, f)
        sizes = sizes .* f
        samplesPerStep = div(samplesPerStep, f)
        timePerStep = samplesPerStep/samplingRate
      end
    end
    rampingSteps = Int64(ceil(rampTime/timePerStep))
    fractionSteps = Int64(ceil(daq.params.rampingFraction * sizes[1]))
  end

  @debug "Set sequence params" samplesPerStep
  result = execute!(daq.rpc) do batch
    @add_batch batch samplesPerStep!(daq.rpc, samplesPerStep)
    @add_batch batch clearSequence!(daq.rpc)
    @add_batch batch samplesPerStep(daq.rpc)
  end
  if any(!=(samplesPerStep), result[3])
    error("The Red Pitayas report $(result[3]) samples per sequence step instead of the $samplesPerStep samples that were set.")
  end
  daq.samplesPerStep = samplesPerStep

  acqSeq = Array{AbstractSequence}(undef, length(daq.rpc))
  @sync for (i, rp) in enumerate(daq.rpc)
    @async begin
      lut = luts[i]
      enable = enableLuts[i]
      if !isnothing(lut)
        seqChan!(rp, size(lut, 1))
        rpSeq = rpSequence(daq.rpc[i], lut, enable, daq.acqNumFrames*daq.acqNumFrameAverages, daq.params.rampingMode, rampingSteps, fractionSteps)
        acqSeq[i] = rpSeq
        sequence!(rp, rpSeq)
      else
        # TODO What to do in this case, see maybe fill with zeros in other setSequenceParams
      end
    end
  end
  daq.acqSeq = isempty(acqSeq) ? nothing : acqSeq
end

function rpSequence(rp::RedPitaya, lut::Array{Float64}, enable::Union{Nothing, Array{Bool}}, repetitions::Integer, mode::RampingMode, rampingSteps, fractionSteps)
  seq = nothing
  if mode == NONE
    seq = RedPitayaDAQServer.ConstantRampingSequence(lut, repetitions, Float32(0.0), rampingSteps, enable)
  elseif mode == HOLD
    seq = RedPitayaDAQServer.HoldBorderRampingSequence(lut, repetitions, rampingSteps + fractionSteps, enable)
  elseif mode == STARTUP
    seq = RedPitayaDAQServer.StartUpSequence(lut, repetitions, rampingSteps + fractionSteps, fractionSteps, enable)
  else
    ScannerConfigurationError("Ramping mode $mode is not yet implemented.")
  end
  return seq
end

function createEmptyLUT(numValues::Integer)
  return zeros(Float32, 6, numValues)
end

function createEmptyLUT(seqChannels::Vector{AcyclicElectricalTxChannel})
  # Assumption: size of all lutValues is equal, checked during sending to RP
  # RedPitaya server bug for more than two channel atm
  return createEmptyLUT(size(values(seqChannels[1]), 1))
end

function createLUT!(lut::Array{Float32}, start, channelMapping)
  channelMapping = sort(channelMapping, by = x -> x[1].channelIdx)
  lutValues = []
  lutIdx = []
  for (lutChannel, seqChannel) in channelMapping
    push!(lutValues, ustrip.(u"V", values(seqChannel)))
    push!(lutIdx, lutChannel.channelIdx)
  end

  # Idx from 1 to 6
  lutIdx = (lutIdx.-start).+1
  # Fill skipped channels with 0.0, assumption: size of all lutValues is equal
  #lut = zeros(Float32, maximum(lutIdx), size(lutValues[1], 1))
  for (i, lutIndex) in enumerate(lutIdx)
    lut[lutIndex, :] = lutValues[i]
  end
  return lut
end

function createEmptyEnable(numValues::Integer)
  return ones(Bool, 6, numValues)
end

function createEmptyEnable(seqChannels::Vector{AcyclicElectricalTxChannel})
    # Assumption: size of all enableValues is equal, checked during sending to RP
    return createEmptyEnable(size(values(seqChannels[1]), 1))
end

function createEnableLUT!(enableLut::Array{Bool}, start, channelMapping)
  channelMapping = sort(channelMapping, by = x -> x[1].channelIdx)
  enableLutValues = []
  enableLutIdx = []
  for (lutChannel, seqChannel) in channelMapping
    tempValues = enableValues(seqChannel)
    push!(enableLutValues, tempValues)
    push!(enableLutIdx, lutChannel.channelIdx)
  end

  # Idx from 1 to 6
  enableLutIdx = (enableLutIdx .- start) .+ 1
  # Fill skipped channels with true, assumption: size of all enableLutValues is equal
  #enableLut = ones(Bool, maximum(enableLutIdx), size(enableLutValues[1], 1))
  for (i, enableLutIndex) in enumerate(enableLutIdx)
    enableLut[enableLutIndex, :] = enableLutValues[i]
  end
  return enableLut
end

function getTiming(daq::RedPitayaDAQ)
  # TODO How to signal end of sequences without any LUTs
  timing = seqTiming(daq.acqSeq[1])
  sampleTiming = (start=timing.start * daq.samplesPerStep, down=timing.down * daq.samplesPerStep, finish=timing.finish * daq.samplesPerStep)
  return sampleTiming
end

# Outside of the acquisition mode the write pointer stands still, so a wait on it would not end
currentSample(daq::RedPitayaDAQ) = daq.acquisitionMode ? currentWP(daq.rpc) : throw(SequenceNotRunningError(daq))

function rampDown(daq::RedPitayaDAQ)
  execute!(daq.rpc) do batch
    for idx in daq.rampingChannel
      @add_batch batch enableRampDown!(daq.rpc, idx, true)
    end
  end
  while !rampDownDone(daq.rpc)
    sleep(0.01)
  end
  return currentWP(daq.rpc)
end


function prepareProtocolSequences(base::Sequence, daq::RedPitayaDAQ; numPeriodsPerOffset::Int64 = 1)
  cpy = deepcopy(base)

  # Prepare offset sequences
  offsetVector = ProtocolOffsetElectricalChannel[]
  fieldMap = Dict{ProtocolOffsetElectricalChannel, MagneticField}()
  calibsize = Int64[]
  for field in cpy
    for channel in channels(field, ProtocolOffsetElectricalChannel)
      push!(offsetVector, channel)
      fieldMap[channel] = field
      push!(calibsize, length(values(channel)))
    end
  end

  stepfreq = 125e6/lcm(dfDivider(cpy))
  if stepfreq > maxSequenceStepRate
    if stepfreq/numPeriodsPerOffset > maxSequenceStepRate
      error("One period of the configured drivefield is only $(round(1/stepfreq*1e6,digits=4)) us long. To ensure that the RP can keep up with the offsets, please use a number of periods per offset that is a multiple of 50 and at least $(ceil(stepfreq/maxSequenceStepRate/50)*50)!")
    else
      if (numPeriodsPerOffset/50 != numPeriodsPerOffset÷50)
        error("One period of the configured drivefield is only $(round(1/stepfreq*1e6,digits=4)) us long. To ensure that the RP can keep up with the offsets, please use a number of periods per offset that is a multiple of 50!")
      else
        # if the DF period is shorter than 0.1ms (10kHz) we use 50 DF periods for every step, this allows us to use DF periods of up to 10kHz*50=500kHz and results in a worst case wait time inefficiency of 0.1ms*50 = 5ms
        # it would be poossible to use other numbers for periodsPerStep, but this will probably work best for both extremes
        periodsPerStep = 50
        stepfreq = stepfreq/periodsPerStep
      end
    end
  else
    # if a DF period is longer than 0.1ms we can just use a single step for every period, ensuring most efficient use of waittimes
    periodsPerStep = 1
  end

  stepsPerOffset = numPeriodsPerOffset÷periodsPerStep

  # Compute step duration
  stepduration = (1/stepfreq)

  @debug "prepareProtocolSequences: Stepduration: $stepduration, Stepfreq: $stepfreq"
  allSteps = nothing
  enables = nothing
  hbridges = nothing
  if any(x -> requireHBridge(x, daq), offsetVector)
    offsets, allSteps, enables, hbridges, permutation = prepareHSwitchedOffsets(offsetVector, daq, cpy, stepduration)
  else
    offsets, allSteps, enables, hbridges, permutation = prepareOffsets(offsetVector, daq, cpy, stepduration)
  end
  
  numOffsets = length(first(allSteps)[2])
  df = lcm(dfDivider(cpy))
  
  numMeasOffsets = length(permutation)
  numWaitOffsets = numOffsets-numMeasOffsets
  numPeriodsPerFrame = (numMeasOffsets * stepsPerOffset + numWaitOffsets) * periodsPerStep

  divider = df * numPeriodsPerFrame

  # offsets and permutation refer to offsets without multiple df per period and include every offset only once
  # We need to perform two operations:
  # 1. build an index mask that handles the repetition of offsets, such that offsets[mask] contains the desired repetitions of offsets (not the wait times)
  stepRepetition = collect(1:numOffsets)
  if numPeriodsPerOffset > 1

    stepRepetition = Int[]
    for i in 1:numOffsets
      if i in permutation # if offset i is a offset that should be saved
        append!(stepRepetition, repeat([i],stepsPerOffset)) # we have to repeat it by the amount of steps per Offset
      else
        push!(stepRepetition, i) # otherwise we just output it once
      end
    end

    # apply step repetition to permutation, every valid step is repeated stepsPerOffset times
    updatedPermutation = repeat(permutation, inner=stepsPerOffset)
    # to remove the repeated values, add 1 to all indizes starting from each value that is identical to its previous neighbor
    sortedIdx = sortperm(updatedPermutation)
    for i=2:length(updatedPermutation)
      if updatedPermutation[sortedIdx[i]] == updatedPermutation[sortedIdx[i-1]]
        updatedPermutation[sortedIdx[i:end]] .+= 1 
      end
    end
   
    offsets = offsets[stepRepetition,:]

    permutation = Int64[]
    for patch in updatedPermutation
      idx = (patch-1)*periodsPerStep+1:patch*periodsPerStep
      append!(permutation, idx)
    end

  end
  @debug "prepareProtocolSequences: Permutation after update" permutation offsets

  # Generate actual StepwiseElectricalChannel
  for (ch, steps) in allSteps
    stepwise = StepwiseElectricalChannel(id = id(ch), divider = divider, values = identity.(steps)[stepRepetition], enable = enables[ch][stepRepetition])
    fieldMap[ch][id(stepwise)] = stepwise

    # Generate H-Bridge channels
    if haskey(hbridges, ch)
      offsetChannel = channel(daq, id(ch))
      hbridgeChannels = id(offsetChannel.hbridge)
      hbridgeValues = hbridges[ch]
      for (i, hbridgeChannel) in enumerate(hbridgeChannels)
        hsteps = map(x -> x[i], hbridgeValues)
        hbridgeStepwise = StepwiseElectricalChannel(id = hbridgeChannel, divider = divider, values = hsteps[stepRepetition], enable = fill(true, length(stepRepetition)))
        fieldMap[ch][hbridgeChannel] = hbridgeStepwise
      end
    end
  end

  return cpy, permutation, offsets, calibsize, numPeriodsPerFrame
end

function prepareHSwitchedOffsets(offsetVector::Vector{ProtocolOffsetElectricalChannel}, daq::RedPitayaDAQ, seq::Sequence, stepduration)
  switchingIndices = findall(x->requireHBridge(x,daq), offsetVector)
  switchingChannel = offsetVector[switchingIndices]
  regularChannel = isempty(switchingChannel) ? offsetVector : offsetVector[filter(!in(switchingIndices), 1:length(offsetVector))]
  allSteps = Dict{ProtocolOffsetElectricalChannel, Vector{Any}}()
  allEnables = Dict{ProtocolOffsetElectricalChannel, Vector{Union{Bool, Missing}}}()
  validSteps = Union{Bool, Missing}[]

  # Prepare values with missing for h-bridge switch
  # Permute patches by considering quadrants. Use lower bits of number to encode permutations
  # for example 011 means channel 1 is disabled, channel 2 and 3 h-bridge is enabled
  for comb in 0:2^length(switchingChannel)-1
    quadrant = map(Bool, digits(comb, base = 2, pad=length(switchingChannel)))

    offsets = Vector{Vector{Any}}()

    # Same order here as in Iterators.flatten below
    for ch in regularChannel
      push!(offsets, values(ch))
    end
    for (i, isPositive) in enumerate(quadrant)
      push!(offsets, values(switchingChannel[i], isPositive))
    end

    orderedChannel = collect(Iterators.flatten((regularChannel, switchingChannel)))

    # For each quadrant we can generate the offsets individually
    quadrantSteps, couldPause, anySwitching, perm = prepareOffsetSwitches(offsets, orderedChannel, daq, stepduration)

    for (i, ch) in enumerate(orderedChannel[perm])
      steps = get(allSteps, ch, [])
      enables = get(allEnables, ch, Union{Bool, Missing}[])
      push!(steps, quadrantSteps[i]...)
      push!(enables, map(x-> channel(daq, id(ch)).switchEnable ? true : !x, couldPause[i])...)

      # If not at the end then add missing, here H-bridge switches will be inserted later
      if comb != 2^length(switchingChannel)-1
        push!(steps, missing)
        push!(enables, missing)
      end

      allSteps[ch] = steps
      allEnables[ch] = enables
    end

    # Steps are valid if no channel has a switch pause
    push!(validSteps, map(!, anySwitching)...)
    if comb != 2^length(switchingChannel)-1
      push!(validSteps, missing)
    end
  end

  # Compute switch timing
  deadTimes = map(x-> x.hbridge.deadTime, filter(x-> x.range == HBRIDGE, map(x->channel(daq, id(x)), offsetVector)))
  maxTime = maximum(map(ustrip, deadTimes))
  numSwitchPeriods = Int64(ceil(maxTime/stepduration))

  hbridges = prepareHBridgeLevels(allSteps, daq, numSwitchPeriods)

  # Set enable to false during hbridge switching
  for (ch, enables) in allEnables
    temp = Bool[]
    foreach(x-> ismissing(x) ? push!(temp, fill(false, numSwitchPeriods)...) : push!(temp, x), enables)
    allEnables[ch] = temp
  end

  # Likewise set valid to false during hbridge switching
  tempValid = Bool[]
  foreach(x-> ismissing(x) ? push!(tempValid, fill(false, numSwitchPeriods)...) : push!(tempValid, x), validSteps)
  validSteps = tempValid

  # Prepare H-Bridge pauses
  for (ch, steps) in allSteps
    temp = []
    # Add numSwitchPeriods 0 for every missing value
    foreach(x-> ismissing(x) ? push!(temp, fill(zero(eltype(steps[1])), numSwitchPeriods)...) : push!(temp, x), steps)
    allSteps[ch] = temp
  end

  # Generate offsets without permutation
  offsets = map(values, offsetVector)
  offsets = hcat(prepareOffsets(offsets, daq)...)
  # Map each offset combination to its original index
  offsetDict = Dict{Vector, Int64}()
  for (i, row) in enumerate(eachrow(offsets))
    offsetDict[row] = i
  end

  # Permute offsets
  # Sort patches according to their value in the index dictionary
  permoffsets = hcat(map(x-> allSteps[x], offsetVector)...)
  patchPermutation = sortperm(map(pair -> validSteps[pair[1]] ? offsetDict[identity(pair[2])] : typemax(Int64), enumerate(eachrow(permoffsets))))
  # Pause/switching patches are sorted to the end and need to be removed
  patchPermutation = patchPermutation[1:end-length(filter(!identity, validSteps))]

  # Remove (negative) sign from all channels with an h-bridge
  for (ch, steps) in filter(x->haskey(hbridges, x[1]), allSteps)
    allSteps[ch] = abs.(steps)
  end

  return permoffsets, allSteps, allEnables, hbridges, patchPermutation
end

function prepareOffsets(offsetVector::Vector{ProtocolOffsetElectricalChannel}, daq::RedPitayaDAQ, seq::Sequence, stepduration)
  allSteps = Dict{ProtocolOffsetElectricalChannel, Vector{Any}}()
  enables = Dict{ProtocolOffsetElectricalChannel, Vector{Bool}}()
  
  offsets = map(values, offsetVector)
  steps, couldPause, anySwitching, perm = prepareOffsetSwitches(offsets, offsetVector, daq, stepduration)
  validSteps = map(!, anySwitching)
  for (i, ch) in enumerate(offsetVector[perm])
    allSteps[ch] = steps[i]
    enables[ch] = map(x-> channel(daq, id(ch)).switchEnable ? true : !x, couldPause[i])
  end

  # Map each offset combination to its original index
  offsets = hcat(prepareOffsets(offsets, daq)...)
  offsetDict = Dict{Vector, Int64}()
  for (i, row) in enumerate(eachrow(offsets))
    offsetDict[row] = i
  end

  # Permute offsets
  # Sort patches according to their value in the index dictionary
  permoffsets = hcat(map(x-> allSteps[x], offsetVector)...)
  patchPermutation = sortperm(map(pair -> validSteps[pair[1]] ? offsetDict[identity(pair[2])] : typemax(Int64), enumerate(eachrow(permoffsets))))
  # Switching patches are sorted to the end and need to be removed
  patchPermutation = patchPermutation[1:end-length(filter(!identity, validSteps))]
  
  hbridges = prepareHBridgeLevels(allSteps, daq)
  # Remove (negative) sign from all channels with an h-bridge
  for (ch, steps) in filter(x->haskey(hbridges, x[1]), allSteps)
    allSteps[ch] = abs.(steps)
  end
  
  return permoffsets, allSteps, enables, hbridges, patchPermutation
end

function prepareHBridgeLevels(allSteps, daq::RedPitayaDAQ, switchSteps::Int64 = 0)
  hbridges = Dict{ProtocolOffsetElectricalChannel, Vector{Any}}()
  for ch in filter(ch -> channel(daq, id(ch)).range == HBRIDGE , keys(allSteps))
    offsetChannel = channel(daq, id(ch))
    steps = allSteps[ch]
    hsteps = []
    for (i, step) in enumerate(steps)
      if ismissing(step) # Assumes only one missing per switch and no missing at last index
        push!(hsteps, fill(level(offsetChannel.hbridge, steps[i + 1]), switchSteps)...)
      else
        push!(hsteps, level(offsetChannel.hbridge, step))
      end
    end
    hbridges[ch] = hsteps
  end
  return hbridges
end

function requireHBridge(offsetChannel::ProtocolOffsetElectricalChannel{T}, daq::RedPitayaDAQ) where T
  offsets = values(offsetChannel)
  ch = channel(daq, id(offsetChannel))
  if ch.range == BOTH
    return false
  elseif ch.range == HBRIDGE
    # Assumption protocol offset channel can only produce one sign change
    # Consider 0 to be "positive"
    first = offsets[1]
    last = offsets[end]
    return signbit(first) != signbit(last) && (!iszero(first) && !iszero(last))
  else
    error("Unexpected channel range")
  end
end

function prepareOffsetSwitches(offsets::Vector{Vector{T}}, channels::Vector{ProtocolOffsetElectricalChannel}, daq::RedPitayaDAQ, stepduration::Float64) where T
  switchSteps = Dict{ProtocolOffsetElectricalChannel, Int64}()
  for ch in channels
    daqChannel = channel(daq, id(ch))
    if !iszero(daqChannel.switchTime)
      switchSteps[ch] = Int64(ceil(ustrip(u"s", daqChannel.switchTime/stepduration)))
    end
  end

  if isempty(switchSteps)
    offsets = prepareOffsets(offsets, daq)
    return offsets, [fill(false, length(first(offsets))) for ch in channels], fill(false, length(first(offsets))), 1:length(channels)
  end

  # Sorting is not optimal, but allows us in the next step to consider pauses individually and not have to take max of all possible pauses at a point
  perm = sortperm(map(x-> haskey(switchSteps, x) ? switchSteps[x] : 0, channels))


  # The idea is to realize the following pattern for n-channel (shown with three: x, y, z)
  # A switch S_x means the next "proper" offset value is to be repeated S_x times, the amount of switch steps x requires
  # x_i means the i'th value of the x offsets
  # ()_i means loop the pattern in the bracket i times 

  # i = number of x offsets, j = # y offsets , k = # z offsets
  # x: (S_z - S_y (S_y - S_ x (S_x, x_i)_i)_j)_k 
  # x: (S_z - S_y (S_y - S_ x (S_x, y_j)_i)_j)_k
  # x: (S_z - S_y (S_y - S_ x (S_x, z_k)_i)_j)_k

  sortedOffsets = offsets[perm]
  sortedChannels = channels[perm]
  sortedSwitchSteps = map(ch -> get(switchSteps, ch, 0), sortedChannels)

  sortedOffsetsWithSwitches = []
  sortedCouldPause = []
  anyChannelSwitching = Bool[]

  # Each channel will add the same switch "pauses"
  # This array contains the precomputed S_x, S_y - S_x, ...,
  sortedLoopSteps = zeros(Int64, size(sortedSwitchSteps))
  previous = 0
  for (i, pause) in enumerate(sortedSwitchSteps)
    sortedLoopSteps[i] = pause - previous
    previous = pause
  end

  # The pattern will be constructed with a "nested" for loop.
  # However, the nesting depth depends on the number of channels. To make this generic to n-channel we will use CartesianIndices
  iterations = map(length, sortedOffsets)
  loop = CartesianIndices(Tuple(iterations))

  # Here we want to have a loop as follows (but generic for n-channels):
  # for ch in channels
  #   for k = 1:length(z)
  #     for j = 1:length(y)
  #       for i = 1:length(x)
  #         # ... create pattern
  for (channelIdx, channel) in enumerate(sortedChannels)
    offsetVec = sortedOffsets[channelIdx]
    resultOffsets = eltype(offsetVec)[] # Store the offsets of the current channel
    resultCouldPause = Bool[] # Store when the current channel doesn't need to send (i.e others switch and he doesn't yet)
    resultAnySwitching = Bool[] # Store when any channel is switching

    previous = CartesianIndex(Tuple(fill(-1, length(iterations)))) # This will be used to detect which index is currently "running"/changing
    for indices in loop
      value = offsetVec[indices[channelIdx]]

      # Apply (loop) switch steps for each changing index, i.e. an index that is not equal to its previous iteration value
      requiredSwitches = map(!, iszero.(Tuple(indices - previous)))

      # Compute how many switching "pauses" are to be inserted
      switches = 0
      switchIndices = findall(requiredSwitches)
      if !isempty(switchIndices)
        switches = sum(sortedLoopSteps[findall(requiredSwitches)])
      end
      # If the current channel is switching, we need to subtract that from couldPause
      ownSwitches = in(channelIdx, switchIndices) ? sortedSwitchSteps[channelIdx] : 0

      # + 1 is for the actual offset
      push!(resultOffsets, fill(value, 1 + switches)...)
      push!(resultCouldPause, vcat(fill(true, switches - ownSwitches), fill(false, 1 + ownSwitches))...)

      # anySwitching only needs to be computed once
      if isempty(anyChannelSwitching)
        push!(resultAnySwitching, push!(fill(true, switches), false)...)
      end

      previous = indices
    end
    
    push!(sortedOffsetsWithSwitches, resultOffsets)
    push!(sortedCouldPause, resultCouldPause)
    if isempty(anyChannelSwitching)
      anyChannelSwitching = resultAnySwitching
    end
  end

  return sortedOffsetsWithSwitches, sortedCouldPause, anyChannelSwitching, perm
end

function prepareOffsets(offsetVectors::Vector{Vector{T}}, daq::RedPitayaDAQ) where T
  result = Vector{Vector{Any}}()
  inner = 1
  numOffsets = prod(length.(offsetVectors))
  for offsets in offsetVectors
    outer = div(numOffsets, inner * length(offsets))
    steps = repeat(offsets, inner = inner, outer = outer)
    inner*=length(offsets)
    push!(result, steps)
  end
  return map(x -> identity.(x), result) # Improve typing from Vector{Vector{Any}}
end


#### Producer/Consumer ####
mutable struct RedPitayaAsyncBuffer <: AsyncBuffer
  samples::Union{Matrix{Int16}, Nothing}
  performance::Vector{Vector{PerformanceData}}
  target::StorageBuffer
  daq::RedPitayaDAQ
end
AsyncBuffer(buffer::StorageBuffer, daq::RedPitayaDAQ) = RedPitayaAsyncBuffer(nothing, Vector{Vector{PerformanceData}}(undef, 1), buffer, daq)

channelType(daq::RedPitayaDAQ) = SampleChunk

function push!(buffer::RedPitayaAsyncBuffer, chunk)
  samples = chunk.samples
  perfs = chunk.performance
  push!(buffer.performance, perfs)
  if !isnothing(buffer.samples)
    buffer.samples = hcat(buffer.samples, samples)
  else
    buffer.samples = samples
  end
  for (i, p) in enumerate(perfs)
    if p.status.overwritten || p.status.corrupted
      error("Red Pitaya $i of the DAQ `$(deviceID(buffer.daq))` lost data (overwritten: $(p.status.overwritten), corrupted: $(p.status.corrupted)).")
    end
    if p.status.stepsLost
      @warn "RedPitaya $i lost sequence steps"
    end
  end
  frames = convertSamplesToFrames!(buffer)
  if !isnothing(frames)
    return push!(buffer.target, frames)
  else
    return nothing
  end
end
sinks!(buffer::RedPitayaAsyncBuffer, sinks::Vector{SinkBuffer}) = sinks!(buffer.target, sinks)

function frameAverageBufferSize(daq::RedPitayaDAQ, frameAverages)
  return samplesPerPeriod(daq.rpc), length(daq.rxChanIDs), periodsPerFrame(daq.rpc), frameAverages
end

function streamRxData!(channel::Channel, daq::RedPitayaDAQ, numFrames)
  # TODO How to signal end of sequences without any LUTs
  timing = nothing
  if !isnothing(daq.acqSeq)
    timing = getTiming(daq)
  end

  samplesPerFrame = samplesPerPeriod(daq.rpc) * periodsPerFrame(daq.rpc)
  startSample = timing.start
  samplesToRead = samplesPerFrame * numFrames
  chunkSize = Int(ceil(0.1 * (125e6/decimation(daq))))

  rpu = daq.rpc
  if !isnothing(daq.rpv)
    rpu = daq.rpv
  end

  # Start pipeline
  @debug "Pipeline started"
  try
    @debug "Producer:" currentWP(daq.rpc)
    readSamples(rpu, startSample, samplesToRead, channel, chunkSize = chunkSize)
  catch e
    @info "Attempting reconnect to reset pipeline"
    daq.rpc = RedPitayaCluster(daq.params.ips; triggerMode=daq.params.triggerMode)
    switchOffLeftoverTrigger!(daq)
    daq.rpv = nothing
    rethrow(e)
  end
  @debug "Pipeline finished"
  return nothing
end


function convertSamplesToFrames!(buffer::RedPitayaAsyncBuffer)
  daq = buffer.daq
  unusedSamples = buffer.samples
  samples = buffer.samples
  frames = nothing
  samplesPerFrame = samplesPerPeriod(daq.rpc) * periodsPerFrame(daq.rpc)
  samplesInBuffer = size(samples)[2]
  framesInBuffer = div(samplesInBuffer, samplesPerFrame)

  if framesInBuffer > 0
      samplesToConvert = view(samples, :, 1:(samplesPerFrame * framesInBuffer))
      chan = numChan(daq.rpc)
      rpu = daq.rpc
      if !isnothing(daq.rpv)
        rpu = daq.rpv
        chan = numChan(daq.rpv)
      end
      frames = convertSamplesToFrames(rpu, samplesToConvert, chan, samplesPerPeriod(daq.rpc), periodsPerFrame(daq.rpc), framesInBuffer, daq.acqNumAverages, 1)
      if (samplesPerFrame * framesInBuffer) + 1 <= samplesInBuffer
          unusedSamples = samples[:, (samplesPerFrame * framesInBuffer) + 1:samplesInBuffer]
      else
        unusedSamples = nothing
      end
  end

  buffer.samples = unusedSamples
  return frames
end

# The frames contain the channels of the cluster view if there is one
function frameChannelIndices(daq::RedPitayaDAQ, channelIDs)
  idx = channelIdx(daq, channelIDs)
  return isnothing(daq.rpv) ? idx : map(x -> clusterToView(daq.rpv, x), idx)
end
rxChannelIndicesMeasurement(daq::RedPitayaDAQ) = frameChannelIndices(daq, daq.rxChanIDs)
rxChannelIndicesReference(daq::RedPitayaDAQ) = frameChannelIndices(daq, daq.refChanIDs)

#### Tx and Rx
function setup(daq::RedPitayaDAQ, sequence::Sequence)
  softwareTrigger!(daq, false)
  enterConfigurationMode(daq)
  setupRx(daq, sequence)
  sequenceVolt = applyForwardCalibration(sequence, daq)
  setupTx(daq, sequenceVolt)
  prepareTx(daq, sequenceVolt)
  setSequenceParams(daq, sequenceVolt)
end

function setupTx(daq::RedPitayaDAQ, sequence::Sequence)
  @debug "Setup tx"
  
  periodicChannels = periodicElectricalTxChannels(sequence)

  if any([length(component.amplitude) > 1 for channel in periodicChannels for component in periodicElectricalComponents(channel)])
    error("The Red Pitaya DAQ cannot work with more than one period in a frame or frequency sweeps yet.")
  end

  # Iterate over sequence(!) channels
  execute!(daq.rpc) do batch
    baseFreq = txBaseFrequency(sequence)
    for channel in periodicChannels
      setupTxChannel!(batch, daq, channel, baseFreq)
    end
  end
end
function setupTxChannel(daq::RedPitayaDAQ, channel::PeriodicElectricalChannel, baseFreq)
  execute!(daq.rpc) do batch
    setupTxChannel!(batch, daq, channel, baseFreq)
  end
end
function setupTxChannel!(batch::ScpiBatch, daq::RedPitayaDAQ, channel::PeriodicElectricalChannel, baseFreq)

  for (idx, component) in enumerate(periodicElectricalComponents(channel)) # in the future add the SweepElectricalComponents as well
    setupTxComponent!(batch, daq, channel, component, idx, baseFreq)
  end
  
  awgComps = arbitraryElectricalComponents(channel) 
  if length(awgComps) > 1
    throw(SequenceConfigurationError("The channel with the ID $(id(channel)) defines more than one arbitrary electrical component, which is not supported."))
  elseif length(awgComps) == 1
    setupTxComponent!(batch, daq, channel, awgComps[1], 0, baseFreq)
  end

end

function setupTxComponent(daq::RedPitayaDAQ, channel::PeriodicElectricalChannel, component, componentIdx, baseFreq)
  execute!(daq.rpc) do batch
    setupTxComponent!(batch, daq, channel, component, componentIdx, baseFreq)
  end
end
function setupTxComponent!(batch::ScpiBatch, daq::RedPitayaDAQ, channel::PeriodicElectricalChannel, component::Union{PeriodicElectricalComponent, SweepElectricalComponent}, componentIdx, baseFreq)
  if componentIdx > 3
    throw(SequenceConfigurationError("The channel with the ID `$(id(channel))` defines more than three fixed waveform components, this is more than what the RedPitaya offers. Use an arbitrary waveform if a fourth is necessary."))
  end
  channelIdx_ = channelIdx(daq, id(channel)) # Get index from scanner(!) channel
  freq = ustrip(u"Hz", baseFreq) / divider(component)
  @add_batch batch frequencyDAC!(daq.rpc, channelIdx_, componentIdx, freq)
  waveform_ = uppercase(fromWaveform(waveform(component)))
  if !isWaveformAllowed(daq, id(channel), waveform(component))
    throw(SequenceConfigurationError("The channel with the ID `$(id(channel))` "*
                                   "defines a waveform of $waveform_, but the scanner channel does not allow this."))
  end
  @add_batch batch signalTypeDAC!(daq.rpc, channelIdx_, componentIdx, waveform_)
end
function setupTxComponent!(batch::ScpiBatch, daq::RedPitayaDAQ, channel::PeriodicElectricalChannel, component::ArbitraryElectricalComponent, componentIdx, baseFreq)
  channelIdx_ = channelIdx(daq, id(channel)) # Get index from scanner(!) channel
  freq = ustrip(u"Hz", baseFreq) / divider(component)
  # AWG is always fourth component
  @add_batch batch frequencyDAC!(daq.rpc, channelIdx_, 4, freq)
  waveform_ = uppercase(fromWaveform(waveform(component)))
  if !isWaveformAllowed(daq, id(channel), waveform(component))
    throw(SequenceConfigurationError("The channel with the ID `$(id(channel))` "*
                                   "defines a waveform of $waveform_, but the scanner channel does not allow this."))
  end
  # Waveform is set together with amplitudes for arbitrary waveforms
end

function _setupRx(daq::RedPitayaDAQ, samplesPerPeriod, periodsPerFrame)
  @debug "Setup rx"
  decimation!(daq.rpc, decimation(daq)) # Only command with network communication here
  samplesPerPeriod!(daq.rpc, samplesPerPeriod)
  periodsPerFrame!(daq.rpc, periodsPerFrame)
end

function setupRx(daq::RedPitayaDAQ, sequence::Sequence)
  @assert txBaseFrequency(sequence) == 125.0u"MHz" "The base frequency is fixed for the Red Pitaya "*
  "and must thus be 125 MHz and not $(txBaseFrequency(sequence))."

  decimation_ = rxDecimation(sequence)
  decimation!(daq, decimation_)

  daq.acqNumFrames = acqNumFrames(sequence)
  daq.acqNumFrameAverages = acqNumFrameAverages(sequence)
  daq.acqNumAverages = acqNumAverages(sequence)

  daq.rxChanIDs = []
  for channel in rxChannels(sequence)
    push!(daq.rxChanIDs, id(channel))
  end

  # TODO possibly move some of this into abstract daq
  daq.refChanIDs = []
  txChannels = [channel[2] for channel in daq.params.channels if channel[2] isa DAQTxChannelParams]
  daq.refChanIDs = unique(filter!(!isnothing, feedbackChannelID.(txChannels)))

  # Construct view to save bandwidth
  rxIDs = sort(union(channelIdx(daq, daq.rxChanIDs), channelIdx(daq, daq.refChanIDs)))
  selection = [false for i = 1:length(daq.rpc)]
  for i in map(x->div(x -1, 2) + 1, rxIDs)
    @debug "setupRx: Adding RP id $i to cluster view"
    selection[i] = true
  end
  daq.rpv = RedPitayaClusterView(daq.rpc, selection)

  _setupRx(daq, rxNumSamplesPerPeriod(sequence) * daq.acqNumAverages, acqNumPeriodsPerFrame(sequence))
end
function setupRx(daq::RedPitayaDAQ, decimation, numSamplesPerPeriod, numPeriodsPerFrame, numFrames; numFrameAverage=1, numAverages=1)
  decimation!(daq, decimation)
  daq.acqNumFrames = numFrames
  daq.acqNumFrameAverages = numFrameAverage
  daq.acqNumAverages = numAverages
  daq.rpv = nothing
  _setupRx(daq, numSamplesPerPeriod * daq.acqNumAverages, numPeriodsPerFrame)
end

export enableCounterTrigger!
"""
    enableCounterTrigger!(daq::RedPitayaDAQ)

Use the counter trigger in the next trigger window: the sequence starts once the counter at the
configured source channel reaches `referenceCounter(daq)`. Only effective with an internal trigger.
"""
enableCounterTrigger!(daq::RedPitayaDAQ) = daq.counterTriggerRequested = true

function enterAcquisitionMode(daq::RedPitayaDAQ)
  if daq.counterTriggerRequested
    counterTrigger_enabled!(daq.rpc, true)
    counterTrigger_referenceCounter!(daq.rpc, daq.referenceCounter)
    counterTrigger_presamples!(daq.rpc, daq.presamples)
  else
    counterTrigger_enabled!(daq.rpc, false)
  end
  serverMode!(daq.rpc, ACQUISITION)
  daq.acquisitionMode = true
end

function softwareTrigger!(daq::RedPitayaDAQ, on::Bool)
  if on
    # Without the rising edge the sequence does not start at the trigger
    masterTrigger(daq.rpc) && error("The master trigger of the DAQ `$(deviceID(daq))` is already on.")
    masterTrigger!(daq.rpc, true) || error("The DAQ `$(deviceID(daq))` did not switch the master trigger on.")
    if daq.counterTriggerRequested
      @info "Arming trigger"
      counterTrigger_arm!(daq.rpc)
    end
    @debug "Started tx"
  elseif masterTrigger(daq.rpc)
    masterTrigger!(daq.rpc, false) && # only deactivate trigger if it is currently active
      error("The DAQ `$(deviceID(daq))` did not switch the master trigger off (server mode $(serverMode(daq.rpc))).")
  end
end

# A new `RedPitayaCluster` puts the servers into configuration mode, in which they refuse
# `RP:TRIGger`. A master trigger that a lost connection or a crashed session left on is
# switched off from acquisition mode; with the trigger on, the next sequence would not start
# at the trigger.
function switchOffLeftoverTrigger!(daq::RedPitayaDAQ)
  masterTrigger(daq.rpc) || return
  @warn "The master trigger of the DAQ `$(deviceID(daq))` was still on and is switched off."
  serverMode!(daq.rpc, ACQUISITION)
  masterTrigger!(daq.rpc, false) &&
    error("The DAQ `$(deviceID(daq))` did not switch the leftover master trigger off (server mode $(serverMode(daq.rpc))).")
  serverMode!(daq.rpc, CONFIGURATION)
  serverMode(daq.rpc) == CONFIGURATION ||
    error("The DAQ `$(deviceID(daq))` did not return to configuration mode after switching the master trigger off.")
  return
end

triggerSource(daq::RedPitayaDAQ) = daq.params.triggerMode == ALL_INTERNAL ? :internal : :external

sampleRate(daq::RedPitayaDAQ) = 125.0u"MHz" / decimation(daq)

function enterConfigurationMode(daq::RedPitayaDAQ)
  # Connections closed by `interruptProducer`; the server keeps its FPGA settings, the next
  # `setup` sets sequence and calibration
  RedPitayaDAQServer.connect(daq.rpc)
  execute!(daq.rpc) do batch
    @add_batch batch serverMode!(daq.rpc, CONFIGURATION)
    for channel in 1:2*length(daq.rpc)
      @add_batch batch enableRamping!(daq.rpc, channel, false)
    end
  end
  clearTx!(daq)

  # We just always make sure to disable the counter trigger
  counterTrigger_enabled!(daq.rpc, false)
  daq.counterTriggerRequested = false
  daq.acquisitionMode = false

  @debug "Stopped tx"
end

# Closing the sockets is the only way to end a blocking read on the data socket
function interruptProducer(daq::RedPitayaDAQ)
  for rp in daq.rpc
    if rp.isConnected
      close(rp.socket)
      close(rp.dataSocket)
      rp.isConnected = false
    end
  end
end

function clearTx!(daq::RedPitayaDAQ)
  execute!(daq.rpc) do batch
    for channel = 1:2*length(daq.rpc)
      for comp = 1:4
        @add_batch batch amplitudeDAC!(daq.rpc, channel, comp, 0.0)
      end
      @add_batch batch offsetDAC!(daq.rpc, channel, 0.0)
    end
  end
end

function prepareControl(daq::RedPitayaDAQ, seq::Sequence)
  clearSequence!(daq.rpc)
  setRampingParams(daq, seq)
end

function prepareTx(daq::RedPitayaDAQ, sequence::Sequence)
  softwareTrigger!(daq, false)
  enterConfigurationMode(daq)
  allAmps  = Dict{String, Vector{typeof(1.0u"V")}}()
  allPhases = Dict{String, Vector{typeof(1.0u"rad")}}()
  allAwg = Dict{String, Vector{typeof(1.0u"V")}}()
  allOffsets = Dict{String, typeof(1.0u"V")}()
  for channel in periodicElectricalTxChannels(sequence)
    name = id(channel)
    # This should set all unused components to zero, but what about unused channels?
    amps = zeros(typeof(1.0u"V"), 3)
    phases = zeros(typeof(1.0u"rad"), 3)
    wave = zeros(typeof(1.0u"V"), 2^14)
    for (i,comp) in enumerate(periodicElectricalComponents(channel))
      # Length check < 3 happens in setupTx already
      amps[i] = amplitude(comp)
      phases[i] = phase(comp)
    end
    # Length check < 1 happens in setupTx already
    comps = arbitraryElectricalComponents(channel)
    if length(comps)==1
      wave = scaledValues(comps[1])
    end

    allAwg[name] = wave
    allAmps[name] = amps
    allPhases[name] = phases
    allOffsets[name] = offset(channel)
  end
  @debug "prepareTx: Outputting the following offsets, amplitudes and phases:" allOffsets allAmps allPhases awg=lineplot(1:2^14,ustrip.(u"V",hcat(collect(Base.values(allAwg))...)),ylabel="AWG / V", name=collect(Base.keys(allAwg)), canvas=DotCanvas, border=:ascii, height=10, xlim=(1,2^14))
  setTxParams(daq, allOffsets, allAmps, allPhases, allAwg)
end

"""
    setTxParams(daq::RedPitayaDAQ, offsets, amplitudes, phases, awg=nothing)

Set the offset, the amplitudes and phases of the sinusoidal components and the arbitrary
waveform (AWG) of the selected Tx channels.

`amplitudes` and `phases` are dictionaries of vectors, since every channel referenced by the
dictionary's key can have a different number of components. A `nothing` component or
`awg = nothing` leaves the corresponding value on the device unchanged.

Before anything is sent, `checkTxLimits` verifies the
combined worst-case voltage of every channel against its `limitPeak`.
"""
function setTxParams(daq::RedPitayaDAQ, offsets::Dict{String,Float32},amplitudes::Dict{String, Vector{Union{Float32, Nothing}}}, phases::Dict{String, Vector{Union{Float32, Nothing}}}, awg::Union{Dict{String, Vector{Float32}}, Nothing} = nothing)
  checkTxLimits(daq, offsets, amplitudes, awg)
  execute!(daq.rpc) do batch
    setTxParamsOffsets(daq, batch, offsets)
    setTxParamsAmplitudes(daq, batch, amplitudes)
    setTxParamsPhases(daq, batch, phases)
  end
  setTxParamsArbitrary(daq, awg)
end

"""
    checkTxLimits(daq, offsets, amplitudes, awg)

Throw an `ArgumentError` unless, for every channel appearing in `offsets`, `amplitudes` or
`awg`, the worst-case output voltage

    abs(offset) + sum(abs, amplitudes) + maximum(abs, awg)

is finite and strictly below the channel's `limitPeak`. All values are in volts. Missing
entries count as zero.

The check only knows the values passed to it. A `nothing` amplitude or a missing AWG means
"leave the value on the device unchanged"; the value that remains on the device is not known
here and does not enter the sum, so a partial update is only checked against the values it
sets.
"""
function checkTxLimits(daq::AbstractDAQ, offsets::AbstractDict, amplitudes::AbstractDict, awg::Union{AbstractDict, Nothing})
  channelIDs = union(keys(offsets), keys(amplitudes), isnothing(awg) ? () : keys(awg))
  for channelID in channelIDs
    offset_ = abs(get(offsets, channelID, 0))
    amplitudes_ = sum(a -> isnothing(a) ? 0 : abs(a), get(amplitudes, channelID, ()); init=0)
    awg_ = isnothing(awg) ? 0 : maximum(abs, get(awg, channelID, ()); init=0)
    worstCase = offset_ + amplitudes_ + awg_
    limit = ustrip(u"V", limitPeak(daq, channelID))
    if !isfinite(worstCase)
      throw(ArgumentError("The Tx values for channel `$channelID` are not finite: |offset| = $offset_ V, " *
        "sum of |amplitudes| = $amplitudes_ V, max |AWG| = $awg_ V. Nothing was sent to the DAQ."))
    end
    if !(worstCase < limit)
      throw(ArgumentError("The worst-case Tx voltage on channel `$channelID` is $worstCase V " *
        "(|offset| = $offset_ V + sum of |amplitudes| = $amplitudes_ V + max |AWG| = $awg_ V), " *
        "which is not below the channel's limit of $limit V. Nothing was sent to the DAQ."))
    end
  end
  return nothing
end

# The following functions send their values without checking the voltage limits;
# `setTxParams` checks the combined values of all of them first.
function setTxParamsOffsets(daq::RedPitayaDAQ, batch::ScpiBatch, offsets::Dict{String, Float32})
  for (channelID, offset) in offsets
    @add_batch batch offsetDAC!(daq.rpc, channelIdx(daq, channelID), offset)
  end
end

function setTxParamsAmplitudes(daq::RedPitayaDAQ, batch::ScpiBatch, amplitudes::Dict{String, Vector{Union{Float32, Nothing}}})
  for (channelID, components_) in amplitudes
    for (componentIdx, amplitude_) in enumerate(components_)
      if !isnothing(amplitude_)
        @add_batch batch amplitudeDAC!(daq.rpc, channelIdx(daq, channelID), componentIdx, amplitude_)
      end
    end
  end
end
function setTxParamsPhases(daq::RedPitayaDAQ, batch::ScpiBatch, phases::Dict{String, Vector{Union{Float32, Nothing}}})
  for (channelID, components_) in phases
    for (componentIdx, phase_) in enumerate(components_)
      if !isnothing(phase_)
        @add_batch batch phaseDAC!(daq.rpc, channelIdx(daq, channelID), componentIdx, phase_)
      end
    end
  end
end
function setTxParamsFrequencies(daq::RedPitayaDAQ, batch::ScpiBatch, freqs::Dict{String, Vector{Union{Float32, Nothing}}})
  for (channelID, components_) in freqs
    for (componentIdx, freq_) in enumerate(components_)
      if !isnothing(freq_)
        @add_batch batch frequencyDAC!(daq.rpc, channelIdx(daq, channelID), componentIdx, freq_)
      end
    end
  end
end
function setTxParamsArbitrary(daq::RedPitayaDAQ, awgs::Dict{String, Vector{Float32}})
  for (channelID, wave) in awgs
    waveformDAC!(daq.rpc, channelIdx(daq, channelID), wave)
  end
end
function setTxParamsArbitrary(daq::RedPitayaDAQ, awg::Nothing)
  # NOP
end

function setTxParams(daq::RedPitayaDAQ, offsets::Dict{String, typeof(1.0u"V")},amplitudes::Dict{String, Vector{typeof(1.0u"V")}}, phases::Dict{String, Vector{typeof(1.0u"rad")}}, awg::Union{Dict{String, Vector{typeof(1.0u"V")}}, Nothing} = nothing; convolute=true)
  amplitudesFloat = Dict{String, Vector{Union{Float32, Nothing}}}()
  phasesFloat = Dict{String, Vector{Union{Float32, Nothing}}}()
  offsetsFloat = Dict{String, Float32}()
  awgFloat = nothing
  for (id, offset) in offsets
    offsetsFloat[id] = ustrip(u"V", offset)
  end
  for (id, amps) in amplitudes
    amplitudesFloat[id] = map(x-> isnothing(x) ? nothing : ustrip(u"V", x), amps)
  end
  for (id, phs) in phases
    phasesFloat[id] =  map(x-> isnothing(x) ? nothing : ustrip(u"rad", x), phs)
  end
  if !isnothing(awg)
    awgFloat = Dict{String, Vector{Float32}}()
    for (id, wave) in awg
      awgFloat[id] = map(x-> ustrip(u"V", x), wave)
    end
  end
  setTxParams(daq, offsetsFloat, amplitudesFloat, phasesFloat, awgFloat)
end

currentPeriod(daq::RedPitayaDAQ) = RedPitayaDAQServer.currentPeriod(daq.rpc)

# Frames of the cluster view if there is one, as `RedPitayaAsyncBuffer` passes them on
function readData(daq::RedPitayaDAQ, startFrame::Integer, numFrames::Integer)
  rpu = isnothing(daq.rpv) ? daq.rpc : daq.rpv
  samplesPerFrame = samplesPerPeriod(daq.rpc) * periodsPerFrame(daq.rpc)
  wpStart = getTiming(daq).start + (startFrame - 1) * samplesPerFrame
  rpInfo = RPInfo([RPPerformance(PerformanceData[]) for _ in 1:length(rpu)])
  samples = readSamples(rpu, wpStart, numFrames * samplesPerFrame; rpInfo)
  for (i, performance) in enumerate(rpInfo.performances), p in performance.data
    if p.status.overwritten || p.status.corrupted
      error("Red Pitaya $i of the DAQ `$(deviceID(daq))` lost data while reading the frames $startFrame to $(startFrame + numFrames - 1).")
    end
  end
  return convertSamplesToFrames(rpu, samples, numChan(rpu), samplesPerPeriod(daq.rpc), periodsPerFrame(daq.rpc), numFrames, daq.acqNumAverages, 1)
end

numFramesToRead(daq::RedPitayaDAQ) = daq.acqNumFrames * daq.acqNumFrameAverages

"""
    periodsAsFrames!(daq::RedPitayaDAQ)

After `setup`, deliver every drive-field period as a frame of its own. Returns the number of
periods per frame of the set-up sequence; [`numFramesToRead`](@ref) grows by this factor.
"""
function periodsAsFrames!(daq::RedPitayaDAQ)
  numPeriods = periodsPerFrame(daq.rpc)
  _setupRx(daq, samplesPerPeriod(daq.rpc), 1)
  daq.acqNumFrames *= numPeriods
  return numPeriods
end

numTxChannelsTotal(daq::RedPitayaDAQ) = numChan(daq.rpc)
numRxChannelsTotal(daq::RedPitayaDAQ) = numChan(daq.rpc)
numTxChannelsActive(daq::RedPitayaDAQ) = numChan(daq.rpc) #TODO: Currently, all available channels are active
numComponentsMax(daq::RedPitayaDAQ) = 4


######## OLD #########
function disconnect(daq::RedPitayaDAQ)
  RedPitayaDAQServer.disconnect(daq.rpc)
end
