import SwiftUI
import UIKit

/// A composer control `ComposerFocusTrace` follows (`-lab-focus-trace`).
nonisolated enum ComposerFocusRole: String, CaseIterable, Sendable {
  case capsule, plus, mic, trailing, model, placeholder
}

extension View {
  /// Traced by `-lab-focus-trace` in DEBUG; nothing otherwise.
  @ViewBuilder func composerFocusProbe(_ role: ComposerFocusRole) -> some View {
    #if DEBUG
    if ComposerFocusTrace.isEnabled {
      background { ComposerFocusProbe(role: role).allowsHitTesting(false).accessibilityHidden(true) }
    } else {
      self
    }
    #else
    self
    #endif
  }
}

#if DEBUG

/// `-lab-focus-trace` (OC-520): every display frame, where the composer's
/// capsule, +, mic, Send/Stop, model chip and placeholder are drawn, and the
/// keyboard's top, through each layer's presentation. Lab tests name the
/// moment they're about to cause (`ai.opencode.lab.focus.<segment>`); the trace
/// counts each control's jumps in it and publishes them as
/// `composer-focus-trace` (`seg.role=jumps/frames …`). `…focus.dump` also
/// writes every frame to `tmp/composer-focus-trace.json`. Under
/// `OPENCODE_LAB_XRAY=composer-focus` a Motion X-ray records alongside; each
/// probe is a layer named `composer-focus-<role>` in it.
@MainActor
final class ComposerFocusTrace {
  typealias Role = ComposerFocusRole

  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-focus-trace")
  fileprivate static let shared = ComposerFocusTrace()
  static let segments = [
    "rest", "focus", "dismiss", "swipe-up", "swipe-down", "drag", "drag-reverse", "drag-release", "toggle",
    "drawer-open", "drawer-close", "attach-focus", "attach-dismiss", "add-return", "reduced-focus", "reduced-dismiss",
  ]
  private static var xrayEnabled: Bool {
    ProcessInfo.processInfo.environment["OPENCODE_LAB_XRAY"] == "composer-focus"
  }

  struct Item: Sendable {
    var role: Role
    var rect: CGRect
    var alpha: CGFloat
  }

  struct Frame: Sendable {
    var ms: Double
    var segment: String
    var keyboardTop: CGFloat?
    var items: [Item]
  }

  private struct WeakView { weak var view: UIView? }
  private var views: [Role: [WeakView]] = [:]
  private var frames: [Frame] = []
  private var segment = "rest"
  private var started: CFTimeInterval = 0
  private var link: CADisplayLink?
  private var window = LabTraceWindow(identifier: "composer-focus-trace", label: "Composer morph trace")
  private var marker: UIView?
  private var observers: [String] = []

  func attach(_ view: UIView, role: Role) {
    guard Self.isEnabled else { return }
    views[role, default: []].removeAll { $0.view == nil || $0.view === view }
    views[role, default: []].append(WeakView(view: view))
    guard link == nil, let window = view.window else { return }
    start(in: window)
  }

  func detach(_ view: UIView, role: Role) {
    views[role]?.removeAll { $0.view == nil || $0.view === view }
  }

  private func start(in appWindow: UIWindow) {
    window.install(in: appWindow, initialValue: "")
    installKeyboardMarker(in: appWindow)
    for name in Self.segments + ["dump"] {
      let full = "ai.opencode.lab.focus.\(name)"
      CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
        { _, _, cfName, _, _ in
          guard let raw = cfName?.rawValue as String? else { return }
          let segment = String(raw.dropFirst("ai.opencode.lab.focus.".count))
          Task { @MainActor in ComposerFocusTrace.shared.mark(segment) }
        },
        full as CFString, nil, .deliverImmediately
      )
    }
    started = CACurrentMediaTime()
    link = DisplayLinkTarget.link(
      preferredFrameRateRange: CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    ) { link in
      ComposerFocusTrace.shared.frameBegan(displayingAt: link.targetTimestamp)
    }
    // Sampled after the frame's Core Animation commit (order 2_000_000), so
    // whatever SwiftUI updated this frame is in, whichever ran first.
    let committed = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_001) { _, _ in
      MainActor.assumeIsolated { ComposerFocusTrace.shared.sampleCommittedFrame() }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), committed, .commonModes)
  }

  /// The display time of the frame the link last announced, not yet sampled.
  private var pendingFrame: CFTimeInterval?

  fileprivate func frameBegan(displayingAt time: CFTimeInterval) {
    if let pendingFrame { tick(at: pendingFrame) }
    pendingFrame = time
  }

  private func sampleCommittedFrame() {
    guard let pendingFrame else { return }
    self.pendingFrame = nil
    tick(at: pendingFrame)
  }

  /// A 1 pt view on the keyboard layout guide's top: its presentation follows
  /// the keys through animated and interactive moves alike.
  private func installKeyboardMarker(in window: UIWindow) {
    guard marker == nil, let owner = window.rootViewController?.view else { return }
    let marker = UIView()
    marker.isUserInteractionEnabled = false
    marker.translatesAutoresizingMaskIntoConstraints = false
    window.addSubview(marker)
    NSLayoutConstraint.activate([
      marker.leadingAnchor.constraint(equalTo: owner.leadingAnchor),
      marker.topAnchor.constraint(equalTo: owner.keyboardLayoutGuide.topAnchor),
      marker.widthAnchor.constraint(equalToConstant: 1),
      marker.heightAnchor.constraint(equalToConstant: 1),
    ])
    self.marker = marker
  }

  private func mark(_ name: String) {
    if name == "dump" { return dump() }
    segment = name
    if Self.xrayEnabled {
      if !MotionXRay.shared.isRecording {
        MotionXRay.shared.start(title: "Composer morph", action: "composerMorph", playground: "lab", showsSyncFlash: false)
      }
      MotionXRay.shared.noteEvent(kind: "segment", name: name)
    }
  }

  private func tick(at timestamp: CFTimeInterval) {
    guard let window = hostWindow(), let root = Optional(window.layer.presentation() ?? window.layer) else { return }
    var items: [Item] = []
    for role in Role.allCases {
      for entry in views[role] ?? [] {
        guard let view = entry.view, view.window === window else { continue }
        let shown = view.layer.presentation() ?? view.layer
        let rect = shown.convert(shown.bounds, to: root)
        items.append(Item(role: role, rect: rect, alpha: Self.alpha(of: view, in: window)))
      }
    }
    var keyboardTop: CGFloat?
    if let keys = Self.keyboardHost(on: window.screen) ?? marker, let keysWindow = keys.window {
      let shown = keys.layer.presentation() ?? keys.layer
      let base = keysWindow.layer.presentation() ?? keysWindow.layer
      keyboardTop = shown.convert(shown.bounds, to: base).minY + keysWindow.frame.minY - window.frame.minY
    }
    frames.append(Frame(ms: (timestamp - started) * 1000, segment: segment, keyboardTop: keyboardTop, items: items))
    if frames.count > 30_000 { frames.removeFirst(10_000) }
  }

  /// The keys' placeholder in the in-process keyboard window, which UIKit
  /// animates with them (the layout guide's model frame jumps to the end).
  private static func keyboardHost(on screen: UIScreen) -> UIView? {
    guard let window = PrivateAPI.remoteKeyboardWindow(on: screen) else { return nil }
    var stack = [window]
    while let view = stack.popLast() {
      if NSStringFromClass(type(of: view)).hasSuffix("InputSetHostView"), view.bounds.height > 0 { return view }
      stack.append(contentsOf: view.subviews)
    }
    return nil
  }

  private func hostWindow() -> UIWindow? {
    for role in [Role.capsule, .plus, .trailing] {
      if let window = views[role]?.lazy.compactMap({ $0.view?.window }).first { return window }
    }
    return nil
  }

  private static func alpha(of view: UIView, in window: UIWindow) -> CGFloat {
    var alpha: CGFloat = 1
    var current: CALayer? = view.layer
    while let node = current {
      let shown = node.presentation() ?? node
      if shown.isHidden { return 0 }
      alpha *= CGFloat(shown.opacity)
      if node === window.layer { break }
      current = node.superlayer
    }
    return alpha
  }

  private func dump() {
    if MotionXRay.shared.isRecording, Self.xrayEnabled { _ = MotionXRay.shared.stop(emitToServer: false) }
    let report = Self.analyze(frames)
    window.value = report.summary
    let encoded: [[String: Any]] = frames.map { frame in
      var line: [String: Any] = ["ms": (frame.ms * 10).rounded() / 10, "seg": frame.segment]
      if let top = frame.keyboardTop { line["kb"] = (top * 100).rounded() / 100 }
      line["items"] = frame.items.map { item -> [String: Any] in
        ["role": item.role.rawValue, "x": Double(item.rect.midX), "y": Double(item.rect.midY),
         "w": Double(item.rect.width), "h": Double(item.rect.height), "a": (Double(item.alpha) * 1000).rounded() / 1000]
      }
      return line
    }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("composer-focus-trace.json")
    do {
      try JSONSerialization.data(withJSONObject: ["frames": encoded, "jumps": report.jumps]).write(to: url)
    } catch {
      AppLog.app.error("composer focus trace not written: \(error.localizedDescription)")
    }
  }

  // MARK: - Jumps

  /// A control jumps when, in one frame, it moves within the capsule much
  /// faster than in the frames either side (a discontinuity, not a quick
  /// smooth move; speeds, so a dropped frame isn't one), or when its opacity
  /// changes by ≥ 0.45 a frame (a pop). The capsule jumps when its height
  /// does, or its bottom edge does so more sharply than the keys it rides
  /// (a hitch that jumps the keys moves the capsule with them). A role drawn
  /// twice (a mic in two places) is the more opaque one. The whole card
  /// moving (the drawer) moves nothing within it.
  static func analyze(_ frames: [Frame]) -> (summary: String, jumps: [[String: Any]]) {
    struct Point { var ms: Double; var a, b: CGFloat; var alpha: CGFloat; var shown: Bool }
    typealias Measure = (Point, Point) -> CGFloat
    /// How many times faster than the frames either side series[i] moved,
    /// when it moved at least `least`.
    func spike(_ series: [Point], _ i: Int, least: CGFloat, _ measure: Measure) -> CGFloat? {
      func speed(_ i: Int) -> (distance: CGFloat, speed: CGFloat)? {
        guard i >= 1, i < series.count, series[i - 1].shown, series[i].shown else { return nil }
        let distance = measure(series[i - 1], series[i])
        return (distance, distance / CGFloat(max(series[i].ms - series[i - 1].ms, 4)))
      }
      guard let step = speed(i), step.distance >= least else { return nil }
      return step.speed / max(speed(i - 1)?.speed ?? 0, speed(i + 1)?.speed ?? 0, 0.1)
    }
    // Opacity change per 60 Hz frame, so a dropped frame's isn't a pop.
    func fade(_ a: Point, _ b: Point) -> CGFloat {
      abs(b.alpha - a.alpha) / CGFloat(max((b.ms - a.ms) / (1000 / 60), 1))
    }
    let along: Measure = { abs($1.a - $0.a) }
    let across: Measure = { abs($1.b - $0.b) }
    let moved: Measure = { hypot($1.a - $0.a, $1.b - $0.b) }
    var jumps: [[String: Any]] = []
    var counts: [String: (jumps: Int, frames: Int)] = [:]
    let bySegment = Dictionary(grouping: frames.indices, by: { frames[$0].segment })
    for (segment, indices) in bySegment {
      let keys: [Point] = indices.map { index in
        let frame = frames[index]
        return Point(ms: frame.ms, a: frame.keyboardTop ?? 0, b: 0, alpha: 1, shown: frame.keyboardTop != nil)
      }
      for role in Role.allCases {
        let points: [Point] = indices.map { index in
          let frame = frames[index]
          let capsule = frame.items.first { $0.role == .capsule }?.rect
          guard let item = frame.items.filter({ $0.role == role }).max(by: { $0.alpha < $1.alpha }), item.alpha > 0.02,
                let capsule else {
            return Point(ms: frame.ms, a: 0, b: 0, alpha: 0, shown: false)
          }
          if role == .capsule {
            return Point(ms: frame.ms, a: capsule.maxY, b: capsule.height, alpha: 1, shown: true)
          }
          // Across the capsule's width, so the glass flexing under a touch
          // (it scales a few points) moves nothing within it.
          let across = (item.rect.midX - capsule.minX) / max(capsule.width, 1) * 360
          return Point(ms: frame.ms, a: across, b: item.rect.midY - capsule.maxY, alpha: item.alpha, shown: true)
        }
        var found = 0
        for i in points.indices.dropFirst() {
          let a = points[i - 1], b = points[i]
          var kind: String?
          if a.shown != b.shown {
            if fade(a, b) >= 0.45 { kind = "pop" }
          } else if b.shown {
            if fade(a, b) >= 0.45 {
              kind = "pop"
            } else if role == .capsule {
              let edge = spike(points, i, least: 6, along) ?? 0
              let keysEdge = spike(keys, i, least: 0, along) ?? 0
              if (edge > 3 && edge > 2 * keysEdge) || (spike(points, i, least: 4, across) ?? 0) > 2.5 { kind = "jump" }
            } else if (spike(points, i, least: 4, moved) ?? 0) > 2.5 {
              kind = "jump"
            }
          }
          if let kind {
            found += 1
            jumps.append(["seg": segment, "role": role.rawValue, "kind": kind, "ms": Double(frames[indices[i]].ms)])
          }
        }
        let shownFrames = points.filter(\.shown).count
        if shownFrames > 0 { counts["\(segment).\(role.rawValue)"] = (found, shownFrames) }
      }
    }
    let summary = counts.keys.sorted().map { "\($0)=\(counts[$0]!.jumps)/\(counts[$0]!.frames)" }.joined(separator: " ")
    return (summary, jumps)
  }
}

/// Marks a composer control for `ComposerFocusTrace`.
struct ComposerFocusProbe: UIViewRepresentable {
  let role: ComposerFocusTrace.Role

  func makeUIView(context: Context) -> ProbeView {
    let view = ProbeView()
    view.role = role
    view.accessibilityIdentifier = "composer-focus-\(role.rawValue)"
    view.isUserInteractionEnabled = false
    return view
  }

  func updateUIView(_ view: ProbeView, context: Context) {}

  static func dismantleUIView(_ view: ProbeView, coordinator: ()) {
    if let role = view.role { ComposerFocusTrace.shared.detach(view, role: role) }
  }

  final class ProbeView: UIView {
    var role: ComposerFocusTrace.Role?
    override func didMoveToWindow() {
      super.didMoveToWindow()
      guard let role else { return }
      if window != nil {
        ComposerFocusTrace.shared.attach(self, role: role)
      } else {
        ComposerFocusTrace.shared.detach(self, role: role)
      }
    }
  }
}

#endif
