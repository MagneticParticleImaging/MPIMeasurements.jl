# Hardware scripts

Scripts in this folder need real hardware and are not part of `Pkg.test()`. Each one is started
by hand in an environment that contains MPIMeasurements.

## `RedPitayaTriggerWindow.jl`

Runs four trigger windows of a Red Pitaya DAQ through the DAQ hooks
(`enterAcquisitionMode`, `softwareTrigger!`, `streamRxData!`, `rampDown`, `interruptProducer`,
`enterConfigurationMode`):

```
julia --project=<environment> test/hardware/RedPitayaTriggerWindow.jl [scanner] [sequence] [numFrames] [abortAfter]
```

Defaults: scanner `SimpleRedPitayaScanner`, sequence `1DSequence`, 30 frames, abort after half of the
window duration. A frame of `1DSequence` takes 0.1 s (2500 frame averages of a 40 µs period), so the
default window runs for about 3 s and the abort happens during the measurement.

1. **Complete window:** all frames arrive (`numSamples` = frames × samples per frame), the sequence
   ramps down by itself.
2. **Aborted window:** after `abortAfter` seconds, `rampDown` ramps the fields down
   (`rampTime` about the configured ramp time; check on the oscilloscope that the outputs ramp
   instead of stopping hard), then `interruptProducer` closes the connections and the producer ends
   within `interruptTime` (expected: well below 1 s; `producerResult` is usually an error of the
   closed socket). `stopTx` connects again.
3. **Complete window after the abort:** same number of samples as in 1. A warning reports a
   difference.
4. **Complete window read with `readData`:** the default `streamRxData!` of all DAQs reads the
   frames with `RedPitayaDAQ.readData` in chunks of about 0.1 s. Expected: `numFramesToRead`
   frames, values in the range of the measured signals (`extrema`), no error about lost data.

What to note: the logged values of `getTiming`, `sampleRate` and `windowDuration`, the times
`rampTime` and `interruptTime`, and any error or warning.
