import MetalKit

/// The dot scope's lit grid on the GPU: `dotScopeBeam` lights every dot from
/// each beam sample `DotScopeSimulation` queues (120 a second), keeping the
/// phosphor in GPU buffers, and the fragment shader draws from the result.
/// The CPU only builds the traces, a few hundred points each.
final class DotScopeBeamField {
  private struct Uniforms {
    var columns: UInt32, rows: UInt32, samples: UInt32, subsamples: UInt32
    var offset: UInt32
    var reset: UInt32
    var headKeep: Float, tailKeep: Float, tailBrightness: Float
  }

  private static let inFlight = 3
  let shared: DotScopeMetalShared
  private let pipeline: MTLComputePipelineState
  private let frames = DispatchSemaphore(value: DotScopeBeamField.inFlight)
  private var traces: [MTLBuffer] = []
  private var frame = 0
  private var head: MTLBuffer?, tail: MTLBuffer?
  /// Per dot: your light, the agent's, and how fresh it is.
  private(set) var lit: MTLBuffer?
  private(set) var grid: DotScopeGrid?

  init(_ shared: DotScopeMetalShared, pipeline: MTLComputePipelineState) {
    self.shared = shared
    self.pipeline = pipeline
  }

  func prepareGrid(in view: MTKView, pitch: Float = 3.5) -> DotScopeGrid? {
    let size = view.drawableSize
    let scale = Float(view.contentScaleFactor)
    guard size.width >= 1, size.height >= 1, scale > 0 else { return nil }
    return prepare(DotScopeGrid(pixelWidth: Int(size.width), pixelHeight: Int(size.height), scale: scale, pitch: pitch))
  }

  func prepare(_ next: DotScopeGrid) -> DotScopeGrid? {
    guard next != grid else { return grid }
    for _ in 0..<Self.inFlight { frames.wait() }
    defer { for _ in 0..<Self.inFlight { frames.signal() } }
    let device = shared.device
    let dots = max(1, next.count)
    let traceLength = DotScopeSimulation.Beams.capacity * 4 * DotScopeSimulation.beamSamples(next) * MemoryLayout<Float>.stride
    traces = (0..<Self.inFlight).compactMap { _ in device.makeBuffer(length: traceLength, options: .storageModeShared) }
    head = device.makeBuffer(length: dots * MemoryLayout<SIMD2<Float>>.stride, options: .storageModePrivate)
    tail = device.makeBuffer(length: dots * MemoryLayout<SIMD2<Float>>.stride, options: .storageModePrivate)
    lit = device.makeBuffer(length: dots * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared)
    frame = 0
    grid = traces.count == Self.inFlight && head != nil && tail != nil && lit != nil ? next : nil
    return grid
  }

  /// Lights the grid from `beams`, then draws it in `view`.
  func draw<FragmentUniforms>(in view: MTKView, grid: DotScopeGrid, beams: DotScopeSimulation.Beams, uniforms: FragmentUniforms) {
    guard let commands = encode(beams, grid: grid) else { return }
    shared.encodeTriangle(in: view, commands: commands, uniforms: uniforms, buffer: lit)
  }

  /// A command buffer with `beams` lighting the grid encoded, not committed.
  /// Nil when there's no grid to light.
  func encode(_ beams: DotScopeSimulation.Beams, grid: DotScopeGrid) -> (any MTLCommandBuffer)? {
    guard grid == self.grid, let head, let tail, let lit else { return nil }
    frames.wait()
    guard let commands = shared.queue.makeCommandBuffer() else { frames.signal(); return nil }
    commands.addCompletedHandler { [frames] _ in frames.signal() }
    let count = min(beams.count, DotScopeSimulation.Beams.capacity)
    guard count > 0, beams.samples == DotScopeSimulation.beamSamples(grid),
          beams.trace.count >= count * 4 * beams.samples,
          let encoder = commands.makeComputeCommandEncoder() else { return commands }
    let buffer = traces[frame]
    frame = (frame + 1) % Self.inFlight
    beams.trace.withUnsafeBytes { bytes in
      buffer.contents().copyMemory(from: bytes.baseAddress!, byteCount: count * 4 * beams.samples * MemoryLayout<Float>.stride)
    }
    encoder.setComputePipelineState(pipeline)
    encoder.setBuffer(head, offset: 0, index: 0)
    encoder.setBuffer(tail, offset: 0, index: 1)
    encoder.setBuffer(lit, offset: 0, index: 2)
    encoder.setBuffer(buffer, offset: 0, index: 3)
    let width = pipeline.threadExecutionWidth
    let keeps = DotScopeSimulation.phosphorKeeps
    for index in 0..<count {
      let decays = beams.decays[index]
      var uniforms = Uniforms(
        columns: UInt32(grid.columns), rows: UInt32(grid.rows), samples: UInt32(beams.samples),
        subsamples: UInt32(DotScopeSimulation.subsamplesPerColumn),
        offset: UInt32(index * 4 * beams.samples), reset: beams.reset && index == 0 ? 1 : 0,
        headKeep: decays ? keeps.head : 1, tailKeep: decays ? keeps.tail : 1,
        tailBrightness: DotScopeSimulation.phosphorTailBrightness
      )
      encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 4)
      // Serial dispatches: each sample sees the phosphor the last one left.
      encoder.dispatchThreads(MTLSize(width: grid.count, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
    }
    encoder.endEncoding()
    return commands
  }
}
