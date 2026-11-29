@testitem "Simple simulated scanner" setup = [TestConfig] begin
  using Unitful

  @testset "Simple simulated scanner" begin
    scannerName_ = "TestSimpleSimulatedScanner"
    scanner = MPIScanner(scannerName_)

    @testset "Device queries" begin
      @test issetequal(MPIMeasurements.getDeviceIDs(scanner), ["simulated_gaussmeter", "collision_module_1", "collision_module_2",
        "collision_module_3", "simulated_robot", "simulation_controller", "my_daq_id", "simulated_tempSensor", "dummy_su", "simulated_amplifier"])
      @test contains(sprint(show, scanner), "MPIScanner:         $scannerName_")

      @test getDAQ(scanner) === getDevice(scanner, "my_daq_id")
      @test getDAQs(scanner) == [getDAQ(scanner)]
      @test getRobot(scanner) === getDevice(scanner, "simulated_robot")
      @test getRobots(scanner) == [getRobot(scanner)]
      @test getGaussMeter(scanner) === getDevice(scanner, "simulated_gaussmeter")
      @test getGaussMeters(scanner) == [getGaussMeter(scanner)]
      @test getAmplifier(scanner) === getDevice(scanner, "simulated_amplifier")
      @test getAmplifiers(scanner) == [getAmplifier(scanner)]
      @test getSurveillanceUnit(scanner) === getDevice(scanner, "dummy_su")
      @test getSurveillanceUnits(scanner) == [getSurveillanceUnit(scanner)]
      @test getTemperatureSensor(scanner) === getDevice(scanner, "simulated_tempSensor")
      @test getTemperatureSensors(scanner) == [getTemperatureSensor(scanner)]
      @test getSimulationController(scanner) === getDevice(scanner, "simulation_controller")
      @test getSimulationControllers(scanner) == [getSimulationController(scanner)]

      # Device types that the scanner does not have
      @test isnothing(getMotor(scanner))
      @test isempty(getMotors(scanner))
      @test isnothing(getDisplay(scanner))
      @test isempty(getDisplays(scanner))
      @test isnothing(getDCSource(scanner))
      @test isempty(getDCSources(scanner))

      @test length(getDevices(scanner, AbstractCollisionModule)) == 3
      @test_throws "The scanner has more than one SimpleBoreCollisionModule device" getDevice(scanner, SimpleBoreCollisionModule)
      @test_throws KeyError getDevice(scanner, "unknown")
      @test issetequal(deviceID.(getDevices(scanner, ["my_daq_id", "dummy_su", "unknown"])), ["my_daq_id", "dummy_su"])
      # An unknown device type name raises an error that names it
      @test_broken try getDevices(scanner, "NoSuchDevice"); false catch ex; contains(sprint(showerror, ex), "NoSuchDevice") end

      @test getDevice(deviceID, scanner, AbstractDAQ) == "my_daq_id"
      @test isnothing(getDevice(deviceID, scanner, RedPitayaDAQ))
      @test isnothing(getDevices(deviceID, scanner, RedPitayaDAQ))
      visited = String[]
      @test isnothing(getDevices(cm -> push!(visited, deviceID(cm)), scanner, SimpleBoreCollisionModule))
      @test issetequal(visited, ["collision_module_1", "collision_module_2", "collision_module_3"])
      # The function is applied to all devices before the errors are thrown together
      ex = try getDevices(cm -> error("failed"), scanner, SimpleBoreCollisionModule) catch ex_; ex_ end
      @test ex isa CompositeException
      @test length(ex.exceptions) == 3
    end

    @testset "Single device from configuration" begin
      daq = MPIMeasurements.Device(scannerName_, "my_daq_id")
      @test daq isa SimpleSimulatedDAQ
      @test MPIMeasurements.isPresent(dependency(daq, SimulationController))
    end

    @testset "Configuration folders" begin
      @test getSequenceList(scanner) == ["SimpleSimulatedSequence"]
      @test issetequal(getProtocolList(scanner), ["SimulatedDAQMeasurement", "SimulatedMagneticFieldMeasurement"])
      @test isempty(MPIMeasurements.getTransferFunctionList(scanner))
      @test_throws "not available!" MPIMeasurements.TransferFunction(configDir(scanner), "unknown")
      @test_throws "Sequence-Directory" MPIMeasurements.Sequences(scanner, "unknown")
      @test isnothing(MPIMeasurements.deviceParams(scanner, "unknown"))

      sequenceDict = MPIMeasurements.TOML.parsefile(joinpath(configDir(scanner), "Sequences", "SimpleSimulatedSequence.toml"))
      @test targetScanner(Sequence(scanner, deepcopy(sequenceDict))) == scannerName_
      sequenceDict["General"]["targetScanner"] = "OtherScanner"
      @test_throws "Target scanner of sequence differs from given scanner" Sequence(scanner, sequenceDict)

      protocol = Protocol("SimulatedDAQMeasurement", scanner)
      @test protocol isa MPIMeasurementProtocol
      @test protocol.scanner === scanner
      @test Protocol("SimulatedMagneticFieldMeasurement", scanner) isa RobotBasedMagneticFieldStaticProtocol
    end

    close(scanner)
  end
end
