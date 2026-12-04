# Scanner configurations of the tests. The configuration search path is global state of
# MPIMeasurements, so the directory is added once, when this module is evaluated.
@testmodule TestConfig begin
  using MPIMeasurements

  export testConfigDir

  const testConfigDir = normpath(string(@__DIR__), "TestConfigs")
  addConfigurationPath(testConfigDir)
end
