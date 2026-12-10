export ScannerState, SC_UNKNOWN, SC_BOOTING, SC_CONTROL_ONLY, SC_STANDBY, SC_SYSTEM_ON,
  SC_PREPARED, SC_READY, SC_ACQUIRING, SC_FAULT, atLeast, ScannerController

"""
State of a scanner, as its controller reports it.

- `SC_UNKNOWN`: no connection, or not read yet
- `SC_BOOTING`: low-power devices are being supplied; changes to `SC_STANDBY` by itself
- `SC_CONTROL_ONLY`: the controller runs without autostart, devices are off
- `SC_STANDBY`: low-power devices run
- `SC_SYSTEM_ON`: cooling on, amplifiers powered and connected; the measurement is configured
- `SC_PREPARED`: slow components run (e.g. rotation)
- `SC_READY`: armed, amplifiers enabled; waits for `startAcquisition`
- `SC_ACQUIRING`: trigger on, the DAQ sends and receives
- `SC_FAULT`: interlock open; left only with `acknowledgeFault`
"""
@enum ScannerState::Int32 begin
  SC_UNKNOWN = 0
  SC_BOOTING = 1
  SC_CONTROL_ONLY = 2
  SC_STANDBY = 3
  SC_SYSTEM_ON = 4
  SC_PREPARED = 5
  SC_READY = 6
  SC_ACQUIRING = 7
  SC_FAULT = 8
end

# States from which no measurement is possible have rank -1
const SCANNER_STATE_RANK = Dict(
  SC_UNKNOWN => -1, SC_BOOTING => -1, SC_FAULT => -1,
  SC_CONTROL_ONLY => 0, SC_STANDBY => 1, SC_SYSTEM_ON => 2,
  SC_PREPARED => 3, SC_READY => 4, SC_ACQUIRING => 5)

"""
    atLeast(s::ScannerState, target::ScannerState)

Whether `s` is `target` or a state further along the way to `SC_ACQUIRING`. `SC_UNKNOWN`,
`SC_BOOTING` and `SC_FAULT` are below every other state.
"""
atLeast(s::ScannerState, target::ScannerState) = SCANNER_STATE_RANK[s] >= SCANNER_STATE_RANK[target]

"""
Runs the state machine of a scanner and switches the devices that belong to each transition.
A controller is not a `Device`; the `MPIScanner` delegates its state functions to it.

Every subtype has a field `scanner` (`nothing` until `attachScanner!`) and implements the
backend functions `state`, `errorId`, `startup`, `highPowerOn`, `highPowerOff`, `activeConfig`,
`isConfigured`, `prepare`, `unprepare`, `acknowledgeFault`, `timeoutMargin`,
`expectedTriggerSource`, `_configure`, `_arm`, `_disarm`, `_startAcquisition` and
`_finishAcquisition`, and a constructor from the `[Controller]` section of the scanner
configuration (a `Dict` without the key `type`).
"""
abstract type ScannerController end
