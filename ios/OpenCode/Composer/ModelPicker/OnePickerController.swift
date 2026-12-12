import ComposableArchitecture
import CoreGraphics
import Foundation
import QuartzCore
import SwiftUI
import UIKit

// MARK: - One Picker Display-Link & Keyboard Controller (t785)

#if DEBUG
/// Counts what one open or close re-evaluates, so `OnePickerTests` can pin that
/// the 120 Hz morph redraws only its leaves, never `SessionView` or the catalog.
@MainActor
enum OnePickerPerfProbe {
  static var isEnabled = false
  /// The controller that last opened while enabled, so a test can step its
  /// morph frame by frame (a headless simulator's display link barely ticks).
  static weak var controller: OnePickerController?
  static var sessionBodyEvaluations = 0
  static var composerEvaluations = 0
  static var panelEvaluations = 0
  static var catalogBuilds = 0
  static var listUpdates = 0
  static var frames = 0
  /// What made the catalog build last (`OnePickerCatalogCache`).
  static var lastCatalogMiss = ""

  static func reset() {
    sessionBodyEvaluations = 0
    composerEvaluations = 0
    panelEvaluations = 0
    catalogBuilds = 0
    listUpdates = 0
    frames = 0
  }

  static func count(_ counter: inout Int) {
    if isEnabled { counter += 1 }
  }
}
#endif

/// The morph's per-frame pose, observed only by the leaves that draw it (the
/// glass, the panel's frame and the composer's fade), so 120 Hz steps never
/// invalidate `SessionView`, the composer or the catalog.
@MainActor
@Observable
final class OnePickerMotion {
  nonisolated deinit {}

  fileprivate(set) var pose: OnePickerSimulation.FramePose

  init(pose: OnePickerSimulation.FramePose) {
    self.pose = pose
  }
}

@MainActor
@Observable
final class OnePickerController {
  nonisolated deinit {}

  private static let idlePose = OnePickerSimulation.FramePose(
    rect: .zero,
    targetRect: .zero,
    layoutSize: .zero,
    topRadius: 28,
    bottomRadius: 28,
    contentReveal: 0,
    searchBarReveal: 0,
    glassOpacity: 0,
    composerOpacity: 1,
    backdropStrength: 0
  )

  /// Stepped every frame, so unobserved: views read the coarse mirrors below
  /// (`isShown`, `isOpen`, `detent`, `isDragging`), set only when they change.
  @ObservationIgnored private(set) var simulation = OnePickerSimulation() {
    didSet { syncObservedPhase() }
  }
  /// Unobserved; leaves read it through `motion`.
  @ObservationIgnored private(set) var pose = OnePickerController.idlePose {
    didSet {
      if motion.pose != pose { motion.pose = pose }
    }
  }
  @ObservationIgnored let motion = OnePickerMotion(pose: OnePickerController.idlePose)

  private(set) var isShown = false
  private(set) var isOpen = false
  private(set) var detent: ModelListDetent = .medium
  private(set) var isDragging = false

  /// Recent model IDs captured when the picker opened so in-place level picks
  /// never reorder rows under the user's finger.
  private(set) var recentsAtOpen: [String] = []
  /// Sections frozen during fold-out so nothing shifts while closing.
  var frozenSections: [ModelPickerSection]?
  /// The list's catalog, kept across openings (`OnePickerCatalogPrewarm`).
  @ObservationIgnored let catalogCache = OnePickerCatalogCache()
  /// Incremented on each open from closed so the collection view starts at top.
  private(set) var openGeneration: Int = 0
  /// Incremented on every open and close so `-lab-glass-trace` refreshes both phases.
  private(set) var traceGeneration: Int = 0
  private(set) var thresholdHapticCount: Int = 0

  /// Chip & composer frames in `AttachmentMenuAnchors.space`.
  @ObservationIgnored var chipFrame: CGRect = .zero
  @ObservationIgnored var latestViewportInSpace = CGRect(x: 0, y: 0, width: 402, height: 874)
  @ObservationIgnored var openedFromComposer: CGRect = .zero
  @ObservationIgnored var restingBottomComposer: CGRect = .zero

  /// Whether the search bar inside One Picker holds keyboard focus.
  var searchFocused = false
  /// Whether the composer's message field had focus when One Picker opened.
  var restoresComposerFocus = false
  /// Set when closing transfers responder directly from Search back to the composer.
  @ObservationIgnored var handedKeyboardToComposer = false

  @ObservationIgnored var onDidSettleClosed: (() -> Void)?
  #if DEBUG
  @ObservationIgnored var transcriptVisualOffset: (() -> CGFloat?)?
  let integrityMonitor = OnePickerIntegrityMonitor()
  #endif

  @ObservationIgnored private var keyboardObserver: NSObjectProtocol?
  @ObservationIgnored private weak var keyboardCurveProbe: UIView?
  @ObservationIgnored weak var composerProbeView: UIView?
  @ObservationIgnored weak var keyboardGuideMarkerView: UIView?
  #if DEBUG
  @ObservationIgnored weak var glassHostView: UIView?
  @ObservationIgnored weak var glassProbeView: UIView?
  @ObservationIgnored weak var chipProbeView: UIView?
  #endif
  @ObservationIgnored private var awaitsKeyboardCloseSync = false
  @ObservationIgnored private(set) var ignoresDragUntilRelease = false
  @ObservationIgnored private var closeSyncWaitElapsed: CGFloat = 0
  @ObservationIgnored var windowFrameInSpace: CGRect = .zero
  @ObservationIgnored private var windowCoordinateSpace: UICoordinateSpace?
  @ObservationIgnored private var launchGeneration: Int = 0
  @ObservationIgnored private lazy var displayLink = MotionDisplayLink(surface: "onePicker.morph") { [weak self] tick in
    guard let self else { return .stop }
    return self.stepFrame(dt: tick.dt)
  }

  /// True whenever One Picker owns the single Liquid Glass surface on screen.
  var handsComposerGlass: Bool { isShown }

  private func syncObservedPhase() {
    if isShown != simulation.isShown { isShown = simulation.isShown }
    if isOpen != simulation.isOpen { isOpen = simulation.isOpen }
    if detent != simulation.detent { detent = simulation.detent }
    if isDragging != simulation.isDragging { isDragging = simulation.isDragging }
  }

  func noteWindowSpace(probeView: UIView?, window: UIWindow?, frameInGlobal: CGRect, frameInNamed: CGRect) {
    keyboardCurveProbe = probeView
    windowCoordinateSpace = window?.screen.coordinateSpace
    windowFrameInSpace = CGRect(
      x: frameInNamed.minX - frameInGlobal.minX,
      y: frameInNamed.minY - frameInGlobal.minY,
      width: frameInNamed.width,
      height: frameInNamed.height
    )
  }

  func dockedKeyboardTopInSpace() -> CGFloat? {
    let screenHeight = windowCoordinateSpace?.bounds.height ?? latestViewportInSpace.height
    guard let frame = DockedKeyboard.frameInScreen,
          frame.height > 120,
          frame.minY < screenHeight - 60 else { return nil }
    return frame.minY + windowFrameInSpace.minY
  }

  /// Real-time CoreAnimation presentation rect of `composerCapsule` in
  /// `AttachmentMenuAnchors.space`, tracking UIKit's keyboard animation with
  /// zero lag on both open and close (or `composerRectSource`'s, unhosted).
  func liveComposerPresentationRectInSpace() -> CGRect? {
    composerRectSource?() ?? presentationRectInSpace(of: composerProbeView, minWidth: 40, minHeight: 20)
  }
  @ObservationIgnored var composerRectSource: (() -> CGRect?)?

  func liveKeyboardGuideBottomInSpace() -> CGFloat? {
    guard let marker = keyboardGuideMarkerView, let window = marker.window else { return nil }
    let pres = marker.layer.presentation() ?? marker.layer
    let winPres = window.layer.presentation() ?? window.layer
    let inWin = pres.convert(pres.bounds, to: winPres)
    guard inWin.minY > 80 else { return nil }
    return inWin.minY + windowFrameInSpace.minY - simulation.metrics.keyboardGap
  }

  #if DEBUG
  func liveGlassPresentationRectInSpace() -> CGRect? {
    if let host = glassHostView, let window = host.window {
      let winPres = window.layer.presentation() ?? window.layer
      let maxH = window.bounds.height - 24
      var best: CGRect?
      var stack: [CALayer] = [host.layer]
      while let l = stack.popLast() {
        let p = l.presentation() ?? l
        guard !p.isHidden, p.opacity > 0.05 else { continue }
        let cls = String(describing: type(of: l))
        let inWin = p.convert(p.bounds, to: winPres)
        if inWin.width > 120, inWin.height >= 40, inWin.height <= maxH,
           (cls.contains("Glass") || cls.contains("Backdrop") || cls.contains("SDF") || abs(inWin.height - pose.rect.height) < 220) {
          if best == nil || cls.contains("Glass") || cls.contains("Backdrop") {
            best = inWin.offsetBy(dx: windowFrameInSpace.minX, dy: windowFrameInSpace.minY)
            if cls.contains("Glass") || cls.contains("Backdrop") { break }
          }
        }
        if let subs = l.sublayers { stack.append(contentsOf: subs) }
      }
      if let best { return best }
    }
    return presentationRectInSpace(of: glassProbeView, minWidth: 40, minHeight: 20)
  }

  /// The chip draws inside the composer's glass, whose layers don't convert
  /// to the window's presentation tree: placed from the composer's live rect
  /// by where it sits in the composer.
  func liveChipPresentationRectInSpace() -> CGRect? {
    guard let chip = chipProbeView, let composer = composerProbeView, chip.window != nil, chip.window === composer.window,
          let liveComposer = liveComposerPresentationRectInSpace()
    else { return presentationRectInSpace(of: chipProbeView, minWidth: 20, minHeight: 16) }
    let local = chip.convert(chip.bounds, to: composer)
    guard local.width > 20, local.height > 16 else { return nil }
    return local.offsetBy(dx: liveComposer.minX, dy: liveComposer.minY)
  }
  #endif

  private func presentationRectInSpace(of view: UIView?, minWidth: CGFloat, minHeight: CGFloat) -> CGRect? {
    guard let view, let window = view.window else { return nil }
    let pres = view.layer.presentation() ?? view.layer
    let winPres = window.layer.presentation() ?? window.layer
    let inWin = pres.convert(pres.bounds, to: winPres)
    guard inWin.width > minWidth, inWin.height > minHeight else { return nil }
    return inWin.offsetBy(dx: windowFrameInSpace.minX, dy: windowFrameInSpace.minY)
  }

  func open(
    sourceRect: CGRect,
    viewport: CGRect,
    ceiling: CGFloat,
    recentModelIDs: [String],
    hadKeyboard: Bool,
    restoresFocusTo keyboardComposer: CGRect? = nil,
    initialKeyboardTop: CGFloat? = nil,
    initialDetent: ModelListDetent,
    reduceMotion: Bool,
    onLaunch: @escaping @MainActor () -> Void,
    onOpened: @escaping @MainActor () -> Void
  ) {
    installKeyboardObserverIfNeeded()
    launchGeneration &+= 1
    let gen = launchGeneration
    let wasShown = simulation.isShown
    handedKeyboardToComposer = false
    awaitsKeyboardCloseSync = false
    // A reopen mid-close drops the last close's rows and recents; its return
    // composer follows the keyboard now unless a focus restore carries over.
    recentsAtOpen = recentModelIDs
    frozenSections = nil
    if !wasShown || hadKeyboard || keyboardComposer != nil || !restoresComposerFocus {
      openedFromComposer = keyboardComposer ?? sourceRect
    }
    if !wasShown {
      openGeneration &+= 1
      if !hadKeyboard && initialKeyboardTop == nil {
        restingBottomComposer = sourceRect
      } else if restingBottomComposer == .zero {
        restingBottomComposer = CGRect(
          x: sourceRect.minX,
          y: viewport.maxY - 12 - sourceRect.height,
          width: sourceRect.width,
          height: sourceRect.height
        )
      }
    }
    restoresComposerFocus = hadKeyboard || keyboardComposer != nil || (wasShown && restoresComposerFocus)

    let metrics = OnePickerSimulation.Metrics(
      viewport: viewport,
      sourceRect: sourceRect,
      sourceRadius: ComposerTunables.cornerRadius.value,
      ceiling: ceiling,
      compactHeight: OnePickerTunables.compactHeight.value,
      sideInset: OnePickerTunables.sideInset.value,
      bottomInset: OnePickerTunables.bottomInset.value,
      keyboardGap: OnePickerTunables.keyboardGap.value,
      topRadius: OnePickerTunables.topRadius.value,
      bottomRadius: OnePickerTunables.bottomRadius.value,
      keyboardTop: initialKeyboardTop
    )

    onLaunch()

    var still = Transaction()
    still.disablesAnimations = true
    withTransaction(still) {
      simulation.arm(metrics: metrics, initialDetent: initialDetent, reduceMotion: reduceMotion)
      pose = simulation.drawnFrame()
      traceGeneration &+= 1
    }
    #if DEBUG
    if OnePickerPerfProbe.isEnabled { OnePickerPerfProbe.controller = self }
    if ComposerMorphTrace.isEnabled {
      integrityMonitor.startWatching(controller: self)
    }
    integrityMonitor.recordExpectedPose(pose.rect)
    ComposerMorphTrace.begin("model-sheet", phase: "open")
    if let y = transcriptVisualOffset?() {
      ComposerMorphTrace.recordOutgoing("model-sheet", Double(y))
    }
    #endif

    launchSimulation()
    onOpened()
  }

  private func syncPoseWithoutAnimation() {
    var still = Transaction()
    still.disablesAnimations = true
    withTransaction(still) {
      pose = simulation.drawnFrame()
    }
    #if DEBUG
    integrityMonitor.recordExpectedPose(pose.rect)
    #endif
  }

  /// Lays a close's first pose out before the caller raises the keyboard. Left
  /// pending, the leaf's update lands in the keyboard's animated layout pass and
  /// the glass animates behind the pose. Never inside a UIKit animation, where it
  /// would also commit the keyboard's own pending layout unanimated.
  private func flushPoseLayout() {
    guard simulation.isShown, UIView.inheritedAnimationDuration == 0,
          let probe = composerProbeView else { return }
    var responder: UIResponder? = probe
    while let next = responder, !(next is UIViewController) { responder = next.next }
    guard let host = (responder as? UIViewController)?.view else { return }
    UIView.performWithoutAnimation { host.layoutIfNeeded() }
  }

  private func launchSimulation() {
    simulation.launchOpen(
      openDuration: Motion.panelOpen.curve().duration,
      openBounce: Motion.panelOpen.curve().bounce,
      widthDuration: OnePickerTiming.widthDuration,
      bottomDuration: Motion.keyboard.curve().duration,
      contentDuration: Motion.panelOpen.curve().duration,
      reduceFadeDuration: Motion.reducedDuration.value
    )
    syncPoseWithoutAnimation()
    #if DEBUG
    recordXRayAndTrace()
    #endif
    displayLink.start()
  }

  func close(
    to destinationRect: CGRect,
    preservingVelocity velocityY: CGFloat? = nil,
    keepsKeyboard: Bool = false,
    matchingKeyboardSpring: Bool = false,
    freezeSections: () -> [ModelPickerSection]
  ) {
    guard simulation.isShown else { return }
    launchGeneration &+= 1
    if frozenSections == nil {
      frozenSections = freezeSections()
    }
    searchFocused = false
    awaitsKeyboardCloseSync = matchingKeyboardSpring
    closeSyncWaitElapsed = 0
    traceGeneration &+= 1
    #if DEBUG
    ComposerMorphTrace.begin("model-sheet", phase: "close")
    #endif
    let closeDuration = matchingKeyboardSpring
      ? Motion.keyboard.curve().duration
      : Motion.panelClose.curve().duration
    let holdBottomForRisingKeys = matchingKeyboardSpring
      && !keepsKeyboard
      && destinationRect.maxY < pose.rect.maxY - 40
    simulation.startClose(
      to: destinationRect,
      preservingTopVelocity: velocityY,
      keepsKeyboard: keepsKeyboard,
      holdBottomUntilKeyboardSync: holdBottomForRisingKeys,
      closeDuration: closeDuration,
      contentOutDuration: Motion.panelClose.curve().duration,
      reduceFadeDuration: Motion.reducedDuration.value
    )
    syncPoseWithoutAnimation()
    if matchingKeyboardSpring { flushPoseLayout() }
    #if DEBUG
    recordXRayAndTrace()
    #endif
    if simulation.phase == .closed {
      finishClosed()
    } else {
      displayLink.start()
    }
  }

  func retargetCloseDestination(
    _ destinationRect: CGRect,
    keepsKeyboard: Bool = false,
    matchingKeyboardSpring: Bool = false
  ) {
    guard simulation.phase == .closing else { return }
    awaitsKeyboardCloseSync = matchingKeyboardSpring
    let closeDuration = matchingKeyboardSpring
      ? Motion.keyboard.curve().duration
      : Motion.panelClose.curve().duration
    simulation.retargetClose(
      to: destinationRect,
      keepsKeyboard: keepsKeyboard,
      closeDuration: closeDuration
    )
    syncPoseWithoutAnimation()
    if matchingKeyboardSpring { flushPoseLayout() }
    displayLink.start()
  }

  func reset() {
    launchGeneration &+= 1
    displayLink.stop()
    removeKeyboardObserver()
    searchFocused = false
    restoresComposerFocus = false
    handedKeyboardToComposer = false
    awaitsKeyboardCloseSync = false
    ignoresDragUntilRelease = false
    frozenSections = nil
    simulation.reset()
    syncPoseWithoutAnimation()
    #if DEBUG
    integrityMonitor.stopWatching()
    if MotionXRay.shared.isRecording {
      MotionXRay.shared.recordComposerState(
        handsGlassOverOpen: false,
        closeDelay: 0,
        composerRect: simulation.metrics.sourceRect,
        reservedAttachmentCount: 0,
        presentAttachmentCount: 0,
        foldsToComposer: false
      )
      MotionXRay.shared.recordMorphClosed("model-sheet")
    }
    #endif
  }

  func toggleDetent() {
    guard simulation.isOpen else { return }
    let next: ModelListDetent = simulation.detent == .large ? .medium : .large
    chooseDetent(next)
  }

  func chooseDetent(_ next: ModelListDetent) {
    guard simulation.isOpen, next != simulation.detent else { return }
    simulation.setDetent(
      next,
      duration: Motion.layout.curve().duration,
      bounce: Motion.layout.curve().bounce
    )
    pose = simulation.drawnFrame()
    displayLink.start()
  }

  /// Settles a live drag at its detent from outside its gesture (the app leaving
  /// the foreground). That gesture's later samples are ignored until it ends, so
  /// it can't resume from the mid-spring top plus its whole translation.
  func settleInteraction() {
    guard simulation.isDragging else { return }
    ignoresDragUntilRelease = true
    settleDragAtDetent()
  }

  /// Ends a drag whose gesture stopped without reporting its end (cancelled or
  /// failed), at its detent, so the display link comes to rest.
  func cancelDrag() {
    ignoresDragUntilRelease = false
    guard simulation.isDragging else { return }
    settleDragAtDetent()
  }

  private func settleDragAtDetent() {
    simulation.setDetent(
      simulation.detent,
      duration: Motion.release.curve().duration,
      bounce: Motion.release.curve().bounce
    )
    pose = simulation.drawnFrame()
    displayLink.start()
  }

  func beginDrag() {
    ignoresDragUntilRelease = false
    guard simulation.isOpen else { return }
    simulation.beginDrag()
    pose = simulation.drawnFrame()
  }

  func updateDrag(translationY dy: CGFloat) {
    guard simulation.isOpen, !ignoresDragUntilRelease else { return }
    if simulation.updateDrag(translationY: dy, dragCloses: OnePickerTunables.dragCloses.value) {
      thresholdHapticCount &+= 1
    }
    pose = simulation.drawnFrame()
  }

  func endDrag(
    translationY dy: CGFloat,
    velocityY vy: CGFloat,
    destinationRect: CGRect,
    keepsKeyboard: Bool = false,
    onDismissed: (_ velocityY: CGFloat) -> Void
  ) {
    if ignoresDragUntilRelease {
      ignoresDragUntilRelease = false
      return
    }
    guard simulation.isOpen else { return }
    let outcome = simulation.endDrag(
      translationY: dy,
      velocityY: vy,
      dragCloses: OnePickerTunables.dragCloses.value,
      throwCloses: OnePickerTunables.throwCloses.value,
      // Let go, it settles at a rest on the release spring, carrying the finger's speed.
      detentDuration: Motion.release.curve().duration,
      detentBounce: Motion.release.curve().bounce,
      closeDuration: Motion.panelClose.curve().duration,
      contentOutDuration: Motion.panelClose.curve().duration,
      destinationRect: destinationRect,
      keepsKeyboard: keepsKeyboard
    )
    pose = simulation.drawnFrame()
    if outcome == .dismiss {
      traceGeneration &+= 1
      #if DEBUG
      ComposerMorphTrace.begin("model-sheet", phase: "close")
      ComposerMorphTrace.record("model-sheet", rect: pose.rect)
      #endif
      onDismissed(vy)
    }
    displayLink.start()
  }

  func syncViewport(_ viewport: CGRect, ceiling: CGFloat, liveComposer: CGRect) {
    if !searchFocused, liveComposer.width > 0, liveComposer.maxY > viewport.maxY - 140 {
      restingBottomComposer = liveComposer
    }
    guard simulation.isShown else { return }
    var updated = simulation.metrics
    updated.viewport = viewport
    updated.ceiling = ceiling
    updated.compactHeight = OnePickerTunables.compactHeight.value
    updated.sideInset = OnePickerTunables.sideInset.value
    updated.bottomInset = OnePickerTunables.bottomInset.value
    updated.keyboardGap = OnePickerTunables.keyboardGap.value
    updated.topRadius = OnePickerTunables.topRadius.value
    updated.bottomRadius = OnePickerTunables.bottomRadius.value
    guard updated != simulation.metrics else { return }
    simulation.metrics = updated
    if simulation.isOpen, !simulation.isDragging {
      simulation.setDetent(
        simulation.detent,
        duration: Motion.layout.curve().duration,
        bounce: Motion.layout.curve().bounce
      )
      displayLink.start()
    }
  }

  // MARK: - Frame Step & Keyboard Tracking

  func stepFrame(dt: CGFloat) -> MotionDisplayLink.Action {
    let sheetActive = simulation.phase == .open || simulation.phase == .closing
    guard sheetActive else { return .stop }
    #if DEBUG
    OnePickerPerfProbe.count(&OnePickerPerfProbe.frames)
    #endif
    if simulation.phase == .closing, awaitsKeyboardCloseSync {
      closeSyncWaitElapsed += dt
      if closeSyncWaitElapsed >= 0.075 {
        awaitsKeyboardCloseSync = false
        closeSyncWaitElapsed = 0
        let fallbackDest = dockedKeyboardTopInSpace() != nil
          ? simulation.metrics.sourceRect
          : (restingBottomComposer.width > 0 ? restingBottomComposer : simulation.metrics.sourceRect)
        simulation.retargetClose(
          to: fallbackDest,
          keepsKeyboard: false,
          closeDuration: Motion.keyboard.curve().duration
        )
      }
    }
    if !searchFocused, let liveComp = liveComposerPresentationRectInSpace() {
      if simulation.phase == .open, simulation.metrics.keyboardTop == nil, liveComp.maxY > simulation.bottom.value {
        simulation.bottom.value = min(simulation.metrics.floorY, liveComp.maxY)
      } else if simulation.phase == .closing, simulation.metrics.keyboardTop == nil {
        simulation.pinClosingToComposer(liveComp, countsRest: !awaitsKeyboardCloseSync)
        if awaitsKeyboardCloseSync, liveComp.maxY < simulation.metrics.floorY - 8 {
          awaitsKeyboardCloseSync = false
          closeSyncWaitElapsed = 0
          simulation.bottom.target = simulation.metrics.sourceRect.maxY
        }
        if abs(liveComp.maxY - simulation.bottom.target) <= 1.0 {
          simulation.bottom.velocity = 0
        }
      }
    }
    let sheetSettled = simulation.step(dt: dt)
    if !searchFocused, let liveComp = liveComposerPresentationRectInSpace() {
      if simulation.phase == .open, simulation.metrics.keyboardTop == nil, liveComp.maxY > simulation.bottom.value {
        simulation.bottom.value = min(simulation.metrics.floorY, liveComp.maxY)
      } else if simulation.phase == .closing, simulation.metrics.keyboardTop == nil {
        simulation.bottom.value = liveComp.maxY
      }
    }
    var still = Transaction()
    still.disablesAnimations = true
    withTransaction(still) {
      pose = simulation.drawnFrame()
    }
    #if DEBUG
    integrityMonitor.recordExpectedPose(pose.rect)
    recordXRayAndTrace()
    if ComposerMorphTrace.isEnabled, simulation.isShown {
      integrityMonitor.sampleCurrentFrame(controller: self)
    }
    #endif
    if sheetSettled, simulation.phase == .closed {
      finishClosed()
    }
    return sheetSettled ? .stop : .continue
  }

  #if DEBUG
  private func recordXRayAndTrace() {
    if simulation.isShown {
      ComposerMorphTrace.record("model-sheet", rect: pose.rect)
      ComposerMorphTrace.recordContent("model-sheet", Double(pose.contentReveal))
      if let y = transcriptVisualOffset?() {
        ComposerMorphTrace.recordOutgoing("model-sheet", Double(y))
      }
      if MotionXRay.shared.isRecording {
        MotionXRay.shared.recordComposerState(
          handsGlassOverOpen: handsComposerGlass,
          closeDelay: 0,
          composerRect: simulation.metrics.sourceRect,
          reservedAttachmentCount: 0,
          presentAttachmentCount: 0,
          foldsToComposer: simulation.phase == .closing
        )
        let srcH = simulation.metrics.sourceRect.height
        let targetDelta = max(pose.targetRect.height - srcH, 1)
        let curDelta = max(pose.rect.height - srcH, 0)
        let progress = min(max(curDelta / targetDelta, 0), 1.2)
        MotionXRay.shared.recordMorphBody(
          name: "model-sheet",
          shown: true,
          progress: progress,
          bottomProgress: min(max(simulation.sideProgress.value, 0), 1.2),
          drag: 0,
          reveal: pose.contentReveal,
          fade: pose.glassOpacity,
          isOpening: simulation.phase == .open,
          continuousGlass: true,
          outgoingShown: pose.composerOpacity > 0.005,
          outgoingAlignedToBottom: true,
          outgoingFade: pose.composerOpacity,
          outgoingGrowth: 1,
          outgoingBlur: 0,
          contentBlur: 0,
          stretchedRect: pose.rect,
          stretchedTarget: pose.targetRect,
          sourceRect: simulation.metrics.sourceRect,
          contentClipHeight: pose.contentClipHeight,
          topRadius: pose.topRadius,
          bottomRadius: pose.bottomRadius
        )
      }
    } else if MotionXRay.shared.isRecording {
      MotionXRay.shared.recordComposerState(
        handsGlassOverOpen: false,
        closeDelay: 0,
        composerRect: simulation.metrics.sourceRect,
        reservedAttachmentCount: 0,
        presentAttachmentCount: 0,
        foldsToComposer: false
      )
      MotionXRay.shared.recordMorphClosed("model-sheet")
    }
  }
  #endif

  private func finishClosed() {
    awaitsKeyboardCloseSync = false
    handedKeyboardToComposer = false
    removeKeyboardObserver()
    frozenSections = nil
    #if DEBUG
    integrityMonitor.stopWatching()
    if MotionXRay.shared.isRecording {
      MotionXRay.shared.recordMorphClosed("model-sheet")
    }
    #endif
    onDidSettleClosed?()
  }

  private func installKeyboardObserverIfNeeded() {
    guard keyboardObserver == nil else { return }
    keyboardObserver = NotificationCenter.default.addObserver(
      forName: UIResponder.keyboardWillChangeFrameNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
      let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0
      let curveRaw = note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? Int ?? 7
      MainActor.assumeIsolated {
        self?.handleKeyboardFrameChange(endScreenFrame: end, duration: duration, curveRaw: curveRaw)
      }
    }
  }

  private func removeKeyboardObserver() {
    if let keyboardObserver {
      NotificationCenter.default.removeObserver(keyboardObserver)
      self.keyboardObserver = nil
    }
  }

  func dismissDockedKeyboardTracking(rideDuration: Double = Motion.keyboard.curve().duration) {
    searchFocused = false
    guard simulation.isOpen else { return }
    simulation.updateKeyboardTop(nil, rideDuration: rideDuration)
    pose = simulation.drawnFrame()
    displayLink.start()
  }

  private func resolveKeyboardSpring(duration: Double, curveRaw: Int) -> (omega: CGFloat, zeta: CGFloat) {
    if duration > 0, let probe = keyboardCurveProbe, probe.window != nil {
      let curve = KeyboardCurve(probe: probe, duration: duration, curve: curveRaw)
      probe.layer.removeAllAnimations()
      if let params = curve.springParameters {
        return params
      }
    }
    return Motion.keyboard.curve().springParameters
  }

  /// Runs inside UIKit's keyboard animation block: only retarget the springs and
  /// let the next display-link tick draw, so no pose update is laid out (and
  /// animated by UIKit) inside the keyboard's transaction.
  func handleKeyboardFrameChange(endScreenFrame: CGRect?, duration: Double, curveRaw: Int) {
    let params = resolveKeyboardSpring(duration: duration, curveRaw: curveRaw)
    if simulation.phase == .closing, awaitsKeyboardCloseSync {
      awaitsKeyboardCloseSync = false
      closeSyncWaitElapsed = 0
      simulation.retargetClose(
        to: simulation.metrics.sourceRect,
        keepsKeyboard: simulation.metrics.keyboardTop != nil,
        closeDuration: Motion.keyboard.curve().duration,
        omega: params.omega,
        zeta: params.zeta
      )
      displayLink.start()
      return
    }
    let screenHeight = (windowCoordinateSpace?.bounds.height ?? simulation.metrics.viewport.height)
    if simulation.phase == .closing, !searchFocused, simulation.metrics.keyboardTop == nil {
      retargetCloseForKeyboard(endScreenFrame: endScreenFrame, screenHeight: screenHeight, omega: params.omega, zeta: params.zeta)
      return
    }
    guard simulation.isOpen else { return }
    guard let end = endScreenFrame,
          end.height > 80,
          end.minY < screenHeight - 60,
          searchFocused else {
      simulation.updateKeyboardTop(
        nil,
        rideDuration: Motion.keyboard.curve().duration,
        omega: params.omega,
        zeta: params.zeta
      )
      displayLink.start()
      return
    }
    let topInSpace = end.minY + windowFrameInSpace.minY
    simulation.updateKeyboardTop(
      topInSpace,
      rideDuration: Motion.keyboard.curve().duration,
      omega: params.omega,
      zeta: params.zeta
    )
    displayLink.start()
  }

  /// The keyboard came or went mid-close (a second tap outside, focus back as a
  /// sheet leaves): the fold rides its curve onto where the composer is headed.
  private func retargetCloseForKeyboard(endScreenFrame: CGRect?, screenHeight: CGFloat, omega: CGFloat, zeta: CGFloat) {
    let src = simulation.metrics.sourceRect
    let destination: CGRect
    if let end = endScreenFrame, end.height > 80, end.minY < screenHeight - 60 {
      let keyboardUp = openedFromComposer
      if keyboardUp.width > 0, restingBottomComposer.width <= 0 || keyboardUp.maxY < restingBottomComposer.maxY - 40 {
        destination = keyboardUp
      } else {
        let maxY = end.minY + windowFrameInSpace.minY - simulation.metrics.keyboardGap
        destination = CGRect(x: src.minX, y: maxY - src.height, width: src.width, height: src.height)
      }
    } else {
      destination = restingBottomComposer.width > 0 ? restingBottomComposer : src
    }
    guard abs(destination.minY - src.minY) > 1 || abs(destination.maxY - src.maxY) > 1 else { return }
    simulation.retargetClose(
      to: destination,
      keepsKeyboard: false,
      closeDuration: Motion.keyboard.curve().duration,
      omega: omega,
      zeta: zeta
    )
    displayLink.start()
  }
}
