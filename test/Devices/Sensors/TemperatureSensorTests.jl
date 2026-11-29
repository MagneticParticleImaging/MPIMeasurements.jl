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
