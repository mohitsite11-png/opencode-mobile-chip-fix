import ComposableArchitecture
import SwiftUI

// Living Orb (the floating call of D-60 option 2, OC-316): the
// drawer's Call button breaks out into a Liquid Glass orb that floats in
// its own window above the whole app (`FloatingCallWindow`), bottom right
// over the composer, through the drawer swipe, session switches, Settings and
// sheets, while the composer stays a composer. The orb floats (Floaty, D-147
// option 3): a drag carries it under the finger, a throw drifts on and slows
// with friction to rest wherever it stops, clear of the header and the
// composer. Only a tap grows the same glass into a card, and a drag up on the
// card grows it on into a sheet the height of the screen (One Shape, D-138
// option 2, `FloatingCallStages.swift`).

/// Whether the orb is a bare orb that expands on tap, or a slightly wider
/// capsule that keeps End one tap away.
nonisolated enum FloatingCallStyle: String, TunableChoice {
  case orb
  case capsule
}

nonisolated enum FloatingCallTunables {
  // Placement and break-out
  static let style = Tunable<FloatingCallStyle>("call.float.kind", "Shape", default: .orb)
  static let capsuleWidth = Tunable<CGFloat>("call.float.capsuleWidth", "Capsule width", default: 116, in: 88...180, step: 1)
  static let sideInset = Tunable<CGFloat>("call.float.sideInset", "Keep-out from the sides", default: 16, in: 4...48, step: 1)
  static let topLimit = Tunable<CGFloat>("call.float.topLimit", "Header keep-out (from the top)", default: 124, in: 60...240, step: 1)
  static let composerGap = Tunable<CGFloat>("call.float.composerGap", "Keep-out gap above the composer", default: 12, in: 0...80, step: 1)
  static let liftShadow = Tunable<CGFloat>("call.float.liftShadow", "Lift shadow radius", default: 22, in: 0...48, step: 1)
  static let restShadow = Tunable<CGFloat>("call.float.restShadow", "Rest shadow radius", default: 10, in: 0...32, step: 1)

  // Floaty (D-147 option 3): drag, tap and throw
  static let tapSlop = Tunable<CGFloat>("call.float.tap.slop", "Tap: moves under", default: 10, in: 4...24, step: 1)
  static let tapTime = Tunable<CGFloat>("call.float.tap.time", "Tap: lifts within (s)", default: 0.3, in: 0.12...0.6, step: 0.01)
  static let catchSpeed = Tunable<CGFloat>("call.float.tap.catchSpeed", "Tap only catches above (pt/s)", default: 120, in: 20...600, step: 10)
  static let friction = Tunable<CGFloat>("call.float.friction", "Friction (/s)", default: 3.2, in: 0.5...10, step: 0.1)
  static let maxSpeed = Tunable<CGFloat>("call.float.maxSpeed", "Fastest throw (pt/s)", default: 6000, in: 1000...10000, step: 100)
  static let overshoot = Tunable<CGFloat>("call.float.overshoot", "Runs past the keep-out, at most", default: 40, in: 0...160, step: 2)
}

nonisolated extension FloatingCallTunables {
  static let styles = TuningPresets("call.float.style", "Shape", [
    TuningPreset("Orb"),
    TuningPreset("Capsule with End", style.preset(.capsule)),
  ])

  static func register(in store: TuningStore = .shared) {
    store.register(styles)
    store.register(style)
    store.register(capsuleWidth, sideInset, topLimit, composerGap, liftShadow, restShadow)
    store.register(tapSlop, tapTime, catchSpeed, friction, maxSpeed, overshoot)
  }

#if DEBUG
  /// `-lab-floating-call-style capsule`: UI tests and captures pick a look.
  static var labStyle: FloatingCallStyle? { UserDefaults.standard.string(forKey: "lab-floating-call-style").flatMap(FloatingCallStyle.init) }
  /// `-lab-floating-scenes YES`: the orb steps through every scene, for captures.
  static var labScenes: Bool { UserDefaults.standard.bool(forKey: "lab-floating-scenes") }
#endif
}

/// Where the floating call's window takes touches: nowhere, the orb (or
/// capsule) or the card, or everywhere while the sheet is open (a tap on the
/// dimmed session steps back).
enum FloatingCallTouchArea: Equatable {
  case none
  case frame(CGRect)
  case everywhere
}

/// Where the floating call starts and rests, and the playground's hold on
/// the experiment. The drawer reports its Call button and the session screen
/// its composer (in screen space); the overlay reads them.
@MainActor
@Observable
final class FloatingCallCenter {
  static let shared = FloatingCallCenter()

  /// Where the drawer's Call button was when it was tapped: the break-out
  /// starts there. Taken once; a call started any other way appears at its
  /// rest, or out of the drawer's button while the drawer is open.
  @ObservationIgnored var breakoutFrom: CGRect?
  /// A circle on the drawer's Call button glyph, where it stands while the
  /// drawer offers or shows a call; nil otherwise.
  @ObservationIgnored var drawerCallButton: CGRect?
  /// The phone's drawer is open over the session: its composer is out of sight.
  @ObservationIgnored var isDrawerOpen = false
  /// Where a call ending now lands: with the drawer open its Call button;
  /// otherwise nowhere, so the call fades where it rests. The session
  /// screen has no call button.
  var landingButton: CGRect? {
    (isDrawerOpen ? drawerCallButton : nil).flatMap { $0.width > 0 ? $0 : nil }
  }
  /// The floating call's screen, safe area and resting size while its
  /// window shows one, for `restingOrb(composerTop:)`.
  var orbLayout: FloatingCallOrbLayout?
  /// The composer and what stands above it (pills, the jump button), as
  /// last laid out with the session card at rest. The keyboard raises it.
  var composer: CGRect?
  /// The card's frame as last laid out, in screen space: whether it covers
  /// the composer (`FloatingCallStage.covers`).
  var card: CGRect?
  /// The composer's readable column wherever it sits (beside an iPad's
  /// sidebar too), for whether the card covers it. Unlike `composer` it
  /// keeps off-centre frames.
  var composerColumn: CGRect?
  /// Playground scenes stand in for the call's voices and state.
  var scene: FloatingCallScene?
  /// Bumped by the playground to grow the orb into its card or shrink it back.
  var panelRequest: (open: Bool, count: Int) = (false, 0)
  /// Where the orb rests for this run, once dragged. The session makes
  /// room for it while it rests on the composer (`orbClearance`).
  var place: FloatingCallPlace?
  /// The overlay's width, to tell a composer at rest from one sliding with the drawer.
  @ObservationIgnored var screenWidth: CGFloat = 0
  /// A hung-up call's shape is still on its way into the call button: its
  /// window keeps it until it lands, however soon the call itself goes.
  var isLanding = false

  /// A call floats in a window right now (Settings › Advanced › Orb then
  /// tunes it live instead of a preview).
  private(set) var hasCall = false
  /// The scenes' anchors floating a call: one closing leaves the others'.
  @ObservationIgnored private var callAnchors: Set<ObjectIdentifier> = []

  func noteCall(_ has: Bool, in anchor: ObjectIdentifier) {
    if has { callAnchors.insert(anchor) } else { callAnchors.remove(anchor) }
    if hasCall == callAnchors.isEmpty { hasCall = !callAnchors.isEmpty }
  }

  /// Kept only while the card rests shut: the composer slides with the
  /// drawer, and the orb stays where it was. Beside an iPad's sidebar the
  /// composer stands off-centre and doesn't slide: kept there too.
  func noteComposer(_ frame: CGRect, besideSidebar: Bool = false) {
    guard frame.width > 0, besideSidebar || screenWidth == 0 || abs(frame.midX - screenWidth / 2) < 2 else { return }
    if composer != frame { composer = frame }
  }

  func noteComposerColumn(_ frame: CGRect) {
    guard frame.width > 0, composerColumn != frame else { return }
    composerColumn = frame
  }

  /// Where the orb rests (or comes back to from the card) over a composer
  /// whose top is `composerTop`, in screen space: worked out from the
  /// composer as it's laid out, in the same pass, so the session's room for
  /// it (`orbClearance`) never reads a rest the window hasn't caught up to.
  func restingOrb(composerTop: CGFloat) -> CGRect? {
    guard let layout = orbLayout else { return nil }
    let area = FloatingCallRestArea(screen: layout.screen, safeArea: layout.safeArea, composerTop: composerTop, size: layout.size)
    return area.frame(at: place ?? FloatingCallPlace())
  }

  func requestPanel(_ open: Bool) {
    panelRequest = (open, panelRequest.count + 1)
  }
}

/// The floating call, over the whole screen: the orb (or capsule) resting
/// above the composer, its card and sheet, and the break-out out of the
/// drawer's Call button. One glass shape morphs between them.
struct FloatingCallOverlay: View {
  let store: StoreOf<VoiceFeature>

  var body: some View {
    GeometryReader { proxy in
      FloatingCallSurface(store: store, screen: proxy.size, safeArea: proxy.safeAreaInsets)
    }
    .ignoresSafeArea()
  }
}

/// The overlay at the window's size, in its coordinates (screen space).
private struct FloatingCallSurface: View {
  let store: StoreOf<VoiceFeature>
  let screen: CGSize
  let safeArea: EdgeInsets

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.floatingCallCenter) private var center
  @Environment(\.floatingCallWindow) private var window
  /// `screen` and `safeArea` as last laid out, for motion that outlives
  /// this body.
  @State private var layout = FloatingCallLayout()
  private var orbDiameter: CGFloat { WispOrbTunables.size.value }

  /// The tool the agent is running, which picks the orb's Thinking look.
  private var runningTool: String? { store.sessionDelegator.runningTools.last?.name }

  /// What a drag on the card or sheet does: grow or shrink it a stage, or
  /// nothing (a sideways drag).
  private enum DragMode { case stage, ignored }

  /// A finger on the resting orb, from touch-down: where it held the orb,
  /// and whether it caught it mid-drift.
  private struct OrbTouch {
    var offset: CGSize
    var origin: CGPoint
    var began: Date
    var wasMoving: Bool
    var travel: CGFloat = 0
    var location: CGPoint
    var moved: Date
  }

  @State private var opacity: Double = 0
  /// Held or drifting, it's off its rest.
  @State private var float = FloatingCallFloatMotion()
  @State private var touch: OrbTouch?
  @State private var dragMode: DragMode?
  @State private var motion = FloatingCallStageMotion()
  /// Lift and Spin Up: out of the call button into the orb, the swell on
  /// connect, and the call's spin. Grown or landing, `motion` draws the shape.
  @State private var connect = FloatingCallConnectMotion()
  @State private var tagText: String?
  @State private var tagTask: Task<Void, Never>?
  @State private var mountTask: Task<Void, Never>?
  @State private var lastPanelRequest = 0
  /// The scene's keyboard top while one is up, in this overlay's space.
  @State private var keyboardTop: CGFloat?
  /// The card's bigger dot field, mounted once the break-out has landed so
  /// growing never builds a Metal view mid-animation (that stalled the
  /// glass); it draws only while it shows.
  @State private var bloomMounted = false

  private var style: FloatingCallStyle { Self.style }

  private static var style: FloatingCallStyle {
#if DEBUG
    if let style = FloatingCallTunables.labStyle { return style }
#endif
    return FloatingCallTunables.style.value
  }

  var body: some View {
    let geometry = stageGeometry
    let shaping = motion.isActive
    let lifting = !shaping && connect.frame != nil
    let frame = shaping ? motion.frame(in: geometry) : connect.frame ?? restingFrame
    let radii = shaping ? geometry.radii(of: frame) : (top: min(frame.width, frame.height) / 2, bottom: min(frame.width, frame.height) / 2)
    let shape = UnevenRoundedRectangle(topLeadingRadius: radii.top, bottomLeadingRadius: radii.bottom, bottomTrailingRadius: radii.bottom, topTrailingRadius: radii.top)
    let lifted = connect.isBreakingOut || float.isHeld
    // Looking like a call button, it casts no shadow of its own.
    let buttonLook = max(lifting ? connect.button : 0, landedAmount(frame))
    let trailing = frame.midX > screen.width / 2
    let dim = FloatingCallStageTunables.dim.value * min(1, max(0, motion.progress - 1)) * motion.opacity
    ZStack(alignment: .topLeading) {
      if dim > 0.001 {
        // The session behind dims as the sheet fills; a tap there steps back.
        Color.black
          .opacity(dim)
          .contentShape(.rect)
          .onTapGesture { store.send(.floatingStage(.stepBack)) }
          .accessibilityHidden(true)
      }
      // Placed outside the `if`, so the tag scales about itself.
      ZStack {
        if let tagText, !lifting, float.position == nil, !shaping {
          FloatingCallTag(text: tagText)
            .fixedSize()
            .motionMicroTransition()
        }
      }
      .frame(width: 280, alignment: trailing ? .trailing : .leading)
      .position(x: trailing ? frame.minX - 10 - 140 : frame.maxX + 10 + 140, y: frame.midY)
      .allowsHitTesting(false)
#if DEBUG
      if let trace = motion.labTrace ?? connect.labTrace {
        Color.clear
          .frame(width: 2, height: 2)
          .accessibilityElement()
          .accessibilityLabel("Floating call stage trace")
          .accessibilityValue(trace)
          .accessibilityIdentifier("floating-call-stage-trace")
          .allowsHitTesting(false)
      }
#endif
      // One glass, so no `GlassEffectContainer`: inside one, accessibility
      // kept every element's first frame, and VoiceOver (and UI tests) found
      // the orb where it first rested after it was dragged or grown.
      ZStack(alignment: .topLeading) {
        surface(frame: frame, shape: shape, geometry: geometry, shaping: shaping, lifting: lifting, buttonLook: buttonLook)
          .frame(width: max(0, frame.width), height: max(0, frame.height))
          // One glass the whole way: switching its variant as the orb starts
          // to grow rebuilt the glass mid-flight and could leave it flat.
          .glassEffect(.regular, in: shape) // tap-target: ok the floating call's surface, not a control: its buttons own their targets
          .shadow(color: .black.opacity((lifted ? 0.32 : 0.2) * (1 - buttonLook)), radius: lifted ? FloatingCallTunables.liftShadow.value : FloatingCallTunables.restShadow.value, y: lifted ? 10 : 4)
          .contentShape(shape)
          // Resting as the orb, a touch holds it from touch-down; grown,
          // a drag steps the card and sheet.
          .gesture(orbDrag, isEnabled: !shaping)
          .gesture(shapeDrag(geometry), isEnabled: shaping)
          .position(x: frame.midX, y: frame.midY)
      }
      .frame(width: screen.width, height: screen.height, alignment: .topLeading)
      .opacity(opacity * motion.opacity)
    }
    .frame(width: screen.width, height: screen.height, alignment: .topLeading)
    .accessibilityElement(children: .contain)
    .accessibilityAction(.escape) { store.send(.floatingStage(.stepBack)) }
    .onAppear {
      laidOut()
      appeared()
    }
    .onChange(of: touchArea(frame: frame), initial: true) { _, area in window?.touchArea = area }
    .onChange(of: geometry.cardFrame, initial: true) { _, card in if center.card != card { center.card = card } }
    .onChange(of: FloatingCallOrbLayout(screen: screen, safeArea: safeArea, size: Self.restSize), initial: true) { _, layout in
      if center.orbLayout != layout { center.orbLayout = layout }
    }
    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { keyboardRose($0) }
    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { keyboardMoved($0) }
    .onChange(of: screen) { laidOut() }
    .onChange(of: safeArea) { laidOut() }
    .onDisappear {
      window?.touchArea = .none
      if center.orbLayout != nil { center.orbLayout = nil }
      if center.isLanding { center.isLanding = false }
      motion.stop()
      connect.stop()
      float.stop()
      mountTask?.cancel()
      tagTask?.cancel()
    }
    // The keyboard raises the composer in one layout pass: glide after it.
    .animation(Motion.layout.animation(reduceMotion: reduceMotion), value: composerTop)
    .onChange(of: store.phase.isTerminal) { _, ended in if ended { leave() } }
    .onChange(of: motion.hasLanded) { _, landed in if landed, center.isLanding { center.isLanding = false } }
    .onChange(of: store.connectedAt != nil) { _, connected in
      if connected, !store.phase.isTerminal { connect.connected(reduceMotion: reduceMotion) }
    }
    .onChange(of: store.unpromptedMove) { _, move in if move != nil { sessionMoved(to: store.sessionTitle) } }
    .onChange(of: store.floatingStage.stage) { _, next in grow(to: next) }
    .onChange(of: center.panelRequest.count) { _, count in
      guard count != lastPanelRequest else { return }
      lastPanelRequest = count
      store.send(.floatingStage(.requested(center.panelRequest.open ? .card : .orb)))
    }
  }

  // MARK: Geometry

  /// The bottom of the space the orb may rest in: above the composer, its
  /// pills and the jump button, and the keyboard when it raises them.
  private var composerTop: CGFloat { restArea.bottom }

  private static var restSize: CGSize {
    let height = WispOrbTunables.size.value
    let width = style == .capsule ? max(height, FloatingCallTunables.capsuleWidth.value) : height
    return CGSize(width: width, height: height)
  }

  private static func restArea(screen: CGSize, safeArea: EdgeInsets, center: FloatingCallCenter, keyboardTop: CGFloat?) -> FloatingCallRestArea {
    FloatingCallRestArea(screen: screen, safeArea: safeArea, composerTop: center.composer?.minY, size: restSize, keyboardTop: keyboardTop)
  }

  /// Where the orb may be, for this body's screen.
  private var restArea: FloatingCallRestArea { Self.restArea(screen: screen, safeArea: safeArea, center: center, keyboardTop: keyboardTop) }

  /// Where the orb may be on the screen as it is when called: for motion
  /// that outlives this body. It holds the layout and the center, never
  /// the surface, which owns the motion holding it.
  private var liveRestArea: @MainActor () -> FloatingCallRestArea {
    { [layout, center] in Self.restArea(screen: layout.screen, safeArea: layout.safeArea, center: center, keyboardTop: layout.keyboardTop) }
  }

  private var restFrame: CGRect { restArea.frame(at: center.place ?? FloatingCallPlace()) }

  private func frame(centeredAt point: CGPoint) -> CGRect { restArea.frame(centeredAt: point) }

  /// The screen or safe area changed (a rotation, a resize): motion reads
  /// the new bounds from here on, and a drifting orb is kept on screen.
  private func laidOut() {
    layout.screen = screen
    layout.safeArea = safeArea
    center.screenWidth = screen.width
    let area = restArea
    float.clamp(into: area.reach.union(area.bounds))
  }

  /// The card and the sheet, grown from the orb where it rests, on its side
  /// of the screen. Covering, the card stands at the screen's foot with the
  /// same margin as its sides, over the composer and its pills, so the
  /// keyboard never squeezes it; otherwise it stands above the composer.
  private var stageGeometry: FloatingCallStageGeometry {
    let rest = restFrame
    let covers = FloatingCallStageTunables.covers.value
    return FloatingCallStageGeometry(
      screen: screen, rest: rest,
      low: covers
        ? screen.height - FloatingCallStageTunables.coverInset.value
        : composerTop - FloatingCallTunables.composerGap.value,
      trailing: rest.midX > screen.width / 2,
      card: CGSize(
        width: FloatingCallStageTunables.cardWidth.value,
        height: covers ? FloatingCallStageTunables.coverHeight.value : FloatingCallStageTunables.cardHeight.value
      )
    )
  }

  /// The orb resting, or held or drifting.
  private var restingFrame: CGRect {
    float.position.map { frame(centeredAt: $0) } ?? restFrame
  }

  // MARK: Content

  private var mood: FloatingCallMood {
    switch store.phase {
    case .connecting: return .connecting
    case .ended, .failed, .dropped: return .ended
    case .live, .endingAfterGoodbye:
      if store.isReconnecting { return .connecting }
      if store.targetNeedsInput || store.holdsClientToolCard { return .needsInput }
      if store.isWorking { return .thinking }
      return .live
    }
  }

  private var statusText: String {
    switch center.scene {
    case .needsInput: "Needs your input"
    case .thinking: "Working"
    case .agentSpeaking: "Speaking"
    case .listening: "Listening"
    case .bothSpeaking: "Both speaking"
    case .idle: "Idle"
    case nil: store.statusText
    }
  }

  /// The shape and what it holds: the orb's face (which rides it), the
  /// bigger dot field growing out of it, and the card or sheet's content,
  /// all clipped by the glass.
  private func surface(frame: CGRect, shape: UnevenRoundedRectangle, geometry: FloatingCallStageGeometry, shaping: Bool, lifting: Bool, buttonLook: CGFloat) -> some View {
    let rest = restFrame
    let rides = shaping || lifting || float.position != nil
    let grown = shaping ? geometry.cardness(of: frame) : 0
    let full = shaping ? geometry.fullness(of: frame) : 0
    // The small face hands over to the bigger field as the orb starts to grow.
    let faceShown = 1 - smooth(0.03, 0.15, grown)
    let bloomShown = smooth(0, 0.12, grown)
    let restControls = !shaping || (motion.target == .orb && motion.progress < 0.05 && motion.landing == nil)
    let contentMounted = motion.landing == nil ? motion.progress > 0.01 || motion.target != .orb : motion.content > 0
    return ZStack(alignment: .topLeading) {
      // The sheet's backing deepens as it fills, so its text reads over anything.
      Color(.secondarySystemBackground)
        .opacity(Double(lerp(FloatingCallStageTunables.cardFill.value, FloatingCallStageTunables.sheetFill.value, full) * grown))
        .frame(width: max(0, frame.width), height: max(0, frame.height))
        .accessibilityHidden(true)

      if bloomMounted {
        bloomField(frame: frame, geometry: geometry, grown: grown, full: full, isHidden: bloomShown <= 0)
          .opacity(bloomShown)
      }

      // Growing, the orb's face keeps its own size and is scaled with the
      // shape: resizing its dot field every frame rebuilt its grid and
      // drawable at the very start of the grow, which hitched.
      // Lifting out of the call button it's scaled the same way.
      let faceScale = (shaping || lifting) && style == .orb ? min(frame.width / max(1, rest.width), frame.height / max(1, rest.height)) : 1
      restContent(.face, isHidden: faceShown <= 0)
        .opacity(faceShown)
        .frame(width: faceScale != 1 ? rest.width : rides ? frame.width : rest.width, height: faceScale != 1 ? rest.height : rides ? frame.height : rest.height)
        .scaleEffect(faceScale)
        .frame(width: rides ? frame.width : rest.width, height: rides ? frame.height : rest.height)
        .offset(x: rides ? 0 : rest.minX - frame.minX, y: rides ? 0 : rest.minY - frame.minY)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      if restControls {
        restContent(.controls)
          .frame(width: rides ? frame.width : rest.width, height: rides ? frame.height : rest.height)
          .offset(x: rides ? 0 : rest.minX - frame.minX, y: rides ? 0 : rest.minY - frame.minY)
          .allowsHitTesting(!lifting)
      }

      if contentMounted {
        stageContent(frame: frame, geometry: geometry, grown: grown, full: full)
      }

      // A solid call button: the shape starts as it, the white giving way
      // to the dark spinner as its glyph spins up. Landings fade into the
      // drawer's glass button rather than taking this look.
      if buttonLook > 0 {
        callButtonLook(size: frame.size, angle: connect.glyphAngle)
          .opacity(buttonLook)
      }
    }
    .frame(width: max(0, frame.width), height: max(0, frame.height), alignment: .topLeading)
    .clipShape(shape)
  }

  private func callButtonLook(size: CGSize, angle: Double) -> some View {
    Circle()
      .fill(Color(.label))
      .overlay {
        Image(systemName: "phone.fill")
          .font(.body.weight(.medium))
          .foregroundStyle(Color(.systemBackground))
          .rotationEffect(.radians(angle))
      }
      .frame(width: max(0, size.width), height: max(0, size.height))
      .accessibilityHidden(true)
  }

  /// 1 once the shape has all but reached the call button it lands in.
  private func landedAmount(_ frame: CGRect) -> CGFloat {
    guard motion.landsInButton, let landing = motion.landing else { return 0 }
    let distance = max(hypot(frame.midX - landing.midX, frame.midY - landing.midY), abs(frame.width - landing.width), abs(frame.height - landing.height))
    return 1 - smooth(6, 40, distance)
  }

  /// Above the bloom's centre and the room below it in its field: enough for
  /// the card's height and the sheet's field at any stage between.
  private static let fieldAbove: CGFloat = 220
  private static let fieldHeight: CGFloat = 720

  /// The orb's dot field grown with the shape: one disc, centred near the
  /// card's top, whose light runs on past its edge, then smaller and higher
  /// as the sheet fills, its dots fading out above the transcript. The view
  /// keeps one size while the shape grows (no grid rebuilds mid-drag) and
  /// moves with the bloom, so the dots stay put under it.
  private func bloomField(frame: CGRect, geometry: FloatingCallStageGeometry, grown: CGFloat, full: CGFloat, isHidden: Bool) -> some View {
    let bloom = geometry.bloom(in: frame)
    let origin = CGPoint(x: bloom.center.x - screen.width / 2, y: bloom.center.y - Self.fieldAbove)
    let bottom = min(geometry.visible(frame).maxY, bloom.center.y + bloom.radius * lerp(4, 1.35, full))
    let placed = LivingOrbBloom(
      center: CGPoint(x: screen.width / 2, y: Self.fieldAbove),
      radius: bloom.radius,
      bottom: bottom - origin.y,
      fade: full > 0 ? 40 : 0.5,
      visible: frame.offsetBy(dx: -origin.x, dy: -origin.y)
    )
    return LivingOrbView(config: LivingOrbConfig(
      mood: mood, isMuted: store.isMuted, isSpeaking: store.isAssistantSpeaking, scene: center.scene, bloom: placed,
      tool: runningTool
    ), isHidden: isHidden)
    .frame(width: screen.width, height: Self.fieldHeight)
    .offset(x: origin.x - frame.minX, y: origin.y - frame.minY)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  /// The card's content is laid out at the card's size and pinned to the
  /// growing shape's bottom corner, revealed as the shape grows over it;
  /// past the card it lays out on the shape itself.
  private func stageContent(frame: CGRect, geometry: FloatingCallStageGeometry, grown: CGFloat, full: CGFloat) -> some View {
    let card = geometry.cardFrame
    let asCard = motion.landing == nil ? motion.progress <= 1 : frame.height <= card.height + 0.5
    let box = asCard
      ? CGRect(x: geometry.trailing ? frame.maxX - card.width : frame.minX, y: frame.maxY - card.height, width: card.width, height: card.height)
      : geometry.visible(frame)
    let layout = asCard ? 0 : full
    let bloom = FloatingCallStageGeometry.Bloom(
      y: lerp(geometry.cardBloom.y, geometry.fullBloom.y, layout),
      radius: lerp(geometry.cardBloom.radius, geometry.fullBloom.radius, layout)
    )
    let shown = (asCard ? smooth(0.35, 0.92, grown) : 1) * motion.content
    return FloatingCallStageContent(
      store: store, size: box.size, fullness: layout, bloom: bloom, status: statusText,
      onMinimize: { store.send(.floatingStage(.minimizeTapped)) }
    )
    .frame(width: box.width, height: box.height)
    .offset(x: box.minX - frame.minX, y: box.minY - frame.minY)
    .opacity(shown)
    .allowsHitTesting(motion.target != .orb && motion.landing == nil)
    .accessibilityAction(named: "Expand") { store.send(.floatingStage(.requested(.full))) }
  }

  private func orbFace(isHidden: Bool) -> some View {
    GeometryReader { proxy in
      let size = proxy.size
      LivingOrbView(config: LivingOrbConfig(
        mood: mood, isMuted: store.isMuted, isSpeaking: store.isAssistantSpeaking, scene: center.scene,
        // Placed rather than filling, the disc's dots run on to the glass,
        // which clips them, instead of fading out short of its edge. The
        // capsule's face sits inside wider glass, so it keeps its own edge.
        bloom: style == .orb
          ? LivingOrbBloom(center: CGPoint(x: size.width / 2, y: size.height / 2), radius: min(size.width, size.height) / 2)
          : nil,
        tool: runningTool
      ), isHidden: isHidden)
    }
  }

  /// The orb (or capsule) takes touches where it's drawn, never smaller
  /// than 44 pt; the card takes them where it is, the sheet everywhere (a
  /// tap on the dimmed session steps back).
  private func touchArea(frame: CGRect) -> FloatingCallTouchArea {
    guard opacity > 0, motion.landing == nil, !store.phase.isTerminal else { return .none }
    if motion.isActive, motion.target == .full { return .everywhere }
    if motion.isActive || connect.frame == nil {
      return .frame(frame.insetBy(dx: min(0, (frame.width - 44) / 2), dy: min(0, (frame.height - 44) / 2)))
    }
    return .none
  }

  enum RestLayer { case face, controls }

  /// The resting orb in two layers laid out alike: the face (drawn always)
  /// and, over it, what you touch (mounted only while it rests as the orb).
  @ViewBuilder
  private func restContent(_ layer: RestLayer, isHidden: Bool = false) -> some View {
    let size = orbDiameter
    switch style {
    case .orb:
      orbLayer(layer, isHidden: isHidden)
    case .capsule:
      // End sits toward the screen's middle, clear of the edge it rests on.
      let diameter = min(40, size - 12)
      let trailing = restingFrame.midX > screen.width / 2
      HStack(spacing: 0) {
        if trailing { capsuleEnd(layer, diameter: diameter).padding(.leading, (size - diameter) / 2 - 2) }
        orbLayer(layer, isHidden: isHidden).frame(width: size).frame(maxWidth: .infinity)
        if !trailing { capsuleEnd(layer, diameter: diameter).padding(.trailing, (size - diameter) / 2 - 2) }
      }
    }
  }

  @ViewBuilder
  private func orbLayer(_ layer: RestLayer, isHidden: Bool) -> some View {
    switch layer {
    case .face:
      // The face fills the glass to its edge; the glass's shape clips it.
      orbFace(isHidden: isHidden)
    case .controls:
      // A tap is told from a drag by the shape's own gesture (`orbDrag`).
      Color.clear
        .overlay(alignment: .topTrailing) {
          muteBadge
        }
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Voice call")
        .accessibilityValue(statusText)
        .accessibilityHint("Shows the call’s controls")
        .accessibilityAction { expand() }
        .accessibilityIdentifier("floating-call-orb")
    }
  }

  @ViewBuilder
  private func capsuleEnd(_ layer: RestLayer, diameter: CGFloat) -> some View {
    switch layer {
    case .face: Color.clear.frame(width: 44, height: 44)
    case .controls: endButton(diameter: diameter)
    }
  }

  // MARK: Dragging

  /// The resting orb is under the finger from touch-down, 1:1, so a drag
  /// always moves it (catching it mid-drift too), and what the touch was is
  /// judged only when it lifts (`FloatingCallTouch`): a tap expands it, a
  /// tap on a drifting orb only stops it, and anything else lets it go with
  /// the throw's speed.
  private var orbDrag: some Gesture {
    DragGesture(minimumDistance: 0, coordinateSpace: .global)
      .onChanged { value in
        guard connect.frame == nil, motion.landing == nil, !store.phase.isTerminal else { return }
        if touch == nil {
          let at = CGPoint(x: restingFrame.midX, y: restingFrame.midY)
          let speed = hypot(float.velocity.dx, float.velocity.dy)
          touch = OrbTouch(
            offset: CGSize(width: at.x - value.startLocation.x, height: at.y - value.startLocation.y),
            origin: at, began: value.time, wasMoving: speed > FloatingCallTunables.catchSpeed.value,
            location: value.location, moved: value.time
          )
          hideTag()
          float.hold(at: at)
        }
        guard var held = touch else { return }
        held.travel = max(held.travel, hypot(value.translation.width, value.translation.height))
        if hypot(value.location.x - held.location.x, value.location.y - held.location.y) > 0.5 {
          held.location = value.location
          held.moved = value.time
        }
        touch = held
        float.move(to: CGPoint(x: value.location.x + held.offset.width, y: value.location.y + held.offset.height))
      }
      .onEnded { value in
        guard let held = touch else { return }
        touch = nil
        switch FloatingCallTouch(travel: held.travel, duration: value.time.timeIntervalSince(held.began), wasMoving: held.wasMoving) {
        case .tap:
          // It barely moved: it rests where it was, and grows from there.
          float.stop()
          if held.origin != CGPoint(x: restFrame.midX, y: restFrame.midY) { rest(at: held.origin) }
          expand()
        case .caught:
          release(velocity: .zero)
        case .drag:
          // Held still before it lifted, it's set down rather than thrown.
          let still = value.time.timeIntervalSince(held.moved) > 0.06
          var velocity = still ? .zero : CGVector(dx: value.velocity.width, dy: value.velocity.height)
          let speed = hypot(velocity.dx, velocity.dy), limit = FloatingCallTunables.maxSpeed.value
          if speed > limit { velocity = CGVector(dx: velocity.dx * limit / speed, dy: velocity.dy * limit / speed) }
          release(velocity: velocity)
        }
      }
  }

  private func release(velocity: CGVector) {
    let area = liveRestArea
    float.release(velocity: velocity, bounds: {
      let now = area()
      return (now.bounds, now.reach)
    }, reduceMotion: reduceMotion) { point in
      Self.rest(at: point, in: area(), center: center)
    }
  }

  /// The orb rests at `point`, for this call and the next. At the bottom of
  /// its space it follows the composer again.
  private func rest(at point: CGPoint) {
    Self.rest(at: point, in: restArea, center: center)
  }

  private static func rest(at point: CGPoint, in area: FloatingCallRestArea, center: FloatingCallCenter) {
    let next = FloatingCallPlace(x: point.x, y: point.y >= area.bounds.maxY - 0.5 ? nil : point.y)
    if center.place != next { center.place = next }
  }

  /// On the card or the sheet a vertical drag holds the shape's top edge; a
  /// sideways one does nothing.
  private func shapeDrag(_ geometry: FloatingCallStageGeometry) -> some Gesture {
    DragGesture(minimumDistance: 8, coordinateSpace: .global)
      .onChanged { value in
        guard connect.frame == nil, motion.landing == nil, !store.phase.isTerminal else { return }
        if dragMode == nil { beginDrag(value, geometry: geometry) }
        guard dragMode == .stage else { return }
        motion.drag(to: value.location.y, in: geometry)
        let nearest = geometry.nearest(to: motion.progress)
        if nearest != store.floatingStage.dragTarget {
          store.send(.floatingStage(.dragCrossed(nearest)))
        }
      }
      .onEnded { value in
        defer { dragMode = nil }
        guard dragMode == .stage else { return }
        let settled = geometry.settle(progress: motion.progress, velocity: value.velocity.height)
        // A screen request that came up mid-drag holds it at the orb.
        let stage = store.floatingStage.isHeld ? .orb : settled.stage
        store.send(.floatingStage(.dragEnded(stage)))
        motion.endDrag(to: stage, velocity: settled.velocity, reduceMotion: reduceMotion)
      }
  }

  private func beginDrag(_ value: DragGesture.Value, geometry: FloatingCallStageGeometry) {
    // Held at the orb by a screen request's card: a drag only moves it.
    dragMode = abs(value.translation.height) > abs(value.translation.width) && !store.floatingStage.isHeld ? .stage : .ignored
    hideTag()
    guard dragMode == .stage else { return }
    bloomMounted = true
    dismissKeyboard()
    motion.beginDrag(at: value.location.y, in: geometry)
    store.send(.floatingStage(.dragBegan))
  }

  @ViewBuilder
  private var muteBadge: some View {
    if store.isMuted {
      Image(systemName: "mic.slash.fill")
        .font(.caption2.weight(.bold))
        .foregroundStyle(.primary)
        .frame(width: 20, height: 20)
        .background(Color(.secondarySystemBackground), in: .circle)
        .offset(x: 2, y: -2)
        .motionMicroTransition()
        .accessibilityHidden(true)
    }
  }

  private func endButton(diameter: CGFloat) -> some View {
    Button(role: .destructive) {
      store.send(.endPressed)
    } label: {
      Image(systemName: "phone.down.fill")
        .font(.body.weight(.semibold))
        .foregroundStyle(.white)
        .frame(width: diameter, height: diameter)
        .background(.red, in: .circle)
        .openCodeTapTarget()
    }
    .buttonStyle(.plain)
    .accessibilityLabel("End voice call")
  }

  // MARK: Motion

  private func appeared() {
    FloatingCallTunables.register()
    FloatingCallStageTunables.register()
    FloatingCallConnectTunables.register()
    WispOrbTunables.register()
#if DEBUG
    if FloatingCallTunables.labScenes {
      Task { @MainActor in
        while !Task.isCancelled, !store.phase.isTerminal {
          let scenes: [FloatingCallScene] = [.idle, .listening, .thinking, .agentSpeaking, .bothSpeaking, .needsInput]
          for scene in scenes {
            center.scene = scene
            try? await Task.sleep(for: .seconds(2.5))
          }
        }
      }
    }
#endif
    lastPanelRequest = center.panelRequest.count
    // Carried over to another screen grown: it stays grown.
    if store.floatingStage.stage != .orb {
      bloomMounted = true
      motion.jump(to: store.floatingStage.stage)
    }
    mountTask = Task { @MainActor in
      // After the break-out has landed, while the orb just rests.
      try? await Task.sleep(for: .seconds(1.2))
      guard !Task.isCancelled else { return }
      bloomMounted = true
    }
    let fresh = store.phase == .connecting && store.connectedAt == nil
    // A call just started from the drawer starts as its Call button, however
    // it was started (Siri and Shortcuts too, while the drawer is open).
    let from = center.breakoutFrom ?? (fresh ? center.landingButton : nil)
    center.breakoutFrom = nil
    guard fresh, !reduceMotion, let button = from, button.width > 0 else {
      // Carried over (a switch, another scene, back from the background), or
      // Reduce Motion: it appears where it rests, with no break-out to keep
      // clear, so the bigger field mounts now rather than mid-grow.
      mountTask?.cancel()
      bloomMounted = true
      withAnimation(Motion.swap.animation(reduceMotion: reduceMotion)) { opacity = 1 }
      return
    }
    opacity = 1
    let area = liveRestArea
    connect.start(from: button, rest: { area().frame(at: center.place ?? FloatingCallPlace()) })
  }

  private func expand() {
    guard !store.phase.isTerminal, float.position == nil, dragMode == nil else { return }
    store.send(.floatingStage(.orbTapped))
  }

  /// Drifting or held when something else takes the shape: it rests where it is.
  private func settleFloat() {
    touch = nil
    if let point = float.stop() { rest(at: point) }
  }

  /// The stage changed without a drag (a tap, the chevron, VoiceOver, the
  /// playground): the shape springs there from wherever it is.
  private func grow(to next: FloatingCallStage) {
    guard !motion.isDragging, motion.target != next, !store.phase.isTerminal else { return }
    connect.cancel()
    settleFloat()
    hideTag()
    bloomMounted = true
    if next != .orb { dismissKeyboard() }
    motion.animate(to: next, reduceMotion: reduceMotion)
  }

  /// Grown past the orb, the card and sheet take the screen's foot: the
  /// keyboard goes, as it does when a sheet comes up, so Mute and End are
  /// never under it. Only this scene's: another window's typing stays.
  private func dismissKeyboard() {
    guard let scene = window?.hostWindow?.windowScene else {
      UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
      return
    }
    scene.windows.forEach { $0.endEditing(true) }
  }

  /// A keyboard rising in this scene (a field the card doesn't cover, a
  /// sheet's search) would bury Mute and End at the screen's foot: the card
  /// or sheet shrinks to the orb, which rides above it.
  private func keyboardRose(_ note: Notification) {
    guard store.floatingStage.stage != .orb, !motion.isDragging, !store.phase.isTerminal,
      let scene = window?.hostWindow?.windowScene, scene.windows.contains(where: \.isKeyWindow),
      let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
      end.height > 0, end.minY < scene.screen.bounds.maxY
    else { return }
    store.send(.floatingStage(.keyboardRose))
  }

  /// A keyboard the composer doesn't ride (the drawer's search, a sheet's
  /// field) would hide the orb resting above the composer: it rests above
  /// the keyboard instead, and back down as it goes. Another scene's
  /// keyboard leaves it be.
  private func keyboardMoved(_ note: Notification) {
    var top: CGFloat?
    if let host = window?.hostWindow, let scene = host.windowScene, scene.windows.contains(where: \.isKeyWindow),
      let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
      let local = host.convert(end, from: scene.screen.coordinateSpace)
      if local.height > 0, local.width > 0, local.minY < host.bounds.maxY { top = local.minY }
    }
    guard top != keyboardTop else { return }
    keyboardTop = top
    layout.keyboardTop = top
    let area = restArea
    float.clamp(into: area.reach.union(area.bounds))
  }

  /// The call ended: from any stage, mid-lift included, the shape flies
  /// into the drawer's Call button with the drawer open, fading as it
  /// lands, or shrinks away where it rests when there's none to land in.
  private func leave() {
    hideTag()
    let geometry = stageGeometry
    let flight = connect.hangUp(reduceMotion: reduceMotion)
    let shaping = motion.isActive
    let current: CGRect = shaping ? motion.frame(in: geometry) : (flight?.frame ?? restingFrame)
    let drifting = float.velocity
    let velocity: [CGFloat]? = shaping ? nil : flight?.velocity ?? [drifting.dx, drifting.dy, 0, 0]
    settleFloat()
    let rest = restFrame
    let button = center.landingButton
    let center = center
    var target: (@MainActor () -> CGRect?)?
    if button != nil { target = { @MainActor in center.landingButton } }
    if !reduceMotion, button != nil { center.isLanding = true }
    // The drawer's Call button is glass, not a solid disc: the shape flies
    // into it fading, rather than taking a disc's look.
    motion.land(
      in: button ?? rest.insetBy(dx: rest.width * 0.25, dy: rest.height * 0.25),
      from: current, velocity: velocity, fades: true,
      target: target, geometry: geometry, reduceMotion: reduceMotion
    )
  }

  /// The voice agent moved the call, or its session went away: say where it
  /// talks now. The user's own switches stay quiet.
  private func sessionMoved(to title: String) {
    guard !store.phase.isTerminal else { return }
    showTag("Now talking in \(title)")
  }

  private func showTag(_ text: String) {
    guard !motion.isActive else { return }
    tagTask?.cancel()
    withAnimation(Motion.microIn.animation(reduceMotion: reduceMotion)) { tagText = text }
    tagTask = Task { @MainActor in
      // motion-allow: sleep-visual-timer -- how long the tag stays up to be read
      try? await Task.sleep(for: .seconds(2.2))
      guard !Task.isCancelled else { return }
      hideTag()
    }
  }

  private func hideTag() {
    guard tagText != nil else { return }
    withAnimation(Motion.microOut.animation(reduceMotion: reduceMotion)) { tagText = nil }
  }

  private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }

  /// 0 below `low`, 1 above `high`, eased between.
  private func smooth(_ low: CGFloat, _ high: CGFloat, _ value: CGFloat) -> CGFloat {
    let t = min(1, max(0, (value - low) / (high - low)))
    return t * t * (3 - 2 * t)
  }
}

/// The tag beside the orb naming the session the call talks to.
private struct FloatingCallTag: View {
  let text: String

  var body: some View {
    Text(text)
      .font(.subheadline.weight(.medium))
      .lineLimit(1)
      .padding(.horizontal, 14)
      .frame(height: 36)
      .glassEffect(.regular, in: .capsule)
      .accessibilityHidden(true)
  }
}

/// One of the card's controls: an equal circle, centred in an equal share
/// of the row, so every glyph sits on one line.
struct FloatingCallControl: View {
  let name: String
  let systemImage: String
  let diameter: CGFloat
  var isOn = false
  var isEnabled = true
  var isDestructive = false
  /// Shown so the layout can be judged; needs plumbing that isn't built yet.
  var isPlaceholder = false
  let action: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    Button(action: action) {
      Image(systemName: systemImage)
        .font(.system(size: diameter * 0.38, weight: .semibold))
        .symbolRenderingMode(.monochrome)
        .foregroundStyle(isDestructive ? Color.white : isOn ? Color(.systemBackground) : Color.primary)
        .frame(width: diameter, height: diameter)
        .background(isDestructive ? AnyShapeStyle(Color.red) : isOn ? AnyShapeStyle(Color(.label)) : AnyShapeStyle(Color(.tertiarySystemFill)), in: .circle)
        .frame(maxWidth: .infinity, minHeight: max(44, diameter))
        .contentShape(.rect)
        .opacity(isPlaceholder || !isEnabled ? 0.35 : 1)
        // Mute turning on, or every control dimming as the call ends, eases
        // rather than flipping.
        .contentTransition(.symbolEffect(.replace))
        .animation(Motion.swap.animation(reduceMotion: reduceMotion), value: isOn)
        .animation(Motion.swap.animation(reduceMotion: reduceMotion), value: isEnabled)
    }
    .buttonStyle(.plain)
    .disabled(isPlaceholder || !isEnabled)
    .accessibilityLabel(name)
    .accessibilityHint(isPlaceholder ? "Not available in this prototype" : "")
  }
}

/// How long the call has run, or what it's doing before it connects.
struct FloatingCallDuration: View {
  let store: StoreOf<VoiceFeature>
  let status: String

  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { context in
      Text(text(at: context.date))
        .font(.footnote.monospacedDigit())
        .foregroundStyle(.secondary)
    }
    .accessibilityLabel("Call duration")
  }

  private func text(at date: Date) -> String {
    guard let connectedAt = store.connectedAt else { return status }
    let seconds = max(0, Int(date.timeIntervalSince(connectedAt)))
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
  }
}
