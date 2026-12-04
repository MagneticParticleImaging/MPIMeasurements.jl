@testitem "RobotBasedSystemMatrixProtocol init" setup = [TestConfig, SequenceFixtures] begin
  using Unitful

  @testset "RobotBasedSystemMatrixProtocol init" begin
    scanner_ = MPIScanner("TestSimpleSimulatedScanner")
    namedPositions(getRobot(scanner_))["park"] = [10.0, 10.0, 10.0] .* u"mm"
    sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))
    positions = MPIMeasurements.MPIFiles.RegularGridPositions([2, 1, 1], [2.0, 1.0, 1.0] .* u"mm", [10.0, 10.0, 10.0] .* u"mm")

    params = RobotBasedSystemMatrixProtocolParams(waitTime = 0.0, bgFrames = 1, fgFrames = 1, bgMeas = 2, sequence = sequence, positions = positions)
    protocol = RobotBasedSystemMatrixProtocol(name = "RobotBasedSystemMatrix", description = "", scanner = scanner_, params = params)
    init(protocol)
    @test protocol.systemMeasState.measIsBGPos == [true, false, false, true]
    @test size(protocol.systemMeasState.signals, 4) == 4

    # The background positions are added to the measured positions, not to the configured ones,
    # so that the protocol can be initialized again
    @test protocol.params.positions === positions
    init(protocol)
    @test protocol.systemMeasState.measIsBGPos == [true, false, false, true]

    protocol.params.bgMeas = 1
    init(protocol)
    @test protocol.systemMeasState.measIsBGPos == [true, false, false]
  end
end

@testitem "RobotBasedSystemMatrixProtocol measurement" setup = [TestConfig, SimulatedScanner, SequenceFixtures, ProtocolEvents] begin
  using Unitful
  using Dates
  const MF = MPIMeasurements.MPIFiles

  prepareRobot(simulatedScanner)
  daq = getDAQ(simulatedScanner)
  setDAQParams!(daq; frameDelay = 0.02u"s")

  protocolName = "RobotBasedSystemMatrixMeasurementTest"
  function newProtocol()
    sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))
    positions = MF.RegularGridPositions([3, 1, 1], [2.0, 1.0, 1.0] .* u"mm", [10.0, 10.0, 10.0] .* u"mm")
    params = RobotBasedSystemMatrixProtocolParams(waitTime = 0.0, bgFrames = 1, fgFrames = 2, bgMeas = 2, sequence = sequence, positions = positions)
    protocol = RobotBasedSystemMatrixProtocol(name = protocolName, description = "", scanner = simulatedScanner, params = params)
    init(protocol)
    return protocol
  end

  # Interrupts the measurement after two positions. The first positions include compiling the
  # protocol, which takes about 40 s on Julia 1.10 when this test item runs alone.
  function testCancel()
    protocol = newProtocol()
    withExecution(simulatedScanner, protocol) do user
      @test timedwait(() -> protocol.systemMeasState.currPos > 2, 120.0) == :ok
      @test request(user, CancelEvent()) == OperationSuccessfulEvent(CancelEvent())
      @test executionEnded(protocol)
    end
    return nothing
  end

  # Resumes the interrupted measurement, pauses it and stores the system matrix
  function testResume()
    protocol = newProtocol()
    withExecution(simulatedScanner, protocol) do user
      question = nextEvent(user)
      @test question isa DecisionEvent
      put!(user, AnswerEvent(true, question))
      @test startswith(answerChoice(user, "No").message, "Current position is")
      # The stored sequence has the number of frames of the last position
      @test startswith(answerChoice(user, "Use").message, "Stored sequence does not match")
      @test protocol.restored || protocol.systemMeasState.currPos > 3

      @test request(user, PauseEvent()) == OperationSuccessfulEvent(PauseEvent())
      progress = request(user, ProgressQueryEvent())
      @test progress.done < progress.total == 5
      # Background frame of the first position
      @test request(user, DataQueryEvent("BG")).data == protocol.systemMeasState.signals[:, :, :, 1:1]
      @test request(user, ResumeEvent()) == OperationSuccessfulEvent(ResumeEvent())
      @test nextEvent(user) isa FinishedNotificationEvent
      @test request(user, PauseEvent()) == OperationUnsuccessfulEvent(PauseEvent())

      signals = protocol.systemMeasState.signals
      @test size(signals) == (625, 1, 2, 8)
      @test all(frame -> !all(iszero, view(signals, :, :, :, frame)), axes(signals, 4))
      @test protocol.systemMeasState.measIsBGFrame == [true, false, false, false, false, false, false, true]
      @test size(request(user, DataQueryEvent("SIGNAL")).data) == (625, 1, 2, 1)

      mdf = MF.defaultMDFv2InMemory()
      MF.studyName(mdf, "ProtocolTest")
      MF.studyTime(mdf, now())
      reply = request(user, DatasetStoreStorageRequestEvent(MF.MDFDatasetStore(mktempdir()), mdf))
      @test reply isa StorageSuccessEvent
      file = MF.MDFFile(reply.filename)
      @test MF.measIsBackgroundFrame(file) == protocol.systemMeasState.measIsBGFrame
      # Positions with background positions are not `GridPositions`, so the calibration
      # parameters such as the grid size are not stored
      @test_broken MF.calibSize(file) == [3, 1, 1]
      close(file)

      # After the last position, the background query fails with a `BoundsError` and ends the protocol
      @test_broken request(user, DataQueryEvent("BG")) isa DataAnswerEvent
      @test executionEnded(protocol)
    end
    return nothing
  end

  protocolDir = joinpath(MPIMeasurements.dir(simulatedScanner), protocolName)
  rm(protocolDir, recursive = true, force = true)
  try
    @testset "Cancel" testCancel()
    @testset "Resume" testResume()
  finally
    # Memory-mapped files cannot be removed on Windows before the arrays are finalized
    collectMappedArrays()
    rm(protocolDir, recursive = true, force = true)
  end
  close(simulatedScanner)
end
