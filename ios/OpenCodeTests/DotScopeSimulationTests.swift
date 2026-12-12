import Foundation
import MetalKit
import SwiftUI
import Testing
@testable import OpenCode

struct DotScopeSimulationTests {
  @Test @MainActor func coveredScopeDrawMeasurement() async throws {
    let renderer = try #require(DotScopeRenderer.make())
    let counter = ScopeDrawCounter(renderer)
    let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    let controller = UIViewController()
    window.rootViewController = controller
    let ancestor = UIView(frame: CGRect(x: 0, y: 100, width: 390, height: 56))
    let scope = MTKView.makeDotScope(device: renderer.device, delegate: counter)
    scope.frame = ancestor.bounds
    ancestor.addSubview(scope)
    controller.view.addSubview(ancestor)
    window.isHidden = false
    defer { scope.isPaused = true; scope.delegate = nil; window.isHidden = true; window.rootViewController = nil }
    try await Task.sleep(for: .seconds(1))
    let visible = counter.draws
    ancestor.isHidden = true
    #expect(scope.isPaused)
    counter.draws = 0
    try await Task.sleep(for: .seconds(1))
    let covered = counter.draws
    counter.draws = 0
    try await Task.sleep(for: .seconds(1))
    let settled = counter.draws
    print("PERF_SCOPE visible=\(visible) covered=\(covered) settled=\(settled) paused=\(scope.isPaused)")
    #expect(visible > 0)
    #expect(covered == 0)
    #expect(settled == 0)
    ancestor.isHidden = false
    #expect(!scope.isPaused)
    counter.draws = 0
    try await Task.sleep(for: .milliseconds(250))
    #expect(counter.draws > 0)
    scope.removeFromSuperview()
    #expect(scope.isPaused)
  }

  /// At the ear the proximity sensor turns the screen off: the call's orb
  /// draws nothing until it clears, then picks up again.
  @Test @MainActor func scopeDrawsNothingWhileProximityBlanksTheScreen() async throws {
    let renderer = try #require(DotScopeRenderer.make())
    let counter = ScopeDrawCounter(renderer)
    let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    let controller = UIViewController()
    window.rootViewController = controller
    let scope = MTKView.makeDotScope(device: renderer.device, delegate: counter)
    var blanked = false
    scope.isScreenBlanked = { blanked }
    scope.frame = CGRect(x: 0, y: 100, width: 390, height: 56)
    controller.view.addSubview(scope)
    window.isHidden = false
    defer { scope.isPaused = true; scope.delegate = nil; window.isHidden = true; window.rootViewController = nil }
    scope.setRendering(isStill: false, isPaused: false, redraw: false)
    try await Task.sleep(for: .milliseconds(300))
    #expect(counter.draws > 0)

    blanked = true
    NotificationCenter.default.post(name: UIDevice.proximityStateDidChangeNotification, object: UIDevice.current)
    #expect(scope.isPaused)
    counter.draws = 0
    try await Task.sleep(for: .milliseconds(500))
    #expect(counter.draws == 0, "No frames while the screen is off")

    blanked = false
    NotificationCenter.default.post(name: UIDevice.proximityStateDidChangeNotification, object: UIDevice.current)
    #expect(!scope.isPaused)
    try await Task.sleep(for: .milliseconds(250))
    #expect(counter.draws > 0)
  }

  @Test @MainActor func coveredScopeEnvironmentPausesMetalDisplayLink() async throws {
    let counter = ScopeDrawCounter(try #require(DotScopeRenderer.make()))
    func content(covered: Bool, still: Bool = false) -> AnyView {
      AnyView(DotScopeMetalView(
        state: 0, isStill: still, isPaused: false, isDark: true,
        makeRenderer: { counter }, configure: { _ in true }
      ).frame(width: 390, height: 56).environment(\.dotScopeCovered, covered))
    }
    func findScope(_ view: UIView) -> DotScopeMTKView? {
      if let scope = view as? DotScopeMTKView { return scope }
      return view.subviews.lazy.compactMap(findScope).first
    }
    let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    let host = UIHostingController(rootView: content(covered: false))
    window.rootViewController = host
    window.isHidden = false
    defer { window.isHidden = true; window.rootViewController = nil }
    try await Task.sleep(for: .milliseconds(250))
    let scope = try #require(findScope(host.view))
    #expect(!scope.isPaused)
    host.rootView = content(covered: true)
    try await Task.sleep(for: .milliseconds(250))
    #expect(scope.isPaused)
    let coveredDraws = counter.draws
    try await Task.sleep(for: .milliseconds(250))
    #expect(counter.draws == coveredDraws)
    host.rootView = content(covered: false)
    try await Task.sleep(for: .milliseconds(250))
    #expect(!scope.isPaused)
    #expect(counter.draws > coveredDraws)
    host.rootView = content(covered: false, still: true)
    try await Task.sleep(for: .milliseconds(250))
    #expect(scope.isPaused)
  }
  @Test(arguments: [false, true]) @MainActor
  func browserAndCatchUpPauseScopesAndUnhideRedraws(still: Bool) async throws {
    let counter = ScopeDrawCounter(try #require(DotScopeRenderer.make()))
    let content = DotScopeMetalView(
      state: 0, isStill: still, isPaused: false, isDark: true,
      makeRenderer: { counter }, configure: { _ in true }
    ).frame(width: 390, height: 56)
    let controller = SessionDrawerViewController(
      content: content, drawer: Color.black, chrome: Color.gray,
      preview: { _ in Color.clear }, width: 330, reducedMotion: true, isPresented: false
    )
    let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    window.rootViewController = controller
    window.isHidden = false
    defer {
      controller.updateCatchUp(nil, animated: false)
      window.isHidden = true
      window.rootViewController = nil
    }
    controller.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(300))
    func findScope(_ view: UIView) -> DotScopeMTKView? {
      if let scope = view as? DotScopeMTKView { return scope }
      return view.subviews.lazy.compactMap(findScope).first
    }
    let scope = try #require(findScope(controller.view))
    #expect(counter.draws > 0)
    // The same page container and browser ID path HomeView uses. No manual
    // setRendering call or coverage environment injection hides the root.
    // The push lands (and hides the root) when its 250 ms Reduce Motion fade
    // completes, which a slower simulator runs late (about 480 ms on an M2 Max
    // with iOS 26.5): wait for the landing.
    controller.pageStack.update([SessionStackPage(id: BrowserPage.stackID(UUID()), view: AnyView(Color.white))])
    #expect(await eventually { !scope.isEffectivelyVisible })
    #expect(scope.isPaused)
    let beforeBrowser = counter.draws
    try await Task.sleep(for: .milliseconds(250))
    #expect(counter.draws == beforeBrowser)
    controller.pageStack.update([])
    #expect(await eventually { scope.isEffectivelyVisible })
    #expect(scope.isPaused == still)
    #expect(await eventually { counter.draws > beforeBrowser }, "Reduce Motion must redraw after the ancestor unhides")

    // Catch Up's empty stage hides the live root card with alpha, not isHidden.
    controller.updateCatchUp(.init(queue: [], undoDirection: nil, onDismiss: { _ in }, onUndo: {}, onExit: {}), animated: false)
    #expect(!scope.isEffectivelyVisible)
    #expect(scope.isPaused)
    let beforeCatchUp = counter.draws
    try await Task.sleep(for: .milliseconds(250))
    #expect(counter.draws == beforeCatchUp)
    controller.updateCatchUp(nil, animated: false)
    try await Task.sleep(for: .milliseconds(300))
    #expect(scope.isEffectivelyVisible)
    #expect(scope.isPaused == still)
    #expect(counter.draws > beforeCatchUp)
  }

  private let grid = DotScopeGrid(pixelWidth: 1248, pixelHeight: 168, scale: 3)

  /// The renderer lights the grid on the GPU from the simulation's beam
  /// samples: the picture must match the CPU's, frame for frame.
  @Test @MainActor func gpuLightsTheGridLikeTheCPU() throws {
    let shared = try #require(DotScopeMetalShared.make(fragment: "dotScopeFragment"))
    let compute = try #require(DotScopeMetalShared.makeCompute(kernel: "dotScopeBeam"))
    let field = DotScopeBeamField(shared, pipeline: compute.pipeline)
    #expect(field.prepare(grid) == grid)
    var cpu = DotScopeSimulation(), gpu = DotScopeSimulation.lightingOnGPU()
    var reference = [SIMD4<Float>](repeating: .zero, count: grid.count)
    var worst: Float = 0, total: Float = 0, beams = 0, lit: Float = 0, outliers = 0
    for n in 0..<120 {
      let syllable = Float(abs(sin(Double(n) / 60 * .pi * 4.4)))
      let you = n < 80 ? 0.3 + 0.6 * syllable : 0, agent: Float = n > 40 ? 0.5 * syllable : 0
      // Uneven frames, as a busy main thread gives.
      let frame = n % 7 == 3 ? 3.0 / 60 : 1.0 / 60
      cpu.advance(by: frame, you: you, agent: agent, connected: true)
      gpu.advance(by: frame, you: you, agent: agent, connected: true)
      reference.withUnsafeMutableBufferPointer { cpu.render(grid: grid, into: $0) }
      let batch = gpu.takeBeams(grid: grid)
      beams += batch.count
      let commands = try #require(field.encode(batch, grid: grid))
      commands.commit()
      commands.waitUntilCompleted()
      let drawn = try #require(field.lit).contents().assumingMemoryBound(to: SIMD4<Float>.self)
      for index in 0..<grid.count {
        let a = drawn[index], b = reference[index]
        let difference = max(abs(a.x - b.x), abs(a.y - b.y), abs(a.z - b.z), abs(a.w - b.w))
        worst = max(worst, difference)
        total += difference
        if difference > 0.01 { outliers += 1 }
        lit += b.x + b.y
      }
    }
    let compared = 120 * grid.count, mean = total / Float(compared)
    print("PERF_DOTSCOPE_GPU frames=120 beams=\(beams) dots=\(grid.count) mean=\(mean) worst=\(worst) outliers=\(outliers)/\(compared)")
    #expect(beams > 120 * 2, "Sampled at 120 Hz, primed once")
    #expect(lit > 1000, "Something lit to compare")
    // The GPU's fused multiply-adds can flip a dot's nearest trace sample on
    // a near tie, lighting it from its neighbour for a while: rare and small.
    #expect(mean < 1e-4, "\(mean)")
    #expect(outliers * 1_000 < compared, "\(outliers) of \(compared) dot-frames off by over 0.01")
    #expect(worst < 0.35, "\(worst)")
  }

  @Test @MainActor func quietScopesHalveTheirRateAndCoveringSheetsPauseThem() async throws {
    let renderer = try #require(DotScopeRenderer.make())
    let counter = ScopeDrawCounter(renderer)
    let scope = MTKView.makeDotScope(device: renderer.device, fps: 60, delegate: counter)
    #expect(scope.preferredFramesPerSecond == 60)
    scope.isQuiet = true
    #expect(scope.preferredFramesPerSecond == 30)
    scope.isQuiet = false
    #expect(scope.preferredFramesPerSecond == 60)
    #expect(!DotScopeRenderer.isQuiet(lastHeard: 10, now: 11))
    #expect(DotScopeRenderer.isQuiet(lastHeard: 10, now: 10 + DotScopeRenderer.quietAfter + 0.01))

    let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
    let controller = UIViewController()
    window.rootViewController = controller
    scope.frame = CGRect(x: 0, y: 800, width: 390, height: 56)
    controller.view.addSubview(scope)
    window.isHidden = false
    defer { scope.isPaused = true; scope.delegate = nil; window.isHidden = true; window.rootViewController = nil }
    #expect(await eventually(wallClock: true) { counter.draws > 0 })
    #expect(!scope.isCoveredBySheet)
    let sheet = UIViewController()
    sheet.view.backgroundColor = .white
    sheet.sheetPresentationController?.detents = [.large()]
    controller.present(sheet, animated: false)
    #expect(await eventually(wallClock: true) { scope.isUnderSheet })
    #expect(scope.preferredFramesPerSecond == DotScopeMTKView.sheetCheckRate)
    let covered = counter.draws
    try await Task.sleep(for: .milliseconds(300))
    #expect(counter.draws == covered, "No frame work under the sheet")
    sheet.dismiss(animated: false)
    #expect(await eventually(wallClock: true) { counter.draws > covered })
    #expect(!scope.isUnderSheet)
    #expect(scope.preferredFramesPerSecond == 60)
  }

  private func field(_ simulation: inout DotScopeSimulation) -> [SIMD2<Float>] {
    var field = [SIMD4<Float>](repeating: .zero, count: grid.count)
    field.withUnsafeMutableBufferPointer { simulation.render(grid: grid, into: $0) }
    return field.map { SIMD2($0.x, $0.y) }
  }

  /// Summed light per voice over the left and right thirds of the bar.
  private func light(_ field: [SIMD2<Float>]) -> (left: SIMD2<Float>, right: SIMD2<Float>) {
    var left = SIMD2<Float>.zero, right = SIMD2<Float>.zero
    for j in 0..<grid.rows {
      for i in 0..<grid.columns {
        let value = field[j * grid.columns + i]
        if i < grid.columns / 3 { left += value } else if i >= grid.columns * 2 / 3 { right += value }
      }
    }
    return (left, right)
  }

  /// Rows away from the centre line that the brightest dot of each column sits, at most.
  private func swing(_ field: [SIMD2<Float>]) -> Float {
    let mid = Float(grid.rows - 1) / 2
    var widest: Float = 0
    for i in 0..<grid.columns {
      for k in 0..<2 {
        var best: Float = -1, row = 0
        for j in 0..<grid.rows where field[j * grid.columns + i][k] > best {
          best = field[j * grid.columns + i][k]
          row = j
        }
        widest = max(widest, abs(Float(row) - mid))
      }
    }
    return widest
  }

  @Test func gridMatchesThePrototypeAtBarSize() {
    #expect(grid.pitch == 11)
    #expect(grid.columns == 113)
    #expect(grid.rows == 13, "Odd, so a flat line sits on the centre row")
    #expect(grid.width == 416)
  }

  @Test func sameInputsGiveTheSamePicture() {
    var a = DotScopeSimulation(), b = DotScopeSimulation()
    // Different frame pacing, same total time.
    for _ in 0..<120 { a.advance(by: 1.0 / 60, you: 0.6, agent: 0.2, connected: true) }
    for _ in 0..<240 { b.advance(by: 1.0 / 120, you: 0.6, agent: 0.2, connected: true) }
    #expect(field(&a) == field(&b))
  }

  @Test func quietCallIsTwoNearFlatLines() {
    var simulation = DotScopeSimulation()
    for _ in 0..<240 { simulation.advance(by: 1.0 / 60, you: 0, agent: 0, connected: true) }
    #expect(swing(field(&simulation)) <= 1.5)
    var still = DotScopeSimulation.still(connected: true)
    #expect(swing(field(&still)) <= 1.5)
  }

  @Test func eachVoiceIsStrongestOnItsOwnSide() {
    var you = DotScopeSimulation()
    for n in 0..<90 {
      let syllable = Float(abs(sin(Double(n) / 60 * .pi * 4.4)))
      you.advance(by: 1.0 / 60, you: 0.3 + 0.6 * syllable, agent: 0, connected: true)
    }
    let field = field(&you)
    let lit = light(field)
    #expect(lit.left.x > lit.right.x * 1.5)
    #expect(swing(field) >= 3)
  }

  @Test func phosphorLeavesFadingTrails() {
    var simulation = DotScopeSimulation()
    _ = field(&simulation)
    for n in 0..<60 {
      let syllable = Float(abs(sin(Double(n) / 60 * .pi * 4.4)))
      simulation.advance(by: 1.0 / 60, you: 0.3 + 0.6 * syllable, agent: 0, connected: true)
    }
    var rendered = [SIMD4<Float>](repeating: .zero, count: grid.count)
    rendered.withUnsafeMutableBufferPointer { simulation.render(grid: grid, into: $0) }
    // Some dots are lit only by afterglow: bright, but not fresh.
    #expect(rendered.contains { $0.x > 0.3 && $0.z < 0.5 })
    #expect(rendered.contains { $0.x > 0.3 && $0.z > 0.95 })
  }

  @Test func glowSwellsWithItsVoiceAndSettles() {
    var simulation = DotScopeSimulation()
    for _ in 0..<60 { simulation.advance(by: 1.0 / 60, you: 0.8, agent: 0, connected: true) }
    #expect(simulation.glow.x > 0.4)
    #expect(simulation.glow.y < 0.05)
    for _ in 0..<360 { simulation.advance(by: 1.0 / 60, you: 0, agent: 0, connected: true) }
    #expect(simulation.glow.x < 0.1)
  }

  @Test func soundSchedulerPingsOnceAfterALateWake() {
    var scheduler = DotScopeSimulation.SoundScheduler()
    scheduler.setStage(.connecting)
    scheduler.advance(by: 0.6)
    #expect(scheduler.poll() == [.sweepRight])
    // Waking 2.2 s late crosses four passes (2–5); only the latest one pings.
    scheduler.advance(by: 2.2)
    #expect(scheduler.poll() == [.sweepRight])
  }

  @Test func soundSchedulerJoiningLateSkipsTheTurnaroundsItMissed() throws {
    // The engine came up 0.6 s after the tap: the beam already turned at Mute (0.57 s).
    var scheduler = DotScopeSimulation.SoundScheduler()
    scheduler.setStage(.connecting, elapsed: 0.6)
    #expect(scheduler.poll().isEmpty)
    let ring = try #require(scheduler.nextRing)
    #expect(ring.pass == 2 && ring.cue == .sweepLeft)
    #expect(abs((scheduler.nextRingDelay ?? 0) - (DotScopeSimulation.SoundScheduler.pingTime(2) - 0.6)) < 1e-9)
    scheduler.advance(by: 0.5)
    #expect(scheduler.poll().isEmpty)
    scheduler.advance(by: 0.04)
    #expect(scheduler.poll() == [.sweepLeft], "The first ping is the next turnaround the beam reaches")
  }

  @Test func soundSchedulerEmitsPingPerPassAndStaysSilentOnReconnect() {
    // Opening directly onto a call in progress stays silent.
    var liveStart = DotScopeSimulation.SoundScheduler()
    liveStart.setStage(.live)
    liveStart.advance(by: 1.0)
    #expect(liveStart.poll().isEmpty)

    // Pre-connect failure / hang-up before connecting plays no .ended glide.
    var preConnectEnd = DotScopeSimulation.SoundScheduler()
    preConnectEnd.setStage(.connecting)
    preConnectEnd.advance(by: 0.6)
    #expect(preConnectEnd.poll() == [.sweepRight])
    preConnectEnd.setStage(.ending)
    #expect(preConnectEnd.poll().isEmpty, "A call that never connected must not play .ended")

    // Connecting schedules alternating sweepRight / sweepLeft pings at each
    // turnaround, every 0.55 s pass; the launch out of the call button has none.
    var callScheduler = DotScopeSimulation.SoundScheduler()
    callScheduler.setStage(.connecting)
    callScheduler.advance(by: 0.01)
    #expect(callScheduler.poll().isEmpty)
    callScheduler.advance(by: 0.02) // elapsed = 0.03 s (pass 0: launching from the call button)
    #expect(callScheduler.poll().isEmpty)
    callScheduler.advance(by: 0.50) // elapsed = 0.53 s
    #expect(callScheduler.poll().isEmpty)
    callScheduler.advance(by: 0.06) // elapsed = 0.59 s (pass 1: Mute → End at 0.57 s)
    #expect(callScheduler.poll() == [.sweepRight])
    callScheduler.advance(by: 0.55) // elapsed = 1.14 s (pass 2: End → Mute at 1.12 s)
    #expect(callScheduler.poll() == [.sweepLeft])
    callScheduler.advance(by: 0.55) // elapsed = 1.69 s (pass 3: Mute → End at 1.67 s)
    #expect(callScheduler.poll() == [.sweepRight])
    callScheduler.advance(by: 0.55) // elapsed = 2.24 s (pass 4: End → Mute at 2.22 s)
    #expect(callScheduler.poll() == [.sweepLeft])

    // First connect emits .connected once, and nothing while live.
    callScheduler.setStage(.live)
    #expect(callScheduler.poll() == [.connected])
    callScheduler.advance(by: 2.0)
    #expect(callScheduler.poll().isEmpty)

    // Mid-call reconnect (live → connecting → live) is completely silent.
    callScheduler.setStage(.connecting)
    callScheduler.advance(by: 2.5)
    #expect(callScheduler.poll().isEmpty, "Mid-call reconnect must not ping")
    callScheduler.setStage(.live)
    #expect(callScheduler.poll().isEmpty, "Mid-call reconnect must not play the connect chord")

    // Hanging up a connected call plays .ended.
    callScheduler.setStage(.ending)
    #expect(callScheduler.poll() == [.ended])
  }

  @Test func hapticCueMappingMatchesScannerPingsAndControls() {
    #expect(VoiceCallHaptic.forCue(.sweepRight) == .sweepPass)
    #expect(VoiceCallHaptic.forCue(.sweepLeft) == .sweepPass)
    #expect(VoiceCallHaptic.forCue(.connected) == .connected)
    #expect(VoiceCallHaptic.forCue(.ended) == .ended)
    #expect(VoiceCallHaptic.forMute(isMuted: true) == .muted)
    #expect(VoiceCallHaptic.forMute(isMuted: false) == .unmuted)
  }

  @Test func providedBandsReplaceTheStandIn() {
    var lows = DotScopeSimulation(), highs = DotScopeSimulation()
    let low = (0..<16).map { $0 < 4 ? Float(0.9) : 0.1 }, high = (0..<16).map { $0 >= 12 ? Float(0.9) : 0.1 }
    for _ in 0..<60 {
      lows.advance(by: 1.0 / 60, you: 0.7, agent: 0, youBands: low, connected: true)
      highs.advance(by: 1.0 / 60, you: 0.7, agent: 0, youBands: high, connected: true)
    }
    #expect(lows.you.bands[0] > 0.8)
    #expect(field(&lows) != field(&highs))
  }

  @Test func connectingPassPingsLineUpWithBeamTurnarounds() {
    var scheduler = DotScopeSimulation.SoundScheduler()
    scheduler.setStage(.connecting)

    let leftEdge = DotScopeSimulation.Scan.edgeInset
    let rightEdge = grid.width - DotScopeSimulation.Scan.edgeInset
    // The beam starts on the call button, at End's end of the bar, and heads for Mute.
    #expect(abs(front(elapsed: 0) - (grid.width - DotScopeSimulation.Scan.launchInset)) < 0.5)
    var emitted: [(cue: DotScopeSimulation.Cue, front: Float, time: Double)] = []
    var midPassHeads: [Float] = []

    let steps = Int((2.3 / DotScopeSimulation.stepDuration).rounded())
    for step in 1...steps {
      scheduler.advance(by: DotScopeSimulation.stepDuration)
      let elapsed = Float(Double(step) * DotScopeSimulation.stepDuration)
      let beam = DotScopeSimulation.Scan.connectingBeam(elapsed: elapsed)
      for cue in scheduler.poll() {
        emitted.append((cue, front(elapsed: elapsed), Double(step) * DotScopeSimulation.stepDuration))
      }
      let pass = elapsed / DotScopeSimulation.Scan.sweepPass
      let along = pass - floor(pass)
      if abs(along - 0.5) < 0.01 {
        midPassHeads.append(beam.head)
      }
    }

    #expect(emitted.map(\.cue) == [.sweepRight, .sweepLeft, .sweepRight, .sweepLeft])
    for event in emitted {
      switch event.cue {
      case .sweepRight:
        #expect(abs(event.front - leftEdge) <= 2.5, "sweepRight at \(event.time)s should fire at left turnaround (\(leftEdge)), got \(event.front)")
      case .sweepLeft:
        #expect(abs(event.front - rightEdge) <= 2.5, "sweepLeft at \(event.time)s should fire at right turnaround (\(rightEdge)), got \(event.front)")
      default:
        Issue.record("Unexpected cue \(event.cue)")
      }
    }
    #expect(midPassHeads.allSatisfy { $0 > 3.4 }, "Each pass should swell in brightness through the middle")
  }

  /// Where the connecting beam's front is `elapsed` seconds into the call, in
  /// points: what the call's cue and haptic timings are placed against.
  private func front(elapsed: Float) -> Float {
    let beam = DotScopeSimulation.Scan.connectingBeam(elapsed: elapsed)
    return DotScopeSimulation.Scan.beamX(progress: beam.progress, width: grid.width) + beam.overshoot
  }

  @Test(arguments: [0.0, 1.0 / 60, 2.0 / 60])
  func theBeamLeavesTheCallButtonFromTheFirstFrame(delay: Double) {
    let frame = 1.0 / 60
    let fronts = (0..<7).map { n in front(elapsed: Float(delay + Double(n) * frame)) }
    let button = grid.width - DotScopeSimulation.Scan.launchInset
    #expect(fronts[0] <= button + 0.01 && fronts[0] > button - 35, "It starts at the call button: \(fronts)")
    for (a, b) in zip(fronts, fronts.dropFirst()) {
      #expect(a - b > 5, "Moving toward Mute every frame, with no hold: \(fronts)")
      #expect(a - b < 20, "Smoothly, with no jump: \(fronts)")
    }
    // Out from under the button and into the scope's window within a few frames.
    let window = grid.width - DotScopeSimulation.windowInset - DotScopeSimulation.windowFade / 2
    #expect(fronts[5] < window, "\(fronts)")
  }
}

@MainActor private final class ScopeDrawCounter: NSObject, MTKViewDelegate, DotScopeMetalRenderer {
  let renderer: DotScopeRenderer
  var draws = 0
  init(_ renderer: DotScopeRenderer) { self.renderer = renderer }
  var device: MTLDevice { renderer.device }
  var isDark: Bool {
    get { renderer.isDark }
    set { renderer.isDark = newValue }
  }
  var isStill: Bool {
    get { renderer.isStill }
    set { renderer.isStill = newValue }
  }
  func resetClock() { renderer.resetClock() }
  func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
    renderer.mtkView(view, drawableSizeWillChange: size)
  }
  func draw(in view: MTKView) {
    draws += 1
    renderer.draw(in: view)
  }
}
