import Dependencies
import Foundation
import Sharing
import UIKit

/// One touch on the session screen as Touch Probe saw it: the views under the
/// finger, every gesture recognizer that could claim it and what each did, and
/// whether the transcript moved. Class names, frames and states only, never
/// text a view shows.
nonisolated struct TouchProbeRecord: Equatable, Sendable {
  struct View: Equatable, Sendable {
    var name: String
    var frame: CGRect
  }

  struct Recognizer: Equatable, Sendable {
    /// Index of the view in `chain` it's attached to; `nil` for the window.
    var owner: Int?
    var name: String
    var isEnabled = true
    /// Distinct states in the order seen, `possible` first.
    var states: [String] = ["possible"]
    /// For a Liquid Glass interactive (flex) recognizer, the frame of the
    /// glass it tracks, in window coordinates.
    var tracks: CGRect?

    var isQuiet: Bool { states == ["possible"] && tracks == nil }
  }

  var start: CGPoint
  var end: CGPoint?
  var durationMilliseconds: Double
  var hit: String?
  var chain: [View]
  var recognizers: [Recognizer]
  var transcriptOffsetDelta: CGFloat?
  var composerFocused: Bool
  /// The message field's frame in window coordinates.
  var composerFrame: CGRect?
  var keyboardFrame: CGRect?
  /// Touches skipped by the throttle since the previous record.
  var dropped = 0
}

nonisolated enum TouchProbeFormat {
  static let maximumChain = 16
  static let maximumRecognizers = 64
  static let maximumLength = 3_000

  /// `_UIHostingView<ModifiedContent<…>>` → `_UIHostingView<SessionView>` when
  /// the root names a screen, otherwise `_UIHostingView`; module prefixes go.
  static func typeName(_ name: String) -> String {
    let base = name.split(separator: "<", maxSplits: 1).first.map(String.init) ?? name
    let short = base.split(separator: ".").last.map(String.init) ?? base
    if name.contains("<SessionView>") { return short + "<SessionView>" }
    return short
  }

  static func frame(_ rect: CGRect) -> String {
    String(format: "(%.0f,%.0f %.0fx%.0f)", rect.minX, rect.minY, rect.width, rect.height)
  }

  static func point(_ point: CGPoint) -> String {
    String(format: "(%.0f,%.0f)", point.x, point.y)
  }

  static func stateName(_ state: UIGestureRecognizer.State) -> String {
    switch state {
    case .possible: "possible"
    case .began: "began"
    case .changed: "changed"
    case .ended: "ended"
    case .cancelled: "cancelled"
    case .failed: "failed"
    @unknown default: "unknown"
    }
  }

  /// One line for the diagnostics timeline, at most `maximumLength` characters.
  static func summary(_ record: TouchProbeRecord) -> String {
    var parts = ["at=\(point(record.start))"]
    if let end = record.end { parts.append("to=\(point(end))") }
    parts.append(String(format: "%.0fms", record.durationMilliseconds))
    if let delta = record.transcriptOffsetDelta {
      parts.append(String(format: "transcriptMoved=%.1f", delta))
    } else {
      parts.append("transcriptMoved=n/a")
    }
    parts.append("composer=\(record.composerFocused ? "focused" : "unfocused")\(record.composerFrame.map(frame) ?? "")")
    parts.append("keyboard=\(record.keyboardFrame.map(frame) ?? "hidden")")
    if record.dropped > 0 { parts.append("dropped=\(record.dropped)") }
    parts.append("hit=\(record.hit ?? "nil")")
    let chain = record.chain.prefix(maximumChain).enumerated().map { index, view in "\(index):\(view.name)\(frame(view.frame))" }
    parts.append("chain=" + chain.joined(separator: ">"))
    let recognizers = record.recognizers.prefix(maximumRecognizers)
    let active = recognizers.filter { !$0.isQuiet }.map { recognizer in
      var text = "\(recognizer.owner.map { "\($0)" } ?? "w"):\(recognizer.name)=\(recognizer.states.joined(separator: ">"))"
      if !recognizer.isEnabled { text += "{off}" }
      if let tracks = recognizer.tracks { text += "@\(frame(tracks))" }
      return text
    }
    parts.append("gestures=" + (active.isEmpty ? "none" : active.joined(separator: ",")))
    var quiet: [(String, Int)] = []
    for recognizer in recognizers where recognizer.isQuiet {
      if let index = quiet.firstIndex(where: { $0.0 == recognizer.name }) { quiet[index].1 += 1 } else { quiet.append((recognizer.name, 1)) }
    }
    if !quiet.isEmpty {
      parts.append("quiet=" + quiet.map { $0.1 > 1 ? "\($0.0)×\($0.1)" : $0.0 }.joined(separator: ","))
    }
    let text = parts.joined(separator: " ")
    guard text.count > maximumLength else { return text }
    return String(text.prefix(maximumLength - 1)) + "…"
  }
}

/// A token bucket: `capacity` touches at once, then `perSecond`.
nonisolated struct TouchProbeThrottle: Equatable, Sendable {
  var capacity: Double = 30
  var perSecond: Double = 1
  private(set) var tokens: Double = 30
  private(set) var last: TimeInterval?
  /// Touches refused since the last one taken.
  private(set) var dropped = 0

  init(capacity: Double = 30, perSecond: Double = 1) {
    self.capacity = capacity
    self.perSecond = perSecond
    tokens = capacity
  }

  /// Whether a touch at `now` is recorded; on success, how many were dropped before it.
  /// Expensive exclusions run only when the bucket has room; exempt touches
  /// do not consume a token or clear the dropped count.
  mutating func take(now: TimeInterval, unless excluded: () -> Bool = { false }) -> Int? {
    if let last { tokens = min(capacity, tokens + max(0, now - last) * perSecond) }
    last = now
    guard tokens >= 1 else {
      dropped += 1
      return nil
    }
    guard !excluded() else { return nil }
    tokens -= 1
    defer { dropped = 0 }
    return dropped
  }
}

/// Touch Probe (Settings › Developer, Debug and TestFlight only):
/// while on, a pass-through recognizer on each window records every touch on
/// the session screen into the diagnostics timeline, for gesture conflicts
/// that only show on a phone. The cheap blocker check stays on in internal builds.
@MainActor
enum TouchProbe {
  static var isAvailable: Bool { InternalBuild.isEnabled && !isTesting }

  /// At launch: turns the probe on if it was left on.
  static func startIfEnabled() {
    @Shared(.touchProbe) var enabled
    setEnabled(enabled)
  }

  static func setEnabled(_ on: Bool) {
    guard isAvailable else { return }
    TouchProbeRuntime.shared.install()
    TouchProbeRuntime.shared.recordsEveryTouch = on
  }

  static var isActive: Bool { TouchProbeRuntime.shared.recordsEveryTouch }

  static func registerTranscript(_ controller: TranscriptListViewController) {
    TouchProbeRuntime.shared.safety.register(controller)
  }

  /// A transcript's page or session changed: catchers the safety net
  /// released over the old one take touches again, and the touch-recovery
  /// sampler watches the switch settle.
  static func transcriptPageChanged(reason: String) {
    let safety = TouchProbeRuntime.shared.safety
    safety.restoreCatchers(reason: reason)
    safety.touchRecovery.arm()
  }
}

@MainActor
private final class TouchProbeRuntime: NSObject, UIGestureRecognizerDelegate {
  fileprivate static let shared = TouchProbeRuntime()

  private var recognizers: [ObjectIdentifier: TouchProbeRecognizer] = [:]
  private var observers: [NSObjectProtocol] = []
  private var throttle = TouchProbeThrottle()
  private var keyboardFrameInScreen: CGRect?
  private weak var composer: UITextView?
  private var composerFocused = false
  private var touch: Touch?
  var recordsEveryTouch = false {
    didSet { if !recordsEveryTouch { finishTouch(end: nil) } }
  }
  let safety = TranscriptTouchSafety()

  private struct Touch {
    var startTime: TimeInterval
    var start: CGPoint
    var end: CGPoint?
    var dropped: Int
    var hit: String?
    var chain: [TouchProbeRecord.View]
    var watched: [(recognizer: UIGestureRecognizer, entry: TouchProbeRecord.Recognizer)]
    weak var transcript: UIScrollView?
    var startOffset: CGFloat?
    var composerFocused: Bool
    var composerFrame: CGRect?
    var keyboardFrame: CGRect?
  }

  var isInstalled: Bool { !observers.isEmpty }

  func install() {
    guard !isInstalled else { return }
    let center = NotificationCenter.default
    observers = [
      center.addObserver(forName: UIWindow.didBecomeVisibleNotification, object: nil, queue: .main) { [weak self] note in
        guard let window = note.object as? UIWindow else { return }
        MainActor.assumeIsolated { self?.attach(to: window) }
      },
      center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
        let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        MainActor.assumeIsolated { self?.keyboardFrameInScreen = frame }
      },
      center.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.keyboardFrameInScreen = nil }
      },
      center.addObserver(forName: UITextView.textDidBeginEditingNotification, object: nil, queue: .main) { [weak self] note in
        guard let view = note.object as? ImagePasteTextView else { return }
        MainActor.assumeIsolated {
          self?.composer = view
          self?.composerFocused = true
        }
      },
      center.addObserver(forName: UITextView.textDidEndEditingNotification, object: nil, queue: .main) { [weak self] note in
        guard note.object is ImagePasteTextView else { return }
        MainActor.assumeIsolated { self?.composerFocused = false }
      },
    ]
    for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
      scene.windows.forEach(attach)
    }
    AppLog.app.notice("transcript_touch_watch installed")
  }

  private func attach(to window: UIWindow) {
    recognizers = recognizers.filter { $0.value.view != nil }
    let id = ObjectIdentifier(window)
    guard recognizers[id]?.view !== window else { return }
    let recognizer = TouchProbeRecognizer(runtime: self)
    recognizer.cancelsTouchesInView = false
    recognizer.delaysTouchesBegan = false
    recognizer.delaysTouchesEnded = false
    recognizer.delegate = self
    window.addGestureRecognizer(recognizer)
    recognizers[id] = recognizer
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
    true
  }

  /// Returns whether the touch is followed: touches on the session screen
  /// when recording, and any in a transcript's viewport for the safety net.
  fileprivate func began(at point: CGPoint, hit: UIView?, in window: UIWindow, time: TimeInterval, recognizers: [UIGestureRecognizer]?) -> Bool {
    finishTouch(end: nil)
    let guarded = safety.began(at: point, hit: hit, in: window, time: time, recognizers: recognizers)
    return record(at: point, hit: hit, in: window, time: time) || guarded
  }

  private func record(at point: CGPoint, hit: UIView?, in window: UIWindow, time: TimeInterval) -> Bool {
    guard recordsEveryTouch, DiagnosticsRecorder.shared.isEnabled, let hit else { return false }
    var chain: [TouchProbeRecord.View] = []
    var watched: [(UIGestureRecognizer, TouchProbeRecord.Recognizer)] = []
    var transcript: UIScrollView?
    var onSession = false
    var view: UIView? = hit
    while let current = view {
      let fullName = String(describing: type(of: current))
      if current is TranscriptCollectionView {
        onSession = true
        if transcript == nil { transcript = current as? UIScrollView }
      }
      if fullName.contains("<SessionView>") { onSession = true }
      if !(current is UIWindow) {
        let index = chain.count
        chain.append(.init(name: TouchProbeFormat.typeName(fullName), frame: current.convert(current.bounds, to: window)))
        for recognizer in current.gestureRecognizers ?? [] where !(recognizer is TouchProbeRecognizer) {
          watched.append((recognizer, entry(for: recognizer, owner: index, in: window)))
        }
      }
      view = current.superview
    }
    guard onSession else { return false }
    for recognizer in window.gestureRecognizers ?? [] where !(recognizer is TouchProbeRecognizer) {
      watched.append((recognizer, entry(for: recognizer, owner: nil, in: window)))
    }
    guard let dropped = throttle.take(now: time) else { return false }
    watched = Array(watched.prefix(TouchProbeFormat.maximumRecognizers))
    for (recognizer, _) in watched { recognizer.addTarget(self, action: #selector(recognizerChanged(_:))) }
    touch = Touch(
      startTime: time, start: point, dropped: dropped,
      hit: TouchProbeFormat.typeName(String(describing: type(of: hit))),
      chain: Array(chain.prefix(TouchProbeFormat.maximumChain)), watched: watched,
      transcript: transcript, startOffset: transcript?.contentOffset.y,
      composerFocused: composerFocused,
      composerFrame: composer.flatMap { $0.window === window ? $0.convert($0.bounds, to: window) : nil },
      keyboardFrame: keyboardFrameInScreen.map { window.convert($0, from: window.screen.coordinateSpace) }
    )
    return true
  }

  /// Returns whether the touch is still followed: while it's recorded, or
  /// while the safety net's drag could still end dead.
  fileprivate func moved(_ touch: UITouch, in window: UIWindow, samplesStates: Bool) -> Bool {
    let guarded = safety.moved(to: touch.location(in: window), in: window, recognizers: touch.gestureRecognizers?.filter { !($0 is TouchProbeRecognizer) })
    if samplesStates { sampleStates() }
    return guarded || self.touch != nil
  }

  fileprivate func ended(at point: CGPoint?, in window: UIWindow, cancelled: Bool, time: TimeInterval) {
    safety.ended(at: point, in: window, cancelled: cancelled, time: time)
    guard touch != nil else { return }
    sampleStates()
    touch?.end = point
    finishTouch(end: time)
  }

  private func entry(for recognizer: UIGestureRecognizer, owner: Int?, in window: UIWindow) -> TouchProbeRecord.Recognizer {
    let fullName = String(describing: type(of: recognizer))
    var entry = TouchProbeRecord.Recognizer(owner: owner, name: TouchProbeFormat.typeName(fullName), isEnabled: recognizer.isEnabled)
    if fullName.contains("Flex"), let glass = (recognizer.delegate as? UIInteraction)?.view, glass.window === window {
      entry.tracks = glass.convert(glass.bounds, to: window)
    }
    return entry
  }

  @objc private func recognizerChanged(_ recognizer: UIGestureRecognizer) { note(recognizer) }

  private func sampleStates() {
    guard let watched = touch?.watched else { return }
    for (recognizer, _) in watched { note(recognizer) }
  }

  private func note(_ recognizer: UIGestureRecognizer) {
    guard let index = touch?.watched.firstIndex(where: { $0.recognizer === recognizer }) else { return }
    // A recognizer resets to possible once the touch is over; only real moves count.
    guard recognizer.state != .possible else { return }
    let state = Self.name(recognizer.state)
    if touch?.watched[index].entry.states.last != state { touch?.watched[index].entry.states.append(state) }
  }

  private func finishTouch(end: TimeInterval?) {
    guard let touch else { return }
    self.touch = nil
    for (recognizer, _) in touch.watched { recognizer.removeTarget(self, action: #selector(recognizerChanged(_:))) }
    guard let end else { return }
    let delta = touch.transcript.flatMap { scroll in touch.startOffset.map { scroll.contentOffset.y - $0 } }
    let record = TouchProbeRecord(
      start: touch.start, end: touch.end, durationMilliseconds: max(0, end - touch.startTime) * 1_000,
      hit: touch.hit, chain: touch.chain, recognizers: touch.watched.map(\.entry),
      transcriptOffsetDelta: delta, composerFocused: touch.composerFocused,
      composerFrame: touch.composerFrame, keyboardFrame: touch.keyboardFrame, dropped: touch.dropped
    )
    DiagnosticsRecorder.shared.recordTouch(TouchProbeFormat.summary(record))
  }

  private static func name(_ state: UIGestureRecognizer.State) -> String {
    switch state {
    case .possible: "possible"
    case .began: "began"
    case .changed: "changed"
    case .ended: "ended"
    case .cancelled: "cancelled"
    case .failed: "failed"
    @unknown default: "unknown"
    }
  }
}

/// Never recognizes and never delays or cancels touches; it only watches.
@MainActor
private final class TouchProbeRecognizer: UIGestureRecognizer {
  private weak var runtime: TouchProbeRuntime?
  private var following = false
  /// Recognizer states are sampled on the first few moves only.
  private var moves = 0

  init(runtime: TouchProbeRuntime) {
    self.runtime = runtime
    super.init(target: nil, action: nil)
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    super.touchesBegan(touches, with: event)
    guard numberOfTouches == 1, let touch = touches.first, let window = view as? UIWindow else {
      // A second finger makes it a pinch or a two-finger gesture, not a drag.
      if following, let window = view as? UIWindow { runtime?.ended(at: nil, in: window, cancelled: true, time: event.timestamp) }
      following = false
      state = .failed
      return
    }
    moves = 0
    following = runtime?.began(
      at: touch.location(in: window), hit: touch.view, in: window, time: touch.timestamp,
      recognizers: touch.gestureRecognizers?.filter { !($0 is TouchProbeRecognizer) }
    ) == true
    if !following { state = .failed }
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
    super.touchesMoved(touches, with: event)
    moves += 1
    guard following, let touch = touches.first, let window = view as? UIWindow else { return }
    // A touch nothing follows any more (a scroll the list took) leaves
    // every gesture's arbitration for the rest of its moves.
    if runtime?.moved(touch, in: window, samplesStates: moves <= 6) != true {
      following = false
      state = .failed
    }
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
    super.touchesEnded(touches, with: event)
    finish(touches, event: event, cancelled: false)
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
    super.touchesCancelled(touches, with: event)
    finish(touches, event: event, cancelled: true)
  }

  override func reset() {
    super.reset()
    following = false
    moves = 0
  }

  private func finish(_ touches: Set<UITouch>, event: UIEvent, cancelled: Bool) {
    if following, let window = view as? UIWindow {
      runtime?.ended(at: touches.first?.location(in: window), in: window, cancelled: cancelled, time: touches.first?.timestamp ?? event.timestamp)
    }
    following = false
    state = .failed
  }
}
