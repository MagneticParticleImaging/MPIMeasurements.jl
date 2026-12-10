@testitem "ContinousMeasurementProtocol" setup = [TestConfig, SimulatedScanner, SequenceFixtures, ProtocolEvents] begin
  using Unitful
  const MF = MPIMeasurements.MPIFiles

  sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))
  params = ContinousMeasurementProtocolParams(sequence = sequence, fgFrames = 2, bgFrames = 1, pause = 0.01u"s")
  protocol = ContinousMeasurementProtocol(name = "ContinousMeasurementTest", description = "", scanner = simulatedScanner, params = params)
  init(protocol)
  @test timeEstimate(protocol) == "∞"

  withExecution(simulatedScanner, protocol) do user
    question = nextEvent(user)
    @test isnothing(request(user, DataQueryEvent("BG")).data)
    put!(user, ChoiceAnswerEvent(2, question))
    answerChoice(user, "Continue")

    # The protocol measures until it is cancelled
    @test timedwait(() -> protocol.counter >= 2, 30.0) == :ok
    progress = request(user, ProgressQueryEvent())
    @test progress.done >= 2
    @test progress.unit == "Measurements"
    reply = request(user, DataQueryEvent("BG"))
    @test reply isa DataAnswerEvent
    @test size(MF.measData(reply.data)) == (625, 1, 2, 1)
    reply = request(user, DataQueryEvent("FG"))
    @test reply isa DataAnswerEvent
    # The foreground measurements have the number of background frames instead of `fgFrames`
    @test_broken size(MF.measData(reply.data)) == (625, 1, 2, 2)
    @test request(user, DataQueryEvent("UNKNOWN")) isa MPIMeasurements.UnknownDataQueryEvent

    @test request(user, PauseEvent()) == OperationSuccessfulEvent(PauseEvent())
    counter = protocol.counter
    sleep(0.1)
    @test protocol.counter == counter
    @test request(user, ResumeEvent()) == OperationSuccessfulEvent(ResumeEvent())
    @test timedwait(() -> protocol.counter > counter, 30.0) == :ok

    @test request(user, CancelEvent()) == OperationSuccessfulEvent(CancelEvent())
    @test executionEnded(protocol)
  end

  close(simulatedScanner)
end
