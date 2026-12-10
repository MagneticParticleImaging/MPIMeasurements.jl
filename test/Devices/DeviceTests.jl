# `deviceTest` methods check the interface of a device type; the "Devices" item runs them
# on every device of a simulated scanner, other items on devices they construct.
@testmodule DeviceTests begin
  using Test
  using Statistics
  using Unitful
  using MPIMeasurements

  # Test modules are evaluated next to each other, in the order of the `setup` list of the
  # first test item that needs them
  isdefined(parentmodule(@__MODULE__), :TestConfig) ||
    error("DeviceTests needs the test module TestConfig; list it before DeviceTests in `setup`")
  using ..TestConfig: testConfigDir

  export deviceTest

  function deviceTest(device::Device)
    @testset "$(string(typeof(device)))" begin
      # NOP
    end
  end

  function deviceTest(amp::Amplifier)
    @testset "$(string(typeof(amp)))" begin
      @test state(amp) == false # default
      @test mode(amp) == AMP_VOLTAGE_MODE # Safe default
      @test powerSupplyMode(amp) == AMP_LOW_POWER_SUPPLY # Safe default
      @test matchingNetwork(amp) == 1 # default

      turnOn(amp)
      @test state(amp) == true

      turnOff(amp)
      @test state(amp) == false

      mode(amp, AMP_CURRENT_MODE)
      @test mode(amp) == AMP_CURRENT_MODE

      mode(amp, AMP_VOLTAGE_MODE)
      @test mode(amp) == AMP_VOLTAGE_MODE

      powerSupplyMode(amp, AMP_HIGH_POWER_SUPPLY)
      @test powerSupplyMode(amp) == AMP_HIGH_POWER_SUPPLY

      powerSupplyMode(amp, AMP_LOW_POWER_SUPPLY)
      @test powerSupplyMode(amp) == AMP_LOW_POWER_SUPPLY

      matchingNetwork(amp, 2)
      @test matchingNetwork(amp) == 2

      @test typeof(temperature(amp)) == typeof(1.0u"°C")

      toCurrentMode(amp)
      @test mode(amp) == AMP_CURRENT_MODE

      toVoltageMode(amp)
      @test mode(amp) == AMP_VOLTAGE_MODE

      toLowPowerSupplyMode(amp)
      @test powerSupplyMode(amp) == AMP_LOW_POWER_SUPPLY

      toHighPowerSupplyMode(amp)
      @test powerSupplyMode(amp) == AMP_HIGH_POWER_SUPPLY
    end
  end

  function deviceTest(device::HubertAmplifier)
      @testset "$(string(typeof(device)))" begin
          if ask_dialog("You are trying to start the Hubert amplifier hardware test. Please ensure that the amp is turned on and a load is connected. Please continue only if the robot is safe to move!", "Cancel", "Start test")
              @error "Hubert amp test has not been implemented yet!"
              @test_broken 0

              @test ask_dialog("Did everything seem normal?")
          else
              @test_broken 0
          end        
        end
  end

  function deviceTest(cm::SimpleBoreCollisionModule)
    @testset "$(string(typeof(cm)))" begin
      params = cm.params

      @test MPIMeasurements.collisionModuleType(cm) == MPIMeasurements.PositionCollisionType()

      # Check x-Axis
      xmin = params.minMaxBoreAxis[1]
      xmax = params.minMaxBoreAxis[2]
      mid= middle(max(xmin, nextfloat(typemin(Float64)) * 1u"mm" ), min(xmax, prevfloat(typemax(Float64)) * 1u"mm"))
      @test checkCoords(cm, [mid, 0.0u"mm", 0.0u"mm"])
      @test checkCoords(cm, [xmin, 0.0u"mm", 0.0u"mm"])
      @test checkCoords(cm, [xmax, 0.0u"mm", 0.0u"mm"])
      @test xmin == -Inf*1u"mm" || !checkCoords(cm, [xmin - 0.01u"mm", 0.0u"mm", 0.0u"mm"])
      @test xmax == Inf*1u"mm" || !checkCoords(cm, [xmax + 0.01u"mm", 0.0u"mm", 0.0u"mm"])
      @test checkCoords(cm, [xmin + 0.01u"mm", 0.0u"mm", 0.0u"mm"]) # x-Axis does not consider clearance
      @test checkCoords(cm, [xmax - 0.01u"mm", 0.0u"mm", 0.0u"mm"]) # nor objGeometry

      # Check Y-Z Plane
      @test !checkCoords(cm, [0.0u"mm", params.scannerDiameter, 0.0u"mm"])
      @test !checkCoords(cm, [0.0u"mm", 0.0u"mm", params.scannerDiameter])
      @test !checkCoords(cm, [0.0u"mm", params.scannerDiameter + 0.1u"mm", 0.0u"mm"])
      @test !checkCoords(cm, [0.0u"mm", 0.0u"mm", params.scannerDiameter + 0.1u"mm"])
      checkYZPlane(cm, params.objGeometry)

    end
  end

  function checkYZPlane(cm::SimpleBoreCollisionModule, geo::Circle)
    params = cm.params
    total = params.scannerDiameter/2 - params.clearance.distance - geo.diameter/2
    if geo.diameter < params.scannerDiameter - params.clearance.distance
      trig = sin(deg2rad(45))/sin(deg2rad(90))
      factor = 0.0
      pos = [0.0u"mm", factor * total * trig, factor * total * trig]
      @test checkCoords(cm, pos)
      factor = 0.5
      pos = [0.0u"mm", factor * total * trig, factor * total * trig]
      @test checkCoords(cm, pos)
      factor = 1.0
      pos = [0.0u"mm", factor * total * trig, factor * total * trig]
      @test checkCoords(cm, pos)
      factor = 1.1
      pos = [0.0u"mm", factor * total * trig, factor * total * trig]
      @test !checkCoords(cm, pos)
    end
  end

  function checkYZPlane(cm::SimpleBoreCollisionModule, geo::Rectangle)
   # T.T
  end

  function checkYZPlane(cm::SimpleBoreCollisionModule, geo::Triangle)
  end

  function deviceTest(daq::SimpleSimulatedDAQ)
    @testset "$(string(typeof(daq)))" begin
      @test channelIdx(daq, "tx_main") == 1
      @test channelIdx(daq, ["rx_main", "feedback_main"]) == [1, 2]
      @test limitPeak(daq, "tx_main") == 1.0u"V"
      @test sinkImpedance(daq, "tx_main") == SINK_HIGH
      @test isWaveformAllowed(daq, "tx_main", WAVEFORM_SINE)
      @test feedbackChannelID(daq, "tx_main") == "feedback_main"
      @test MPIMeasurements.feedbackTransferFunction(daq, "tx_main")(25e3) ≈ 0.1u"V/mT"
      @test calibration(daq, "tx_main", 25e3) ≈ 0.1u"V/mT"
      @test numTxChannelsActive(daq) == 1

      MPIMeasurements.enterAcquisitionMode(daq)
      MPIMeasurements.softwareTrigger!(daq, true)
      @test !isnothing(daq.txStart)
      MPIMeasurements.softwareTrigger!(daq, false)
      MPIMeasurements.enterConfigurationMode(daq)
      @test isnothing(daq.txStart)

      sequence = sequenceFromTOML(joinpath(testConfigDir, "TestSimpleSimulatedScanner", "Sequences", "SimpleSimulatedSequence.toml"))
      MPIMeasurements.setupRx(daq, sequence)
      @test daq.rxNumSamplingPoints == rxNumSamplesPerPeriod(sequence)
      @test daq.numPeriodsPerFrame == acqNumPeriodsPerFrame(sequence)
      @test MPIMeasurements.numRxChannelsMeasurement(daq) == 1

      # Setting up Tx and reading two frames with one measurement channel
      @test (MPIMeasurements.setupTx(daq, sequence); true)
      frames = readData(daq, 1, 2)
      @test frames isa Array{Float32, 4}
      uMeas = frames[:, MPIMeasurements.rxChannelIndicesMeasurement(daq), :, :]
      uRef = frames[:, MPIMeasurements.rxChannelIndicesReference(daq), :, :]
      @test size(uMeas) == (daq.rxNumSamplingPoints, 1, 1, 2)
      # The reference voltage is the field amplitude times the calibration, plus a small drift
      @test maximum(abs, uRef) ≈ ustrip(u"V", 0.02u"T" * abs(calibration(daq, "tx_main", 25e3))) rtol = 0.05
    end
  end

  function deviceTest(source::DCSource)
    @testset "$(string(typeof(source)))" begin
      # A DC source implements enable, output and disable
      @test (enable(source); output(source, 1.0u"V"); disable(source); true)
    end
  end

  function deviceTest(disp::SimulatedDisplay)
    @testset "$(string(typeof(disp)))" begin
      writeLine(disp, 2, 3, "abc")
      @test String(disp.displayRepresention[2, 3:5]) == "abc"
      @test all(==(' '), disp.displayRepresention[1, :])
      clear(disp)
      @test all(==(' '), disp.displayRepresention)

      @test hasBacklight(disp)
      # `setBacklight` stores the state in the display
      backlightOn(disp)
      @test disp.backlightState
      backlightOff(disp)
      @test !disp.backlightState

      # With `showChanges`, writing a line also prints the display content
      disp.showChanges = true
      @test redirect_stdout(devnull) do
        writeLine(disp, 1, 1, "x")
        true
      end
    end
  end

  function deviceTest(motor::Motor)
    @testset "$(string(typeof(motor)))" begin
      # A motor implements direction, drive, stop and emergencyBreak; `stop` has a default delay
      @test (drive(motor, MOTOR_BACKWARD); direction(motor) == MOTOR_BACKWARD)
      @test (stop(motor); direction(motor) == MOTOR_STILL)
      @test (emergencyBreak(motor); direction(motor) == MOTOR_STILL)
    end
  end

  function deviceTest(sensor::TemperatureSensor)
    @testset "$(string(typeof(sensor)))" begin
      n = numChannels(sensor)
      @test n > 0
      @test dimension(getTemperature(sensor, 1)) == dimension(u"K")
      temperatures = getTemperatures(sensor)
      @test length(temperatures) == n
      @test all(t -> dimension(t) == dimension(u"K"), temperatures)
      @test length(getChannelNames(sensor)) == n
      groups = getChannelGroups(sensor)
      @test length(groups) == n
      @test all(>(0), groups)
    end
  end

  function deviceTest(su::SurveillanceUnit)
    @testset "$(string(typeof(su)))" begin
      enableACPower(su)
      @test getACStatus(su)
      disableACPower(su)
      @test !getACStatus(su)
      @test !isempty(getTemperatures(su))
      @test MPIMeasurements.hasResetDAQ(su) isa Bool
      # A surveillance unit implements enableHeating and disableHeating
      @test (MPIMeasurements.enableHeating(su); MPIMeasurements.disableHeating(su); true)
    end
  end

  function deviceTest(simCont::SimulationController)
    @testset "$(string(typeof(simCont)))" begin
      initial = copy(MPIMeasurements.initialCoilTemperatures(simCont))
      # The current temperatures are a copy of the initial ones; a simulated DAQ tested
      # before may have changed their values
      @test MPIMeasurements.currentCoilTemperatures(simCont) !== MPIMeasurements.initialCoilTemperatures(simCont)
      @test keys(MPIMeasurements.currentCoilTemperatures(simCont)) == keys(initial)
      for (channelID, temperature) in initial
        @test MPIMeasurements.initialCoilTemperatures(simCont, channelID) == temperature
        raised = uconvert(u"K", temperature) + 10.0u"K"
        MPIMeasurements.currentCoilTemperatures(simCont, channelID, raised)
        @test uconvert(u"K", MPIMeasurements.currentCoilTemperatures(simCont, channelID)) ≈ raised
        # Changing the current temperature keeps the initial temperature
        @test MPIMeasurements.initialCoilTemperatures(simCont, channelID) == temperature
      end
    end
  end

  function deviceTest(gauss::GaussMeter)
    @testset "$(string(typeof(gauss)))" begin
      xyz = [getXValue(gauss), getYValue(gauss), getZValue(gauss)]
      @test all(value -> dimension(value) == dimension(u"T"), xyz)
      @test getXYZValues(gauss) == gauss.params.coordinateTransformation * xyz
      @test dimension(getTemperature(gauss)) == dimension(u"K")
      @test dimension(getFrequency(gauss)) == dimension(u"Hz")
      @test dimension(calculateFieldError(gauss, xyz)) == dimension(u"T")
    end
  end
end

@testitem "Devices" setup = [TestConfig, DeviceTests] begin
  @testset "Devices" begin
    testScanner = "TestSimpleSimulatedScanner"
    mpiScanner = MPIScanner(testScanner)
    for device in getDevices(mpiScanner, Device)
      deviceTest(device)
    end
  end
end
