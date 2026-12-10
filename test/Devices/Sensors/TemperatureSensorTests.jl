@testitem "SimulatedTemperatureSensor" begin
  using Unitful

  @testset "SimulatedTemperatureSensor" begin
    sensor = SimulatedTemperatureSensor(deviceID = "simulated_sensor", params = SimulatedTemperatureSensorParams(), dependencies = Dict{String, Union{Device, Missing}}())
    @test numChannels(sensor) == 1
    @test getTemperature(sensor, 1) == 42u"°C"
    # A temperature sensor also implements getTemperatures, getChannelNames and getChannelGroups
    @test length(getTemperatures(sensor)) == 1
    @test length(getChannelNames(sensor)) == 1
    @test length(getChannelGroups(sensor)) == 1
    # `init` marks the sensor as present
    init(sensor)
    @test MPIMeasurements.isPresent(sensor)
  end
end
