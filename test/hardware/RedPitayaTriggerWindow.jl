# Trigger windows of a Red Pitaya DAQ through the DAQ hooks: a complete measurement, an aborted
# measurement, a second complete measurement after the abort and a measurement read with
# `readData`. See README.md in this folder.
#
#   julia --project=<environment with MPIMeasurements> RedPitayaTriggerWindow.jl [scanner] [sequence] [numFrames] [abortAfter]
#
# `scanner` is the name of a scanner configuration (default "SimpleRedPitayaScanner"), `sequence` the
# name of one of its sequences (default "1DSequence"), `numFrames` the number of frames of each window
# (default 30; a frame of "1DSequence" takes 0.1 s) and `abortAfter` the time in seconds after the
# trigger at which the second window is aborted (default: half of the window duration).
using MPIMeasurements
using MPIMeasurements: setup, streamRxData!, interruptProducer, channelType, getTiming, currentSample,
  sampleRate, windowDuration, rampDown, triggerSource, asyncProducer, endSequence, numFramesToRead,
  readData, rxChannelIndicesMeasurement, rxChannelIndicesReference, AbstractDAQ
using Unitful

scannerName = get(ARGS, 1, "SimpleRedPitayaScanner")
sequenceName = get(ARGS, 2, "1DSequence")

scanner = MPIScanner(scannerName)
daq = getDAQ(scanner)
sequence = Sequence(scanner, sequenceName)
acqNumFrames(sequence, length(ARGS) >= 3 ? parse(Int, ARGS[3]) : 30)
numFrames = acqNumFrames(sequence) * acqNumFrameAverages(sequence)

function measure(daq, sequence, numFrames)
  setup(daq, sequence)
  channel = Channel{channelType(daq)}(Inf)
  elapsed = @elapsed finish = asyncProducer(channel, daq)
  endSequence(daq, finish)
  close(channel)
  chunks = collect(channel)
  numSamples = sum(chunk -> size(chunk.samples, 2), chunks; init = 0)
  @info "Complete window" numFrames numChunks = length(chunks) numSamples elapsed
  return numSamples
end

try
  setup(daq, sequence)
  @info "Timing" triggerSource(daq) getTiming(daq) sampleRate(daq) windowDuration(daq)
  abortAfter = length(ARGS) >= 4 ? parse(Float64, ARGS[4]) : ustrip(u"s", windowDuration(daq)) / 2

  println("\n=== 1. Complete window ===")
  expectedSamples = measure(daq, sequence, numFrames)

  println("\n=== 2. Window aborted after $abortAfter s ===")
  setup(daq, sequence)
  channel = Channel{channelType(daq)}(Inf)
  startTx(daq)
  producer = Threads.@spawn streamRxData!(channel, daq, numFrames)
  sleep(abortAfter)
  before = currentSample(daq)
  rampTime = @elapsed reached = rampDown(daq)
  @info "Ramped down" before reached rampTime
  interruptTime = @elapsed begin
    interruptProducer(daq)
    while !istaskdone(producer)
      sleep(0.01)
    end
  end
  producerResult = try
    fetch(producer)
    "returned"
  catch e
    "threw: " * sprint(showerror, e isa TaskFailedException ? e.task.exception : e)
  end
  @info "Producer ended" interruptTime producerResult
  stopTx(daq) # reconnects the closed connections
  close(channel)
  @info "Data of the aborted window" numChunks = length(collect(channel))

  println("\n=== 3. Complete window after the abort ===")
  numSamples = measure(daq, sequence, numFrames)
  numSamples == expectedSamples || @warn "The window after the abort has a different number of samples" numSamples expectedSamples

  println("
=== 4. Complete window read with readData ===")
  # The default `streamRxData!` of all DAQs reads the frames with `readData` in chunks of ~0.1 s
  setup(daq, sequence)
  @info "Frames" numFramesToRead(daq) numFrames rxChannelIndicesMeasurement(daq) rxChannelIndicesReference(daq)
  channel = Channel{Array{Float32, 4}}(Inf)
  startTx(daq)
  try
    elapsed = @elapsed invoke(streamRxData!, Tuple{Channel, AbstractDAQ, Any}, channel, daq, numFramesToRead(daq))
    endSequence(daq, getTiming(daq).finish)
  catch
    stopTx(daq)
    rethrow()
  end
  close(channel)
  chunks = collect(channel)
  frames = cat(chunks...; dims = 4)
  @info "Window read with readData" numChunks = length(chunks) size(frames) elapsed extrema(frames)
  size(frames, 4) == numFramesToRead(daq) || @warn "readData returned a different number of frames" size(frames, 4) numFramesToRead(daq)
finally
  close(scanner)
end
