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
   closed socket). For 8 s after the interrupt the script prints every change of server mode and
   master trigger of the master Red Pitaya. `stopTx` connects again.
3. **Complete window after the abort:** same number of samples as in 1. A warning reports a
   difference. The first and the middle chunk are compared with those of window 1 per channel:
   `shift` is the offset in samples with the smallest difference (expected 0), `relDiff` the RMS
   of that difference relative to the signal (expected: noise level). Only meaningful for channels
   that receive a signal (`rmsA` well above the noise).
4. **Complete window read with `readData`:** the same loop as the default `streamRxData!` of all
   DAQs reads the frames with `RedPitayaDAQ.readData` in chunks of about 0.1 s and logs per chunk
   the duration of `readData` and the lag of the read position behind the write pointer.
   Expected: `numFramesToRead` frames, values in the range of the measured signals (`extrema`),
   no error about lost data. The Red Pitaya buffer holds 2²⁵ samples; a lag beyond that
   (about 2.1 s at 15.625 MHz) loses data.

What to note: the logged values of `getTiming`, `sampleRate` and `windowDuration`, the times
`rampTime` and `interruptTime`, the server states after the interrupt, the comparison of window 3
with window 1, the chunk table of window 4, and any error or warning.
