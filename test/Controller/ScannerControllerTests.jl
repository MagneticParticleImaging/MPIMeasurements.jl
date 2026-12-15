@testitem "Controller: states" begin
  @test atLeast(ScannerState.READY, ScannerState.SYSTEM_ON)
  @test atLeast(ScannerState.SYSTEM_ON, ScannerState.SYSTEM_ON)
  @test !atLeast(ScannerState.STANDBY, ScannerState.SYSTEM_ON)
  for s in (ScannerState.UNKNOWN, ScannerState.BOOTING, ScannerState.FAULT)
    @test !atLeast(s, ScannerState.CONTROL_ONLY)
  end
  @test Int(ScannerState.ACQUIRING) == 7
end

@testitem "Controller: configuration" begin
  using Unitful
  createController = MPIMeasurements.createController

  # Without a section `[Controller]`: a virtual controller that switches the high power on at startup
  c = createController(Dict{String, Any}())
  @test c isa VirtualScannerController
  @test MPIMeasurements.timeoutMargin(c) == 10.0u"s"
  @test state(c) == ScannerState.UNKNOWN
  startup(c)
  @test state(c) == ScannerState.SYSTEM_ON

  c = createController(Dict{String, Any}("Controller" => Dict{String, Any}(
    "type" => "VirtualScannerController", "highPowerOnAtStartup" => false, "timeoutMargin" => 3)))
  @test MPIMeasurements.timeoutMargin(c) == 3.0u"s"
  startup(c)
  @test state(c) == ScannerState.STANDBY
  startup(c)
  @test state(c) == ScannerState.STANDBY
  highPowerOn(c)
  @test state(c) == ScannerState.SYSTEM_ON

  section(p...) = Dict{String, Any}("Controller" => Dict{String, Any}(p...))
  @test_throws "controller type `NoSuchController` is unknown" createController(section("type" => "NoSuchController"))
  @test_throws "has no `type`" createController(section("timeoutMargin" => 3))
  @test_throws "unknown parameters foo" createController(section("type" => "VirtualScannerController", "foo" => 1))
end

@testitem "Controller: scanner" setup = [TestConfig, SequenceFixtures] begin
  using Unitful

  scanner = MPIScanner("TestSimpleSimulatedScanner")
  c = scanner.controller
  @test c isa VirtualScannerController
  @test MPIMeasurements.scanner(c) === scanner
  @test state(scanner) == ScannerState.SYSTEM_ON
  @test errorId(scanner) == 0

  # The deadline of a window is its duration plus the margin
  daq = getDAQ(scanner)
  MPIMeasurements.setup(daq, sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml")))
  @test MPIMeasurements.acquisitionTimeout(c) == MPIMeasurements.windowDuration(daq) + 10.0u"s"

  # A controller that expects a different trigger source than the DAQ has is refused
  mutable struct ExternalTriggerController <: ScannerController
    scanner::Union{MPIScanner, Nothing}
  end
  MPIMeasurements.expectedTriggerSource(::ExternalTriggerController) = :external
  external = ExternalTriggerController(nothing)
  @test_throws MPIMeasurements.ScannerConfigurationError attachScanner!(external, scanner)
  @test isnothing(external.scanner)

  close(scanner)
end

@testitem "Controller: amplifier selection" setup = [TestConfig, SequenceFixtures] begin
  noDeps() = Dict{String, Union{Device, Missing}}()
  amp(id, channel; kwargs...) = SimulatedAmplifier(deviceID = id, params = SimulatedAmplifierParams(; channelID = channel, kwargs...), dependencies = noDeps())
  sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))

  # Only the amplifiers of the channels of the sequence, sorted by device ID
  amps = [amp("b", "tx_main"; powerSupplyMode = AMP_HIGH_POWER_SUPPLY), amp("other", "tx_other"), amp("a", "tx_main")]
  cfg = MeasurementConfig(MPIMeasurements.getRequiredAmplifiers(amps, sequence))
  @test cfg.amplifiers == ["a" => AMP_LOW_POWER_SUPPLY, "b" => AMP_HIGH_POWER_SUPPLY]

  # Equal amplifiers give equal configurations
  same = MeasurementConfig([amps[1], amps[3]])
  @test same == cfg
  @test hash(same) == hash(cfg)
  @test MeasurementConfig([amps[3]]) != cfg

  # The amplifier of the test scanner amplifies another channel
  scanner = MPIScanner("TestSimpleSimulatedScanner")
  configure(scanner, sequence)
  @test isConfigured(scanner)
  @test activeConfig(scanner) == MeasurementConfig(Amplifier[])
  close(scanner)
end

@testitem "Controller: device handling" setup = [TestConfig, TestDevices, SequenceFixtures] begin
  using Dates
  using MPIMeasurements: SequenceNotRunningError, currentSample

  scanner = MPIScanner("TestSimpleSimulatedScanner")
  c = scanner.controller
  noDeps() = Dict{String, Union{Device, Missing}}()
  su = getSurveillanceUnit(scanner)
  amp = getDevice(scanner, "simulated_amplifier")
  tempControl = TestTemperatureController(deviceID = "tempControl", params = TestTemperatureControllerParams(), dependencies = noDeps(), present = true)
  scanner.devices["tempControl"] = tempControl
  robot = getRobot(scanner)
  enable(robot)
  doReferenceDrive(robot)
  daq = getDAQ(scanner)
  MPIMeasurements.setup(daq, sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml")))

  @testset "Measurement" begin
    configure(c, MeasurementConfig([amp]))
    arm(scanner)
    @test state(scanner) == ScannerState.READY
    @test su.acPowerEnabled
    @test amp.state
    @test state(robot) == RobotState.DISABLED

    startAcquisition(scanner)
    @test state(scanner) == ScannerState.ACQUIRING
    @test !tempControl.controlEnabled
    @test currentSample(daq) >= 0
    finishAcquisition(scanner)
    @test state(scanner) == ScannerState.READY
    @test tempControl.controlEnabled
    @test_throws SequenceNotRunningError currentSample(daq)

    # After an aborted window the temperature control stays off
    startAcquisition(scanner)
    finishAcquisition(scanner; aborted = true)
    @test !tempControl.controlEnabled
    @test_throws SequenceNotRunningError currentSample(daq)

    disarm(scanner)
    @test state(scanner) == ScannerState.SYSTEM_ON
    @test !su.acPowerEnabled
    @test !amp.state
    @test state(robot) == RobotState.READY
  end

  @testset "Disarm in a window switches the trigger off" begin
    arm(scanner)
    startAcquisition(scanner)
    disarm(scanner)
    @test state(scanner) == ScannerState.SYSTEM_ON
    @test !amp.state
    finishAcquisition(scanner)
    @test_throws SequenceNotRunningError currentSample(daq)
  end

  @testset "An amplifier that fails to turn on" begin
    failing = TestFailingAmplifier(deviceID = "failingAmp", params = TestFailingAmplifierParams(channelID = "tx_main"), dependencies = noDeps())
    scanner.devices["failingAmp"] = failing
    configure(c, MeasurementConfig([amp, failing]))
    @test_throws Exception arm(scanner)
    # Everything that was switched on is switched off again, the robots are enabled again
    @test state(scanner) == ScannerState.SYSTEM_ON
    @test failing.turnOffCalls == 1
    @test !amp.state
    @test !su.acPowerEnabled
    @test state(robot) == RobotState.READY
    delete!(scanner.devices, "failingAmp")
  end

  @testset "High power off disarms" begin
    configure(c, MeasurementConfig([amp]))
    arm(scanner)
    highPowerOff(scanner)
    @test state(scanner) == ScannerState.STANDBY
    @test !isConfigured(scanner)
    @test !amp.state
    @test state(robot) == RobotState.READY
    highPowerOn(scanner)
    waitForState(scanner, ScannerState.SYSTEM_ON)
    @test_throws "did not reach the state READY" waitForState(scanner, ScannerState.READY; timeout = Millisecond(100))
  end

  close(scanner)
end

@testitem "Controller: order of the DAQ hooks" setup = [TestConfig, FlexibleDAQs, SequenceFixtures] begin
  scanner = MPIScanner("TestFlexibleScanner")
  daq = getDAQ(scanner)
  sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))
  MPIMeasurements.setup(daq, sequence)
  configure(scanner, sequence)
  empty!(daq.calls)
  arm(scanner)
  startAcquisition(scanner)
  finishAcquisition(scanner)
  disarm(scanner)
  @test daq.calls == [:enterAcquisitionMode, :softwareTriggerOn, :softwareTriggerOff, :enterConfigurationMode]

  # An aborted window ramps down before the trigger goes off
  arm(scanner)
  empty!(daq.calls)
  @test_throws "failed in the window" runSequence(() -> error("failed in the window"), scanner)
  @test daq.calls == [:enterAcquisitionMode, :softwareTriggerOn, :rampDown, :softwareTriggerOff, :enterConfigurationMode]
  @test state(scanner) == ScannerState.READY

  # So does a `disarm` in a window
  startAcquisition(scanner)
  empty!(daq.calls)
  disarm(scanner)
  @test daq.calls == [:rampDown, :softwareTriggerOff]
  finishAcquisition(scanner)
  close(scanner)
end

@testitem "Controller: transitions" begin
  using MPIMeasurements: ScannerCommandError, IllegalStateException

  c = VirtualScannerController(highPowerOnAtStartup = false)
  # The shutdown cannot be confirmed in an unknown state
  @test_throws IllegalStateException disarm(c)
  startup(c)
  @test state(c) == ScannerState.STANDBY

  refused(f, result) = try
    f()
    false
  catch e
    e isa ScannerCommandError && e.result == result
  end

  # Refused transitions change nothing
  seq = stateSeq(c)
  @test refused(() -> arm(c), 1)
  @test refused(() -> prepare(c), 1)
  @test refused(() -> configure(c, MeasurementConfig(Amplifier[])), 1)
  @test refused(() -> acknowledgeFault(c), 1)
  @test refused(() -> startAcquisition(c), 1)
  @test !isConfigured(c)
  @test state(c) == ScannerState.STANDBY
  @test stateSeq(c) == seq

  highPowerOn(c)
  @test refused(() -> highPowerOn(c), 1)
  # Not configured
  @test refused(() -> arm(c), 9)
  @test refused(() -> prepare(c), 9)
  @test state(c) == ScannerState.SYSTEM_ON
  # Nothing to do when not armed
  disarm(c)
  @test state(c) == ScannerState.SYSTEM_ON
  @test_throws ArgumentError disarm(c; target = ScannerState.STANDBY)

  configure(c, MeasurementConfig(Amplifier[]))
  prepare(c)
  arm(c)
  @test state(c) == ScannerState.READY
  @test refused(() -> arm(c), 1)
  @test refused(() -> configure(c, MeasurementConfig(Amplifier[])), 1)
  disarm(c; target = ScannerState.PREPARED)
  @test state(c) == ScannerState.PREPARED
  unprepare(c)
  @test state(c) == ScannerState.SYSTEM_ON
end

@testitem "Controller: state channel" begin
  c = VirtualScannerController()
  channel = stateChannel(c)
  startup(c)
  @test [take!(channel).state for _ in 1:3] == [ScannerState.BOOTING, ScannerState.STANDBY, ScannerState.SYSTEM_ON]
  @test !isready(channel)
  @test stateSeq(c) == 3

  # A full channel drops the oldest changes and does not block
  configure(c, MeasurementConfig(Amplifier[]))
  for _ in 1:MPIMeasurements.STATE_CHANNEL_SIZE
    prepare(c)
    unprepare(c)
  end
  @test Base.n_avail(channel) == MPIMeasurements.STATE_CHANNEL_SIZE
  entries = [take!(channel) for _ in 1:MPIMeasurements.STATE_CHANNEL_SIZE]
  @test last(entries) == MPIMeasurements.status(c)
  @test diff([e.seq for e in entries]) == ones(Int, MPIMeasurements.STATE_CHANNEL_SIZE - 1)
  close(c)
end

@testitem "Controller: configuration of a measurement" setup = [TestConfig, SequenceFixtures] begin
  using MPIMeasurements: ScannerCommandError
  scanner = MPIScanner("TestSimpleSimulatedScanner")
  sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))
  configure(scanner, sequence)
  prepare(scanner)
  # The same configuration needs no new `configure`, another one is refused outside of ScannerState.SYSTEM_ON
  configure(scanner, sequence)
  amp = getDevice(scanner, "simulated_amplifier")
  @test_throws ScannerCommandError configure(scanner.controller, MeasurementConfig([amp]))
  @test activeConfig(scanner) == MeasurementConfig(Amplifier[])
  unprepare(scanner)
  close(scanner)
end

@testitem "Controller: robots" setup = [TestConfig, SequenceFixtures] begin
  using MPIMeasurements: IllegalStateException
  scanner = MPIScanner("TestSimpleSimulatedScanner")
  robot = getRobot(scanner)
  enable(robot)
  doReferenceDrive(robot)
  configure(scanner, sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml")))
  arm(scanner)
  @test state(robot) == RobotState.DISABLED
  # No trigger window while a robot can move
  enable(robot)
  @test_throws IllegalStateException startAcquisition(scanner)
  @test state(scanner) == ScannerState.READY
  disable(robot)
  disarm(scanner)
  @test state(robot) == RobotState.READY
  close(scanner)
end

@testitem "Controller: stopped trigger windows" setup = [TestConfig, FlexibleDAQs, SequenceFixtures] begin
  using MPIMeasurements: IllegalStateException

  scanner = MPIScanner("TestFlexibleScanner")
  # A short deadline: the window of the flexible DAQ lasts less than a millisecond
  close(scanner.controller)
  c = VirtualScannerController(timeoutMargin = 0.5)
  startup(c)
  attachScanner!(c, scanner)
  scanner.controller = c
  daq = getDAQ(scanner)
  sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))
  MPIMeasurements.setup(daq, sequence)
  configure(scanner, sequence)

  @testset "Deadline" begin
    arm(scanner)
    empty!(daq.calls)
    @test_throws AcquisitionAbortedException runSequence(() -> sleep(2), scanner)
    @test state(scanner) == ScannerState.SYSTEM_ON
    @test errorId(scanner) == MPIMeasurements.ERROR_ACQUISITION_TIMEOUT
    @test findfirst(==(:rampDown), daq.calls) < findfirst(==(:softwareTriggerOff), daq.calls)
    @test :interruptProducer in daq.calls
    @test !MPIMeasurements.windowOpen(c)

    # The next measurement works; a window that ends in time is not stopped
    arm(scanner)
    @test errorId(scanner) == 0
    @test runSequence(() -> 42, scanner) == 42
    @test state(scanner) == ScannerState.READY
    sleep(1)
    @test state(scanner) == ScannerState.READY
    disarm(scanner)
  end

  @testset "Disarm from another task" begin
    daq.blockProducer = true
    arm(scanner)
    channel = Channel{MPIMeasurements.channelType(daq)}(32)
    producer = Threads.@spawn runSequence(channel, scanner)
    @test timedwait(() -> state(scanner) == ScannerState.ACQUIRING, 5.0) == :ok
    # No new `arm` while the window is open
    @test_throws IllegalStateException arm(scanner)
    empty!(daq.calls)
    disarm(scanner)
    awaitWindowClosed(scanner)
    @test istaskfailed(producer)
    @test producer.exception isa AcquisitionAbortedException
    @test producer.exception.errorId == 0
    # The producer may still record its `readData`
    @test filter(in((:rampDown, :softwareTriggerOff, :interruptProducer)), daq.calls) == [:rampDown, :softwareTriggerOff, :interruptProducer]
    @test state(scanner) == ScannerState.SYSTEM_ON
    daq.blockProducer = false
  end

  close(scanner)
end
