@testitem "MPIForceProtocol" setup = [TestConfig, SimulatedScanner, SequenceFixtures, ProtocolEvents] begin
  using Unitful

  daq = getDAQ(simulatedScanner)
  function newProtocol()
    sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))
    protocol = MPIForceProtocol(name = "MPIForceTest", description = "", scanner = simulatedScanner, params = MPIForceProtocolParams(sequence = sequence))
    init(protocol)
    return protocol
  end

  @testset "Measurement" begin
    protocol = newProtocol()
    withExecution(simulatedScanner, protocol) do user
      @test nextEvent(user) isa FinishedNotificationEvent
      progress = request(user, ProgressQueryEvent())
      @test (progress.done, progress.total) == (0, 3)
      put!(user, FinishedAckEvent())
      @test executionEnded(protocol)
      @test !istaskfailed(protocol.executeTask)
    end
    @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)
  end

  # Slowed down, the sequence takes 4.8 s and is ramped down early
  setDAQParams!(daq; speedUp = 1e-4)
  @testset "Cancel" begin
    protocol = newProtocol()
    withExecution(simulatedScanner, protocol) do user
      @test timedwait(() -> protocol.measuring, 30.0) == :ok
      progress = request(user, ProgressQueryEvent())
      @test progress.total == 3
      @test 0 <= progress.done <= 3
      @test (@elapsed @test request(user, CancelEvent()) == OperationSuccessfulEvent(CancelEvent())) < 4.0
      @test executionEnded(protocol)
    end
    @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)
  end

  @testset "Stop" begin
    protocol = newProtocol()
    withExecution(simulatedScanner, protocol) do user
      @test timedwait(() -> protocol.measuring, 30.0) == :ok
      # The stop ramps down and ends the experiment early; the protocol then finishes
      @test request(user, PauseEvent()) == OperationSuccessfulEvent(StopEvent())
      @test nextEvent(user) isa FinishedNotificationEvent
      put!(user, FinishedAckEvent())
      @test executionEnded(protocol)
    end
    @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)
  end

  close(simulatedScanner)
end
