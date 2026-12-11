@testitem "withArmedScanner device cleanup" setup = [TestConfig, TestDevices, TestStubs] begin
  @testset "withArmedScanner device cleanup" begin
    scanner_ = MPIScanner("TestProducerCleanupScanner")
    protocol = ScannerProtocol(scanner_)
    sequence = Sequence(joinpath(@__DIR__, "..", "Sequences", "TOML", "SimulatedScannerSequence.toml"))

    su = getSurveillanceUnit(scanner_)
    tempControl = getTemperatureController(scanner_)
    robot = getDevice(scanner_, SimulatedRobot)
    enable(robot)
    workingAmp = getDevice(scanner_, SimulatedAmplifier)
    failingAmp = getDevice(scanner_, TestFailingAmplifier)

    # The failing amplifier is turned on after the robot has been disabled and the AC power
    # switched on; arming fails and switches everything back
    @test_throws "failing_amplifier failed to turn on" withArmedScanner(() -> error("not reached"), protocol, sequence)
    @test getACStatus(su) == false
    @test tempControl.controlEnabled
    @test state(robot) == MPIMeasurements.READY
    @test state(workingAmp) == false
    @test failingAmp.turnOffCalls == 1
    @test state(scanner_) == SC_SYSTEM_ON

    close(scanner_)
  end
end

@testitem "runSequence with the simulated DAQ" setup = [TestConfig, TestStubs, SimulatedScanner, SequenceFixtures] begin
  @testset "runSequence with the simulated DAQ" begin
    protocol = ScannerProtocol(simulatedScanner)
    sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))
    daq = getDAQ(simulatedScanner)
    su = getSurveillanceUnit(simulatedScanner)
    robot = getRobot(simulatedScanner)
    enable(robot)
    MPIMeasurements.setup(daq, sequence)

    # The window ends after all frames are produced
    channel = Channel{MPIMeasurements.channelType(daq)}(32)
    finish = withArmedScanner(() -> runSequence(channel, simulatedScanner), protocol, sequence)
    @test finish == MPIMeasurements.getTiming(daq).finish
    @test Base.n_avail(channel) == 6
    @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)
    @test getACStatus(su) == false
    @test state(robot) == MPIMeasurements.READY
    @test state(simulatedScanner) == SC_SYSTEM_ON

    # The window ends and the devices are switched back if producing fails
    closedChannel = Channel{MPIMeasurements.channelType(daq)}(1)
    close(closedChannel)
    @test_throws InvalidStateException withArmedScanner(() -> runSequence(closedChannel, simulatedScanner), protocol, sequence)
    @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)
    @test getACStatus(su) == false
    @test state(robot) == MPIMeasurements.READY

    # A failing buffer ends the window instead of blocking the producer
    struct FailingBuffer <: MPIMeasurements.SinkBuffer end
    Base.push!(::FailingBuffer, frames) = error("the buffer failed")
    @test_throws TaskFailedException withArmedScanner(() -> runSequence(FailingBuffer(), simulatedScanner), protocol, sequence)
    @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)
  end
  close(simulatedScanner)
end
