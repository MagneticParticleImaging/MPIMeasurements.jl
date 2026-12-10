@testitem "Simple simulated DAQ device" begin
  using Unitful

  @testset "Simple simulated DAQ device" begin
    f = 25.0e3u"Hz"
    t = collect(range(0.0u"s", step = 1 / (100f), length = 100))
    ϕ = (π / 2)u"rad"
    u = simulateLangevinInduced(t, 0.02u"T" .* sin.(2π * f * t .+ ϕ), f, ϕ)
    @test length(u) == length(t)
    @test maximum(u) ≈ 1.0u"V"
    @test !any(isnan, u)
    # Zero phase works for a full period
    @test length(simulateLangevinInduced(t, 0.02u"T" .* sin.(2π * f * t), f, 0.0u"rad")) == length(t)
    # Zero field at a sample, here with a phase per sample as passed by `readDataPeriods`
    @test all(isfinite, simulateLangevinInduced(t, 0.02u"T" .* sin.(2π * f * t), f, zeros(length(t))u"rad"))
    @test all(iszero, simulateLangevinInduced(t, zeros(length(t))u"T", f, ϕ))
  end
end

@testitem "Simple simulated DAQ measurement" setup = [TestConfig, SimulatedScanner, SequenceFixtures] begin
  using Unitful

  @testset "Simple simulated DAQ measurement" begin
    daq = getDAQ(simulatedScanner)
    sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))
    MPIMeasurements.setup(daq, sequence)
    MPIMeasurements.setup(daq, sequence)
    @test daq.rxChanIDs == ["rx_main"]
    @test daq.refChanIDs == ["feedback_main"]

    # 625 samples × 2 periods × 3 frames × 2 frame averages, without ramps
    numSamples = 7500
    @test MPIMeasurements.getTiming(daq) == (start = 0, down = numSamples, finish = numSamples)
    @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)
    @test_throws "the sequence of the DAQ `my_daq_id` is not running" MPIMeasurements.currentSample(daq)

    # One trigger window without a scanner controller
    startWindow(daq) = (MPIMeasurements.enterAcquisitionMode(daq); MPIMeasurements.softwareTrigger!(daq, true))
    stopWindow(daq) = (MPIMeasurements.softwareTrigger!(daq, false); MPIMeasurements.enterConfigurationMode(daq))

    @testset "Producer" begin
      @test MPIMeasurements.channelType(daq) == Array{Float32, 4}
      channel = Channel{MPIMeasurements.channelType(daq)}(32)
      startWindow(daq)
      @test isnothing(MPIMeasurements.streamRxData!(channel, daq, 6))
      stopWindow(daq)
      close(channel)
      frames = collect(channel)
      # rx_main and feedback_main are the channels 1 and 2 of the DAQ
      @test length(frames) == 6
      @test all(frame -> size(frame) == (625, 2, 2, 1), frames)
      @test all(frame -> all(isfinite, frame), frames)
      @test MPIMeasurements.rxChannelIndicesMeasurement(daq) == [1]
      @test MPIMeasurements.rxChannelIndicesReference(daq) == [2]
      uMeas = frames[2][:, MPIMeasurements.rxChannelIndicesMeasurement(daq), :, :]
      uRef = frames[2][:, MPIMeasurements.rxChannelIndicesReference(daq), :, :]
      @test readData(daq, 2, 1) ≈ frames[2]
      @test size(readData(daq, 2, 3)) == (625, 2, 2, 3)
      @test MPIMeasurements.numFramesToRead(daq) == 6

      # The frames pass the asynchronous buffer, the frame splitter and the frame averaging
      measState = MPIMeasurements.SequenceMeasState(daq, sequence)
      # The chunks of the simulated DAQ are frames, so the chain starts with the frame splitter
      @test measState.sequenceBuffer isa MPIMeasurements.DeviceUpdateBuffer
      @test measState.sequenceBuffer.target isa MPIMeasurements.FrameSplitterBuffer
      foreach(frame -> push!(measState.sequenceBuffer, frame), frames)
      data = MPIMeasurements.read(MPIMeasurements.sink(measState.sequenceBuffer, MPIMeasurements.MeasurementBuffer))
      @test size(data) == (625, 1, 2, 3)
      @test data[:, :, :, 3] ≈ (frames[5][:, 1:1, :, 1] + frames[6][:, 1:1, :, 1]) / 2

      # The error of a closed channel reaches the caller
      closedChannel = Channel{MPIMeasurements.channelType(daq)}(1)
      close(closedChannel)
      startWindow(daq)
      @test_throws InvalidStateException MPIMeasurements.streamRxData!(closedChannel, daq, 1)
      stopWindow(daq)

      setDAQParams!(daq; frameDelay = 0.01u"s")
      startWindow(daq)
      @test (@elapsed MPIMeasurements.streamRxData!(Channel{MPIMeasurements.channelType(daq)}(32), daq, 6)) >= 0.06
      stopWindow(daq)
      setDAQParams!(daq; frameDelay = 0.0u"s")
    end

    @testset "Timing" begin
      # Slowed down, the sequence takes 0.48 s
      setDAQParams!(daq; speedUp = 1e-3)
      startWindow(daq)
      MPIMeasurements.waitForMeasurement(daq)
      @test MPIMeasurements.inMeasurement(daq)
      @test 0 <= MPIMeasurements.rampDown(daq) < numSamples
      MPIMeasurements.waitForSample(daq, 100)
      stopWindow(daq)
      @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)

      setDAQParams!(daq; speedUp = 1.0)
      startWindow(daq)
      MPIMeasurements.waitForSequenceEnd(daq)
      stopWindow(daq)
      @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)
      startWindow(daq)
      sleep(0.01)
      @test !MPIMeasurements.inMeasurement(daq)
      stopWindow(daq)
    end
  end
  close(simulatedScanner)
end
