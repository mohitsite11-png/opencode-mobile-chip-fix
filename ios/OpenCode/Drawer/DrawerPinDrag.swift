import SwiftUI
import UIKit

/// Drives continuous 60–120 Hz spring motion across Pinned and Recents while a
/// session row is dragged to pin, unpin, or reorder.
///
/// Each visible section header and row cell tracks its visual `minY` in
/// `collectionView` coordinates through a `SpringSolver`. When the finger
/// releases, `commitDrop` mutates the store inside `UIView.performWithoutAnimation`
/// and immediately sets each cell's `transform.ty = spring.value - cell.untransformedMinY`
/// so no row or header jumps on zone entry, slot change, or drop commit.
@MainActor
@Observable
final class DrawerPinDrag: NSObject, UIDropInteractionDelegate {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  #if DEBUG
  nonisolated static let isTraced = ProcessInfo.processInfo.arguments.contains("-lab-pin-drag-trace")
    || ProcessInfo.processInfo.arguments.contains("-lab-lift-trace")
  #else
  nonisolated static let isTraced = false
  #endif

  enum HoverTarget: Equatable {
    case pinned(Int)
    case recent
  }

  enum ItemKey: Hashable {
    case pinnedHeader
    case recentsHeader
    case row(String)
  }

  var traceSummary = "frames=0 maxJump=0.00 maxSingleFrameDelta=0.00 maxCommitJump=0.00 maxZoneJump=0.00 maxDisplacement=0.00"

  @ObservationIgnored private var displayLink: MotionDisplayLink?
  @ObservationIgnored weak var activeCollectionView: UICollectionView?
  @ObservationIgnored private var collectionDropInteraction: UIDropInteraction?
  @ObservationIgnored var emptyZoneHostingController: UIHostingController<DrawerEmptyPinDropZone>?

  var isDisplayLinkRunning: Bool {
    displayLink?.isRunning == true
  }

  func prepareCollectionViewIfNeeded(near view: UIView?) {
    guard let collectionView = Self.collectionView(containing: view) else { return }
    activeCollectionView = collectionView
    if let existing = collectionDropInteraction, collectionView.interactions.contains(where: { $0 === existing }) {
      return
    }
    let drop = UIDropInteraction(delegate: self)
    collectionView.addInteraction(drop)
    collectionDropInteraction = drop
  }

  @ObservationIgnored var activeSessionID: String?
  @ObservationIgnored var startedInPinned = false
  @ObservationIgnored var pinnedIDs: [String] = []
  @ObservationIgnored var otherPinnedIDs: [String] = []
  @ObservationIgnored var recentIDs: [String] = []
  @ObservationIgnored var recentInsertionIndex = 0
  @ObservationIgnored var showsShortcuts = false
  @ObservationIgnored var reducedMotion = false

  @ObservationIgnored var hoverTarget: HoverTarget = .recent
  @ObservationIgnored var initialFingerY: CGFloat = 0
  @ObservationIgnored var lastFingerY: CGFloat = 0
  @ObservationIgnored var hasRevealedEmptyZone = false
  @ObservationIgnored var hasCommittedDrop = false
  @ObservationIgnored var isLandingPlatter = false
  @ObservationIgnored var isCancellingEmptyZone = false
  @ObservationIgnored private var hasNotifiedDropReleased = false

  @ObservationIgnored var cachedTopMinY: CGFloat = 0
  @ObservationIgnored var cachedFirstPinnedMinY: CGFloat = 0
  @ObservationIgnored var cachedFirstRecentMinY: CGFloat = 0
  @ObservationIgnored var cachedHeaderHeight: CGFloat = 56

  @ObservationIgnored var cellSprings: [ItemKey: SpringSolver] = [:]
  @ObservationIgnored var emptyZoneSpring = SpringSolver(.layout)
  @ObservationIgnored var hoverSpring = SpringSolver(.swap)

  @ObservationIgnored var onZoneCrossed: ((Bool) -> Void)?
  @ObservationIgnored var onSlotChanged: (() -> Void)?
  @ObservationIgnored var onDropReleased: ((String, Int?) -> Void)?
  @ObservationIgnored var onDrop: ((String, Int?) -> Void)?
  @ObservationIgnored var onSetLifted: ((String?) -> Void)?
  @ObservationIgnored private var landingFallback: DispatchWorkItem?

  // Trace metrics
  @ObservationIgnored var frameCount = 0
  @ObservationIgnored var maxSingleFrameDelta: CGFloat = 0
  @ObservationIgnored var maxStepChange: CGFloat = 0
  @ObservationIgnored var maxZoneJump: CGFloat = 0
  @ObservationIgnored var maxCommitJump: CGFloat = 0
  @ObservationIgnored var maxDisplacement: CGFloat = 0
  @ObservationIgnored var initialRowY: [String: CGFloat] = [:]
  @ObservationIgnored var lastRowY: [String: CGFloat] = [:]
  @ObservationIgnored var lastRowStep: [String: CGFloat] = [:]
  @ObservationIgnored var dragSession: (any UIDragSession)?
  @ObservationIgnored var followFrames: [DrawerDragFrame] = []
  @ObservationIgnored var followGrab: CGPoint?
  @ObservationIgnored var followRunning = DrawerDragAudit.Summary()
  @ObservationIgnored var followStart: CFTimeInterval = 0
  @ObservationIgnored var followMissingFrames = 0
  @ObservationIgnored var followLiftedHost = "none"
  /// Where the row was put as the drag began: the first frame may still show it there.
  @ObservationIgnored var followLiftCenter: CGPoint?
  @ObservationIgnored var followSummary = ""
  /// How the last drag ended, for the trace: `drop`, `cancel`, `landed`.
  @ObservationIgnored var followEnd = "none"
  @ObservationIgnored var autoScrolled: CGFloat = 0
  /// The lifted row this drag draws itself, above the drawer's chrome.
  @ObservationIgnored weak var liftedOverlayView: UIView?
  @ObservationIgnored var fingerMarker: UIView?
  /// The dragged row as the drawer draws it (`DrawerPinDrag+Lifted`).
  @ObservationIgnored var liftedRow: DrawerLiftedRow?
  /// A row's menu is open (`DrawerRowInteraction`): the list keeps what it
  /// shows until the menu has folded away, so no row moves under the menu's
  /// fading glass. A change made meanwhile (Pin, Unpin) applies then.
  @ObservationIgnored var holdsList = false
  /// The held row's bitmap, handed over by the row as its drag begins.
  @ObservationIgnored var liftImage: UIImage?
  @ObservationIgnored var liftRaised = true
  /// Where the finger first touched the held row, in the row's coordinates.
  @ObservationIgnored var liftTouch: CGPoint?
  /// The row's centre in its list cell, untransformed.
  @ObservationIgnored var liftedRowOffset: CGPoint = .zero
  /// The drag can leave the app to make a window (iPad).
  @ObservationIgnored var allowsDragOut = false
  @ObservationIgnored var showsSystemPreview = false
  @ObservationIgnored var systemPreview: (() -> UIDragPreview?)?
  /// Internal builds: each hold's trail, for the Troubleshooting export.
  let diagnostics = DrawerDragDiagnostics()

  var rowStride: CGFloat {
    DrawerMetrics.rowHeight + DrawerTunables.rowGap.value
  }

  /// Rows, headers and the empty zone make room on `Motion.layout`
  /// (`Motion.reduced` under Reduce Motion).
  func makeSpring(value: CGFloat, target: CGFloat) -> SpringSolver {
    SpringSolver(.layout, value: value, target: target, reduceMotion: reducedMotion, positionEpsilon: 0.08, velocityEpsilon: 0.5)
  }

  /// The Pinned header and the empty zone's glyph light up on hover, a
  /// state changing in place (`Motion.swap`).
  func makeHoverSpring(value: CGFloat) -> SpringSolver {
    SpringSolver(.swap, value: value, target: value, reduceMotion: reducedMotion)
  }

  func beginDrag(
    sessionID: String,
    isPinnedSection: Bool,
    pinnedIDs: [String],
    recentIDs: [String],
    unpinnedRecentsIndex: Int,
    showsShortcuts: Bool,
    reducedMotion: Bool,
    dragSession: any UIDragSession,
    sourceView: UIView?,
    onZoneCrossed: @escaping (Bool) -> Void,
    onSlotChanged: @escaping () -> Void,
    onDropReleased: @escaping (String, Int?) -> Void = { _, _ in },
    onDrop: @escaping (String, Int?) -> Void,
    onSetLifted: @escaping (String?) -> Void
  ) {
    resetAllCellsAndCleanup()
    guard let collectionView = Self.collectionView(containing: sourceView) else { return }
    prepareCollectionViewIfNeeded(near: collectionView)

    activeSessionID = sessionID
    startedInPinned = isPinnedSection
    self.pinnedIDs = pinnedIDs
    otherPinnedIDs = pinnedIDs.filter { $0 != sessionID }
    self.recentIDs = recentIDs
    recentInsertionIndex = min(max(unpinnedRecentsIndex, 0), recentIDs.count)
    self.showsShortcuts = showsShortcuts
    self.reducedMotion = reducedMotion
    self.onZoneCrossed = onZoneCrossed
    self.onSlotChanged = onSlotChanged
    self.onDropReleased = onDropReleased
    self.onDrop = onDrop
    self.onSetLifted = onSetLifted
    onSetLifted(sessionID)

    let initialPinIdx = pinnedIDs.firstIndex(of: sessionID) ?? 0
    hoverTarget = isPinnedSection ? .pinned(initialPinIdx) : .recent
    hasRevealedEmptyZone = false
    hasCommittedDrop = false
    isLandingPlatter = false
    isCancellingEmptyZone = false
    hasNotifiedDropReleased = false

    let loc = dragSession.location(in: collectionView)
    initialFingerY = loc.y
    lastFingerY = loc.y

    captureInitialGeometry(in: collectionView)
    emptyZoneSpring = makeSpring(value: 0, target: 0)
    hoverSpring = makeHoverSpring(value: isPinnedSection ? 1 : 0)

    self.dragSession = dragSession
    resetTrace(in: collectionView)
    followMissingFrames = 0
    followLiftedHost = "none"
    followSummary = ""
    followEnd = "none"
    autoScrolled = 0
    beginLiftedRow(sourceView: sourceView, session: dragSession, in: collectionView)
    beginFollowTrace(sourceView: sourceView, session: dragSession)
    let link = MotionDisplayLink(surface: "drawer-pin-drag") { [weak self] tick in
      guard let self else { return .stop }
      return self.step(tick: tick)
    }
    displayLink = link
    link.start()
  }

  func updateDrag(session: any UIDragSession, near view: UIView?) {
    guard let collectionView = activeCollectionView ?? Self.collectionView(containing: view),
          activeSessionID != nil, !hasCommittedDrop else { return }
    updateDrag(location: session.location(in: collectionView), in: collectionView)
  }

  func updateDrag(dropSession: any UIDropSession, near view: UIView?) {
    guard let collectionView = activeCollectionView ?? Self.collectionView(containing: view),
          activeSessionID != nil, !hasCommittedDrop else { return }
    updateDrag(location: dropSession.location(in: collectionView), in: collectionView)
  }

  func updateDrag(location: CGPoint, in collectionView: UICollectionView) {
    guard !isLandingPlatter, !hasCommittedDrop else { return }
    lastFingerY = location.y
    positionLiftedCellUnderFinger(in: collectionView)
    evaluateHover(at: location.y, in: collectionView)
    retargetSprings(in: collectionView)
  }

  private func positionLiftedCellUnderFinger(in collectionView: UICollectionView) {
    guard !hasCommittedDrop, !isLandingPlatter,
          let draggedID = activeSessionID,
          let cell = visibleCell(for: .row(draggedID), in: collectionView) else { return }
    let baseMinY = Self.untransformedMinY(of: cell)
    let targetMinY = lastFingerY - cell.bounds.height / 2
    let ty = targetMinY - baseMinY
    cell.transform = CGAffineTransform(translationX: 0, y: ty)
    collectionView.bringSubviewToFront(cell)
  }

  /// Where the lifted platter should land in window coordinates on drop.
  func landingTarget(near view: UIView?) -> UIDragPreviewTarget? {
    guard let collectionView = activeCollectionView ?? Self.collectionView(containing: view),
          let window = collectionView.window,
          let draggedID = activeSessionID else { return nil }
    let stride = rowStride
    let slotMinY: CGFloat
    switch hoverTarget {
    case let .pinned(k):
      if pinnedIDs.isEmpty {
        slotMinY = cachedTopMinY + cachedHeaderHeight
      } else {
        slotMinY = cachedFirstPinnedMinY + CGFloat(k) * stride
      }
    case .recent:
      if !startedInPinned {
        if let cell = visibleCell(for: .row(draggedID), in: collectionView) {
          slotMinY = Self.untransformedMinY(of: cell)
        } else {
          let r = recentIDs.firstIndex(of: draggedID) ?? recentInsertionIndex
          slotMinY = recentSlotMinY(at: r, shiftBeforeR: 0, in: collectionView)
        }
      } else {
        let shiftBeforeR: CGFloat = otherPinnedIDs.isEmpty ? -(cachedHeaderHeight + stride) : -stride
        slotMinY = recentSlotMinY(at: recentInsertionIndex, shiftBeforeR: shiftBeforeR, in: collectionView)
      }
    }
    return previewTarget(slotMinY: slotMinY, in: collectionView, window: window)
  }

  /// Where a cancelled drag's platter returns: its original resting slot.
  func cancelTarget(near view: UIView?) -> UIDragPreviewTarget? {
    guard let collectionView = activeCollectionView ?? Self.collectionView(containing: view),
          let window = collectionView.window,
          let draggedID = activeSessionID else { return nil }
    let stride = rowStride
    let slotMinY: CGFloat
    if let cell = visibleCell(for: .row(draggedID), in: collectionView) {
      slotMinY = Self.untransformedMinY(of: cell)
    } else if startedInPinned, let p = pinnedIDs.firstIndex(of: draggedID) {
      slotMinY = cachedFirstPinnedMinY + CGFloat(p) * stride
    } else {
      let r = recentIDs.firstIndex(of: draggedID) ?? recentInsertionIndex
      slotMinY = recentSlotMinY(at: r, shiftBeforeR: 0, in: collectionView)
    }
    return previewTarget(slotMinY: slotMinY, in: collectionView, window: window)
  }

  private func previewTarget(slotMinY: CGFloat, in collectionView: UICollectionView, window: UIWindow) -> UIDragPreviewTarget {
    let centerInCollection = CGPoint(x: collectionView.bounds.midX, y: slotMinY + rowStride / 2)
    return UIDragPreviewTarget(
      container: window,
      center: collectionView.convert(centerInCollection, to: window)
    )
  }

  /// Cancels an active or landing drag without mutating pins or playing a
  /// commit haptic, springing shifted rows and any open empty-pin zone back to rest.
  func cancelDrag(near view: UIView? = nil, deferLiftedClear: Bool = false) {
    landingFallback?.cancel()
    landingFallback = nil

    let hadActiveDrag = activeSessionID != nil || isDisplayLinkRunning || !cellSprings.isEmpty
    guard hadActiveDrag else { return }

    let draggedID = activeSessionID
    let clearLifted = onSetLifted
    diagnostics.record("cancel list")
    followEnd += "+cancel"
    updateTraceSummary()

    onDrop = nil
    onDropReleased = nil
    onZoneCrossed = nil
    onSlotChanged = nil
    hasNotifiedDropReleased = true
    activeSessionID = nil
    hasCommittedDrop = true
    isLandingPlatter = false
    hasRevealedEmptyZone = false

    let collectionView = activeCollectionView ?? Self.collectionView(containing: view)
    guard let collectionView, collectionView.window != nil else {
      clearLifted?(nil)
      DrawerRowInteraction.Coordinator.releaseAllHeld()
      resetAllCellsAndCleanup()
      return
    }

    if let draggedID, let draggedCell = visibleCell(for: .row(draggedID), in: collectionView) {
      draggedCell.transform = .identity
      draggedCell.contentView.alpha = 1
      let restY = Self.untransformedMinY(of: draggedCell)
      cellSprings[.row(draggedID)] = makeSpring(value: restY, target: restY)
    }

    isCancellingEmptyZone = emptyZoneSpring.value > 0.5
    emptyZoneSpring.retarget(to: 0)
    hoverSpring.retarget(to: startedInPinned ? 1 : 0)
    retargetSprings(in: collectionView)

    if deferLiftedClear, drawsLiftedRow {
      landLiftedRow(in: collectionView, fallback: nil) { [weak self, weak collectionView] in
        self?.finishLanding()
        if let draggedID { DrawerRowInteraction.Coordinator.land(draggedID, near: collectionView) }
      }
    } else {
      removeLiftedRow()
    }

    if !deferLiftedClear {
      onSetLifted = nil
      clearLifted?(nil)
      DrawerRowInteraction.Coordinator.releaseAllHeld()
    } else {
      scheduleLandingFallback()
    }

    if !deferLiftedClear, allSpringsSettled(in: collectionView) {
      resetAllCellsAndCleanup()
    }
  }

  private var targetPinnedIndex: Int? {
    switch hoverTarget {
    case let .pinned(k): k
    case .recent: nil
    }
  }

  private func willMutateStore(draggedID: String) -> Bool {
    switch hoverTarget {
    case let .pinned(k): !startedInPinned || pinnedIDs.firstIndex(of: draggedID) != k
    case .recent: startedInPinned
    }
  }

  private func notifyDropReleasedIfNeeded(draggedID: String) {
    guard !hasNotifiedDropReleased else { return }
    hasNotifiedDropReleased = true
    onDropReleased?(draggedID, targetPinnedIndex)
  }

  /// Freezes the hover target when the finger lifts, plays the commit `.snap`
  /// haptic if the drop changes pins, and prepares the drop zone if the drag
  /// returned to Recents in the empty-pins case. The store mutation runs in
  /// `completeDrop` once the platter finishes landing so no cell is removed
  /// while UIKit is animating the preview.
  func beginLanding(near view: UIView?) {
    guard !hasCommittedDrop, let draggedID = activeSessionID else { return }
    followEnd += "+drop"
    updateTraceSummary()
    isLandingPlatter = true
    notifyDropReleasedIfNeeded(draggedID: draggedID)
    if let collectionView = activeCollectionView ?? Self.collectionView(containing: view),
       !willMutateStore(draggedID: draggedID),
       pinnedIDs.isEmpty,
       emptyZoneSpring.value > 0.5 {
      isCancellingEmptyZone = true
      emptyZoneSpring.retarget(to: 0)
      hoverSpring.retarget(to: 0)
      retargetSprings(in: collectionView)
    }
    if let collectionView = activeCollectionView ?? Self.collectionView(containing: view), drawsLiftedRow {
      retargetSprings(in: collectionView)
      landLiftedRow(in: collectionView, fallback: landingTarget(near: collectionView)?.center) { [weak self, weak collectionView] in
        self?.completeDrop(near: collectionView)
      }
    }
    scheduleLandingFallback()
  }

  /// Commits the pin/unpin/reorder state change once the platter lands while
  /// transferring each cell's visual position into its new layout frame so no
  /// row jumps by even a fraction of a point.
  func completeDrop(near view: UIView?) {
    landingFallback?.cancel()
    landingFallback = nil

    guard !hasCommittedDrop, let draggedID = activeSessionID else {
      finishLanding()
      return
    }
    hasCommittedDrop = true
    isLandingPlatter = false
    followEnd += "+commit"
    updateTraceSummary()

    guard let collectionView = activeCollectionView ?? Self.collectionView(containing: view) else {
      resetAllCellsAndCleanup()
      return
    }

    let targetPinnedIndex = targetPinnedIndex
    notifyDropReleasedIfNeeded(draggedID: draggedID)
    // The list's row starts where the lifted row is, so the hand-over
    // never moves it.
    let handoffMinY = liftedHandoffMinY(in: collectionView)

    var preCommitY: [String: CGFloat] = [:]
    if Self.isTraced {
      for (key, cell) in visibleKeyedCells(in: collectionView) {
        if case let .row(id) = key, id != draggedID {
          preCommitY[id] = cell.frame.minY
        }
      }
    }

    guard willMutateStore(draggedID: draggedID) else {
      if let handoffMinY, cellSprings[.row(draggedID)] != nil {
        cellSprings[.row(draggedID)]!.value = handoffMinY
        cellSprings[.row(draggedID)]!.velocity = 0
      }
      syncCellsWithoutStepping(in: collectionView)
      onSetLifted?(nil)
      DrawerRowInteraction.Coordinator.releaseAllHeld()
      removeLiftedRow()
      land(draggedID, in: collectionView)
      retargetSprings(in: collectionView)
      if allSpringsSettled(in: collectionView) {
        resetAllCellsAndCleanup()
      }
      updateTraceSummary()
      return
    }

    let wasEmptyPins = pinnedIDs.isEmpty && targetPinnedIndex != nil
    let openZoneDelta = wasEmptyPins ? (emptyZoneSpring.value - (cachedHeaderHeight + rowStride)) : 0

    UIView.performWithoutAnimation {
      onDrop?(draggedID, targetPinnedIndex)
      onSetLifted?(nil)
      DrawerRowInteraction.Coordinator.releaseAllHeld()
      collectionView.setNeedsLayout()
      collectionView.layoutIfNeeded()
      collectionView.window?.layoutIfNeeded()

      if wasEmptyPins {
        emptyZoneHostingController?.view.isHidden = true
        emptyZoneHostingController?.view.removeFromSuperview()
        if let pinnedHdr = visibleCell(for: .pinnedHeader, in: collectionView) {
          let restY = Self.untransformedMinY(of: pinnedHdr)
          let startY = restY + openZoneDelta * (cachedHeaderHeight / max(cachedHeaderHeight + rowStride, 1))
          cellSprings[.pinnedHeader] = makeSpring(value: startY, target: restY)
        }
      }
      if let droppedCell = visibleCell(for: .row(draggedID), in: collectionView) {
        let restY = Self.untransformedMinY(of: droppedCell)
        cellSprings[.row(draggedID)] = makeSpring(value: handoffMinY ?? restY, target: restY)
      }

      syncCellsWithoutStepping(in: collectionView)
      removeLiftedRow()
    }
    land(draggedID, in: collectionView)

    if Self.isTraced {
      for (key, cell) in visibleKeyedCells(in: collectionView) {
        if case let .row(id) = key, id != draggedID, let before = preCommitY[id] {
          let delta = abs(cell.frame.minY - before)
          maxCommitJump = max(maxCommitJump, delta)
        }
      }
      updateTraceSummary()
    }

    if allSpringsSettled(in: collectionView) {
      resetAllCellsAndCleanup()
    }
  }

  private func land(_ id: String, in collectionView: UICollectionView) {
    DrawerRowInteraction.Coordinator.land(id, near: collectionView)
  }

  func finishLanding() {
    landingFallback?.cancel()
    landingFallback = nil
    isLandingPlatter = false
    onSetLifted?(nil)
    onSetLifted = nil
    removeLiftedRow()
    DrawerRowInteraction.Coordinator.releaseAllHeld()
    if let collectionView = activeCollectionView, allSpringsSettled(in: collectionView) {
      resetAllCellsAndCleanup()
    } else if activeCollectionView == nil {
      resetAllCellsAndCleanup()
    }
  }

  private func scheduleLandingFallback() {
    landingFallback?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.diagnostics.record("landing fallback")
      if self.activeSessionID != nil && !self.hasCommittedDrop {
        self.completeDrop(near: nil)
      } else {
        self.finishLanding()
      }
    }
    landingFallback = work
    let scale = max(0.1, AnimationTimeScale.shared.scale)
    // The drawer's own lifted row lands on its spring; this only catches a
    // landing that never finishes.
    let wait = drawsLiftedRow ? 1.5 : 0.55
    // motion-allow: sleep-visual-timer -- a safety net for a landing that never reports; the landing itself runs on its spring
    DispatchQueue.main.asyncAfter(deadline: .now() + (wait / scale), execute: work)
  }

  func resetAllCellsAndCleanup() {
    landingFallback?.cancel()
    landingFallback = nil
    fingerMarker?.removeFromSuperview()
    fingerMarker = nil
    removeLiftedRow()
    displayLink?.stop()
    displayLink = nil
    if let collectionView = activeCollectionView {
      for cell in collectionView.visibleCells {
        if !cell.transform.isIdentity { cell.transform = .identity }
        if cell.contentView.alpha != 1 { cell.contentView.alpha = 1 }
      }
    }
    emptyZoneHostingController?.view.isHidden = true
    emptyZoneHostingController?.view.removeFromSuperview()
    cellSprings.removeAll()
    if activeSessionID != nil || onSetLifted != nil {
      onSetLifted?(nil)
      DrawerRowInteraction.Coordinator.releaseAllHeld()
    }
    activeSessionID = nil
    onDrop = nil
    onDropReleased = nil
    onZoneCrossed = nil
    onSlotChanged = nil
    onSetLifted = nil
    hasCommittedDrop = false
    isLandingPlatter = false
    isCancellingEmptyZone = false
    hasNotifiedDropReleased = false
  }

  // MARK: - UIDropInteractionDelegate (Collection-Wide Drop Catcher)

  func dropInteraction(_ interaction: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
    activeSessionID != nil && session.localDragSession != nil
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: any UIDropSession) -> UIDropProposal {
    if let collectionView = activeCollectionView ?? Self.collectionView(containing: interaction.view), !hasCommittedDrop {
      let loc = session.location(in: collectionView)
      if loc.x < -24 || loc.x > collectionView.bounds.width + 24 {
        return UIDropProposal(operation: .cancel)
      }
      updateDrag(location: loc, in: collectionView)
    }
    return UIDropProposal(operation: .move)
  }

  func dropInteraction(_ interaction: UIDropInteraction, performDrop session: any UIDropSession) {
    if let collectionView = activeCollectionView ?? Self.collectionView(containing: interaction.view), !hasCommittedDrop {
      updateDrag(location: session.location(in: collectionView), in: collectionView)
    }
  }

  func dropInteraction(
    _ interaction: UIDropInteraction,
    previewForDropping item: UIDragItem,
    withDefault defaultPreview: UITargetedDragPreview
  ) -> UITargetedDragPreview? {
    guard let target = landingTarget(near: activeCollectionView ?? interaction.view) else { return defaultPreview }
    return defaultPreview.retargetedPreview(with: target)
  }

  func dropInteraction(
    _ interaction: UIDropInteraction,
    item: UIDragItem,
    willAnimateDropWith animator: any UIDragAnimating
  ) {
    let pin = item.localObject as? DrawerRowInteraction.Coordinator.DraggedPin
    pin?.landing = true
    diagnostics.record("drop list")
    let view = activeCollectionView ?? interaction.view
    beginLanding(near: view)
    let landsItself = drawsLiftedRow
    animator.addAnimations(DrawerRowInteraction.Coordinator.settleAllHeld)
    animator.addCompletion { [weak self] _ in
      guard !landsItself else { return }
      self?.completeDrop(near: view)
      if let pin { DrawerRowInteraction.Coordinator.land(pin.id, near: view) }
    }
  }

  // MARK: - Geometry & Hover Evaluation

  static func collectionView(containing view: UIView?) -> UICollectionView? {
    var current = view
    while let node = current {
      if let cv = node as? UICollectionView { return cv }
      current = node.superview
    }
    return nil
  }
}
