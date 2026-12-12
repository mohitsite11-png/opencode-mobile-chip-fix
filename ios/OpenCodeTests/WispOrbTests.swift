import Foundation
import Metal
import Testing
@testable import OpenCode

/// The call's voice orb, Wisp's (`WispOrbSim`, `WispOrb.metal`).
@Suite struct WispOrbTests {
  private func config(_ mood: FloatingCallMood, speaking: Bool = false, muted: Bool = false, scene: FloatingCallScene? = nil) -> LivingOrbConfig {
    LivingOrbConfig(mood: mood, isMuted: muted, isSpeaking: speaking, scene: scene)
  }

  @Test func callMomentsMapToWispStates() {
    #expect(config(.connecting).wispState(userLevel: 0) == .connecting)
    #expect(config(.live).wispState(userLevel: 0) == .listening)
    #expect(config(.live).wispState(userLevel: 0.5) == .listening)
    #expect(config(.live, speaking: true).wispState(userLevel: 0) == .speaking)
    #expect(config(.thinking, speaking: true).wispState(userLevel: 0.5) == .bothSpeaking)
    #expect(config(.live, speaking: true, muted: true).wispState(userLevel: 0.5) == .speaking)
    #expect(config(.thinking).wispState(userLevel: 0) == .thinking)
    #expect(config(.needsInput).wispState(userLevel: 0) == .confirming)
    #expect(config(.ended).wispState(userLevel: 0) == .sleeping)
    #expect(config(.live, scene: .needsInput).wispState(userLevel: 0) == .confirming)
    #expect(config(.live, muted: true, scene: .bothSpeaking).wispState(userLevel: 0) == .speaking)
  }

  @Test func toolNamesPickThinkingsChoreography() {
    #expect(WispOrbChoreo.classify(nil) == .reasoning)
    #expect(WispOrbChoreo.classify("read") == .scan)
    #expect(WispOrbChoreo.classify("web_search") == .scan)
    #expect(WispOrbChoreo.classify("mystery") == .reasoning)
    #expect(WispOrbChoreo.classify("websearch") == .scan)
    #expect(WispOrbChoreo.classify("bash") == .spark)
    #expect(WispOrbChoreo.classify("task") == .reasoning)
  }

  @Test func tunablesDefaultToWispsLook() {
    #expect(WispOrbTuning.current == WispOrbTuning())
    #expect(WispOrbTuning().columns == 40)
    #expect(WispOrbTunables.coupling.defaultValue == .harmonicTwist)
  }

  /// Every field is a `float4`, in the shader's order.
  @Test func uniformsMatchTheShadersLayout() {
    #expect(MemoryLayout<WispOrbUniforms>.stride == 63 * 16)
    #expect(MemoryLayout<WispOrbUniforms>.offset(of: \WispOrbUniforms.circles) == 30 * 16)
    #expect(MemoryLayout<WispOrbUniforms>.offset(of: \WispOrbUniforms.view) == 59 * 16)
  }

  @Test func aVoiceLightsTheLensAndStaysFinite() {
    var sim = WispOrbSim()
    let tuning = WispOrbTuning()
    var frame = WispOrbUniforms()
    for i in 0..<240 {
      let level: Float = 0.4 + 0.3 * sin(Float(i) * 0.2)
      sim.step(1 / 120, user: level, agent: 0, state: .listening, reduceMotion: false, tuning: tuning)
      frame = sim.frame(tuning, view: WispOrbPlacement(center: [100, 100], pixelsPerPoint: 3))
    }
    #expect(frame.grid.x == 40)
    #expect(frame.levels.x > 0.05)
    #expect(sim.userTrace.amplitude > 0.05)
    let all = Mirror(reflecting: frame).children.compactMap { $0.value as? SIMD4<Float> }
    #expect(all.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite && $0.w.isFinite })
  }

  @Test func reduceMotionHoldsStill() {
    var sim = WispOrbSim()
    let tuning = WispOrbTuning()
    sim.step(0, user: 0, agent: 0.5, state: .speaking, reduceMotion: true, tuning: tuning)
    let a = sim.frame(tuning, view: WispOrbPlacement(center: .zero, pixelsPerPoint: 3))
    sim.step(0.5, user: 0, agent: 0.5, state: .speaking, reduceMotion: true, tuning: tuning)
    let b = sim.frame(tuning, view: WispOrbPlacement(center: .zero, pixelsPerPoint: 3))
    #expect(a.tintBase.w == 1)
    #expect(a.clock == b.clock)
    #expect(b.phosphor.x == 0 && b.phosphor.y == 0)
  }

  /// One frame through `wispOrbCells`: cells inside the lens light, the
  /// corners stay dark, and nothing is NaN.
  @Test func theCellKernelLightsTheLens() throws {
    let compute = try #require(DotScopeMetalShared.makeCompute(kernel: "wispOrbCells"))
    let device = compute.device
    let queue = try #require(device.makeCommandQueue())
    var sim = WispOrbSim()
    let tuning = WispOrbTuning()
    for _ in 0..<120 { sim.step(1 / 120, user: 0.6, agent: 0.5, state: .bothSpeaking, reduceMotion: false, tuning: tuning) }
    var uniforms = sim.frame(tuning, view: WispOrbPlacement(center: [150, 150], pixelsPerPoint: 3))
    let cols = tuning.columns, count = cols * cols
    let stride = MemoryLayout<SIMD4<Float>>.stride
    let phosphor = try #require(device.makeBuffer(length: count * stride, options: .storageModeShared))
    let cells = try #require(device.makeBuffer(length: 2 * count * stride, options: .storageModeShared))
    memset(phosphor.contents(), 0, phosphor.length)
    var traces = (0..<64).map { SIMD4(lowHalf: sim.userTrace.newest($0), highHalf: sim.agentTrace.newest($0)) }
    let commands = try #require(queue.makeCommandBuffer())
    let encoder = try #require(commands.makeComputeCommandEncoder())
    encoder.setComputePipelineState(compute.pipeline)
    encoder.setBytes(&uniforms, length: MemoryLayout<WispOrbUniforms>.stride, index: 0)
    encoder.setBuffer(phosphor, offset: 0, index: 1)
    encoder.setBytes(&traces, length: traces.count * stride, index: 2)
    encoder.setBuffer(cells, offset: 0, index: 3)
    encoder.dispatchThreads(MTLSize(width: cols, height: cols, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
    encoder.endEncoding()
    commands.commit()
    commands.waitUntilCompleted()

    let out = cells.contents().bindMemory(to: SIMD4<Float>.self, capacity: 2 * count)
    let geo = (0..<count).map { out[2 * $0] }
    #expect(geo.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite && $0.w.isFinite })
    #expect(geo[0].z == 0, "The corner is outside the lens")
    let centre = geo[(cols / 2) * cols + cols / 2]
    #expect(centre.z > 0.05 && centre.x > 0)
    #expect(geo.map(\.z).max()! > 0.5, "Both voices light some dots brightly")
  }
}
