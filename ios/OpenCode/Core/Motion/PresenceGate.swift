import SwiftUI

/// Generation-guarded mount/unmount gate for animated SwiftUI surfaces.
///
/// Promoted from `JumpToLatestPill` (`OpenCode/SessionView.swift:1205-1279`).
/// Mounts immediately on `open == true`, drives `isPresented` inside
/// `withAnimation(..., completionCriteria: .removed)`, and unmounts only when
/// the latest generation's completion fires while `!wantsOpen`. Because Core
/// Animation owns `.removed` completion, it scales with `window.layer.speed`
/// (`AnimationTimeScale`) and survives rapid mid-flight reversals without
/// `Task.sleep` timers.
nonisolated struct PresenceGate: Equatable, Sendable {
  private(set) var wantsOpen: Bool
  private(set) var isPresented: Bool
  private(set) var isMounted: Bool
  private(set) var generation: Int = 0
  /// True while an outro animation is in flight waiting for `complete(generation:)`.
  private var isClosing = false

  init(isOpen: Bool = false) {
    self.wantsOpen = isOpen
    self.isPresented = isOpen
    self.isMounted = isOpen
    self.isClosing = false
  }

  /// Prepares the gate for `open`. Returns `nil` when the view just mounted
  /// and should wait for `onAppear` to trigger `beginAnimation(to:)`, or the
  /// generation token to pass to `complete(generation:)`.
  mutating func request(_ open: Bool) -> Int? {
    wantsOpen = open
    if open, !isMounted {
      isMounted = true
      isClosing = false
      return nil
    }
    return beginAnimation(to: open)
  }

  /// Starts or retargets the presentation animation toward `open`, returning
  /// the new generation token if a transition is needed. Repeated `false`
  /// calls while an outro is already in flight are idempotent no-ops.
  mutating func beginAnimation(to open: Bool) -> Int? {
    wantsOpen = open
    guard isPresented != open else {
      // Only unmount immediately if the view was mounted by `request(true)`
      // and cancelled before `beginAnimation(to: true)` ever started an intro.
      if !open, !isClosing {
        isMounted = false
      }
      return nil
    }
    generation &+= 1
    isPresented = open
    isClosing = !open
    return generation
  }

  /// Called from `withAnimation(..., completionCriteria: .removed)`'s completion
  /// block. Unmounts only if no newer transition has started and the surface
  /// still wants to be closed.
  @discardableResult
  mutating func complete(generation completedGeneration: Int) -> Bool {
    guard completedGeneration == generation, !wantsOpen else { return false }
    isMounted = false
    isClosing = false
    return true
  }
}

/// Gated blur + opacity + optional rise modifier for content entering or
/// leaving a morphing glass surface.
///
/// Promoted from `MorphReveal` (`OpenCode/ComposerMorph.swift:594-617`).
/// Once `progress >= 0.98` (or under `accessibilityReduceMotion`), `.blur(radius:)`
/// is clamped to `0` so resting open views pay zero offscreen GPU pass cost.
/// Down to `progress == 0`, blur stays active until `PresenceGate` unmounts the
/// closed view so SwiftUI never tears down the blur filter group on the last
/// frame of collapse (which would flash the unblurred layer for one frame).
struct MotionBlurReveal: ViewModifier, Animatable {
  var progress: CGFloat
  let maxBlur: CGFloat
  let rise: CGFloat
  var tracesComposerRow = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  /// Pure radius calculation exposed for unit testing.
  nonisolated static func blurRadius(progress: CGFloat, maxBlur: CGFloat, reduceMotion: Bool) -> CGFloat {
    let clamped = min(max(progress, 0), 1)
    guard !reduceMotion, clamped < 0.98 else { return 0 }
    return (1 - clamped) * maxBlur
  }

  /// Pure vertical offset calculation exposed for unit testing.
  nonisolated static func verticalOffset(progress: CGFloat, rise: CGFloat, reduceMotion: Bool) -> CGFloat {
    let clamped = min(max(progress, 0), 1)
    guard !reduceMotion else { return 0 }
    return (1 - clamped) * rise
  }

  func body(content: Content) -> some View {
    let clamped = min(max(progress, 0), 1)
    let opacity = clamped <= 0.02 ? 0 : Double(clamped)
    let radius = Self.blurRadius(progress: clamped, maxBlur: maxBlur, reduceMotion: reduceMotion)
    #if DEBUG
    let _ = tracesComposerRow
      ? ComposerExpandTrace.shared.recordRowReveal(
        (!reduceMotion && clamped > 0 && clamped < 0.98 && radius == 0) ? 1 : CGFloat(opacity)
      )
      : ()
    #endif
    let yOffset = Self.verticalOffset(progress: clamped, rise: rise, reduceMotion: reduceMotion)
    content
      .blur(radius: radius)
      .offset(y: yOffset)
      .opacity(opacity)
  }
}

extension View {
  /// Cross-fades content through a `0.02...0.98`-gated blur and optional
  /// vertical rise, collapsing to opacity-only under Reduce Motion.
  func motionBlurReveal(
    isShown: Bool,
    blur: Tunable<CGFloat> = Motion.blurPanel,
    rise: CGFloat = 0,
    tracesComposerRow: Bool = false
  ) -> some View {
    modifier(MotionBlurReveal(progress: isShown ? 1 : 0, maxBlur: blur.value, rise: rise, tracesComposerRow: tracesComposerRow))
  }

  /// Cross-fades content from an explicit `0...1` `progress` value through a
  /// `0.02...0.98`-gated blur and optional vertical rise.
  func motionBlurReveal(
    progress: CGFloat,
    blur: CGFloat,
    rise: CGFloat = 0
  ) -> some View {
    modifier(MotionBlurReveal(progress: progress, maxBlur: blur, rise: rise))
  }
}

// MARK: - Presence

/// Mounts `content` while `isOpen`, arriving from `MotionPose.entering(role)`
/// on the role and leaving to `MotionPose.leaving(role)` on its exit phase,
/// then unmounts once Core Animation reports the exit removed (`PresenceGate`;
/// no timers, so slow motion and mid-flight reversals hold). A leaving view
/// stops taking touches and VoiceOver focus at once.
struct MotionPresence<Content: View>: View {
  let isOpen: Bool
  let role: MotionRole
  let content: Content
  @State private var gate: PresenceGate
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  init(isOpen: Bool, role: MotionRole = .microIn, @ViewBuilder content: () -> Content) {
    self.isOpen = isOpen
    self.role = role
    self.content = content()
    _gate = State(initialValue: PresenceGate(isOpen: isOpen))
  }

  var body: some View {
    ZStack {
      if gate.isMounted {
        content
          .motionPose(pose, reduceMotion: reduceMotion)
          .allowsHitTesting(gate.wantsOpen)
          .accessibilityHidden(!gate.wantsOpen)
          .transition(.identity)
          .onAppear {
            guard gate.wantsOpen, !gate.isPresented else { return }
            animate(to: true) { $0.beginAnimation(to: true) }
          }
      }
    }
    .onChange(of: isOpen) { _, open in
      if open, !gate.isMounted {
        // Mounts at its entering pose; `onAppear` starts the entrance.
        _ = gate.request(true)
      } else {
        animate(to: open) { $0.request(open) }
      }
    }
  }

  private var pose: MotionPose {
    if gate.isPresented { return .identity }
    return gate.wantsOpen ? .entering(role) : .leaving(role)
  }

  private func animate(to open: Bool, _ change: (inout PresenceGate) -> Int?) {
    // The token the change will take if it starts a transition; a change
    // that starts none leaves the generation alone, so this never matches
    // a transition it didn't start.
    let token = gate.generation &+ 1
    withAnimation(role.animation(open ? .enter : .exit, reduceMotion: reduceMotion), completionCriteria: .removed) {
      _ = change(&gate)
    } completion: {
      gate.complete(generation: token)
    }
  }
}

extension View {
  /// Mounts this view while `isOpen`, on `role` (see `MotionPresence`).
  func motionPresence(isOpen: Bool, role: MotionRole = .microIn) -> some View {
    MotionPresence(isOpen: isOpen, role: role) { self }
  }
}

// MARK: - Transitions

/// Which way a label or number rolls as it swaps: `.up` brings the new one
/// in from below (a count going up), `.down` from above.
nonisolated enum MotionRollDirection: Sendable {
  case up, down
}

/// Draws `inserted` before a view arrives and `removed` once it has left.
struct MotionPoseTransition: Transition {
  var inserted: MotionPose
  var removed: MotionPose

  func body(content: Content, phase: TransitionPhase) -> some View {
    content.modifier(MotionPoseModifier(pose: phase == .willAppear ? inserted : phase == .didDisappear ? removed : .identity))
  }
}

extension AnyTransition {
  /// `microIn` in (from scale 0.85, blurred, clear), `microOut` out (to 0.96).
  static func motionMicro(reduceMotion: Bool) -> AnyTransition {
    motionPose(in: .microIn, on: .microIn, .enter, out: .swap, on: .microOut, .exit, reduceMotion: reduceMotion)
  }

  /// Replace, never sequence: the old one fades out (`swap` exit) on the
  /// same frame the new one fades in (`swap` enter), both through scale 0.96
  /// and a subtle blur.
  static func motionSwap(reduceMotion: Bool) -> AnyTransition {
    motionPose(in: .swap, on: .swap, .enter, out: .swap, on: .swap, .exit, reduceMotion: reduceMotion)
  }

  /// A swap that rolls `Motion.rollDistance` on `layout`, for numbers and labels.
  static func motionRoll(_ direction: MotionRollDirection, reduceMotion: Bool) -> AnyTransition {
    let distance = Motion.rollDistance.value * (direction == .up ? 1 : -1)
    return motionPose(in: .roll(distance), on: .layout, .enter, out: .roll(-distance), on: .layout, .enter, reduceMotion: reduceMotion)
  }

  private static func motionPose(
    in inserted: MotionPose, on insertRole: MotionRole, _ insertPhase: MotionPhase,
    out removed: MotionPose, on removeRole: MotionRole, _ removePhase: MotionPhase,
    reduceMotion: Bool
  ) -> AnyTransition {
    guard !reduceMotion else {
      return AnyTransition.opacity.animation(MotionRole.reduced.animation(reduceMotion: true))
    }
    return .asymmetric(
      insertion: AnyTransition(MotionPoseTransition(inserted: inserted, removed: .identity))
        .animation(insertRole.animation(insertPhase, reduceMotion: false)),
      removal: AnyTransition(MotionPoseTransition(inserted: .identity, removed: removed))
        .animation(removeRole.animation(removePhase, reduceMotion: false))
    )
  }
}

private struct MotionTransitionModifier: ViewModifier {
  enum Kind { case micro, swap, roll(MotionRollDirection) }
  let kind: Kind
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  @ViewBuilder
  func body(content: Content) -> some View {
    switch kind {
    case .micro: content.transition(.motionMicro(reduceMotion: reduceMotion))
    case .swap: content.transition(.motionSwap(reduceMotion: reduceMotion))
    case let .roll(direction): content.transition(.motionRoll(direction, reduceMotion: reduceMotion))
    }
  }
}

extension View {
  /// Inserted on `microIn`, removed on `microOut` (`AnyTransition.motionMicro`).
  func motionMicroTransition() -> some View {
    modifier(MotionTransitionModifier(kind: .micro))
  }

  /// Swapped on the same frame as what it replaces (`AnyTransition.motionSwap`).
  func motionSwapTransition() -> some View {
    modifier(MotionTransitionModifier(kind: .swap))
  }

  /// Rolled in and out `direction` (`AnyTransition.motionRoll`).
  func motionRollTransition(_ direction: MotionRollDirection) -> some View {
    modifier(MotionTransitionModifier(kind: .roll(direction)))
  }
}

/// Shows `content(value)` and, when `value` changes, swaps the old for the
/// new on the same frame (or rolls them, for numbers and labels).
struct MotionSwap<Value: Hashable, Content: View>: View {
  let value: Value
  var roll: MotionRollDirection?
  @ViewBuilder let content: (Value) -> Content

  init(_ value: Value, roll: MotionRollDirection? = nil, @ViewBuilder content: @escaping (Value) -> Content) {
    self.value = value
    self.roll = roll
    self.content = content
  }

  var body: some View {
    ZStack {
      if let roll {
        content(value).id(value).motionRollTransition(roll)
      } else {
        content(value).id(value).motionSwapTransition()
      }
    }
  }
}

// MARK: - UIKit

/// The UIKit side of `PresenceGate`: runs a show or hide on its role and
/// reports completion only for the latest one, so a hide caught by a show
/// never removes the view it's showing.
///
///     gate.transition(to: false, role: .microOut, reduceMotion: MotionReduce.isEnabled) {
///       badge.alpha = 0
///     } completion: { isOpen in
///       if !isOpen { badge.removeFromSuperview() }
///     }
@MainActor
final class UIKitPresenceGate {
  private(set) var isOpen: Bool
  private(set) var generation = 0
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  init(isOpen: Bool = false) {
    self.isOpen = isOpen
  }

  /// Animates toward `open` on `role` (its exit phase when closing).
  /// `completion` runs once the latest transition finishes, with where it ended.
  func transition(
    to open: Bool,
    role: MotionRole,
    reduceMotion: Bool,
    velocity: CGFloat = 0,
    animations: @escaping () -> Void,
    completion: @escaping (_ isOpen: Bool) -> Void = { _ in }
  ) {
    isOpen = open
    generation &+= 1
    let token = generation
    role.animate(open ? .enter : .exit, reduceMotion: reduceMotion, velocity: velocity, animations: animations) { [weak self] _ in
      guard let self, token == self.generation else { return }
      completion(open)
    }
  }
}
