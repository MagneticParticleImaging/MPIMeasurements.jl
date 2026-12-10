export SimulatedStepperMotorParams, SimulatedStepperMotor

Base.@kwdef struct SimulatedStepperMotorParams <: DeviceParams
  
end
SimulatedStepperMotorParams(dict::Dict) = params_from_dict(SimulatedStepperMotorParams, dict)

Base.@kwdef mutable struct SimulatedStepperMotor <: StepperMotor
  @add_device_fields SimulatedStepperMotorParams

  stepSize::typeof(1.0u"rad") = 1.0u"°"
  direction::MotorDirection = MOTOR_STILL
end

function _init(motor::SimulatedStepperMotor)
  # NOP
end

driveSteps(motor::SimulatedStepperMotor, numSteps::Integer, direction_::MotorDirection=MOTOR_FORWARD) = @debug "Driving $numSteps steps with a step size of $(uconvert(u"°", motor.stepSize))."
# driveSteps finishes immediately
progress(motor::SimulatedStepperMotor) = 1.0

neededDependencies(::SimulatedStepperMotor) = []
optionalDependencies(::SimulatedStepperMotor) = []
Base.close(motor::SimulatedStepperMotor) = nothing

# Both simulated motors only keep the direction in which they drive
direction(motor::Union{SimulatedMotor, SimulatedStepperMotor}) = motor.direction
drive(motor::Union{SimulatedMotor, SimulatedStepperMotor}, direction::MotorDirection) = motor.direction = direction
function stop(motor::Union{SimulatedMotor, SimulatedStepperMotor}, delay::typeof(1.0u"s"))
  sleep(ustrip(u"s", delay))
  motor.direction = MOTOR_STILL
end
emergencyBreak(motor::Union{SimulatedMotor, SimulatedStepperMotor}) = motor.direction = MOTOR_STILL

