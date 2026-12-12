import MetalKit
import SwiftUI

extension EnvironmentValues {
  @Entry var dotScopeCovered = false
}

/// The dictation bar's visual: an LED dot-matrix oscilloscope where your voice
/// (warm pearl) and the agent's (cool pearl) are two braided traces leaving
/// phosphor trails over a soft glow behind each button. In dictation mode both
/// traces render in your warm pearl and follow `dictationLevels`.
/// Under Reduce Motion it is the quiet state, still; in the background it stops drawing.
struct DotScopeView: View {
  enum Mode: Equatable {
    case dictation(leadingInset: Float, trailingInset: Float)
    /// Settings → Voice: a simulated conversation, you then the agent, while
    /// `active`; at rest otherwise. No microphone or call involved.
    case preview(active: Bool)
  }

  var mode: Mode

  init(mode: Mode) {
    self.mode = mode
  }

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dictationLevels) private var dictationLevels

  var body: some View {
    DotScopeMetalView(
      state: mode,
      isStill: reduceMotion,
      isPaused: scenePhase != .active,
      isDark: colorScheme == .dark,
      makeRenderer: DotScopeRenderer.make
    ) { [dictationLevels] renderer in
      renderer.mode = mode
      renderer.dictationLevels = dictationLevels
      return true
    }
  }
}

protocol DotScopeMetalRenderer: AnyObject {
  var device: MTLDevice { get }
  var isDark: Bool { get set }
  var isStill: Bool { get set }
  /// Nothing on screen moves faster than a slow breath: half the frame rate
  /// draws the same picture.
  var isQuiet: Bool { get }
  /// The last frame is what every later one would draw until the state
  /// changes: the display link stops, and a state change draws on demand.
  var isSettled: Bool { get }
  func resetClock()
}

extension DotScopeMetalRenderer {
  var isQuiet: Bool { false }
  var isSettled: Bool { false }
  func resetClock() {}
}

struct DotScopeMetalView<Renderer: DotScopeMetalRenderer & MTKViewDelegate, State: Equatable>: UIViewRepresentable {
  @Environment(\.dotScopeCovered) private var isCovered
  var state: State
  var fps: Int = 60
  var isStill: Bool
  var isPaused: Bool
  var isDark: Bool
  var makeRenderer: () -> Renderer?
  var configure: (Renderer) -> Bool

  /// Each mounted surface owns its configuration. Apply it at draw time, so a
  /// UIKit visibility wake that does not cause a SwiftUI update still draws
  /// the surface that is showing.
  final class Coordinator: NSObject, MTKViewDelegate {
    let renderer: Renderer?
    var configure: (Renderer) -> Bool = { _ in true }
    var isDark = true
    var isStill = false

    init(renderer: Renderer?) { self.renderer = renderer }

    func prepare() -> Bool {
      guard let renderer else { return false }
      renderer.isDark = isDark
      renderer.isStill = isStill
      return configure(renderer)
    }

    func draw(in view: MTKView) {
      guard let scope = view as? DotScopeMTKView, scope.canDraw else { return }
      _ = prepare()
      renderer?.draw(in: view)
      scope.isQuiet = renderer?.isQuiet ?? false
      scope.isSettled = renderer?.isSettled ?? false
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
      if view.isPaused { view.setNeedsDisplay() }
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator(renderer: makeRenderer()) }

  func makeUIView(context: Context) -> DotScopeMTKView {
    let view = MTKView.makeDotScope(device: context.coordinator.renderer?.device, fps: fps, delegate: context.coordinator)
    updateUIView(view, context: context)
    return view
  }

  func updateUIView(_ view: DotScopeMTKView, context: Context) {
    let coordinator = context.coordinator
    guard let renderer = coordinator.renderer else { return }
    coordinator.configure = configure
    coordinator.isDark = isDark
    coordinator.isStill = isStill
    let needsStillRedraw = !isPaused && !isCovered && view.isEffectivelyVisible ? coordinator.prepare() : true
    // Still: draw only when something changes. No GPU work in the background.
    view.resetClock = { [weak renderer] in renderer?.resetClock() }
    view.setRendering(isStill: isStill, isPaused: isPaused || isCovered, redraw: needsStillRedraw)
  }

  static func dismantleUIView(_ view: DotScopeMTKView, coordinator: Coordinator) {
    view.setRendering(isStill: false, isPaused: true, redraw: false)
    view.delegate = nil
  }
}

/// Effective mounting and explicit coverage both own the Metal display link.
/// A covered scope keeps its renderer/simulation, but performs no frame work.
final class DotScopeMTKView: MTKView {
  #if DEBUG
  var labDraws = 0
  private var labTimer: Timer?
  #endif
  private var still = false
  private var covered = false
  private var visibilityObservations: [NSKeyValueObservation] = []
  private var wasVisible = false
  /// Still or not drawn: `makeDotScope` starts it paused.
  private var wasHalted = true
  private var visibilityRefreshScheduled = false
  var resetClock: () -> Void = {}
  /// The proximity sensor is covered with monitoring on (Raise to Talk at
  /// the ear): the screen is off, so nothing is drawn until it clears.
  var isScreenBlanked: () -> Bool = {
    let device = UIDevice.current
    return device.isProximityMonitoringEnabled && device.proximityState
  }
  /// The rate it was made for; quiet halves it, a covering sheet drops it to
  /// `sheetCheckRate`.
  var fullRate = 60 {
    didSet { applyRate() }
  }
  var isQuiet = false {
    didSet { if isQuiet != oldValue { applyRate() } }
  }
  /// The renderer's last frame holds (`DotScopeMetalRenderer.isSettled`):
  /// drawn on demand, like a still scope, until a frame moves again.
  var isSettled = false {
    didSet { if isSettled != oldValue { updatePause(redraw: false) } }
  }
  private(set) var isUnderSheet = false
  /// While a sheet covers it, frames only look whether it still does.
  static let sheetCheckRate = 10

  override init(frame: CGRect, device: MTLDevice?) {
    super.init(frame: frame, device: device)
    registerForTraitChanges([ScreenCoveredTrait.self]) { (view: Self, _) in view.updatePause(redraw: true) }
  }

  @available(*, unavailable) required init(coder: NSCoder) { fatalError() }

  private func applyRate() {
    let rate = isUnderSheet ? Self.sheetCheckRate : isQuiet ? max(1, fullRate / 2) : fullRate
    if preferredFramesPerSecond != rate { preferredFramesPerSecond = rate }
  }

  /// A sheet (or full-screen presentation) above the view's own controller
  /// that covers all of it. Its own sheet doesn't count, nor one on its way
  /// in or out, nor one that leaves any of it showing.
  var isCoveredBySheet: Bool {
    guard let window else { return false }
    var responder: UIResponder? = next
    while let current = responder, !(current is UIViewController) { responder = current.next }
    var controller = responder as? UIViewController
    var rect: CGRect?
    while let current = controller {
      if let presented = current.presentedViewController, !presented.isBeingPresented, !presented.isBeingDismissed,
         presented.presentationController is UISheetPresentationController || presented.modalPresentationStyle == .fullScreen,
         let cover = presented.presentationController?.presentedView ?? presented.viewIfLoaded,
         cover.window === window, !cover.isHidden, cover.alpha >= 1 {
        let drawn = rect ?? convert(bounds, to: nil)
        rect = drawn
        if cover.convert(cover.bounds, to: nil).contains(drawn) { return true }
      }
      controller = current.parent
    }
    return false
  }

  var canDraw: Bool { !covered && isEffectivelyVisible }

  /// In a window, under no hidden or transparent ancestor, and not beneath
  /// Settings (`ScreenCoveredTrait`), which covers Home without UIKit hiding it.
  var isEffectivelyVisible: Bool {
    guard window != nil, !traitCollection.isScreenCovered, !isScreenBlanked() else { return false }
    var ancestor: UIView? = self
    while let view = ancestor {
      if view.layer.isHidden || view.layer.opacity == 0 { return false }
      ancestor = view.superview
    }
    return true
  }

  func setRendering(isStill: Bool, isPaused: Bool, redraw: Bool) {
    still = isStill
    covered = isPaused
    updatePause(redraw: redraw)
    scheduleVisibilityRefresh()
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    observeVisibility()
    let proximity = UIDevice.proximityStateDidChangeNotification
    NotificationCenter.default.removeObserver(self, name: proximity, object: nil)
    if window != nil {
      NotificationCenter.default.addObserver(self, selector: #selector(proximityChanged), name: proximity, object: nil)
    }
    updatePause(redraw: true)
    #if DEBUG
    labTimer?.invalidate()
    labTimer = nil
    if window != nil, ProcessInfo.processInfo.environment["OPENCODE_LAB_SCOPE_TRACE"] == "1" {
      let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          let rect = self.convert(self.bounds, to: nil)
          let levels = VoiceAudioLevels.shared.snapshot()
          LabMarks.post(event: "scope_state", ["frames": [[
            "scope": ObjectIdentifier(self).hashValue, "draws": self.labDraws,
            "paused": self.isPaused, "demand": self.enableSetNeedsDisplay,
            "covered": self.covered, "still": self.still, "visible": self.isEffectivelyVisible,
            "x": rect.minX, "y": rect.minY, "width": rect.width,
            "user": levels.user, "agent": levels.assistant
          ]]])
        }
      }
      labTimer = timer
      RunLoop.main.add(timer, forMode: .common)
    }
    #endif
  }

  @objc private func proximityChanged() {
    updatePause(redraw: true)
  }

  override func didMoveToSuperview() {
    super.didMoveToSuperview()
    observeVisibility()
    updatePause(redraw: true)
  }

  private func observeVisibility() {
    visibilityObservations.removeAll()
    guard window != nil else { return }
    // UIKit's page stack hides hosting ancestors without updating SwiftUI.
    // Observe the backing layers so browser pushes and Catch Up also stop the
    // display link, and an unhide wakes even a Reduce Motion still frame.
    var ancestor: UIView? = self
    while let view = ancestor {
      visibilityObservations.append(view.layer.observe(\.isHidden) { [weak self] _, _ in
        MainActor.assumeIsolated {
          self?.updatePause(redraw: true)
          self?.scheduleVisibilityRefresh()
        }
      })
      visibilityObservations.append(view.layer.observe(\.opacity) { [weak self] _, _ in
        MainActor.assumeIsolated {
          self?.updatePause(redraw: true)
          self?.scheduleVisibilityRefresh()
        }
      })
      ancestor = view.superview
    }
  }

  /// SwiftUI can update the representable before it restores the surrounding
  /// opacity layers. Their final visibility (or ancestor chain) is not always
  /// observable through KVO in that transaction. Reconcile once after the view
  /// update, without keeping a display link running while covered.
  private func scheduleVisibilityRefresh() {
    guard !covered, isPaused, !visibilityRefreshScheduled else { return }
    visibilityRefreshScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.visibilityRefreshScheduled = false
      self.observeVisibility()
      self.updatePause(redraw: true)
    }
  }

  private func updatePause(redraw: Bool) {
    let visible = !covered && isEffectivelyVisible
    let becameVisible = visible && !wasVisible
    wasVisible = visible
    let halted = still || !visible
    // A settled scope wakes from its on-demand frame, which already set the
    // clock: only stopping and starting for real resets it.
    if halted != wasHalted || (isSettled && !isPaused) { resetClock() }
    wasHalted = halted
    let paused = halted || isSettled
    enableSetNeedsDisplay = paused
    isPaused = paused
    if paused, visible, redraw || becameVisible { setNeedsDisplay() }
  }

  override func draw() {
    guard canDraw else { return }
    let underSheet = isCoveredBySheet
    if underSheet != isUnderSheet {
      isUnderSheet = underSheet
      applyRate()
      if !underSheet { resetClock() }
    }
    guard !underSheet else { return }
    #if DEBUG
    labDraws += 1
    #endif
    super.draw()
  }
}

/// Shared Metal setup and triple-buffered field ring for the dot-matrix scopes.
nonisolated struct DotScopeMetalShared: @unchecked Sendable {
  let device: MTLDevice
  let queue: MTLCommandQueue
  let pipeline: MTLRenderPipelineState

  /// Shared device, command queue, and default shader library across all Metal scopes and glyphs.
  private static let context: (device: MTLDevice, queue: MTLCommandQueue, library: MTLLibrary)? = {
    guard let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue(),
          let library = device.makeDefaultLibrary() else { return nil }
    return (device, queue, library)
  }()

  static func make(fragment: String) -> Self? {
    guard let context else { return nil }
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = context.library.makeFunction(name: "dotScopeVertex")
    descriptor.fragmentFunction = context.library.makeFunction(name: fragment)
    descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
    guard let pipeline = try? context.device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
    return Self(device: context.device, queue: context.queue, pipeline: pipeline)
  }

  /// A compute kernel from the shared library, on the shared device.
  static func makeCompute(kernel: String) -> (device: MTLDevice, pipeline: MTLComputePipelineState)? {
    guard let context, let function = context.library.makeFunction(name: kernel),
          let pipeline = try? context.device.makeComputePipelineState(function: function) else { return nil }
    return (context.device, pipeline)
  }

  @MainActor
  func encodeTriangle<Uniforms>(
    in view: MTKView,
    commands: any MTLCommandBuffer,
    uniforms: Uniforms,
    buffer: (any MTLBuffer)? = nil
  ) {
    guard let pass = view.currentRenderPassDescriptor,
          let drawable = view.currentDrawable,
          let encoder = commands.makeRenderCommandEncoder(descriptor: pass)
    else {
      commands.commit()
      return
    }
    var uniforms = uniforms
    encoder.setRenderPipelineState(pipeline)
    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
    if let buffer {
      encoder.setFragmentBuffer(buffer, offset: 0, index: 1)
    }
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    encoder.endEncoding()
    commands.present(drawable)
    commands.commit()
  }

  /// Dark-mode cool pearl base and core shared by the dot scopes and `AgentActivityOrb`.
  static let coolPearlDark = (
    base: SIMD3<Double>(0.70, 0.75, 0.84),
    core: SIMD3<Double>(0.92, 0.95, 1.0)
  )

  /// The pearl palette: warm for you, cool for the agent; cores are where a trace burns brightest.
  static func pearlPalette(dark: Bool) -> (you: SIMD4<Float>, youCore: SIMD4<Float>, agent: SIMD4<Float>, agentCore: SIMD4<Float>) {
    dark
      ? (
        [0.86, 0.83, 0.77, 1],
        [0.98, 0.96, 0.92, 1],
        [Float(coolPearlDark.base.x), Float(coolPearlDark.base.y), Float(coolPearlDark.base.z), 1],
        [Float(coolPearlDark.core.x), Float(coolPearlDark.core.y), Float(coolPearlDark.core.z), 1]
      )
      : ([0.62, 0.53, 0.40, 1], [0.47, 0.38, 0.26, 1], [0.40, 0.47, 0.58, 1], [0.24, 0.31, 0.43, 1])
  }
}

extension MTKView {
  static func makeDotScope(device: MTLDevice?, fps: Int = 60, delegate: (any MTKViewDelegate)?) -> DotScopeMTKView {
    let view = DotScopeMTKView(frame: .zero, device: device)
    view.isPaused = true
    view.isOpaque = false
    view.backgroundColor = .clear
    view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    view.colorPixelFormat = .bgra8Unorm
    view.framebufferOnly = true
    view.fullRate = fps
    view.isUserInteractionEnabled = false
    view.delegate = delegate
    return view
  }
}

/// Triple-buffered shared-memory field buffers for CPU-rasterized dot grids.
final class DotScopeFieldBuffers {
  private static let inFlight = 3
  let shared: DotScopeMetalShared
  private let frames = DispatchSemaphore(value: DotScopeFieldBuffers.inFlight)
  private var fields: [MTLBuffer] = []
  private var frame = 0
  private(set) var grid: DotScopeGrid?

  init(_ shared: DotScopeMetalShared) { self.shared = shared }

  func prepareGrid(in view: MTKView, pitch: Float = 3.5) -> DotScopeGrid? {
    let size = view.drawableSize
    let scale = Float(view.contentScaleFactor)
    guard size.width >= 1, size.height >= 1, scale > 0 else { return nil }
    let next = DotScopeGrid(pixelWidth: Int(size.width), pixelHeight: Int(size.height), scale: scale, pitch: pitch)
    if next != grid {
      for _ in 0..<Self.inFlight { frames.wait() }
      let length = max(1, next.count) * MemoryLayout<SIMD4<Float>>.stride
      fields = (0..<Self.inFlight).compactMap { _ in shared.device.makeBuffer(length: length, options: .storageModeShared) }
      for _ in 0..<Self.inFlight { frames.signal() }
      frame = 0
      grid = fields.count == Self.inFlight ? next : nil
    }
    return grid
  }

  func draw<Uniforms>(
    in view: MTKView,
    grid: DotScopeGrid,
    uniforms: Uniforms,
    render: (UnsafeMutableBufferPointer<SIMD4<Float>>) -> Void
  ) {
    frames.wait()
    let field = fields[frame]
    frame = (frame + 1) % Self.inFlight
    render(UnsafeMutableBufferPointer(start: field.contents().assumingMemoryBound(to: SIMD4<Float>.self), count: grid.count))

    guard let commands = shared.queue.makeCommandBuffer() else { frames.signal(); return }
    commands.addCompletedHandler { [frames] _ in frames.signal() }
    shared.encodeTriangle(in: view, commands: commands, uniforms: uniforms, buffer: field)
  }
}

/// Steps the scope's simulation at a fixed rate and draws the lit grid.
final class DotScopeRenderer: NSObject, MTKViewDelegate, DotScopeMetalRenderer {
  private struct Uniforms {
    var grid: SIMD4<Float>
    var origin: SIMD4<Float>
    var state: SIMD4<Float>
    var window: SIMD4<Float>
    var glow: SIMD4<Float>
    var you: SIMD4<Float>, youCore: SIMD4<Float>, agent: SIMD4<Float>, agentCore: SIMD4<Float>
    var bar: SIMD4<Float>
    var shape: SIMD4<Float>
  }

  var device: MTLDevice { field.shared.device }
  private let field: DotScopeBeamField

  private var simulation = DotScopeSimulation.lightingOnGPU()
  private var lastFrame: CFTimeInterval?
  /// When a voice was last above `quietLevel`.
  private var lastHeard: CFTimeInterval = -.infinity
  static let quietLevel: Float = 0.02
  /// Long enough for the last syllable's trails to fade.
  static let quietAfter: CFTimeInterval = 1.5
  private(set) var isQuiet = false
  /// Dictation's window eases to new insets as the bar's buttons come and go.
  private var insets: SIMD2<Float>?

  var mode: DotScopeView.Mode = .preview(active: false)
  /// What dictation mode follows: the mic's meter unless the view says otherwise.
  var dictationLevels = DictationLevels.shared
  var isDark = true
  var isStill = false

  /// The device, queue and compiled pipeline every scope shares. Building
  /// them compiles the shaders, which took a held mic's bar (and its hold
  /// circle) hundreds of milliseconds to appear on the first press; they're
  /// built once, ahead of time by `prepare()`.
  nonisolated private static let shared = DotScopeMetalShared.make(fragment: "dotScopeFragment")
  nonisolated(unsafe) private static let beamPipeline: MTLComputePipelineState? = DotScopeMetalShared.makeCompute(kernel: "dotScopeBeam")?.pipeline
  private static let usedKey = "dotScope.rendererUsed"
  private static var prepared = false

  /// Builds the shared pipelines off the main thread, so the first scope
  /// (a held mic's bar) appears at once: once a launch, and only once a
  /// scope has been shown on this install, so sessions that never dictate
  /// compile nothing.
  static func prepare() {
    guard !prepared, UserDefaults.standard.bool(forKey: usedKey) else { return }
    prepared = true
    Task.detached(priority: .userInitiated) {
      _ = shared
      _ = beamPipeline
    }
  }

  static func make() -> DotScopeRenderer? {
    guard let shared, let beamPipeline else { return nil }
    if !UserDefaults.standard.bool(forKey: usedKey) { UserDefaults.standard.set(true, forKey: usedKey) }
    return DotScopeRenderer(shared, pipeline: beamPipeline)
  }

  private init(_ shared: DotScopeMetalShared, pipeline: MTLComputePipelineState) {
    self.field = DotScopeBeamField(shared, pipeline: pipeline)
    super.init()
  }

  func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
    // Still (Reduce Motion) draws on demand: a new size needs a new frame.
    if isStill { view.setNeedsDisplay() }
  }

  /// After a pause the scope resumes where it was instead of fast-forwarding.
  func resetClock() {
    lastFrame = nil
  }

  func draw(in view: MTKView) {
    guard let grid = field.prepareGrid(in: view) else { return }

    let target: SIMD2<Float> = switch mode {
    case .preview: [DotScopeSimulation.windowInset, DotScopeSimulation.windowInset]
    case let .dictation(leadingInset, trailingInset): [leadingInset, trailingInset]
    }
    if isStill {
      let connected = switch mode {
      case let .preview(active): active
      case .dictation: true
      }
      simulation = .still(connected: connected)
      simulation.beamsOnGPU = true
      isQuiet = true
      insets = target
      simulation.windowInsets = target
    } else {
      let now = CACurrentMediaTime()
      let rawElapsed = min(0.1, now - (lastFrame ?? now))
      let elapsed = AnimationTimeScale.shared.scaledDelta(rawElapsed)
      lastFrame = now
      let eased = insets.map { $0 + (target - $0) * min(1, Float(elapsed) * 12) } ?? target
      insets = eased
      simulation.windowInsets = eased
      let loudest: Float
      switch mode {
      case .dictation:
        let level = dictationLevels.level
        loudest = level
        simulation.advance(by: elapsed, you: level, agent: level * 0.85, connected: true)
      case let .preview(active):
        let levels = active ? Self.previewLevels(at: now) : (you: Float(0), agent: Float(0))
        // Connecting or disconnecting eases the carrier in and out.
        loudest = abs(simulation.live - (active ? 1 : 0)) > 0.01 ? 1 : max(levels.you, levels.agent)
        simulation.advance(by: elapsed, you: levels.you, agent: levels.agent, connected: active)
      }
      if loudest > Self.quietLevel { lastHeard = now }
      isQuiet = Self.isQuiet(lastHeard: lastHeard, now: now)
    }

    field.draw(in: view, grid: grid, beams: simulation.takeBeams(grid: grid), uniforms: uniforms(grid: grid))
  }

  /// Silent long enough that only the slow carrier moves.
  static func isQuiet(lastHeard: CFTimeInterval, now: CFTimeInterval) -> Bool {
    now - lastHeard > quietAfter
  }

  /// A 6.4 s exchange: you speak, a beat, the agent answers, a beat. Each
  /// voice is a syllable-paced envelope, like speech rather than a tone.
  static func previewLevels(at time: CFTimeInterval) -> (you: Float, agent: Float) {
    let cycle = time.truncatingRemainder(dividingBy: 6.4)
    func turn(_ start: Double, _ length: Double, _ seed: Double) -> Float {
      let t = cycle - start
      guard t > 0, t < length else { return 0 }
      let edge = min(1, t / 0.25, (length - t) / 0.35)
      let syllables = abs(sin(time * 8.3 + seed)) * (0.55 + 0.45 * abs(sin(time * 3.1 + seed * 2)))
      return Float(edge * (0.18 + 0.62 * syllables))
    }
    return (turn(0.2, 2.3, 0.7), turn(2.9, 3.0, 2.1))
  }

  private func uniforms(grid: DotScopeGrid) -> Uniforms {
    let (you, youCore, agent, agentCore) = DotScopeMetalShared.pearlPalette(dark: isDark)
    let isDictation: Bool
    let window: SIMD4<Float>
    let bar: SIMD4<Float> = [0, grid.width, 0, 0]
    let shape: SIMD4<Float> = [grid.height / 2, 0, 0, 0]
    switch mode {
    case .preview:
      isDictation = false
      window = [DotScopeSimulation.windowInset, DotScopeSimulation.windowFade, 0, 0]
    case let .dictation(leadingInset, trailingInset):
      isDictation = true
      let eased = insets ?? [leadingInset, trailingInset]
      window = [eased.x, 24, eased.y, 0]
    }
    return Uniforms(
      grid: [grid.pitch, Float(grid.columns), Float(grid.rows), grid.scale],
      origin: [grid.originX, grid.originY, grid.width, grid.height],
      state: [simulation.live, isDark ? 1 : 0, 1, 1],
      window: window,
      glow: [simulation.glow.x, simulation.glow.y, simulation.breath, simulation.live],
      you: you, youCore: youCore,
      agent: isDictation ? you : agent,
      agentCore: isDictation ? youCore : agentCore,
      bar: bar,
      shape: shape
    )
  }
}
