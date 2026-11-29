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
