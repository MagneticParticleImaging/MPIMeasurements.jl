@testitem "Aqua" begin
  using Aqua

  @testset "Aqua" begin
    @warn "Ambiguities and piracies are accepted for now"
    Aqua.test_all(MPIMeasurements, ambiguities=false, piracies=false)
  end
end
