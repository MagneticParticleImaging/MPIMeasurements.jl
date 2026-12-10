# Scanner with a simulated DAQ, used by the storage and protocol tests; needs TestConfig earlier in `setup`
@testsnippet SimulatedScanner begin
  using Unitful

  simulatedScanner = MPIScanner("TestSimpleSimulatedScanner")

  # Replaces parameters of the simulated DAQ, e.g. `speedUp` and `frameDelay`
  function setDAQParams!(daq::SimpleSimulatedDAQ; kwargs...)
    names = fieldnames(SimpleSimulatedDAQParams)
    current = NamedTuple{names}(getfield.(Ref(daq.params), names))
    daq.params = SimpleSimulatedDAQParams(; merge(current, values(kwargs))...)
  end

  # References the robot as required by the robot-based protocols and teaches the park position
  # used for background measurements
  function prepareRobot(scanner)
    robot = getRobot(scanner)
    enable(robot)
    doReferenceDrive(robot)
    disable(robot)
    namedPositions(robot)["park"] = [10.0, 10.0, 10.0] .* u"mm"
    return robot
  end
end
