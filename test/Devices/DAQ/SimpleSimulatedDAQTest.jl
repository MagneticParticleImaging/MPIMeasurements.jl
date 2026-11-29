@testitem "Simple simulated DAQ device" begin
  using Unitful

  @testset "Simple simulated DAQ device" begin
    f = 25.0e3u"Hz"
    t = collect(range(0.0u"s", step = 1 / (100f), length = 100))
    ϕ = (π / 2)u"rad"
    u = simulateLangevinInduced(t, 0.02u"T" .* sin.(2π * f * t .+ ϕ), f, ϕ)
    @test length(u) == length(t)
    @test maximum(u) ≈ 1.0u"V"
    @test !any(isnan, u)
    # Zero phase works for a full period
    @test_broken length(simulateLangevinInduced(t, 0.02u"T" .* sin.(2π * f * t), f, 0.0u"rad")) == length(t)
  end
end
