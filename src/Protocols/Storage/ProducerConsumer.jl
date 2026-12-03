SequenceMeasState(daq::AbstractDAQ, sequence::ControlSequence, refBuffers::Nothing = nothing; kwargs...) = SequenceMeasState(daq, sequence, StorageBuffer[]; kwargs...)
function SequenceMeasState(daq::AbstractDAQ, sequence::ControlSequence, refBuffers::Vector{StorageBuffer}; kwargs...)
  numFrames = acqNumFrames(sequence.targetSequence)
  numPeriods = acqNumPeriodsPerFrame(sequence.targetSequence)
  bufferShape = controlMatrixShape(sequence)
  buffer = DriveFieldBuffer(1, zeros(ComplexF64, bufferShape[1], bufferShape[2], numPeriods, numFrames), sequence)
  frameAvgs = acqNumFrameAverages(sequence.targetSequence)
  if frameAvgs > 1
     samples = rxNumSamplesPerPeriod(sequence.targetSequence)
     buffer = AverageBuffer(buffer, samples, numRxChannelsReference(daq), numPeriods, frameAvgs)
   end
  return SequenceMeasState(daq, sequence.targetSequence, push!(refBuffers, buffer); kwargs...)
end
SequenceMeasState(protocol::Protocol, x, refBuffers::Union{Nothing, Vector{StorageBuffer}} = nothing; kwargs...) = SequenceMeasState(getDAQ(scanner(protocol)), x, refBuffers; kwargs...)
# `refBuffers` receive the reference channels of the frames, `deviceBuffers` the device data of
# each stored frame range
function SequenceMeasState(daq::AbstractDAQ, sequence::Sequence, refBuffers::Union{Nothing, Vector{StorageBuffer}} = nothing; deviceBuffers::Vector{<:DeviceBuffer} = DeviceBuffer[])
  numFrames = acqNumFrames(sequence)

  # Prepare buffering structures
  @debug "Allocating buffer for $numFrames frames"
  buffer = FrameBuffer(sequence)
  if acqNumFrameAverages(sequence) > 1
    buffer = AverageBuffer(buffer, sequence)
  end
  channel = Channel{channelType(daq)}(32)
  
  buffer = FrameSplitterBuffer(daq; meas = StorageBuffer[buffer], ref = something(refBuffers, StorageBuffer[]))

  # Prepare measState
  buffer = DeviceUpdateBuffer(AsyncBuffer(buffer, daq), deviceBuffers)
  measState = SequenceMeasState(numFrames, channel, nothing, nothing, buffer, asyncMeasType(sequence))

  return measState
end

asyncProducer(channel, protocol, sequence::ControlSequence) = asyncProducer(channel, protocol, sequence.targetSequence)
function asyncProducer(channel::Channel, protocol::Protocol, sequence::Sequence)
  scanner_ = scanner(protocol)
  su = getSurveillanceUnit(scanner_) # Maybe also support multiple SU units?
  tempControl = getTemperatureController(scanner_)
  robots = getRobots(scanner_)

  amps = getRequiredAmplifiers(scanner_, sequence)
  
  endSample = nothing
  try
    if !isnothing(su)
      enableACPower(su)
      # TODO Send expected enable time to SU
    end
    if !isnothing(tempControl)
      disableControl(tempControl)
    end
    for robot in robots
      disable(robot)
    end
    turnOn(amps)

    daq = getDAQ(scanner_)
    endSample = asyncProducer(channel, daq, sequence)
  finally
    try
      daq = getDAQ(scanner_)
      if !isnothing(endSample)
        endSequence(daq, endSample)
      end
    catch ex
      @error "Could not stop tx"
      @error ex
    end 
    for amp in amps
      try
        turnOff(amp)
      catch ex
        @error "Could not turn off amplifier $(deviceID(amp))"
        @error ex
      end
    end
    try 
      if !isnothing(su)
        disableACPower(su)
      end
    catch ex
      @error "Could not disable su"
      @error ex
    end
    try 
      if !isnothing(tempControl)
        enableControl(tempControl)
      end
    catch ex
      @error "Could not enable heating control"
      @error ex
    end
    for robot in robots
      try
        enable(robot)
      catch ex
        @error "Could not turn off roboter $(deviceID(robot))"
      @error ex 
      end
    end
  end
end

# Push every chunk of `channel` into `buffer` until the channel is closed and empty
drain!(buffer::StorageBuffer, channel::Channel) = foreach(chunk -> push!(buffer, chunk), channel)
asyncConsumer(measState::SequenceMeasState) = drain!(measState.sequenceBuffer, measState.channel)