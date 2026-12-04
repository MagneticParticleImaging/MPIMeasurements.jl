@testitem "TxDAQController construction" begin
  using Unitful

  @testset "TxDAQController construction" begin
    txParams = TxDAQControllerParams(phaseAccuracy=0.01u"rad", relativeAmplitudeAccuracy=0.01)
    txCont = TxDAQController(deviceID="txCont", params=txParams, dependencies=Dict{String, Union{Device, Missing}}())
    @test isempty(txCont.controlResults)
    @test isnothing(MPIMeasurements.resetCachedCalibration(txCont))
    @test isempty(txCont.controlResults)
  end
end

@testitem "TxDAQController amplifiers" setup = [TestConfig, TestDevices, TestStubs] begin
  using Unitful

  @testset "TxDAQController amplifiers" begin
    scanner = MPIScanner("TestSimpleSimulatedScanner")
    daq = getDAQ(scanner)
    seq = sequenceFromTOML(joinpath(testConfigDir, "TestSimpleSimulatedScanner", "Sequences", "SimpleSimulatedSequence.toml"))
    txParams = TxDAQControllerParams(phaseAccuracy=0.01u"rad", relativeAmplitudeAccuracy=0.01)
    noDeps() = Dict{String, Union{Device, Missing}}()

    @testset "without amplifiers" begin
      txCont = TxDAQController(deviceID="txCont", params=txParams, dependencies=Dict{String, Union{Device, Missing}}("daq" => daq))
      amps = MPIMeasurements.getRequiredAmplifiers(txCont, seq)
      @test amps isa Vector{<:Amplifier}
      @test isempty(amps)
      @test isnothing(turnOn(amps))
    end

    @testset "cleanup when an amplifier fails to turn on" begin
      su = DummySurveillanceUnit(deviceID="su", params=DummySurveillanceUnitParams(), dependencies=noDeps())
      amp = TestFailingAmplifier(deviceID="failingAmp", params=TestFailingAmplifierParams(channelID="tx_main"), dependencies=noDeps())
      unusedAmp = SimulatedAmplifier(deviceID="unusedAmp", params=SimulatedAmplifierParams(channelID="other"), dependencies=noDeps())
      deps = Dict{String, Union{Device, Missing}}("daq" => daq, "su" => su, "amp" => amp, "unusedAmp" => unusedAmp)
      txCont = TxDAQController(deviceID="txCont", params=txParams, dependencies=deps)

      @test MPIMeasurements.getRequiredAmplifiers(txCont, seq) == [amp]
      @test_throws "failed to turn on" controlTx(txCont, StubControlSequence(seq))
      @test amp.turnOffCalls == 1
      @test !su.acPowerEnabled
    end
  end
end

@testitem "TxDAQController control loop" setup = [TestConfig, TestDevices, SimulatedScanner, SequenceFixtures] begin
  using Unitful
  using Test: collect_test_logs

  # In the simulated DAQ the coils warm up during each control step. The field is 1.5 % too
  # high and its phase 0.41° too late, so the controller lowers voltage and phase.
  @testset "TxDAQController control loop" begin
    daq = getDAQ(simulatedScanner)
    noDeps() = Dict{String, Union{Device, Missing}}()
    su = DummySurveillanceUnit(deviceID = "su", params = DummySurveillanceUnitParams(), dependencies = noDeps())
    amp = SimulatedAmplifier(deviceID = "amp", params = SimulatedAmplifierParams(channelID = "tx_main"), dependencies = noDeps())
    tempControl = TestTemperatureController(deviceID = "tempControl", params = TestTemperatureControllerParams(), dependencies = noDeps())
    function newTxCont(; kwargs...)
      params = TxDAQControllerParams(; phaseAccuracy = 0.5u"°", relativeAmplitudeAccuracy = 0.01, kwargs...)
      deps = Dict{String, Union{Device, Missing}}("daq" => daq, "su" => su, "amp" => amp, "tempControl" => tempControl)
      return TxDAQController(deviceID = "txCont", params = params, dependencies = deps)
    end
    sequence() = sequenceFromTOML(sequenceFixture("SimulatedControlSequence.toml"))
    numSteps(logs) = count(log -> startswith(string(log.message), "CONTROL STEP"), logs)
    controlledComponent(cont) = components(first(periodicElectricalTxChannels(MPIMeasurements.getControlResult(cont))))[1]
    function devicesReleased()
      @test_throws MPIMeasurements.SequenceNotRunningError MPIMeasurements.currentSample(daq)
      @test !amp.state
      @test !su.acPowerEnabled
      @test tempControl.controlEnabled
    end

    txCont = newTxCont()
    @test MPIMeasurements.getRequiredAmplifiers(txCont, sequence()) == [amp]

    @testset "Converges" begin
      logs, cont = collect_test_logs(() -> controlTx(txCont, sequence()))
      @test cont isa MPIMeasurements.CrossCouplingControlSequence
      @test numSteps(logs) == 2
      # Forward calibration: 5 mT × 0.1 V/mT = 0.5 V
      component = controlledComponent(cont)
      @test component.amplitude[1] ≈ 0.492534u"V" rtol = 1e-5
      @test component.phase[1] ≈ -0.00714032u"rad" rtol = 1e-5
      @test txCont.controlResults["tx_main"][25000.0] ≈ (98.5044 - 0.703365im)u"V/T" rtol = 1e-5
      devicesReleased()
    end

    @testset "Second control starts from the cached calibration" begin
      logs, cont = collect_test_logs(() -> controlTx(txCont, sequence()))
      @test numSteps(logs) == 1
      @test controlledComponent(cont).amplitude[1] ≈ 0.492534u"V" rtol = 1e-5
      devicesReleased()
    end

    @testset "Too few control steps" begin
      txCont = newTxCont(maxControlSteps = 1)
      @test_throws "could not reach a stable field after 1 steps" collect_test_logs(() -> controlTx(txCont, sequence()))
      @test isempty(txCont.controlResults)
      devicesReleased()
    end

    @testset "Initial guess above the voltage limit" begin
      # 12 mT × 0.1 V/mT exceeds the limit of 1 V of tx_main
      dict = loadFixtureDict("SimulatedControlSequence.toml")
      dict["Fields"]["df"]["tx_main"]["c1"]["amplitude"] = ["0.012T"]
      @test_throws "Initial guess for the controller already exceeds" collect_test_logs(() -> controlTx(newTxCont(), sequenceFromDict(dict)))
      @test !amp.state
    end
  end

  close(simulatedScanner)
end

@testitem "DC search step" begin
  @testset "DC search step" begin
    step = MPIMeasurements.dcSearchStep
    voltsPerTesla = [100.0, 50.0]
    minStep = 5e-6
    # Linear system B = 0.01 T/V * V + 1 mT: the secant step reaches the target exactly
    B(V) = 0.01 .* V .+ 1e-3
    previous = (V=[0.1, 0.2], B=B([0.1, 0.2]))
    last = (V=[0.3, 0.5], B=B([0.3, 0.5]))
    for target in ([2e-3, 3e-3], [-2e-3, 0.0], [0.0, 0.0])
      @test step(previous, last, target, voltsPerTesla, minStep) ≈ (target .- 1e-3) ./ 0.01
    end

    # Fields of the last two steps too close together: restart from the forward calibration,
    # also for negative and zero targets
    close_ = (V=[0.3, 0.2000001], B=[B(0.3), B(0.2000001)])
    for target in ([2e-3, 3e-3], [-2e-3, -3e-3], [0.0, 0.0])
      @test step(previous, close_, target, voltsPerTesla, minStep) == target .* voltsPerTesla
    end

    @test_throws "non-finite voltages" step(previous, (V=[0.3, 0.5], B=[NaN, 1.0]), [0.0, 0.0], voltsPerTesla, minStep)
  end
end

@testitem "AW Tx time signal and slew rate" setup = [TestConfig] begin
  using Unitful

  @testset "AW Tx time signal and slew rate" begin
    seq = sequenceFromTOML(joinpath(testConfigDir, "TestSimpleSimulatedScanner", "Sequences", "SimpleSimulatedSequence.toml"))
    N = rxNumSamplingPoints(seq)
    samplingRate = rxSamplingRate(seq)
    # 1 V cosine at bin 10; its maximum slew rate is 2π*f*1 V
    tx = zeros(ComplexF64, 1, N÷2+1)
    tx[1, 11] = 1.0
    expectedSlew = 2π*(10*samplingRate/N)*1.0u"V"
    for maxIndex in (N÷2+1, 51)
      # Only the fields used by `txToTimeDomain`
      cont = (maxIndex = maxIndex, currSequence = seq)
      signal, rate = MPIMeasurements.txToTimeDomain(tx, cont)
      Nsignal = maxIndex == N÷2+1 ? N : 2maxIndex-2
      @test size(signal) == (1, Nsignal)
      @test maximum(abs, signal) ≈ 1.0
      @test rate ≈ samplingRate*Nsignal/N
      slew = maximum(abs, diff(signal, dims=2))*u"V"*rate
      @test isapprox(slew, expectedSlew, rtol=0.03)
    end
  end
end

@testitem "Cross-coupling field accuracy" setup = [TestConfig] begin
  using Unitful

  @testset "Cross-coupling field accuracy" begin
    seq = sequenceFromTOML(joinpath(testConfigDir, "TestSimpleSimulatedScanner", "Sequences", "SimpleSimulatedSequence.toml"))
    # Only `targetSequence` is used to decide between the diagonal and the full matrix
    cont = MPIMeasurements.CrossCouplingControlSequence(seq, seq,
      MPIMeasurements.OrderedDict{PeriodicElectricalChannel, MPIMeasurements.TxChannelParams}(),
      Int[], MPIMeasurements.TransferFunction[], nothing, nothing)
    txCont = TxDAQController(deviceID="txCont", dependencies=Dict{String, Union{Device, Missing}}(),
      params=TxDAQControllerParams(phaseAccuracy=0.01u"rad", relativeAmplitudeAccuracy=0.01))

    Ω = fill(20e-3 + 0im, 1, 1)
    # A phase deviation of -359.99° is a deviation of 0.01° after wrapping to [-180°, 180°]
    Γ = fill(20e-3 * exp(im*deg2rad(-359.99)), 1, 1)
    @test MPIMeasurements.fieldAccuracyReached(cont, txCont, Γ, Ω)
    # A deviation of 1° is still detected
    Γ = fill(20e-3 * exp(im*deg2rad(1.0)), 1, 1)
    @test !MPIMeasurements.fieldAccuracyReached(cont, txCont, Γ, Ω)
  end
end

@testitem "AW field accuracy" setup = [TestConfig] begin
  using Unitful

  @testset "AW field accuracy" begin
    seq = sequenceFromTOML(joinpath(testConfigDir, "TestSimpleSimulatedScanner", "Sequences", "SimpleSimulatedSequence.toml"))
    nFreq = rxNumSamplingPoints(seq)÷2+1
    # Only `currSequence` and `maxIndex` are used to synthesize the time signals
    cont = MPIMeasurements.AWControlSequence(seq, seq, MPIMeasurements.OrderedDict{PeriodicElectricalChannel, MPIMeasurements.TxChannelParams}(),
      Int[], MPIMeasurements.TransferFunction[], falses(2, 1, nFreq), [], nFreq, zeros(ComplexF64, 0, 0))
    txCont(absolute, dc=nothing) = TxDAQController(deviceID="txCont", dependencies=Dict{String, Union{Device, Missing}}(),
      params=TxDAQControllerParams(phaseAccuracy=0.01u"rad", relativeAmplitudeAccuracy=0.01, absoluteAmplitudeAccuracy=absolute,
        controlDC=!isnothing(dc), dcAccuracy=something(dc, 50.0u"µT")))
    # rfft coefficients: column 1 is the DC field, column k+1 the amplitude of a cosine at bin k
    Ω = zeros(ComplexF64, 2, nFreq)
    Ω[:, 2] = [10e-3, 5e-3]

    # Cosine deviations of 100 µT and 10 µT have mean absolute deviations of 63.7 µT and 6.4 µT:
    # their mean over both channels (35 µT) is below 50 µT, the first channel is not
    Γ = copy(Ω)
    Γ[:, 4] = [100e-6, 10e-6]
    @test !MPIMeasurements.fieldAccuracyReached(cont, txCont(50.0u"µT"), Γ, Ω)
    @test MPIMeasurements.fieldAccuracyReached(cont, txCont(70.0u"µT"), Γ, Ω)

    # DC deviations of 20 µT and -30 µT are only checked if DC is controlled
    Γdc = copy(Ω)
    Γdc[:, 1] = [20e-6, -30e-6]
    @test MPIMeasurements.fieldAccuracyReached(cont, txCont(50.0u"µT"), Γdc, Ω)
    @test MPIMeasurements.fieldAccuracyReached(cont, txCont(50.0u"µT", 40.0u"µT"), Γdc, Ω)
    @test !MPIMeasurements.fieldAccuracyReached(cont, txCont(50.0u"µT", 25.0u"µT"), Γdc, Ω)
  end
end

@testitem "AW control spectrum length" begin
  @testset "AW control spectrum length" begin
    maxIndex = MPIMeasurements.controlMaxIndex
    @test maxIndex(falses(1, 1, 1000)) == 1000
    rfftIndices = falses(1, 2, 200001)
    rfftIndices[1, 2, 100000] = true
    @test maxIndex(rfftIndices) == 110001
    rfftIndices = falses(1, 2, 200001)
    rfftIndices[1, 1, 10] = true
    @test maxIndex(rfftIndices) == 65537
    # Truncation would reach the end of a spectrum of even length
    rfftIndices = falses(1, 2, 200000)
    rfftIndices[1, 1, 190000] = true
    @test maxIndex(rfftIndices) == 200000
    @test_throws "has no controlled frequency" maxIndex(falses(1, 2, 200001))
  end
end
