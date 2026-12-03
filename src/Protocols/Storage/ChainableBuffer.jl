mutable struct AverageBuffer{T} <: IntermediateBuffer where {T<:Number}
  target::StorageBuffer
  buffer::Array{T,4}
  setIndex::Int
end
AverageBuffer(buffer::StorageBuffer, samples, channels, periods, avgFrames) = AverageBuffer{Float32}(buffer, zeros(Float32, samples, channels, periods, avgFrames), 1)
AverageBuffer(buffer::StorageBuffer, sequence::Sequence) = AverageBuffer(buffer, rxNumSamplesPerPeriod(sequence), length(rxChannels(sequence)), acqNumPeriodsPerFrame(sequence), acqNumFrameAverages(sequence))
function push!(avgBuffer::AverageBuffer{T}, frames::AbstractArray{T,4}) where {T<:Number}
  #setIndex - 1 = how many frames were written to the buffer

  # Compute how many frames there will be
  avgSize = size(avgBuffer.buffer)
  resultFrames = div(avgBuffer.setIndex - 1 + size(frames, 4), avgSize[4])

  result = nothing
  if resultFrames > 0
    result = zeros(T, avgSize[1], avgSize[2], avgSize[3], resultFrames)
  end

  setResult = 1
  fr = 1
  while fr <= size(frames, 4)
    # How many left vs How many can fit into avgBuffer
    fit = min(size(frames, 4) - fr, avgSize[4] - avgBuffer.setIndex)

    # Insert into buffer
    toFrames = fr + fit
    toAvg = avgBuffer.setIndex + fit
    avgBuffer.buffer[:, :, :, avgBuffer.setIndex:toAvg] = @view frames[:, :, :, fr:toFrames]
    avgBuffer.setIndex += length(avgBuffer.setIndex:toAvg)
    fr = toFrames + 1

    # Average and add to result
    if avgBuffer.setIndex - 1 == avgSize[4]
      avgFrame = mean(avgBuffer.buffer, dims=4)[:, :, :, :]
      result[:, :, :, setResult] = avgFrame
      setResult += 1
      avgBuffer.setIndex = 1
    end
  end

  if !isnothing(result)
    return push!(avgBuffer.target, result)
  else
    return nothing
  end
end
sinks!(buffer::AverageBuffer, sinks::Vector{SinkBuffer}) = sinks!(buffer.target, sinks)

abstract type MeasurementBuffer <: SequenceBuffer end
# TODO Error handling? Throw own error or crash with index error
mutable struct FrameBuffer{A<: AbstractArray{Float32, 4}} <: MeasurementBuffer
  nextFrame::Integer
  data::A
end
function FrameBuffer(sequence::Sequence)
  numFrames = acqNumFrames(sequence)
  rxNumSamplingPoints = rxNumSamplesPerPeriod(sequence)
  numPeriods = acqNumPeriodsPerFrame(sequence)
  numChannel = length(rxChannels(sequence))
  @debug "Creating FrameBuffer with size $rxNumSamplingPoints x $numChannel x $numPeriods x $numFrames"
  buffer = zeros(Float32, rxNumSamplingPoints, numChannel, numPeriods, numFrames)
  return FrameBuffer(1, buffer)
end
function FrameBuffer(protocol::Protocol, file::String, sequence::Sequence)
  numFrames = acqNumFrames(sequence)
  rxNumSamplingPoints = rxNumSamplesPerPeriod(sequence)
  numPeriods = acqNumPeriodsPerFrame(sequence)
  numChannel = length(rxChannels(sequence))
  return FrameBuffer(protocol, file, Float32, (rxNumSamplingPoints, numChannel, numPeriods, numFrames))
end
function FrameBuffer(protocol::Protocol, f::String, args...)
  @debug "Creating memory-mapped FrameBuffer with size $(args[2])"
  rm(file(protocol, f), force=true)
  mapped = mmap!(protocol, f, args...)
  return FrameBuffer(1, mapped)
end

function insert!(op, buffer::FrameBuffer, from::Integer, frames::AbstractArray{Float32, 4})
  to = from + size(frames, 4) - 1
  frames = op(frames, view(buffer.data, :, :, :, from:to))
  insert!(buffer, from, frames)
end
function insert!(buffer::FrameBuffer, from::Integer, frames::AbstractArray{Float32,4})
  to = from + size(frames, 4) - 1
  buffer.data[:, :, :, from:to] = frames
  buffer.nextFrame = to
  return to
end
function push!(buffer::FrameBuffer, frames::AbstractArray{Float32,4})
  from = buffer.nextFrame
  to = insert!(buffer, from, frames)
  buffer.nextFrame = to + 1
  return (start = from, stop = to)
end
read(buffer::FrameBuffer) = buffer.data
index(buffer::FrameBuffer) = buffer.nextFrame

abstract type FieldBuffer <: SequenceBuffer end
mutable struct DriveFieldBuffer{A <: AbstractArray{ComplexF64, 4}} <: FieldBuffer
  nextFrame::Integer
  data::A
  cont::ControlSequence
end
function insert!(op, buffer::DriveFieldBuffer, from::Integer, frames::AbstractArray{ComplexF64, 4})
  to = from + size(frames, 4) - 1
  frames = op(frames, view(buffer.data, :, :, :, from:to))
  insert!(buffer, from, frames)
end
function insert!(buffer::DriveFieldBuffer, from::Integer, frames::Array{ComplexF64,4})
  # TODO duplicate to FrameBuffer
  to = from + size(frames, 4) - 1
  buffer.data[:, :, :, from:to] = frames
  buffer.nextFrame = to
  return to
end
function push!(buffer::DriveFieldBuffer, frames::Array{ComplexF64,4})
  from = buffer.nextFrame
  to = insert!(buffer, from, frames)
  buffer.nextFrame = to + 1
  return (start = from, stop = to)
end
insert!(op, buffer::DriveFieldBuffer, from::Integer, frames::Array{Float32,4}) = insert!(op, buffer, from, calcFieldsFromRef(buffer.cont, frames))
insert!(buffer::DriveFieldBuffer, from::Integer, frames::Array{Float32,4}) = insert!(buffer, from, calcFieldsFromRef(buffer.cont, frames))
push!(buffer::DriveFieldBuffer, frames::Array{Float32,4}) = push!(buffer, calcFieldsFromRef(buffer.cont, frames))
read(buffer::DriveFieldBuffer) = buffer.data
index(buffer::DriveFieldBuffer) = buffer.nextFrame

"""
    FrameSplitterBuffer(daq; meas = StorageBuffer[], ref = StorageBuffer[])

Pass the measurement channels of each frame (`rxChannelIndicesMeasurement(daq)`) to the
targets `meas` and the reference channels (`rxChannelIndicesReference(daq)`) to the targets
`ref`. `push!` and `insert!` return the result of the last target in `meas`, or `nothing`
without one. Throws if a target in `meas` does not end in a `MeasurementBuffer` or a target in
`ref` does not end in a `FieldBuffer`.
"""
struct FrameSplitterBuffer <: IntermediateBuffer
  daq::AbstractDAQ
  meas::Vector{StorageBuffer}
  ref::Vector{StorageBuffer}
  function FrameSplitterBuffer(daq::AbstractDAQ; meas = StorageBuffer[], ref = StorageBuffer[])
    for (targets, kind, other) in ((meas, MeasurementBuffer, FieldBuffer), (ref, FieldBuffer, MeasurementBuffer))
      for target in targets
        targetSinks = sinks(target)
        if !any(x -> x isa kind, targetSinks) || any(x -> x isa other, targetSinks)
          throw(ArgumentError("A target of the FrameSplitterBuffer for $(kind == MeasurementBuffer ? "measurement" : "reference") data must end in a $kind and not in a $other, but its sinks are $(typeof.(targetSinks))."))
        end
      end
    end
    return new(daq, meas, ref)
  end
end
function forward(op, buffer::FrameSplitterBuffer, frames)
  if !isempty(buffer.ref)
    uRef = frames[:, rxChannelIndicesReference(buffer.daq), :, :]
    foreach(target -> op(target, uRef), buffer.ref)
  end
  result = nothing
  if !isempty(buffer.meas)
    uMeas = frames[:, rxChannelIndicesMeasurement(buffer.daq), :, :]
    for target in buffer.meas
      result = op(target, uMeas)
    end
  end
  return result
end
push!(buffer::FrameSplitterBuffer, frames) = forward(push!, buffer, frames)
insert!(buffer::FrameSplitterBuffer, from, frames) = forward((target, u) -> insert!(target, from, u), buffer, frames)
insert!(op, buffer::FrameSplitterBuffer, from, frames) = forward((target, u) -> insert!(op, target, from, u), buffer, frames)
function sinks!(buffer::FrameSplitterBuffer, sinks::Vector{SinkBuffer})
  foreach(target -> sinks!(target, sinks), buffer.meas)
  foreach(target -> sinks!(target, sinks), buffer.ref)
  return sinks
end

"""
    DeviceUpdateBuffer(target, devices::Vector{DeviceBuffer})

Outermost buffer of a chain: whenever `push!` on `target` returns a frame range `(start, stop)`,
call `update!` on every device buffer with that range. Its sinks are those of `target` followed
by `devices`.
"""
struct DeviceUpdateBuffer <: IntermediateBuffer
  target::StorageBuffer
  devices::Vector{DeviceBuffer}
end
function push!(buffer::DeviceUpdateBuffer, chunk)
  range = push!(buffer.target, chunk)
  isnothing(range) || foreach(device -> update!(device, range...), buffer.devices)
  return range
end
sinks!(buffer::DeviceUpdateBuffer, sinks::Vector{SinkBuffer}) = append!(sinks!(buffer.target, sinks), buffer.devices)

mutable struct TemperatureBuffer{A <: AbstractArray{Float32, 2}} <: DeviceBuffer
  temperatures::A
  sensor::TemperatureSensor
end
TemperatureBuffer(sensor::TemperatureSensor, numFrames::Int64) = TemperatureBuffer(zeros(Float32, numChannels(sensor), numFrames), sensor)
update!(buffer::TemperatureBuffer, start, stop) = insert!(buffer, getTemperatures(buffer.sensor), start, stop)
function insert!(buffer::TemperatureBuffer, temps::Vector{Float32}, start, stop)
  buffer.temperatures[:, start:stop] .= temps
end
insert!(buffer::TemperatureBuffer, temps::Vector{Float64}, start, stop) = insert!(buffer, convert.(Float32, temps), start, stop)
insert!(buffer::TemperatureBuffer, temps::Vector{typeof(1.0u"°C")}, start, stop) = insert!(buffer, ustrip.(u"°C",temps), start, stop)
read(buffer::TemperatureBuffer) = buffer.temperatures

mutable struct TxDAQControllerBuffer{A <: AbstractArray{ComplexF64, 4}} <: DeviceBuffer
  nextFrame::Integer
  applied::A
  tx::TxDAQController
end
function TxDAQControllerBuffer(tx::TxDAQController, sequence::ControlSequence)
  numFrames = acqNumFrames(sequence.targetSequence)
  numPeriods = acqNumPeriodsPerFrame(sequence.targetSequence)
  bufferShape = controlMatrixShape(sequence)
  buffer = zeros(ComplexF64, bufferShape[1], bufferShape[2], numPeriods, numFrames)
  return TxDAQControllerBuffer(1, buffer, tx)
end
update!(buffer::TxDAQControllerBuffer, start, stop) = insert!(buffer, calcControlMatrix(buffer.tx.cont), start, stop)
insert!(buffer::TxDAQControllerBuffer, applied::Matrix{ComplexF64}, start, stop) = buffer.applied[:, :, :, start:stop] .= applied
read(buffer::TxDAQControllerBuffer) = buffer.applied