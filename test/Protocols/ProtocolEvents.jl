# Communication with an executing protocol from the side of its user. Every wait has a timeout,
# so that a protocol that does not answer fails the test instead of blocking it.
@testsnippet ProtocolEvents begin
  # Next event sent by the protocol
  function nextEvent(user; timeout = 30.0)
    task = @async take!(user)
    timedwait(() -> istaskdone(task), timeout) == :ok || error("The protocol sent no event within $timeout s")
    return fetch(task)
  end

  # Sends `event` to the protocol and returns its reply
  function request(user, event; timeout = 30.0)
    put!(user, event)
    return nextEvent(user; timeout)
  end

  # Answers the next multiple-choice question of the protocol with `choice` and returns the question
  function answerChoice(user, choice; timeout = 30.0)
    question = nextEvent(user; timeout)
    question isa MultipleChoiceEvent || error("Expected a question, got $question")
    put!(user, ChoiceAnswerEvent(findfirst(==(choice), question.choices), question))
    return question
  end

  # Whether the execution of the protocol ended within `timeout`
  function executionEnded(protocol; timeout = 30.0)
    return timedwait(() -> !isnothing(protocol.executeTask) && istaskdone(protocol.executeTask), timeout) == :ok
  end

  # Finalizes the memory-mapped arrays of finished protocols, so that their files can be removed
  # on Windows. An idle thread keeps its last task (e.g. the execution task of a protocol)
  # reachable for the garbage collector until it runs another task, so every thread runs an
  # empty task first.
  function collectMappedArrays()
    foreach(wait, [MPIMeasurements.ThreadPools.@tspawnat tid nothing for tid in 1:Threads.nthreads()])
    GC.gc()
  end

  # Executes the protocol and calls `f` with the channel to the protocol. A protocol that is
  # still running afterwards, e.g. after a failed test, is cancelled: waiting for events, some
  # protocols keep their thread busy and would block the following protocols.
  function withExecution(f, scanner, protocol)
    user = execute(scanner, protocol)
    try
      f(user)
    finally
      if !executionEnded(protocol; timeout = 1.0) && isopen(user)
        put!(user, CancelEvent())
        executionEnded(protocol) || @error "The protocol $(protocol.name) could not be cancelled"
      end
    end
  end
end
