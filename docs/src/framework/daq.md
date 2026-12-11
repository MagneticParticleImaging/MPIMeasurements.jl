# Implementing a DAQ

A DAQ is the device that sends the drive and focus fields of a [`Sequence`](@ref) and receives
the induced signals. Protocols do not talk to the hardware directly; they set up a sequence,
run it in a *trigger window* and read its data as frames. This page describes what a new
`AbstractDAQ` must provide for that, for example to support a commercial DAQ system.
`RedPitayaDAQ` and `SimpleSimulatedDAQ` are the two implementations in this package and serve
as references.

## What the hardware must be able to do

The interface assumes a DAQ with the following properties. A DAQ that lacks one of them can
still be implemented, but it should throw a clear error for sequences it cannot run instead of
running them differently.

- **Synchronous transmit and receive:** transmit and receive channels run on one clock, and the
  receive samples can be mapped exactly to periods of the transmitted signal.
- **Sequences:** the DAQ runs a whole sequence on its own after a trigger: periodic drive fields
  (frequencies given as dividers of a base frequency, amplitude, phase, waveform, offset) and,
  if supported, slower stepwise or continuous channels for focus fields.
- **Ramps:** the fields ramp up at the start and down at the end of a sequence, and a running
  sequence can be ramped down early on request.
- **Trigger:** a sequence starts on a trigger, either set by software or by an external signal,
  and removing the trigger stops it immediately.
- **Sample counter:** the DAQ reports how many samples have passed since the trigger.
- **Buffered receive data:** samples of the running sequence can be read while it runs, and
  the DAQ notices if unread data was overwritten.

## Trigger windows

A trigger window is one run of the sequence that the last `setup` prepared. Outside of a trigger
window the DAQ is in its configuration mode, and only there is `setup` called. One trigger
window runs these steps:

| Step | Function | Notes |
|---|---|---|
| prepare | [`MPIMeasurements.setup`](@ref) | configure channels, calibration and timing for the sequence |
| arm | [`MPIMeasurements.enterAcquisitionMode`](@ref) | ready to start on the trigger |
| start | [`MPIMeasurements.softwareTrigger!`](@ref)`(daq, true)` | or an external trigger, see below |
| read | [`MPIMeasurements.streamRxData!`](@ref) | writes the receive data to a `Channel` until all frames are read |
| wait | [`MPIMeasurements.waitForSequenceEnd`](@ref) | sequence including ramp-down has ended |
| stop | [`MPIMeasurements.softwareTrigger!`](@ref)`(daq, false)` | hard stop of the outputs |
| return | [`MPIMeasurements.enterConfigurationMode`](@ref) | back to the configuration mode |

The scanner controller runs these steps (`runSequence`); a new DAQ only implements the hooks.

A trigger window can end early, for example when the user cancels the measurement. Then the
framework calls [`MPIMeasurements.rampDown`](@ref) to ramp the fields down and removes the
trigger. If the window was stopped from outside of its producer (e.g. by `disarm` or the
deadline of the window), it stops the producer with
[`MPIMeasurements.interruptProducer`](@ref). Then it calls `enterConfigurationMode`. After that,
the next `setup` and trigger window must work again.

### Software and external trigger

[`MPIMeasurements.triggerSource`](@ref) returns `:internal` (default) if the DAQ starts on
`softwareTrigger!`, or `:external` if it waits for a signal from outside, for example from a
PLC. A DAQ that only runs on an external trigger keeps the default `softwareTrigger!`, which
throws.

## Timing

The DAQ describes the time axis of a trigger window in samples, counted from the trigger:

- [`MPIMeasurements.getTiming`](@ref) returns `(start, down, finish)`: the fields ramp up from `0`
  to `start`, the measurement runs from `start` to `down`, and the fields ramp down from `down`
  to `finish`. Without ramps, `start == 0` and `down == finish`.
- [`MPIMeasurements.currentSample`](@ref) returns the samples since the trigger. Outside of a
  running sequence it throws a [`MPIMeasurements.SequenceNotRunningError`](@ref), so that waits
  on the sample counter (`waitForSequenceEnd`, `waitForMeasurement`) end with an error instead of
  waiting forever when the sequence has stopped.
- [`MPIMeasurements.sampleRate`](@ref) returns the rate of these samples, as a `Unitful`
  frequency. If the DAQ decimates, it counts decimated samples.

From these and [`MPIMeasurements.numFramesToRead`](@ref), the framework computes
[`MPIMeasurements.windowDuration`](@ref), [`MPIMeasurements.currentFrame`](@ref) (for progress
displays), [`MPIMeasurements.waitForMeasurement`](@ref) and
[`MPIMeasurements.waitForSequenceEnd`](@ref) for every DAQ. `currentFrame` assumes that the
measurement part from `start` to `down` consists of the frames only.

## Receive data

### Frames

All receive data reach the protocols as frames: `Array{Float32, 4}` in volts with the
dimensions samples × receive channels × periods × frames.

- **Samples:** `rxNumSamplesPerPeriod(sequence)` samples per period. If the sequence averages
  blocks of samples (`acqNumAverages`), the DAQ averages them before it returns the frames.
- **Channels:** all receive channels the DAQ delivers. The frames may contain more channels than
  the sequence uses; [`MPIMeasurements.rxChannelIndicesMeasurement`](@ref) names the columns of
  the measurement channels in the order of `rxChannels(sequence)`, and
  [`MPIMeasurements.rxChannelIndicesReference`](@ref) the columns of the reference channels
  (the receive channels named by `feedbackChannelID` of the transmit channels).
- **Periods:** `acqNumPeriodsPerFrame(sequence)`.
- **Frames:** [`MPIMeasurements.numFramesToRead`](@ref) frames per trigger window, which is
  `acqNumFrames(sequence) * acqNumFrameAverages(sequence)` for a plain sequence. Frame averaging
  happens later in the buffer chain, not in the DAQ.

[`MPIMeasurements.readData`](@ref)`(daq, startFrame, numFrames)` returns such frames, counted
from 1 at `getTiming(daq).start`. It blocks until the frames are acquired and throws if data was
overwritten or corrupted.

### Producer

During a trigger window, [`MPIMeasurements.streamRxData!`](@ref) writes the receive data to a
`Channel`, from where a consumer task pushes them into the buffer chain of the protocol. The
default `streamRxData!` calls `readData` in chunks of about 0.1 s and writes frames to the
channel; with it, a DAQ only needs `readData`.

A DAQ for which single requests are too slow (for example at high sample rates) can stream the
data instead:

- `channelType(daq)` returns the type of the chunks it writes (default `Array{Float32, 4}`).
- `streamRxData!(channel, daq, numFrames)` writes these chunks.
- `AsyncBuffer(buffer, daq)` returns the first buffer of the chain, a subtype of
  `MPIMeasurements.AsyncBuffer` that turns the chunks into frames. It implements
  `push!(asyncBuffer, chunk)`, which passes complete frames to `buffer` and returns the result of
  that `push!` (or `nothing` if no frame is complete), and `sinks!(asyncBuffer, sinks)`, which
  calls `sinks!` on `buffer`. The default returns `buffer` itself, for chunks that are frames.

`RedPitayaDAQ` streams raw samples this way (`SampleChunk`, `RedPitayaAsyncBuffer`).

`streamRxData!` must not start the sequence and must not start a task; it returns `nothing` once
all frames are written. [`MPIMeasurements.interruptProducer`](@ref) must make a running
`streamRxData!` (or `readData`) return or throw within bounded time, even if the DAQ does not
respond. It is only called once the data is no longer needed, so it may stop the sequence and
close connections; `enterConfigurationMode` restores them.

## Configuration

The parameters of a DAQ are a subtype of `DAQParams` with a field
`channels::Dict{String, DAQChannelParams}`. `createDAQParams` fills them from the device section
of the `Scanner.toml`: every subsection becomes a channel, all other keys become fields of the
parameters.

```toml
[Devices.my_daq]
deviceType = "MyDAQ"
host = "192.168.1.10"

[Devices.my_daq.tx_x]
type = "tx"
channel = 1
limitPeak = "1V"
calibration = "0.1V/mT"
feedbackChannelID = "ref_x"

[Devices.my_daq.rx_main]
type = "rx"
channel = 1

[Devices.my_daq.ref_x]
type = "rx"
channel = 2
transferFunction = "0.1V/mT"
```

`channel` is the index of the hardware channel. A transmit channel (`DAQTxChannelParams`) has a
peak limit, optionally a calibration from field to voltage and the ID of its reference channel;
a receive channel (`DAQRxChannelParams`) optionally has a transfer function. `channel(daq, id)`
returns the parameters of a channel, and `channelIdx(daq, id)` its hardware index.

The amplitudes of a sequence are either fields (tesla) or voltages, the latter for example from
the control loop. `applyForwardCalibration(sequence, daq)` converts fields to voltages with the
calibration of the channels; `setup` calls it before it sends values to the hardware.

## Functions to implement

Besides the functions every `Device` implements (`_init`, `neededDependencies`,
`optionalDependencies`, `Base.close`), a DAQ implements:

| Function | Purpose |
|---|---|
| `setup(daq, sequence)` | configure everything for a sequence, outside of a trigger window |
| `enterAcquisitionMode(daq)` | ready for the trigger |
| `enterConfigurationMode(daq)` | back to configuration once the trigger is off; returns when the sequence has stopped; can be called more than once |
| `getTiming(daq)` | `(start, down, finish)` in samples since the trigger |
| `currentSample(daq)` | samples since the trigger; throws `SequenceNotRunningError(daq)` without a running sequence |
| `sampleRate(daq)` | rate of these samples |
| `rampDown(daq)` | ramp down early, wait for the end of the ramp and return the reached sample; also returns once the trigger is off; throws if the DAQ does not respond; may run in parallel to the producer |
| `readData(daq, startFrame, numFrames)` | frames of the running sequence |
| `numFramesToRead(daq)` | frames per trigger window for the last `setup` |
| `interruptProducer(daq)` | end a running producer within bounded time |
| `rxChannelIndicesMeasurement(daq)`, `rxChannelIndicesReference(daq)` | columns of the measurement and reference channels in the frames |
| `channel(daq, id)` | parameters of a channel |
| `numComponentsMax(daq)` | maximum number of periodic components per transmit channel |

Optional, with defaults:

| Function | Default |
|---|---|
| `softwareTrigger!(daq, on)` | throws (DAQ without software trigger) |
| `triggerSource(daq)` | `:internal` |
| `streamRxData!(channel, daq, numFrames)` | `readData` in chunks of about 0.1 s |
| `channelType(daq)` | `Array{Float32, 4}` |
| `AsyncBuffer(buffer, daq)` | `buffer` |

`numRxChannelsMeasurement`, `numRxChannelsReference` and `numRxChannelsActive` follow from the
index hooks. Functions such as the Red Pitaya's `setTxParams` or `enableCounterTrigger!` are
specific to one DAQ and not part of the interface.

## Skeleton

```julia
using MPIMeasurements, Unitful
import MPIMeasurements: _init, neededDependencies, optionalDependencies, channel, setup,
  enterAcquisitionMode, enterConfigurationMode, softwareTrigger!, getTiming, currentSample,
  sampleRate, rampDown, readData, numFramesToRead, interruptProducer,
  rxChannelIndicesMeasurement, rxChannelIndicesReference, numComponentsMax

Base.@kwdef struct MyDAQParams <: DAQParams
  channels::Dict{String, DAQChannelParams}
  host::String
end
MyDAQParams(dict::Dict{String, Any}) = createDAQParams(MyDAQParams, dict)

Base.@kwdef mutable struct MyDAQ <: AbstractDAQ
  MPIMeasurements.@add_device_fields MyDAQParams
  rxChanIDs::Vector{String} = String[]
  refChanIDs::Vector{String} = String[]
  numFrames::Int = 0
  # connection, state of the hardware, ...
end

_init(daq::MyDAQ) = nothing # connect to `daq.params.host`
neededDependencies(::MyDAQ) = DataType[]
optionalDependencies(::MyDAQ) = DataType[]
Base.close(daq::MyDAQ) = nothing
channel(daq::MyDAQ, id::AbstractString) = daq.params.channels[id]

function setup(daq::MyDAQ, sequence::Sequence)
  sequenceVolt = applyForwardCalibration(sequence, daq)
  daq.rxChanIDs = [id(ch) for ch in rxChannels(sequence)]
  txChannels = [ch for ch in values(daq.params.channels) if ch isa DAQTxChannelParams]
  daq.refChanIDs = unique(filter!(!isnothing, feedbackChannelID.(txChannels)))
  daq.numFrames = acqNumFrames(sequence) * acqNumFrameAverages(sequence)
  # send waveforms, ramps and receive settings of `sequenceVolt` to the hardware
end

numFramesToRead(daq::MyDAQ) = daq.numFrames
rxChannelIndicesMeasurement(daq::MyDAQ) = channelIdx(daq, daq.rxChanIDs)
rxChannelIndicesReference(daq::MyDAQ) = channelIdx(daq, daq.refChanIDs)
# ... the remaining functions of the table above
```

## Testing a new DAQ

`test/Devices/DAQ/DAQContractTests.jl` checks the promises of the hooks: a complete trigger
window, a producer that is interrupted, an early ramp-down and the timing. A DAQ that runs
without hardware (a simulation or a mock of the hardware's API) can run these checks directly.
For real hardware, `test/hardware/RedPitayaTriggerWindow.jl` shows how to run complete and
aborted trigger windows by hand.

## Reference

```@docs
MPIMeasurements.setup
MPIMeasurements.enterAcquisitionMode
MPIMeasurements.enterConfigurationMode
MPIMeasurements.softwareTrigger!
MPIMeasurements.triggerSource
MPIMeasurements.getTiming
MPIMeasurements.currentSample
MPIMeasurements.SequenceNotRunningError
MPIMeasurements.sampleRate
MPIMeasurements.windowDuration
MPIMeasurements.currentFrame
MPIMeasurements.rampDown
MPIMeasurements.readData
MPIMeasurements.numFramesToRead
MPIMeasurements.streamRxData!
MPIMeasurements.interruptProducer
MPIMeasurements.rxChannelIndicesMeasurement
MPIMeasurements.rxChannelIndicesReference
MPIMeasurements.waitForMeasurement
MPIMeasurements.waitForSequenceEnd
```
