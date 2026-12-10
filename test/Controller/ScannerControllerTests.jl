@testitem "Controller: states" begin
  @test atLeast(SC_READY, SC_SYSTEM_ON)
  @test atLeast(SC_SYSTEM_ON, SC_SYSTEM_ON)
  @test !atLeast(SC_STANDBY, SC_SYSTEM_ON)
  for s in (SC_UNKNOWN, SC_BOOTING, SC_FAULT)
    @test !atLeast(s, SC_CONTROL_ONLY)
  end
  @test Int(SC_ACQUIRING) == 7
end

@testitem "Controller: configuration" begin
  using Unitful
  createController = MPIMeasurements.createController

  # Without a section `[Controller]`: a virtual controller that switches the high power on at startup
  c = createController(Dict{String, Any}())
  @test c isa VirtualScannerController
  @test MPIMeasurements.timeoutMargin(c) == 10.0u"s"
  @test state(c) == SC_UNKNOWN
  startup(c)
  @test state(c) == SC_SYSTEM_ON

  c = createController(Dict{String, Any}("Controller" => Dict{String, Any}(
    "type" => "VirtualScannerController", "highPowerOnAtStartup" => false, "timeoutMargin" => 3)))
  @test MPIMeasurements.timeoutMargin(c) == 3.0u"s"
  startup(c)
  @test state(c) == SC_STANDBY
  startup(c)
  @test state(c) == SC_STANDBY
  highPowerOn(c)
  @test state(c) == SC_SYSTEM_ON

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
  @test state(scanner) == SC_SYSTEM_ON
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
    @test state(scanner) == SC_READY
    @test su.acPowerEnabled
    @test amp.state
    @test state(robot) == MPIMeasurements.DISABLED

    startAcquisition(scanner)
    @test state(scanner) == SC_ACQUIRING
    @test !tempControl.controlEnabled
    @test currentSample(daq) >= 0
    finishAcquisition(scanner)
    @test state(scanner) == SC_READY
    @test tempControl.controlEnabled
    @test_throws SequenceNotRunningError currentSample(daq)

    # After an aborted window the temperature control stays off
    startAcquisition(scanner)
    finishAcquisition(scanner; aborted = true)
    @test !tempControl.controlEnabled
    @test_throws SequenceNotRunningError currentSample(daq)

    disarm(scanner)
    @test state(scanner) == SC_SYSTEM_ON
    @test !su.acPowerEnabled
    @test !amp.state
    @test state(robot) == MPIMeasurements.READY
  end

  @testset "Disarm in a window switches the trigger off" begin
    arm(scanner)
    startAcquisition(scanner)
    disarm(scanner)
    @test state(scanner) == SC_SYSTEM_ON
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
    @test state(scanner) == SC_SYSTEM_ON
    @test failing.turnOffCalls == 1
    @test !amp.state
    @test !su.acPowerEnabled
    @test state(robot) == MPIMeasurements.READY
    delete!(scanner.devices, "failingAmp")
  end

  @testset "High power off disarms" begin
    configure(c, MeasurementConfig([amp]))
    arm(scanner)
    highPowerOff(scanner)
    @test state(scanner) == SC_STANDBY
    @test !isConfigured(scanner)
    @test !amp.state
    @test state(robot) == MPIMeasurements.READY
    highPowerOn(scanner)
    waitForState(scanner, SC_SYSTEM_ON)
    @test_throws "did not reach the state SC_READY" waitForState(scanner, SC_READY; timeout = Millisecond(100))
  end

  close(scanner)
end

@testitem "Controller: order of the DAQ hooks" setup = [TestConfig, FlexibleDAQs, SequenceFixtures] begin
  scanner = MPIScanner("TestFlexibleScanner")
  daq = getDAQ(scanner)
  MPIMeasurements.setup(daq, sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml")))
  empty!(daq.calls)
  arm(scanner)
  startAcquisition(scanner)
  finishAcquisition(scanner)
  disarm(scanner)
  @test daq.calls == [:enterAcquisitionMode, :softwareTriggerOn, :softwareTriggerOff, :enterConfigurationMode]
  close(scanner)
end
