export SimulatedDCSource, SimulatedDCSourceParams

Base.@kwdef struct SimulatedDCSourceParams <: DeviceParams
  
end
SimulatedDCSourceParams(dict::Dict) = params_from_dict(SimulatedDCSourceParams, dict)

Base.@kwdef mutable struct SimulatedDCSource <: DCSource
  @add_device_fields SimulatedDCSourceParams

  enabled::Bool = false
  voltage::typeof(1.0u"V") = 0.0u"V"
end

init(sensor::SimulatedDCSource) = sensor.present = true
neededDependencies(::SimulatedDCSource) = []
optionalDependencies(::SimulatedDCSource) = []
Base.close(sensor::SimulatedDCSource) = nothing

enable(source::SimulatedDCSource) = source.enabled = true
disable(source::SimulatedDCSource) = source.enabled = false
output(source::SimulatedDCSource, value::typeof(1.0u"V")) = source.voltage = value

