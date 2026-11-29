# Scanner with a simulated DAQ, used by the storage and protocol tests; needs TestConfig earlier in `setup`
@testsnippet SimulatedScanner begin
  simulatedScanner = MPIScanner("TestSimpleSimulatedScanner")

  # Replaces parameters of the simulated DAQ, e.g. `speedUp` and `frameDelay`
  function setDAQParams!(daq::SimpleSimulatedDAQ; kwargs...)
    names = fieldnames(SimpleSimulatedDAQParams)
    current = NamedTuple{names}(getfield.(Ref(daq.params), names))
    daq.params = SimpleSimulatedDAQParams(; merge(current, values(kwargs))...)
  end
end
