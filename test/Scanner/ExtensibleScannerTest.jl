# Test the flexibility of the scanner instantiation
#
# The scanner should be composable not only of devices defined within
# MPIMeasurements, but also from the outside.
@testmodule FlexibleDAQs begin
  using MPIMeasurements
  using Unitful

  ### This section can be in a different package, which is not coupled to MPIMeasurements.jl as a dependency
  export FlexibleDAQ, FlexibleDAQParams

  Base.@kwdef struct FlexibleDAQParams <: MPIMeasurements.DeviceParams
    samplesPerPeriod::Int
    sendFrequency::typeof(1u"kHz")
  end

  FlexibleDAQParams(dict::Dict) = params_from_dict(FlexibleDAQParams, dict)

  # Records the calls of the DAQ hooks in their order. Its sequence ends as soon as the trigger is
  # set, so that `currentSample` is at `finish` for the whole trigger window.
  Base.@kwdef mutable struct FlexibleDAQ <: MPIMeasurements.AbstractDAQ
    MPIMeasurements.@add_device_fields FlexibleDAQParams
    "Calls of the DAQ hooks; the trigger is recorded as `:softwareTriggerOn` or `:softwareTriggerOff`."
    calls::Vector{Symbol} = Symbol[]
    numFrames::Int = 1
    acquisitionMode::Bool = false
    trigger::Bool = false
    interrupted::Threads.Atomic{Bool} = Threads.Atomic{Bool}(false)
    "If `true`, the producer delivers no frames until it is interrupted."
    blockProducer::Bool = false
  end

  function MPIMeasurements.init(daq::FlexibleDAQ)
    @debug "Initializing flexible DAQ with ID `$(daq.deviceID)`."

    daq.present = true
  end

  MPIMeasurements.checkDependencies(daq::FlexibleDAQ) = true

  Base.close(daq::FlexibleDAQ) = nothing

  function MPIMeasurements.setup(daq::FlexibleDAQ, sequence::MPIMeasurements.Sequence)
    push!(daq.calls, :setup)
    daq.numFrames = MPIMeasurements.acqNumFrames(sequence) * MPIMeasurements.acqNumFrameAverages(sequence)
  end

  function MPIMeasurements.enterAcquisitionMode(daq::FlexibleDAQ)
    push!(daq.calls, :enterAcquisitionMode)
    daq.interrupted[] = false
    daq.acquisitionMode = true
  end

  function MPIMeasurements.softwareTrigger!(daq::FlexibleDAQ, on::Bool)
    push!(daq.calls, on ? :softwareTriggerOn : :softwareTriggerOff)
    on && !daq.acquisitionMode && error("The flexible DAQ is not in its acquisition mode.")
    daq.trigger = on
  end

  function MPIMeasurements.enterConfigurationMode(daq::FlexibleDAQ)
    push!(daq.calls, :enterConfigurationMode)
    daq.trigger && error("The trigger of the flexible DAQ is still on.")
    daq.acquisitionMode = false
  end

  numSamples(daq::FlexibleDAQ) = daq.numFrames * daq.params.samplesPerPeriod
  MPIMeasurements.getTiming(daq::FlexibleDAQ) = (start = 0, down = numSamples(daq), finish = numSamples(daq))
  MPIMeasurements.currentSample(daq::FlexibleDAQ) = daq.trigger ? numSamples(daq) : error("The sequence of the flexible DAQ is not running.")
  MPIMeasurements.sampleRate(daq::FlexibleDAQ) = uconvert(u"Hz", daq.params.samplesPerPeriod * daq.params.sendFrequency)

  function MPIMeasurements.rampDown(daq::FlexibleDAQ)
    push!(daq.calls, :rampDown)
    return MPIMeasurements.currentSample(daq)
  end

  MPIMeasurements.channelType(daq::FlexibleDAQ) = Array{Float32, 4}

  function MPIMeasurements.startProducer(channel::Channel, daq::FlexibleDAQ, numFrames)
    push!(daq.calls, :startProducer)
    for _ in 1:numFrames
      while daq.blockProducer && !daq.interrupted[]
        sleep(0.001)
      end
      daq.interrupted[] && error("The producer of the flexible DAQ was interrupted.")
      put!(channel, zeros(Float32, daq.params.samplesPerPeriod, 1, 1, 1))
    end
    return nothing
  end

  function MPIMeasurements.interruptProducer(daq::FlexibleDAQ)
    push!(daq.calls, :interruptProducer)
    daq.interrupted[] = true
  end

  function MPIMeasurements.setTxParams(daq::FlexibleDAQ, amplitude, phase; postpone=false)
  end

  function MPIMeasurements.currentFrame(daq::FlexibleDAQ)
      return 1;
  end

  function MPIMeasurements.currentPeriod(daq::FlexibleDAQ)
      return 1;
  end

  function MPIMeasurements.readData(daq::FlexibleDAQ, startFrame, numFrames)
    uMeas=zeros(2,2,2,2)
    uRef=zeros(2,2,2,2)
    return uMeas, uRef
  end

  function MPIMeasurements.readDataPeriods(daq::FlexibleDAQ, startPeriod, numPeriods)
    uMeas=zeros(2,2,2,2)
    uRef=zeros(2,2,2,2)
    return uMeas, uRef
  end

  ### / External section
end

@testitem "Extensible scanner" setup = [TestConfig, FlexibleDAQs] begin
  using Unitful

  @testset "Extensible scanner" begin
    scannerName_ = "TestFlexibleScanner"
    scanner = MPIScanner(scannerName_)

    @testset "Meta" begin
      @test name(scanner) == scannerName_
      @test configDir(scanner) == joinpath(testConfigDir, scannerName_)
    end

    @testset "General" begin
      generalParams_ = generalParams(scanner)
      @test generalParams_ isa MPIScannerGeneral
      @test generalParams_.boreSize == 1337u"mm"
      @test generalParams_.facility == "My awesome institute"
      @test generalParams_.manufacturer == "Me, Myself and I"
      @test generalParams_.name == scannerName_
      @test generalParams_.topology == "FFL"
      @test generalParams_.gradient == 42u"T/m"
      @test scannerBoreSize(scanner) == 1337u"mm"
      @test scannerFacility(scanner) == "My awesome institute"
      @test scannerManufacturer(scanner) == "Me, Myself and I"
      @test scannerName(scanner) == scannerName_
      @test scannerTopology(scanner) == "FFL"
      @test scannerGradient(scanner) == 42u"T/m"
    end

    @testset "Devices" begin

      @testset "DAQ" begin
        daq = getDevice(scanner, "my_daq_id")
        @test daq isa FlexibleDAQ
        @test daq.params.samplesPerPeriod == 1000
        @test daq.params.sendFrequency == 25u"kHz"
      end
    end

    close(scanner)
  end
end
