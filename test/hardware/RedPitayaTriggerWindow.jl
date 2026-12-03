# Trigger windows of a Red Pitaya DAQ through the DAQ hooks: a complete measurement, an aborted
# measurement and a second complete measurement after the abort. See README.md in this folder.
#
#   julia --project=<environment with MPIMeasurements> RedPitayaTriggerWindow.jl [scanner] [sequence] [numFrames] [abortAfter]
#
# `scanner` is the name of a scanner configuration (default "SimpleRedPitayaScanner"), `sequence` the
# name of one of its sequences (default "1DSequence"), `numFrames` the number of frames of each window
# (default 30; a frame of "1DSequence" takes 0.1 s) and `abortAfter` the time in seconds after the
# trigger at which the second window is aborted (default: half of the window duration).
using MPIMeasurements
using MPIMeasurements: setup, startProducer, interruptProducer, channelType, getTiming, currentSample,
  sampleRate, windowDuration, rampDown, triggerSource, asyncProducer, endSequence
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
  elapsed = @elapsed finish = asyncProducer(channel, daq, sequence)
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
  producer = Threads.@spawn startProducer(channel, daq, numFrames)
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
finally
  close(scanner)
end
