function deviceTest(motor::Motor)
  @testset "$(string(typeof(motor)))" begin
    # A motor implements direction, drive, stop and emergencyBreak; `stop` has a default delay
    @test_broken (drive(motor, MOTOR_BACKWARD); direction(motor) == MOTOR_BACKWARD)
    @test_broken (stop(motor); direction(motor) == MOTOR_STILL)
    @test_broken (emergencyBreak(motor); direction(motor) == MOTOR_STILL)
  end
end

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
  @test_broken stepper isa StepperMotor
  deviceTest(stepper)
end
