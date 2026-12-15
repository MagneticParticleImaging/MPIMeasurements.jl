export ScannerState, atLeast, ScannerController, ScannerStatus

"""
State of a scanner, as its controller reports it. The states are `ScannerState.UNKNOWN` etc.,
their type is `ScannerState.T`; the names and codes are those of the enum `ModuleState` of the
PLC library `IMTE_PlcBase`.

- `UNKNOWN`: no connection, or not read yet
- `BOOTING`: low-power devices are being supplied; changes to `STANDBY` by itself
- `CONTROL_ONLY`: the controller runs without autostart, devices are off
- `STANDBY`: low-power devices run
- `SYSTEM_ON`: cooling on, amplifiers powered and connected; the measurement is configured
- `PREPARED`: slow components run (e.g. rotation)
- `READY`: armed, amplifiers enabled; waits for `startAcquisition`
- `ACQUIRING`: trigger on, the DAQ sends and receives
- `FAULT`: interlock open; left only with `acknowledgeFault`
"""
@enumx ScannerState::Int32 begin
  UNKNOWN = 0
  BOOTING = 1
  CONTROL_ONLY = 2
  STANDBY = 3
  SYSTEM_ON = 4
  PREPARED = 5
  READY = 6
  ACQUIRING = 7
  FAULT = 8
end

# States from which no measurement is possible have rank -1
const SCANNER_STATE_RANK = Dict(
  ScannerState.UNKNOWN => -1, ScannerState.BOOTING => -1, ScannerState.FAULT => -1,
  ScannerState.CONTROL_ONLY => 0, ScannerState.STANDBY => 1, ScannerState.SYSTEM_ON => 2,
  ScannerState.PREPARED => 3, ScannerState.READY => 4, ScannerState.ACQUIRING => 5)

"""
    atLeast(s::ScannerState.T, target::ScannerState.T)

Whether `s` is `target` or a state further along the way to `ScannerState.ACQUIRING`. `ScannerState.UNKNOWN`,
`ScannerState.BOOTING` and `ScannerState.FAULT` are below every other state.
"""
atLeast(s::ScannerState.T, target::ScannerState.T) = SCANNER_STATE_RANK[s] >= SCANNER_STATE_RANK[target]

"""
    ScannerStatus(state, seq, errorId)

State of a scanner with the counter `seq`, which increases with every change of state, and the
reason of the last shutdown without a command (`errorId`, `0` for none; the codes depend on the
controller).
"""
struct ScannerStatus
  state::ScannerState.T
  seq::Int
  errorId::Int
end

# Trigger window of a controller. Separate from the lock of the transitions, which is held during
# slow device commands.
mutable struct TriggerWindow
  @atomic open::Bool
  # The last `finishAcquisition` ended the acquisition (`ScannerState.ACQUIRING` → `ScannerState.READY`)
  @atomic finished::Bool
end
TriggerWindow() = TriggerWindow(false, false)

"""
Runs the state machine of a scanner and switches the devices that belong to each transition.
A controller is not a `Device`; the `MPIScanner` delegates its state functions to it.

Every subtype has the fields `scanner` (`nothing` until `attachScanner!`) and `window` (a
`TriggerWindow()`) and implements the backend functions `status`, `stateChannel`, `startup`,
`highPowerOn`, `highPowerOff`, `activeConfig`, `isConfigured`, `prepare`, `unprepare`,
`acknowledgeFault`, `timeoutMargin`, `expectedTriggerSource`, `_configure`, `_arm`, `_disarm`,
`_startAcquisition` and `_finishAcquisition`, and a constructor from the `[Controller]` section
of the scanner configuration (a `Dict` without the key `type`). Every backend function checks
the state it starts from and throws a `ScannerCommandError` without effect if the transition is
not allowed; `_disarm` does nothing if the scanner is not armed. A controller that can restart
the hardware of a DAQ also implements `resetDAQ`.
"""
abstract type ScannerController end
