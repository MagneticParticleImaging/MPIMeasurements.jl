# Changelog

## Unreleased

### Scanner controller
- every `MPIScanner` has a controller (`ScannerController`) that runs a state machine
  (`ScannerState.UNKNOWN` … `ScannerState.FAULT`, an EnumX enum with the type
  `ScannerState.T`) and switches the devices of each transition. The
  scanner delegates `state`, `errorId`, `startup`, `highPowerOn`, `highPowerOff`,
  `configure(scanner, sequence)`, `isConfigured`, `activeConfig`, `prepare`, `unprepare`,
  `arm`, `disarm`, `startAcquisition`, `finishAcquisition`, `acknowledgeFault` and
  `waitForState` to it. `atLeast(state, target)` compares states.
- the controller comes from the new section `[Controller]` of `Scanner.toml` (key `type`).
  Without the section, the scanner uses a `VirtualScannerController`, which switches the
  surveillance unit, the amplifiers of the configured measurement (`MeasurementConfig`) and the
  software trigger of the DAQ itself. Its parameters are `highPowerOnAtStartup` (default
  `true`: the scanner starts in `ScannerState.SYSTEM_ON`) and `timeoutMargin` (in s, default 10).
- `arm` disables the robots before it switches on the power, `disarm` enables them again;
  `disarm` switches off every device even if one fails and then throws the first error. The
  temperature control is off during a trigger window and stays off after an aborted one.
- every device has the controller of its scanner in the new field `controller` of
  `@add_device_fields` (`controller(device)`; `nothing` for a device created without a scanner).
  Breaking: a device type with an own field `controller` must drop it.
- the scanner refuses a DAQ whose trigger source (`triggerSource`) differs from the one its
  controller expects (`:internal` for the `VirtualScannerController`).
- `runSequence(f, scanner)` runs one trigger window (`startAcquisition`, `f()`, end of the
  sequence, `finishAcquisition`); `runSequence(channel, scanner)` writes the receive data to a
  channel, `runSequence(buffer, scanner)` into a buffer chain. `withArmedScanner(f, protocol,
  sequence)` configures and arms the scanner around `f` and disarms it afterwards.
- `MPIMeasurementProtocol`, `MPSMeasurementProtocol`, `ContinousMeasurementProtocol`,
  `MechanicalMPIMeasurementProtocol`, `RobotMPIMeasurementProtocol`, `MPIForceProtocol` and
  `MultiSequenceSystemMatrixProtocol` measure through the controller and no longer switch
  devices themselves. A cancel request during a measurement ends the protocol at once: the
  running sequence is ramped down and its producer stopped.
- breaking: `asyncProducer` is removed (use `withArmedScanner` and `runSequence`), and the
  protocol function `asyncMeasurement` is now `setupMeasurement`; it
  sets up the DAQ and the buffer chain without starting the measurement.
- breaking: `controlTx` runs each control step as a trigger window of the scanner controller
  (`runSequence`) and no longer switches the surveillance unit, the temperature control or the
  amplifiers; the scanner must be armed around it (`withArmedScanner`). A `TxDAQController`
  uses the controller of its scanner (`controller(txCont)`). The protocols control the
  fields after arming the scanner.
- breaking: the robot-based protocols (`RobotBasedSystemMatrixProtocol`,
  `RobotBasedMagneticFieldStaticProtocol`, `RobotBasedTDesignFieldProtocol`) arm the scanner
  once for all positions and measure one trigger window per position. **The amplifiers stay on
  during the whole measurement, also while the robot moves**; before, they were switched on and
  off at every position. The scanner is disarmed for a pause and before the robot moves to its
  park position. `RobotBasedMagneticFieldStaticProtocol` stops when the measurement at a
  position fails; before, it logged the error and moved on.
- the counter trigger of a `RedPitayaDAQ` with `useCounterTrigger` is used only in the trigger
  windows of `MechanicalMPIMeasurementProtocol`; before, every protocol used it.
- the controller checks the state of every transition and refuses a transition that the
  state machine does not allow, or `arm` and `prepare` without `configure`, with a
  `ScannerCommandError` (`command`, `result`, `state`) and without effect. `disarm` does
  nothing if the scanner is not armed. `configure(scanner, sequence)` does nothing if the same
  configuration is active. `arm` throws while a trigger window is open, `startAcquisition`
  while a robot is enabled. The scanner constructor throws if the controller does not reach
  `ScannerState.STANDBY`.
- the state of a controller has a counter (`stateSeq`) and every change goes to
  `stateChannel(scanner)`, which keeps the latest 64 changes.
- a trigger window that ends with an error is ramped down before the trigger goes off (also
  with `disarm` during a window). If the controller stops a window, e.g. after its deadline
  (duration of the window plus `timeoutMargin`), the producer is interrupted and `runSequence`
  throws an `AcquisitionAbortedException`; the `VirtualScannerController` then disarms the
  scanner and reports `errorId` 1. `withArmedScanner` waits until the window is closed
  (`awaitWindowClosed`).
- a `RedPitayaDAQ` throws when a Red Pitaya reports lost data in a measurement; before, it
  logged a warning.
- a measurement needs the high power of the scanner (`ScannerState.SYSTEM_ON` or further):
  `withArmedScanner` and the new `withPreparedScanner` throw an `IllegalStateException`
  otherwise, which a protocol reports as `IllegaleStateEvent`. `MPIMeasurementProtocol`,
  `MPSMeasurementProtocol`, `MechanicalMPIMeasurementProtocol` and `RobotMPIMeasurementProtocol`
  prepare the scanner (`ScannerState.PREPARED`) for the background and the foreground measurement, so slow
  components stay on in between.
- fixes: stopping an `MPIForceProtocol` no longer fails with an `UndefVarError`.

### Robots
- breaking: `RobotState` is an EnumX enum: the states are `RobotState.INIT`, `RobotState.READY`
  etc. instead of `MPIMeasurements.INIT`, `MPIMeasurements.READY`, and the type is
  `RobotState.T`. A state still compares equal to its name as a `Symbol`
  (`state(robot) == :READY`); `RobotState.T(:READY)` converts a `Symbol`.

### DAQ interface: trigger windows (breaking for DAQ implementations)
- a DAQ now implements the hooks of a trigger window: `enterAcquisitionMode`,
  `softwareTrigger!`, `enterConfigurationMode`, `interruptProducer` and `sampleRate`.
  `triggerSource` (default `:internal`) is optional. The scanner controller runs these hooks
  (`runSequence`); `startTx`, `stopTx`, `endSequence` and `asyncProducer` are removed.
- breaking: `startProducer` is renamed to `streamRxData!(channel, daq, numFrames)`; it no longer
  starts Tx, has no `isControlStep` keyword and returns `nothing`.
- `waitForMeasurement` and the new `waitForSequenceEnd` and `windowDuration` work for every DAQ.
  The waits of the Red Pitaya (`waitForSequenceEnd`, `rampDown`) no longer keep a CPU core busy.
- `RedPitayaDAQ`: `interruptProducer` closes the connections, which ends a blocking read; the
  next `enterConfigurationMode` or `setup` connects again. The new function `enableCounterTrigger!` requests
  the counter trigger for the next trigger window.
- `SimpleSimulatedDAQ`: the new parameter `rampTime` adds ramps to its sequence, `rampDown`
  waits for the ramp, and the fields `failAtFrame` and `responding` simulate communication
  errors for tests.
- breaking: a DAQ implements `rxChannelIndicesMeasurement` and `rxChannelIndicesReference`, the
  columns of the measurement and reference channels in its frames, instead of
  `retrieveMeasAndRef!`.
- breaking: `FrameSplitterBuffer(daq; meas, ref)` takes the targets for measurement and for
  reference data separately and throws if a target ends in the wrong kind of buffer.
- breaking: the device buffers of a measurement (temperatures, applied control values) are part
  of the buffer chain. `DeviceUpdateBuffer(target, deviceBuffers)` updates them for every frame
  range that `target` stores, and `sinks` of the chain includes them. `SequenceMeasState` takes
  them with the keyword `deviceBuffers` and has no field `deviceBuffers` anymore.
- `asyncConsumer(channel, buffer, deviceBuffers)` is replaced by `drain!(buffer, channel)`, which
  waits on the channel instead of polling it.
- breaking: `readData(daq, startFrame, numFrames)` returns the frames as an `Array{Float32, 4}` in
  volts with all receive channels, counted from the start of the sequence, instead of the
  measurement and reference data with units. `RedPitayaDAQ.readData` works again and throws if
  data was lost.
- breaking: a DAQ implements `numFramesToRead(daq)`, the number of frames of the sequence of the
  last `setup`. `streamRxData!` reads this many frames.
- `streamRxData!`, `channelType` and `AsyncBuffer` have defaults: the default producer reads
  the frames with `readData` in chunks of about 0.1 s. A new DAQ only needs to implement them if
  this is too slow.
- `RedPitayaDAQ`: the new function `periodsAsFrames!` delivers every drive-field period as a
  frame of its own; `MPSMeasurementProtocol` uses it.
- breaking: `readDataPeriods` is no longer part of the DAQ interface, and `RedPitayaDAQ` no
  longer has it; `RedPitayaDAQServer.readPeriods` reads single periods directly.
- breaking: fewer functions a DAQ must implement. `numRxChannelsMeasurement`,
  `numRxChannelsReference` and `numRxChannelsActive` follow from the index hooks for every DAQ.
  `setTxParams`, `prepareTx`, `setSequenceParams`, `numTxChannelsTotal`, `numRxChannelsTotal` and
  `numTxChannelsActive` are no longer required. `refToField`, `prepareSequence`, `canPostpone`
  and `canConvolute` are removed.
- breaking: `currentSample` of a DAQ throws `SequenceNotRunningError` when no sequence is
  running, also for `RedPitayaDAQ` outside of the acquisition mode, where it returned a write
  pointer that no longer advanced.
- `currentFrame` is computed from `currentSample` and `getTiming` for every DAQ and is no longer
  required. The progress of `MPIForceProtocol` counts frames without frame averages, like its
  total.
- `RedPitayaDAQ`: `init` throws a `ScannerConfigurationError` for `useCounterTrigger = true`
  with a `triggerMode` other than `ALL_INTERNAL`, where the counter trigger has no effect.
- the new documentation page "Implementing a DAQ" describes what a new DAQ must provide.
- fixes: `RobotBasedMagneticFieldStaticProtocol` no longer sends the uncalibrated sequence to the
  Red Pitaya again after `setup`.
- fixes: `TemperatureBuffer` no longer throws when a chunk completes several frames at once, and
  `RobotMPIMeasurementProtocol` starts its consumer with the correct arguments.
- fixes: `RedPitayaDAQ` switches off a master trigger that a lost connection or a crashed session
  left on, at `init` and after a failed read. Before, the next measurement ran without a trigger
  edge and its data did not start at the trigger. Starting a trigger window throws if the trigger
  is already on, and stopping it throws if the Red Pitaya refuses to switch the trigger off.

### Protocol helpers
- the new function `protocolOffsetChannels(sequence)` returns all
  `ProtocolOffsetElectricalChannel`s of a sequence.
- the new function `waitForFinishAcknowledgement(protocol)` notifies the user that a protocol
  is finished and waits for the acknowledgement. The protocols of MPIMeasurements use it; the
  MPI, MPS, mechanical MPI, and MPI force protocols no longer keep a CPU core busy while
  waiting.

### `dfPeriodsPerOffset` moved from the protocols to the sequence
- `ProtocolOffsetElectricalChannel` has a new field `dfPeriodsPerOffset` that sets the number of
  drive-field periods measured per offset. It is read from the sequence TOML with the optional
  key `dfPeriodsPerOffset` and is serialized back automatically. It defaults to `nothing`, which
  means the channel inherits the value defined by the other offset channels of the sequence, so
  only one channel needs to define it.
- the new accessor `dfPeriodsPerOffset(sequence)` returns the value defined by the sequence's
  offset channels, falling back to 50 if none of them defines one. It throws a
  `SequenceConfigurationError` if several offset channels define different values, since a
  sequence can only measure one number of periods per offset, and if the sequence has no
  `ProtocolOffsetElectricalChannel` at all, since the value is meaningless without one.
- the parameter `dfPeriodsPerOffset` has been removed from `MPSMeasurementProtocolParams`; the
  protocol now takes the value from its sequence during `_init` and stores it in the new field
  `MPSMeasurementProtocol.dfPeriodsPerOffset`.
- `averagePeriodsPerOffset` stays a protocol parameter, since it selects whether the periods of
  an offset are averaged or stored individually.

### Accessors are now extensions of the MPIFiles functions
- `calibration`, `experiment`, `fields`, `measurement`, `study`, `tracer`, `temperature`,
  `description`, `rxNumFrequencies`, `scannerBoreSize`, `scannerFacility`, `scannerManufacturer`,
  `scannerName` and `scannerTopology` are now imported from MPIFiles and extended for
  MPIMeasurements' own types instead of being separate functions that shadowed them. This removes
  the "both X and Y export ..." warnings in downstream packages and makes
  `MPIMeasurements.scannerName === MPIFiles.scannerName` hold.

### Improvements for MultiSequenceSystemMatrixProtocol
- fix reloading of protocol with more than one BG measurement
- improve performance by not writing sequences to file every iteration
- change protocol to be able to turn on/off amplifiers for necessary coil channels

### Improvements for TxDAQController
- fixed some edge cases, preventing crashes or inaccurate guesses in the AW controller
- improved control caching, which should result is less misses due to numerical issues
- speed improvements for AWController by caching calculations and reducing amount of processed frequencies
- fix phase wrap issue dicarding valid control results

### Improvements to RedPitayaDAQ
- the DAQ retries the connection to its Red Pitayas for `connectTimeout` (new parameter, default
  60 s) before it restarts them, and again after the restart; Red Pitayas that are still booting
  no longer cause a restart. The controller of the scanner restarts them
  (`resetDAQ(controller, daq)`); the `VirtualScannerController` does so through the surveillance
  unit among the dependencies of the DAQ, as before. A DAQ without a controller is not
  restarted. Fixes in the restart: it waits
  `resetWaittime` (before, it failed) and keeps the configured `triggerMode`.
- added ramp time optimization feature which can be enabled in the Scanner.toml, this can optimize (i.e. reduce) the step size of a RedPitaya sequence to waste less time during the ramping phase, since before a minimum of one step was at least used for ramping, even though it might be shorter

### Improvements for HubertAmplifier
- added differentiation for A1110E and A1110QE amplifiers, model will be automatically detected
- renamed AmplifierVoltageMode to AmplifierPowerSupplyMode to avoid confusion with voltage and current modes, deprecating the related function names
- renamed `voltageMode` to `powerSupplyMode` in HubertAmplifierParams, .toml parsing still works with the old parameter, but outputs a deprecation warning
- implemented getters for powerSupplyMode and mode
- added monitoring of powerloss for A1110E
- do not override startup parameters on every init
- improved parsing of amplifier status
- implemented setting and getting of amplifier ID
- `hubertStatus` returns the decoded status of the amplifier (ready, overload, overtemperature, interlock, power supply level of the A1110E, output on)
- errors instead of silently continuing when the amplifier does not acknowledge a command, does not report its model, reports an invalid power supply level or when an ID longer than 128 bytes is set
- the model detected during `init` is used instead of querying it for every command
- the error for a missing acknowledgement names the error code of the amplifier (`0xFC` command not allowed, e.g. a power supply change while the output is on; `0xFD` incomplete request; `0xFE` unknown command)

### Updated REPL Modes
- to remove the overlap with Julias built-in ALT+M (and the corresponding warning on every load) the Device REPL mode shortcut has been changed to ALT+2
- the MPI REPL mode, which controls the complete scanner has been moved to ALT+1

### Other
- improved error messages during device creation
- `offsetsPerPatch(::MPSMeasurementProtocol)` returns the offset of each stored patch, for protocols that run an `MPSMeasurementProtocol` as part of their measurement

### Technically breaking changes
See also the [upgrade guide](https://magneticparticleimaging.github.io/MPIMeasurements.jl/dev/config/upgrade.html).

Amplifiers:
- the constants `AMP_HIGH_VOLTAGE_MODE` and `AMP_LOW_VOLTAGE_MODE` are removed; use `AMP_HIGH_POWER_SUPPLY` and `AMP_LOW_POWER_SUPPLY` (new: `AMP_MID_POWER_SUPPLY`). `AmplifierVoltageMode` is a deprecated alias of the new enum `AmplifierPowerSupplyMode`, whose instances have different integer values
- `voltageMode` is renamed to `powerSupplyMode`; `voltageMode(amp)`, `voltageMode(amp, mode)`, `toLowVoltageMode` and `toHighVoltageMode` still work but are deprecated
- custom amplifier types must implement `powerSupplyMode(amp)` and `powerSupplyMode(amp, mode)` instead of `voltageMode`
- the `SimulatedAmplifier` parameter `voltageMode` in the Scanner.toml is renamed to `powerSupplyMode`; the old name causes an error when the scanner is loaded (the `HubertAmplifier` still accepts it with a deprecation warning)
- the power supply mode in the Scanner.toml is accepted if it contains `low`, `mid` or `high` (e.g. `"low voltage"` still works)
- `state(::HubertAmplifier)` returns `true` if the output is enabled, like the other amplifiers (in 0.6 it returned the raw status bytes); use `hubertStatus` for the full status
- `temperature(::HubertAmplifier)` returns a `Float64` in °C, as declared by the `Amplifier` interface (in 0.6 it returned an `Int` without unit)

TxDAQController and DAQ:
- `TxDAQController` with arbitrary waveform control: the control is accurate when, for every channel, the mean absolute deviation between desired and measured field over one period is below `absoluteAmplitudeAccuracy` (in 0.6 the maximum deviation over all samples and channels was compared)
- `TxDAQController` with arbitrary waveform control and `controlDC = true`: the control additionally requires the mean field of every channel over one period to deviate by less than the new parameter `dcAccuracy` (default 50 µT) from the desired mean field
- `calibration(txCont::TxDAQController, channelID, frequency)` rounds `frequency` to 1 mHz before looking up the cached control results and before falling back to the calibration of the DAQ
- `applyForwardCalibration!` for arbitrary waveform components: the phase of the base-frequency calibration is removed from the n-th harmonic as n·φ (in 0.6 it was 2π·n·φ)
- `scaledValues(::ArbitraryElectricalComponent)`: a positive `phase` shifts the waveform to earlier times, as for `sin(ωt + φ)`; in 0.6 it was shifted in the opposite direction
- `setTxParams(::RedPitayaDAQ, offsets, amplitudes, phases, awg=nothing)` takes the channel offsets as first argument after the DAQ; the offsets are set together with amplitudes and phases in `prepareTx` instead of in `setupTx`
- removed the `DummyDAQ`; use the `SimpleSimulatedDAQ` (see `config/SimpleSimulatedScanner`) for a DAQ without hardware
- `setTxParamsAmplitudes`, `setTxParamsPhases` and `setTxParamsFrequencies` of the `RedPitayaDAQ` take a `ScpiBatch` as second argument and only add commands to it; they no longer send on their own and do not check voltage limits
- custom DAQ types must implement `getTiming(daq)`, `currentSample(daq)` (samples since the trigger) and `rampDown(daq)` (ramp down early and return the reached sample), which the field and force protocols use instead of Red Pitaya commands; the interface declares `retrieveMeasAndRef!(frames, daq)` as called by the measurement buffers, and the `AsyncBuffer` of a DAQ must implement `sinks!`
- the `MPSMeasurementProtocol` requires a `RedPitayaDAQ`; `init` throws an error on scanners without one

Other:
- removed `isBackground` for `AcquisitionSettings` and `Sequence`; it never worked
- `dfStrength` and `dfPhase` now return the values of all periods and throw a `SequenceConfigurationError` if the drive-field components have different numbers of periods, before multiple periods were ignored
- removed the `bgdata` keyword of `saveasMDF(store, scanner, sequence, data, mdf)` and the methods `fillMDFMeasurement(mdf, sequence, data, bgdata)` with their keywords `bgDriveField` and `bgTransmit`; to store background frames, pass all frames in `data` (and in `temperatures`, `drivefield`, `applied`) and mark the background frames with `isBackgroundFrame`, as in `saveasMDF(store, scanner, sequence, data, isBackgroundFrame, mdf)`
- `getTemperature(::SimulatedTemperatureSensor)` without channel is renamed to `getTemperatures`, as in the `TemperatureSensor` interface
- type names in configurations (`type`, `deviceType`) and in `getDevices(scanner, typeName)` are matched against the type name without module prefix; a module-qualified name such as `"MyPackage.MyDevice"` is no longer found

### New features
- frequencies in a `calibration`/`transferFunction` table in the Scanner.toml can be given with a unit (e.g. `"25 kHz"`); numbers without unit are in Hz, angular frequencies such as `"1 rad/s"` or `"60 rpm"` are not possible
- added verification of valid decimations to `RedPitayaDAQ`
- the `SimpleSimulatedDAQ` runs the measurement protocols: it produces frames at once or with the delay `frameDelay` per frame, and its time runs `speedUp` times faster than the wall-clock time
- the `SimpleSimulatedDAQ` runs the control loop of the `TxDAQController`: it accepts drive-field amplitudes in volts, and as on the Red Pitaya its reference channels are those of all configured Tx channels, independent of the sequence
- `waitForMeasurement(daq)` and `inMeasurement(daq)` tell whether the running sequence has reached its measurement part, for every DAQ
- the setup and reference drive time of the `SimulatedRobot` is set by the parameter `waitTime` (default 0.5 s)

### Fixes
- `RobotBasedSystemMatrixProtocol` without `controlTx` no longer hangs on Windows after the first position (it synchronized unmapped drive-field arrays to disk); after resuming a measurement with `controlTx`, the applied control values are mapped from their file again
- `RedPitayaDAQ` no longer fails with a `BoundsError` when ramping channels are configured but no Red Pitaya has a sequence LUT
- `RedPitayaDAQ` with `allowRampTimeOptimization`: the shortened sequence steps always fill a frame exactly, so measured frames stay aligned with the sequence; the step size is reduced by a suitable integer factor instead of a fixed factor of 10, Red Pitayas without LUT no longer cause an error, and a frame length in samples that is not divisible by the number of sequence steps raises an error instead of silently shortening the steps
- `RedPitayaDAQ` checks before sending any Tx value that |offset| + sum of |amplitudes| + max |AWG| of every channel is finite and below the channel's `limitPeak`; negative offsets and arbitrary waveforms were not checked before, and offset and amplitudes were only checked separately
- `TxDAQController`: an arbitrary waveform control sequence with a long spectrum but no controlled frequency throws a clear error instead of a `MethodError`
- `TxDAQController` works with DataStructures 0.19 (creating the device and resetting the cached control results failed)
- `TxDAQController`: control works without amplifiers, and if turning on an amplifier fails, the amplifiers and the AC power are switched off and temperature control is re-enabled
- `TxDAQController` DC search (`controlDC`): the search restarts from the forward calibration when the last two steps are too close together also for zero or negative DC targets, and stops with an error instead of setting non-finite voltages
- `TxDAQController`: the slew rate of AW sequences with more than 100000 frequencies is no longer overestimated, which could reject valid control values
- clearer error message for an invalid amplifier power supply mode in the configuration
- `stop(motor)` without delay no longer throws a `MethodError`
- `getDevices(scanner, typeName)` with an unknown type name throws an error naming the type instead of a `BoundsError`
- `ProtocolException` (and thus `CancelException` and `IllegalStateException`) are now a subtype of `Exception`
- `WAVEFORM_ARBITRARY` is now exported for consistency
- if switching on a device fails at the start of a measurement, the amplifiers and the AC power are switched off again and temperature control and robots are re-enabled
- multiple fixes for `MultiSequenceSystemMatrixProtocol`: resuming a measurement compares the sequences, the background sequence and the number of background measurements with the stored ones and can continue with the stored values
- sequences: fixed loading `ContinuousMechanicalTranslationChannel`s and integer values with units (e.g. `"2mT"`), the rotation direction "standstill", `cycleDuration` of continuous channels, the amplitude of `SweepElectricalComponent`, replacing a component by its id, writing offset and rotation channels to TOML, `"a:b"` ranges and sorting channel lists; `sequenceFromDict` no longer modifies its input
- MDF: fixed `deltaSampleSize` in `fillMDFCalibration`, `saveasMDF` without a study time, and the conversion between `Tracer` and `MDFv2Tracer`
- clearer errors for unknown channel, component and device types and for invalid units
- the example sequences and protocols in `config/` load again; removed outdated scripts from `example/`
- fixed a deprecation warning and orphaned file handles
- a type name in a sequence, protocol or scanner configuration is only resolved to a type of the expected kind; a channel `type` naming a device that had been loaded before gave a `MethodError` instead of the unknown-type error
- type names in sequence, protocol and scanner configurations are found regardless of whether MPIMeasurements (or the package defining the type) is loaded with `using` in `Main`, and `toDict`/`toTOML` of channels, components and protocols write the type name without module prefix, so that the written files can be read again; the same holds for `getDevices(scanner, typeName)`
- `Protocol` throws a `ProtocolConfigurationError` naming the protocol type if the type is unknown, instead of a `MethodError`
- `fillMDFCalibration` and `saveasMDF` accept `deltaSampleSize` in any length unit (e.g. mm) and convert it to m
- `Protocol(dict, scanner)` no longer removes keys from the given configuration dict
- `RobotBasedSystemMatrixProtocol` with `bgMeas = 1` measures the background at the first position instead of failing
- `ConsoleProtocolHandler(scannerName, protocolName)` creates the protocol for the scanner of the handler instead of creating and initializing a second scanner
- `ScannerCoords` and `RobotCoords` can be created from any vector of lengths; `RobotBasedSystemMatrixProtocol` failed in `init` because the positions of MPIFiles grids are static vectors
- `RobotBasedSystemMatrixProtocol` with `bgMeas > 0` no longer replaces its configured `positions` by the positions including the background positions in `init`; initializing the protocol again added further background positions and treated the previous ones as foreground positions
- loading a sequence checks that a vector `speed` of a `StepwiseMechanicalTranslationChannel` has one entry per step and that a non-empty `enable` of a `StepwiseElectricalChannel` has one entry per value
- `SimpleSimulatedDAQ`: `setup` and `readData` no longer fail; the simulated voltages use the channel calibration at the drive-field frequency; `simulateLangevinInduced` no longer throws a `BoundsError` for zero phase and returns finite values at zero field; repeated `setup` no longer adds the receive channels again
- `RobotBasedMagneticFieldStaticProtocol` warns that a field was measured too late only if it was measured after the start of the ramp-down, like the `RobotBasedTDesignFieldProtocol`; it warned for every field measured in time
- fixes in the simulated devices: changing the current coil temperature of the `SimulationController` no longer changes its `initialCoilTemperatures`; `SimulatedTemperatureSensor` implements the `TemperatureSensor` interface and is marked as present by `init`; `SimulatedDisplay` stores the backlight state, prints its content with `showChanges` and can be loaded from a scanner configuration; `SimulatedDCSource` implements `enable`, `disable` and `output` and can be loaded from a scanner configuration; `SimulatedMotor` and `SimulatedStepperMotor` implement the `Motor` interface, and `SimulatedStepperMotor` is a `StepperMotor`; `DummySurveillanceUnit` implements `enableHeating` and `disableHeating`

## 0.6.2
- the `calibration` (transfer function) of a DAQ channel in the Scanner.toml can be given as a table that maps frequencies to values (#115)
- compat for MPIFiles 0.19
- CI and Dependabot updates

## 0.6.1
- compat for MPIFiles 0.18

## 0.6.0

### Most Important Breaking Changes
- **Breaking**: There have been multiple changes to arguments in the Scanner.toml related to both devices and the scanner, please find a detailed migration guide [here](https://magneticparticleimaging.github.io/MPIMeasurements.jl/dev/config/upgrade.html#v0.5-to-v0.6)
- **Breaking**: the receive transfer function is now defined per receive channel instead of per scanner, this allows the sequence to flexibly select receive channels and assemble the correct TF

### Improved support for arbitrary waveform components
- define an `ArbitraryElectricalComponent` by using an amplitude, phase and base waveform (`values`)
- `values` can either be a vector or the filename to an .h5 file with field "/values" located in the new `Waveforms` folder of the Scanner
- added TX controller for arbitrary waveform components (see next section)

### Updated TxDAQController and Feedback
- completely reworked internals of `TxDAQController` device
- added new `ControlSequence` type structure to implement a tx controller to control arbitrary waveform and DC enabled channels, the type of ControlSequence to be used is automatically detected based on the requirements of the sequence that should be controlled, the old behaviour is implemented as `CrossCouplingControlSequence`
- split `amplitudeAccuracy` and `fieldToVolDeviation` settings into relative and absolute values to improve flexibility, the two conditions are combined as OR
- `phaseAccuracy` has a unit now
- added caching of last control values to increase control speed of repeating measurements
- feedback calibration is now handled as a complex valued, optionally frequency dependent transfer function
- forward calibration of tx channels can now be a complex number to include a phase shift
- removed `correctCrossCoupling` setting from TxDAQControllerParams, if any field sets decouple=true the controller will try to decouple it


### New MPS Measurement Protocol
Updated the `MPSMeasurementProtocol` used to measure hybrid system matrix measurements in an MPS.
New features include:
- offsets are now defined as a `ProtocolOffsetElectricalChannel` directly in the sequence instead of the protocol
- added a wait time per offset channel, to account for slow DC sources. Any data recorded during this settling time will be discarded
- added functionality to RedPitayaDAQ channels to use H-bridges for switching the polarity of DC offsets
- new algorithm ordering the channels to reduce total wait time
- save data in proper system matrix format for hybrid reconstruction

### New MultiSequenceSystemMatrixProtocol
Measures a (hybrid) system matrix that is defined by one `Sequence` per position, this can be used to flexibly vary any component of the field sequence like amplitudes, phases and offsets. The individual measurements will be saved together as frames in a joint MDF file. Between the individual measurements the system can be instructed to wait until the value of a temperature sensor is below a configurable threshhold.

### General Updates
- the phase of signal components can now also be one of {"cosine", "cos", "sine", "sin", "-cosine", "-cos", "-sine", "-sin"} instead of giving the phase directly
- a magnetic field that needs to be decoupled will also require control
- frequency dividers can now be rational, the trajectory length will still be an integer using the lcm of the numerators
- all field amplitudes can now be given as a voltage, circumventing field control
- add `block` keyword argument to `startProtocol` of the ConsoleProtocolHandler to only return from the function when the protocol is finished
- devices now have a config file parameter containing the file from which they were initialized
- re-included implementation for fiber optical temperature sensor (FOTemp.jl)
- small fixes regarding different Isel robot versions
- renamed the `saveAsSystemMatrix` parameter to `saveInCalibFolder`
- removed `defaultSequence` parameter from scanner as the sequence is always defined in the protocol
- small updates to documentation
