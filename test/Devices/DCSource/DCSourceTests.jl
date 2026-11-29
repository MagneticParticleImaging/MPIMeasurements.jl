@testitem "SimulatedDCSource" setup = [TestConfig, DeviceTests] begin
  @testset "SimulatedDCSource" begin
    source = SimulatedDCSource(deviceID = "simulated_dcsource", params = SimulatedDCSourceParams(), dependencies = Dict{String, Union{Device, Missing}}())
    init(source)
    @test MPIMeasurements.isPresent(source)
    # The device struct needs a `configFile` field to be loaded from a scanner configuration
    @test_broken isnothing(MPIMeasurements.validateDeviceStruct(SimulatedDCSource))
    deviceTest(source)
  end
end
