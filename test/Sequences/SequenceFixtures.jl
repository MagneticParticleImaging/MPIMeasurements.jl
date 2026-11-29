# Paths to the sequence files in `Sequences/TOML/`
@testsnippet SequenceFixtures begin
  const sequenceFixtureDir = joinpath(@__DIR__, "TOML")
  sequenceFixture(name) = joinpath(sequenceFixtureDir, name)
  loadFixtureDict(name) = MPIMeasurements.TOML.parsefile(sequenceFixture(name))
end
