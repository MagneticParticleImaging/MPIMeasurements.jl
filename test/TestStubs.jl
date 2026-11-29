# Minimal stand-ins for objects that some pure-logic code paths require but never use
@testmodule TestStubs begin
  using MPIMeasurements

  export TempDirProtocol, ScannerProtocol, UnusedControlSequence, StubControlSequence, unconnectedRedPitayaDAQ, StubPackage

  # Protocol that only provides a directory for memory-mapped files
  mutable struct TempDirProtocol <: Protocol
    dir::String
  end
  MPIMeasurements.dir(protocol::TempDirProtocol) = protocol.dir

  # Protocol that only provides a scanner
  struct ScannerProtocol <: Protocol
    scanner::MPIScanner
  end

  # DriveFieldBuffer requires a ControlSequence, which is not used when complex data is pushed
  struct UnusedControlSequence <: MPIMeasurements.ControlSequence end

  # ControlSequence that skips building a real control sequence, so that `controlTx` reaches the
  # start of Tx directly
  struct StubControlSequence <: MPIMeasurements.ControlSequence
    currSequence::Sequence
  end
  MPIMeasurements.calcDesiredField(::StubControlSequence) = nothing
  MPIMeasurements.calcControlMatrix(::StubControlSequence) = nothing
  MPIMeasurements.checkVoltLimits(::Nothing, ::StubControlSequence) = true

  # RedPitayaDAQ with the given channels; constructing it does not connect to the Red Pitayas,
  # that happens in `init`
  function unconnectedRedPitayaDAQ(channels = Dict{String, MPIMeasurements.DAQChannelParams}())
    params = MPIMeasurements.RedPitayaDAQParams(channels = channels, ips = String[])
    return RedPitayaDAQ(deviceID = "testRedPitaya", params = params, dependencies = Dict{String, Union{Device, Missing}}())
  end

  # Channel type of another module, which is not visible unqualified from Main like the types
  # of packages that extend MPIMeasurements
  module StubPackage
    using MPIMeasurements
    struct PackageTxChannel <: MPIMeasurements.TxChannel
      id::String
    end
  end
end
