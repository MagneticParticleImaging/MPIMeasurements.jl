# Protocols of a Red Pitaya scanner through the protocol event API: measurements with background,
# a measurement cancelled while it runs, a continuous measurement and a robot-based system matrix.
# See README.md in this folder.
#
#   julia -t 4 --project=<environment with MPIMeasurements> RedPitayaProtocols.jl [scanner] [fgFrames]
#
# `scanner` is the name of a scanner configuration (default "SimpleRedPitayaScanner") with the
# protocols `MPIMeasurement`, `ContinousMeasurement` and `RobotBasedSystemMatrix`; `fgFrames` the
# number of foreground frames of the measurements (default 50; a frame of "1DSequence" takes 0.1 s).
using MPIMeasurements
using MPIMeasurements: SequenceNotRunningError, currentSample
using Dates

const MF = MPIMeasurements.MPIFiles

scannerName = get(ARGS, 1, "SimpleRedPitayaScanner")
fgFrames = length(ARGS) >= 2 ? parse(Int, ARGS[2]) : 50
bgFrames = 10

scanner = MPIScanner(scannerName)
neededThreads = maximum(getfield.(Ref(scanner.generalParams), (:producerThreadID, :consumerThreadID, :protocolThreadID)))
Threads.nthreads() >= neededThreads || error("The scanner uses thread $neededThreads; start Julia with `-t $neededThreads`.")
daq = getDAQ(scanner)
store = MF.MDFDatasetStore(mktempdir())

# Next event of the protocol; an `ExceptionEvent` is thrown
function nextEvent(user; timeout = 120.0)
  task = @async take!(user)
  timedwait(() -> istaskdone(task), timeout) == :ok || error("The protocol sent no event within $timeout s")
  event = fetch(task)
  event isa ExceptionEvent && throw(event.exception)
  return event
end

function request(user, event; timeout = 120.0)
  put!(user, event)
  return nextEvent(user; timeout)
end

function answerChoice(user, choice)
  question = nextEvent(user)
  question isa MultipleChoiceEvent || error("Expected a question, got $question")
  @info "Question: $(question.message) → $choice"
  put!(user, ChoiceAnswerEvent(findfirst(==(choice), question.choices), question))
end

function executionEnded(protocol; timeout = 60.0)
  return timedwait(() -> !isnothing(protocol.executeTask) && istaskdone(protocol.executeTask), timeout) == :ok
end

function loadProtocol(name; kwargs...)
  protocol = Protocol(name, scanner)
  for (key, value) in kwargs
    setproperty!(protocol.params, key, value)
  end
  init(protocol)
  return protocol
end

# Stores the measurement in the temporary dataset store and returns the file
function storeMeasurement(user, label)
  mdf = MF.defaultMDFv2InMemory()
  MF.studyName(mdf, "RedPitayaProtocols")
  MF.studyTime(mdf, now())
  reply = request(user, DatasetStoreStorageRequestEvent(store, mdf))
  reply isa StorageSuccessEvent || error("$label: storing failed: $reply")
  file = MF.MDFFile(reply.filename)
  data = MF.measData(file)
  @info "$label: stored" reply.filename size(data) extrema(data) bgFrames = count(MF.measIsBackgroundFrame(file))
  all(isfinite, data) || @warn "$label: the stored data contains values that are not finite"
  all(iszero, data) && @warn "$label: the stored data is zero"
  return file
end

# After a protocol the Red Pitaya must not be in a running sequence; a later protocol would talk
# to the DAQ at the same time as the remaining producer
function checkStopped(label)
  sample = try
    currentSample(daq)
  catch e
    e isa SequenceNotRunningError || rethrow()
    @info "$label: no sequence running"
    return
  end
  error("$label: the DAQ still reports a running sequence (sample $sample)")
end

# A cancelled protocol ends before its producer; the producer runs the sequence to its end
function waitForProducer(protocol, label)
  producer = protocol.seqMeasState.producer
  producerTime = @elapsed (timedwait(() -> istaskdone(producer), 30.0) == :ok || error("$label: the producer did not end"))
  @info "$label: producer ended" producerTime istaskfailed(producer)
end

function mpiMeasurement(label)
  protocol = loadProtocol("MPIMeasurement"; fgFrames, bgFrames, saveTemperatureData = true)
  user = execute(scanner, protocol)
  answerChoice(user, "Continue")
  answerChoice(user, "Continue")
  elapsed = @elapsed nextEvent(user) isa FinishedNotificationEvent || error("$label: expected the end of the measurement")
  @info "$label: measured" elapsed
  file = storeMeasurement(user, label)
  MF.acqNumFrames(file) == fgFrames + bgFrames || @warn "$label: wrong number of frames" MF.acqNumFrames(file) fgFrames + bgFrames
  temperatures = MPIMeasurements.read(protocol.protocolMeasState, MPIMeasurements.TemperatureBuffer)
  size(temperatures, 2) == fgFrames + bgFrames || @warn "$label: wrong number of temperature frames" size(temperatures)
  put!(user, FinishedAckEvent())
  executionEnded(protocol) || error("$label: the protocol did not end")
  checkStopped(label)
end

try
  println("\n=== 1. MPIMeasurement with background ($bgFrames + $fgFrames frames) ===")
  mpiMeasurement("Measurement 1")

  println("\n=== 2. MPIMeasurement cancelled during the foreground measurement ===")
  protocol = loadProtocol("MPIMeasurement"; fgFrames, measureBackground = false)
  user = execute(scanner, protocol)
  timedwait(() -> protocol.measuring, 120.0) == :ok || error("The measurement did not start")
  sleep(fgFrames * 0.1 / 2)
  cancelTime = @elapsed reply = request(user, CancelEvent())
  @info "Cancelled (check on the oscilloscope)" reply cancelTime
  reply == OperationSuccessfulEvent(CancelEvent()) || @warn "The measurement ended before the cancel; use more frames"
  executionEnded(protocol) || error("The cancelled protocol did not end")
  waitForProducer(protocol, "Cancelled measurement")
  checkStopped("Cancelled measurement")

  println("\n=== 3. MPIMeasurement after the cancel ===")
  mpiMeasurement("Measurement 3")

  println("\n=== 4. ContinousMeasurement, three measurements, then cancel ===")
  protocol = loadProtocol("ContinousMeasurement")
  user = execute(scanner, protocol)
  answerChoice(user, "Continue")
  answerChoice(user, "Continue")
  timedwait(() -> protocol.counter >= 3, 120.0) == :ok || error("The continuous measurement did not reach three measurements")
  reply = request(user, DataQueryEvent("FG"))
  reply isa DataAnswerEvent || error("No foreground data: $reply")
  @info "Continuous measurement" protocol.counter size(MF.measData(reply.data))
  @info "Cancelled" request(user, CancelEvent())
  executionEnded(protocol) || error("The continuous measurement did not end")
  waitForProducer(protocol, "Continuous measurement")
  checkStopped("Continuous measurement")

  println("\n=== 5. RobotBasedSystemMatrix with the simulated robot ===")
  robot = getRobot(scanner)
  enable(robot)
  doReferenceDrive(robot)
  disable(robot)
  protocol = loadProtocol("RobotBasedSystemMatrix")
  user = execute(scanner, protocol)
  numPositions = length(protocol.systemMeasState.measIsBGPos)
  elapsed = @elapsed while true
    event = nextEvent(user; timeout = 300.0)
    if event isa DecisionEvent # existing calibration data of an earlier run
      @info "Question: $(event.message) → no"
      put!(user, AnswerEvent(false, event))
    elseif event isa FinishedNotificationEvent
      break
    else
      error("Unexpected event $event")
    end
  end
  @info "System matrix measured" numPositions elapsed
  file = storeMeasurement(user, "System matrix")
  MF.measIsBackgroundFrame(file) == protocol.systemMeasState.measIsBGFrame || @warn "The stored background frames differ from the measured ones"
  put!(user, FinishedAckEvent())
  executionEnded(protocol) || error("The system matrix protocol did not end")
  checkStopped("System matrix")

  println("\n=== 6. MPIMeasurement after all protocols ===")
  mpiMeasurement("Measurement 6")
finally
  close(scanner)
end
