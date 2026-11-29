function deviceTest(gauss::GaussMeter)
  @testset "$(string(typeof(gauss)))" begin
    xyz = [getXValue(gauss), getYValue(gauss), getZValue(gauss)]
    @test all(value -> dimension(value) == dimension(u"T"), xyz)
    @test getXYZValues(gauss) == gauss.params.coordinateTransformation * xyz
    @test dimension(getTemperature(gauss)) == dimension(u"K")
    @test dimension(getFrequency(gauss)) == dimension(u"Hz")
    @test dimension(calculateFieldError(gauss, xyz)) == dimension(u"T")
  end
end

@testset "GaussMeter" begin
  @testset "SimulatedGaussMeter" begin
    include("SimulatedGaussMeterTest.jl")
  end

  deviceTest(DummyGaussMeter(deviceID = "dummy_gaussmeter", params = DummyGaussMeterParams(), dependencies = Dict{String, Union{Device, Missing}}()))

  # Hardware test, run with `Pkg.test(test_args = ["lakeshoref71"])`; it needs the device
  # and the Gtk package, which is not a test dependency
  if "lakeshoref71" in ARGS
    @testset "LakeShoreF71" begin
      include("LakeShoreF71Test.jl")
    end
  end
end
