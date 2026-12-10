export MPIForceProtocol, MPIForceProtocolParams
"""
Parameters for the `MPIForceProtocol`

$FIELDS
"""
Base.@kwdef mutable struct MPIForceProtocolParams <: ProtocolParams
  "If set the tx amplitude and phase will be set with control steps"
  controlTx::Bool = false
  "Sequence to measure"
  sequence::Union{Sequence, Nothing} = nothing
end
function MPIForceProtocolParams(dict::Dict, scanner::MPIScanner)
  sequence = nothing
  if haskey(dict, "sequence")
    sequence = Sequence(scanner, dict["sequence"])
    dict["sequence"] = sequence
    delete!(dict, "sequence")
  end
  params = params_from_dict(MPIForceProtocolParams, dict)
  params.sequence = sequence
  return params
end
MPIForceProtocolParams(dict::Dict) = params_from_dict(MPIForceProtocolParams, dict)

Base.@kwdef mutable struct MPIForceProtocol <: Protocol
  @add_protocol_fields MPIForceProtocolParams

  seqMeasState::Union{SequenceMeasState, Nothing} = nothing

  done::Bool = false
  cancelled::Bool = false
  stopped::Bool = false
  finishAcknowledged::Bool = false
  measuring::Bool = false
  txCont::Union{TxDAQController, Nothing} = nothing
  unit::String = ""
end

function requiredDevices(protocol::MPIForceProtocol)
  result = [AbstractDAQ]
  if protocol.params.controlTx
    push!(result, TxDAQController)
  end
  return result
end

function _init(protocol::MPIForceProtocol)
  if isnothing(protocol.params.sequence)
    throw(IllegalStateException("Protocol requires a sequence"))
  end
  protocol.done = false
  protocol.cancelled = false
  protocol.stopped = false
  protocol.finishAcknowledged = false
  if protocol.params.controlTx
    protocol.txCont = getDevice(protocol.scanner, TxDAQController)
  else
    protocol.txCont = nothing
  end
  return nothing
end

function timeEstimate(protocol::MPIForceProtocol)
  est = "Unknown"
  if !isnothing(protocol.params.sequence)
    params = protocol.params
    seq = params.sequence
    totalFrames = acqNumFrames(seq) * acqNumFrameAverages(seq)
    samplesPerFrame = rxNumSamplingPoints(seq) * acqNumAverages(seq) * acqNumPeriodsPerFrame(seq)
    totalTime = (samplesPerFrame * totalFrames) / (125e6/(txBaseFrequency(seq)/rxSamplingRate(seq)))
    time = totalTime * 1u"s"
    est = string(time)
    @show est
  end
  return est
end

function enterExecute(protocol::MPIForceProtocol)
  protocol.done = false
  protocol.cancelled = false
  protocol.stopped = false
  protocol.finishAcknowledged = false
  protocol.unit = ""
end

function _execute(protocol::MPIForceProtocol)
  @debug "Measurement protocol started"

  performExperiment(protocol)

  waitForFinishAcknowledgement(protocol)

  @info "Protocol finished."
end

function performExperiment(protocol::MPIForceProtocol)
  # Start async measurement
  protocol.measuring = true

  daq = getDAQ(protocol.scanner)

  # A stop or cancel request ramps the fields down and ends the trigger window early
  try
    withArmedScanner(protocol, protocol.params.sequence) do
      sequence = protocol.params.controlTx ? controlTx(protocol.txCont, protocol.params.sequence) : protocol.params.sequence
      setup(daq, sequence)
      timing = getTiming(daq)
      runSequence(protocol.scanner) do
        while currentSample(daq) < timing.finish
          handleEvents(protocol)
          if protocol.cancelled || protocol.stopped
            rampDown(daq)
            throw(CancelException())
          end
        end
      end
    end
  catch e
    (e isa CancelException && protocol.stopped && !protocol.cancelled) || rethrow()
  end
  protocol.measuring = false

  if protocol.stopped
    put!(protocol.biChannel, OperationSuccessfulEvent(StopEvent()))
  end
  if protocol.cancelled
    throw(CancelException())
  end
end

function pause(protocol::MPIForceProtocol)
  protocol.stopped = true
end

function cancel(protocol::MPIForceProtocol)
  protocol.cancelled = true
end

function handleEvent(protocol::MPIForceProtocol, event::ProgressQueryEvent)
  reply = nothing
  framesTotal = acqNumFrames(protocol.params.sequence)
  # The DAQ counts every frame of a frame average
  framesDone = protocol.measuring ? currentFrame(getDAQ(protocol.scanner)) ÷ acqNumFrameAverages(protocol.params.sequence) : 0
  reply = ProgressEvent(framesDone, framesTotal, protocol.unit, event)
  put!(protocol.biChannel, reply)
end

handleEvent(protocol::MPIForceProtocol, event::FinishedAckEvent) = protocol.finishAcknowledged = true

protocolInteractivity(protocol::MPIForceProtocol) = Interactive()
protocolMDFStudyUse(protocol::MPIForceProtocol) = UsingMDFStudy()
