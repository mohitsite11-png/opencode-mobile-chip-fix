import SwiftUI
import UIKit

#if DEBUG
/// Explicit capture boundaries for Kit's four plus-menu interactions.
@MainActor
enum PlusInteractionTrace {
  static func install() {
    guard ProcessInfo.processInfo.arguments.contains("-lab-plus-interactions") else { return }
    _ = observers
  }

  private static var interaction = ""
  private static let observers: Void = {
    for command in ["open", "outside", "close", "selection", "cancel-selection", "add", "add-existing", "stop"] {
      CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, name, _, _ in
        guard let name else { return }
        let command = (name.rawValue as String).components(separatedBy: ".").last ?? ""
        Task { @MainActor in
          if command == "stop" {
            guard let capture = MotionXRay.shared.stop(emitToServer: false) else { return }
            let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            let source = folder.appendingPathComponent("motion-xray-latest.jsonl")
            let destination = folder.appendingPathComponent("motion-xray-plus-\(interaction).jsonl")
            do {
              if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
              }
              try FileManager.default.copyItem(at: source, to: destination)
            } catch {
              AppLog.app.error("Couldn’t save photo interaction trace: \((error as NSError).code)")
            }
            _ = capture
          } else {
            interaction = command
            MotionXRay.shared.start(title: "Plus \(command)", action: command, showsSyncFlash: false)
          }
        }
      }, "ai.opencode.lab.plus.\(command)" as CFString, nil, .deliverImmediately)
    }
  }()
}

extension EnvironmentValues {
  /// The orbs and shell glyphs inside count their steps under this name
  /// (`GlyphAdvanceProbe`).
  @Entry var glyphStepTrace: String? = nil
}

/// `-lab-glass-trace`: counts the steps the background-work glass's orbs
/// and shell glyphs take on a running timeline (a paused one still redraws
/// when its parent does), so a trace can tell whether they moved while the
/// glass morphed.
@MainActor
enum GlyphAdvanceProbe {
  private(set) static var steps: [String: Int] = [:]

  static func stepped(_ name: String) { steps[name, default: 0] += 1 }
}

/// `-lab-glass-trace`: follows a glass shape on screen through a morph, frame
/// by frame, so UI tests can check where it travels. Liquid Glass draws each
/// shape as an SDF element layer; SwiftUI moves it every frame, so its
/// geometry is the shape actually on screen.
@MainActor @Observable
final class GlassMorphTrace {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-glass-trace")
  /// `-lab-count-trace` (with `-lab-glass-trace`): also follows the
  /// background-work capsule resizing as its counts change.
  static let tracesCounts = isEnabled && ProcessInfo.processInfo.arguments.contains("-lab-count-trace")

  /// `open: x,y,w,h@ms x,y,w,h@ms …|close: …`, in window points, each frame
  /// stamped with its display callback's time since the phase began.
  private(set) var summary = ""
  @ObservationIgnored private var link: CADisplayLink?
  @ObservationIgnored private var phase = ""
  @ObservationIgnored private var started: CFTimeInterval = 0
  @ObservationIgnored private var tracked: CGRect?
  @ObservationIgnored private var path: [(rect: CGRect, time: CFTimeInterval)] = []
  @ObservationIgnored private var phases: [String] = []
  /// Where the morph happens, and the glass seen there each frame: the
  /// area of every glass shape inside it, weighted by its opacity.
  @ObservationIgnored private var region: CGRect = .null
  @ObservationIgnored private var coverage: [CGFloat] = []
  /// Display callbacks so far, and the one the shape was first found on.
  @ObservationIgnored private var ticks = 0
  @ObservationIgnored private var lockedAt: Int?
  /// The first match keeps only `from`'s leading edge, top and height: a
  /// shape that resizes sideways (the capsule's counts) starts at either width.
  @ObservationIgnored private var matchesCorner = false
  /// The most the followed shape's edges move, summed, between two frames.
  @ObservationIgnored private var maxStep: CGFloat = 160
  /// Measures, each frame, how far the brightest ink beside the followed
  /// shape (its words) reaches past its trailing edge.
  @ObservationIgnored private var probesInk = false
  @ObservationIgnored private var overflow: [CGFloat] = []
  /// Follows the glyphs' steps (`GlyphAdvanceProbe`), per group (the
  /// capsule's glyph, the panel's rows): the callbacks that found each had
  /// moved since the last.
  @ObservationIgnored private var followsGlyphs = false
  @ObservationIgnored private var glyphSteps: [String: Int] = [:]
  @ObservationIgnored private var glyphMoves: [String: [CFTimeInterval]] = [:]
  @ObservationIgnored private var glyphCallbacks: [CFTimeInterval] = []

  /// Starts following the glass shape closest to `from`, and measuring the
  /// followed glass inside `region` (`<phase>-coverage: min area,frames,
  /// the callback it was first found on`).
  ///
  /// `matchingCorner` finds the shape by `from`'s leading edge, top and
  /// height alone; `probingInk` adds `<phase>-ink: most points the words
  /// reached past the glass's trailing edge, frames`; `followingGlyphs` adds
  /// `<phase>-glyphs: callbacks the orbs moved on, callbacks, the longest
  /// stretch in ms they held still`. `maxStep` lets a shape alone on screen
  /// (the model list's glass) be followed across a dropped frame.
  func begin(
    _ phase: String, from: CGRect, region: CGRect = .null, matchingCorner: Bool = false, probingInk: Bool = false,
    followingGlyphs: Bool = false, maxStep: CGFloat = 160
  ) {
    guard Self.isEnabled else { return }
    finish()
    self.maxStep = maxStep
    self.phase = phase
    followsGlyphs = followingGlyphs
    glyphSteps = GlyphAdvanceProbe.steps
    glyphMoves = [:]
    glyphCallbacks = []
    tracked = from
    matchesCorner = matchingCorner
    probesInk = probingInk
    overflow = []
    self.region = region.insetBy(dx: -4, dy: -4)
    coverage = []
    ticks = 0
    lockedAt = nil
    path = []
    started = CACurrentMediaTime()
    link = DisplayLinkTarget.link(
      preferredFrameRateRange: CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    ) { [weak self] link in
      guard let self else { return link.invalidate() }
      self.tick(at: link.timestamp)
    }
  }

  fileprivate func tick(at timestamp: CFTimeInterval) {
    // Long enough for a morph to land even when a loaded simulator stalls
    // its first frames.
    guard CACurrentMediaTime() - started < (matchesCorner ? 0.8 : 2) else { return finish() }
    guard let window = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow),
      let previous = tracked
    else { return }
    var elements: [(frame: CGRect, opacity: Float)] = []
    let space = window.layer.presentation() ?? window.layer
    // Skips shapes inside transparent layers, such as a capsule standing aside.
    func walk(_ layer: CALayer, opacity: Float) {
      let opacity = opacity * (layer.presentation() ?? layer).opacity
      guard opacity > 0.01, !(layer.presentation() ?? layer).isHidden else { return }
      if String(describing: type(of: layer)) == "CASDFElementLayer" {
        // Through the presentation tree, so an animating ancestor counts.
        let shown = layer.presentation() ?? layer
        let frame = shown.convert(shown.bounds, to: space)
        if frame.width > 1, frame.height > 1 { elements.append((frame, opacity)) }
      }
      layer.sublayers?.forEach { walk($0, opacity: opacity) }
    }
    walk(window.layer, opacity: 1)
    // The same shape moves at most a little between frames: follow the
    // nearest element, preferring overlap with where it just was.
    func distance(_ rect: CGRect) -> CGFloat {
      abs(rect.minX - previous.minX) + abs(rect.maxX - previous.maxX)
        + abs(rect.minY - previous.minY) + abs(rect.maxY - previous.maxY)
    }
    // The first match is the shape the morph starts from: its size, not its
    // place, since the keyboard can carry it before the first frame. Then
    // the same shape moves only a little between frames.
    // Interactive glass swells a few points under the finger, so the start
    // allows for that.
    let candidates = path.isEmpty
      ? elements.filter {
        matchesCorner
          ? abs($0.frame.minX - previous.minX) < 6 && abs($0.frame.minY - previous.minY) < 6 && abs($0.frame.height - previous.height) < 6
          : abs($0.frame.width - previous.width) < 10 && abs($0.frame.height - previous.height) < 10
      }
      : elements.filter { $0.frame.intersects(previous) && distance($0.frame) < maxStep }
    let next = candidates.min(by: { distance($0.frame) < distance($1.frame) })
    // Coverage is the followed shape's own glass in the morph's region,
    // weighted by its opacity, from the first frame it was found: a frame
    // where it can't be followed counts as no glass.
    if !region.isNull {
      if lockedAt == nil, next != nil { lockedAt = ticks }
      if lockedAt != nil {
        let inside = next.map { $0.frame.intersection(region) } ?? .null
        coverage.append(inside.isNull ? 0 : inside.width * inside.height * CGFloat(next?.opacity ?? 0))
      }
    }
    ticks += 1
    if followsGlyphs {
      glyphCallbacks.append(timestamp - started)
      for (name, steps) in GlyphAdvanceProbe.steps where steps != glyphSteps[name] {
        glyphMoves[name, default: []].append(timestamp - started)
      }
      glyphSteps = GlyphAdvanceProbe.steps
    }
    guard let next else { return }
    tracked = next.frame
    path.append((next.frame, timestamp - started))
    if probesInk, let reach = inkReach(in: window, beside: next.frame) {
      overflow.append(reach - next.frame.maxX)
    }
  }

  /// The trailing edge of the words drawn on and beside a glass shape: the
  /// last column, from the shape's leading edge to the window's trailing
  /// one, with ink far from the background along the shape's middle band.
  private func inkReach(in window: UIWindow, beside glass: CGRect) -> CGFloat? {
    let band = CGRect(x: glass.minX, y: glass.midY - 7, width: window.bounds.width - glass.minX, height: 14)
    let width = Int(band.width), height = Int(band.height)
    guard width > 8, height > 0 else { return nil }
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let image = UIGraphicsImageRenderer(size: band.size, format: format).image { _ in
      window.drawHierarchy(in: window.bounds.offsetBy(dx: -band.minX, dy: -band.minY), afterScreenUpdates: false)
    }
    guard let cgImage = image.cgImage else { return nil }
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    guard let context = CGContext(
      data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
    func luminance(_ x: Int, _ y: Int) -> Int {
      let i = (y * width + x) * 4
      return (Int(pixels[i]) * 3 + Int(pixels[i + 1]) * 6 + Int(pixels[i + 2])) / 10
    }
    // The window's background, past everything, at the band's trailing end.
    let background = luminance(width - 2, height / 2)
    for x in stride(from: width - 1, through: 0, by: -1) {
      for y in 0..<height where abs(luminance(x, y) - background) > 110 {
        return band.minX + CGFloat(x) + 1
      }
    }
    return nil
  }

  private func finish() {
    link?.invalidate()
    link = nil
    guard !phase.isEmpty else { return }
    func frames(_ path: [(rect: CGRect, time: CFTimeInterval)]) -> String {
      path.map { rect, time in
        // Tenths of a point: whole points hide the spring's last steps.
        [rect.minX, rect.minY, rect.width, rect.height].map { String(format: "%.1f", $0) }.joined(separator: ",")
          + String(format: "@%.1f", time * 1000)
      }.joined(separator: " ")
    }
    phases.removeAll { $0.hasPrefix(phase + ":") || $0.hasPrefix(phase + "-coverage:") }
    phases.append(phase + ": " + frames(path))
    if !region.isNull {
      phases.append(phase + "-coverage: " + String(format: "%.0f,%d,%d", coverage.min() ?? 0, coverage.count, lockedAt ?? -1))
    }
    if followsGlyphs {
      // Per group, the longest stretch with no step: from the phase's start
      // to its first step, then between steps. A group that leaves stops
      // stepping, so nothing after its last step counts; one that never
      // stepped held still throughout.
      let end = glyphCallbacks.last ?? 0
      var worst = (name: "none", moved: 0, still: 0.0)
      for name in ["capsule", "rows"] {
        let moves = glyphMoves[name] ?? []
        var still = moves.isEmpty ? end : 0, from = 0.0
        for time in moves {
          still = max(still, time - from)
          from = time
        }
        if still >= worst.still { worst = (name, moves.count, still) }
      }
      phases.removeAll { $0.hasPrefix(phase + "-glyphs:") }
      phases.append(phase + "-glyphs: " + String(format: "%d,%d,%.0f,", worst.moved, glyphCallbacks.count, worst.still * 1000) + worst.name)
    }
    if probesInk {
      phases.removeAll { $0.hasPrefix(phase + "-ink:") }
      phases.append(phase + "-ink: " + String(format: "%.1f,%d", overflow.max() ?? 0, overflow.count))
    }
    summary = phases.joined(separator: "|")
    phase = ""
  }
}

/// `-lab-expand-trace`: follows the composer's height and its bottom accessory
/// row (the `+`, model chip, and thinking-level control) frame by frame as the
/// composer expands on focus and collapses on unfocus (`composer-expand-trace`).
@MainActor @Observable
final class ComposerExpandTrace {
  enum Role: String {
    case composer, plus, model, level, input, mic, send, placeholder, bar, capsule
  }

  struct Sample {
    var composerRect: CGRect
    var plusMidY: CGFloat?
    var plusAlpha: CGFloat
    var modelMidY: CGFloat?
    var modelAlpha: CGFloat
    var levelMidY: CGFloat?
    var levelAlpha: CGFloat
    var ms: Double
    var placeholderX: CGFloat
    var caretX: CGFloat
    var placeholderAlpha: CGFloat
    var inputRect: CGRect?
    var inputAlpha: CGFloat = 0
    var barRect: CGRect?
    var barAlpha: CGFloat = 0
    var capsuleRect: CGRect?
  }

  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-expand-trace")
  static let shared = ComposerExpandTrace()
  static let quoteFocusName = "ai.opencode.lab.composer-quote-focus"
  static let quoteFocusNotification = Notification.Name(quoteFocusName)

  private static let quoteBridge: Void = LabDarwinNotifications.forward([quoteFocusName]) { _ in quoteFocusNotification }

  private(set) var summary = ""
  @ObservationIgnored private var views: [Role: WeakView] = [:]
  @ObservationIgnored private var alphas: [Role: CGFloat] = [:]
  @ObservationIgnored private var rowRevealAlpha: CGFloat?
  @ObservationIgnored private var link: CADisplayLink?
  @ObservationIgnored private var phase = ""
  @ObservationIgnored private var started: CFTimeInterval = 0
  @ObservationIgnored private var samples: [Sample] = []
  @ObservationIgnored private var phases: [String] = []
  @ObservationIgnored private var restingSample: Sample?
  @ObservationIgnored weak var textInput: UITextView?
  @ObservationIgnored private var sendTrace = LabTraceWindow(identifier: "composer-send-trace", label: "Composer send trace")

  private struct WeakView {
    weak var view: UIView?
  }

  func attach(_ view: UIView, role: Role, alpha: CGFloat = 1) {
    guard Self.isEnabled else { return }
    _ = Self.quoteBridge
    views[role] = WeakView(view: view)
    alphas[role] = alpha
    if link == nil, let sample = captureSample(ms: 0) {
      restingSample = sample
    }
  }

  func updateAlpha(_ alpha: CGFloat, role: Role) {
    guard Self.isEnabled else { return }
    alphas[role] = alpha
  }

  func recordRowReveal(_ alpha: CGFloat) {
    guard Self.isEnabled else { return }
    rowRevealAlpha = min(max(alpha, 0), 1)
  }

  func detach(_ view: UIView, role: Role) {
    guard Self.isEnabled else { return }
    if views[role]?.view === view {
      views[role] = nil
      alphas[role] = 0
    }
  }

  /// The composer folding into the dictation bar, or back.
  static func dictationFolded(_ folded: Bool) {
    shared.begin(folded ? "fold" : "unfold")
  }

  func begin(_ name: String) {
    guard Self.isEnabled else { return }
    if !phase.isEmpty { finish() }
    phase = name
    started = CACurrentMediaTime()
    samples = []
    if name == "send", let sample = captureSample(ms: 0) {
      samples.append(sample)
      if let window = textInput?.window { sendTrace.install(in: window) }
    } else if name == "fold" || name == "unfold", let sample = captureSample(ms: 0) {
      samples.append(sample)
    } else if let restingSample {
      var initial = restingSample
      initial.ms = 0
      samples.append(initial)
    } else if let nowSample = captureSample(ms: 0) {
      samples.append(nowSample)
    }
    link = DisplayLinkTarget.link(
      preferredFrameRateRange: CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    ) { [weak self] link in
      guard let self else { return link.invalidate() }
      self.tick(at: link.timestamp)
    }
  }

  fileprivate func tick(at timestamp: CFTimeInterval) {
    let scale = max(Double(AnimationTimeScale.shared.scale), 0.05)
    let duration = (phase == "send" ? 1.6 : phase == "fold" || phase == "unfold" ? 1.0 : 0.75) / scale
    let elapsed = CACurrentMediaTime() - started
    guard elapsed < duration else { return finish() }
    if let sample = captureSample(ms: elapsed * 1000 * scale) {
      samples.append(sample)
      restingSample = sample
    }
  }

  private func captureSample(ms: Double) -> Sample? {
    guard let window = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow),
      let composer = Self.screenRectAndAlpha(of: views[.composer]?.view, in: window)
    else { return nil }
    let plus = Self.screenRectAndAlpha(of: views[.plus]?.view, in: window)
    let model = Self.screenRectAndAlpha(of: views[.model]?.view, in: window)
    let level = Self.screenRectAndAlpha(of: views[.level]?.view, in: window)
    let placeholder = Self.screenRectAndAlpha(of: views[.placeholder]?.view, in: window)
    let input = Self.screenRectAndAlpha(of: views[.input]?.view, in: window)
    let bar = Self.screenRectAndAlpha(of: views[.bar]?.view, in: window)
    let capsule = Self.screenRectAndAlpha(of: views[.capsule]?.view, in: window)
    let caretX = textInput.map { input in
      let caret = input.caretRect(for: input.beginningOfDocument)
      let layer = input.layer.presentation() ?? input.layer
      return layer.convert(caret, to: window.layer.presentation() ?? window.layer).minX
    }
    let reveal = rowRevealAlpha ?? 1
    let plusAlpha = (plus?.alpha ?? 0) * (alphas[.plus] ?? 1)
    let modelReported = min(alphas[.model] ?? 1, reveal)
    let levelReported = min(alphas[.level] ?? 1, reveal)
    let modelAlpha = (model?.alpha ?? 0) * modelReported
    let levelAlpha = (level?.alpha ?? 0) * levelReported
    return Sample(
      composerRect: composer.rect,
      plusMidY: plus.map { $0.rect.midY - composer.rect.minY },
      plusAlpha: plusAlpha,
      modelMidY: model.map { $0.rect.midY - composer.rect.minY },
      modelAlpha: modelAlpha,
      levelMidY: level.map { $0.rect.midY - composer.rect.minY },
      levelAlpha: levelAlpha,
      ms: ms,
      placeholderX: placeholder?.rect.minX ?? -1,
      caretX: caretX ?? -1,
      placeholderAlpha: placeholder?.alpha ?? 0,
      inputRect: input?.rect,
      inputAlpha: input?.alpha ?? 0,
      barRect: bar?.rect,
      barAlpha: bar?.alpha ?? 0,
      capsuleRect: capsule?.rect
    )
  }

  private static func screenRectAndAlpha(of view: UIView?, in window: UIWindow) -> (rect: CGRect, alpha: CGFloat)? {
    guard let view, view.window === window else { return nil }
    let root = window.layer.presentation() ?? window.layer
    let shown = view.layer.presentation() ?? view.layer
    let rect = shown.convert(shown.bounds, to: root)
    var alpha: CGFloat = 1
    var current: CALayer? = view.layer
    while let node = current {
      let p = node.presentation() ?? node
      alpha *= CGFloat(p.opacity)
      if p.isHidden { return (rect, 0) }
      if node === window.layer { break }
      current = node.superlayer
    }
    return (rect, alpha)
  }

  func keyboardGeometry(in window: UIWindow) -> [String: [CGFloat]] {
    var result: [String: [CGFloat]] = [:]
    for (role, weakView) in views {
      guard let sample = Self.screenRectAndAlpha(of: weakView.view, in: window) else { continue }
      result[role.rawValue] = [sample.rect.minX, sample.rect.minY, sample.rect.width, sample.rect.height, sample.alpha]
    }
    return result
  }

  private func finish() {
    link?.invalidate()
    link = nil
    if let last = samples.last {
      restingSample = last
    }
    guard !phase.isEmpty else { return }
    if phase == "send" {
      let frames = samples.map { s in
        [s.ms, Double(s.composerRect.minY), Double(s.composerRect.height), Double(s.composerRect.maxY),
         Double(s.placeholderX), Double(s.caretX), Double(s.placeholderAlpha)]
      }
      if let data = try? JSONSerialization.data(withJSONObject: frames) { sendTrace.value = String(data: data, encoding: .utf8) }
    }
    if phase == "fold" || phase == "unfold" {
      // `ms,top,height,bottom,inputY,inputAlpha,barY,barAlpha,capsuleTop,capsuleHeight`
      let encoded = samples.map { s in
        String(
          format: "%.1f,%.1f,%.1f,%.1f,%.1f,%.2f,%.1f,%.2f,%.1f,%.1f",
          s.ms, s.composerRect.minY, s.composerRect.height, s.composerRect.maxY,
          s.inputRect?.minY ?? -1, s.inputAlpha, s.barRect?.minY ?? -1, s.barAlpha,
          s.capsuleRect?.minY ?? -1, s.capsuleRect?.height ?? -1
        )
      }.joined(separator: " ")
      phases.removeAll { $0.hasPrefix(phase + ":") }
      phases.append("\(phase): \(encoded)")
      summary = phases.joined(separator: "|")
      phase = ""
      return
    }
    let encoded = samples.map { s in
      let plus = s.plusMidY.map { String(format: "%.1f", $0) } ?? "-"
      let modelY = s.modelMidY.map { String(format: "%.1f", $0) } ?? "-"
      let levelY = s.levelMidY.map { String(format: "%.1f", $0) } ?? "-"
      return String(
        format: "%.1f,%.1f,%.1f,%@,%.2f,%@,%.2f,%@,%.2f@%.1f",
        s.composerRect.minY, s.composerRect.height, s.composerRect.maxY,
        plus, s.plusAlpha, modelY, s.modelAlpha, levelY, s.levelAlpha, s.ms
      )
    }.joined(separator: " ")
    phases.removeAll { $0.hasPrefix(phase + ":") }
    phases.append("\(phase): \(encoded)")
    summary = phases.joined(separator: "|")
    phase = ""
  }
}

struct ComposerExpandProbeView: UIViewRepresentable {
  let role: ComposerExpandTrace.Role
  var alpha: CGFloat = 1

  func makeUIView(context: Context) -> ProbeUIView {
    let view = ProbeUIView()
    view.role = role
    view.reportedAlpha = alpha
    view.isUserInteractionEnabled = false
    view.backgroundColor = .clear
    return view
  }

  func updateUIView(_ uiView: ProbeUIView, context: Context) {
    uiView.role = role
    uiView.reportedAlpha = alpha
    ComposerExpandTrace.shared.updateAlpha(alpha, role: role)
  }

  static func dismantleUIView(_ uiView: ProbeUIView, coordinator: ()) {
    if let role = uiView.role {
      ComposerExpandTrace.shared.detach(uiView, role: role)
    }
  }

  final class ProbeUIView: UIView {
    var role: ComposerExpandTrace.Role?
    var reportedAlpha: CGFloat = 1

    override func didMoveToWindow() {
      super.didMoveToWindow()
      guard let role else { return }
      if window != nil {
        ComposerExpandTrace.shared.attach(self, role: role, alpha: reportedAlpha)
      } else {
        ComposerExpandTrace.shared.detach(self, role: role)
      }
    }
  }
}

struct ComposerExpandTraceMarker: View {
  var onQuoteFocus: () -> Void

  var body: some View {
    Color.clear
      .frame(width: 1, height: 1)
      .accessibilityElement()
      .accessibilityIdentifier("composer-expand-trace")
      .accessibilityValue(ComposerExpandTrace.shared.summary)
      .onReceive(NotificationCenter.default.publisher(for: ComposerExpandTrace.quoteFocusNotification)) { _ in
        onQuoteFocus()
      }
  }
}
#endif
