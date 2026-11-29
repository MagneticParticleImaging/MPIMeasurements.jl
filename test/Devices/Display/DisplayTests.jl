function deviceTest(disp::SimulatedDisplay)
  @testset "$(string(typeof(disp)))" begin
    writeLine(disp, 2, 3, "abc")
    @test String(disp.displayRepresention[2, 3:5]) == "abc"
    @test all(==(' '), disp.displayRepresention[1, :])
    clear(disp)
    @test all(==(' '), disp.displayRepresention)

    @test hasBacklight(disp)
    # `setBacklight` stores the state in the display
    backlightOn(disp)
    @test_broken disp.backlightState
    backlightOff(disp)
    @test !disp.backlightState

    # With `showChanges`, writing a line also prints the display content
    disp.showChanges = true
    @test_broken redirect_stdout(devnull) do
      writeLine(disp, 1, 1, "x")
      true
    end
  end
end

@testset "SimulatedDisplay" begin
  disp = SimulatedDisplay(deviceID = "simulated_display", params = SimulatedDisplayParams(), dependencies = Dict{String, Union{Device, Missing}}())
  init(disp)
  @test MPIMeasurements.isPresent(disp)
  # The device struct needs a `configFile` field to be loaded from a scanner configuration
  @test_broken isnothing(MPIMeasurements.validateDeviceStruct(SimulatedDisplay))
  deviceTest(disp)
end
