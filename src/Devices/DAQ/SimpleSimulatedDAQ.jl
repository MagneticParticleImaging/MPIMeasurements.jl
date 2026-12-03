export SimpleSimulatedDAQ, SimpleSimulatedDAQParams, simulateLangevinInduced

Base.@kwdef struct SimpleSimulatedDAQParams <: DAQParams
  "All configured channels of this DAQ device."
  channels::Dict{String, DAQChannelParams}

  temperatureRise::Union{Dict{String, typeof(1.0u"K")}, Nothing} = nothing
  temperatureRiseSlope::Union{Dict{String, typeof(1.0u"s")}, Nothing} = nothing
  phaseChange::Union{Dict{String, typeof(1.0u"rad/K")}, Nothing} = nothing
  amplitudeChange::Union{Dict{String, typeof(1.0u"T/K")}, Nothing} = nothing

  "Factor by which the simulated time runs faster than the wall-clock time."
  speedUp::Float64 = 1.0
  "Wall-clock time the producer waits before simulating each frame."
  frameDelay::typeof(1.0u"s") = 0.0u"s"
  "Simulated duration of the ramp-up before and of the ramp-down after the measurement."
  rampTime::typeof(1.0u"s") = 0.0u"s"
end

"Create the params struct from a dict. Typically called during scanner instantiation."
function SimpleSimulatedDAQParams(dict::Dict{String, Any})
  mainSectionFields = ["temperatureRise", "temperatureRiseSlope", "phaseChange", "amplitudeChange"]
  return createDAQParams(SimpleSimulatedDAQParams, dict)
end

Base.@kwdef mutable struct SimpleSimulatedDAQ <: AbstractDAQ
  @add_device_fields SimpleSimulatedDAQParams

  # The following fields are only used for the simulation state!
  # The desired values for phase and amplitude are left within the sequence controller.
  "Base frequency to derive drive field frequencies."
  baseFrequency::typeof(1.0u"Hz") = 125.0u"MHz"
  "Divider of the baseFrequency to determine the drive field frequencies"
  divider::Union{Array{Int64, 2}, Missing} = missing
  "Applied drive field phase."
  phase::Union{Array{typeof(1.0u"rad"), 3}, Missing} = missing
  "Applied drive field amplitude."
  amplitude::Union{Array{typeof(1.0u"T"), 3}, Missing} = missing
  "Waveform type: sine, triangle or custom"
  waveform::Union{Array{Waveform, 2}, Missing} = missing

  "Value of `time_ns()` when the trigger was set; `nothing` while the trigger is off."
  txStart::Union{UInt64, Nothing} = nothing
  "Whether the DAQ is in its acquisition mode, see `enterAcquisitionMode`."
  acquisitionMode::Bool = false
  "Set by `interruptProducer`, reset by `enterAcquisitionMode`."
  interrupted::Threads.Atomic{Bool} = Threads.Atomic{Bool}(false)

  # Simulated faults, for tests of the error handling
  "The producer throws when it reaches this frame; `nothing` for no error."
  failAtFrame::Union{Int64, Nothing} = nothing
  "If `false`, the DAQ does not respond: the producer delivers no frames until it is interrupted, and the other commands throw. The trigger still works."
  responding::Bool = true

  "Number of periods within a frame."
  numPeriodsPerFrame::Int64 = 1
  "Number of samples per period."
  rxNumSamplingPoints::Int64 = 1
  "Number of frames of the sequence including the frames that are averaged."
  numFrames::Int64 = 1

  rxChannelIDMapping::Dict{String, Int64} = Dict{String, Int64}()
  rxChanIDs::Vector{String} = []
  refChanIDs::Vector{String} = []

  currentFrame::Int64 = 1
  currentPeriod::Int64 = 1
end

function _init(daq::SimpleSimulatedDAQ)
  # NOP
end

neededDependencies(::SimpleSimulatedDAQ) = [SimulationController]
optionalDependencies(::SimpleSimulatedDAQ) = [TxDAQController, SurveillanceUnit]
channel(daq::SimpleSimulatedDAQ, channelID::AbstractString) = daq.params.channels[channelID]

Base.close(daq::SimpleSimulatedDAQ) = nothing

function setup(daq::SimpleSimulatedDAQ, sequence::Sequence)
  setupTx(daq, sequence)
  setupRx(daq, sequence)
end

prepareTx(daq::SimpleSimulatedDAQ, sequence::Sequence) = setupTx(daq, sequence)
# Only periodic channels are simulated, so there are no sequence values to set
setSequenceParams(daq::SimpleSimulatedDAQ, sequence::Sequence) = nothing

function setupTx(daq::SimpleSimulatedDAQ, sequence::Sequence)
  daq.baseFrequency = txBaseFrequency(sequence)

  channels = electricalTxChannels(sequence)
  periodicChannels = [channel for channel in channels if channel isa PeriodicElectricalChannel]
  if length(periodicChannels) < length(channels)
    @warn "The simple simulated DAQ can only process periodic channels. Other channels are ignored."
  end

  if any([length(component.amplitude) > 1 for channel in periodicChannels for component in channel.components])
    error("The simple simulated DAQ cannot work with more than one period in a frame or frequency sweeps yet.")
  end

  # Initialize fields
  numChannels_ = length(channels)
  numComponents_ = length([component for channel in periodicChannels for component in channel.components])
  daq.divider = zeros(Int64, (numComponents_, numChannels_))
  daq.phase = fill(0.0u"rad", (numComponents_, numChannels_, 1))
  daq.amplitude = fill(0.0u"T", (numComponents_, numChannels_, 1))
  daq.waveform = fill(WAVEFORM_SINE, (numComponents_, numChannels_))

  for channel in periodicChannels
    scannerChannel = daq.params.channels[channel.id]
    channelMapping = scannerChannel.channelIdx # Switch to getter?

    componentIndex = 1
    for component in channel.components
      daq.divider[componentIndex, channelMapping, 1] = component.divider
      daq.phase[componentIndex, channelMapping, 1] = component.phase[1] # Only one period is allowed for now
      daq.waveform[componentIndex, channelMapping] = component.waveform # Only one period is allowed for now
      amplitude_ = component.amplitude[1] # Only one period is allowed for now
      if dimension(amplitude_) == dimension(u"V")
        # Voltages (e.g. from the TxDAQController) become fields with the magnitude of the calibration
        f = ustrip(u"Hz", daq.baseFrequency / component.divider)
        amplitude_ = amplitude_ / abs(calibration(daq, scannerChannel, f))
      end
      daq.amplitude[componentIndex, channelMapping, 1] = amplitude_
      componentIndex += 1
    end
  end
end

function setupRx(daq::SimpleSimulatedDAQ, sequence::Sequence)
  daq.numPeriodsPerFrame = acqNumPeriodsPerFrame(sequence)
  daq.rxNumSamplingPoints = rxNumSamplesPerPeriod(sequence)
  daq.numFrames = acqNumFrames(sequence) * acqNumFrameAverages(sequence)
  
  daq.rxChanIDs = String[]
  for channel in rxChannels(sequence)
    scannerChannel = daq.params.channels[channel.id]
    push!(daq.rxChanIDs, channel.id)
    daq.rxChannelIDMapping[channel.id] = scannerChannel.channelIdx
  end

  # As on the Red Pitaya, the reference channels follow from the configuration, not from the sequence
  txChannels = [channel for channel in Base.values(daq.params.channels) if channel isa DAQTxChannelParams]
  daq.refChanIDs = unique(filter!(!isnothing, feedbackChannelID.(txChannels)))
  for id in daq.refChanIDs
    daq.rxChannelIDMapping[id] = daq.params.channels[id].channelIdx
  end
end

checkResponding(daq::SimpleSimulatedDAQ) = daq.responding || error("The simple simulated DAQ `$(deviceID(daq))` does not respond.")

function enterAcquisitionMode(daq::SimpleSimulatedDAQ)
  checkResponding(daq)
  daq.interrupted[] = false
  daq.acquisitionMode = true
end

function softwareTrigger!(daq::SimpleSimulatedDAQ, on::Bool)
  if on
    daq.acquisitionMode || error("The simple simulated DAQ `$(deviceID(daq))` is not in its acquisition mode.")
    daq.txStart = time_ns()
  else
    daq.txStart = nothing
  end
end

function enterConfigurationMode(daq::SimpleSimulatedDAQ)
  checkResponding(daq)
  isnothing(daq.txStart) || error("The trigger of the simple simulated DAQ `$(deviceID(daq))` is still on.")
  daq.acquisitionMode = false
end

interruptProducer(daq::SimpleSimulatedDAQ) = daq.interrupted[] = true

# Duration of one period as in `readDataPeriods`
periodDuration(daq::SimpleSimulatedDAQ) = lcm(daq.divider) / daq.baseFrequency

# Counts in wall-clock time, i.e. faster by `speedUp` than the simulated time
sampleRate(daq::SimpleSimulatedDAQ) = uconvert(u"Hz", daq.rxNumSamplingPoints * daq.params.speedUp / periodDuration(daq))

rampSamples(daq::SimpleSimulatedDAQ) = ceil(Int64, ustrip(NoUnits, daq.params.rampTime / periodDuration(daq)) * daq.rxNumSamplingPoints)

# The measurement covers all frames, between the ramps of `rampTime`
function getTiming(daq::SimpleSimulatedDAQ)
  numSamples = daq.numFrames * daq.numPeriodsPerFrame * daq.rxNumSamplingPoints
  ramp = rampSamples(daq)
  return (start = ramp, down = ramp + numSamples, finish = 2ramp + numSamples)
end

function samplesSince(daq::SimpleSimulatedDAQ, txStart::UInt64)
  simulatedTime = (time_ns() - txStart) * u"ns" * daq.params.speedUp
  return floor(Int64, ustrip(NoUnits, simulatedTime / periodDuration(daq)) * daq.rxNumSamplingPoints)
end

function currentSample(daq::SimpleSimulatedDAQ)
  checkResponding(daq)
  txStart = daq.txStart
  isnothing(txStart) && error("Tx of the simple simulated DAQ `$(deviceID(daq))` is not running.")
  return samplesSince(daq, txStart)
end

# The ramp-down takes `rampTime` from the current sample, at most until the regular end
function rampDown(daq::SimpleSimulatedDAQ)
  current = currentSample(daq)
  rampEnd = max(current, min(current + rampSamples(daq), getTiming(daq).finish))
  while current < rampEnd
    sleep(0.001)
    checkResponding(daq)
    txStart = daq.txStart
    isnothing(txStart) && break # The trigger is off, the sequence has stopped
    current = samplesSince(daq, txStart)
  end
  return min(current, rampEnd)
end

function setTxParams(daq::SimpleSimulatedDAQ, Γ; postpone=false)
# Needs to update period and frame
end

function currentFrame(daq::SimpleSimulatedDAQ)
  return daq.currentFrame
end

function currentPeriod(daq::SimpleSimulatedDAQ)
  return daq.currentPeriod
end

function disconnect(daq::SimpleSimulatedDAQ)
end

enableSlowDAC(daq::SimpleSimulatedDAQ, enable::Bool, numFrames=0,
              ffRampUpTime=0.4, ffRampUpFraction=0.8) = 1

function readData(daq::SimpleSimulatedDAQ, startFrame::Integer, numFrames::Integer, numBlockAverages::Integer=1)
  startPeriod = (startFrame-1)*daq.numPeriodsPerFrame+1
  numPeriods = numFrames*daq.numPeriodsPerFrame

  uMeasPeriods, uRefPeriods, t = readDataPeriods(daq, startPeriod, numPeriods)

  measShape = (size(uMeasPeriods, 1), size(uMeasPeriods, 2), daq.numPeriodsPerFrame, numFrames)
  uMeas = reshape(uMeasPeriods, measShape)
  refShape = (size(uRefPeriods, 1), size(uRefPeriods, 2), daq.numPeriodsPerFrame, numFrames)
  uRef = reshape(uRefPeriods, refShape)
  tShape = (size(t, 1), daq.numPeriodsPerFrame, numFrames)
  t = reshape(t, tShape)

  return uMeas, uRef, t
end

function readDataPeriods(daq::SimpleSimulatedDAQ, startPeriod::Integer, numPeriods::Integer, numBlockAverages::Integer=1)
  simCont = dependencies(daq, SimulationController)[1]

  uMeas = zeros(daq.rxNumSamplingPoints, length(daq.rxChanIDs), numPeriods)u"V"
  uRef = zeros(daq.rxNumSamplingPoints, length(daq.refChanIDs), numPeriods)u"V"

  # Without receive channels (control steps) only the reference channels are simulated
  numSendChannels = size(daq.divider, 2)
  measure = !isempty(daq.rxChanIDs)
  if (measure && numSendChannels != length(daq.rxChanIDs)) || numSendChannels != length(daq.refChanIDs)
    error("For the simple simulated DAQ we assume a matching number of send, feedback and receive channels.")
  end

  cycle = lcm(daq.divider)/daq.baseFrequency
  startTime = upreferred(cycle*(startPeriod-1))
  t = collect(range(startTime, stop=startTime+numPeriods*cycle-1/daq.baseFrequency, length=daq.rxNumSamplingPoints*numPeriods))
  
  for (sendChannelID, sendChannel) in [(id, channel) for (id, channel) in daq.params.channels if channel isa DAQTxChannelParams] 
    sendChannelIdx = sendChannel.channelIdx

    temperatureRise = daq.params.temperatureRise[sendChannelID]
    temperatureRiseSlope = daq.params.temperatureRiseSlope[sendChannelID]
    phaseChange = daq.params.phaseChange[sendChannelID]
    amplitudeChange = daq.params.amplitudeChange[sendChannelID]

    # The temperature rises asymptotically to Tᵢₙᵢₜ+temperatureRise
    Tᵢₙᵢₜ = initialCoilTemperatures(simCont, sendChannelID)
    if t[1] == 0.0u"s"
      ΔT = fill(0.0u"K", size(t))
      ΔT[2:end] = temperatureRise*t[2:end]./(t[2:end].+temperatureRiseSlope)
    else
      ΔT = temperatureRise*t./(t.+temperatureRiseSlope)
    end
    T = Tᵢₙᵢₜ .+ ΔT
    ΔB = ΔT*amplitudeChange
    Δϕ = ΔT*phaseChange

    uₜₓ = zeros(length(t))u"V"
    uᵣₓ = zeros(length(t))u"V"
    uᵣₑ = zeros(length(t))u"V"
    for componentIdx in 1:size(daq.amplitude, 1)
      f = daq.baseFrequency/daq.divider[componentIdx, sendChannelIdx]
      # Only the magnitude of the calibration is simulated, not its phase
      calib = abs(calibration(daq, sendChannel, ustrip(u"Hz", f)))

      Bₘₐₓ = daq.amplitude[componentIdx, sendChannelIdx, 1]
      ϕ = daq.phase[componentIdx, sendChannelIdx, 1]

      Bᵢ = Bₘₐₓ.*sin.(2π*f*t.+ϕ) # Desired, ideal field without drift
      Bᵣ = (Bₘₐₓ.+ΔB).*sin.(2π*f*t.+ϕ.+Δϕ) # Field with drift of phase and amplitude

      uₜₓ .+= Bᵢ.*calib # TODO/JA: figure out how to include change here
      uᵣₓ .+= simulateLangevinInduced(t, Bᵣ, f, ϕ.+Δϕ) # f is not completely correct due to the phase change, but this is only a rough approximation anyways

      # Assumes the same induced voltage from the field as given out with uₜₓ,
      # just with a slight change in phase and amplitude
      uᵣₑ .+= Bᵣ.*calib # TODO/JA: figure out how to include change here
    end
    
    # Assumes one reference and one measurement channel for each send channel
    measure && (uMeas[:, sendChannelIdx, :] = reshape(uᵣₓ, (daq.rxNumSamplingPoints, 1, numPeriods)))
    uRef[:, sendChannelIdx, :] = reshape(uᵣₑ, (daq.rxNumSamplingPoints, 1, numPeriods))

    # Update temperature in simulation controller for further use in e.g. simulated temperature sensors
    currentCoilTemperatures(simCont, sendChannelID, T[end])
  end

  totalPeriods = daq.currentPeriod+numPeriods
  daq.currentPeriod = totalPeriods % daq.numPeriodsPerFrame
  daq.currentFrame = totalPeriods ÷ daq.numPeriodsPerFrame

  return uMeas, uRef, reshape(t, (daq.rxNumSamplingPoints, numPeriods))
end

#### Producer/Consumer ####
# The producer writes frames with all receive channels, each at the index of its scanner channel
channelType(daq::SimpleSimulatedDAQ) = Array{Float32, 4}

function startProducer(channel::Channel, daq::SimpleSimulatedDAQ, numFrames)
  rxIdx = channelIdx(daq, daq.rxChanIDs)
  refIdx = channelIdx(daq, daq.refChanIDs)
  for frame in 1:numFrames
    deadline = time() + ustrip(u"s", daq.params.frameDelay)
    # A DAQ that does not respond delivers nothing until the producer is interrupted
    while !daq.interrupted[] && (time() < deadline || !daq.responding)
      sleep(0.001)
    end
    daq.interrupted[] && error("The producer of the simple simulated DAQ `$(deviceID(daq))` was interrupted.")
    frame == daq.failAtFrame && error("Simulated communication error of the DAQ `$(deviceID(daq))` at frame $frame.")
    uMeas, uRef, _ = readData(daq, frame, 1)
    frames = zeros(Float32, daq.rxNumSamplingPoints, maximum([rxIdx; refIdx]), daq.numPeriodsPerFrame, 1)
    frames[:, rxIdx, :, :] = ustrip.(u"V", uMeas)
    frames[:, refIdx, :, :] = ustrip.(u"V", uRef)
    put!(channel, frames)
  end
  return nothing
end

struct SimpleSimulatedAsyncBuffer <: AsyncBuffer
  target::StorageBuffer
end
AsyncBuffer(buffer::StorageBuffer, daq::SimpleSimulatedDAQ) = SimpleSimulatedAsyncBuffer(buffer)
push!(buffer::SimpleSimulatedAsyncBuffer, frames) = push!(buffer.target, frames)
sinks!(buffer::SimpleSimulatedAsyncBuffer, sinks::Vector{SinkBuffer}) = sinks!(buffer.target, sinks)

rxChannelIndicesMeasurement(daq::SimpleSimulatedDAQ) = channelIdx(daq, daq.rxChanIDs)
rxChannelIndicesReference(daq::SimpleSimulatedDAQ) = channelIdx(daq, daq.refChanIDs)

numTxChannelsTotal(daq::SimpleSimulatedDAQ) = 10 # Arbitrary number, since we are just simulating
numRxChannelsTotal(daq::SimpleSimulatedDAQ) = 10 # Arbitrary number, since we are just simulating
numTxChannelsActive(daq::SimpleSimulatedDAQ) = length([channel for (id, channel) in daq.params.channels if channel isa TxChannelParams])
numRxChannelsActive(daq::SimpleSimulatedDAQ) = numRxChannelsReference(daq)+numRxChannelsMeasurement(daq)
numRxChannelsReference(daq::SimpleSimulatedDAQ) = length(daq.refChanIDs)
numRxChannelsMeasurement(daq::SimpleSimulatedDAQ) = length(daq.rxChanIDs)
numComponentsMax(daq::SimpleSimulatedDAQ) = 1
canPostpone(daq::SimpleSimulatedDAQ) = false
canConvolute(daq::SimpleSimulatedDAQ) = false

"Very, very basic simulation of an MPI signal using the Langevin function."
function simulateLangevinInduced(t::Vector{typeof(1.0u"s")}, B::Vector{typeof(1.0u"T")}, f::typeof(1.0u"Hz"), ϕ::Union{typeof(1.0u"rad"), Vector{typeof(1.0u"rad")}})
  Bₘₐₓ = maximum(B)

  c = 0.5e-6 # mol/m^3
  ν = 22.459e3 # mol/m^3
  Mₛ = 477e3 # A/m (for magnetite)
  Dₖ = 30/1e9 # m
  μ₀ = 4π*1e-7 # Vs/Am

  k_B = 1.38064852*1e-23 # J/K (Boltzmann constant)
  Tₐ = 273.15+20 # K

  ξ = (π*Dₖ^3*Mₛ*ustrip.(u"T", B))/(3*k_B*Tₐ)
  ξ̇ = (2π^2*Dₖ^3*Mₛ*ustrip.(u"Hz", f)*ustrip.(u"T", Bₘₐₓ))/(3*k_B*Tₐ)*cos.(2π*ustrip.(u"Hz", f)*ustrip.(u"s", t).+ustrip.(u"rad", ϕ))
  # 1/ξ² - csch²(ξ) tends to 1/3 for ξ → 0, where evaluating it gives NaN or loses all digits;
  # the series is used for small ξ instead
  langevinTerm(ξ) = abs(ξ) < 1e-3 ? 1/3 - ξ^2/15 : 1/ξ^2 - csch(ξ)^2
  Ṁ = c/(3*ν)*Mₛ*ξ̇.*langevinTerm.(ξ)

  u = -Ṁ; # Yes, this is wrong since it doesn't reflect the coil geometry or anything else, but I don't care at this point

  # A signal without positive values, e.g. without field, is not scaled
  uMax = maximum(x->isnan(x) ? -Inf : x, u)
  if uMax > 0
    u = u./uMax # Scale to ±1 for the following correction and leave it like that; we assume a nice LNA ;)
  end

  # This at least makes the function work for most values of ϕ.
  # I don't think we have to care about all special cases here.
  if ϕ == 0.0
    indices = findall(x->isnan(x), u)
    for index in indices
      if index < length(u)
        u[index] = sign(u[index+1])
      else
        u[index] = sign(u[index-1])
      end
    end

    # Detect jumps, and yes this is crude...
    for i in 1:length(u)-2
      du = u[i]-u[i+1]
      if du > 0.2
        u[i+1] = sign(u[i+2])
      end
    end
  end

  return u*u"V"
end