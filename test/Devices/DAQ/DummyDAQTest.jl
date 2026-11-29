@testitem "Dummy DAQ device" begin
  @testset "Dummy DAQ device" begin
    daq = DummyDAQ(deviceID = "dummy_daq", params = DummyDAQParams(samplesPerPeriod = 8), dependencies = Dict{String, Union{Device, Missing}}())
    signal = sin.(range(0, 2π, length = 8))

    uMeas, uRef = readData(daq, 1, 1)
    @test size(uMeas) == size(uRef) == (8, 1, 1, 1)
    @test vec(uMeas) ≈ signal
    @test vec(uRef) ≈ signal
    uMeas, uRef = MPIMeasurements.readDataPeriods(daq, 1, 1)
    @test vec(uMeas) ≈ signal

    @test numTxChannelsActive(daq) == 1
    @test numRxChannelsActive(daq) == 1
    @test MPIMeasurements.numRxChannelsReference(daq) == 0
    @test MPIMeasurements.numRxChannelsMeasurement(daq) == 1

    @testset "Producer and buffer" begin
      daq.params.amplitude = 2
      channel = Channel{MPIMeasurements.channelType(daq)}(3)
      @test MPIMeasurements.startProducer(channel, daq, 3) == 4 # frame after the last one
      buffer = MPIMeasurements.AsyncBuffer(daq)
      push!(buffer, take!(channel))
      uMeas, uRef = MPIMeasurements.retrieveMeasAndRef!(buffer, daq)
      @test size(uMeas) == size(uRef) == (8, 1, 1, 1)
      @test vec(uMeas) ≈ 2 .* signal
      @test isnothing(buffer.samples)

      # All complete frames in the buffer are retrieved at once
      push!(buffer, take!(channel))
      push!(buffer, take!(channel))
      uMeas, uRef = MPIMeasurements.retrieveMeasAndRef!(buffer, daq)
      @test size(uMeas) == size(uRef) == (8, 1, 1, 2)
      @test vec(uRef[:, 1, 1, 2]) ≈ 2 .* signal
    end

    # The frame average buffer holds one Rx channel and one period per frame
    @test_broken MPIMeasurements.frameAverageBufferSize(daq, 2) == (8, 1, 1, 2)
    # setTxParams stores amplitude and frequency
    @test_broken (setTxParams(daq, 3.0, 2.0); daq.params.amplitude == 3.0)
  end
end
