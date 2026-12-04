# Promises of the DAQ hooks, checked for every DAQ that runs without hardware. The DAQ must be set
# up for a sequence with `numFrames` frames before each check.
@testmodule DAQContract begin
  using Test
  using Unitful
  using MPIMeasurements
  using MPIMeasurements: enterAcquisitionMode, enterConfigurationMode, softwareTrigger!, triggerSource,
    streamRxData!, interruptProducer, channelType, getTiming, currentSample, sampleRate, windowDuration,
    rampDown, waitForMeasurement, waitForSequenceEnd, numFramesToRead, rxChannelIndicesMeasurement,
    rxChannelIndicesReference, currentFrame

  export testTriggerWindow, testInterruptProducer, testRampDown, testTiming

  # One trigger window as the scanner controller runs it; the chunks are frames
  function testTriggerWindow(daq, numFrames)
    @test numFramesToRead(daq) == numFrames
    @test triggerSource(daq) in (:internal, :external)
    @test_throws MPIMeasurements.SequenceNotRunningError currentSample(daq)
    channel = Channel{channelType(daq)}(numFrames)
    enterAcquisitionMode(daq)
    softwareTrigger!(daq, true)
    @test 0 <= currentFrame(daq) <= numFrames
    @test isnothing(streamRxData!(channel, daq, numFrames))
    waitForSequenceEnd(daq)
    @test currentSample(daq) >= getTiming(daq).finish
    @test currentFrame(daq) == numFrames
    softwareTrigger!(daq, false)
    enterConfigurationMode(daq)
    enterConfigurationMode(daq)
    @test_throws MPIMeasurements.SequenceNotRunningError currentSample(daq)
    close(channel)
    chunks = collect(channel)
    @test all(chunk -> chunk isa Array{Float32, 4}, chunks)
    @test sum(chunk -> size(chunk, 4), chunks) == numFrames
    channels = [rxChannelIndicesMeasurement(daq); rxChannelIndicesReference(daq)]
    @test allunique(channels)
    @test all(chunk -> size(chunk, 2) >= maximum(channels), chunks)
  end

  # `interruptProducer` ends a producer that does not deliver; the next window works again
  function testInterruptProducer(daq, numFrames)
    channel = Channel{channelType(daq)}(numFrames)
    enterAcquisitionMode(daq)
    softwareTrigger!(daq, true)
    producer = Threads.@spawn streamRxData!(channel, daq, numFrames)
    sleep(0.05)
    @test !istaskdone(producer)
    interruptProducer(daq)
    @test timedwait(() -> istaskdone(producer), 2.0) == :ok
    softwareTrigger!(daq, false)
    enterConfigurationMode(daq)
    @test_throws MPIMeasurements.SequenceNotRunningError currentSample(daq)
  end

  # `rampDown` during the measurement returns a sample position of the window
  function testRampDown(daq)
    enterAcquisitionMode(daq)
    softwareTrigger!(daq, true)
    waitForMeasurement(daq)
    timing = getTiming(daq)
    @test timing.start <= rampDown(daq) <= timing.finish
    softwareTrigger!(daq, false)
    enterConfigurationMode(daq)
  end

  function testTiming(daq)
    timing = getTiming(daq)
    @test 0 <= timing.start <= timing.down <= timing.finish
    @test dimension(sampleRate(daq)) == dimension(u"Hz")
    @test windowDuration(daq) ≈ timing.finish / sampleRate(daq)
    @test dimension(windowDuration(daq)) == dimension(u"s")
  end
end

@testitem "DAQ contract: SimpleSimulatedDAQ" setup = [TestConfig, SimulatedScanner, SequenceFixtures, DAQContract] begin
  using Unitful
  using MPIMeasurements: enterAcquisitionMode, enterConfigurationMode, softwareTrigger!, streamRxData!,
    interruptProducer, channelType, getTiming, currentSample, rampDown, waitForMeasurement

  daq = getDAQ(simulatedScanner)
  sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))
  MPIMeasurements.setup(daq, sequence)
  numFrames = 6 # 3 frames × 2 frame averages

  @testset "Contract" begin
    testTiming(daq)
    @test MPIMeasurements.triggerSource(daq) == :internal
    testTriggerWindow(daq, numFrames)
    testRampDown(daq)
    setDAQParams!(daq; frameDelay = 10.0u"s")
    testInterruptProducer(daq, numFrames)
    setDAQParams!(daq; frameDelay = 0.0u"s")
    testTriggerWindow(daq, numFrames)
  end

  @testset "Trigger only in acquisition mode" begin
    @test_throws "not in its acquisition mode" softwareTrigger!(daq, true)
    enterAcquisitionMode(daq)
    softwareTrigger!(daq, true)
    @test_throws "still on" enterConfigurationMode(daq)
    softwareTrigger!(daq, false)
    enterConfigurationMode(daq)
  end

  @testset "Ramps" begin
    # One period (625 samples) of ramp-up and ramp-down; slowed down, a period takes 40 ms
    setDAQParams!(daq; rampTime = 40.0u"µs", speedUp = 1e-3)
    numSamples = 7500
    @test getTiming(daq) == (start = 625, down = 625 + numSamples, finish = 1250 + numSamples)
    testTiming(daq)

    enterAcquisitionMode(daq)
    softwareTrigger!(daq, true)
    waitForMeasurement(daq)
    before = currentSample(daq)
    reached = rampDown(daq)
    @test reached >= before + 625
    @test currentSample(daq) >= reached
    softwareTrigger!(daq, false)
    enterConfigurationMode(daq)

    # Removing the trigger ends a running ramp-down, which would take 10 s
    setDAQParams!(daq; rampTime = 10.0u"ms")
    enterAcquisitionMode(daq)
    softwareTrigger!(daq, true)
    triggerOff = Threads.@spawn (sleep(0.05); softwareTrigger!(daq, false))
    @test (@elapsed rampDown(daq)) < 5.0
    wait(triggerOff)
    enterConfigurationMode(daq)
    setDAQParams!(daq; rampTime = 0.0u"s", speedUp = 1.0)
  end

  @testset "Simulated faults" begin
    channel = Channel{channelType(daq)}(numFrames)
    daq.failAtFrame = 3
    enterAcquisitionMode(daq)
    softwareTrigger!(daq, true)
    @test_throws "communication error of the DAQ `my_daq_id` at frame 3" streamRxData!(channel, daq, numFrames)
    @test Base.n_avail(channel) == 2
    softwareTrigger!(daq, false)
    enterConfigurationMode(daq)
    daq.failAtFrame = nothing

    # A DAQ that does not respond: the producer waits until it is interrupted, commands throw,
    # the trigger still works
    enterAcquisitionMode(daq)
    softwareTrigger!(daq, true)
    daq.responding = false
    producer = Threads.@spawn streamRxData!(Channel{channelType(daq)}(numFrames), daq, numFrames)
    @test_throws "does not respond" currentSample(daq)
    @test_throws "does not respond" rampDown(daq)
    sleep(0.05)
    @test !istaskdone(producer)
    interruptProducer(daq)
    @test timedwait(() -> istaskdone(producer), 2.0) == :ok
    @test_throws "was interrupted" fetch(producer)
    softwareTrigger!(daq, false)
    @test_throws "does not respond" enterConfigurationMode(daq)
    daq.responding = true
    enterConfigurationMode(daq)
    testTriggerWindow(daq, numFrames)
  end

  close(simulatedScanner)
end

@testitem "DAQ contract: spy DAQ" setup = [TestConfig, FlexibleDAQs, SequenceFixtures, DAQContract] begin
  scanner = MPIScanner("TestFlexibleScanner")
  daq = getDAQ(scanner)
  MPIMeasurements.setup(daq, sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml")))
  numFrames = 6

  testTiming(daq)
  testTriggerWindow(daq, numFrames)
  # The frames of this short window fit into one chunk of the default `streamRxData!`
  @test daq.calls == [:setup, :enterAcquisitionMode, :softwareTriggerOn, :readData, :softwareTriggerOff,
    :enterConfigurationMode, :enterConfigurationMode]

  empty!(daq.calls)
  daq.blockProducer = true
  testInterruptProducer(daq, numFrames)
  @test daq.calls == [:enterAcquisitionMode, :softwareTriggerOn, :readData, :interruptProducer,
    :softwareTriggerOff, :enterConfigurationMode]
  daq.blockProducer = false

  # Without a running sequence the default `startTx` and `stopTx` run the same hooks
  empty!(daq.calls)
  startTx(daq)
  stopTx(daq)
  @test daq.calls == [:enterAcquisitionMode, :softwareTriggerOn, :softwareTriggerOff, :enterConfigurationMode]

  close(scanner)
end
