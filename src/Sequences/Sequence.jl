include("Waveform.jl")
include("TxChannel.jl")
include("MagneticField.jl")
include("Acquisition.jl")


export GeneralSettings
Base.@kwdef struct GeneralSettings
  "Name of the sequence to identify it."
  name::AbstractString
  "Description of the sequence."
  description::AbstractString
  "The scanner targeted by the sequence."
  targetScanner::AbstractString
  "Base frequency for all channels. Mechanical channels are synchronized
  with the electrical ones by referencing the time required for the movement
  against this frequency. Please note that the latter has uncertainties."
  baseFrequency::typeof(1.0u"Hz")
end

export Sequence
"""
Description of a sequence that can be run by a scanner.

The sequence can either be continuous or triggered. Triggered in
this context means that the acquisition is done on a certain event,
e.g. the move of a robot. The sweeping of frequencies or movement points
can also be done in a triggered or continuous fashion.
"""
Base.@kwdef struct Sequence
  "General settings/description of the sequence"
  general::GeneralSettings

  "Magnetic fields defined by the sequence."
  fields::Vector{MagneticField}

  "Settings for the acquisition."
  acquisition::AcquisitionSettings
end

# Indexing Interface
length(seq::Sequence) = length(fields(seq))
function getindex(seq::Sequence, index::Integer)
  1 <= index <= length(seq) || throw(BoundsError(fields(seq), index))
  return fields(seq)[index]
end
function getindex(seq::Sequence, index::String)
  for channel in seq
    if id(channel) == index
      return channel
    end
  end
  throw(KeyError(index))
end
setindex!(seq::Sequence, field::MagneticField, i::Integer) = fields(seq)[i] = field
function setindex!(seq::Sequence, field::MagneticField, i::String)
  for (index, f) in enumerate(fields(seq))
    if id(f) == i
      return setindex!(seq, field, index)
    end
  end
  push!(seq, field)
end
firstindex(seq::Sequence) = start_(seq)
lastindex(seq::Sequence) = length(seq)
keys(seq::Sequence) = map(id, seq)
haskey(seq::Sequence, key) = in(key, keys(seq))

# Iterable Interface
start_(seq::Sequence) = 1
next_(seq::Sequence,state) = (seq[state],state+1)
done_(seq::Sequence,state) = state > length(seq)
iterate(seq::Sequence, s=start_(seq)) = done_(seq, s) ? nothing : next_(seq, s)

push!(seq::Sequence, field::MagneticField) = push!(fields(seq), field)
pop!(seq::Sequence) = pop!(fields(seq))
empty!(seq::Sequence) = empty!(fields(seq))
deleteat!(seq::Sequence, i) = deleteat!(fields(seq), i)
function delete!(seq::Sequence, index::String)
  idx = findfirst(isequal(index), map(id, seq))
  isnothing(idx) ? throw(KeyError(index)) : deleteat!(seq, idx)
end

function Sequence(filename::AbstractString)
  return sequenceFromTOML(filename)
end

function toDict!(dict, seq::Sequence)
  dict["General"] = toDict(seq.general)
  dict["Fields"] = toDict(seq.fields)
  dict["Acquisition"] = toDict(seq.acquisition)
  return dict
end

export sequenceFromTOML
function sequenceFromTOML(filename::AbstractString)
  sequenceDict = TOML.parsefile(filename)
  return sequenceFromDict(copy(sequenceDict))
end

export sequenceFromDict
function sequenceFromDict(sequenceDict::Dict{String, Any})
  general = sequenceDict["General"]
  acquisition = sequenceDict["Acquisition"]

  splattingDict = Dict{Symbol, Any}()

  # General
  generalSplattingDict = dict_to_splatting(GeneralSettings, general)
  splattingDict[:general] = GeneralSettings(; generalSplattingDict...)

  # Fields
  splattingDict[:fields] = fieldDictToFields(sequenceDict["Fields"])

  # Acquisition
  acqSplattingDict = Dict{Symbol, Any}()

  acqSplattingDict[:channels] = RxChannel.(acquisition["channels"])
  acqSplattingDict[:bandwidth] = uparse(acquisition["bandwidth"])
  if haskey(acquisition, "numPeriodsPerFrame")
    acqSplattingDict[:numPeriodsPerFrame] = acquisition["numPeriodsPerFrame"]
  end
  if haskey(acquisition, "numFrames")
    acqSplattingDict[:numFrames] = acquisition["numFrames"]
  end
  if haskey(acquisition, "numAverages")
    acqSplattingDict[:numAverages] = acquisition["numAverages"]
  end
  if haskey(acquisition, "numFrameAverages")
    acqSplattingDict[:numFrameAverages] = acquisition["numFrameAverages"]
  end

  splattingDict[:acquisition] = AcquisitionSettings(;acqSplattingDict...)

  sequence =  Sequence(;splattingDict...)

  # TODO: Sanity check on sequence (equal length of triggered vectors etc.)

  return sequence
end

function fieldDictToFields(fieldsDict::Dict{String, Any})
  fields = Vector{MagneticField}()

  rootFields = ["safeStartInterval", "safeTransitionInterval", "safeEndInterval", "safeErrorInterval", "control", "decouple"] # Is reflexion better here?
  for (fieldID, fieldDict) in fieldsDict
    splattingDict = Dict{Symbol, Any}()
    channels = Vector{TxChannel}()
    for (channelID, channelDict) in fieldDict
      # Ignore fields from MagneticField root to get the channels
      if !(channelID in rootFields)
        push!(channels, createFieldChannel(channelID, channelDict))
      else
        splattingDict[Symbol(channelID)] = channelDict
      end
    end
    splattingDict[:id] = fieldID
    splattingDict[:channels] = sort(channels, by=id)

    if haskey(fieldDict, "safeStartInterval")
      splattingDict[:safeStartInterval] = uparse(fieldDict["safeStartInterval"])
    end
    if haskey(fieldDict, "safeTransitionInterval")
      splattingDict[:safeTransitionInterval] = uparse(fieldDict["safeTransitionInterval"])
    end
    if haskey(fieldDict, "safeEndInterval")
      splattingDict[:safeEndInterval] = uparse(fieldDict["safeEndInterval"])
    end
    if haskey(fieldDict, "safeErrorInterval")
      splattingDict[:safeErrorInterval] = uparse(fieldDict["safeErrorInterval"])
    end
    if haskey(splattingDict, :decouple) && splattingDict[:decouple]
      if haskey(splattingDict, :control) && !splattingDict[:control]
        throw(SequenceConfigurationError("A field that should be decoupled always needs to be controlled, please fix field \"$(fieldID)\""))
      end
      splattingDict[:control] = true
    end

    field = MagneticField(;splattingDict...)
    push!(fields, field)
  end

  return fields
end

# TODO further remove redundant code in channel creation
function createFieldChannel(channelID::AbstractString, channelDict::Dict{String, Any})
  if haskey(channelDict, "type")
    type = channelDict["type"]
    concreteType = getConcreteType(TxChannel, type)
    if !isnothing(concreteType) 
      createFieldChannel(channelID, concreteType, channelDict)
    else
      error("Channel $channelID has an unknown channel type `$type`.")
    end
  else
    error("Channel $channelID has no `type` field.")
  end
end

export name
name(sequence::Sequence) = sequence.general.name

export description
description(sequence::Sequence) = sequence.general.description

export targetScanner
targetScanner(sequence::Sequence) = sequence.general.targetScanner

export baseFrequency
baseFrequency(sequence::Sequence) = sequence.general.baseFrequency

export fields
fields(sequence::Sequence) = sequence.fields


electricalTxChannels(sequence::Sequence)::Vector{ElectricalTxChannel} = [channel for field in fields(sequence) for channel in electricalTxChannels(field)]
mechanicalTxChannels(sequence::Sequence)::Vector{MechanicalTxChannel} = [channel for field in fields(sequence) for channel in mechanicalTxChannels(field)]
periodicElectricalTxChannels(sequence::Sequence)::Vector{PeriodicElectricalChannel} = [channel for field in fields(sequence) for channel in periodicElectricalTxChannels(field)]
acyclicElectricalTxChannels(sequence::Sequence)::Vector{AcyclicElectricalTxChannel} = [channel for field in fields(sequence) for channel in acyclicElectricalTxChannels(field)]

export protocolOffsetChannels
"All `ProtocolOffsetElectricalChannel`s of `sequence`, in the order of its fields."
protocolOffsetChannels(sequence::Sequence)::Vector{ProtocolOffsetElectricalChannel} = [channel for field in fields(sequence) for channel in channels(field, ProtocolOffsetElectricalChannel)]

export continuousElectricalTxChannels
continuousElectricalTxChannels(sequence::Sequence) = [channel for channel in electricalTxChannels(sequence) if isContinuous(channel)]

export continuousMechanicalTxChannels
continuousMechanicalTxChannels(sequence::Sequence) = [channel for channel in mechanicalTxChannels(sequence) if isContinuous(channel)]

export stepwiseElectricalTxChannels
stepwiseElectricalTxChannels(sequence::Sequence) = [channel for channel in electricalTxChannels(sequence) if isStepwise(channel)]

export stepwiseMechanicalTxChannels
stepwiseMechanicalTxChannels(sequence::Sequence) = [channel for channel in mechanicalTxChannels(sequence) if isStepwise(channel)]

export hasElectricalTxChannels
hasElectricalTxChannels(sequence::Sequence) = length(electricalTxChannels(sequence)) > 0

export hasMechanicalTxChannels
hasMechanicalTxChannels(sequence::Sequence) = length(mechanicalTxChannels(sequence)) > 0

export hasPeriodicElectricalTxChannels
hasPeriodicElectricalTxChannels(sequence::Sequence) = length(periodicElectricalTxChannels(sequence)) > 0

export hasAcyclicElectricalTxChannels
hasAcyclicElectricalTxChannels(sequence::Sequence) = length(acyclicElectricalTxChannels(sequence)) > 0

export hasContinuousElectricalChannels
hasContinuousElectricalChannels(sequence::Sequence) = any(isContinuous.(electricalTxChannels(sequence)))

export hasStepwiseElectricalChannels
hasStepwiseElectricalChannels(sequence::Sequence) = any(isStepwise.(electricalTxChannels(sequence)))

export hasContinuousMechanicalTxChannels
hasContinuousMechanicalTxChannels(sequence::Sequence) = any(isContinuous.(mechanicalTxChannels(sequence)))

export hasStepwiseMechanicalChannels
hasStepwiseMechanicalChannels(sequence::Sequence) = any(isStepwise.(mechanicalTxChannels(sequence)))


# Enable sorting of stepwise channels by their step priority
# TODO: This currently blocks sorting for other properties
function Base.isless(a::TxChannel, b::TxChannel)
  if isStepwise(a) && isStepwise(b)
    isless(stepPriority(a), stepPriority(b))
  elseif isStepwise(a)
    return false
  elseif isStepwise(b)
    return true
  else
    return false
  end
end

export amplitude!
function amplitude!(channel::PeriodicElectricalChannel, componentId::AbstractString, value::Union{typeof(1.0u"T"),typeof(1.0u"V")}; period::Integer=1)
  index = findfirst(x -> id(x) == componentId, channel.components)
  if !isnothing(index)
    amplitude!(channel.components[index], value, period = period)
  else
    throw(ArgumentError("Channel $(id(channel)) has no component with id $componentId"))
  end
end

export phase!
function phase!(channel::PeriodicElectricalChannel, componentId::AbstractString, value::typeof(1.0u"rad"); period::Integer=1)
  index = findfirst(x -> id(x) == componentId, channel.components)
  if !isnothing(index)
    phase!(channel.components[index], value, period = period)
  else
    throw(ArgumentError("Channel $(id(channel)) has no component with id $componentId"))
  end
end

export divider!
function divider!(channel::PeriodicElectricalChannel, componentId::AbstractString, value::Union{Rational,Integer})
  index = findfirst(x -> id(x) == componentId, channel.components)
  if !isnothing(index)
    divider!(channel.components[index], value)
  else
    throw(ArgumentError("Channel $(id(channel)) has no component with id $componentId"))
  end
end


export acqGradient
acqGradient(sequence::Sequence) = nothing # TODO: Implement

export acqNumPeriodsPerFrame
function acqNumPeriodsPerFrame(sequence::Sequence)
  #TODO: We can't limit this to acyclic channels. What is the correct number of periods per frame with mechanical channels?
  if hasAcyclicElectricalTxChannels(sequence)
    channels = acyclicElectricalTxChannels(sequence)
    samplesPerCycle = dfSamplesPerCycle(sequence)
    numPeriods = [div(c.divider, samplesPerCycle) for c in channels ]

    if minimum(numPeriods) != maximum(numPeriods)
      error("Sequence contains acyclic electrical channels of different length: $(numPeriods)")
    end
    return first(numPeriods)
  else
    #channels = electricalTxChannels(sequence)
    return sequence.acquisition.numPeriodsPerFrame # round(Int64, lcm(dfDivider(sequence))/minimum(dfDivider(sequence)))
  end
end

export acqNumPeriodsPerPatch
function acqNumPeriodsPerPatch(sequence::Sequence)
  #TODO: We can't limit this to acyclic channels. What is the correct number of periods per frame with mechanical channels?
  if hasAcyclicElectricalTxChannels(sequence)
    channels = acyclicElectricalTxChannels(sequence)
    samplesPerCycle = dfSamplesPerCycle(sequence)
    stepsPerCycle = [ typeof(c) <: StepwiseElectricalChannel ?
                              div(c.divider,length(c.values)*samplesPerCycle) :
                              div(c.dividerSteps,samplesPerCycle) for c in channels ]
    if minimum(stepsPerCycle) != maximum(stepsPerCycle)
      error("Sequence contains acyclic electrical channels of different length: $(stepsPerCycle)")
    end
    return first(stepsPerCycle)
  else
    return 1
  end
end

export acqNumPatches
acqNumPatches(sequence::Sequence) = div(acqNumPeriodsPerFrame(sequence), acqNumPeriodsPerPatch(sequence))

export dfPeriodsPerOffset
"""
    dfPeriodsPerOffset(sequence::Sequence)

Number of drive-field periods measured per offset of the `ProtocolOffsetElectricalChannel`s of
`sequence`. Channels that leave `dfPeriodsPerOffset` as `nothing` inherit the value defined by
the channels that set it, so only one channel needs to define it. Returns the default of 50 if
no channel defines a value.

Throws a `SequenceConfigurationError` if `sequence` has no `ProtocolOffsetElectricalChannel`,
since the value is meaningless without one, and if the channels define different values, since
a single sequence can only measure one number of periods per offset.
"""
function dfPeriodsPerOffset(sequence::Sequence)
  channels_ = protocolOffsetChannels(sequence)
  isempty(channels_) && throw(SequenceConfigurationError("`dfPeriodsPerOffset` is only defined for sequences with a `ProtocolOffsetElectricalChannel`, but sequence `$(name(sequence))` has none."))
  defined = [channel for channel in channels_ if channel.dfPeriodsPerOffset !== nothing]
  isempty(defined) && return 50
  values_ = unique(channel.dfPeriodsPerOffset for channel in defined)
  if length(values_) > 1
    throw(SequenceConfigurationError("All ProtocolOffsetElectricalChannels must define the same number of drive-field periods per offset. " *
      join(["Channel `$(id(channel))` defines $(channel.dfPeriodsPerOffset)" for channel in defined], ", ") * "."))
  end
  return only(values_)
end

export acqOffsetField
function acqOffsetField(sequence::Sequence)
  # TODO: This is a hack for getting the required information for the MPSMeasurementProtocol. Can we find a generalized solution?
  if hasAcyclicElectricalTxChannels(sequence)
    #@warn "This is a hack for the MPSMeasurementProtocol. It might result in wrong MDF settings in other cases."
    #channels = acyclicElectricalTxChannels(sequence)
    #offsetChannel = first([channel for channel in channels if channel isa ContinuousElectricalChannel])
    #values_ =  MPIMeasurements.values(offsetChannel)
    #values3D = reshape([values_ fill(0.0u"T", length(values_)) fill(0.0u"T", length(values_))], (length(values_), 1, 3))
    #
    #return values3D
    return nothing
  else
    return nothing
  end
end

export dfBaseFrequency
dfBaseFrequency(sequence::Sequence) = baseFrequency(sequence)

export txBaseFrequency
txBaseFrequency(sequence::Sequence) = dfBaseFrequency(sequence) # Alias, since this might not only concern the drivefield

export dfSamplesPerCycle
dfSamplesPerCycle(sequence::Sequence) = lcm(numerator.(dfDivider(sequence)))

export dfCycle
dfCycle(sequence::Sequence) = dfSamplesPerCycle(sequence)/dfBaseFrequency(sequence) |> u"s"

export txCycle
txCycle(sequence::Sequence) = dfCycle(sequence) # Alias, since this might not only concern the drivefield

export dfDivider
function dfDivider(sequence::Sequence) # TODO: How do we integrate the mechanical channels and non-periodic channels and sweeps?
  channels = dfChannels(sequence)
  maxComponents = maximum([length(channel.components) for channel in channels])
  result = ones(Rational{Int64}, (dfNumChannels(sequence), maxComponents)) # Otherwise the dfCycle is miscalculated in the case of a different amount of components
  
  for (channelIdx, channel) in enumerate(channels)
    for (componentIdx, component) in enumerate(channel.components)
      result[channelIdx, componentIdx] = component.divider
    end
  end

  return result
end

export dfNumChannels
dfNumChannels(sequence::Sequence) = length(dfChannels(sequence)) # TODO: How do we integrate the mechanical channels?

dfChannels(sequence::Sequence) = [x for x in periodicElectricalTxChannels(sequence) if isDfChannel(x)]

function checkNumPeriods(channel, component, values, numPeriods, name)
  if length(values) != numPeriods
    throw(SequenceConfigurationError("All drive-field components must define the same number of periods. Component $(id(component)) of channel $(id(channel)) defines $(length(values)) $name instead of $numPeriods."))
  end
end

export dfPhase
function dfPhase(sequence::Sequence) # TODO: How do we integrate the mechanical channels and non-periodic channels and sweeps?
  channels = dfChannels(sequence)
  maxComponents = maximum([length(channel.components) for channel in channels])
  numPeriods = length(channels[1].components[1].phase)
  result = zeros(typeof(1.0u"rad"), (numPeriods, dfNumChannels(sequence), maxComponents))

  for (channelIdx, channel) in enumerate(channels)
    for (componentIdx, component) in enumerate(channel.components)
      checkNumPeriods(channel, component, component.phase, numPeriods, "phases")
      for (periodIdx, phase) in enumerate(component.phase)
        result[periodIdx, channelIdx, componentIdx] = phase
      end
    end
  end

  return result
end

export dfStrength
function dfStrength(sequence::Sequence) # TODO: How do we integrate the mechanical channels and non-periodic channels and sweeps?
  channels = dfChannels(sequence)
  maxComponents = maximum([length(channel.components) for channel in channels])
  numPeriods = length(channels[1].components[1].amplitude)
  result = zeros(typeof(1.0u"T"), (numPeriods, dfNumChannels(sequence), maxComponents))

  for (channelIdx, channel) in enumerate(channels)
    for (componentIdx, component) in enumerate(channel.components)
      checkNumPeriods(channel, component, component.amplitude, numPeriods, "amplitudes")
      for (periodIdx, strength) in enumerate(component.amplitude) # TODO: What do we do if this is in volt? The conversion factor is with the scanner... Remove the volt version?
        if strength isa Unitful.Voltage
          # HACKY way to save Voltage DFs into the MDF -> use Tesla as mV (everything > 1 will be V)
          @warn "Your DF is defined as a voltage! Will save $(uconvert(u"mV",strength)) as $(ustrip(u"mV", strength).*u"T")"
          strength = ustrip(u"mV", strength).*u"T"
        end
        result[periodIdx, channelIdx, componentIdx] = strength
      end
    end
  end

  return result
end

export dfWaveform
function dfWaveform(sequence::Sequence) # TODO: How do we integrate the mechanical channels and non-periodic channels and sweeps?
  channels = dfChannels(sequence)
  maxComponents = maximum([length(channel.components) for channel in channels])
  result = fill(WAVEFORM_SINE, (dfNumChannels(sequence), maxComponents))

  for (channelIdx, channel) in enumerate(channels)
    for (componentIdx, component) in enumerate(channel.components)
      result[channelIdx, componentIdx] = waveform(component)
    end
  end

  return result
end

export needsControl
needsControl(sequence::Sequence) = any([control(field) for field in fields(sequence)])

export needsDecoupling
needsDecoupling(sequence::Sequence) = any([decouple(field) for field in fields(sequence)])

export needsControlOrDecoupling
needsControlOrDecoupling(sequence::Sequence) = needsControl(sequence) || needsDecoupling(sequence)

# Functions working on the acquisition are define here because they need Sequence to be defined
export acqNumFrames
acqNumFrames(sequence::Sequence) = acqNumFrames(sequence.acquisition)
acqNumFrames(sequence::Sequence, val) = acqNumFrames(sequence.acquisition, val)

export acqNumAverages
acqNumAverages(sequence::Sequence) = acqNumAverages(sequence.acquisition)
acqNumAverages(sequence::Sequence, val) = acqNumAverages(sequence.acquisition, val)

export acqNumFrameAverages
acqNumFrameAverages(sequence::Sequence) = acqNumFrameAverages(sequence.acquisition)
acqNumFrameAverages(sequence::Sequence, val) = acqNumFrameAverages(sequence.acquisition, val)

export rxBandwidth
rxBandwidth(sequence::Sequence) = rxBandwidth(sequence.acquisition)

export rxSamplingRate
rxSamplingRate(sequence::Sequence) = 2 * rxBandwidth(sequence)

export rxNumChannels
rxNumChannels(sequence::Sequence) = length(rxChannels(sequence))

"""
    rxDecimation(sequence)

Return the decimation, the ratio of the base frequency to the rx sampling rate, as an
`Int`. The decimation must be an integer; otherwise a `ScannerConfigurationError` is
thrown. DAQs can impose further limits on it.
"""
function rxDecimation(sequence::Sequence)
  decimation = upreferred(baseFrequency(sequence)/rxSamplingRate(sequence))
  if !(decimation≈round(decimation))
    throw(ScannerConfigurationError("The decimation has to be an integer, but the base frequency of $(baseFrequency(sequence)) "*
      "and the rx sampling rate of $(rxSamplingRate(sequence)) (twice the rx bandwidth of $(rxBandwidth(sequence))) "*
      "result in a decimation of $decimation."))
  end
  return round(Int, decimation)
end

export rxNumSamplingPoints
function rxNumSamplingPoints(sequence::Sequence)
  decimation = rxDecimation(sequence)
  result = upreferred(rxSamplingRate(sequence)*dfCycle(sequence))
  if !(result≈round(result))
    @debug "rxNumSamplingPoints" result≈round(result) rxSamplingRate(sequence) dfCycle(sequence)
    throw(ScannerConfigurationError("The selected combination of divider ($(dfSamplesPerCycle(sequence))) and decimation ($decimation) results in non-integer sampling points ($result)."))
  end

  return round(Int64,result)
end

export rxNumSamplesPerPeriod
rxNumSamplesPerPeriod(sequence::Sequence) = rxNumSamplingPoints(sequence)

export rxChannels
rxChannels(sequence::Sequence) = rxChannels(sequence.acquisition)

export rxNumFrequencies
rxNumFrequencies(sequence::Sequence) = rxNumSamplingPoints(sequence)÷2+1


for T in [Sequence, GeneralSettings, AcquisitionSettings, MagneticField, TxChannel, ContinuousElectricalChannel, ContinuousMechanicalRotationChannel,
  ContinuousMechanicalTranslationChannel, PeriodicElectricalChannel, PeriodicElectricalComponent, SweepElectricalComponent, StepwiseElectricalChannel, 
  StepwiseMechanicalRotationChannel, StepwiseMechanicalTranslationChannel, ArbitraryElectricalComponent, ProtocolOffsetElectricalChannel]
  @eval begin
    @generated function ==(x::$T, y::$T)
      fieldEqualities = [:(x.$field == y.$field) for field in fieldnames($T)]
      # If "else"-case needs to be implemented, take care to avoid stack overflow/infinite recursion!
      if !isempty(fieldEqualities)
        temp = fieldEqualities[1]
        for i = 2:length(fieldEqualities)
          temp = Expr(:&&, temp, fieldEqualities[i])
        end
        return temp
      end
    end
    @generated function hash(x::$T, h::UInt)
      hashes = [Expr(:(=), :(h), Expr(:call, :hash, :(x.$field), :(h))) for field in fieldnames($T)]
      push!(hashes, Expr(:(=), :(h), Expr(:call, :hash, $T, :(h))))
      return Expr(:block, hashes...)
    end
  end
end