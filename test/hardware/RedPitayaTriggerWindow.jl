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
  sampleRate, windowDuration, rampDown, triggerSource, numFramesToRead, readData,
  rxChannelIndicesMeasurement, rxChannelIndicesReference, AbstractDAQ, enterAcquisitionMode,
  enterConfigurationMode, softwareTrigger!, waitForSequenceEnd
using Unitful

const RPS = MPIMeasurements.RedPitayaDAQServer

scannerName = get(ARGS, 1, "SimpleRedPitayaScanner")
sequenceName = get(ARGS, 2, "1DSequence")

scanner = MPIScanner(scannerName)
daq = getDAQ(scanner)
sequence = Sequence(scanner, sequenceName)
acqNumFrames(sequence, length(ARGS) >= 3 ? parse(Int, ARGS[3]) : 30)
numFrames = acqNumFrames(sequence) * acqNumFrameAverages(sequence)

# Server mode, master trigger and write pointer of the master Red Pitaya
function serverState(daq)
  try
    return (mode = RPS.serverMode(daq.rpc), trigger = RPS.masterTrigger(daq.rpc), wp = RPS.currentWP(daq.rpc))
  catch e
    return (error = sprint(showerror, e),)
  end
end

# Start and end of a trigger window, as the scanner controller runs them
startWindow(daq) = (enterAcquisitionMode(daq); softwareTrigger!(daq, true))
stopWindow(daq) = (softwareTrigger!(daq, false); enterConfigurationMode(daq))

function measure(daq, sequence, numFrames)
  setup(daq, sequence)
  channel = Channel{channelType(daq)}(Inf)
  elapsed = @elapsed begin
    startWindow(daq)
    streamRxData!(channel, daq, numFramesToRead(daq))
    waitForSequenceEnd(daq)
    stopWindow(daq)
  end
  close(channel)
  chunks = collect(channel)
  numSamples = sum(chunk -> size(chunk.samples, 2), chunks; init = 0)
  @info "Complete window" numFrames numChunks = length(chunks) numSamples elapsed
  return numSamples, chunks[1].samples, chunks[cld(length(chunks), 2)].samples
end

# Shift of `b` against `a` in samples (within ±maxShift) with the smallest difference over `len`
# samples, and the RMS of that difference relative to the RMS of `a`
function alignment(a, b, maxShift, len)
  seg = Float64.(a[maxShift+1:maxShift+len])
  best = (Inf, 0)
  for s in -maxShift:maxShift
    d = sum(abs2, seg .- view(b, maxShift+1+s:maxShift+len+s))
    d < best[1] && (best = (d, s))
  end
  rmsA = sqrt(sum(abs2, seg) / len)
  return (shift = best[2], relDiff = sqrt(best[1] / len) / max(rmsA, eps()), rmsA)
end

function compareWindows(label, a, b, maxShift)
  for ch in axes(a, 1)
    result = alignment(view(a, ch, :), view(b, ch, :), maxShift, 10 * maxShift)
    @info "$label, channel $ch" result...
    result.shift == 0 || @warn "$label, channel $ch: the data is shifted against window 1; the sequence did not start at the trigger" result.shift
  end
end

try
  setup(daq, sequence)
  @info "Timing" triggerSource(daq) getTiming(daq) sampleRate(daq) windowDuration(daq)
  abortAfter = length(ARGS) >= 4 ? parse(Float64, ARGS[4]) : ustrip(u"s", windowDuration(daq)) / 2
  samplesPerPeriod = RPS.samplesPerPeriod(daq.rpc)
  @info "Samples per period" samplesPerPeriod

  println("\n=== 1. Complete window ===")
  expectedSamples, first1, middle1 = measure(daq, sequence, numFrames)
  @info "State after window 1" serverState(daq)...

  println("\n=== 2. Window aborted after $abortAfter s ===")
  setup(daq, sequence)
  channel = Channel{channelType(daq)}(Inf)
  startWindow(daq)
  producer = Threads.@spawn streamRxData!(channel, daq, numFrames)
  sleep(abortAfter)
  before = currentSample(daq)
  rampTime = @elapsed reached = rampDown(daq)
  @info "Ramped down (check on the oscilloscope: ramp, no hard stop)" before reached rampTime
  interruptStart = time()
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

  # The producer has connected again; follow the server until the mode stays put
  println("Server state after the interrupt (time since interruptProducer):")
  lastKey = nothing
  pollEnd = time() + 8
  while time() < pollEnd
    s = serverState(daq)
    key = haskey(s, :error) ? s.error : (s.mode, s.trigger)
    if key != lastKey
      println("  t = ", round(time() - interruptStart; digits = 2), " s: ", s)
      lastKey = key
    end
    sleep(0.25)
  end
  println("  t = ", round(time() - interruptStart; digits = 2), " s: ", serverState(daq))

  stopWindow(daq) # enterConfigurationMode reconnects the closed connections
  @info "State after the end of the window" serverState(daq)...
  close(channel)
  @info "Data of the aborted window" numChunks = length(collect(channel))

  println("\n=== 3. Complete window after the abort ===")
  @info "State before window 3" serverState(daq)...
  numSamples, first3, middle3 = measure(daq, sequence, numFrames)
  numSamples == expectedSamples || @warn "The window after the abort has a different number of samples" numSamples expectedSamples
  @info "State after window 3" serverState(daq)...
  # Same sequence, same start sample: expected shift 0 and a small difference (noise)
  compareWindows("Window 3 vs 1, first chunk", first1, first3, samplesPerPeriod)
  compareWindows("Window 3 vs 1, middle chunk", middle1, middle3, samplesPerPeriod)

  println("\n=== 4. Complete window read with readData ===")
  # Same loop as the default `streamRxData!` of all DAQs (chunks of ~0.1 s), timed per chunk
  setup(daq, sequence)
  n = numFramesToRead(daq)
  timing = getTiming(daq)
  samplesPerFrame = (timing.down - timing.start) ÷ n
  rate = ustrip(u"Hz", sampleRate(daq))
  frameDuration = windowDuration(daq) / n
  framesPerChunk = max(1, min(n, floor(Int, 0.1 / ustrip(u"s", frameDuration))))
  @info "Frames" n numFrames samplesPerFrame framesPerChunk chunkDuration = framesPerChunk * samplesPerFrame / rate rxChannelIndicesMeasurement(daq) rxChannelIndicesReference(daq)
  chunks = Array{Float32, 4}[]
  rows = NamedTuple[]
  readError = nothing
  t0 = time()
  startWindow(daq)
  try
    for startFrame in 1:framesPerChunk:n
      k = min(framesPerChunk, n - startFrame + 1)
      callStart = time() - t0
      duration = @elapsed push!(chunks, readData(daq, startFrame, k))
      # lag: how far the write pointer is ahead of the last sample read, in seconds
      lag = (currentSample(daq) - (timing.start + (startFrame + k - 1) * samplesPerFrame)) / rate
      push!(rows, (; startFrame, callStart, duration, lag))
    end
  catch e
    readError = e
  end
  if isnothing(readError)
    waitForSequenceEnd(daq)
  end
  stopWindow(daq)
  println("chunk | start frame | call start / s | duration / s | lag / s")
  for (i, r) in enumerate(rows)
    (i <= 5 || i % 5 == 0 || i > length(rows) - 3) || continue
    println(lpad(i, 5), " | ", lpad(r.startFrame, 11), " | ", lpad(round(r.callStart; digits = 3), 14), " | ",
      lpad(round(r.duration; digits = 3), 12), " | ", lpad(round(r.lag; digits = 3), 7))
  end
  if length(rows) > 1
    durations = [r.duration for r in rows[2:end]]
    @info "readData per chunk (without the first)" mean = sum(durations) / length(durations) maximum(durations) dataPerChunk = framesPerChunk * samplesPerFrame / rate
  end
  if isnothing(readError)
    frames = cat(chunks...; dims = 4)
    @info "Window read with readData" numChunks = length(chunks) size(frames) extrema(frames)
    size(frames, 4) == n || @warn "readData returned a different number of frames" size(frames, 4) n
  else
    @error "readData failed after $(length(rows)) chunks" exception = readError
  end
finally
  close(scanner)
end
