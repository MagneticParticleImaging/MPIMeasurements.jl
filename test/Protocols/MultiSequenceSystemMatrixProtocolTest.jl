@testitem "MultiSequenceSystemMatrixProtocol" setup = [TestConfig, ProtocolEvents] begin
  using Unitful
  using Dates
  const MF = MPIMeasurements.MPIFiles

  @testset "MultiSequenceSystemMatrixProtocol" begin
    scanner_ = MPIScanner("TestSimpleSimulatedScanner")

    function simulatedSequence(amplitude)
      dict = MPIMeasurements.TOML.parsefile(joinpath(@__DIR__, "..", "Sequences", "TOML", "SimulatedScannerSequence.toml"))
      dict["Acquisition"]["numFrameAverages"] = 1
      dict["Fields"]["df"]["tx_main"]["c1"]["amplitude"] = [amplitude]
      return sequenceFromDict(dict)
    end
    storedSequence = simulatedSequence("0.012T")
    configuredSequence = simulatedSequence("0.010T")
    bgSequence = simulatedSequence("0.0T")
    otherBGSequence = simulatedSequence("0.001T")
    positions = MPIMeasurements.MPIFiles.RegularGridPositions([1, 1, 1], [1.0, 1.0, 1.0] .* u"mm", [0.0, 0.0, 0.0] .* u"mm")

    # Stores a measurement of `storedSequence` with `bgSequence` measured twice and returns a
    # protocol of the same name configured with the given parameters, as after restarting
    # with a changed configuration
    function restartedProtocol(protocolName; sequence = configuredSequence, bg = bgSequence, numBGMeas = 2)
      params = MultiSequenceSystemMatrixProtocolParams(sequences = [storedSequence], positions = positions, bgSequence = bgSequence, numBGMeas = 2)
      protocol = MultiSequenceSystemMatrixProtocol(name = protocolName, description = "", scanner = scanner_, params = params)
      init(protocol)
      MPIMeasurements.initMeasData(protocol)
      MPIMeasurements.store(protocol, 1)

      params = MultiSequenceSystemMatrixProtocolParams(sequences = [sequence], positions = positions, bgSequence = bg, numBGMeas = numBGMeas)
      protocol = MultiSequenceSystemMatrixProtocol(name = protocolName, description = "", scanner = scanner_, params = params)
      init(protocol)
      protocol.biChannel = BidirectionalChannel{ProtocolEvent}(4)
      return protocol
    end

    # Answers the next multiple-choice question with the choice named `answer`
    function answer(protocol, choice)
      user = BidirectionalChannel(protocol.biChannel)
      return @async begin
        question = take!(user)
        put!(user, ChoiceAnswerEvent(findfirst(==(choice), question.choices), question))
        question
      end
    end

    # Whether the question was answered; restore returns without a question if nothing differs
    answered(answerer) = timedwait(() -> istaskdone(answerer), 10.0) == :ok && fetch(answerer) isa MultipleChoiceEvent

    # The assertions are in functions, so that no reference to a protocol and its
    # memory-mapped signals remains when the protocol files are removed
    function testUseStoredSequences(protocolName)
      protocol = restartedProtocol(protocolName)
      answerer = answer(protocol, "Use")
      MPIMeasurements.restore(protocol)
      @test fetch(answerer) isa MultipleChoiceEvent
      @test protocol.restored
      @test protocol.params.sequences == [storedSequence]
      @test protocol.allSequences == [bgSequence, bgSequence, storedSequence, bgSequence, bgSequence]
      @test size(protocol.systemMeasState.signals, 4) == sum(acqNumFrames, protocol.allSequences)
      return nothing
    end

    function testCancel(protocolName)
      protocol = restartedProtocol(protocolName)
      answerer = answer(protocol, "Cancel")
      @test_throws MPIMeasurements.CancelException MPIMeasurements.restore(protocol)
      @test fetch(answerer) isa MultipleChoiceEvent
      @test !protocol.restored
      @test protocol.params.sequences == [configuredSequence]
      return nothing
    end

    # The stored background sequence and number of background measurements are compared
    # with the configured ones as well
    function testUseStoredBackground(protocolName; kwargs...)
      protocol = restartedProtocol(protocolName; sequence = storedSequence, kwargs...)
      answerer = answer(protocol, "Use")
      MPIMeasurements.restore(protocol)
      @test answered(answerer)
      @test protocol.restored
      @test protocol.params.bgSequence == bgSequence
      @test protocol.params.numBGMeas == 2
      @test protocol.allSequences == [bgSequence, bgSequence, storedSequence, bgSequence, bgSequence]
      return nothing
    end

    function testCancelBackground(protocolName)
      protocol = restartedProtocol(protocolName; sequence = storedSequence, bg = otherBGSequence)
      answerer = answer(protocol, "Cancel")
      @test_throws MPIMeasurements.CancelException MPIMeasurements.restore(protocol)
      @test answered(answerer)
      @test !protocol.restored
      @test protocol.params.bgSequence == otherBGSequence
      return nothing
    end

    function testMatching(protocolName)
      protocol = restartedProtocol(protocolName; sequence = storedSequence)
      MPIMeasurements.restore(protocol)
      @test protocol.restored
      @test !isready(BidirectionalChannel(protocol.biChannel)) # no question asked
      return nothing
    end

    # Protocol files are stored in the scratch space of the scanner
    protocolNames = ["MultiSequenceRestoreTest_" * suffix for suffix in
      ["use", "cancel", "bg", "nobg", "numbg", "cancelbg", "match"]]
    protocolDirs = [joinpath(MPIMeasurements.dir(scanner_), protocolName) for protocolName in protocolNames]
    removeProtocolDirs() = foreach(protocolDir -> rm(protocolDir, recursive = true, force = true), protocolDirs)
    removeProtocolDirs()
    try
      @testset "Use stored sequences" testUseStoredSequences(protocolNames[1])
      @testset "Cancel" testCancel(protocolNames[2])
      @testset "Use stored background sequence" testUseStoredBackground(protocolNames[3]; bg = otherBGSequence)
      @testset "Use stored background sequence instead of none" testUseStoredBackground(protocolNames[4]; bg = nothing)
      @testset "Use stored number of background measurements" testUseStoredBackground(protocolNames[5]; numBGMeas = 1)
      @testset "Cancel background" testCancelBackground(protocolNames[6])
      @testset "Matching parameters" testMatching(protocolNames[7])
    finally
      # Memory-mapped files cannot be removed on Windows before the arrays are finalized
      collectMappedArrays()
      removeProtocolDirs()
    end

    # Pausing is possible until all measurements, including the trailing background
    # measurements, are done
    @testset "Pause" begin
      params = MultiSequenceSystemMatrixProtocolParams(sequences = [configuredSequence], positions = positions, bgSequence = bgSequence, numBGMeas = 2)
      protocol = MultiSequenceSystemMatrixProtocol(name = "MultiSequencePauseTest", description = "", scanner = scanner_, params = params)
      init(protocol)
      protocol.biChannel = BidirectionalChannel{ProtocolEvent}(4)
      user = BidirectionalChannel(protocol.biChannel)
      @test length(protocol.allSequences) == 5
      protocol.systemMeasState.currPos = 5 # last background measurement
      MPIMeasurements.pause(protocol)
      @test protocol.paused
      @test !isready(user)

      protocol.paused = false
      protocol.systemMeasState.currPos = 6 # all measurements done
      MPIMeasurements.pause(protocol)
      @test !protocol.paused
      @test take!(user) isa OperationUnsuccessfulEvent
    end

    @testset "Missing positions" begin
      params = MultiSequenceSystemMatrixProtocolParams(sequences = [configuredSequence])
      protocol = MultiSequenceSystemMatrixProtocol(name = "MultiSequenceNoPositionsTest", description = "", scanner = scanner_, params = params)
      @test_throws MPIMeasurements.IllegalStateException init(protocol)
      @test_throws "Protocol requires positions" init(protocol)

      params = RobotBasedSystemMatrixProtocolParams(sequence = configuredSequence, waitTime = 0.0, bgFrames = 1, fgFrames = 1)
      protocol = RobotBasedSystemMatrixProtocol(name = "RobotNoPositionsTest", description = "", scanner = scanner_, params = params)
      @test_throws MPIMeasurements.IllegalStateException init(protocol)
      @test_throws "Protocol requires positions" init(protocol)
    end
    @testset "Measurement" begin
      # The temperature of the simulated sensor has a unit, `coolDownTo` has none
      sensor = getTemperatureSensor(scanner_)
      @test_broken MPIMeasurements.getTemperature(sensor, 1) < MultiSequenceSystemMatrixProtocolParams().coolDownTo
      # Without temperature sensor, the protocol does not wait for the coils to cool down
      delete!(scanner_.devices, deviceID(sensor))

      protocolName = "MultiSequenceMeasurementTest"
      function measurementProtocol()
        params = MultiSequenceSystemMatrixProtocolParams(sequences = [configuredSequence], positions = positions, bgSequence = bgSequence, numBGMeas = 1)
        protocol = MultiSequenceSystemMatrixProtocol(name = protocolName, description = "", scanner = scanner_, params = params)
        init(protocol)
        return protocol
      end

      # Measures the first background and cancels before the foreground measurement
      function testCancelMeasurement()
        protocol = measurementProtocol()
        withExecution(scanner_, protocol) do user
          @test answerChoice(user, "Continue").message == "Press continue when background measurement can be taken"
          @test answerChoice(user, "Cancel").message == "Press continue when foreground measurement can be taken"
          @test nextEvent(user) == OperationSuccessfulEvent(CancelEvent())
          @test executionEnded(protocol)
        end
        return nothing
      end

      # Resumes the measurement, pauses it and stores the result
      function testResumeMeasurement()
        protocol = measurementProtocol()
        withExecution(scanner_, protocol) do user
          question = nextEvent(user)
          @test question isa DecisionEvent
          put!(user, AnswerEvent(true, question))
          question = nextEvent(user)
          @test question.message == "Press continue when foreground measurement can be taken"
          put!(user, PauseEvent())
          put!(user, ChoiceAnswerEvent(2, question))
          @test nextEvent(user) == OperationSuccessfulEvent(PauseEvent())
          @test request(user, ProgressQueryEvent()).done == 3
          @test request(user, ResumeEvent()) == OperationSuccessfulEvent(ResumeEvent())
          @test answerChoice(user, "Continue").message == "Press continue when background measurement can be taken"
          @test nextEvent(user) isa FinishedNotificationEvent
          @test request(user, PauseEvent()) == OperationUnsuccessfulEvent(PauseEvent())

          signals = protocol.systemMeasState.signals
          isBackgroundFrame = [true, true, true, false, false, false, true, true, true]
          @test protocol.systemMeasState.measIsBGFrame == isBackgroundFrame
          @test all(isfinite, signals)
          @test all(frame -> !all(iszero, view(signals, :, :, :, frame)), axes(signals, 4))
          @test MF.measData(request(user, DataQueryEvent("CURR")).data) == signals[:, :, :, 9:9]

          mdf = MF.defaultMDFv2InMemory()
          MF.studyName(mdf, "ProtocolTest")
          MF.studyTime(mdf, now())
          reply = request(user, DatasetStoreStorageRequestEvent(MF.MDFDatasetStore(mktempdir()), mdf))
          @test reply isa StorageSuccessEvent
          file = MF.MDFFile(reply.filename)
          @test MF.measIsBackgroundFrame(file) == isBackgroundFrame
          @test MF.measData(file)[:, :, :, 4] == signals[:, :, :, 4]
          close(file)

          put!(user, FinishedAckEvent())
          @test executionEnded(protocol)
          @test !istaskfailed(protocol.executeTask)
        end
        return nothing
      end

      protocolDir = joinpath(MPIMeasurements.dir(scanner_), protocolName)
      rm(protocolDir, recursive = true, force = true)
      try
        @testset "Cancel" testCancelMeasurement()
        @testset "Resume" testResumeMeasurement()
      finally
        collectMappedArrays()
        rm(protocolDir, recursive = true, force = true)
      end
    end
    close(scanner_)
  end
end
