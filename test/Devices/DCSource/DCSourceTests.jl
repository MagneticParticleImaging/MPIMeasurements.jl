@testitem "SimulatedDCSource" setup = [TestConfig, DeviceTests] begin
  using Unitful

  @testset "SimulatedDCSource" begin
    source = SimulatedDCSource(deviceID = "simulated_dcsource", params = SimulatedDCSourceParams(), dependencies = Dict{String, Union{Device, Missing}}())
    init(source)
    @test MPIMeasurements.isPresent(source)
    # The device struct needs a `configFile` field to be loaded from a scanner configuration
    @test isnothing(MPIMeasurements.validateDeviceStruct(SimulatedDCSource))
    deviceTest(source)
    @test source.voltage == 1.0u"V"
    @test !source.enabled
  end
end
