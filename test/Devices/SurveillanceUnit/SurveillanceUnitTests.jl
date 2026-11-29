function deviceTest(su::SurveillanceUnit)
  @testset "$(string(typeof(su)))" begin
    enableACPower(su)
    @test getACStatus(su)
    disableACPower(su)
    @test !getACStatus(su)
    @test !isempty(getTemperatures(su))
    @test MPIMeasurements.hasResetDAQ(su) isa Bool
    # A surveillance unit implements enableHeating and disableHeating
    @test_broken (MPIMeasurements.enableHeating(su); MPIMeasurements.disableHeating(su); true)
  end
end
