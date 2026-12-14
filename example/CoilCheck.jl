#=
CoilCheck: evaluates the single-coil checks of a PorridgeMagSphere run while it is measured, so a
coil (or RedPitaya) that gives no field stops the run instead of spoiling it.

  monitor = CoilCheck.start(protocol, labels)              # after init(protocol), before execute
  ...in the wait loop, every few seconds:
  CoilCheck.update!(monitor) == :failed && put!(channel, StopEvent())
  ...when the run is over:
  CoilCheck.stop!(monitor)

`labels` has one entry per frame (trigger edge) of the sequence. The monitor uses two kinds:
  "background"        coils off
  "coilcheck_<id>"    coil <id> alone on (the check current), all others off
Consecutive coilcheck blocks form one check. Its reference is the last background block before
it (its last `backgroundFrames` frames), each coil is the mean of the last `settledFrames` frames
of its block (coils settled). Everything else in `labels` is ignored, so a run can contain any
number of checks (GenerateDataMagSphere.jl: start, every ~33 min, end).

What is checked, per coil
  step = rms over the sensors of |B(coil on) - B(background)|
  dead      step < minStep_mT                                                    -> run stops
  changed   step more than `maxChange` off the reference check, or its field pattern differs
            (cosine similarity < minSimilarity, e.g. reversed polarity)       -> warning only
  inconclusive  too few frames or sensors received                           -> warning only
The reference is the first check of the session without a dead or inconclusive coil: the first
one of this monitor, or `reference` passed to start (CoilCheck.reference(previousMonitor)), so a
series of trajectories is compared to its first one. Only compare within one sphere placement.

Thresholds, from the recorded checks of 24 field-control runs (Dec 2026, 0.95·30 A):
  working coils   2.2 - 12.2 mT, reproducible to about 1 % within a placement
  coils 15, 16 on Dec 9 (no output from RedPitaya 8)   0.11 - 0.13 mT
  noise of a 50-frame mean   about 0.008 mT
minStep_mT = 1.0 lies a factor 2 below the weakest working coil and 8 above the dead ones. A new
sphere placement moved single coils by up to 10 %, hence maxChange = 0.2 within a session only.

Coils and RedPitayas: every RedPitaya of the cluster has 6 LUT channels (RedPitayaDAQ), so coil
channel k is on RedPitaya cld(k, 6) of the `ips` list in the scanner config. Failures are reported
with their board, and when both coils of one board fail, the board is named as the likely cause.

The observer that collects the frames runs on the protocol's thread and only adds up the frames
it needs (per sensor sums); the evaluation and the printing happen in update!, on the caller's thread.
=#
module CoilCheck

using MPIMeasurements
using MPIMeasurements: MagSphereUDPResult, PorridgeMagSphereMeasurementProtocol, getDAQ
using Printf
using Unitful

const COILCHECK_LABEL = r"^coilcheck_(\d+)$"

"Sum and count per sensor of the frames received in one window of trigger indices."
mutable struct Window
  frames::UnitRange{Int}
  sum::Matrix{Float64}       # 3 × sensors, T
  count::Vector{Int}         # valid readings per sensor
  received::Int              # frames received in the window
end
Window(frames) = Window(frames, zeros(3, 0), Int[], 0)

struct Check
  frames::UnitRange{Int}              # first frame of the first coil to last frame of the last
  background::Int                     # index into Monitor.windows
  coils::Vector{Pair{Int, Int}}       # coil ID => index into Monitor.windows
end

struct CoilResult
  coil::Int
  step_mT::Float64                    # NaN if inconclusive
  delta::Matrix{Float64}              # 3 × sensors, B(on) - B(background) in T, NaN where unknown
  status::Symbol                      # :ok, :dead, :changed, :inconclusive
  note::String
end

mutable struct Monitor
  protocol::PorridgeMagSphereMeasurementProtocol
  observer::Function
  windows::Vector{Window}
  slot::Vector{Int32}                 # trigger index → window, 0 = not needed
  checks::Vector{Check}
  @atomic complete::Int               # checks whose last frame has passed (protocol's thread)
  evaluated::Int                      # checks reported by update! (caller's thread)
  reference::Union{Nothing, Vector{CoilResult}}
  results::Vector{Vector{CoilResult}}
  boards::Dict{Int, Tuple{Int, String}}   # coil ID → (RedPitaya number, IP)
  minStep_mT::Float64
  maxChange::Float64
  minSimilarity::Float64
  ignoreCoils::Vector{Int}            # reported, but never stop the run
  failed::Bool
end

"""
    start(protocol, labels; reference = nothing, minStep_mT = 1.0, maxChange = 0.2,
          minSimilarity = 0.9, settledFrames = 50, backgroundFrames = 200, ignoreCoils = Int[]) -> Monitor

Find the checks in `labels` (see the header) and add the frame observer that collects them.
Call after `init(protocol)` and before `execute`. Coils in `ignoreCoils` (known to be off on
purpose) are reported like the others but never make the check fail.
"""
function start(protocol::PorridgeMagSphereMeasurementProtocol, labels::AbstractVector{<:AbstractString};
               reference::Union{Nothing, Vector{CoilResult}} = nothing, minStep_mT::Real = 1.0,
               maxChange::Real = 0.2, minSimilarity::Real = 0.9, settledFrames::Integer = 50,
               backgroundFrames::Integer = 200, ignoreCoils::AbstractVector{<:Integer} = Int[])
  windows, slot, checks = findChecks(labels, settledFrames, backgroundFrames)
  m = Monitor(protocol, identity, windows, slot, checks, 0, 0, reference, Vector{CoilResult}[],
              coilBoards(protocol.scanner), minStep_mT, maxChange, minSimilarity, collect(Int, ignoreCoils), false)
  m.observer = (index, frame) -> observe!(m, index, frame)
  if isempty(checks)
    println("Coil check: this run contains no single-coil check; coils are not checked.")
  else
    starts = join((first(c.frames) for c in checks), ", ")
    println("Coil check: $(length(checks)) check(s) in this run (starting at frame $starts); " *
            "every coil must change the field at the sphere by ≥ $(minStep_mT) mT, or the run stops.")
    addFrameObserver!(protocol, m.observer)
  end
  return m
end

"""
    update!(monitor) -> :ok or :failed

Report the checks completed since the last call. `:failed` once any coil of any check gave no
field; the caller should then stop the run.
"""
function update!(m::Monitor)
  complete = @atomic m.complete
  while m.evaluated < complete
    m.evaluated += 1
    check = m.checks[m.evaluated]
    try
      results = [evaluate(m, check, coil, w) for (coil, w) in check.coils]
      push!(m.results, results)
      report(m, check, results)
      any(r -> r.status == :dead && !(r.coil in m.ignoreCoils), results) && (m.failed = true)
      if isnothing(m.reference) && all(r -> r.status == :ok || r.coil in m.ignoreCoils, results)
        m.reference = results
      end
    catch e
      # a fault in the check itself must not end a measurement
      @error "Coil check at frame $(first(check.frames)) could not be evaluated; the run goes on unchecked" exception = (e, catch_backtrace())
    end
  end
  return m.failed ? :failed : :ok
end

"""
    stop!(monitor) -> :ok or :failed

Remove the observer and report the checks that were complete when the run ended (also one whose
last frames were lost). A check the run did not reach is not reported.
"""
function stop!(m::Monitor)
  removeFrameObserver!(m.protocol, m.observer)
  reached = count(c -> last(c.frames) <= m.protocol.currentFrameNum, m.checks)
  reached > (@atomic m.complete) && (@atomic m.complete = reached)
  result = update!(m)
  m.failed && println("Coil check: at least one coil gave no field in this run, see the report above.")
  return result
end

"""
    labelsFromCurrents(currents, checkCurrent) -> Vector{String}

Per-frame labels for `start` from the coil currents of a sequence (coil ID → value per frame):
"background" where all coils are off, "coilcheck_<id>" where only coil <id> is on, at
`checkCurrent`, "" otherwise. Exact by construction, for scripts without per-frame labels.
"""
function labelsFromCurrents(currents::AbstractDict{<:Integer, <:AbstractVector{<:Real}}, checkCurrent::Real)
  ids = sort(collect(keys(currents)))
  n = length(currents[first(ids)])
  all(length(currents[id]) == n for id in ids) || throw(DimensionMismatch("coil current vectors differ in length"))
  labels = fill("", n)
  for i in 1:n
    on, which = 0, 0
    for id in ids
      currents[id][i] == 0 && continue
      on += 1
      which = id
    end
    if on == 0
      labels[i] = "background"
    elseif on == 1 && isapprox(currents[which][i], checkCurrent)
      labels[i] = "coilcheck_$which"
    end
  end
  return labels
end

"The session's reference check (to pass to the next `start`), `nothing` before a clean one."
reference(m::Monitor) = m.reference

failed(m::Monitor) = m.failed

# --- Collecting (protocol's thread) ------------------------------------------

function findChecks(labels, settledFrames, backgroundFrames)
  blocks = Tuple{String, Int, Int}[]            # (label, first, last)
  for (i, label) in enumerate(labels)
    if !isempty(blocks) && blocks[end][1] == label
      blocks[end] = (label, blocks[end][2], i)
    else
      push!(blocks, (String(label), i, i))
    end
  end

  windows = Window[]
  known = Dict{UnitRange{Int}, Int}()
  window(r) = get!(() -> (push!(windows, Window(r)); length(windows)), known, r)
  tail(a, b, n) = max(a, b - n + 1):b

  checks = Check[]
  lastBackground = nothing
  i = 1
  while i <= length(blocks)
    label, a, b = blocks[i]
    if label == "background"
      lastBackground = (a, b)
    elseif occursin(COILCHECK_LABEL, label)
      coils = Pair{Int, UnitRange{Int}}[]
      while i <= length(blocks) && (m = match(COILCHECK_LABEL, blocks[i][1])) !== nothing
        _, ca, cb = blocks[i]
        push!(coils, parse(Int, m[1]) => tail(ca, cb, min(settledFrames, cld(cb - ca + 1, 2))))
        i += 1
      end
      if isnothing(lastBackground)
        @warn "Coil check at frame $a has no background before it and is not evaluated."
      else
        push!(checks, Check(a:last(last(coils)[2]), window(tail(lastBackground..., backgroundFrames)),
                            [coil => window(r) for (coil, r) in coils]))
      end
      continue
    end
    i += 1
  end

  slot = zeros(Int32, length(labels))
  for (k, w) in enumerate(windows)
    slot[w.frames] .= k
  end
  return windows, slot, checks
end

function observe!(m::Monitor, index::Int, frame::MagSphereUDPResult)
  1 <= index <= length(m.slot) || return
  k = m.slot[index]
  k == 0 || accumulate!(m.windows[k], frame)
  complete = @atomic m.complete
  c = complete
  while c < length(m.checks) && last(m.checks[c + 1].frames) <= index
    c += 1
  end
  c > complete && (@atomic m.complete = c)
  return
end

function accumulate!(w::Window, frame::MagSphereUDPResult)
  n = size(frame.data, 2)
  if size(w.sum, 2) != n
    w.sum = zeros(3, n)
    w.count = zeros(Int, n)
  end
  for s in 1:n
    frame.valid[s] || continue
    x, y, z = ustrip(u"T", frame.data[1, s]), ustrip(u"T", frame.data[2, s]), ustrip(u"T", frame.data[3, s])
    isfinite(x) && isfinite(y) && isfinite(z) || continue
    w.sum[1, s] += x
    w.sum[2, s] += y
    w.sum[3, s] += z
    w.count[s] += 1
  end
  w.received += 1
  return
end

# --- Evaluating and reporting (caller's thread) --------------------------------

function evaluate(m::Monitor, check::Check, coil::Int, k::Int)
  bg, on = m.windows[check.background], m.windows[k]
  for (w, what) in ((bg, "background"), (on, "coil-on"))
    w.received >= max(5, length(w.frames) ÷ 5) ||
      return CoilResult(coil, NaN, zeros(3, 0), :inconclusive,
                        "only $(w.received) of $(length(w.frames)) $what frames received")
  end
  n = size(on.sum, 2)
  size(bg.sum, 2) == n || return CoilResult(coil, NaN, zeros(3, 0), :inconclusive, "sensor count changed")
  delta = fill(NaN, 3, n)
  for s in 1:n
    bg.count[s] > 0 && on.count[s] > 0 || continue
    delta[:, s] .= on.sum[:, s] ./ on.count[s] .- bg.sum[:, s] ./ bg.count[s]
  end
  valid = [isfinite(delta[1, s]) for s in 1:n]
  count(valid) >= n ÷ 2 ||
    return CoilResult(coil, NaN, delta, :inconclusive, "only $(count(valid)) of $n sensors valid")
  step = sqrt(sum(abs2, delta[:, valid]) / count(valid)) * 1e3

  step < m.minStep_mT &&
    return CoilResult(coil, step, delta, :dead, @sprintf("no field (threshold %.1f mT)", m.minStep_mT))
  ref = isnothing(m.reference) ? nothing : findfirst(r -> r.coil == coil && r.status == :ok, m.reference)
  if !isnothing(ref)
    r = m.reference[ref]
    ratio = step / r.step_mT
    both = [s for s in 1:n if valid[s] && size(r.delta, 2) == n && isfinite(r.delta[1, s])]
    a, b = vec(delta[:, both]), vec(r.delta[:, both])
    similarity = isempty(both) ? NaN : sum(a .* b) / sqrt(sum(abs2, a) * sum(abs2, b))
    if abs(ratio - 1) > m.maxChange || !(similarity >= m.minSimilarity)
      return CoilResult(coil, step, delta, :changed,
                        @sprintf("%.0f %% of the reference (%.2f mT), pattern similarity %.2f",
                                 100ratio, r.step_mT, similarity))
    end
  end
  return CoilResult(coil, step, delta, :ok, "")
end

board(m::Monitor, coil) = haskey(m.boards, coil) ?
  @sprintf("RedPitaya %d (%s)", m.boards[coil]...) : "RedPitaya ?"

function report(m::Monitor, check::Check, results::Vector{CoilResult})
  where = "frames $(first(check.frames))–$(last(check.frames))"
  steps = filter(isfinite, [r.step_mT for r in results])
  range = isempty(steps) ? "" : @sprintf(", field steps %.1f–%.1f mT", minimum(steps), maximum(steps))
  bad = filter(r -> r.status != :ok, results)
  if isempty(bad)
    println("Coil check ($where): all $(length(results)) coils OK$range" *
            (isnothing(m.reference) || m.reference === results ? "" : ", as in the reference check"))
    return
  end

  dead = filter(r -> r.status == :dead && !(r.coil in m.ignoreCoils), bad)
  headline = isempty(dead) ? "$(length(bad)) of $(length(results)) coils need a look" :
                             "$(length(dead)) of $(length(results)) coils give NO FIELD"
  lines = ["Coil check ($where): $headline$range"]
  for r in bad
    push!(lines, @sprintf("  coil %2d  %-28s %7s  %s: %s%s", r.coil, board(m, r.coil),
                          isfinite(r.step_mT) ? @sprintf("%.2f mT", r.step_mT) : "-", r.status, r.note,
                          r.coil in m.ignoreCoils ? " (ignored)" : ""))
  end
  append!(lines, diagnosis(m, results))
  text = join(lines, "\n")
  isempty(dead) ? (@warn text) : (@error text)
end

"Point at the RedPitaya when both coils of a board are dead, at the coil when its partner works."
function diagnosis(m::Monitor, results::Vector{CoilResult})
  isempty(m.boards) && return String[]
  status = Dict(r.coil => r.status for r in results)
  lines = String[]
  for rp in sort(unique(first(v) for (c, v) in m.boards if get(status, c, :ok) == :dead))
    coils = sort([c for (c, v) in m.boards if first(v) == rp && haskey(status, c)])
    deadCoils = filter(c -> status[c] == :dead, coils)
    ip = last(m.boards[first(coils)])
    if length(deadCoils) == length(coils) && length(coils) > 1
      push!(lines, "  → All coils of RedPitaya $rp ($ip), $(join(coils, " and ")), give no field: most likely " *
                   "that RedPitaya or its DAQ server, not the coils. Restart its DAQ server and measure again.")
    else
      working = setdiff(coils, deadCoils)
      push!(lines, "  → Coil $(join(deadCoils, ", ")) gives no field although coil $(join(working, ", ")) on the " *
                   "same RedPitaya $rp ($ip) works: check that coil's amplifier, cable and fuse.")
    end
  end
  return lines
end

"Coil ID → (RedPitaya number, IP) from the DAQ's channel config, see the header. Empty if unknown."
function coilBoards(scanner)
  boards = Dict{Int, Tuple{Int, String}}()
  try
    daq = getDAQ(scanner)
    ips = daq.params.ips
    for (key, channel) in daq.params.channels
      m = match(r"^coil(\d+)$", key)
      isnothing(m) && continue
      rp = cld(channel.channelIdx, 6)
      boards[parse(Int, m[1])] = (rp, rp <= length(ips) ? ips[rp] : "?")
    end
  catch e
    @warn "Coil check: could not read which RedPitaya drives which coil; failures are reported without it" exception = e
  end
  return boards
end

end # module
