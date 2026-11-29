@testitem "Red Pitaya ramp time optimization" begin
  @testset "Red Pitaya ramp time optimization" begin
    @testset "Samples per sequence step" begin
      @test MPIMeasurements.sequenceSamplesPerStep(1000, 10) == 100
      @test MPIMeasurements.sequenceSamplesPerStep(1000, 1) == 1000
      @test_throws MPIMeasurements.SequenceConfigurationError MPIMeasurements.sequenceSamplesPerStep(1000, 3)
      @test_throws "A frame of 1000 samples cannot be divided into 3 sequence steps of equal length (remainder 1 samples)" MPIMeasurements.sequenceSamplesPerStep(1000, 3)
    end

    @testset "Ramp waste" begin
      @test MPIMeasurements.rampWaste(0.05, 1.0) ≈ 0.95
      @test MPIMeasurements.rampWaste(1.5, 1.0) ≈ 0.5
      @test MPIMeasurements.rampWaste(0.0, 1.0) == 0
    end

    @testset "Subdivision factor" begin
      factor = MPIMeasurements.rampOptimizationFactor
      # 1 s steps of 100 samples: 2, 4 and 5 waste more than 0.1 s, 10 is the smallest divisor below
      @test factor(100, 100, 0.05) == 10
      # 1 s steps of 4 samples: no divisor reaches 0.1 s, 4 wastes least
      @test factor(4, 4, 0.05) == 4
      # Step rate limit excludes the factor 4
      @test factor(4, 4, 0.05; maxStepRate = 2) == 2
      # No admissible divisor
      @test factor(4, 4, 0.05; maxStepRate = 1) == 1
      # Prime number of samples: the only divisor exceeds the step rate limit
      @test factor(7, 7, 0.05; maxStepRate = 3) == 1
      # Subdividing does not reduce the waste
      @test factor(2, 2, 0.55) == 1
      # Red Pitaya with decimation 64 and 1 s steps
      samplingRate = 125e6/64
      @test factor(1953125, samplingRate, 0.05) == 25

      # The factor always divides the step, respects the step rate and never wastes more than no subdivision
      for samplesPerStep in [12, 97, 100, 360, 1953125], timePerStep in [0.5, 1.0, 3.0], rampTime in [0.0, 0.05, 1.7]
        rate = samplesPerStep/timePerStep
        f = factor(samplesPerStep, rate, rampTime)
        @test samplesPerStep % f == 0
        @test f == 1 || f*rate/samplesPerStep <= MPIMeasurements.maxSequenceStepRate
        @test MPIMeasurements.rampWaste(rampTime, timePerStep/f) <= MPIMeasurements.rampWaste(rampTime, timePerStep)
      end
    end

    @testset "Repeating LUT steps" begin
      lut = [1.0 2.0; 3.0 4.0]
      @test MPIMeasurements.repeatSteps(lut, 2) == [1.0 1.0 2.0 2.0; 3.0 3.0 4.0 4.0]
      @test isnothing(MPIMeasurements.repeatSteps(nothing, 3))
      luts = Union{Nothing, Array{Float64}}[lut, nothing]
      repeated = MPIMeasurements.repeatSteps.(luts, 3)
      @test size(repeated[1]) == (2, 6)
      @test isnothing(repeated[2])
      enableLuts = Union{Nothing, Array{Bool}}[nothing, nothing]
      @test all(isnothing, MPIMeasurements.repeatSteps.(enableLuts, 3))
    end
  end
end
