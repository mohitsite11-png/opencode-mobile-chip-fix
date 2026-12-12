import SwiftUI
import UIKit

nonisolated extension ComposerTunables {
  static let keyboardChipTravel = Tunable<CGFloat>("composer.keyboard.chipTravel", "Model reveal travel", default: 6, in: 0...16, step: 0.5)
  static let keyboardChipBlur = Tunable<CGFloat>("composer.keyboard.chipBlur", "Model reveal blur", default: 3, in: 0...4, step: 0.25)
}

extension DockedKeyboard {
  /// Rides the keyboard: UIKit's own measured curve (`animation`), or
  /// `Motion.reduced` under Reduce Motion, where nothing travels with it.
  static func ride(reduceMotion: Bool) -> Animation {
    reduceMotion ? Motion.reduced.animation(reduceMotion: true) : animation
  }
}

/// Only this small subtree observes the keyboard's display frames. Focus is an
/// intent, not a layout clock: it changes before show and after interactive hide.
struct ComposerKeyboardMorph<Content: View>: View {
  let focused: Bool
  let expanded: Bool
  let pinned: Bool
  let reducedMotion: Bool
  @ViewBuilder var content: Content
  @State private var keyboard = ComposerKeyboardProgress()
  /// `pinned` on the keyboard's curve: a draft or panel holding the row
  /// open (or letting it go) moves it like the keyboard would.
  @State private var pinnedProgress: CGFloat?
  @State private var reducedExpanded: Bool?
  /// Focus gained: the row opens on the keyboard's spring from the same
  /// frame, whether or not the keyboard's guide follows (it lags behind a
  /// sheet's dismissal, and the row then popped open after the keys landed).
  @State private var focusProgress: CGFloat = 0

  var body: some View {
    content
      .environment(keyboard)
      .environment(\.composerKeyboardPose, ComposerKeyboardPose(
        expanded: expanded, layoutExpanded: reducedMotion ? reducedExpanded ?? expanded : expanded,
        pinned: max(pinnedProgress ?? (pinned ? 1 : 0), focusProgress), reducedMotion: reducedMotion
      ))
      .onChange(of: focused) { _, focused in
        guard !reducedMotion else { return }
        if focused {
          withAnimation(keyboard.progress > 0.99 ? nil : DockedKeyboard.focusAnimation) { focusProgress = 1 }
        } else {
          // Leaving, the keyboard's own frames close the row (a drag follows
          // the finger); hand over without a jump.
          withTransaction(Transaction(animation: nil)) { focusProgress = 0 }
        }
      }
      .onChange(of: keyboard.progress > 0.99) { _, up in
        // Up with the keyboard, its frames own the row again.
        if up { withTransaction(Transaction(animation: nil)) { focusProgress = 0 } }
      }
      // Under Reduce Motion the layout switches at once. Focus changes inside
      // UIKit's keyboard animation, which would animate the switch with the
      // keys, so it lands a run-loop turn later, outside it.
      .onChange(of: expanded) { _, expanded in
        guard reducedMotion else { reducedExpanded = nil; return }
        DispatchQueue.main.async {
          withTransaction(Transaction(animation: nil)) { reducedExpanded = expanded }
        }
      }
      .onAppear { if reducedMotion { reducedExpanded = expanded } }
      .background { ComposerKeyboardProbe(progress: keyboard, focused: focused) }
      .onChange(of: pinned) { _, pinned in
        // Already open with the keyboard: nothing moves.
        let animation = pinned && keyboard.progress > 0.99 ? nil : DockedKeyboard.focusAnimation
        withAnimation(animation) { pinnedProgress = pinned ? 1 : 0 }
      }
      #if DEBUG
      .onChange(of: expanded) { _, expanded in
        ComposerKeyboardTrace.expanded(expanded)
      }
      #endif
  }
}

struct ComposerKeyboardPose {
  var expanded = false
  /// Under Reduce Motion, `expanded` as the layout switches to it.
  var layoutExpanded = false
  /// 0...1, how far `pinned` holds the row open.
  var pinned: CGFloat = 0
  var reducedMotion = false

  /// The row's expansion for the keyboard's `progress`.
  func expansion(keyboard progress: CGFloat) -> CGFloat {
    reducedMotion ? (layoutExpanded ? 1 : 0) : max(pinned, progress)
  }
}

extension EnvironmentValues {
  @Entry var composerKeyboardPose = ComposerKeyboardPose()
}

/// Observation stays on these tiny layout/effect nodes. Rebuilding the session's
/// entire composer closure per display frame stalls an interactive drag.
struct KeyboardDrivenComposerLayout<Content: View>: View {
  var inline: ComposerLayout.Inline?
  @ViewBuilder let content: Content
  @Environment(ComposerKeyboardProgress.self) private var keyboard
  @Environment(\.composerKeyboardPose) private var pose
  var body: some View {
    ComposerLayout(progress: inline != nil ? 0 : pose.expansion(keyboard: keyboard.progress), inline: inline) {
      content
    }
  }
}

/// The row's expansion, frame by frame, for the field's top inset: it grows
/// inside the text view (`ComposerTextInput.topInsetFraction`), so an
/// overflowing draft scrolls up to the glass's edge. `ComposerLayout` takes the
/// same share of `expandedTopInset` back out of the field's height.
struct KeyboardDrivenTextInset<Content: View>: View {
  var inline: Bool
  @ViewBuilder let content: (CGFloat) -> Content
  @Environment(ComposerKeyboardProgress.self) private var keyboard
  @Environment(\.composerKeyboardPose) private var pose
  var body: some View {
    Inset(expansion: inline ? 0 : pose.expansion(keyboard: keyboard.progress), content: content)
  }

  /// Interpolated like `ComposerLayout.progress`, frame by frame.
  private struct Inset: View, Animatable {
    var expansion: CGFloat
    let content: (CGFloat) -> Content
    var animatableData: CGFloat {
      get { expansion }
      set { expansion = newValue }
    }
    var body: some View { content(expansion) }
  }
}

struct ComposerKeyboardSpacing: ViewModifier, Animatable {
  var top = false
  /// The side margins at rest and with the keyboard up, interpolated on the
  /// keyboard's progress like the bottom gap; nil adds none.
  var sides: (rest: CGFloat, keyboard: CGFloat)?
  /// 0 … 1 folded for dictation. Animated with the fold, so the top inset
  /// it adds changes the composer's height a frame at a time too.
  var fold: CGFloat = 0
  /// The bottom safe area the resting gap may reach into: nil for the
  /// window's, 0 in Catch Up's card (`ComposerTunables.bottomPadding`).
  var safeBottom: CGFloat?
  @Environment(ComposerKeyboardProgress.self) private var keyboard
  @Environment(\.composerKeyboardPose) private var pose

  init(top: Bool = false, recording: Bool = false, sides: (rest: CGFloat, keyboard: CGFloat)? = nil, safeBottom: CGFloat? = nil) {
    self.top = top
    self.fold = recording ? 1 : 0
    self.sides = sides
    self.safeBottom = safeBottom
  }

  var animatableData: CGFloat {
    get { fold }
    set { fold = newValue }
  }

  func body(content: Content) -> some View {
    let expansion = pose.expansion(keyboard: keyboard.progress)
    content
      .padding(.horizontal, sides.map { $0.rest + ($0.keyboard - $0.rest) * keyboard.progress } ?? 0)
      .padding(top ? .top : .bottom, top
        ? ComposerTunables.innerVertical.value * (1 - expansion * (1 - fold))
        : ComposerTunables.bottomPadding(keyboard: keyboard.progress, safeBottom: safeBottom ?? keyboard.windowBottom))
  }
}

struct ComposerKeyboardReveal: ViewModifier {
  var recording: Bool
  /// The row's own fade into and out of the dictation bar (quick out,
  /// in after the bar has cleared), not the fold's height animation.
  var fading: Animation?
  @Environment(ComposerKeyboardProgress.self) private var keyboard
  @Environment(\.composerKeyboardPose) private var pose
  /// Under Reduce Motion the controls cross-fade on `Motion.reduced` instead
  /// of riding the row's expansion, and stay mounted until that fade is
  /// removed (`leaving`), whichever change came last (`generation`).
  @State private var reducedShown = false
  @State private var leaving = false
  @State private var generation = 0
  func body(content: Content) -> some View {
    let progress = pose.expansion(keyboard: keyboard.progress)
    // Collapsed and settled, the controls leave the hierarchy, and with it
    // VoiceOver. The effects sit outside, so a remount fades in from where
    // the reveal is.
    let mounted = pose.expanded || progress > 0 || keyboard.isAnimating || leaving
    Group { if mounted { content } }
      .animation(fading) { $0.opacity(recording ? 0 : 1) }
      .modifier(Effect(progress: pose.reducedMotion ? (reducedShown ? 1 : 0) : progress, reducedMotion: pose.reducedMotion))
      .allowsHitTesting(pose.expanded && progress > 0.95 && !recording)
      .accessibilityHidden(!pose.expanded || progress <= 0.95 || recording)
      .onAppear { reducedShown = pose.expanded }
      .onChange(of: pose.reducedMotion) { reducedShown = pose.expanded }
      .onChange(of: pose.expanded) { _, expanded in
        guard pose.reducedMotion else { return }
        generation += 1
        let token = generation
        leaving = !expanded
        withAnimation(Motion.reduced.animation(reduceMotion: true), completionCriteria: .removed) {
          reducedShown = expanded
        } completion: {
          if token == generation { leaving = false }
        }
      }
  }

  /// Interpolated frame by frame: controls mounted by an animated change
  /// (focus or a draft opening the row) rise their travel too, rather than
  /// appearing in place and only fading.
  private struct Effect: ViewModifier, Animatable {
    var progress: CGFloat
    let reducedMotion: Bool
    var animatableData: CGFloat {
      get { progress }
      set { progress = newValue }
    }
    func body(content: Content) -> some View {
      content
        .opacity(progress)
        .blur(radius: reducedMotion ? 0 : (1 - progress) * ComposerTunables.keyboardChipBlur.value)
        .offset(y: reducedMotion ? 0 : (1 - progress) * ComposerTunables.keyboardChipTravel.value)
    }
  }
}

/// Public layout-guide geometry, including interactive dismissal and reversals.
/// No timer guesses and no second spring following the system's spring.
@MainActor @Observable
final class ComposerKeyboardProgress {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private(set) var progress: CGFloat = 0
  /// Riding the keyboard's curve after an animated keyboard change.
  private(set) var isAnimating = false
  /// The window's bottom safe area (never the keyboard's): 0 where there's
  /// no home indicator, which the resting bottom gap mustn't reach past.
  private(set) var windowBottom: CGFloat?
  @ObservationIgnored weak var marker: UIView?
  @ObservationIgnored weak var window: UIWindow?
  /// The field wants the keys (`ComposerKeyboardProbe`'s `focused`).
  @ObservationIgnored var focusIntent = false
  @ObservationIgnored private var travel: CGFloat = 0
  @ObservationIgnored private var quietFrames = 0
  @ObservationIgnored private var lastY: CGFloat?
  /// Frames sampled since the last wake.
  @ObservationIgnored private(set) var ticks = 0
  /// Until then UIKit is animating the keys and the animation owns progress.
  @ObservationIgnored private var animatedUntil: CFTimeInterval = 0
  @ObservationIgnored private var animations = 0
  @ObservationIgnored private lazy var link = MotionDisplayLink(surface: "composer.keyboard") { [weak self] _ in
    self?.sample() ?? .stop
  }
  var isSampling: Bool { link.isRunning }

  func noteWindowBottom(_ bottom: CGFloat) {
    if windowBottom != bottom { windowBottom = bottom }
  }

  /// `duration` is UIKit's for an animated keyboard change. Its layout guide
  /// lands on the end frame at once while the keys animate out of process,
  /// so an animated change rides the keyboard's own curve to where it ends;
  /// sampling still follows a finger-driven keyboard frame by frame.
  func wake(endFrame: CGRect? = nil, duration: Double = 0) {
    if let endFrame, let window {
      let frame = window.convert(endFrame, from: window.screen.coordinateSpace)
      let height = max(0, window.bounds.maxY - window.safeAreaInsets.bottom - frame.minY)
      if height > 0 { travel = height }
      let target = travel > 1 && !excluded ? min(1, max(0, height / travel)) : 0
      if isActive, duration > 0, let animation = DockedKeyboard.focusAnimation, abs(target - progress) > 0.0001 {
        animatedUntil = CACurrentMediaTime() + duration
        animations += 1
        let animationID = animations
        isAnimating = true
        withAnimation(animation, completionCriteria: .removed) {
          progress = target
        } completion: { [weak self] in
          guard let self, animations == animationID else { return }
          isAnimating = false
        }
      }
    }
    quietFrames = 0
    ticks = 0
    link.start()
  }

  func stop() { link.stop() }

  /// The keys leave with the app and come back with it: in the background the
  /// row holds where it was, so the transcript above it doesn't move, and
  /// `appBecameActive` picks the keyboard up again.
  private var isActive: Bool { UIApplication.shared.applicationState == .active }

  func appBecameActive() {
    wake(endFrame: DockedKeyboard.frameInScreen)
  }

  /// The card lays out without the keyboard (drawer search's keys, or keys
  /// leaving for another session): the composer rests as if it were down.
  private var excluded: Bool { DrawerKeyboardHold.excludesKeyboard }

  /// Excluded, the composer drops to rest in the same frame, like the card.
  func exclusionChanged() {
    if excluded {
      animations += 1
      animatedUntil = 0
      isAnimating = false
      if progress != 0 { withTransaction(Transaction(animation: nil)) { progress = 0 } }
    }
    wake()
  }

  /// Nothing can move the row: it rests, the field doesn't want the keys,
  /// and no keyboard is on screen or on its way (its last frame ends below
  /// the screen, or there was none). A launch, a session appearing or the
  /// app coming back with the keyboard down then samples once, not through
  /// the startup wait; a keyboard on its way wakes the link again.
  private var restsWithoutKeyboard: Bool {
    guard !focusIntent, !isAnimating, progress == 0, let window else { return false }
    guard let keys = DockedKeyboard.frameInScreen else { return true }
    return keys.height <= 1 || keys.minY >= window.screen.bounds.maxY - 1
  }

  private func sample() -> MotionDisplayLink.Action {
    guard let marker, let window, marker.window === window else { return .stop }
    ticks += 1
    let layer = marker.layer.presentation() ?? marker.layer
    let root = window.layer.presentation() ?? window.layer
    let y = layer.convert(layer.bounds, to: root).minY
    guard y > 0 else { return ticks < 30 && !restsWithoutKeyboard ? .continue : .stop }
    let height = max(0, window.bounds.maxY - window.safeAreaInsets.bottom - y)
    if height <= 0.5, restsWithoutKeyboard { return .stop }
    if travel <= 1 { travel = height }
    let next = travel > 1 && !excluded ? min(1, max(0, height / travel)) : 0
    #if DEBUG
    if ComposerKeyboardTrace.enabled {
      var geometry = ComposerExpandTrace.shared.keyboardGeometry(in: window)
      geometry["keyboard"] = [y, next]
      if let data = try? JSONEncoder().encode(geometry), let detail = String(data: data, encoding: .utf8) {
        MotionXRay.shared.noteEvent(kind: "keyboard", name: "presentation", detail: detail)
      }
    }
    #endif
    if isActive, CACurrentMediaTime() >= animatedUntil, abs(next - progress) > 0.0001 {
      withTransaction(Transaction(animation: nil)) { progress = next }
    }
    quietFrames = lastY.map { abs(y - $0) < 0.01 } == true ? quietFrames + 1 : 0
    lastY = y
    // Wait through the commit at the beginning, stop at rest. Guide layout
    // changes and keyboard notifications wake us again during a slow drag.
    return ticks > 30 && quietFrames > 12 ? .stop : .continue
  }
}

private struct ComposerKeyboardProbe: UIViewRepresentable {
  let progress: ComposerKeyboardProgress
  let focused: Bool
  func makeUIView(context: Context) -> Probe { Probe(progress: progress) }
  func updateUIView(_ view: Probe, context: Context) {
    if view.focusIntent != focused {
      view.focusIntent = focused
      progress.focusIntent = focused
      progress.wake()
    }
  }
  static func dismantleUIView(_ view: Probe, coordinator: ()) { view.detach() }

  final class Marker: UIView {
    weak var progress: ComposerKeyboardProgress?
    override var center: CGPoint {
      didSet { if center != oldValue { progress?.wake() } }
    }
    override var frame: CGRect {
      didSet { if frame != oldValue { progress?.wake() } }
    }
    override func layoutSubviews() { super.layoutSubviews(); progress?.wake() }
  }

  final class Probe: UIView {
    let progress: ComposerKeyboardProgress
    var focusIntent = false
    private var marker: Marker?
    private var observer: NSObjectProtocol?
    private var exclusionObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    init(progress: ComposerKeyboardProgress) {
      self.progress = progress
      super.init(frame: .zero)
      isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    /// A rotation changes the window's bottom safe area too (21 pt in landscape).
    override func safeAreaInsetsDidChange() {
      super.safeAreaInsetsDidChange()
      if let window { progress.noteWindowBottom(window.safeAreaInsets.bottom) }
    }
    override func didMoveToWindow() {
      super.didMoveToWindow()
      detach()
      guard let window else { return }
      guard let owner = window.rootViewController?.view else { return }
      let marker = Marker()
      marker.progress = progress
      marker.isUserInteractionEnabled = false
      marker.accessibilityElementsHidden = true
      marker.translatesAutoresizingMaskIntoConstraints = false
      // Keep the marker beside the hosting view. SwiftUI owns its subviews
      // and may remove a UIKit child added directly to that hierarchy.
      window.addSubview(marker)
      NSLayoutConstraint.activate([
        marker.leadingAnchor.constraint(equalTo: owner.leadingAnchor),
        marker.topAnchor.constraint(equalTo: owner.keyboardLayoutGuide.topAnchor),
        marker.widthAnchor.constraint(equalToConstant: 1),
        marker.heightAnchor.constraint(equalToConstant: 1),
      ])
      self.marker = marker
      progress.marker = marker
      progress.window = window
      progress.noteWindowBottom(window.safeAreaInsets.bottom)
      owner.setNeedsLayout()
      observer = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak progress] note in
        let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0
        MainActor.assumeIsolated { progress?.wake(endFrame: end, duration: duration) }
      }
      exclusionObserver = NotificationCenter.default.addObserver(forName: DrawerKeyboardHold.excludesKeyboardChanged, object: nil, queue: .main) { [weak progress] _ in
        MainActor.assumeIsolated { progress?.exclusionChanged() }
      }
      activeObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak progress] _ in
        MainActor.assumeIsolated { progress?.appBecameActive() }
      }
      progress.wake(endFrame: DockedKeyboard.frameInScreen)
    }
    func detach() {
      if let observer { NotificationCenter.default.removeObserver(observer) }
      observer = nil
      if let exclusionObserver { NotificationCenter.default.removeObserver(exclusionObserver) }
      exclusionObserver = nil
      if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
      activeObserver = nil
      marker?.removeFromSuperview()
      marker = nil
      progress.stop()
    }
  }
}
