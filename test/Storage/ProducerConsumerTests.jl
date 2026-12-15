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
    @test state(robot) == RobotState.READY
    @test state(workingAmp) == false
    @test failingAmp.turnOffCalls == 1
    @test state(scanner_) == ScannerState.SYSTEM_ON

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
    @test state(robot) == RobotState.READY
    @test state(simulatedScanner) == ScannerState.SYSTEM_ON

    # The window ends and the devices are switched back if producing fails
    closedChannel = Channel{MPIMeasurements.channelType(daq)}(1)
    close(closedChannel)
    @test_throws InvalidStateException withArmedScanner(() -> runSequence(closedChannel, simulatedScanner), protocol, sequence)
    @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)
    @test getACStatus(su) == false
    @test state(robot) == RobotState.READY

    # A failing buffer ends the window instead of blocking the producer
    struct FailingBuffer <: MPIMeasurements.SinkBuffer end
    Base.push!(::FailingBuffer, frames) = error("the buffer failed")
    @test_throws TaskFailedException withArmedScanner(() -> runSequence(FailingBuffer(), simulatedScanner), protocol, sequence)
    @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)
  end
  close(simulatedScanner)
end

@testitem "withPreparedScanner" setup = [TestConfig, TestStubs, SimulatedScanner, SequenceFixtures] begin
  using MPIMeasurements: IllegalStateException
  protocol = ScannerProtocol(simulatedScanner)
  sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))
  daq = getDAQ(simulatedScanner)
  MPIMeasurements.setup(daq, sequence)

  # The measurements return to ScannerState.PREPARED, the scanner to ScannerState.SYSTEM_ON afterwards
  states = withPreparedScanner(protocol, sequence) do
    s = [state(simulatedScanner)]
    withArmedScanner(() -> push!(s, state(simulatedScanner)), protocol, sequence)
    push!(s, state(simulatedScanner))
  end
  @test states == [ScannerState.PREPARED, ScannerState.READY, ScannerState.PREPARED]
  @test state(simulatedScanner) == ScannerState.SYSTEM_ON
  @test_throws "failed" withPreparedScanner(() -> error("failed"), protocol, sequence)
  @test state(simulatedScanner) == ScannerState.SYSTEM_ON

  # Without high power no measurement starts
  highPowerOff(simulatedScanner)
  @test_throws "high power of the scanner is off" withPreparedScanner(() -> error("not reached"), protocol, sequence)
  @test_throws IllegalStateException withArmedScanner(() -> error("not reached"), protocol, sequence)
  @test state(simulatedScanner) == ScannerState.STANDBY
  highPowerOn(simulatedScanner)
  close(simulatedScanner)
end
