function deviceTest(simCont::SimulationController)
  @testset "$(string(typeof(simCont)))" begin
    initial = copy(MPIMeasurements.initialCoilTemperatures(simCont))
    @test MPIMeasurements.currentCoilTemperatures(simCont) == initial
    for (channelID, temperature) in initial
      @test MPIMeasurements.initialCoilTemperatures(simCont, channelID) == temperature
      @test MPIMeasurements.currentCoilTemperatures(simCont, channelID) == temperature
      raised = uconvert(u"K", temperature) + 10.0u"K"
      MPIMeasurements.currentCoilTemperatures(simCont, channelID, raised)
      @test uconvert(u"K", MPIMeasurements.currentCoilTemperatures(simCont, channelID)) ≈ raised
      # Changing the current temperature keeps the initial temperature
      @test_broken MPIMeasurements.initialCoilTemperatures(simCont, channelID) == temperature
    end
  end
end
