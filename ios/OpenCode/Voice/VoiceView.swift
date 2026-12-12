import ComposableArchitecture
import os
import SwiftUI

extension View {
  /// The composer capsule's glass, growing up out of the bar for a pending
  /// request's panel (D-31 B) or the call's rows (`VoiceCallRowsPanel`). `panel` stands on the bar at its
  /// own height; `panelExtent` is the room above the bar it's laid out in,
  /// held steady while the glass grows or folds, and `panelReveal` is how
  /// far up the glass and the panel show, which only draws (a mask and the
  /// glass's shape), so nothing is laid out again mid-fold.
  ///
  /// Anything else that transforms the composer (the model list) grows the
  /// same glass the same way, through `expansion`: one shape, never a second
  /// glass, drawn above the bar so the session's insets never move.
  func composerSurface(
    panel: some View, panelExtent: CGFloat, panelReveal: CGFloat, panelShown: Bool,
    expansion: ComposerExpansion? = nil, controlsTakeTouches: Bool = false, panelHidden: Bool = false
  ) -> some View {
    modifier(ComposerSurface(
      panel: panel, panelExtent: panelExtent, panelReveal: panelReveal, panelShown: panelShown,
      expansion: expansion, controlsTakeTouches: controlsTakeTouches, panelHidden: panelHidden
    ))
  }
}

/// Something the composer's own glass grows into, above the bar (the model
/// list). Its content is laid out once at the full open height, its top
/// riding the glass's top edge like a sheet's, while the bar's own contents
/// fade out beneath it. It can rest at more than one height (detents): a
/// drag moves the glass with the finger, and settling springs it to its
/// next rest with the finger's speed.
struct ComposerExpansion {
  /// Grown, or growing.
  var isOpen: Bool
  /// Drawn: open, or shrinking back into the bar.
  var isShown: Bool
  /// How far above the bar the glass reaches when open, as it is now: its
  /// rest, or under a finger.
  var extent: CGFloat
  /// The tallest it can rest at: the content is laid out at this height.
  var fullExtent: CGFloat
  var content: AnyView
  var onDismiss: () -> Void
  /// A finger moves it: the glass follows at once.
  var isTracking = false
  /// Bumped as it settles to a rest (a drag let go, a detent chosen), so
  /// the glass springs there, from `settleVelocity` (points a second, up).
  var settle = 0
  var settleVelocity: CGFloat = 0
  /// Where the glass is drawn, frame by frame: a drag that begins mid-spring
  /// starts from there, so a finger catches the moving glass.
  var drawn: ComposerExpansionDrawn? = nil
  /// How far the glass reaches, held by whoever opens it, so the opening can
  /// set it in its own animation: the glass then grows on the tap's first
  /// frame instead of waiting for the surface to notice (two frames).
  var reach: ComposerExpansionReach? = nil
  /// Opening while the keyboard leaves, or folding while it comes back,
  /// shares the keyboard's spring, so the bar's move and the glass's are one
  /// motion. Retargeting on the detent spring would add a second one.
  var ridesKeyboard = false

  /// The glass growing out of the bar on `Motion.panelOpen` and folding
  /// back on `Motion.panelClose`. Under Reduce Motion the glass doesn't grow
  /// (nil): it cross-fades.
  static func animation(opening: Bool, reduceMotion: Bool) -> Animation? {
    if reduceMotion { return nil }
    return ModelPickerTunables.glass(opening: opening)
  }

  /// What the bar's row and the expansion's content ride when the glass
  /// doesn't grow: Reduce Motion's cross-fade, or nothing, since the glass's
  /// reach draws them frame by frame (`ReachFade`).
  static func crossFade(reduceMotion: Bool) -> Animation? {
    guard reduceMotion else { return nil }
    return Motion.reduced.animation(reduceMotion: true)
  }

  /// How far above the bar the glass has to be for the bar's own row to
  /// show (below it) or the expansion's content (above it). Both are read
  /// from the glass's reach as drawn, frame by frame, so the two never show
  /// at once: closing, the bar's row fades in over the last stretch. The two
  /// ranges overlap a little (the content arriving out of a blur), so the
  /// glass is never empty between them, and the bar's row is whole before
  /// the spring's slow tail.
  static var barFade: ClosedRange<CGFloat> {
    Self.range(ModelPickerTunables.barFadeStart.value, ModelPickerTunables.barFadeEnd.value)
  }
  static var contentFade: ClosedRange<CGFloat> {
    Self.range(ModelPickerTunables.contentFadeStart.value, ModelPickerTunables.contentFadeEnd.value)
  }
  /// About how long the opening or closing spring takes to settle.
  static var settle: TimeInterval { ModelPickerTunables.settle.value }

  private static func range(_ start: CGFloat, _ end: CGFloat) -> ClosedRange<CGFloat> {
    min(start, end)...max(start, end, min(start, end) + 1)
  }
}

/// How far an expansion's glass reaches (the model value it animates to).
@MainActor
@Observable
final class ComposerExpansionReach {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  var value: CGFloat = 0
}

/// How far an expansion's glass reaches as drawn this frame (`ComposerExpansion.drawn`).
@MainActor
final class ComposerExpansionDrawn {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  var reach: CGFloat = 0
  /// Runs once, just after the frame where the glass first draws growth:
  /// work that would hold that frame back waits for it (`afterFirstGrowth`).
  private var pending: [() -> Void] = []

  func afterFirstGrowth(_ work: @escaping () -> Void) {
    pending.append(work)
  }

  func cancelPending() {
    pending = []
  }

  fileprivate func grew(_ reach: CGFloat) {
    guard reach > 0.5, !pending.isEmpty else { return }
    let work = pending
    pending = []
    // Read inside a view's update: run after it.
    DispatchQueue.main.async { work.forEach { $0() } }
  }
  #if DEBUG
  /// `-lab-expansion-latency`: when the panel was asked to open, and how long
  /// until its glass first drew any growth (ms), for UI tests.
  var openedAt: CFTimeInterval?
  var latencies: [Int] = []
  func drew(_ reach: CGFloat) {
    guard reach > 0.5, let openedAt else { return }
    expansionSignposter.emitEvent("expansion-first-growth")
    latencies.append(Int((CACurrentMediaTime() - openedAt) * 1000))
    self.openedAt = nil
    // Read inside a view's update: tell the probe after it, never during.
    let value = latencies.map(String.init).joined(separator: " ")
    DispatchQueue.main.async { NotificationCenter.default.post(name: .labExpansionLatency, object: value) }
  }
  #endif
}

#if DEBUG
/// Points of Interest around the model list's opening, for Instruments.
let expansionSignposter = OSSignposter(subsystem: "ai.opencode.mobilecode", category: .pointsOfInterest)

extension Notification.Name {
  static let labExpansionLatency = Notification.Name("lab-expansion-latency")
}

/// `-lab-expansion-latency`: the model list's opening latencies, as an
/// accessibility value UI tests read.
struct ExpansionLatencyProbe: View {
  @State private var value = ""
  private let isEnabled = UserDefaults.standard.bool(forKey: "lab-expansion-latency")

  var body: some View {
    if isEnabled {
      Color.clear
        .frame(width: 1, height: 1)
        .accessibilityElement()
        .accessibilityIdentifier("expansion-latency")
        .accessibilityValue(value)
        .onReceive(NotificationCenter.default.publisher(for: .labExpansionLatency)) { value = $0.object as? String ?? "" }
    }
  }
}
#endif

/// Records the reach as each frame of its animation draws. A view of its
/// own (drawn clear behind the glass), not a modifier returning its content
/// untouched: SwiftUI can skip such a modifier's body altogether once it can
/// see through its opaque type, and this is read every frame.
private struct DrawnReach: View, Animatable {
  var reach: CGFloat
  let drawn: ComposerExpansionDrawn?

  var animatableData: CGFloat {
    get { reach }
    set { reach = newValue }
  }

  var body: some View {
    drawn?.reach = reach
    drawn?.grew(reach)
    #if DEBUG
    drawn?.drew(reach)
    #endif
    return Color.clear
  }
}

/// Opacity read from the glass's reach as it animates (an animatable
/// modifier, so every frame of the spring gets its own value).
private struct ReachFade: ViewModifier, Animatable {
  var reach: CGFloat
  let range: ClosedRange<CGFloat>
  /// Visible above the range (the expansion's content) or below it (the bar's row).
  let showsAbove: Bool
  /// Arriving out of a blur, and leaving into one.
  var blurs = false
  /// Never fainter than this: under a finger the content keeps a trace, so
  /// the drag that's moving it (on its grabber) isn't cancelled as it fades.
  var minimum: Double = 0

  var animatableData: CGFloat {
    get { reach }
    set { reach = newValue }
  }

  func body(content: Content) -> some View {
    let t = min(max((reach - range.lowerBound) / max(range.upperBound - range.lowerBound, 1), 0), 1)
    let shown = showsAbove ? t : 1 - t
    // No blur on content all but gone or all but whole: it costs a full
    // pass over the list each frame and shows nothing.
    let radius = blurs && shown > 0.04 && shown < 0.98 ? (1 - shown) * ModelPickerTunables.revealBlur.value : 0
    content
      .blur(radius: radius)
      .opacity(max(Double(shown), minimum))
  }
}

struct ComposerSurface<Panel: View>: ViewModifier {
  let panel: Panel
  let panelExtent: CGFloat
  let panelReveal: CGFloat
  /// The panel is up: the glass is the full surface (under Reduce Motion,
  /// the full shape fades in over the bar's).
  let panelShown: Bool
  var expansion: ComposerExpansion? = nil
  /// The composer is open for typing: its controls (the model, the level,
  /// +, the mic) take the touches, so the capsule's glass doesn't react to
  /// them as a whole.
  var controlsTakeTouches = false
  /// Something over the composer (the Living Orb's card) hides the panel
  /// from VoiceOver too.
  var panelHidden = false
  /// The bar's own height, so an expansion's content can cover it too.
  @State private var barHeight: CGFloat = 0
  /// How far the glass reaches above the bar for an expansion, as drawn:
  /// animated here, since an expansion arrives already open.
  @State private var localReach = ComposerExpansionReach()
  @State private var lastExpansionReach: ComposerExpansionReach?
  private var reachBox: ComposerExpansionReach {
    expansion?.reach ?? lastExpansionReach ?? localReach
  }
  private var expansionReach: CGFloat {
    get { reachBox.value }
    nonmutating set { reachBox.value = newValue }
  }
  /// Until when the reach is still on its opening or closing spring.
  @State private var expansionMotionEnds = Date.distantPast
  /// The last settle the glass sprang to.
  @State private var expansionSettle = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.composerGlassOwnedByOnePicker) private var composerGlassOwnedByOnePicker

  func body(content: Content) -> some View {
    let expansionOpen = expansion?.isOpen == true
    let expansionTarget = expansionOpen || (reduceMotion && expansion?.isShown == true) ? expansion?.extent ?? 0 : 0
    let expanding = expansionReach > 0 || expansionOpen
    let extent = max(panelExtent, expansionReach)
    let surface = VStack(spacing: 0) {
      // The room the glass grows into above the bar.
      Color.clear
        .frame(height: extent)
        .allowsHitTesting(false)
      content
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { barHeight = $0 }
        // Under an expansion the bar's row fades with the glass's reach, so
        // it only shows once the glass has nearly settled back onto it.
        .modifier(ReachFade(reach: reduceMotion ? (expansionOpen ? 1_000 : 0) : expansionReach, range: ComposerExpansion.barFade, showsAbove: false))
        .animation(ComposerExpansion.crossFade(reduceMotion: reduceMotion), value: expansionOpen)
        // The expansion takes its touches. Turning the bar's off would drop
        // the message field's keyboard before Search Models can take it.
        .accessibilityHidden(expansionOpen)
        // A request's panel sits on the bar, its position fixed there; only
        // the mask (the glass's reach) grows and folds, so the panel never
        // moves under it.
        .overlay(alignment: .top) {
          panel
            .mask(alignment: .bottom) {
              UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28)
                .frame(height: min(panelReveal, extent))
            }
            .allowsHitTesting(panelShown && panelReveal > 0)
            // No height of its own: it stands up from the bar's top edge.
            .frame(height: 0, alignment: .bottom)
            .accessibilityHidden(true, isEnabled: panelHidden)
        }
    }
    .overlay {
      if let expansion, expansion.isShown || expansionReach > 0 {
        // The glass's own shape clips it, revealing it from the bar up.
        Color.clear
          .overlay(alignment: .top) {
            expansion.content
              // Laid out once at its tallest, so nothing inside reflows as
              // the glass grows; its top rides the glass's top edge.
              .frame(height: expansion.fullExtent + barHeight, alignment: .top)
              .modifier(ReachFade(
                reach: reduceMotion ? (expansionOpen ? 1_000 : 0) : expansionReach, range: ComposerExpansion.contentFade, showsAbove: true,
                blurs: !reduceMotion,
                // A fully faded view drops its touches: the grabber's drag
                // must last to its release, however low the finger takes it.
                minimum: expansion.isTracking ? 0.02 : 0
              ))
              .animation(ComposerExpansion.crossFade(reduceMotion: reduceMotion), value: expansionOpen)
          }
          .clipShape(.rect(cornerRadius: 28))
          .background { DrawnReach(reach: expansionReach, drawn: expansion.drawn).allowsHitTesting(false).accessibilityHidden(true) }
          // Still hit-testable while it shrinks: turning it off would drop
          // Search Models' keyboard before the message field takes it back.
          .accessibilityHidden(!expansionOpen)
          .transition(.identity)
      }
    }
    glass(
      surface, extent: extent, isExpanded: panelShown || expansionOpen,
      // The room above the bar the glass doesn't reach yet (or any more).
      unrevealed: !expanding ? max(0, extent - panelReveal) : 0
    )
    // Laid out as the bar alone: what grows above it never moves the
    // session's insets.
    .padding(.top, -extent)
    .background {
      if let expansion {
        // Everything outside the expansion, above and below the bar, dims a
        // little and dismisses it.
        Color.black.opacity(expansionOpen ? (colorScheme == .dark ? ModelPickerTunables.dimDark.value : ModelPickerTunables.dimLight.value) : 0)
          .contentShape(.rect)
          .frame(width: 4_000, height: 4_000)
          .onTapGesture { expansion.onDismiss() }
          .allowsHitTesting(expansionOpen)
          .excludedFromDrawerPan(isEnabled: expansionOpen)
          .animation(Motion.dim.animation(reduceMotion: reduceMotion), value: expansionOpen)
          .accessibilityHidden(true)
      }
    }
    .onChange(of: expansionTarget, initial: true) { old, target in
      // Opening and closing ride the expansion's spring; a reach that only
      // follows the bar (the keyboard moving it) changes with it, unless the
      // spring is still running (the keyboard going down as the list opens):
      // then it retargets the same spring, which a plain change would cut
      // short with a jump.
      let toggled = (old == 0) != (target == 0)
      // Under a finger it follows, even down to the bar.
      if let expansion, expansion.isOpen, expansion.isTracking { return expansionReach = target }
      if expansion?.ridesKeyboard == true {
        // UIKit's own keyboard curve; under Reduce Motion the shapes cross-fade.
        guard !reduceMotion else { return expansionReach = target }
        return withAnimation(DockedKeyboard.animation) { expansionReach = target }
      }
      if let expansion, !toggled, expansion.isOpen {
        // Anything else that moves an open glass (a rest chosen, a finger
        // let go, the bar moving under it) springs there, never jumps; a
        // settle carries on with the finger's speed.
        var velocity: CGFloat = 0
        if expansion.settle != expansionSettle {
          expansionSettle = expansion.settle
          let distance = target - expansionReach
          velocity = abs(distance) > 1 ? min(max(expansion.settleVelocity / distance, -12), 12) : 0
        }
        return withAnimation(Motion.release.animation(initialVelocity: velocity, reduceMotion: reduceMotion)) { expansionReach = target }
      }
      let animation = expansion == nil ? nil : ComposerExpansion.animation(opening: target > 0, reduceMotion: reduceMotion)
      if let animation, toggled || Date() < expansionMotionEnds {
        if toggled { expansionMotionEnds = Date().addingTimeInterval(ComposerExpansion.settle) }
        withAnimation(animation) { expansionReach = target }
      } else {
        expansionReach = target
      }
    }
    .onChange(of: expansion?.reach != nil, initial: true) { _, _ in
      if let reach = expansion?.reach { lastExpansionReach = reach }
    }
    .onChange(of: expansion == nil) { _, gone in
      // Gone (a reset, or mid-fold): the glass goes with it. Its reach may
      // already be 0 as set, so only a different value interrupts a
      // spring: a hair above, then 0, both without animation.
      guard gone, expansionReach != 0 || Date() < expansionMotionEnds else { return }
      expansionMotionEnds = .distantPast
      let box = reachBox
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) { box.value = 0.5 }
      Task { @MainActor in withTransaction(transaction) { box.value = 0 } }
    }
  }

  /// Whether the composer bar's Liquid Glass uses `.interactive()`.
  /// Collapsed, with no request dock panel open above it,
  /// the capsule responds to taps and presses with the system's interactive
  /// glass brighten and bounce. Open for typing it doesn't: a press on one
  /// of its controls would light the whole capsule up as a pill (R-52).
  static func usesInteractiveGlass(isExpanded: Bool, controlsTakeTouches: Bool = false) -> Bool {
    !isExpanded && !controlsTakeTouches
  }

  /// One glass shape that grows and shrinks; under Reduce Motion the bar's
  /// glass and the full surface's cross-fade instead.
  @ViewBuilder
  private func glass(_ surface: some View, extent: CGFloat, isExpanded: Bool, unrevealed: CGFloat) -> some View {
    let interactive = Self.usesInteractiveGlass(isExpanded: isExpanded, controlsTakeTouches: controlsTakeTouches)
    let cornerRadius = ComposerTunables.cornerRadius.value
    if reduceMotion {
      // Only opacity animates: both shapes stay where they are.
      surface.background {
        if !composerGlassOwnedByOnePicker {
          ZStack {
            Color.clear.openCodeGlass(in: .rect(cornerRadius: cornerRadius), interactive: interactive) // tap-target: ok the composer's surface glass, not a control: its controls own their targets
              .padding(.top, extent)
              .animation(Motion.reduced.animation(reduceMotion: true)) { $0.opacity(isExpanded ? 0 : 1) }
            Color.clear.openCodeGlass(in: .rect(cornerRadius: cornerRadius))
              .animation(Motion.reduced.animation(reduceMotion: true)) { $0.opacity(isExpanded ? 1 : 0) }
          }
        }
      }
      .contentShape(TopInsetRect(inset: isExpanded ? 0 : extent, cornerRadius: cornerRadius))
    } else {
      // One glass around the contents, never a glass view laid beside them:
      // that one stood in front of the controls for VoiceOver's and XCTest's
      // hit tests. While One Picker owns the glass it turns to `.identity`,
      // a value change that keeps the text field mounted.
      let shape = TopInsetRect(inset: unrevealed, cornerRadius: cornerRadius)
      let glass: Glass = composerGlassOwnedByOnePicker ? .identity : interactive ? .regular.interactive() : .regular
      surface
        .glassEffect(glass, in: shape) // tap-target: ok the composer's surface glass, not a control: its controls own their targets
        .contentShape(shape)
    }
  }
}

extension EnvironmentValues {
  /// True while One Picker owns the composer's glass so only one Liquid Glass
  /// surface exists across the entire open/close transition.
  @Entry var composerGlassOwnedByOnePicker = false
}

extension View {
  /// What sits above the composer (the pills, the background-work capsule,
  /// a draft's projects) hides while a panel grown out of the composer (the
  /// model list, the level picker) stands over it: gone as the glass grows
  /// over it, and back on the frame the glass starts folding.
  func hiddenUnderComposerPanel(_ isHidden: Bool) -> some View {
    modifier(HiddenUnderComposerPanel(isHidden: isHidden))
  }

  /// The composer itself, while the Living Orb's card stands over the
  /// screen's foot: it fades and stops taking touches on the pills' curves.
  func hiddenUnderFloatingCall(_ isHidden: Bool) -> some View {
    modifier(HiddenUnderFloatingCall(isHidden: isHidden))
  }
}

private struct HiddenUnderFloatingCall: ViewModifier {
  let isHidden: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content
      .animation(HiddenUnderComposerPanel.animation(hiding: isHidden, reduceMotion: reduceMotion)) {
        $0.opacity(isHidden ? 0 : 1)
      }
      .allowsHitTesting(!isHidden)
  }
}

private struct HiddenUnderComposerPanel: ViewModifier {
  let isHidden: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  /// A swap with the glass: out as it starts to grow, in as it starts to
  /// fold, on the same frame, never waiting for it.
  static func animation(hiding: Bool, reduceMotion: Bool) -> Animation {
    Motion.swap.animation(hiding ? .exit : .enter, reduceMotion: reduceMotion)
  }

  func body(content: Content) -> some View {
    content
      .animation(Self.animation(hiding: isHidden, reduceMotion: reduceMotion)) { $0.opacity(isHidden ? 0 : 1) }
      .allowsHitTesting(!isHidden)
      .accessibilityHidden(isHidden)
  }
}

/// Shown above the composer when the call couldn't connect: the provider
/// that couldn't start it, one sentence and one fix; for Grok, which only
/// runs on this iPhone's xAI key, the error as it came.
struct VoiceCallFailure: View {
  let store: StoreOf<VoiceFeature>
  let message: String

  private var isMicrophoneDenied: Bool { message == VoiceAudioError.microphoneDenied.errorDescription }

  var body: some View {
    if let diagnosis = store.failureDiagnosis {
      VoiceProviderFailureCard(
        diagnosis: diagnosis, brand: store.callPlace?.brand,
        onFix: { store.send(.failureFixTapped(diagnosis.fix)) },
        onClose: { store.send(.endPressed) }
      )
    } else {
      plainCard
    }
  }

  private var plainCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .firstTextBaseline) {
        Label("Couldn’t Connect Voice", systemImage: "exclamationmark.triangle.fill")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.orange)
        Spacer(minLength: 0)
        VoiceFailureCloseButton { store.send(.endPressed) }
      }
      Text(message)
        .font(.footnote)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 10) {
          failureActions
        }
        VStack(alignment: .leading, spacing: 10) {
          failureActions
        }
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .openCodeGlass(in: .rect(cornerRadius: 22))
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder
  private var failureActions: some View {
    if isMicrophoneDenied {
      Button("Open Settings") { store.send(.failureFixTapped(.openSettings)) }
        .openCodeSecondaryButton()
        .frame(minHeight: 44)
    } else {
#if APP_STORE
      Button("Voice Settings") { store.send(.failureFixTapped(.chooseProvider)) }
        .openCodeSecondaryButton()
        .frame(minHeight: 44)
#else
      Button("Check API Key") { store.send(.failureFixTapped(.setUpOnIPhone)) }
        .openCodeSecondaryButton()
        .frame(minHeight: 44)
#endif
    }
    Button("Try Again") { store.send(.tryAgainTapped) }
      .openCodePrimaryButton()
      .frame(minHeight: 44)
  }
}

/// A rounded rectangle whose top edge sits `inset` below its frame's: the
/// glass growing or folding over a panel without anything being laid out.
private nonisolated struct TopInsetRect: Shape {
  var inset: CGFloat
  var cornerRadius: CGFloat

  var animatableData: CGFloat {
    get { inset }
    set { inset = newValue }
  }

  func path(in rect: CGRect) -> Path {
    var shown = rect
    shown.origin.y += min(inset, rect.height)
    shown.size.height = max(0, rect.height - inset)
    return RoundedRectangle(cornerRadius: cornerRadius).path(in: shown)
  }
}
