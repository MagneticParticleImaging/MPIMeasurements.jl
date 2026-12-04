@testitem "Simulated motors" setup = [TestConfig, DeviceTests] begin
  @testset "Simulated motors" begin
    motor = SimulatedMotor(deviceID = "simulated_motor", params = SimulatedMotorParams(), dependencies = Dict{String, Union{Device, Missing}}())
    init(motor)
    @test MPIMeasurements.isPresent(motor)
    deviceTest(motor)

    stepper = SimulatedStepperMotor(deviceID = "simulated_stepper", params = SimulatedStepperMotorParams(), dependencies = Dict{String, Union{Device, Missing}}())
    init(stepper)
    @test MPIMeasurements.isPresent(stepper)
    @test_logs (:debug, "Driving 10 steps with a step size of 1.0°.") min_level = Base.CoreLogging.Debug driveSteps(stepper, 10)
    # A stepper motor is a StepperMotor and reports its progress
    @test stepper isa StepperMotor
    @test progress(stepper) == 1.0
    deviceTest(stepper)
  end
end
