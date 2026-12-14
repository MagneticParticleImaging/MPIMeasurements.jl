@testitem "RedPitayaDAQ connection retries" begin
  using Unitful

  # Surveillance unit that counts the restarts of the DAQ
  Base.@kwdef mutable struct ResettingSurveillanceUnit <: MPIMeasurements.SurveillanceUnit
    MPIMeasurements.@add_device_fields MPIMeasurements.DummySurveillanceUnitParams
    resets::Int = 0
  end
  MPIMeasurements.hasResetDAQ(::ResettingSurveillanceUnit) = true
  MPIMeasurements.resetDAQ(su::ResettingSurveillanceUnit) = (su.resets += 1; nothing)

  # Controller that restarts the DAQ itself
  mutable struct ResettingController <: ScannerController
    resets::Int
  end
  MPIMeasurements.resetDAQ(c::ResettingController, ::Device) = (c.resets += 1; true)

  newSU() = ResettingSurveillanceUnit(deviceID = "su", params = MPIMeasurements.DummySurveillanceUnitParams(),
    dependencies = Dict{String, Union{Device, Missing}}())

  # No Red Pitaya server answers on the local host
  function newDAQ(dependencies, controller)
    params = RedPitayaDAQParams(channels = Dict{String, MPIMeasurements.DAQChannelParams}(), ips = ["127.0.0.1"],
      connectTimeout = 1.0u"s", resetWaittime = 0.0u"s")
    daq = RedPitayaDAQ(deviceID = "daq", params = params, dependencies = dependencies)
    isnothing(controller) || attachController!(daq, controller)
    return daq
  end

  @testset "the virtual controller restarts through the surveillance unit" begin
    su = newSU()
    daq = newDAQ(Dict{String, Union{Device, Missing}}("su" => su), VirtualScannerController())
    elapsed = @elapsed @test_throws Exception MPIMeasurements._init(daq)
    # Retried before and after the restart
    @test su.resets == 1
    @test elapsed >= 2.0
  end

  @testset "no restart without a surveillance unit or without a controller" begin
    daq = newDAQ(Dict{String, Union{Device, Missing}}(), VirtualScannerController())
    @test !MPIMeasurements.resetDAQ(daq.controller, daq)
    elapsed = @elapsed @test_throws Exception MPIMeasurements._init(daq)
    @test elapsed < 2.0

    su = newSU()
    daq = newDAQ(Dict{String, Union{Device, Missing}}("su" => su), nothing)
    @test_throws Exception MPIMeasurements._init(daq)
    @test su.resets == 0
  end

  @testset "restart through another controller" begin
    su = newSU()
    c = ResettingController(0)
    daq = newDAQ(Dict{String, Union{Device, Missing}}("su" => su), c)
    @test_throws Exception MPIMeasurements._init(daq)
    @test c.resets == 1
    @test su.resets == 0
  end
end
