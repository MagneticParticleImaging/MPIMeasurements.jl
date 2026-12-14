@testitem "RedPitayaDAQ connection retries" begin
  using Unitful

  # Surveillance unit that counts the restarts of the DAQ
  Base.@kwdef mutable struct ResettingSurveillanceUnit <: MPIMeasurements.SurveillanceUnit
    MPIMeasurements.@add_device_fields MPIMeasurements.DummySurveillanceUnitParams
    resets::Int = 0
  end
  MPIMeasurements.hasResetDAQ(::ResettingSurveillanceUnit) = true
  MPIMeasurements.resetDAQ(su::ResettingSurveillanceUnit) = (su.resets += 1; nothing)

  # No Red Pitaya server answers on the local host
  function newDAQ(dependencies)
    params = RedPitayaDAQParams(channels = Dict{String, MPIMeasurements.DAQChannelParams}(), ips = ["127.0.0.1"],
      connectTimeout = 1.0u"s", resetWaittime = 0.0u"s")
    return RedPitayaDAQ(deviceID = "daq", params = params, dependencies = dependencies)
  end

  @testset "without a surveillance unit" begin
    daq = newDAQ(Dict{String, Union{Device, Missing}}())
    elapsed = @elapsed @test_throws Exception MPIMeasurements._init(daq)
    @test elapsed >= 1.0
  end

  @testset "restart through the surveillance unit" begin
    su = ResettingSurveillanceUnit(deviceID = "su", params = MPIMeasurements.DummySurveillanceUnitParams(), dependencies = Dict{String, Union{Device, Missing}}())
    daq = newDAQ(Dict{String, Union{Device, Missing}}("su" => su))
    elapsed = @elapsed @test_throws Exception MPIMeasurements._init(daq)
    # Retried before and after the restart
    @test su.resets == 1
    @test elapsed >= 2.0
  end
end
