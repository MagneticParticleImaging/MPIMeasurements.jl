# Scanner with a simulated DAQ, used by the storage tests; needs TestConfig earlier in `setup`
@testsnippet SimulatedScanner begin
  simulatedScanner = MPIScanner("TestSimpleSimulatedScanner")
end
