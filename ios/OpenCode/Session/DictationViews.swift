#if DEBUG && canImport(HotReloadUI)
import HotReloadUI
#endif
import SwiftUI

/// Where a held mic's finger has gone. Sliding up arms lock and sliding left
/// arms cancel. Every move measures progress toward both from where the
/// finger is now: its travel up over `lockDistance` and left over
/// `cancelDistance`. Nothing latches onto an axis, so one drag can swing
/// from cancel to lock and back. A target arms once its progress reaches 1
/// and leads the other's; it stays armed until the finger is `hysteresis`
/// short of its line or the other leads by `dominanceMargin`, so a finger
/// resting on a boundary never flickers.
struct DictationHoldTracker: Equatable {
  typealias Arm = SessionFeature.State.DictationHold.Arm

  static let lockDistance: CGFloat = 56
  static let cancelDistance: CGFloat = 96
  static let hysteresis: CGFloat = 9
  /// How far an armed target's progress may trail the other's before it
  /// hands over.
  static let dominanceMargin: CGFloat = 0.15
  /// Shorter, stiller presses are taps.
  static let tapDuration: TimeInterval = 0.3
  static let tapSlop: CGFloat = 10

  /// Progress toward each target, 1 at its line.
  struct Progress: Equatable {
    var lock: CGFloat = 0
    var cancel: CGFloat = 0

    init(lock: CGFloat = 0, cancel: CGFloat = 0) {
      self.lock = lock
      self.cancel = cancel
    }

    init(_ translation: CGSize) {
      lock = max(0, -translation.height) / DictationHoldTracker.lockDistance
      cancel = max(0, -translation.width) / DictationHoldTracker.cancelDistance
    }
  }

  private(set) var armed: Arm?
  var progress = Progress()
  private(set) var maxDistance: CGFloat = 0

  mutating func update(_ translation: CGSize) {
    maxDistance = max(maxDistance, hypot(translation.width, translation.height))
    progress = Progress(translation)
    if let armed, holds(armed) { return }
    armed = [Arm.lock, .cancel].filter(arms).max { progress(of: $0) < progress(of: $1) }
  }

  private func progress(of arm: Arm) -> CGFloat {
    arm == .lock ? progress.lock : progress.cancel
  }

  private func distance(of arm: Arm) -> CGFloat {
    arm == .lock ? Self.lockDistance : Self.cancelDistance
  }

  private func other(_ arm: Arm) -> Arm { arm == .lock ? .cancel : .lock }

  /// Reached its line and leads.
  private func arms(_ arm: Arm) -> Bool {
    progress(of: arm) >= 1 && progress(of: arm) > progress(of: other(arm))
  }

  /// Still near enough its line and not overtaken.
  private func holds(_ arm: Arm) -> Bool {
    progress(of: arm) * distance(of: arm) >= distance(of: arm) - Self.hysteresis
      && progress(of: arm) + Self.dominanceMargin >= progress(of: other(arm))
  }

  /// How much each target's feedback shows for a finger at `translation`:
  /// all lock straight up, all cancel straight left, blended between 30°
  /// and 60° so a diagonal never switches the picture at once.
  static func weights(_ translation: CGSize) -> Progress {
    let up = max(0, -translation.height), left = max(0, -translation.width)
    guard up + left > 0 else { return Progress(lock: 0.5, cancel: 0.5) }
    let angle = atan2(up, left) * 180 / .pi
    let t = min(1, max(0, (angle - 30) / 30))
    let lock = t * t * (3 - 2 * t)
    return Progress(lock: lock, cancel: 1 - lock)
  }

  func isTap(after duration: TimeInterval) -> Bool {
    armed == nil && duration < Self.tapDuration && maxDistance < Self.tapSlop
  }

  enum Ending: Equatable {
    /// Short and still: locks hands-free.
    case tap
    /// Let go: sends, or commits what's armed.
    case release
    /// The system took the touch: never a send.
    case interrupted
  }

  func ending(after duration: TimeInterval, cancelled: Bool) -> Ending {
    if cancelled { return .interrupted }
    return isTap(after: duration) ? .tap : .release
  }
}

/// The finger's travel while holding the mic, for the bar to follow.
struct DictationDrag: Equatable {
  var translation: CGSize = .zero
}

/// The mic, Telegram style: touch and hold to record and let go to send.
/// Sliding up arms lock (keep recording hands-free) and sliding left arms
/// cancel; letting go commits whichever is armed. A quick tap locks. The
/// finger's travel goes to `onDrag` so the recording bar can follow it; this
/// view only owns the touch.
///
/// The touch is UIKit's (`MicPressRecognizer`), which begins in
/// `touchesBegan`, so recording starts the moment the finger lands whether
/// it turns out to be a tap or a hold: which one it was is decided at the
/// lift, from how long and how far it went. SwiftUI's gestures only reach a
/// held finger once the gesture system has settled who owns it.
struct HoldToDictateButton<Label: View>: View {
  /// Off while the recording is hands-free (see `MicPressGesture`).
  let isEnabled: Bool
  let onBegan: () -> Void
  let onDrag: (DictationDrag) -> Void
  let onArmed: (SessionFeature.State.DictationHold.Arm?) -> Void
  let onReleased: () -> Void
  let onLocked: () -> Void
  /// The system cancelled the touch (Control Center, a call banner, a
  /// scroll view, the app leaving), or the mic left the screen mid-press.
  let onInterrupted: () -> Void
  @ViewBuilder let label: Label

  var body: some View {
    // A button that does nothing claims the mic's touches in SwiftUI's hit
    // testing, which otherwise hands a touch on the mic's right side to the
    // Send or Call button beside it, whose target reaches about 13 pt past
    // its frame (OC-471). The press itself stays the recognizer's.
    Button {} label: {
      label.gesture(
        MicPressGesture(
          isEnabled: isEnabled,
          callbacks: MicPressCallbacks(
            onBegan: onBegan, onDrag: onDrag, onArmed: onArmed,
            onReleased: onReleased, onLocked: onLocked, onInterrupted: onInterrupted
          )
        )
      )
    }
    .buttonStyle(ClaimsTouch())
  }
}

/// Draws the label as it is: no press highlight, no other look.
private struct ClaimsTouch: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// The named space the mic, the dictation bar, and its hold layer share, so
/// the hold circle can grow out of wherever the mic sits.
let dictationRowSpace = "dictation-row"

/// One recording's view-only progress through its hold. It starts over
/// with every press and when the recording ends, so nothing one hold
/// showed carries into the next.
struct DictationHoldVisuals: Equatable {
  /// A sustained hold, not a tap: the circle has grown and the targets show.
  var showsGuides = false

  mutating func begin() { self = Self() }
  mutating func end() { self = Self() }
}

/// Identity-scoped retention for the dictation bar's leaving hold and
/// settled recording fold state, so switching sessions or drafts never
/// leaves the previous session's dictation bar or folded controls on screen.
struct DictationHoldRetention: Equatable {
  var identity: SessionFeature.State.TaskIdentity?
  var leavingHold: SessionFeature.State.DictationHold?
  var settledRecording: Bool? = false

  func leavingHold(for currentIdentity: SessionFeature.State.TaskIdentity) -> SessionFeature.State.DictationHold? {
    identity == currentIdentity ? leavingHold : nil
  }

  func shownHold(
    active: SessionFeature.State.DictationHold?,
    for currentIdentity: SessionFeature.State.TaskIdentity
  ) -> SessionFeature.State.DictationHold? {
    if let active { return active }
    return leavingHold(for: currentIdentity)
  }

  func settledRecording(
    recording: Bool,
    for currentIdentity: SessionFeature.State.TaskIdentity
  ) -> Bool? {
    guard identity == nil || identity == currentIdentity else { return recording }
    return settledRecording
  }

  mutating func syncIdentity(
    _ newIdentity: SessionFeature.State.TaskIdentity,
    activeHold: SessionFeature.State.DictationHold?,
    recording: Bool
  ) {
    guard identity != newIdentity else { return }
    identity = newIdentity
    leavingHold = activeHold
    settledRecording = recording
  }

  mutating func holdChanged(
    to hold: SessionFeature.State.DictationHold?,
    identity currentIdentity: SessionFeature.State.TaskIdentity,
    recording: Bool
  ) {
    if identity == nil {
      identity = currentIdentity
    } else if identity != currentIdentity {
      syncIdentity(currentIdentity, activeHold: hold, recording: recording)
      return
    }
    if let hold {
      leavingHold = hold
    }
  }
}

/// Where the recording is, as both halves of the bar draw it: the bar's
/// buttons and scope inside the composer, and the hold layer's circle and
/// lock target above the composer's glass.
struct DictationBarPose {
  var hold: SessionFeature.State.DictationHold
  var phase: SessionFeature.State.DictationPhase
  var drag: DictationDrag
  var reducedMotion: Bool
  var visuals: DictationHoldVisuals
  var isLeaving = false

  var showsHoldGuides: Bool { visuals.showsGuides }
  /// The circle under the finger at its full size, rather than the mic's.
  /// Locked, it keeps its size while it fades out where it was.
  var showsGrownCircle: Bool { showsHoldGuides && !isLeaving }

  static let holdDiameter: CGFloat = 68
  static let targetDiameter: CGFloat = 38
  static let spacing: CGFloat = 4
  static let slot: CGFloat = 44

  var isLocked: Bool { hold.isLocked }
  /// Slid up and let go, rather than tapped.
  var lockedBySliding: Bool { isLocked && hold.armed == .lock }
  var isFinishing: Bool {
    if case .finishing = phase { true } else { false }
  }
  var isSending: Bool {
    if case .finishing(send: .some) = phase { true } else { false }
  }
  var isHolding: Bool { !isLocked && !isFinishing && !isLeaving }
  /// Let go with nothing armed: the circle flies off with the message.
  var isSentFromHold: Bool { !isLocked && isSending }
  var cancelArmed: Bool { isHolding && hold.armed == .cancel }
  var lockArmed: Bool { isHolding && hold.armed == .lock }
  var guidesShown: Bool { isHolding && (showsHoldGuides || hold.armed != nil) }

  /// Each target's feedback: its progress, blended by direction.
  var lockProgress: CGFloat {
    guard isHolding else { return 0 }
    let progress = DictationHoldTracker.Progress(drag.translation)
    return min(1, progress.lock) * DictationHoldTracker.weights(drag.translation).lock
  }
  var cancelProgress: CGFloat {
    guard isHolding else { return 0 }
    let progress = DictationHoldTracker.Progress(drag.translation)
    return min(1, progress.cancel) * DictationHoldTracker.weights(drag.translation).cancel
  }

  /// How far the circle leans after the finger: toward lock or cancel as
  /// the direction blends between them, a few points either way near the
  /// start. Still under Reduce Motion.
  var follow: CGSize {
    guard isHolding, !reducedMotion else { return .zero }
    let t = drag.translation
    let weights = DictationHoldTracker.weights(t)
    let up = max(t.height * 0.3, -(DictationHoldTracker.lockDistance * 0.3 + 4))
    let left = max(t.width * 0.3, -(DictationHoldTracker.cancelDistance * 0.42 + 6))
    return CGSize(
      width: min(4, left < 0 ? left * weights.cancel : left),
      height: min(4, up < 0 ? up * weights.lock : up)
    )
  }
}

/// Recording takes the composer's control row: Cancel · the warm-pearl scope
/// (`DotScopeView`) · Stop (`stop.fill`, into the draft) · Send (`arrow.up`).
/// Cancel is the composer's own + turned into a × (`AttachmentPickerButton`),
/// so the bar leaves its slot empty and lets touches through to it. While
/// the mic is held only × (where sliding left cancels) and the scope show,
/// and `DictationHoldLayer` draws the circle under the finger; locked, that
/// circle and the lock target fade out where they are while Stop and Send
/// fade and scale in in their own places.
/// Nothing travels across the composer, and every part is plain opacity
/// and scale, so an interrupted change still settles crisp.
struct DictationScopeBar: View {
  let pose: DictationBarPose
  /// Mid-run, Send steers and touch and hold offers Steer and Queue.
  let isRunning: Bool
  /// The mic's frame, in the bar's own coordinates.
  let micCenter: CGPoint?
  let onStop: () -> Void
  let onSend: (OpenCodeDelivery) -> Void

  @State private var lockedAt: Date?
  /// ↑ became the delivery menu during a run. It stays one until the bar
  /// leaves, so a run ending never swaps the control (closing an open
  /// menu) under the finger.
  @State private var offersDelivery = false
  @State var width: CGFloat = 0
  @Environment(\.dictationBarIsLeaving) var isLeaving
  @ScaledMetric(relativeTo: .body) var buttonDiameter: CGFloat = 34

  /// After a tap opens the bar, a quick second tap on the mic would land on
  /// a bar button; they ignore taps this long.
  private static var tapGuard: TimeInterval { 0.4 }

  private var p: DictationBarPose {
    var pose = pose
    pose.isLeaving = isLeaving
    return pose
  }
  private var diameter: CGFloat { min(buttonDiameter, 44) }
  private var slot: CGFloat { DictationBarPose.slot }

  var body: some View {
    let p = p
    HStack(spacing: 0) {
      // The composer's × beneath takes these touches.
      Color.clear
        .frame(width: slot, height: slot)
        .allowsHitTesting(false)

      // The scope takes no touches itself; this keeps them from the hidden
      // controls under it.
      Spacer(minLength: 0)
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(.rect)
        .onTapGesture {}

      Button { guarded(onStop) } label: {
        roundLabel(
          "stop.fill",
          font: .caption.weight(.bold),
          foreground: .primary,
          background: Color(.tertiarySystemFill),
          showsProgress: p.isFinishing && !p.isSending
        )
      }
      .buttonStyle(.plain)
      .disabled(p.isFinishing)
      .modifier(DictationLockedReveal(isLocked: p.isLocked, reducedMotion: p.reducedMotion))
      .accessibilityHidden(!p.isLocked || p.isLeaving)
      // Not “Stop”: during a run that's the composer's Stop for the run.
      .accessibilityLabel(p.isFinishing && !p.isSending ? "Finishing dictation" : "Stop recording")
      .accessibilityIdentifier(p.isFinishing && !p.isSending ? "Finishing dictation" : "Stop dictation")
      .accessibilityHint("Puts the words in your message")
      .accessibilitySortPriority(2)

      sendSlot(p)
        .padding(.leading, DictationBarPose.spacing)
        .accessibilityHidden(!p.isLocked || p.isLeaving)
        .accessibilitySortPriority(1)
    }
    .frame(minHeight: 44)
    .overlay(alignment: .leading) {
      if p.guidesShown {
        Image(systemName: "chevron.left")
          .font(.caption.weight(.bold))
          .foregroundStyle(.secondary)
          .opacity(Double(1 - p.cancelProgress * 0.6))
          .offset(x: 50)
          .transition(.opacity)
          .accessibilityHidden(true)
      }
    }
    .background(alignment: .trailing) {
      // Locked, the bar owns every touch past the ×: a tap on a disabled ■
      // or ↑, or between them, never falls through to the mic beneath.
      Color.clear
        .frame(width: max(0, width - slot))
        .contentShape(.rect)
        .onTapGesture {}
        .accessibilityHidden(true)
    }
    .background {
      DotScopeView(mode: .dictation(leadingInset: leadingInset(p), trailingInset: trailingInset(p)))
        .opacity(p.cancelArmed ? 0.28 : 1 - p.cancelProgress * 0.35)
        .padding(.horizontal, -6)
        .padding(.vertical, -6)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    .accessibilityElement(children: .contain)
    .onAppear { DictationLatency.mark("bar") }
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    // While the finger is still down, `HoldToDictateButton` underneath owns
    // the touch so a hold or slide is never interrupted when this mounts.
    // Finishing after Stop, Send still takes the words with it.
    .allowsHitTesting(p.isLocked)
    .animation(Motion.microIn.animation(p.guidesShown ? .enter : .exit, reduceMotion: p.reducedMotion), value: p.guidesShown)
    .animation(Motion.microIn.animation(p.hold.armed != nil ? .enter : .exit, reduceMotion: p.reducedMotion), value: p.hold.armed)
    // Initial too: VoiceOver opens the bar already locked, and the tap
    // guard still applies.
    .onChange(of: p.isLocked, initial: true) { _, locked in
      if locked { lockedAt = .now }
    }
    .onChange(of: isRunning, initial: true) { _, running in
      if running { offersDelivery = true }
    }
    // Locked again while the last bar was still fading out.
    .onChange(of: isLeaving) { wasLeaving, leaving in
      if leaving { offersDelivery = isRunning }
      if wasLeaving, !leaving, p.isLocked { lockedAt = .now }
    }
  }

  private func guarded(_ action: () -> Void) {
    if !p.lockedBySliding, let lockedAt, Date.now.timeIntervalSince(lockedAt) < Self.tapGuard { return }
    action()
  }

  private func leadingInset(_ p: DictationBarPose) -> Float { p.isHolding ? 84 : Float(6 + slot + 2) }

  private func trailingInset(_ p: DictationBarPose) -> Float {
    guard p.isHolding, let micCenter, width > 0 else { return Float(6 + slot * 2 + DictationBarPose.spacing + 2) }
    // Holding: the scope runs up to the circle, following it left.
    return Float(max(6, width - micCenter.x + 48 - min(0, p.follow.width)))
  }

  /// Send, drawn in the bar like ✕ and ■, inside the composer's glass. It
  /// never borrows the hold circle, which fades out under the finger.
  @ViewBuilder
  private func sendSlot(_ p: DictationBarPose) -> some View {
    let label = roundLabel(
      "arrow.up",
      font: .body.weight(.medium),
      foreground: ThemePalette.sendButtonForeground,
      background: ThemePalette.sendButtonBackground,
      showsProgress: p.isSending
    )
    Group {
      if isRunning || offersDelivery {
        // Like the composer's Send mid-run. The bar takes no touches until
        // the recording locks, so only a fresh touch on ↑ opens the menu,
        // never a hold still on the mic.
        DeliveryMenu(onSend: { delivery in guarded { onSend(delivery) } }) { label }
      } else {
        Button { guarded { onSend(.steer) } } label: { label }
      }
    }
    .buttonStyle(.plain)
    .disabled(p.isSending)
    .modifier(DictationLockedReveal(isLocked: p.isLocked, reducedMotion: p.reducedMotion))
    .accessibilityLabel(p.isSending ? "Sending message" : "Send")
    .accessibilityIdentifier("Send dictation")
    .accessibilityHint(isRunning ? "Steers at the next step. Touch and hold to queue after this response." : "")
  }

  private func roundLabel(
    _ systemImage: String,
    font: Font,
    foreground: Color,
    background: Color,
    showsProgress: Bool = false
  ) -> some View {
    Group {
      if showsProgress {
        ProgressView().controlSize(.small).tint(foreground)
      } else {
        Image(systemName: systemImage)
          .font(font)
          .dynamicTypeSize(...DynamicTypeSize.accessibility1)
          .foregroundStyle(foreground)
      }
    }
    .frame(width: diameter, height: diameter)
    .background(background, in: .circle)
    .openCodeTapTarget(minSize: slot)
  }
}

/// Send during a run, in the composer and the dictation bar: a tap steers;
/// touch and hold offers Steer and Queue. The choice is one-shot. A native
/// menu button with a primary action, not a `.contextMenu`: a context menu
/// loses its press whenever the run's updates redraw the composer.
struct DeliveryMenu<Label: View>: View {
  let onSend: (OpenCodeDelivery) -> Void
  @ViewBuilder let label: Label

  var body: some View {
    Menu {
      Button("Steer", systemImage: OpenCodeDelivery.steer.symbolName) { onSend(.steer) }
      Button("Queue", systemImage: OpenCodeDelivery.queue.symbolName) { onSend(.queue) }
    } label: {
      label
    } primaryAction: {
      onSend(.steer)
    }
    .menuOrder(.fixed)
  }
}

/// Stop and Send appear in their own places once a recording locks: plain
/// opacity and scale, so however the change is interrupted they settle
/// fully drawn. Under Reduce Motion they only fade.
private struct DictationLockedReveal: ViewModifier {
  let isLocked: Bool
  let reducedMotion: Bool

  func body(content: Content) -> some View {
    content
      .scaleEffect(isLocked || reducedMotion ? 1 : 0.6)
      .opacity(isLocked ? 1 : 0) // tap-target: ok the dictation bar's lock reveal (0.3 s); Stop hides itself from VoiceOver and Send is pinned by SessionLabTests
      .animation(Motion.microIn.animation(isLocked ? .enter : .exit, reduceMotion: reducedMotion), value: isLocked)
  }
}

/// The parts of a held recording that leave the bar's row, drawn above the
/// composer's glass so its rim never crosses them: the circle that grows
/// out of the mic under the finger and the lock target above it. Locking
/// fades both out where they are; the bar draws its own Stop and Send.
/// Purely visual; the bar owns the buttons.
struct DictationHoldLayer: View {
  let pose: DictationBarPose
  /// In `dictationRowSpace`, like this layer.
  let micFrame: CGRect
  let barFrame: CGRect
  /// The capsule's height: the layer measures up from its bottom edge, which
  /// stays put while the composer folds and unfolds above it.
  let capsuleHeight: CGFloat

  /// Tall enough for the lock target above the mic. Its bottom is the
  /// capsule's, so what's drawn here never rides the moving top edge.
  private static let canvasHeight: CGFloat = 400

  @State var level = DictationLevelFollower()
  @Environment(\.dictationLevels) var levels
  @Environment(\.scenePhase) var scenePhase
  @Environment(\.dictationBarIsLeaving) var isLeaving
  /// The composer's trailing control: it grows with the text like the composer's.
  @ScaledMetric(relativeTo: .body) var buttonDiameter: CGFloat = 34

  private var p: DictationBarPose {
    var pose = pose
    pose.isLeaving = isLeaving
    return pose
  }
  private var diameter: CGFloat { min(buttonDiameter, 44) }
  private var slot: CGFloat { DictationBarPose.slot }
  /// In the canvas, measured up from the capsule's bottom.
  private var micCenter: CGPoint {
    let center = micFrame == .zero
      ? CGPoint(x: barFrame.maxX - slot / 2, y: barFrame.midY)
      : CGPoint(x: micFrame.midX, y: micFrame.midY)
    return CGPoint(x: center.x, y: Self.canvasHeight - (capsuleHeight - center.y))
  }
  /// Directly above the mic, where the finger goes to lock.
  private var lockCenter: CGPoint {
    CGPoint(x: micCenter.x, y: micCenter.y - DictationBarPose.holdDiameter / 2 - 30 - DictationBarPose.targetDiameter / 2)
  }

  var body: some View {
    let p = p
    ZStack(alignment: .topLeading) {
      Color.clear
      if p.guidesShown {
        Image(systemName: "chevron.up")
          .font(.caption.weight(.bold))
          .foregroundStyle(.secondary)
          .opacity(Double(1 - p.lockProgress * 0.6))
          .accessibilityHidden(true)
          .position(x: micCenter.x, y: micCenter.y - DictationBarPose.holdDiameter / 2 - 15 + p.follow.height * 0.5)
          .transition(.opacity)
        lockTarget(p)
          .accessibilityElement()
          .accessibilityIdentifier("dictation-lock-target")
          .onAppear { DictationLatency.mark("lock_target") }
          .transition(.opacity)
      }
      circle(p)
        .accessibilityElement()
        .accessibilityIdentifier("dictation-hold-circle")
        .onAppear { DictationLatency.mark("hold_circle") }
    }
    // Its bottom is the capsule's: the overlay places it `.bottom`. A
    // flexible frame here doesn't: it grows to the canvas, and the overlay
    // then centred it, drawing the circle and lock target 172 pt below the
    // mic, off the screen (build 206).
    .frame(height: Self.canvasHeight)
    .allowsHitTesting(false)
    // Purely visual; only the lab reads it, while held, to check a hold
    // shows it.
    .accessibilityHidden(!(DictationLabTriggers.exposesHoldLayer && p.isHolding))
    // Locked or sent, the circle and the target leave where they are.
    .animation(Motion.microIn.animation(p.isLocked ? .exit : .enter, reduceMotion: p.reducedMotion), value: p.isLocked)
    .animation(Motion.swap.animation(reduceMotion: p.reducedMotion), value: p.phase)
    .animation(Motion.microIn.animation(p.guidesShown ? .enter : .exit, reduceMotion: p.reducedMotion), value: p.guidesShown)
    .animation(Motion.microIn.animation(p.hold.armed != nil ? .enter : .exit, reduceMotion: p.reducedMotion), value: p.hold.armed)
    // The circle trails the finger a few points (none under Reduce Motion).
    // motion-allow: bare-system-curve -- direct manipulation on the system's finger-follow spring, not a moment
    .animation(.interactiveSpring(duration: 0.18), value: p.drag)
  }

  /// The circle under the finger: the mic's size at first, swelling under a
  /// sustained hold. In Label (black in light, white in dark). Locked, it
  /// fades out where it is (shrinking a little, but only fading under Reduce
  /// Motion) and never travels to Send. Let go with nothing armed, it flies
  /// off with the message.
  private func circle(_ p: DictationBarPose) -> some View {
    let shown = !p.isLocked && !p.isSentFromHold && !p.isLeaving
    let scale: CGFloat = p.reducedMotion || shown ? 1 : p.isSentFromHold ? 0.5 : 0.8
    return circleFace(p)
      .scaleEffect(scale)
      .offset(y: p.isSentFromHold && !p.reducedMotion ? -36 : 0)
      .opacity(shown ? 1 : 0) // tap-target: ok the hold circle is decoration following the finger, which already owns the touch
      .offset(p.follow)
      .position(micCenter)
  }

  private func circleFace(_ p: DictationBarPose) -> some View {
    let grown = p.showsGrownCircle
    let swells = p.isHolding && p.showsHoldGuides && !p.reducedMotion
    return TimelineView(.animation(minimumInterval: AmbientRate.foreground.minimumInterval, paused: !swells || scenePhase != .active)) { context in
      let swell = swells ? level.step(to: levels.level, at: context.date) : 0
      ZStack {
        Circle().fill(Color(.label))
        Image(systemName: "mic.fill")
          .font(grown ? .title2.weight(.semibold) : .body.weight(.medium))
          .dynamicTypeSize(...DynamicTypeSize.accessibility1)
          .foregroundStyle(Color(.systemBackground))
      }
      .frame(
        width: grown ? DictationBarPose.holdDiameter : diameter,
        height: grown ? DictationBarPose.holdDiameter : diameter
      )
      .scaleEffect(1 + CGFloat(swell) * 0.1)
    }
  }

  /// Glass above the mic while holding; filled when armed. Locking fades it
  /// out where it is, while Stop appears in its own place in the bar.
  private func lockTarget(_ p: DictationBarPose) -> some View {
    ZStack {
      Circle().fill(.clear)
        .openCodeGlass(in: .circle)
      Circle().fill(p.lockArmed ? Color(.label) : Color(.tertiarySystemFill))
        .opacity(p.lockArmed ? 1 : 0) // tap-target: ok the lock target's armed fill, decoration inside its target
      Image(systemName: p.lockArmed ? "lock.fill" : "lock.open.fill")
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(p.lockArmed ? Color(.systemBackground) : Color.secondary)
        .contentTransition(.symbolEffect(.replace))
    }
    .frame(width: DictationBarPose.targetDiameter, height: DictationBarPose.targetDiameter)
    .scaleEffect(p.lockArmed && !p.reducedMotion ? 1.1 : 1)
    .position(lockCenter)
  }
}

/// Lab hooks for a held mic. UI tests post these Darwin notifications to
/// begin a hold, as a touch landing on the mic would, and to cancel it, so
/// they can read the screen while it's held: XCUITest's own press blocks
/// until the finger lifts. The lab also sees the hold layer, which is
/// otherwise hidden from accessibility.
struct DictationLabTriggers: ViewModifier {
  let isEnabled: Bool
  let onHold: () -> Void
  let onCancel: () -> Void

  static let hold = "ai.opencode.lab.dictation-hold"
  static let cancel = "ai.opencode.lab.dictation-cancel"

#if DEBUG
  static var exposesHoldLayer: Bool { LabMarks.isEnabled }

  /// Forwards the Darwin notifications to the main thread's notification center, once.
  static let bridge: Void = LabDarwinNotifications.forward([hold, cancel]) { Notification.Name($0) }

  func body(content: Content) -> some View {
    if isEnabled, LabMarks.isEnabled {
      content
        .onAppear { Self.bridge }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name(Self.hold))) { _ in onHold() }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name(Self.cancel))) { _ in onCancel() }
    } else {
      content
    }
  }
#else
  static let exposesHoldLayer = false

  func body(content: Content) -> some View { content }
#endif
}

/// The bar and its hold layer fade in where they sit.
struct DictationBarTransition: Transition {
  let reducedMotion: Bool

  func body(content: Content, phase: TransitionPhase) -> some View {
    content
      .opacity(phase.isIdentity ? 1 : 0) // tap-target: ok a transition's fade: the bar is arriving or leaving
      .scaleEffect(phase.isIdentity || reducedMotion ? 1 : 0.98)
  }

  /// In with this transition; out by `DictationBarPresence` first, so the
  /// removal itself is invisible.
  /// Arrives with the composer's fold (`layout` closing).
  static func appearing(reducedMotion: Bool) -> AnyTransition {
    .asymmetric(
      insertion: AnyTransition(Self(reducedMotion: reducedMotion))
        .animation(Motion.layout.animation(.exit, reduceMotion: reducedMotion)),
      removal: .identity
    )
  }
}

/// Leaving is state, not a removal transition: a removed view is frozen in a
/// space that rides the composer's top edge as it unfolds, so the bar would
/// float up the composer while it faded. Kept mounted, it fades out in place
/// (its circle shrinking back to the mic) on `microOut`, and `onLeft` runs
/// once that fade has finished, to take it out of the tree. Locked again
/// mid-fade, it comes back from where it is and stays.
struct DictationBarPresence: ViewModifier {
  let isLeaving: Bool
  let reducedMotion: Bool
  var onLeft: () -> Void = {}
  @State private var faded = false
  @State private var generation = 0

  func body(content: Content) -> some View {
    content
      .environment(\.dictationBarIsLeaving, isLeaving)
      .opacity(faded ? 0 : 1) // tap-target: ok the leaving bar stops taking touches below and leaves the tree when its fade ends
      .scaleEffect(faded ? MotionReduce.scale(Motion.swapScale.value, reduceMotion: reducedMotion) : 1)
      .allowsHitTesting(!isLeaving)
      .onChange(of: isLeaving, initial: true) { _, leaving in fade(out: leaving) }
  }

  private func fade(out leaving: Bool) {
    guard leaving || faded else { return }
    generation &+= 1
    let token = generation
    withAnimation(Motion.microIn.animation(leaving ? .exit : .enter, reduceMotion: reducedMotion), completionCriteria: .removed) {
      faded = leaving
    } completion: {
      guard token == generation, leaving else { return }
      onLeft()
    }
  }
}

private extension EnvironmentValues {
  @Entry var dictationBarIsLeaving = false
}

extension EnvironmentValues {
  /// The meter the dictation bar's scope and hold circle follow: the mic's
  /// unless a view scripts its own (the welcome's story).
  @Entry var dictationLevels = DictationLevels.shared
}

/// The live input level, eased for the hold circle's swell: quick to rise,
/// slower to fall, never the raw per-buffer value.
final class DictationLevelFollower {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private var value: Float = 0
  private var last: Date?

  func step(to target: Float, at date: Date) -> Float {
    let elapsed = Float(min(0.1, date.timeIntervalSince(last ?? date)))
    last = date
    let rate: Float = target > value ? 18 : 6
    value += (target - value) * min(1, elapsed * rate)
    return value
  }
}
