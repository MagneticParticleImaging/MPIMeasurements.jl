function deviceTest(daq::SimpleSimulatedDAQ)
  @testset "$(string(typeof(daq)))" begin
    @test channelIdx(daq, "tx_main") == 1
    @test channelIdx(daq, ["rx_main", "feedback_main"]) == [1, 2]
    @test limitPeak(daq, "tx_main") == 1.0u"V"
    @test sinkImpedance(daq, "tx_main") == SINK_HIGH
    @test isWaveformAllowed(daq, "tx_main", WAVEFORM_SINE)
    @test feedbackChannelID(daq, "tx_main") == "feedback_main"
    @test MPIMeasurements.feedbackTransferFunction(daq, "tx_main")(25e3) ≈ 10.0u"mT/V"
    @test calibration(daq, "tx_main", 25e3) ≈ 0.1u"V/mT"
    @test numTxChannelsActive(daq) == 1

    startTx(daq)
    @test daq.txRunning
    stopTx(daq)
    @test !daq.txRunning

    sequence = sequenceFromTOML(joinpath(testConfigDir, "TestSimpleSimulatedScanner", "Sequences", "SimpleSimulatedSequence.toml"))
    MPIMeasurements.setupRx(daq, sequence)
    @test daq.rxNumSamplingPoints == rxNumSamplesPerPeriod(sequence)
    @test daq.numPeriodsPerFrame == acqNumPeriodsPerFrame(sequence)
    @test MPIMeasurements.numRxChannelsMeasurement(daq) == 1

    # Setting up Tx and reading two frames with one measurement channel
    @test_broken (MPIMeasurements.setupTx(daq, sequence); true)
    @test_broken size(readData(daq, 1, 2)[1]) == (daq.rxNumSamplingPoints, 1, 1, 2)
  end
end

@testset "Simple simulated DAQ device" begin
  f = 25.0e3u"Hz"
  t = collect(range(0.0u"s", step = 1 / (100f), length = 100))
  ϕ = (π / 2)u"rad"
  u = simulateLangevinInduced(t, 0.02u"T" .* sin.(2π * f * t .+ ϕ), f, ϕ)
  @test length(u) == length(t)
  @test maximum(u) ≈ 1.0u"V"
  @test !any(isnan, u)
  # Zero phase works for a full period
  @test_broken length(simulateLangevinInduced(t, 0.02u"T" .* sin.(2π * f * t), f, 0.0u"rad")) == length(t)
end
