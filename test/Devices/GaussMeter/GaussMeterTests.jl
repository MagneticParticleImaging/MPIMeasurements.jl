@testitem "GaussMeter" setup = [TestConfig, DeviceTests] begin
  @testset "GaussMeter" begin
    deviceTest(DummyGaussMeter(deviceID = "dummy_gaussmeter", params = DummyGaussMeterParams(), dependencies = Dict{String, Union{Device, Missing}}()))
  end
end
