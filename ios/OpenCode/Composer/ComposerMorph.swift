import SwiftUI

/// The composer, or a control in it, morphing into a panel fitted to the
/// keyboard's region (OC-318, OC-354). One glass shape takes over from the
/// source's glass at the source's exact frame, then grows on one spring to
/// where it rests, over a progressive blur of the screen above it, while its
/// content arrives out of a blur. Everything is placed from that one
/// progress, so opening and closing in any order only retargets the spring:
/// nothing can be left half drawn. Under Reduce Motion it doesn't travel; it
/// cross-fades in place.
nonisolated enum ComposerMorphTunables {
  /// Where a sheet folding into the composer gives its glass up (progress
  /// 1 → 0): on the tap it vanished and left the photos as a ghost.
  static let photoGlassOut = Tunable<CGFloat>("composer.morph.photoGlassOut", "Photo sheet glass leaves at", default: 0.35, in: 0...1, step: 0.05)
  /// How far a pull down past compact brings the composer back up under it.
  static let composerRise = Tunable<CGFloat>("composer.morph.photoComposerRise", "Composer rises over (pt)", default: 160, in: 40...400, step: 10)
  static let photoContentDelay = Tunable<Double>("composer.morph.photoContentDelay", "Photo content delay (s)", default: 0, in: 0...0.2, step: 0.005)
  static let photoBackdropBlur = Tunable<CGFloat>("composer.morph.photoBackdropBlur", "Photo backdrop blur", default: 0, in: 0...30, step: 0.5)
  static let photoBackdropDim = Tunable<CGFloat>("composer.morph.photoBackdropDim", "Photo backdrop dim", default: 0, in: 0...0.5, step: 0.01)
  /// Going from narrow to wide, the width leads the height.
  static let widthLead = Tunable<CGFloat>("composer.morph.widthLead", "Width leads ×", default: 1.6, in: 1...3, step: 0.05)
  /// What it grows out of (the + menu's rows) dissolves into a blur this
  /// strong as the content arrives, and grows this much with the glass.
  static let outgoingBlur = Tunable<CGFloat>("composer.morph.outgoingBlur", "Outgoing blur", default: 10, in: 0...30, step: 0.5)
  static let outgoingGrowth = Tunable<CGFloat>("composer.morph.outgoingGrowth", "Outgoing growth", default: 0.12, in: 0...0.6, step: 0.01)
  /// Kit: "more blur during transitions for new elements".
  static let contentBlur = Tunable<CGFloat>("composer.morph.contentBlur", "Content arrival blur", default: 14, in: 0...30, step: 0.5)
  /// Cross-fading with what it grows out of, the content is whole by this
  /// share of its reveal (1 is a plain cross-fade). At 1 both sat half gone
  /// and blurred mid-way: a stalled frame there read as an empty glass blob
  /// (Kit: “this little flash”).
  static let photoContentLead = Tunable<CGFloat>("composer.morph.photoContentLead", "Content leads cross-fade by", default: 0.4, in: 0.1...1, step: 0.05)
  static let exitBlur = Tunable<CGFloat>("composer.morph.exitBlur", "Content exit blur", default: 10, in: 0...30, step: 0.5)
  static let backdropBlur = Tunable<CGFloat>("composer.morph.backdropBlur", "Backdrop blur", default: 18, in: 0...40, step: 0.5)
  static let dimDark = Tunable<CGFloat>("composer.morph.dimDark", "Backdrop dim (dark)", default: 0.3, in: 0...0.8, step: 0.01)
  static let dimLight = Tunable<CGFloat>("composer.morph.dimLight", "Backdrop dim (light)", default: 0.12, in: 0...0.8, step: 0.01)
  static let topRadius = Tunable<CGFloat>("composer.morph.topRadius", "Sheet top corners", default: 30, in: 8...48, step: 1)
  /// Concentric with the display's corners, a sheet's inset in.
  static let bottomRadius = Tunable<CGFloat>("composer.morph.bottomRadius", "Sheet bottom corners", default: 46, in: 8...64, step: 1)
  static let bottomInset = Tunable<CGFloat>("composer.morph.bottomInset", "Sheet bottom inset", default: 8, in: 0...30, step: 1)
  static let sideInset = Tunable<CGFloat>("composer.morph.sideInset", "Sheet side inset", default: 8, in: 0...30, step: 1)
  /// How far above the composer a sheet stands without a software keyboard
  /// to take the height of.
  static let leastLift = Tunable<CGFloat>("composer.morph.leastLift", "Sheet height without a keyboard", default: 300, in: 120...600, step: 5)
  /// Drawn down this far, or thrown down this fast, it closes.
  static let dragCloses = Tunable<CGFloat>("composer.morph.dragCloses", "Drag closes past", default: 90, in: 20...300, step: 5)
  static let throwCloses = Tunable<CGFloat>("composer.morph.throwCloses", "Throw closes at (pt/s)", default: 700, in: 100...3_000, step: 50)
  static let photoExpandDrag = Tunable<CGFloat>("composer.morph.photoExpandDrag", "Photo expand drag", default: 36, in: 12...120, step: 2)
  static let photoExpandVelocity = Tunable<CGFloat>("composer.morph.photoExpandVelocity", "Photo expand velocity (pt/s)", default: 450, in: 100...1_500, step: 25)
  static let photoCollapseDrag = Tunable<CGFloat>("composer.morph.photoCollapseDrag", "Photo collapse drag", default: 48, in: 16...160, step: 2)
  static let photoScrollExpand = Tunable<CGFloat>("composer.morph.photoScrollExpand", "Photo scroll expand", default: 28, in: 8...100, step: 2)
  static let dismissDrop = Tunable<CGFloat>("composer.morph.photoDismissDrop", "Photo sheet dismiss drop", default: 88, in: 20...240, step: 4)
  static let composerSink = Tunable<CGFloat>("composer.morph.photoComposerSink", "Composer sink under sheet", default: 28, in: 0...80, step: 2)

  static let plusMenuSheetDescriptors: [TunableDescriptor] = [
    photoGlassOut.descriptor, composerRise.descriptor,
    PhotoFlightTunables.closeStart.descriptor, PhotoFlightTunables.closeSpan.descriptor, PhotoFlightTunables.closeScale.descriptor,
    photoContentDelay.descriptor, photoContentLead.descriptor,
    photoBackdropBlur.descriptor, photoBackdropDim.descriptor,
    photoExpandDrag.descriptor, photoExpandVelocity.descriptor,
    photoCollapseDrag.descriptor, photoScrollExpand.descriptor,
    dismissDrop.descriptor, composerSink.descriptor,
    PlusMenuTunables.menuBlur.descriptor, PlusMenuTunables.menuScale.descriptor,
    PlusMenuTunables.rowSpan.descriptor,
    PlusMenuTunables.collapseEnd.descriptor,
    PlusMenuTunables.plusPop.descriptor,
    PlusMenuTunables.holdDuration.descriptor,
    PlusMenuTunables.peekBlur.descriptor, PlusMenuTunables.peekDim.descriptor, PlusMenuTunables.peekFeather.descriptor,
    PlusMenuTunables.allPhotosPadding.descriptor,
    PlusMenuTunables.videoBadgeInset.descriptor, PlusMenuTunables.videoBadgeRadius.descriptor,
    PhotoPillTunables.systemTint.descriptor,
    PhotoPillTunables.tintOpacity.descriptor, PhotoPillTunables.countRoll.descriptor,
    PlusMenuTunables.videoBadgeOpacity.descriptor,
    PlusMenuTunables.gridInset.descriptor,
    PlusMenuTunables.selectionDim.descriptor, PlusMenuTunables.limitDim.descriptor, PlusMenuTunables.selectionBadgeSize.descriptor,
    PlusMenuTunables.selectionBadgeInset.descriptor,
    PlusCameraTunables.captureInset.descriptor, PlusCameraTunables.captureRadius.descriptor,
  ] + ComposerTunables.plusMenuDescriptors

  static let plusMenuSheetKeys: Set<String> = Set(plusMenuSheetDescriptors.map(\.key))

  static func register(in store: TuningStore = .shared) {
    store.register(widthLead, contentBlur, exitBlur, backdropBlur, dimDark, dimLight, outgoingBlur, outgoingGrowth)
    PhotoFlightTunables.register(in: store)
    store.register(PlusMenuTunables.menuDrop, PlusMenuTunables.menuInset)
    store.register(topRadius, bottomRadius, bottomInset, sideInset, leastLift, dragCloses, throwCloses)
  }

  /// The plus menu and photo sheet's tunables (`plusMenuSheetDescriptors`).
  static func registerPlusMenuSheet(in store: TuningStore = .shared) {
    store.register(photoGlassOut, composerRise)
    store.register(PhotoFlightTunables.closeStart, PhotoFlightTunables.closeSpan, PhotoFlightTunables.closeScale)
    store.register(photoContentDelay)
    store.register(photoContentLead)
    store.register(photoBackdropBlur, photoBackdropDim, photoExpandDrag, photoExpandVelocity, photoCollapseDrag, photoScrollExpand)
    store.register(dismissDrop, composerSink)
    store.register(PlusMenuTunables.menuBlur, PlusMenuTunables.menuScale, PlusMenuTunables.rowSpan)
    store.register(PlusMenuTunables.collapseEnd)
    store.register(PlusMenuTunables.plusPop)
    store.register(PlusMenuTunables.holdDuration)
    store.register(
      PlusMenuTunables.peekBlur, PlusMenuTunables.peekDim, PlusMenuTunables.peekFeather,
      PlusMenuTunables.allPhotosPadding, PlusMenuTunables.videoBadgeInset, PlusMenuTunables.videoBadgeRadius
    )
    PhotoPillTunables.register(in: store)
    store.register(PlusMenuTunables.videoBadgeOpacity)
    store.register(PlusMenuTunables.gridInset)
    store.register(PlusMenuTunables.selectionDim, PlusMenuTunables.limitDim)
    store.register(PlusMenuTunables.selectionBadgeSize, PlusMenuTunables.selectionBadgeInset)
    store.register(PlusCameraTunables.captureInset, PlusCameraTunables.captureRadius)
    ComposerTunables.registerPlusMenu(in: store)
  }
}

/// Whether a morph is open, and where it grows from. A plain object: the
/// surface reads it, and only the surface redraws as a finger drags it.
@MainActor
@Observable
final class ComposerMorph {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  /// `armed`: drawn on its source, its content built but not yet shown,
  /// for the frame before it grows (`armThenOpen`).
  enum Phase: Equatable { case closed, armed, open, closing }

  private(set) var phase = Phase.closed
  /// How much of its content shows (0–1), on its own clock.
  private(set) var content: CGFloat = 0
  /// How far a finger has drawn it down (points; 0 at rest).
  var drag: CGFloat = 0
  /// Its bottom edge is where it rests open. It travels with the morph, or
  /// on its own animation where a keyboard leaves or returns beneath it, so
  /// whatever rides the keyboard (the composer) stays under the glass.
  private(set) var bottomOpen = false
  /// Bumped on every open, close and reset: deferred work from an earlier
  /// one checks it and does nothing (`after`).
  @ObservationIgnored private(set) var generation = 0
  /// Open, its fold starting on the next turn (`launchThenFold`).
  private(set) var foldPending = false

  var isOpen: Bool { phase == .open }
  /// Drawn: armed, open, or shrinking back into its source.
  var isShown: Bool { phase != .closed }
  /// Open or about to be: what a tap on its source toggles.
  var isOpening: Bool { (phase == .open && !foldPending) || phase == .armed }

  func open() {
    generation += 1
    foldPending = false
    phase = .open
    bottomOpen = true
    content = 1
  }

  /// Wall-clock seconds for `seconds` of animation time, under slow motion too.
  nonisolated static func wallSeconds(_ seconds: Double) -> Double {
    AnimationTimeScale.shared.wallSeconds(forVirtual: seconds)
  }

  /// Scales a SwiftUI `Animatable`-driven animation by `AnimationTimeScale`
  /// when render-time slow motion is active (`1×` is a no-op).
  nonisolated static func scaled(_ animation: Animation, delay: Double = 0) -> Animation {
    let scale = AnimationTimeScale.shared.scale
    let speedAdjusted = abs(scale - 1.0) > 1e-5 ? animation.speed(scale) : animation
    guard delay > 0 else { return speedAdjusted }
    return speedAdjusted.delay(AnimationTimeScale.shared.wallSeconds(forVirtual: delay))
  }

  /// Opens on `animation`, its bottom edge on `edge` if given.
  private func open(_ animation: Animation, edge: Animation?, contentDelay: Double? = nil) {
    withAnimation(Self.scaled(animation)) {
      generation += 1
      phase = .open
      if edge == nil { bottomOpen = true }
    }
    if let edge { withAnimation(edge) { bottomOpen = true } }
    // Its content arrives a beat after the glass starts to grow, on the
    // same role (under Reduce Motion the glass's own fade shows it instead).
    let delay = contentDelay ?? Motion.contentDelay.value
    let arrival = Self.scaled(Motion.panelOpen.animation(reduceMotion: false), delay: delay)
    withAnimation(arrival) { content = 1 }
  }

  /// Opens in two steps. In the tap it stands on its source while `prepare`
  /// builds its content (a long list's first layout stalls the main thread).
  /// On the next turn of the run loop `launch` runs (a keyboard resigning,
  /// another stall) and the spring starts in the same turn, after both, so
  /// no frame of it is skipped and whatever `launch` set moving (the
  /// keyboard) starts on the same frame. Reopened mid-fold, it grows back
  /// from where it is, at once.
  func armThenOpen(
    _ animation: Animation, edge: Animation? = nil, contentDelay: Double? = nil,
    prepare: () -> Void, launch: @escaping @MainActor () -> Void,
    opened: @escaping @MainActor () -> Void
  ) {
    if phase == .closing || foldPending {
      foldPending = false
      prepare()
      launch()
      open(animation, edge: edge, contentDelay: contentDelay)
      return opened()
    }
    generation += 1
    // Where it stands and rests is set, not animated from where it was.
    var still = Transaction()
    still.disablesAnimations = true
    withTransaction(still) { phase = .armed }
    prepare()
    after(.milliseconds(1)) { [weak self] in
      guard let self, self.phase == .armed else { return }
      launch()
      self.open(animation, edge: edge, contentDelay: contentDelay)
      opened()
    }
  }

  /// Folds back into its source on `animation` from wherever a finger drew
  /// it, its bottom edge on `edge` if given. A photo dismissal keeps content
  /// on this clock too; issuing content-out first would start the detached
  /// footer fading before the return spring receives the phase change.
  func fold(_ animation: Animation, edge: Animation? = nil, reduceMotion: Bool, contentFollowsFold: Bool = false, completion: @escaping () -> Void = {}) {
    foldPending = false
    if phase == .open, content > 0, !contentFollowsFold {
      withAnimation(Self.scaled(Motion.panelClose.animation(reduceMotion: false))) { content = 0 }
    }
    // The generation the close takes if it starts one (`beginClose`).
    let closing = generation + 1
    withAnimation(Self.scaled(animation), completionCriteria: .removed) {
      drag = 0
      beginClose(movesEdge: edge == nil)
    } completion: { [weak self] in
      self?.finishClose(closing)
      completion()
    }
    if let edge, phase == .closing { withAnimation(edge) { bottomOpen = false } }
  }

  /// Folds in two steps, like `armThenOpen`: `launch` runs in the tap (a
  /// keyboard coming back stalls the main thread and lays the screen out
  /// again), and the fold starts on the next turn, after that commit, so
  /// none of its frames is skipped. Reopened meanwhile, it stays open.
  /// `landed` runs once Core Animation reports this fold removed, while the
  /// morph is still `.closing`, unless it reopened, closed or reset since.
  func launchThenFold(
    _ animation: Animation, reduceMotion: Bool, launch: () -> Void, edge: @escaping @MainActor () -> Animation?,
    landed: @escaping @MainActor () -> Void = {}
  ) {
    if foldPending { return }
    guard phase == .open else {
      launch()
      return close(reduceMotion: reduceMotion)
    }
    generation += 1
    withAnimation(Self.scaled(Motion.panelClose.animation(reduceMotion: false))) {
      foldPending = true
      content = 0
    }
    launch()
    after(.milliseconds(1)) { [weak self] in
      guard let self, self.foldPending else { return }
      let folding = self.generation + 1
      self.fold(animation, edge: edge(), reduceMotion: reduceMotion) { [weak self] in
        if self?.generation == folding { landed() }
      }
    }
  }

  /// Shrinks back into its source on `Motion.panelClose`, drawn until Core
  /// Animation reports the fold removed. Armed, it hadn't grown: it's gone
  /// at once.
  func close(reduceMotion: Bool, movesEdge: Bool = true) {
    let closing = generation + 1
    withAnimation(Self.scaled(Motion.panelClose.animation(reduceMotion: reduceMotion)), completionCriteria: .removed) {
      beginClose(movesEdge: movesEdge)
    } completion: { [weak self] in
      self?.finishClose(closing)
    }
  }

  /// Starts a close inside the caller's animation, bumping the generation
  /// by one, which its `.removed` completion hands to `finishClose`.
  private func beginClose(movesEdge: Bool) {
    if phase == .armed { return reset() }
    guard phase == .open else { return }
    generation += 1
    // Its pending fold's turn is dropped by the bump above: the flag goes too.
    foldPending = false
    phase = .closing
    if movesEdge { bottomOpen = false }
    content = 0
  }

  /// The fold has landed: unless it reopened, closed again or reset since,
  /// it stops being drawn (`PresenceGate`'s rule, on the morph's generation).
  /// A turn later: a fold nothing draws reports removed inside the very
  /// transaction that started it.
  private func finishClose(_ closing: Int) {
    Task { @MainActor [weak self] in self?.endClose(closing) }
  }

  private func endClose(_ closing: Int) {
    guard closing == generation, phase == .closing else { return }
    var still = Transaction()
    still.disablesAnimations = true
    withTransaction(still) {
      phase = .closed
      drag = 0
    }
  }

  /// Gone at once, with no shrink (a session switch, a call, a request).
  func reset() {
    generation += 1
    foldPending = false
    phase = .closed
    bottomOpen = false
    content = 0
    drag = 0
  }

  /// Runs `work` after `delay` unless the morph opened, closed or reset meanwhile.
  func after(_ delay: Duration, _ work: @escaping @MainActor () -> Void) {
    let expected = generation
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: delay)
      guard let self, self.generation == expected else { return }
      work()
    }
  }

  /// Whether a drag let go closes it: drawn past `dragCloses`, or thrown down.
  static func closes(translation: CGFloat, predicted: CGFloat, velocity: CGFloat) -> Bool {
    translation > ComposerMorphTunables.dragCloses.value
      || (velocity > ComposerMorphTunables.throwCloses.value && predicted > translation)
  }
}

/// Where a morph rests, as frames in the surface's coordinate space.
nonisolated struct ComposerMorphGeometry: Equatable {
  /// Where it grows from, and folds back into: kept live (the composer's
  /// glass as it is now), so a close retargets if the source moves.
  var source: CGRect
  var sourceRadius: CGFloat
  /// Where it rests open.
  var target: CGRect
  var topRadius: CGFloat
  var bottomRadius: CGFloat

  /// A sheet over the keyboard's region: as wide as `column` (or the screen,
  /// inset), from `top` to the screen's bottom, or to a keyboard's top when
  /// one is up (`keyboardTop`), its height then kept and its top raised, never
  /// above `ceiling`. `edgeToEdge` drops the side and bottom insets.
  static func sheet(top: CGFloat, column: CGRect?, screen: CGRect, keyboardTop: CGFloat?, ceiling: CGFloat, edgeToEdge: Bool = false) -> CGRect {
    let side = edgeToEdge ? 0 : ComposerMorphTunables.sideInset.value
    let inset = edgeToEdge ? 0 : ComposerMorphTunables.bottomInset.value
    let x = column?.minX ?? screen.minX + side
    let width = column?.width ?? screen.width - side * 2
    let floor = screen.maxY - inset
    let height = max(floor - top, 120)
    let bottom = keyboardTop.map { min($0 - inset, floor) } ?? floor
    let rested = max(bottom - height, ceiling)
    return CGRect(x: x, y: rested, width: width, height: max(bottom - rested, 120))
  }

  /// The same, its rest's top moved to `y`. When `keepingBottom` is true,
  /// the bottom edge stays anchored at `target.maxY` as the top rises or
  /// falls between detents.
  func resting(at y: CGFloat, keepingBottom: Bool = false) -> Self {
    var moved = self
    let bottom = moved.target.maxY
    moved.target.origin.y = y
    if keepingBottom {
      moved.target.size.height = max(bottom - y, 120)
    }
    return moved
  }

  /// The morph's frame and corners at `progress` (0 the source, 1 the
  /// target, past 1 a spring's overshoot), drawn down by `drag`.
  func frame(progress: CGFloat, bottom pb: CGFloat? = nil, drag: CGFloat) -> (rect: CGRect, top: CGFloat, bottom: CGFloat) {
    let p = progress
    // Narrow to wide, the width gets there first.
    let lead = ComposerMorphTunables.widthLead.value
    let pw = p >= 1 ? p : 1 - pow(1 - max(p, 0), lead)
    func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
    let minX = lerp(source.minX, target.minX, pw)
    let maxX = lerp(source.maxX, target.maxX, pw)
    let minY = lerp(source.minY, target.minY, p) + drag
    let maxY = lerp(source.maxY, target.maxY, pb ?? p) + drag
    let rect = CGRect(x: minX, y: minY, width: max(maxX - minX, 1), height: max(maxY - minY, 1))
    let clamped = min(max(p, 0), 1)
    let limit = min(rect.width, rect.height) / 2
    return (rect, min(lerp(sourceRadius, topRadius, clamped), limit), min(lerp(sourceRadius, bottomRadius, clamped), limit))
  }

  static var dismissDrop: CGFloat { ComposerMorphTunables.dismissDrop.value }
  static var composerSink: CGFloat { ComposerMorphTunables.composerSink.value }

  /// Interpolates the single `+` menu / photo sheet surface between its `+`
  /// seed (`progress == 0`) and its resting menu card (`progress == 1`).
  static func menuSource(
    progress: CGFloat,
    seed: CGRect,
    seedRadius: CGFloat,
    menu: CGRect,
    menuRadius: CGFloat,
    dragOffset: CGFloat = 0,
    reduceMotion: Bool
  ) -> (rect: CGRect, radius: CGFloat) {
    let offsetMenu = menu.offsetBy(dx: 0, dy: dragOffset)
    guard !reduceMotion, seed != .zero else { return (offsetMenu, menuRadius) }
    func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
    let rect = CGRect(
      x: lerp(seed.minX, offsetMenu.minX, progress),
      y: lerp(seed.minY, offsetMenu.minY, progress),
      width: max(lerp(seed.width, offsetMenu.width, progress), 1),
      height: max(lerp(seed.height, offsetMenu.height, progress), 1)
    )
    let clamped = min(max(progress, 0), 1)
    let limit = min(rect.width, rect.height) / 2
    return (rect, min(lerp(seedRadius, menuRadius, clamped), limit))
  }

  /// Upward travel grows a sheet toward its expanded detent. A dismissal drag
  /// from compact carries the whole sheet, without compressing its grid or
  /// clamping the grabber above the finger at a minimum height.
  static func stretched(rect: CGRect, pull: CGFloat, stretchesUpward: Bool, translatesDownward: Bool = false) -> (rect: CGRect, downward: CGFloat) {
    guard stretchesUpward, !(translatesDownward && pull > 0) else { return (rect, pull) }
    let minHeight = min(rect.height, 120)
    let height = max(rect.height - pull, minHeight)
    return (
      CGRect(
        x: rect.minX,
        y: rect.maxY - height,
        width: rect.width,
        height: height
      ),
      0
    )
  }

  /// A dismissal destination belongs only to that fold. Once closed, the next
  /// menu must use its full measured frame, not squeeze its rows into the + seed.
  static func resolvedSource(shown: Bool, sheetActive: Bool, source: CGRect, openedFrom: CGRect?, landsOn: CGRect?) -> CGRect {
    if sheetActive { return openedFrom ?? source }
    return shown ? landsOn ?? source : source
  }

  /// Glass opacity for a morphing sheet. Continuous-glass morphs (opening the
  /// photo sheet from the + menu or folding back onto it with Back) stay at 1
  /// from `.armed` through `.open` so the menu bubble and Photos row never
  /// vanish on the tap frame; downward dismissals fade out across the full
  /// downward travel (`progress: 1 -> 0`). When the unified surface is in its
  /// `+` menu phase (`!shown`), `menuProgress` drives the seed-to-menu fade.
  static func glassFade(
    progress: CGFloat,
    menuProgress: CGFloat = 0,
    shown: Bool = true,
    armed: Bool,
    continuousGlass: Bool,
    dismissesDown: Bool = false,
    reduceMotion: Bool
  ) -> Double {
    if !shown {
      let clampedMenu = Double(min(max(menuProgress, 0), 1))
      return reduceMotion ? clampedMenu : Double(min(max(menuProgress / 0.35, 0), 1))
    }
    let clamped = Double(min(max(progress, 0), 1))
    if dismissesDown { return clamped }
    if continuousGlass { return 1 }
    if reduceMotion { return clamped }
    if armed { return 0 }
    return Double(min(max(progress / 0.1, 0), 1))
  }

  /// Effective opacity of the outgoing stand-in content (such as the + menu's
  /// rows dissolving into the photo sheet).
  static func outgoingOpacity(reveal: CGFloat, shown: Bool, fade: Double) -> Double {
    let clamped = min(max(reveal, 0), 1)
    let showing = shown ? 1 - Double(clamped) : 0
    return showing * fade
  }

  /// Where a sheet dismissing downward lands as `progress` goes from 1 to 0.
  static func downwardDismissSource(from target: CGRect, drop: CGFloat = Self.dismissDrop) -> CGRect {
    target.offsetBy(dx: 0, dy: drop)
  }

  /// State of the unified `+` menu / photo sheet surface across `.closed`,
  /// `.menu`, `.photos`, back-to-menu `.closing`, and downward sheet dismiss.
  @MainActor
  static func unifiedMenuState(
    menuShown: Bool,
    morph: ComposerMorph,
    dismissesDown: Bool
  ) -> (
    usesDownwardDismiss: Bool,
    closingToMenu: Bool,
    menuProgress: CGFloat,
    menuInteractive: Bool,
    entranceProgress: CGFloat
  ) {
    let shown = morph.isShown
    let sheetActive = morph.isOpening || morph.foldPending
    let usesDownwardDismiss = shown && dismissesDown && !sheetActive
    let closingToMenu = shown && !dismissesDown && !sheetActive
    let menuProgress: CGFloat = (menuShown || sheetActive || (closingToMenu && menuShown)) ? 1 : 0
    let menuInteractive = menuShown && !sheetActive
    let entranceProgress: CGFloat = (menuShown || sheetActive) ? 1 : 0
    return (
      usesDownwardDismiss: usesDownwardDismiss,
      closingToMenu: closingToMenu,
      menuProgress: menuProgress,
      menuInteractive: menuInteractive,
      entranceProgress: entranceProgress
    )
  }

}

/// The morph on screen: the backdrop, the glass and its content. Always
/// mounted (it draws nothing closed), so opening grows it from the source
/// instead of arriving open.
struct ComposerMorphSurface<Content: View>: View {
  let morph: ComposerMorph
  /// Where it folds back into, in the named space: the source as it is now.
  let source: CGRect
  /// Where it grows from: the source as it was when it opened (it may move
  /// beneath it meanwhile, carried by a keyboard going down).
  var openedFrom: CGRect?
  /// Where it folds back into when that's known as it closes (the source
  /// where a returning keyboard will carry it), rather than the source as
  /// it moves: the fold then never follows it frame by frame.
  var landsOn: CGRect?
  let sourceRadius: CGFloat
  /// Its bottom corners at rest, `composer.morph.bottomRadius` by default.
  var bottomRadius: CGFloat? = nil
  /// A search field in the content has the keyboard: while open, the sheet
  /// rises above it on the keyboard's spring.
  var contentHasKeyboard = false
  /// The keyboard stays as it folds (the photo sheet's, which never took
  /// it): its rest stays on the keyboard. Measured from the floor instead,
  /// its bottom dropped behind the keys in the fold's first frame and its
  /// rest rode the keyboard's slower curve down, so it hadn't landed when
  /// the menu took its glass back.
  var keyboardStaysAsItFolds = false
  /// Where it rests, from the screen and the keyboard's top (named space).
  let target: (_ screen: CGRect, _ keyboardTop: CGFloat?) -> CGRect
  /// Changes whenever the content's own inputs do; otherwise the content
  /// isn't rebuilt as the morph moves (a long list would be, every frame).
  let contentKey: AnyHashable
  var traceName: String? = nil
  /// DEBUG lab runs (`-lab-glass-trace`): opens and closes it in quick
  /// succession through its host's own paths (`<traceName>-spam`).
  var labSpam: (() -> Void)? = nil
  /// Controls along the sheet's foot, over its content but outside its
  /// mask: glass controls inside the masked content draw but can't be hit.
  /// They arrive and leave with the content.
  var foot: AnyView? = nil
  /// What it grows out of, drawn in its glass where that was (its source's
  /// frame) and dissolving as the content arrives, so the two cross-fade
  /// and nothing just vanishes (the + menu's rows growing into the photo
  /// sheet). Folding back onto it (`outgoingReturns`), it returns as the
  /// content leaves; folding anywhere else, it stays gone.
  var outgoing: AnyView? = nil
  /// What `outgoing` shows: it's rebuilt only when this changes.
  var outgoingKey: AnyHashable = 0
  var outgoingReturns = false
  var outgoingAlignedToBottom = false
  /// The `+` button seed (`34 × 34`) that a downward-dismissing photo sheet
  /// lands on when `landsOn` isn't overridden.
  var seed: CGRect = .zero
  var seedRadius: CGFloat = AttachmentMenuMetrics.seedSize / 2
  /// A photo sheet returns to a small + seed, not to a replacement glass
  /// surface. Keep that single surface opaque throughout its fold.
  var continuousGlass = false
  /// Dismissing a photo sheet slides it down and fades it out while the
  /// composer rises back into place from behind it.
  var dismissesDown = false
  /// The photo sheet stretches upward toward its expanded detent while its
  /// bottom edge stays anchored; the model sheet keeps a single rest.
  var stretchesUpward = false
  var translatesDownward = false
  var backdropBlur: CGFloat? = nil
  var backdropDim: CGFloat? = nil
  var onDismiss: () -> Void
  @ViewBuilder let content: () -> Content
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    // The morph's phase is read here, not by whoever hosts it, so only the
    // surface redraws as it opens and closes.
    let shown = morph.isShown
    let progress: CGFloat = morph.isOpen ? 1 : 0
    let bottomProgress: CGFloat = morph.bottomOpen ? 1 : 0
    let sheetActive = morph.isOpening || morph.foldPending
    let usesDownwardDismiss = shown && dismissesDown && !sheetActive
    let keyboardUp = contentHasKeyboard && (morph.isOpen || (keyboardStaysAsItFolds && shown))
    // Until its fold starts it is still open, so it keeps growing from
    // where it opened, whatever a keyboard does to its source meanwhile.
    let source = ComposerMorphGeometry.resolvedSource(
      shown: shown, sheetActive: sheetActive, source: source, openedFrom: openedFrom, landsOn: landsOn
    )
    let outgoingShown = sheetActive || outgoingReturns
    GeometryReader { proxy in
      let named = proxy.frame(in: .named(AttachmentMenuAnchors.space))
      let global = proxy.frame(in: .global)
      let keyboardTop = keyboardUp ? DockedKeyboard.frameInScreen.map { $0.minY - global.minY + named.minY } : nil
      let rest = target(named, keyboardTop)
      let targetInSpace = rest.offsetBy(dx: -named.minX, dy: -named.minY)
      let geometry = ComposerMorphGeometry(
        source: usesDownwardDismiss
          ? (landsOn ?? seed).offsetBy(dx: -named.minX, dy: -named.minY)
          : source.offsetBy(dx: -named.minX, dy: -named.minY),
        sourceRadius: usesDownwardDismiss ? seedRadius : sourceRadius,
        target: targetInSpace,
        topRadius: ComposerMorphTunables.topRadius.value, bottomRadius: bottomRadius ?? ComposerMorphTunables.bottomRadius.value
      )
      ZStack(alignment: .topLeading) {
        // A zero-dim backdrop can contain no rendered view. The modal target
        // must still cover the whole session and swallow the dismissing tap.
        Color.clear
          .contentShape(.rect)
          .onTapGesture { if morph.isOpen { onDismiss() } }
          .allowsHitTesting(morph.isOpen)
          .excludedFromDrawerPan(isEnabled: morph.isOpen)
          .accessibilityHidden(true)
        ComposerMorphBackdrop(
          progress: progress, shown: shown, sheetTop: geometry.target.minY, size: proxy.size,
          blur: reduceTransparency ? 0 : (backdropBlur ?? ComposerMorphTunables.backdropBlur.value),
          dim: (backdropDim ?? (colorScheme == .dark ? ComposerMorphTunables.dimDark.value : ComposerMorphTunables.dimLight.value)) * (reduceTransparency ? 1.6 : 1)
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        MorphBody(
          progress: progress, drag: morph.drag, restY: geometry.target.minY, bottomProgress: bottomProgress,
          reveal: morph.content, geometry: geometry,
          stretchesUpward: stretchesUpward, translatesDownward: translatesDownward, shown: shown,
          armed: morph.phase == .armed, isOpening: morph.isOpening, reduceMotion: reduceMotion, traceName: traceName,
          content: MorphContentHost(key: contentKey, content: content).equatable(),
          outgoing: outgoing.map { view in MorphContentHost(key: outgoingKey, content: { view }).equatable() },
          outgoingShown: outgoing != nil && outgoingShown && !reduceMotion,
          outgoingAlignedToBottom: outgoingAlignedToBottom,
          continuousGlass: continuousGlass,
          dismissesDown: usesDownwardDismiss
        )
        // The keyboard carries the sheet up and down on its own curve.
        .animation(DockedKeyboard.ride(reduceMotion: reduceMotion), value: keyboardUp)
        if let foot, shown {
          foot
            .modifier(MorphReveal(
              reveal: usesDownwardDismiss ? progress : morph.content, fade: nil,
              blur: reduceMotion || usesDownwardDismiss ? 0 : (morph.isOpen ? ComposerMorphTunables.contentBlur.value : ComposerMorphTunables.exitBlur.value),
              traceName: nil
            ))
            .modifier(MorphFootPlacement(
              progress: progress, drag: morph.drag, restY: geometry.target.minY, bottomProgress: bottomProgress,
              geometry: geometry, stretchesUpward: stretchesUpward, translatesDownward: translatesDownward, reduceMotion: reduceMotion,
              scalesToSource: usesDownwardDismiss
            ))
            .animation(DockedKeyboard.ride(reduceMotion: reduceMotion), value: keyboardUp)
            .allowsHitTesting(morph.isOpen)
            .accessibilityHidden(!morph.isOpen)
        }
      }
      .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
    }
    .ignoresSafeArea()
    #if DEBUG
    .overlay(alignment: .topLeading) {
      if let traceName { ComposerMorphTraceProbe(name: traceName, generation: morph.generation, spam: labSpam) }
    }
    #endif
  }
}

/// The content, rebuilt only when its key changes: the morph's frames
/// redraw the glass and the mask around it, never the content itself.
private struct MorphContentHost<Content: View>: View, Equatable {
  let key: AnyHashable
  let content: () -> Content

  var body: some View { content() }

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }
}

/// Everything above the sheet blurs, strongest at the sheet and fading out
/// toward the top, and dims a little, both growing with the morph. The blur
/// grows by its radius (in half points): a blur view's opacity can't fade
/// its effect, it only drops it.
struct ComposerMorphBackdrop: View, Animatable {
  var progress: CGFloat
  let shown: Bool
  let sheetTop: CGFloat
  let size: CGSize
  let blur: CGFloat
  let dim: CGFloat

  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  var body: some View {
    let strength = Double(min(max(progress, 0), 1))
    ZStack(alignment: .top) {
      if shown || strength > 0.001 {
        Color.black.opacity(Double(dim) * strength)
        if blur > 0 {
          // Gone at the top, whole from a little above the sheet down: the
          // margins beside the sheet blur too.
          ProgressiveBlur(band: max(Double((sheetTop - 80) / max(size.height, 1)), 0.05)...1, radius: (blur * CGFloat(strength) * 2).rounded() / 2)
        }
      }
    }
    .frame(width: size.width, height: size.height, alignment: .top)
  }
}

/// The glass and its content, placed from one progress. The content is laid
/// out once where the sheet rests and revealed by the glass's own shape, so
/// nothing inside reflows as it grows; it arrives out of a blur.
private struct MorphBody<Content: View>: View, Animatable {
  var progress: CGFloat
  var drag: CGFloat
  /// The rest's top, animated: a keyboard rising under it carries it up.
  var restY: CGFloat
  /// The bottom edge's own progress (`ComposerMorph.bottomOpen`).
  var bottomProgress: CGFloat
  /// How much of the content shows, on its own clock (`ComposerMorph.content`):
  /// animated by `MorphReveal`, never with the glass's values, so its
  /// spring can't take theirs over.
  let reveal: CGFloat
  let geometry: ComposerMorphGeometry
  let stretchesUpward: Bool
  var translatesDownward = false
  let shown: Bool
  /// On its source before it grows: its glass already there.
  let armed: Bool
  /// Opening (or open): the content arrives blurred more than it leaves.
  let isOpening: Bool
  let reduceMotion: Bool
  let traceName: String?
  let content: Content
  let outgoing: EquatableView<MorphContentHost<AnyView>>?
  let outgoingShown: Bool
  let outgoingAlignedToBottom: Bool
  let continuousGlass: Bool
  let dismissesDown: Bool

  #if DEBUG
  private func trace(
    _ rect: CGRect,
    stretchedTarget: CGRect,
    sourceRect: CGRect,
    top: CGFloat,
    bottom: CGFloat,
    travel: CGFloat,
    pull: CGFloat,
    fade: Double
  ) {
    guard let traceName else { return }
    ComposerMorphTrace.record(traceName, rect: rect)
    guard MotionXRay.shared.isRecording else { return }
    let clampedTravel = min(max(travel, 0), 1)
    let traceGrowth = outgoingAlignedToBottom ? 1 : (1 + ComposerMorphTunables.outgoingGrowth.value * clampedTravel)
    let traceOutgoingFade = outgoingAlignedToBottom && !isOpening && !reduceMotion
      ? Double(min(max((progress - 0.04) / 0.24, 0), 1))
      : fade
    MotionXRay.shared.recordMorphBody(
      name: traceName,
      shown: shown,
      progress: travel,
      bottomProgress: bottomProgress,
      drag: pull,
      reveal: ComposerMorphTrace.latestReveal(for: traceName, fallback: reveal),
      fade: fade,
      isOpening: isOpening,
      continuousGlass: continuousGlass,
      outgoingShown: outgoing != nil && outgoingShown && !reduceMotion,
      outgoingAlignedToBottom: outgoingAlignedToBottom,
      outgoingFade: traceOutgoingFade,
      outgoingGrowth: traceGrowth,
      outgoingBlur: ComposerMorphTunables.outgoingBlur.value,
      contentBlur: isOpening ? ComposerMorphTunables.contentBlur.value : ComposerMorphTunables.exitBlur.value,
      stretchedRect: rect,
      stretchedTarget: stretchedTarget,
      sourceRect: sourceRect,
      topRadius: top,
      bottomRadius: bottom
    )
  }

  private func traceClosed() {
    guard let traceName, MotionXRay.shared.isRecording else { return }
    MotionXRay.shared.recordMorphClosed(traceName)
  }
  #endif

  var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
    get { AnimatablePair(AnimatablePair(progress, drag), AnimatablePair(restY, bottomProgress)) }
    set { (progress, drag, restY, bottomProgress) = (newValue.first.first, newValue.first.second, newValue.second.first, newValue.second.second) }
  }

  // One body, no opaque helpers: Debug's opaque-type erasure miscasts a
  // second one's storage in a generic Animatable view.
  var body: some View {
    let placed = geometry.resting(at: restY, keepingBottom: stretchesUpward)
    // Under Reduce Motion it stands where it rests and only fades.
    let travel = shown ? (reduceMotion ? 1 : progress) : 0
    let bottomTravel = shown ? (reduceMotion ? 1 : bottomProgress) : 0
    let (rect, top, bottom) = placed.frame(progress: travel, bottom: bottomTravel, drag: 0)
    let target = placed.target
    // A finger's drag moves the glass and its content together: for a single-
    // detent sheet, pulling down translates the sheet; for a two-detent photo
    // sheet, dragging moves its top edge between compact and expanded while
    // keeping its bottom edge and foot anchored.
    let pull = shown && !reduceMotion ? drag : 0
    let (stretchedRect, downward) = ComposerMorphGeometry.stretched(
      rect: rect, pull: pull, stretchesUpward: stretchesUpward, translatesDownward: translatesDownward
    )
    let (stretchedTarget, _) = ComposerMorphGeometry.stretched(
      rect: target, pull: pull, stretchesUpward: stretchesUpward, translatesDownward: translatesDownward
    )
    // Armed, it leaves its source as it is. It cross-fades with the
    // source's glass over the first and last tenth, where the two are the
    // same shape in the same place, as the source's content fades out
    // (`handsGlassOver`).
    let fade = ComposerMorphGeometry.glassFade(
      progress: progress,
      shown: shown,
      armed: armed,
      continuousGlass: continuousGlass,
      dismissesDown: dismissesDown,
      reduceMotion: reduceMotion
    )
    #if DEBUG
    // Only frames it's drawn in: closed, it lays out on a stale source.
    let _ = shown
      ? trace(
        stretchedRect.offsetBy(dx: 0, dy: downward),
        stretchedTarget: stretchedTarget,
        sourceRect: placed.source,
        top: top,
        bottom: bottom,
        travel: travel,
        pull: pull,
        fade: fade
      )
      : traceClosed()
    #endif
    let shape = UnevenRoundedRectangle(
      topLeadingRadius: top, bottomLeadingRadius: bottom, bottomTrailingRadius: bottom, topTrailingRadius: top, style: .continuous
    )
    let contentY = min(stretchedTarget.minY, stretchedRect.minY)
    ZStack(alignment: .topLeading) {
      if shown {
        ZStack(alignment: .topLeading) {
        // Opacity doesn't fade system glass: folding into the +, it left a
        // disc on the + until the spring settled (Kit: “it still has that
        // liquid glass”). Removing it with materialize dematerializes it on
        // the fold's spring while the content fades. Its container holds only
        // the glass: a container draws its glass over its other views, which
        // blurred the whole grid under it (Kit: “why is that all blurry”).
        GlassEffectContainer(spacing: 0) {
          if !dismissesDown || progress > ComposerMorphTunables.photoGlassOut.value {
            shape
              .fill(.clear)
              .frame(width: stretchedRect.width, height: stretchedRect.height)
              .glassEffect(.regular, in: shape)
              .glassEffectTransition(.materialize)
          }
        }
        let contentFade = dismissesDown ? fade : MorphReveal.glassFade(progress, reduceMotion: reduceMotion)
        content
          .frame(width: stretchedTarget.width, height: stretchedTarget.height)
          .modifier(MorphReveal(
            reveal: reveal, fade: contentFade,
            blur: dismissesDown ? 0 : (isOpening ? ComposerMorphTunables.contentBlur.value : ComposerMorphTunables.exitBlur.value),
            lead: outgoing != nil && outgoingShown ? ComposerMorphTunables.photoContentLead.value : 1,
            traceName: traceName
          ))
          .scaleEffect(
            x: dismissesDown ? stretchedRect.width / max(stretchedTarget.width, 1) : 1,
            y: dismissesDown ? stretchedRect.height / max(stretchedTarget.height, 1) : 1,
            anchor: .topLeading
          )
          // The glass's shape, where it is now, in the content's own frame.
          .mask(alignment: .topLeading) {
            shape
              .frame(width: stretchedRect.width, height: stretchedRect.height)
              .offset(x: dismissesDown ? 0 : stretchedRect.minX - stretchedTarget.minX, y: dismissesDown ? 0 : stretchedRect.minY - contentY)
          }
          .offset(x: dismissesDown ? 0 : stretchedTarget.minX - stretchedRect.minX,
                  y: dismissesDown ? 0 : contentY - stretchedRect.minY)
          .allowsHitTesting(progress > 0.5)
          .accessibilityHidden(!isOpening)
        if let outgoing {
          let source = placed.source
          let clamped = min(max(travel, 0), 1)
          // It rides the glass's top-leading corner (or bottom edge when
          // folding into the composer), growing a little with it.
          let growth = outgoingAlignedToBottom ? 1 : (1 + ComposerMorphTunables.outgoingGrowth.value * clamped)
          // As the real composer's glass and controls fade back in over the
          // last stretch of the fold (`handsGlassOver`), the stand-in row fades
          // out with them so semi-transparent glyphs never double up.
          let outgoingFade = outgoingAlignedToBottom && !isOpening && !reduceMotion
            ? Double(min(max((progress - 0.04) / 0.24, 0), 1))
            : fade
          outgoing
            .frame(
              width: outgoingAlignedToBottom ? stretchedRect.width : source.width,
              height: outgoingAlignedToBottom ? stretchedRect.height : source.height,
              alignment: outgoingAlignedToBottom ? .bottom : .topLeading
            )
            .scaleEffect(growth, anchor: .topLeading)
            .modifier(MorphDissolve(
              reveal: reveal, shown: outgoingShown && !reduceMotion, fade: outgoingFade,
              scales: outgoingAlignedToBottom, blur: ComposerMorphTunables.outgoingBlur.value, traceName: traceName
            ))
            .frame(width: stretchedRect.width, height: stretchedRect.height, alignment: .topLeading)
            .mask(alignment: .topLeading) {
              shape
                .frame(width: stretchedRect.width, height: stretchedRect.height)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        }
        .frame(width: stretchedRect.width, height: stretchedRect.height, alignment: .topLeading)
        .photoPillTrace("sheet")
        .opacity(fade)
        .offset(x: stretchedRect.minX, y: stretchedRect.minY + downward)
      }
    }
  }
}

/// Places the sheet's foot controls along the morphing glass's bottom edge
/// (`stretchedRect`) so they ride up with the folding sheet rather than
/// staying stranded at its resting target.
private struct MorphFootPlacement: ViewModifier, Animatable {
  var progress: CGFloat
  var drag: CGFloat
  var restY: CGFloat
  var bottomProgress: CGFloat
  let geometry: ComposerMorphGeometry
  let stretchesUpward: Bool
  var translatesDownward = false
  let reduceMotion: Bool
  var scalesToSource = false

  var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
    get { AnimatablePair(AnimatablePair(progress, drag), AnimatablePair(restY, bottomProgress)) }
    set { (progress, drag, restY, bottomProgress) = (newValue.first.first, newValue.first.second, newValue.second.first, newValue.second.second) }
  }

  func body(content: Content) -> some View {
    let placed = geometry.resting(at: restY, keepingBottom: stretchesUpward)
    let travel = reduceMotion ? 1 : progress
    let (rect, _, _) = placed.frame(progress: travel, bottom: reduceMotion ? 1 : bottomProgress, drag: 0)
    let pull = reduceMotion ? 0 : drag
    let (stretchedRect, downward) = ComposerMorphGeometry.stretched(
      rect: rect, pull: pull, stretchesUpward: stretchesUpward, translatesDownward: translatesDownward
    )
    content
      .frame(width: scalesToSource ? placed.target.width : stretchedRect.width, height: scalesToSource ? placed.target.height : stretchedRect.height, alignment: .bottom)
      .scaleEffect(
        x: scalesToSource ? stretchedRect.width / max(placed.target.width, 1) : 1,
        y: scalesToSource ? stretchedRect.height / max(placed.target.height, 1) : 1,
        anchor: .topLeading
      )
      .offset(x: stretchedRect.minX, y: stretchedRect.minY)
      .visualEffect { content, _ in content.offset(y: downward) }
  }
}

/// What the morph grows out of, leaving into a blur as the content arrives
/// and returning as it leaves: `1 − reveal`, on the content's own clock, so
/// the two always add up to a whole.
private struct MorphDissolve: ViewModifier, Animatable {
  var reveal: CGFloat
  let shown: Bool
  var fade: Double = 1
  var scales = false
  let blur: CGFloat
  let traceName: String?

  var animatableData: CGFloat {
    get { reveal }
    set { reveal = newValue }
  }

  func body(content: Content) -> some View {
    let clamped = min(max(reveal, 0), 1)
    let showing = shown ? 1 - Double(clamped) : 0
    let opacity = ComposerMorphGeometry.outgoingOpacity(reveal: reveal, shown: shown, fade: fade)
    #if DEBUG
    let _ = traceName.map { ComposerMorphTrace.recordOutgoing($0, opacity) }
    #endif
    let radius = showing < 0.02 || showing > 0.98 ? 0 : (1 - showing) * blur
    let scale = scales ? (0.96 + 0.04 * (1 - clamped)) : 1
    content
      .scaleEffect(scale, anchor: .bottom)
      .blur(radius: radius)
      .opacity(opacity)
  }
}

/// The content arriving out of a blur and leaving into one, on its own
/// clock (`ComposerMorph.content`); under Reduce Motion, `fade` (the glass's
/// own) instead.
private struct MorphReveal: ViewModifier, Animatable {
  var reveal: CGFloat
  let fade: Double?
  let blur: CGFloat
  /// The reveal by which it's whole (`photoContentLead`); 1 follows it.
  var lead: CGFloat = 1
  let traceName: String?

  var animatableData: CGFloat {
    get { reveal }
    set { reveal = newValue }
  }

  /// Under Reduce Motion the content shows with the glass's own progress
  /// rather than its own clock; nil otherwise.
  static func glassFade(_ progress: CGFloat, reduceMotion: Bool) -> Double? {
    guard reduceMotion else { return nil }
    return Double(min(max(progress, 0), 1))
  }

  func body(content: Content) -> some View {
    let showing = fade ?? Double(min(max(reveal / max(lead, 0.01), 0), 1))
    #if DEBUG
    let _ = traceName.map { ComposerMorphTrace.recordContent($0, showing) }
    #endif
    // No blur on content all but gone or all but whole: it costs a full pass
    // over the content each frame and shows nothing.
    let radius = fade != nil || showing < 0.02 || showing > 0.98 ? 0 : (1 - showing) * blur
    content
      .blur(radius: radius)
      .opacity(showing)
  }
}
