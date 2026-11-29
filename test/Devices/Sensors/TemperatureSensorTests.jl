@testitem "SimulatedTemperatureSensor" begin
  using Unitful

  @testset "SimulatedTemperatureSensor" begin
    sensor = SimulatedTemperatureSensor(deviceID = "simulated_sensor", params = SimulatedTemperatureSensorParams(), dependencies = Dict{String, Union{Device, Missing}}())
    @test numChannels(sensor) == 1
    @test getTemperature(sensor, 1) == 42u"°C"
    # A temperature sensor also implements getTemperatures, getChannelNames and getChannelGroups
    @test_broken length(getTemperatures(sensor)) == 1
    @test_broken length(getChannelNames(sensor)) == 1
    @test_broken length(getChannelGroups(sensor)) == 1
    # `init` marks the sensor as present
    init(sensor)
    @test_broken MPIMeasurements.isPresent(sensor)
  end
end
