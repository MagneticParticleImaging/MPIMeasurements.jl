@testitem "MPIMeasurementProtocol" setup = [TestConfig, SimulatedScanner, SequenceFixtures, ProtocolEvents] begin
  using Unitful
  using Dates
  const MF = MPIMeasurements.MPIFiles

  function newProtocol(; kwargs...)
    sequence = sequenceFromTOML(sequenceFixture("SimulatedScannerSequence.toml"))
    params = MPIMeasurementProtocolParams(; sequence, kwargs...)
    protocol = MPIMeasurementProtocol(name = "MPIMeasurementTest", description = "", scanner = simulatedScanner, params = params)
    init(protocol)
    return protocol
  end

  # Stores the measurement in a new dataset store and returns the file
  function storeMeasurement(user)
    store = MF.MDFDatasetStore(mktempdir())
    mdf = MF.defaultMDFv2InMemory()
    MF.studyName(mdf, "ProtocolTest")
    MF.studyTime(mdf, now())
    reply = request(user, DatasetStoreStorageRequestEvent(store, mdf))
    reply isa StorageSuccessEvent || error("Storing failed: $reply")
    return MF.MDFFile(reply.filename)
  end

  daq = getDAQ(simulatedScanner)

  @testset "Measurement with background" begin
    protocol = newProtocol(fgFrames = 3, bgFrames = 2, saveTemperatureData = true)
    withExecution(simulatedScanner, protocol) do user
      # Events are handled while the protocol waits for an answer
      question = nextEvent(user)
      @test question isa MultipleChoiceEvent
      progress = request(user, ProgressQueryEvent())
      @test (progress.done, progress.total, progress.unit) == (0, 0, "N/A")
      put!(user, ChoiceAnswerEvent(2, question))
      @test answerChoice(user, "Continue").message == "Press continue when foreground measurement can be taken"
      @test nextEvent(user) isa FinishedNotificationEvent

      progress = request(user, ProgressQueryEvent())
      @test (progress.done, progress.total, progress.unit) == (3, 3, "Frames")
      for (query, numFrames) in [("BG", 2), ("FRAME:2", 1), ("BUFFER", 3)]
        reply = request(user, DataQueryEvent(query))
        @test reply isa DataAnswerEvent
        @test size(MF.measData(reply.data)) == (625, 1, 2, numFrames)
      end
      @test isnothing(request(user, DataQueryEvent("FRAME:4")).data)
      @test request(user, DataQueryEvent("UNKNOWN")) isa MPIMeasurements.UnknownDataQueryEvent
      for event in [PauseEvent(), ResumeEvent(), StopEvent()]
        @test request(user, event) == OperationNotSupportedEvent(event)
      end

      file = storeMeasurement(user)
      data = MF.measData(file)
      @test size(data) == (625, 1, 2, 5)
      @test all(isfinite, data)
      @test !all(iszero, data)
      @test MF.measIsBackgroundFrame(file) == [true, true, false, false, false]
      @test MF.acqNumFrames(file) == 5
      # The temperatures of every stored frame reach the TemperatureBuffer
      temperatures = MPIMeasurements.read(protocol.protocolMeasState, MPIMeasurements.TemperatureBuffer)
      @test size(temperatures, 2) == 5
      @test all(!iszero, temperatures)

      put!(user, FinishedAckEvent())
      @test executionEnded(protocol)
      @test !istaskfailed(protocol.executeTask)
    end
    @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)

    # The background measurement of the previous execution is reused
    protocol.params.reuseLastBGMeas = true
    withExecution(simulatedScanner, protocol) do user
      @test nextEvent(user) isa FinishedNotificationEvent
      file = storeMeasurement(user)
      @test MF.measIsBackgroundFrame(file) == [false, false, false, true, true]

      # The number of the current frame is computed from the frame data instead of the frame index
      @test_broken request(user, DataQueryEvent("CURRFRAME")) isa DataAnswerEvent
    end
  end

  @testset "High power off" begin
    highPowerOff(simulatedScanner)
    protocol = newProtocol()
    withExecution(simulatedScanner, protocol) do user
      event = nextEvent(user)
      # A protocol reports an `IllegalStateException` as `IllegaleStateEvent`
      @test event isa IllegaleStateEvent
      @test occursin("high power of the scanner is off", event.message)
      @test executionEnded(protocol)
    end
    @test state(simulatedScanner) == ScannerState.STANDBY
    highPowerOn(simulatedScanner)
  end

  @testset "Cancel" begin
    protocol = newProtocol()
    withExecution(simulatedScanner, protocol) do user
      answerChoice(user, "Cancel")
      @test nextEvent(user) == OperationSuccessfulEvent(CancelEvent())
      @test executionEnded(protocol)
    end

    # Cancel during the measurement, which lasts about 2 s
    setDAQParams!(daq; frameDelay = 0.05u"s")
    protocol = newProtocol(measureBackground = false, fgFrames = 20)
    withExecution(simulatedScanner, protocol) do user
      @test timedwait(() -> protocol.measuring, 30.0) == :ok
      @test request(user, CancelEvent()) == OperationSuccessfulEvent(CancelEvent())
      @test executionEnded(protocol)
    end
    # The cancel ramps the window down and stops the producer before the protocol ends
    producer = protocol.seqMeasState.producer
    @test timedwait(() -> istaskdone(producer), 1.0) == :ok
    @test producer.exception isa AcquisitionAbortedException
    @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)
    setDAQParams!(daq; frameDelay = 0.0u"s")
  end

  close(simulatedScanner)
end
