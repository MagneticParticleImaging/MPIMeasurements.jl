@testitem "RobotBasedMagneticFieldStaticProtocol" setup = [TestConfig, SimulatedScanner, SequenceFixtures, ProtocolEvents] begin
  using Unitful

  prepareRobot(simulatedScanner)
  daq = getDAQ(simulatedScanner)
  sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))
  positions = MPIMeasurements.MPIFiles.RegularGridPositions([2, 1, 1], [2.0, 1.0, 1.0] .* u"mm", [10.0, 10.0, 10.0] .* u"mm")
  params = RobotBasedMagneticFieldStaticProtocolParams(sequence = sequence, positions = positions)
  protocol = RobotBasedMagneticFieldStaticProtocol(name = "MagneticFieldStaticTest", description = "", scanner = simulatedScanner, params = params)
  init(protocol)

  function measure(protocol)
    withExecution(simulatedScanner, protocol) do user
      @test nextEvent(user) isa FinishedNotificationEvent
      progress = request(user, ProgressQueryEvent())
      @test (progress.done, progress.total) == (3, 2)
      filename = joinpath(mktempdir(), "field.h5")
      @test request(user, FileStorageRequestEvent(filename)) == StorageSuccessEvent(filename)
      @test isfile(filename)
      put!(user, FinishedAckEvent())
      @test executionEnded(protocol)
      @test !istaskfailed(protocol.executeTask)
    end
  end

  # Slowed down, the field is measured during the sequence
  setDAQParams!(daq; speedUp = 1e-3)
  @test_logs min_level = Base.CoreLogging.Warn measure(protocol)
  # Sped up, the sequence is over before the field is measured
  setDAQParams!(daq; speedUp = 1e6)
  @test_logs (:warn, "Magnetic field was measured too late") (:warn, "Magnetic field was measured too late") min_level = Base.CoreLogging.Warn measure(protocol)
  @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)

  close(simulatedScanner)
end

@testitem "RobotBasedTDesignFieldProtocol" setup = [TestConfig, SimulatedScanner, SequenceFixtures, ProtocolEvents] begin
  using Unitful

  prepareRobot(simulatedScanner)
  setDAQParams!(getDAQ(simulatedScanner); speedUp = 1e-2)
  sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))
  params = RobotBasedTDesignFieldProtocolParams(sequence = sequence, radius = 2.0u"mm", center = ScannerCoords([10.0, 10.0, 10.0] .* u"mm"), N = 7, T = 2)
  protocol = RobotBasedTDesignFieldProtocol(name = "TDesignFieldTest", description = "", scanner = simulatedScanner, params = params)
  init(protocol)
  @test length(protocol.positions) == 7

  withExecution(simulatedScanner, protocol) do user
    @test nextEvent(user) isa FinishedNotificationEvent
    progress = request(user, ProgressQueryEvent())
    @test (progress.done, progress.total) == (8, 7)
    @test timedwait(() -> istaskdone(protocol.finalizer), 30.0) == :ok
    # The simulated gauss meter measures the same field everywhere. A column can stay zero: the
    # task that stores the field reads `protocol.currPos` only when it starts, which can be after
    # the protocol has moved on to the next position.
    @test all(field -> iszero(field) || field ≈ [1.0e-3, 2.0e-3, 3.0e-3], eachcol(protocol.measurement))
    @test !all(iszero, protocol.measurement)

    # Storing requires the sensor correction of a LakeShore gauss meter and ends the protocol
    filename = joinpath(mktempdir(), "tdesign.h5")
    @test_broken request(user, FileStorageRequestEvent(filename)) == StorageSuccessEvent(filename)
    @test executionEnded(protocol)
  end

  close(simulatedScanner)
end
