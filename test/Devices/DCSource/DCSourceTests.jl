function deviceTest(source::DCSource)
  @testset "$(string(typeof(source)))" begin
    # A DC source implements enable, output and disable
    @test_broken (enable(source); output(source, 1.0u"V"); disable(source); true)
  end
end

@testset "SimulatedDCSource" begin
  source = SimulatedDCSource(deviceID = "simulated_dcsource", params = SimulatedDCSourceParams(), dependencies = Dict{String, Union{Device, Missing}}())
  init(source)
  @test MPIMeasurements.isPresent(source)
  # The device struct needs a `configFile` field to be loaded from a scanner configuration
  @test_broken isnothing(MPIMeasurements.validateDeviceStruct(SimulatedDCSource))
  deviceTest(source)
end
