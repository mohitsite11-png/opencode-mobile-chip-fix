import Dependencies
import UIKit

/// The last-resort net for a transcript that stops taking touches. Each owner
/// of something that can sit over or disable the transcript (drawer, Catch Up,
/// call orb window, sheets, media zoom, keyboard-hosted composer surfaces,
/// browser pages, the Plus menu's window) audits only the interaction it
/// controls. A fault held for more than one second of animation time (and
/// never more than four real seconds, however slow lab motion runs) is
/// released by that owner and logged content-free as
/// `transcript_touch_recovered owner=… reason=…`.
///
/// `inspect` returns nil when healthy or legitimately blocking (an open
/// drawer, a visible sheet or menu, a drag in flight); nil resets the grace
/// period. Never infer dismissal from a transparent hosting view or an
/// unmoving scroll. A drag over the transcript that didn't scroll
/// (`TranscriptTouchSafety`) `expedite`s a fault that was already there.
@MainActor
final class TouchRecovery {
  enum Owner: String { case transcript, drawer, catchUp = "catch_up", callOrb = "call_orb", sheet, keyboardComposer = "keyboard_composer", zoom, browser, plusMenu = "plus_menu" }
  enum Reason: String { case disabled, closed, detached, invisible, migrated, transition, stranded }
  struct Fault: Equatable {
    /// How long the fault may stand. `animation` is the default grace;
    /// `wall` a hard deadline in real seconds, which a dead drag can't
    /// shorten (a hand-off still inside its own longest run).
    enum Grace: Equatable { case animation, wall(TimeInterval) }
    let reason: Reason
    let identity: ObjectIdentifier
    let grace: Grace
    /// When the fault really began (real time), if its holder knows: the
    /// grace then runs from there, not from the first sample that saw it.
    let startedAt: TimeInterval?
    private let holderType: AnyObject.Type
    init(_ reason: Reason, _ object: AnyObject, grace: Grace = .animation, startedAt: TimeInterval? = nil) {
      self.reason = reason
      identity = ObjectIdentifier(object)
      holderType = type(of: object)
      self.grace = grace
      self.startedAt = startedAt
    }

    /// The holder's type, for the log: never its content. Named only when
    /// logged, so a sample that finds a fault allocates no strings.
    var kind: String { TouchProbeFormat.typeName(String(describing: holderType)) }

    static func == (lhs: Fault, rhs: Fault) -> Bool {
      lhs.reason == rhs.reason && lhs.identity == rhs.identity && lhs.holderType == rhs.holderType
        && lhs.grace == rhs.grace && lhs.startedAt == rhs.startedAt
    }
  }

  static let grace: TimeInterval = 1
  /// Slow motion stretches the grace, but never past this in real time.
  static let wallGrace: TimeInterval = 4
  /// A release that has to repeat (the fault came straight back) waits
  /// longer each time, and five quiet minutes forgive the streak. Both are
  /// real time, so slow motion can't park the net for minutes.
  static func backoff(after streak: Int) -> TimeInterval { min(60, 2 * pow(2, Double(max(0, streak - 1)))) }
  static let forgiveAfter: TimeInterval = 300

  let owner: Owner
  private let inspect: () -> Fault?
  private let release: () -> Void
  private var fault: Fault?
  private var since: TimeInterval?
  private var sinceWall: TimeInterval?
  private var streak = 0
  private var lastRelease: TimeInterval?
  private var resumeAt = -TimeInterval.infinity
  private var logged: Set<String> = []

  init(owner: Owner, inspect: @escaping () -> Fault?, release: @escaping () -> Void) {
    self.owner = owner
    self.inspect = inspect
    self.release = release
    @Dependency(\.touchRecovery) var client
    client.watch(self)
  }

  func reset() { fault = nil; since = nil; sinceWall = nil }

  /// A fault is standing, or a release is still backing off: the sampler
  /// keeps sampling until both are over (`TouchRecoverySampler`).
  func isPending(wall: TimeInterval) -> Bool { fault != nil || wall < resumeAt }

  /// Also the deterministic test seam: no sleeping or display-link dependency.
  /// `now` is animation time, `wall` real time (the same clock when omitted).
  @discardableResult
  func sample(now: TimeInterval, wall: TimeInterval? = nil) -> Bool {
    let wall = wall ?? now
    guard let next = observe(now: now, wall: wall), let since, let sinceWall else { return false }
    let held = now - since, heldWall = wall - sinceWall
    switch next.grace {
    case .animation: guard held > Self.grace || heldWall > Self.wallGrace else { return false }
    case .wall(let deadline): guard heldWall > deadline else { return false }
    }
    return land(next, heldWall: heldWall, wall: wall, trigger: "grace")
  }

  /// A drag that began at `touchBegan` (real time) found nothing scrolled:
  /// a fault already standing when the finger came down is released without
  /// waiting out the rest of its animation grace. Hard deadlines still hold.
  @discardableResult
  func expedite(touchBegan: TimeInterval, now: TimeInterval, wall: TimeInterval) -> Bool {
    guard let next = observe(now: now, wall: wall), let sinceWall, sinceWall <= touchBegan else { return false }
    let heldWall = wall - sinceWall
    if case .wall(let deadline) = next.grace, heldWall <= deadline { return false }
    return land(next, heldWall: heldWall, wall: wall, trigger: "dead_drag")
  }

  /// The standing fault, its grace restarted when it changed.
  private func observe(now: TimeInterval, wall: TimeInterval) -> Fault? {
    if let lastRelease, wall < lastRelease { forgive() }
    guard wall >= resumeAt else { reset(); return nil }
    guard let next = inspect() else { reset(); return nil }
    guard next == fault, let since, let sinceWall, now >= since, wall >= sinceWall else {
      fault = next
      since = now
      sinceWall = min(wall, next.startedAt ?? wall)
      return nil
    }
    return next
  }

  private func land(_ next: Fault, heldWall: TimeInterval, wall: TimeInterval, trigger: String) -> Bool {
    release()
    if let lastRelease, wall - lastRelease > Self.forgiveAfter { forgive() }
    streak += 1
    lastRelease = wall
    resumeAt = wall + Self.backoff(after: streak)
    // One line per fault per streak, so a blocker that keeps coming back
    // can't flood the log.
    if logged.insert("\(next.reason.rawValue) \(next.kind)").inserted {
      let detail = "owner=\(owner.rawValue) reason=\(next.reason.rawValue) holder=\(next.kind) held=\(String(format: "%.2f", heldWall)) streak=\(streak) trigger=\(trigger)"
      AppLog.app.error("transcript_touch_recovered \(detail)")
      DiagnosticsRecorder.shared.recordTouchFault("transcript_touch_recovered", detail: detail)
    }
    reset()
    return true
  }

  private func forgive() {
    streak = 0
    lastRelease = nil
    resumeAt = -.infinity
    logged.removeAll()
  }

  static func active(_ view: UIView?) -> Bool {
    view?.window?.windowScene?.activationState == .foregroundActive
  }

  /// Both the model and drawn opacity must be gone: a normal fade still owns
  /// its touches until the reader can see the surface underneath.
  static func invisible(_ view: UIView) -> Bool {
    view.isHidden || (view.alpha <= 0.01 && (view.layer.presentation()?.opacity ?? view.layer.opacity) <= 0.01)
  }

  /// A pan that scroll views wait on (the drawer's, the card's back pan),
  /// left mid-gesture with no finger down: nothing under it scrolls (p547).
  /// Disabling cancels it, so its owner settles as if the finger lifted.
  static func strandedPan(owner: Owner, _ pan: @escaping () -> UIGestureRecognizer?) -> TouchRecovery {
    TouchRecovery(owner: owner, inspect: {
      guard let pan = pan(), active(pan.view), TranscriptTouchSafety.isStranded(pan) else { return nil }
      return .init(.stranded, pan)
    }, release: {
      guard let pan = pan() else { return }
      pan.isEnabled = false
      pan.isEnabled = true
    })
  }
}

/// Samples every live `TouchRecovery` four times a second in animation time
/// (slowed-down lab motion stretches the grace period with it, up to
/// `wallGrace`) and real time, but only in windows: `arm` keeps it sampling
/// for `TouchRecoverySampler.window` real seconds, and it stops once that has
/// passed with no watch holding a fault or backing off (0 Hz at rest).
/// A finger coming down arms it (every window's `TouchRecoveryArmRecognizer`), as do a new
/// watch, a window appearing or hiding, the keyboard moving, the scene
/// activating and the transcript changing page (`TouchProbe`). `touched`
/// also samples at once when it was idle, so a fault standing when a finger
/// comes down counts as standing before it. `expedite` passes on a dead
/// drag that began at a `CACurrentMediaTime()`. Tests get an inert client
/// and drive `sample(now:)` themselves.
nonisolated struct TouchRecoveryClient: Sendable {
  var watch: @MainActor @Sendable (TouchRecovery) -> Void
  var expedite: @MainActor @Sendable (_ touchBegan: TimeInterval) -> Void = { _ in }
  var touched: @MainActor @Sendable () -> Void = {}
  var arm: @MainActor @Sendable () -> Void = {}
}

nonisolated extension TouchRecoveryClient: DependencyKey {
  static let liveValue = Self(
    watch: { TouchRecoverySampler.shared.add($0) },
    expedite: { TouchRecoverySampler.shared.expedite(touchBegan: $0) },
    touched: { TouchRecoverySampler.shared.touched() },
    arm: { TouchRecoverySampler.shared.arm() }
  )
  static let testValue = Self(watch: { _ in })
}

extension DependencyValues {
  nonisolated var touchRecovery: TouchRecoveryClient {
    get { self[TouchRecoveryClient.self] }
    set { self[TouchRecoveryClient.self] = newValue }
  }
}

@MainActor
final class TouchRecoverySampler {
  fileprivate static let shared = TouchRecoverySampler(observesApp: true)
  static let interval: TimeInterval = 0.25
  /// Long enough for any animation-graced fault armed by a transition to be
  /// released (`wallGrace`), plus a second.
  static let window: TimeInterval = TouchRecovery.wallGrace + 1

  /// Starts a repeating tick and returns what stops it.
  typealias Schedule = @MainActor (_ tick: @escaping @MainActor @Sendable () -> Void) -> @MainActor () -> Void
  typealias Clock = @MainActor () -> (now: TimeInterval, wall: TimeInterval)

  private let watches = NSHashTable<TouchRecovery>.weakObjects()
  private let schedule: Schedule
  private let clock: Clock
  private let observesApp: Bool
  private var stop: (@MainActor () -> Void)?
  private var armedUntil = -TimeInterval.infinity
  private var observers: [NSObjectProtocol] = []
  private var recognizers: [ObjectIdentifier: TouchRecoveryArmRecognizer] = [:]
  /// Ticks since launch, for tests and the idle proof.
  private(set) var ticks = 0
  private(set) var isInBackground = false
  var isRunning: Bool { stop != nil }

  init(observesApp: Bool = false, clock: @escaping Clock = TouchRecoverySampler.liveClock, schedule: @escaping Schedule = TouchRecoverySampler.runLoopTimer) {
    self.observesApp = observesApp
    self.clock = clock
    self.schedule = schedule
  }

  static func liveClock() -> (now: TimeInterval, wall: TimeInterval) {
    (AnimationTimeScale.shared.now(), CACurrentMediaTime())
  }

  static func runLoopTimer(_ tick: @escaping @MainActor @Sendable () -> Void) -> @MainActor () -> Void {
    let timer = Timer(timeInterval: interval, repeats: true) { _ in MainActor.assumeIsolated { tick() } }
    timer.tolerance = 0.05
    RunLoop.main.add(timer, forMode: .common)
    return { timer.invalidate() }
  }

  func add(_ watch: TouchRecovery) {
    watches.add(watch)
    if observesApp, observers.isEmpty { observeApp() }
    arm()
  }

  /// Samples for the next `window` real seconds. Never in the background:
  /// every watch needs a foreground-active scene, and leaving (the home
  /// swipe's touch, the keyboard hiding) would otherwise arm 20 empty ticks
  /// into the time the app is kept running for live updates.
  func arm() {
    guard watches.count > 0, !isInBackground else { return }
    armedUntil = max(armedUntil, clock().wall + Self.window)
    guard stop == nil else { return }
    stop = schedule { [weak self] in self?.tick() }
  }

  /// A finger came down: sample now if idle, then arm.
  func touched() {
    if stop == nil { sample() }
    arm()
  }

  func tick() {
    ticks += 1
    guard let wall = sample() else { return halt() }
    if wall >= armedUntil, !watches.allObjects.contains(where: { $0.isPending(wall: wall) }) { halt() }
  }

  func expedite(touchBegan: TimeInterval) {
    let (now, wall) = clock()
    watches.allObjects.forEach { $0.expedite(touchBegan: touchBegan, now: now, wall: wall) }
    arm()
  }

  /// Returns the real time sampled at, or nil with no watch left.
  @discardableResult
  private func sample() -> TimeInterval? {
    let live = watches.allObjects
    guard !live.isEmpty else { return nil }
    let (now, wall) = clock()
    live.forEach { $0.sample(now: now, wall: wall) }
    return wall
  }

  private func halt() {
    stop?()
    stop = nil
    armedUntil = -.infinity
  }

  /// The app left the foreground: stop sampling until it's back.
  func enteredBackground() {
    isInBackground = true
    halt()
  }

  /// Back in the foreground; the scene's activation arms it again.
  func enteringForeground() {
    isInBackground = false
  }

  private func observeApp() {
    let center = NotificationCenter.default
    // Leaving or returning to the foreground starts every grace period over.
    observers = [UIScene.willDeactivateNotification, UIScene.didActivateNotification, UIScene.didDisconnectNotification].map { name in
      center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.watches.allObjects.forEach { $0.reset() }
          if name == UIScene.didActivateNotification {
            self?.enteringForeground()
            self?.arm()
          }
        }
      }
    }
    observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.enteredBackground() }
    })
    observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.enteringForeground() }
    })
    // Windows (the Plus menu's, the call orb's, the keyboard's) coming and
    // going, and the keyboard moving, are transitions too.
    observers += [UIWindow.didBecomeHiddenNotification, UIResponder.keyboardWillShowNotification, UIResponder.keyboardWillHideNotification].map { name in
      center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.arm() }
      }
    }
    observers.append(center.addObserver(forName: UIWindow.didBecomeVisibleNotification, object: nil, queue: .main) { [weak self] note in
      let window = note.object as? UIWindow
      MainActor.assumeIsolated {
        if let window { self?.attach(to: window) }
        self?.arm()
      }
    })
    for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
      scene.windows.forEach(attach)
    }
  }

  private func attach(to window: UIWindow) {
    recognizers = recognizers.filter { $0.value.view != nil }
    let id = ObjectIdentifier(window)
    guard recognizers[id]?.view !== window else { return }
    let recognizer = TouchRecoveryArmRecognizer(sampler: self)
    window.addGestureRecognizer(recognizer)
    recognizers[id] = recognizer
  }
}

/// Never recognizes and never delays or cancels touches: it arms the sampler
/// when a finger comes down, then fails at once, as Touch Probe's does when
/// it isn't following a touch: a recognizer on every window left possible
/// through each touch would sit in every gesture's arbitration.
@MainActor
final class TouchRecoveryArmRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
  private weak var sampler: TouchRecoverySampler?

  init(sampler: TouchRecoverySampler) {
    self.sampler = sampler
    super.init(target: nil, action: nil)
    cancelsTouchesInView = false
    delaysTouchesBegan = false
    delaysTouchesEnded = false
    delegate = self
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    super.touchesBegan(touches, with: event)
    sampler?.touched()
    state = .failed
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
    true
  }
}
