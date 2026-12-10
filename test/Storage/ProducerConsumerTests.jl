@testitem "asyncProducer device cleanup" setup = [TestConfig, TestDevices, TestStubs] begin
  @testset "asyncProducer device cleanup" begin
    scanner_ = MPIScanner("TestProducerCleanupScanner")
    protocol = ScannerProtocol(scanner_)
    sequence = Sequence(joinpath(@__DIR__, "..", "Sequences", "TOML", "SimulatedScannerSequence.toml"))

    su = getSurveillanceUnit(scanner_)
    tempControl = getTemperatureController(scanner_)
    robot = getDevice(scanner_, SimulatedRobot)
    enable(robot)
    workingAmp = getDevice(scanner_, SimulatedAmplifier)
    failingAmp = getDevice(scanner_, TestFailingAmplifier)

    # The failing amplifier is turned on after the AC power, temperature control and
    # robot have been switched to their measurement state.
    @test_throws "failing_amplifier failed to turn on" MPIMeasurements.asyncProducer(Channel{Int}(1), protocol, sequence)
    @test getACStatus(su) == false
    @test tempControl.controlEnabled
    @test state(robot) == MPIMeasurements.READY
    @test state(workingAmp) == false
    @test failingAmp.turnOffCalls == 1

    close(scanner_)
  end
end

@testitem "asyncProducer with the simulated DAQ" setup = [TestConfig, TestStubs, SimulatedScanner, SequenceFixtures] begin
  @testset "asyncProducer with the simulated DAQ" begin
    protocol = ScannerProtocol(simulatedScanner)
    sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))
    daq = getDAQ(simulatedScanner)
    su = getSurveillanceUnit(simulatedScanner)
    robot = getRobot(simulatedScanner)
    enable(robot)
    MPIMeasurements.setup(daq, sequence)

    # The sequence is ended after all frames are produced
    channel = Channel{MPIMeasurements.channelType(daq)}(32)
    @test MPIMeasurements.asyncProducer(channel, protocol, sequence) == MPIMeasurements.getTiming(daq).finish
    @test Base.n_avail(channel) == 6
    @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)
    @test getACStatus(su) == false
    @test state(robot) == MPIMeasurements.READY

    # Tx is stopped and the devices are switched back if producing fails
    closedChannel = Channel{MPIMeasurements.channelType(daq)}(1)
    close(closedChannel)
    @test_throws InvalidStateException MPIMeasurements.asyncProducer(closedChannel, protocol, sequence)
    @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)
    @test getACStatus(su) == false
    @test state(robot) == MPIMeasurements.READY
  end
  close(simulatedScanner)
end
