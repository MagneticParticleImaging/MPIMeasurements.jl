function deviceTest(device::Device)
  @testset "$(string(typeof(device)))" begin
    # NOP
  end
end

include("Amplifier/AmplifierTests.jl")
include("CollisionModule/ColisionModuleTests.jl")
include("DAQ/DAQTests.jl")
include("DAQ/RedPitayaDecimationTest.jl")
include("DAQ/RedPitayaTxLimitTest.jl")
include("DAQ/RedPitayaRampOptimizationTest.jl")
include("DCSource/DCSourceTests.jl")
include("Display/DisplayTests.jl")
include("Motor/MotorTests.jl")
include("Sensors/TemperatureSensorTests.jl")
include("SurveillanceUnit/SurveillanceUnitTests.jl")
include("Virtual/SimulationControllerTests.jl")
include("Virtual/TxDAQControllerTest.jl")
include("GaussMeter/GaussMeterTests.jl")
include("Robots/RobotTests.jl")

@testset "Devices" begin
  testScanner = "TestSimpleSimulatedScanner"
  mpiScanner = MPIScanner(testScanner)
  for device in getDevices(mpiScanner, Device)
    deviceTest(device)
  end
end
