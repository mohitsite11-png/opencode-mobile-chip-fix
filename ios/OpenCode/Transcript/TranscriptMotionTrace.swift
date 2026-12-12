import QuartzCore
import Synchronization
import UIKit

@MainActor
protocol TranscriptMotionTraceSource: AnyObject {
  var motionProbe: TranscriptMotionTrace.Probe? { get }
}

/// What the reader sees of the transcript, every display frame, for the motion
/// audit (`-lab-motion-trace`, `MotionAuditTests`) and live in-app
/// `MotionWatch` (Developer Mode → Motion Watch). Each frame records the
/// visible rows as drawn (their top and height on the list's screen, and
/// their opacity, from presentation layers, so entrances, growth and
/// UIKit's own animations count), the content offset and insets, whether a
/// finger or its deceleration moves the list, and which of the list's
/// motions are running. Snapshot applies and the session's first content
/// frame are attached to the frame after them as events.
///
/// Only frames that differ from the last one recorded are kept; `dn` counts
/// the display frames since the previous callback, so a hitch isn't read as
/// a jump. In `-lab-motion-trace` mode frames are posted to the lab as
/// `motion_trace` marks in chunks; in `MotionWatch` mode the display link
/// pauses once the transcript and drawer have been still for 1.2 s, and
/// wakes before the next snapshot apply, scroll, drawer move, or sheet.
@MainActor
final class TranscriptMotionTrace {
  nonisolated static let isLabTraceEnabled: Bool = {
#if DEBUG
    ProcessInfo.processInfo.arguments.contains("-lab-motion-trace")
#else
    false
#endif
  }()

  private nonisolated static let playgroundActive = Atomic<Bool>(false)
  private nonisolated static let activeFlag = Atomic<Bool>(isLabTraceEnabled || MotionWatch.shared.isActive)

  /// Single relaxed atomic load: zero cost when both `-lab-motion-trace` and
  /// `MotionWatch` are off.
  nonisolated static var isActive: Bool { activeFlag.load(ordering: .relaxed) }
  nonisolated static var isEnabled: Bool { isActive }

  nonisolated static func refreshActiveFlag() {
    let active = isLabTraceEnabled || MotionWatch.shared.isActive || playgroundActive.load(ordering: .relaxed)
    activeFlag.store(active, ordering: .relaxed)
    if Thread.isMainThread {
      MainActor.assumeIsolated { shared.activeChanged() }
    } else {
      DispatchQueue.main.async { shared.activeChanged() }
    }
  }

  static let shared = TranscriptMotionTrace()

  struct Row {
    var id: String
    /// The row's kind (`user`, `tools`, `markdown`, `pending`, `working`, …).
    var kind: String
    /// The message ID the row shows, for user and pending rows: two rows with
    /// one key show one message twice.
    var key: String?
    var cell: UICollectionViewCell
  }

  struct Probe {
    var sessionID: String?
    var scrollView: UIScrollView
    var rows: [Row]
    /// The list's running motions: the follower's kind, growth, a send
    /// flight, a disclosure, a promotion, the keyboard.
    var motions: [String]
    /// `opening` before the first content frame, `settle` while the
    /// opening settle lands arrivals, else `live`.
    var phase: String
    var reduceMotion: Bool
    var browsing: Bool
    var trailingSpace: CGFloat
    /// The view whose drawn top is the composer's (`ComposerTopEdge`).
    var composerTop: UIView? = nil
  }

  private weak var source: (any TranscriptMotionTraceSource)?
  private var playgroundWatcher: MotionWatch?
  private(set) var playgroundFrameCount = 0
  private(set) var isCapturingScenario = false
  private var capturedFrames: [MotionFrame] = []
  private var link: CADisplayLink?
  /// Ticks skipped in a row because an update hadn't been committed yet.
  private var uncommittedTicks = 0
  private var callback = 0
  /// Every recorded frame's number, so a lost post shows as a gap.
  private var sequence = 0
  private var lastTimestamp: CFTimeInterval = 0
  private var lastPeriod: CFTimeInterval = 0
  private var lastActivityTimestamp: CFTimeInterval = 0
  private var lastRecordedWallMs = 0
  private var lastCardX: Double?
  private var isDrawerMoving = false
  private var lastKey: String?
  private var events: [[String: Any]] = []
  private var pending: [[String: Any]] = []
  private var pendingBytes = 0
  private var lastPost: CFTimeInterval = 0
  /// One per launch, so a test tells a cold launch's frames from the last run's.
  private let launch = String(UUID().uuidString.prefix(8))
#if PERF
  /// The last frame scanned, without its clock: an unchanged tick is skipped.
  private var lastContent: MotionFrame?
  private var perfTally = PerfMotionTally()
#endif

  func setPlaygroundWatch(_ watcher: MotionWatch?) {
    playgroundWatcher = watcher
    playgroundFrameCount = 0
    Self.playgroundActive.store(watcher != nil, ordering: .relaxed)
    Self.refreshActiveFlag()
  }

  func resetPlaygroundCount() {
    playgroundFrameCount = 0
    playgroundWatcher?.clear()
  }

  /// Starts recording a full contiguous frame trace for a deterministic scenario capture.
  func beginCapture() {
    isCapturingScenario = true
    capturedFrames.removeAll(keepingCapacity: true)
    lastKey = nil
    ensureLinkRunning()
  }

  /// Stops scenario capture and returns all recorded frames in order.
  func endCapture() -> [MotionFrame] {
    isCapturingScenario = false
    let recorded = capturedFrames
    capturedFrames.removeAll(keepingCapacity: false)
    return recorded
  }

  /// The list on screen now; a newer one replaces it. Stores a weak reference
  /// with zero allocation so turning Motion Watch on in Settings immediately
  /// watches the open transcript on return.
  func attach(_ source: any TranscriptMotionTraceSource) {
    self.source = source
    guard Self.isActive else { return }
    note("attach", [:])
    ensureLinkRunning()
  }

  func detach(_ source: any TranscriptMotionTraceSource) {
    guard self.source === source else { return }
    isDrawerMoving = false
    if Self.isActive {
      note("detach", [:])
      let settleMs = Int(Date().timeIntervalSince1970 * 1000) + MotionWatch.postWindowMilliseconds
      MotionWatch.shared.settle(atWallMs: settleMs)
      playgroundWatcher?.settle(atWallMs: settleMs)
    }
    self.source = nil
#if PERF
    perfTally.post(atWallMs: Int(Date().timeIntervalSince1970 * 1000), resting: false)
#endif
    if !Self.isLabTraceEnabled {
      link?.invalidate()
      link = nil
    }
  }

  /// Called right before a snapshot or disclosure mutates the list. If the
  /// display link was paused while idle in `MotionWatch` mode, samples the
  /// current resting state first so `MotionAuditDetector` compares the post-
  /// change frame against the exact pre-change rest pose.
  func willChange() {
    guard Self.isActive else { return }
    if link == nil || link?.isPaused == true {
      sampleRestingBaselineBeforeWake()
    }
    ensureLinkRunning()
  }

  /// A sheet starts arriving or leaving over the transcript: nothing in the
  /// list moves, so this is what wakes a paused link to watch it.
  static func sheetWillMove() {
    guard isActive else { return }
    shared.willChange()
  }

  /// Wakes the display link when scrolling, a motion link, or a disclosure starts.
  func wake() {
    guard Self.isActive else { return }
    ensureLinkRunning()
  }

  /// Tracks when the session drawer starts or finishes moving the card.
  func noteDrawerMoving(_ moving: Bool) {
    guard Self.isActive else { return }
    if moving, !isDrawerMoving {
      if link == nil || link?.isPaused == true {
        sampleRestingBaselineBeforeWake()
      }
      isDrawerMoving = true
      ensureLinkRunning()
    } else if !moving, isDrawerMoving {
      isDrawerMoving = false
      lastActivityTimestamp = CACurrentMediaTime()
    }
  }

  /// An event (an apply, the first content frame, a landing) for the next frame.
  func note(_ name: String, _ values: [String: Any]) {
    guard Self.isActive else { return }
    var event = values
    event["n"] = name
    events.append(event)
    ensureLinkRunning()
  }

  private func activeChanged() {
    if Self.isActive {
      guard source != nil else { return }
      lastKey = nil
#if PERF
      lastContent = nil
#endif
      note("attach", [:])
      ensureLinkRunning()
    } else {
      isDrawerMoving = false
      link?.invalidate()
      link = nil
      events.removeAll(keepingCapacity: false)
      pending.removeAll(keepingCapacity: false)
      pendingBytes = 0
      lastKey = nil
#if PERF
      lastContent = nil
#endif
    }
  }

  private func ensureLinkRunning() {
    let now = CACurrentMediaTime()
    lastActivityTimestamp = now
    if let link {
      if link.isPaused {
        lastTimestamp = now
        link.isPaused = false
      }
      return
    }
    guard source != nil else { return }
    lastTimestamp = now
    lastPeriod = 0
    let link = DisplayLinkTarget.link { [weak self] link in self?.tick(link) }
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    self.link = link
  }

  private func sampleRestingBaselineBeforeWake() {
    guard !Self.isLabTraceEnabled, MotionWatch.shared.isActive || playgroundWatcher != nil else { return }
    let nowMs = Int(Date().timeIntervalSince1970 * 1000)
    guard nowMs - lastRecordedWallMs > 80,
          let probe = source?.motionProbe, let window = probe.scrollView.window else { return }
#if PERF
    callback += 1
    sequence += 1
    lastRecordedWallMs = nowMs
    let content = capture(probe: probe, window: window).frame
    lastContent = content
    perfTally.observe(atWallMs: nowMs)
    perfIngest(content, index: callback, elapsed: 1, periodMs: lastPeriod * 1_000.0, wall: nowMs)
    return
#else
    let (frameDict, _) = captureFrameDictionary(probe: probe, window: window)
    callback += 1
    sequence += 1
    var raw = frameDict
    raw["f"] = callback
    raw["q"] = sequence
    raw["dn"] = 1
    raw["w"] = nowMs
    raw["L"] = launch
    lastRecordedWallMs = nowMs
    if let motionFrame = MotionFrame(raw) {
      if MotionWatch.shared.isActive {
        MotionWatch.shared.ingest(motionFrame)
      }
      if let playgroundWatcher {
        playgroundFrameCount += 1
        playgroundWatcher.ingest(motionFrame, forcedActive: true)
      }
    }
#endif
  }

  /// What one frame shows, typed: rows as drawn, chrome boxes, the list's
  /// geometry. The lab trace serializes it; PERF feeds it to the detector.
  private struct Capture {
    var frame: MotionFrame
    /// Rows whose cells were never committed: not on screen yet.
    var undrawn: Int
    /// The animation time scale when it isn't 1, as the lab trace writes it.
    var scale: Double?
  }

  private func capture(probe: Probe, window: UIWindow) -> Capture {
    let list = probe.scrollView
    let listLayer = list.layer.presentation() ?? list.layer
    let listTop = Self.screen(list.layer, in: window.layer)?.y ?? 0
    let listX = Self.screenX(list.layer, in: window.layer) ?? 0
    var rows: [MotionFrame.Row] = []
    var growthFades: [String: Double] = [:]
    var undrawn = 0
    for row in probe.rows {
      // A cell never committed has no presentation yet: it isn't on screen.
      guard row.cell.layer.presentation() != nil else {
        undrawn += 1
        continue
      }
      let content = row.cell.contentView.layer
      guard let drawn = Self.screen(content, in: window.layer) else { continue }
      let cell = row.cell.layer.presentation() ?? row.cell.layer
      var height = cell.bounds.height
      if let mask = row.cell.mask { height = min(height, (mask.layer.presentation() ?? mask.layer).frame.maxY) }
      let animated = !(row.cell.layer.animationKeys() ?? []).isEmpty || !(content.animationKeys() ?? []).isEmpty
      rows.append(MotionFrame.Row(
        id: row.id, y: Self.round(drawn.y - listTop), h: Self.round(height), alpha: Self.round(drawn.alpha, 100),
        kind: row.kind, animated: animated, key: row.key
      ))
      if let hosting = row.cell as? TranscriptHostingCell, hosting.hasGrowthMask {
        growthFades[row.id] = Self.round(hosting.drawnGrowthFade)
      }
    }
    // A drag borrowed from a control over the list is the reader's too.
    let gesture = list.isTracking || list.isDragging || list.isDecelerating || probe.motions.contains("drag")
    var motions = probe.motions
    if isDrawerMoving, !motions.contains("drawer") { motions.append("drawer") }
    let insetTop = Self.round(list.adjustedContentInset.top)
    let insetBottom = Self.round(list.adjustedContentInset.bottom)
    let viewHeight = Self.round(list.bounds.height)
    let viewWidth = Self.round(list.bounds.width)
    let cardX = Self.round(listX)
    var boxes: [MotionFrame.Box] = []
    if insetTop > 0 {
      boxes.append(MotionFrame.Box(id: "session-header", kind: "header", x: cardX, y: 0, w: viewWidth, h: insetTop, alpha: 1))
    }
    if insetBottom > 0 {
      boxes.append(MotionFrame.Box(
        id: "session-composer", kind: "composer", x: cardX, y: max(0, viewHeight - insetBottom), w: viewWidth, h: insetBottom, alpha: 1
      ))
    }
    if cardX > 0.5 {
      boxes.append(MotionFrame.Box(id: "session-drawer", kind: "drawer", x: 0, y: 0, w: cardX, h: viewHeight, alpha: 1))
    }
    // Image Previews' tiles (each sits on its marker), by a hash of their
    // place: never a path. Drawn frames, so the audit sees one move or pop.
    for marker in AgentImageVisibility.shared.markerViews where marker.window === window && marker.isDescendant(of: list) && marker.bounds.height > 0.5 {
      guard let id = marker.sighting?.mediaID, let drawn = Self.screen(marker.layer, in: window.layer),
            let x = Self.screenX(marker.layer, in: window.layer) else { continue }
      var hash: UInt32 = 2166136261
      for byte in id.utf8 { hash = (hash ^ UInt32(byte)) &* 16777619 }
      boxes.append(MotionFrame.Box(
        id: "img-\(String(hash, radix: 36))", kind: "image", x: Self.round(x - listX), y: Self.round(drawn.y - listTop),
        w: Self.round(marker.bounds.width), h: Self.round(marker.bounds.height), alpha: Self.round(drawn.alpha, 100)
      ))
    }
    let scale = AnimationTimeScale.shared.scale
    let scaled = abs(scale - 1.0) > 1e-4 ? Self.round(CGFloat(scale), 100) : nil
    var frame = MotionFrame(
      launch: launch, index: 0, sequence: 0, elapsed: 1, wall: 0,
      offset: Self.round(listLayer.bounds.minY), insetTop: insetTop, insetBottom: insetBottom,
      contentHeight: Self.round(list.contentSize.height), height: viewHeight, cardX: cardX, width: viewWidth,
      gesture: gesture, motions: motions, phase: probe.phase, reduceMotion: probe.reduceMotion,
      browsing: probe.browsing, trailingSpace: Self.round(probe.trailingSpace),
      timeScale: scaled.map { $0 > 0 ? $0 : 1.0 } ?? 1.0,
      session: probe.sessionID ?? "", rows: rows, boxes: boxes, events: []
    )
    frame.growthFades = growthFades
    if let composer = probe.composerTop, composer.window === window, let drawn = Self.screen(composer.layer, in: window.layer) {
      frame.composerTop = Self.round(drawn.y - listTop)
    }
    return Capture(frame: frame, undrawn: undrawn, scale: scaled)
  }

  /// The lab trace's wire form of a capture, and a key that describes an
  /// unchanged frame the same way.
  private func captureFrameDictionary(probe: Probe, window: UIWindow) -> (frame: [String: Any], key: String) {
    let captured = capture(probe: probe, window: window)
    let typed = captured.frame
    let rows: [[Any]] = typed.rows.map { row in
      var values: [Any] = [row.id, row.y, row.h, row.alpha, row.kind, row.animated ? 1 : 0]
      if let key = row.key { values.append(key) }
      return values
    }
    let boxes: [[Any]] = typed.boxes.map { [$0.id, $0.kind, $0.x, $0.y, $0.w, $0.h, $0.alpha] }
    var frame: [String: Any] = [
      "o": typed.offset,
      "it": typed.insetTop,
      "ib": typed.insetBottom,
      "ch": typed.contentHeight,
      "vh": typed.height,
      "vx": typed.cardX,
      "vw": typed.width,
      "g": typed.gesture ? 1 : 0,
      "m": typed.motions.joined(separator: ","),
      "p": typed.phase,
      "rm": typed.reduceMotion ? 1 : 0,
      "b": typed.browsing ? 1 : 0,
      "ts": typed.trailingSpace,
      "s": typed.session,
      "r": rows,
      "bx": boxes,
    ]
    if captured.undrawn > 0 { frame["ud"] = captured.undrawn }
    // Each growing row's soft edge (pt), so the audit sees it widen or vanish.
    if !typed.growthFades.isEmpty { frame["gm"] = typed.growthFades }
    if let composerTop = typed.composerTop { frame["ct"] = composerTop }
    if let scale = captured.scale { frame["sc"] = scale }
    // Fixed order, so an unchanged frame describes itself the same way.
    let key = String(describing: [frame["o"]!, frame["it"]!, frame["ib"]!, frame["ch"]!, frame["vh"]!, frame["vx"]!, frame["g"]!, frame["m"]!, frame["p"]!, frame["s"]!, frame["b"]!, frame["ts"]!, frame["ct"] ?? -1, rows, typed.growthFades.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }])
    return (frame, key)
  }

  private func tick(_ link: CADisplayLink) {
    guard Self.isActive else {
      self.link?.invalidate()
      self.link = nil
      return
    }
    callback += 1
    let nextPeriod = max(1.0 / 240.0, link.targetTimestamp - link.timestamp)
    let period = lastPeriod > 0 ? lastPeriod : nextPeriod
    let frames = lastTimestamp > 0 ? max(1, Int(((link.timestamp - lastTimestamp) / period).rounded())) : 1
    lastTimestamp = link.timestamp
    lastPeriod = nextPeriod
    guard let probe = source?.motionProbe, let window = probe.scrollView.window else {
      flushIfDue(link.timestamp)
      pauseIfIdle(at: link.timestamp, activelyMoving: false)
      return
    }
#if PERF
    perfTick(link, frames: frames, periodMs: period * 1_000.0, probe: probe, window: window)
#else
    recordTick(link, frames: frames, periodMs: period * 1_000.0, probe: probe, window: window)
#endif
  }

  private func recordTick(_ link: CADisplayLink, frames: Int, periodMs: Double, probe: Probe, window: UIWindow) {
    let (baseFrame, key) = captureFrameDictionary(probe: probe, window: window)
    // A tick can run in the same run-loop pass as an update, before Core
    // Animation commits it: rows it inserted aren't on screen yet while rows
    // it removed already left the model, and new rows would be measured
    // against the list's last drawn offset (a session's first rows read as a
    // 231 pt jump the screen never drew). The screen still shows the last
    // recorded frame, so this tick is skipped; its events wait for the next.
    if baseFrame["ud"] != nil, uncommittedTicks < 2 {
      uncommittedTicks += 1
      flushIfDue(link.timestamp)
      return
    }
    uncommittedTicks = 0
    var frame = baseFrame
    let cardX = (frame["vx"] as? Double) ?? 0
    let cardMoved = lastCardX.map { abs($0 - cardX) > 0.1 } ?? false
    lastCardX = cardX
    let gesture = (frame["g"] as? Int) == 1
    // Note: an empty draft stays in `opening`, which is not active motion;
    // `settle` is the bounded opening-settle window after first layout.
    let activelyMoving = !probe.motions.isEmpty || gesture || isDrawerMoving || cardMoved || probe.phase == "settle"
    if activelyMoving { lastActivityTimestamp = link.timestamp }

    guard key != lastKey || !events.isEmpty || isCapturingScenario else {
      flushIfDue(link.timestamp)
      pauseIfIdle(at: link.timestamp, activelyMoving: activelyMoving)
      return
    }
    lastKey = key
    lastActivityTimestamp = link.timestamp
    frame["f"] = callback
    sequence += 1
    frame["q"] = sequence
    frame["dn"] = frames
    frame["dp"] = (periodMs * 100).rounded() / 100
    let nowMs = Int(Date().timeIntervalSince1970 * 1000)
    frame["w"] = nowMs
    lastRecordedWallMs = nowMs
    frame["L"] = launch
    if !events.isEmpty {
      frame["e"] = events
      events = []
    }
    if let motionFrame = MotionFrame(frame) {
      if isCapturingScenario, capturedFrames.count < 4_800 {
        capturedFrames.append(motionFrame)
      }
      if MotionWatch.shared.isActive {
        MotionWatch.shared.ingest(motionFrame)
      }
      if let playgroundWatcher {
        playgroundFrameCount += 1
        playgroundWatcher.ingest(motionFrame, forcedActive: true)
      }
    }
    if Self.isLabTraceEnabled {
      pending.append(frame)
      pendingBytes += key.utf8.count + 80
      flushIfDue(link.timestamp)
    }
  }

#if PERF
  /// PERF's smoothness suite: typed frames straight to the detector, with no
  /// wire form and no capture buffer; only changed frames are scanned.
  private func perfTick(_ link: CADisplayLink, frames: Int, periodMs: Double, probe: Probe, window: UIWindow) {
    let captured = capture(probe: probe, window: window)
    // The same uncommitted-update skip as `recordTick`.
    if captured.undrawn > 0, uncommittedTicks < 2 {
      uncommittedTicks += 1
      return
    }
    uncommittedTicks = 0
    let nowMs = Int(Date().timeIntervalSince1970 * 1000)
    perfTally.observe(atWallMs: nowMs)
    let content = captured.frame
    let cardMoved = lastCardX.map { abs($0 - content.cardX) > 0.1 } ?? false
    lastCardX = content.cardX
    let activelyMoving = !probe.motions.isEmpty || content.gesture || isDrawerMoving || cardMoved || probe.phase == "settle"
    if activelyMoving { lastActivityTimestamp = link.timestamp }
    guard content != lastContent || !events.isEmpty else {
      perfTally.postIfDue(atWallMs: nowMs)
      pauseIfIdle(at: link.timestamp, activelyMoving: activelyMoving)
      return
    }
    lastContent = content
    lastActivityTimestamp = link.timestamp
    sequence += 1
    lastRecordedWallMs = nowMs
    perfIngest(content, index: callback, elapsed: frames, periodMs: periodMs, wall: nowMs)
    perfTally.postIfDue(atWallMs: nowMs)
  }

  private func perfIngest(_ content: MotionFrame, index: Int, elapsed: Int, periodMs: Double, wall: Int) {
    var frame = content
    frame.index = index
    frame.sequence = sequence
    frame.elapsed = max(1, elapsed)
    frame.periodMs = periodMs > 0 ? periodMs : (1_000.0 / 60.0)
    frame.wall = wall
    frame.events = events.compactMap(MotionFrame.Event.init(raw:))
    events = []
    perfTally.frames += 1
    if MotionWatch.shared.isActive {
      MotionWatch.shared.ingest(frame)
    }
    if let playgroundWatcher {
      playgroundFrameCount += 1
      playgroundWatcher.ingest(frame, forcedActive: true)
    }
  }
#endif

  private func pauseIfIdle(at timestamp: CFTimeInterval, activelyMoving: Bool) {
    let idleWindow = 1.2 / max(0.1, min(1.0, AnimationTimeScale.shared.scale))
    guard !Self.isLabTraceEnabled, !isCapturingScenario, !activelyMoving, timestamp - lastActivityTimestamp > idleWindow else { return }
    link?.isPaused = true
    let nowMs = Int(Date().timeIntervalSince1970 * 1000)
#if PERF
    // The still ticks before the pause are the resting observation.
    perfTally.post(atWallMs: nowMs, resting: source != nil)
#endif
    MotionWatch.shared.settle(atWallMs: nowMs)
    playgroundWatcher?.settle(atWallMs: nowMs)
  }

  private func flushIfDue(_ now: CFTimeInterval) {
#if DEBUG
    guard Self.isLabTraceEnabled, !pending.isEmpty, pendingBytes > 40_000 || now - lastPost > 0.25 else { return }
    lastPost = now
    LabMarks.motionTrace(frames: pending)
    pending = []
    pendingBytes = 0
#endif
  }

  /// Never NaN or infinite, which JSON can't carry.
  private static func round(_ value: CGFloat, _ scale: CGFloat = 10) -> Double {
    guard value.isFinite else { return -1 }
    return Double((value * scale).rounded() / scale)
  }

  /// A layer's top on screen and its drawn opacity, through every ancestor's
  /// presentation (animated frames, scrolling, fades, transforms).
  static func screen(_ layer: CALayer, in root: CALayer) -> (y: CGFloat, alpha: CGFloat)? {
    var y: CGFloat = 0
    var alpha: CGFloat = 1
    var current: CALayer? = layer
    while let node = current, node !== root {
      let shown = node.presentation() ?? node
      y += shown.frame.minY
      alpha *= CGFloat(shown.opacity)
      if node.isHidden { alpha = 0 }
      guard let parent = node.superlayer else { return nil }
      y -= (parent.presentation() ?? parent).bounds.minY
      current = parent
    }
    return current == nil ? nil : (y, alpha)
  }

  static func screenX(_ layer: CALayer, in root: CALayer) -> CGFloat? {
    var x: CGFloat = 0
    var current: CALayer? = layer
    while let node = current, node !== root {
      let shown = node.presentation() ?? node
      x += shown.frame.minX
      guard let parent = node.superlayer else { return nil }
      x -= (parent.presentation() ?? parent).bounds.minX
      current = parent
    }
    return current == nil ? nil : x
  }
}

#if PERF
/// What Motion Watch watched, posted as a `motion_frames` mark at least
/// every half second while the display link runs and when it pauses: ticks
/// that sampled the open transcript, the changed frames among them, and when
/// the first and last came. The smoothness report needs observed ticks in
/// every motion phase; a pause's mark (`rest`) is the resting observation
/// that closes a still stretch (docs/performance.md).
struct PerfMotionTally {
  var observed = 0
  var frames = 0
  private var first = 0
  private var last = 0

  mutating func observe(atWallMs wall: Int) {
    if observed == 0 { first = wall }
    observed += 1
    last = wall
  }

  mutating func postIfDue(atWallMs wall: Int) {
    guard observed > 0, wall - first >= 500 else { return }
    post(atWallMs: wall, resting: false)
  }

  mutating func post(atWallMs wall: Int, resting: Bool) {
    guard observed > 0 else { return }
    LabMarks.post(event: "motion_frames", [
      "observed": observed, "frames": frames, "first": first, "last": last, "rest": resting ? 1 : 0,
    ])
    self = PerfMotionTally()
  }
}
#endif
