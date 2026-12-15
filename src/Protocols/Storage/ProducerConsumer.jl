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

# Throws an `IllegalStateException` unless `scanner` can measure (at least `ScannerState.SYSTEM_ON`)
function checkMeasurable(scanner::MPIScanner)
  s = state(scanner)
  atLeast(s, ScannerState.SYSTEM_ON) && return nothing
  throw(IllegalStateException(s == ScannerState.STANDBY ?
    "The high power of the scanner is off; switch it on (`highPowerOn`) before the measurement." :
    "The scanner is in the state $s; no measurement is possible."))
end

"""
    withPreparedScanner(f, protocol, sequence)

Configures the scanner of `protocol` for `sequence` and prepares it (`ScannerState.PREPARED`: slow
components such as a rotation run) around `f()`, then returns to `ScannerState.SYSTEM_ON`
(`unprepare`). The measurements of `f` ([`withArmedScanner`](@ref)) return to `ScannerState.PREPARED`,
so the slow components stay on between background and foreground measurement. A scanner that
is in `ScannerState.PREPARED` already stays there. Throws an `IllegalStateException` if the scanner
cannot measure, e.g. because its high power is off. If `f` fails, its error is thrown and a
failing `unprepare` is logged.
"""
function withPreparedScanner(f, protocol::Protocol, sequence::Sequence)
  scanner_ = scanner(protocol)
  checkMeasurable(scanner_)
  configure(scanner_, sequence)
  state(scanner_) == ScannerState.PREPARED && return f()
  prepare(scanner_)
  completed = false
  try
    result = f()
    completed = true
    return result
  finally
    try
      state(scanner_) == ScannerState.PREPARED && unprepare(scanner_)
    catch e
      completed && rethrow()
      @error "Could not unprepare the scanner after a failed measurement" exception = (e, catch_backtrace())
    end
  end
end

"""
    withArmedScanner(f, protocol, sequence)

Configures the scanner of `protocol` for `sequence` (the sequence of the user, with nominal
field strengths), arms it, runs `f()` and disarms it afterwards into the state in which the
measurement began. `disarm` ends a trigger window that still runs with a ramp; then
`awaitWindowClosed` waits until its producer has cleaned up. Throws an `IllegalStateException`
if the scanner cannot measure, e.g. because its high power is off. If `f` fails, its error is
thrown and a failing `disarm` is logged; otherwise a failing `disarm` throws.
"""
function withArmedScanner(f, protocol::Protocol, sequence::Sequence)
  scanner_ = scanner(protocol)
  checkMeasurable(scanner_)
  configure(scanner_, sequence)
  back = state(scanner_) == ScannerState.PREPARED ? ScannerState.PREPARED : ScannerState.SYSTEM_ON
  arm(scanner_)
  completed = false
  try
    result = f()
    completed = true
    return result
  finally
    try
      try
        disarm(scanner_; target = back)
      finally
        awaitWindowClosed(scanner_)
      end
    catch e
      completed && rethrow()
      @error "Could not disarm the scanner after a failed measurement" exception = (e, catch_backtrace())
    end
  end
end

"""
    runSequenceHandlingEvents(protocol, buffer)

Runs one trigger window into `buffer` (`runSequence(buffer, scanner)`) on the producer thread of
the scanner, as `protocol.seqMeasState.producer`, and handles the events of `protocol` until it
ends. A cancel request throws a `CancelException` at once; the `disarm` of
[`withArmedScanner`](@ref) then ramps down the running window and stops the producer. A failed
window throws a `TaskFailedException`.
"""
function runSequenceHandlingEvents(protocol::Protocol, buffer::StorageBuffer)
  scanner_ = scanner(protocol)
  producer = @tspawnat scanner_.generalParams.producerThreadID runSequence(buffer, scanner_)
  protocol.seqMeasState.producer = producer
  while !istaskdone(producer)
    handleEvents(protocol)
    protocol.cancelled && throw(CancelException())
    sleep(0.05)
  end
  wait(producer)
  return nothing
end

# Push every chunk of `channel` into `buffer` until the channel is closed and empty
drain!(buffer::StorageBuffer, channel::Channel) = foreach(chunk -> push!(buffer, chunk), channel)
asyncConsumer(measState::SequenceMeasState) = drain!(measState.sequenceBuffer, measState.channel)