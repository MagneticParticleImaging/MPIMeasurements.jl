@testitem "SimulatedDisplay" setup = [TestConfig, DeviceTests] begin
  @testset "SimulatedDisplay" begin
    disp = SimulatedDisplay(deviceID = "simulated_display", params = SimulatedDisplayParams(), dependencies = Dict{String, Union{Device, Missing}}())
    init(disp)
    @test MPIMeasurements.isPresent(disp)
    # The device struct needs a `configFile` field to be loaded from a scanner configuration
    @test_broken isnothing(MPIMeasurements.validateDeviceStruct(SimulatedDisplay))
    deviceTest(disp)
  end
end
