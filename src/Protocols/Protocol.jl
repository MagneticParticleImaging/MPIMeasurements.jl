export  Protocol, ProtocolParams, name, description, scanner, params,
        init, execute, cleanup, timeEstimate, ProtocolEvent,
        DecisionEvent, AnswerEvent, StopEvent, PauseEvent, ResumeEvent, CancelEvent, RestartEvent, ProgressQueryEvent,
        ProgressEvent, UndefinedEvent, DataQueryEvent, DataAnswerEvent, FinishedNotificationEvent, FinishedAckEvent,
        ExceptionEvent, IllegaleStateEvent, DatasetStoreStorageRequestEvent, FileStorageRequestEvent, StorageSuccessEvent, StorageRequestEvent,
        OperationSuccessfulEvent, OperationUnsuccessfulEvent, OperationNotSupportedEvent, MultipleChoiceEvent, ChoiceAnswerEvent

"""
Abstract type for all protocols

Every protocol has to implement its own protocol struct which identifies it.
A concrete implementation should contain e.g. the handle to the datastore
or internal variables.
The protocol struct must at least have the fields `name`, `description`,
`scanner` and `params` and all other fields should have default values.
"""
abstract type Protocol end

abstract type ProtocolParams end

export ProtocolState, PS_UNDEFINED, PS_INIT, PS_RUNNING, PS_PAUSED, PS_FINISHED, PS_FAILED, PS_STOPPED
@enum ProtocolState PS_UNDEFINED PS_INIT PS_RUNNING PS_PAUSED PS_FINISHED PS_FAILED PS_STOPPED

export @add_protocol_fields
macro add_protocol_fields(paramType)
  return esc(quote
    name::AbstractString
    params::$(paramType)
    description::AbstractString
    scanner::MPIScanner
    biChannel::Union{BidirectionalChannel{ProtocolEvent}, Nothing} = nothing
    executeTask::Union{Task, Nothing} = nothing
  end)
end

name(protocol::Protocol)::AbstractString = protocol.name
description(protocol::Protocol)::AbstractString = protocol.description
scanner(protocol::Protocol)::MPIScanner = protocol.scanner
params(protocol::Protocol)::ProtocolParams = protocol.params
biChannel(protocol::Protocol) = protocol.biChannel

"General constructor for all concrete subtypes of Protocol."
function Protocol(protocolDict::Dict{String, Any}, scanner::MPIScanner)
  # The keys are removed while they are read, also by the parameter constructors
  protocolDict = deepcopy(protocolDict)
  if haskey(protocolDict, "name")
    name = pop!(protocolDict, "name")
  else 
    throw(ProtocolConfigurationError("There is no protocol name given in the configuration."))
  end

  if haskey(protocolDict, "description")
    description = pop!(protocolDict, "description")
  else 
    throw(ProtocolConfigurationError("There is no protocol description given in the configuration."))
  end

  if haskey(protocolDict, "targetScanner")
    targetScanner = pop!(protocolDict, "targetScanner")
    if targetScanner != scannerName(scanner)
      throw(ProtocolConfigurationError("The target scanner (`$targetScanner`) for the protocol does not match the given scanner (`$(scannerName(scanner))`)."))
    end
  else 
    throw(ProtocolConfigurationError("There is no target scanner for the protocol given in the configuration."))
  end

  if haskey(protocolDict, "type")
    protocolType = pop!(protocolDict, "type")
  else 
    throw(ProtocolConfigurationError("There is no protocol type given in the configuration."))
  end 

  ProtocolImpl = getConcreteType(Protocol, protocolType)
  isnothing(ProtocolImpl) && throw(ProtocolConfigurationError("The protocol type `$protocolType` is unknown."))
  paramsType = getConcreteType(ProtocolParams, protocolType*"Params")
  params = paramsType(protocolDict, scanner)

  return ProtocolImpl(name=name, description=description, scanner=scanner, params=params)
end

function Protocol(protocolName::AbstractString, scanner::MPIScanner)
  configDir_ = configDir(scanner)
  filename = joinpath(configDir_, "Protocols", "$protocolName.toml")

  if isfile(filename)
    protocolDict = TOML.parsefile(filename)
  else
    throw(ProtocolConfigurationError("Could not find a valid configuration for protocol with name `$protocolName` and the derived path `$filename`."))
  end

  protocolDict["name"] = protocolName

  return Protocol(protocolDict, scanner)
end

function toDict!(dict, protocol::Protocol)
  dict["type"] = string(nameof(typeof(protocol)))
  dict["description"] = description(protocol)
  dict["targetScanner"] = name(scanner(protocol))
  toDict!(dict, params(protocol))
  return dict
end

Protocol(protocolName::AbstractString, scannerName::AbstractString) = Protocol(protocolName, MPIScanner(scannerName))
Protocol(protocolDict::Dict{String, Any}, scannerName::AbstractString) = Protocol(protocolDict, MPIScanner(scannerName))

abstract type ProtocolEvent end

@mustimplement _init(protocol::Protocol) # Prepare necessary data structures, ex. buffer for samples + background meas
@mustimplement _execute(protocol::Protocol)
@mustimplement enterExecute(protocol::Protocol) # Prepare execution tracking flags, ex. execution done or cancelled flags


### all Protocols must implement these events
function cleanup(protocol::Protocol) 
  # NOP
end

function pause(protocol::Protocol)
  put!(protocol.biChannel, OperationNotSupportedEvent(PauseEvent()))
end

function resume(protocol::Protocol)
  put!(protocol.biChannel, OperationNotSupportedEvent(ResumeEvent()))
end

function stop(protocol::Protocol)
  put!(protocol.biChannel, OperationNotSupportedEvent(StopEvent()))
end

function cancel(protocol::Protocol)
  put!(protocol.biChannel, OperationNotSupportedEvent(CancelEvent()))
end
###

function init(protocol::Protocol)
  @debug "Initializing protocol $(name(protocol)) with inner initializer."
  checkRequiredDevices(protocol)
  _init(protocol)
end

function checkRequiredDevices(protocol::Protocol)
  missingDevices = []
  scanner = protocol.scanner
  for device in requiredDevices(protocol)
    if length(getDevices(scanner, device)) == 0
      push!(missingDevices, device)
    end
  end
  if length(missingDevices) > 0
    message = "Protocol $(typeof(protocol)) is missing the following required devices: " * join(string.(missingDevices), ", ", " and ")
    throw(IllegalStateException(message))
  end
end

requiredDevices(protocol::Protocol) = []

timeEstimate(protocol::Protocol) = "Unknown"

function execute(protocol::Protocol, threadID::Integer = 1)
  if isnothing(protocol.executeTask) || istaskdone(protocol.executeTask)
    @debug "Executing protocol since the execute task is either `nothing` or done."
    protocol.biChannel = BidirectionalChannel{ProtocolEvent}(32)
    @tspawnat threadID executionTask(protocol)
    return BidirectionalChannel{ProtocolEvent}(protocol.biChannel)
  else
    if !isnothing(protocol.executeTask)
      @debug "The execute task is not `nothing` but not done."
    end
    @warn "Protocol cannot be executed again as it is still running."
    return nothing
  end
end

"""
    $(SIGNATURES)

Execute `protocol` on the thread configured for protocols in the scanner's configuration.
"""
function execute(scanner::MPIScanner, protocol::Protocol)
  return execute(protocol, scanner.generalParams.protocolThreadID)
end

function executionTask(protocol::Protocol)
  protocol.executeTask = current_task()
  try
    enterExecute(protocol)
    _execute(protocol)
  catch ex
    if ex isa CancelException
      @debug "A CancelException has been thrown during execution."
      put!(protocol.biChannel, OperationSuccessfulEvent(CancelEvent()))
      close(protocol.biChannel)
    elseif ex isa IllegalStateException
      @debug "An IllegalStateException has been thrown during execution."
      put!(protocol.biChannel, IllegaleStateEvent(ex.message))
      close(protocol.biChannel)
    else
      # Let task fail
      @debug "An exception has been thrown during execution. $ex"
      put!(protocol.biChannel, ExceptionEvent(ex))
      close(protocol.biChannel)
      rethrow()
    end
  end

  @debug "Execution task ending. Closing communication channel."
  close(protocol.biChannel)
end

struct UndefinedEvent <: ProtocolEvent
  event::ProtocolEvent
end
# Interaction Events, only necessary for interactive protocolts
struct DecisionEvent <: ProtocolEvent
  message::AbstractString
end
struct AnswerEvent <: ProtocolEvent
  answer::Bool
  question::DecisionEvent
end
struct MultipleChoiceEvent <: ProtocolEvent # TODO: How about multiple values for a question?
  message::AbstractString
  choices::Vector{AbstractString}
end
struct ChoiceAnswerEvent <: ProtocolEvent
  answer::Int64
  question::MultipleChoiceEvent
end

# (Mandatory) Control flow events for all protocols
struct StopEvent <: ProtocolEvent end
struct PauseEvent <: ProtocolEvent end
struct ResumeEvent <: ProtocolEvent end
struct CancelEvent <: ProtocolEvent end
struct RestartEvent <: ProtocolEvent end
struct OperationNotSupportedEvent <: ProtocolEvent
  operation::ProtocolEvent
end
struct OperationSuccessfulEvent <: ProtocolEvent
  operation::ProtocolEvent
end
struct OperationUnsuccessfulEvent <: ProtocolEvent
  operation::ProtocolEvent
end
struct IllegaleStateEvent <: ProtocolEvent
  message::AbstractString
end
struct ExceptionEvent <: ProtocolEvent 
  exception::Exception
end
struct FinishedNotificationEvent <: ProtocolEvent end
struct FinishedAckEvent <: ProtocolEvent end
#Maybe a status (+ query) event and all Protocols have the states: UNKNOWN, INIT, EXECUTING, PAUSED, FINISHED

# Display/Information Events
struct ProgressQueryEvent <: ProtocolEvent end
struct ProgressEvent <: ProtocolEvent
  done::Int
  total::Int
  unit::AbstractString
  query::ProgressQueryEvent
end
struct DataQueryEvent <: ProtocolEvent
  message::AbstractString
end
struct DataAnswerEvent{T} <: ProtocolEvent
  data::T
  query::DataQueryEvent
end
struct UnknownDataQueryEvent <: ProtocolEvent
  query::DataQueryEvent
end

abstract type StorageRequestEvent <: ProtocolEvent end
struct DatasetStoreStorageRequestEvent <: StorageRequestEvent
  datastore::DatasetStore
  mdf::MDFv2InMemory
end
struct FileStorageRequestEvent <: StorageRequestEvent
  filename::AbstractString
end 
struct StorageSuccessEvent <: ProtocolEvent
  filename::AbstractString
end

function askConfirmation(protocol::Protocol, message::AbstractString)
  @debug "Asking for confirmation on \"$message\"."
  channel = biChannel(protocol)
  question = DecisionEvent(message)
  put!(channel, question)
  while isopen(channel) || isready(channel)
    event = take!(channel)
    # Note that for immutable objects the '==' does not guarantee that the reply is to the actual current question
    if event isa AnswerEvent && event.question == question 
      return event.answer
    else 
      handleEvent(protocol, event)
    end
    sleep(0.001)
  end
end

function askChoices(protocol::Protocol, message::AbstractString, choices::Vector{<:AbstractString})
  @debug "Asking for decision on \"$message\" with the following choices: $(join(choices, ", ", " and "))."
  channel = biChannel(protocol)
  question = MultipleChoiceEvent(message, choices)
  put!(channel, question)
  while isopen(channel) || isready(channel)
    event = take!(channel)
    # Note that for immutable objects the '==' does not guarantee that the reply is to the actual current question
    if event isa ChoiceAnswerEvent && event.question == question 
      return event.answer
    else 
      handleEvent(protocol, event)
    end
    sleep(0.001)
  end
end

handleEvent(protocol::Protocol, event::PauseEvent) = pause(protocol)
handleEvent(protocol::Protocol, event::StopEvent) = stop(protocol)
handleEvent(protocol::Protocol, event::ResumeEvent) = resume(protocol) 
handleEvent(protocol::Protocol, event::CancelEvent) = cancel(protocol)
handleEvent(protocol::Protocol, event::ProtocolEvent) = put!(biChannel(protocol), UndefinedEvent(event))
#handleEvent(protocol::Protocol, event::InfoQueryEvent) = 

# by default all event are not supported

function handleEvents(protocol::Protocol)
  while isready(protocol.biChannel)
    event = take!(protocol.biChannel)
    @debug "Protocol event handler received event of type $(typeof(event)) and is now dispatching it."
    handleEvent(protocol, event)
  end
end

"""
    waitForFinishAcknowledgement(protocol::Protocol)

Notify the user that `protocol` is finished and handle events until the user acknowledges it.
Throws a `CancelException` if the protocol is cancelled before. Expects the protocol to have the
fields `finishAcknowledged` and `cancelled`, set by its handlers of `FinishedAckEvent` and
`CancelEvent`.
"""
function waitForFinishAcknowledgement(protocol::Protocol)
  put!(protocol.biChannel, FinishedNotificationEvent())
  while !protocol.finishAcknowledged
    handleEvents(protocol)
    protocol.cancelled && throw(CancelException())
    sleep(0.01)
  end
  return nothing
end

# Traits
abstract type ProtocolInteractivity end
struct NonInteractive <: ProtocolInteractivity end
struct Interactive <: ProtocolInteractivity end
@mustimplement protocolInteractivity(protocol::Protocol)

abstract type ProtocolMDFStudyUse end
struct UsingMDFStudy <: ProtocolMDFStudyUse end
struct NotUsingMDFStudy <: ProtocolMDFStudyUse end
@mustimplement protocolMDFStudyUse(protocol::Protocol)

export isUsingMDFStudy
isUsingMDFStudy(protocol::Protocol) = protocolMDFStudyUse(protocol) isa UsingMDFStudy

include("MechanicalMPIMeasurementProtocol.jl")
include("MPIMeasurementProtocol.jl")
include("MPSMeasurementProtocol.jl")
include("MPIForceProtocol.jl")
include("RobotMPIMeasurementProtocol.jl")
include("RobotBasedProtocol.jl")
include("ContinousMeasurementProtocol.jl")
include("MultiSequenceSystemMatrixProtocol.jl")
#include("TransferFunctionProtocol.jl")