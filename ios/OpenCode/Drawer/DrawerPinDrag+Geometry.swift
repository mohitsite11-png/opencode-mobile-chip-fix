import SwiftUI
import UIKit
extension DrawerPinDrag {

  static func untransformedMinY(of cell: UICollectionViewCell) -> CGFloat {
    cell.center.y - cell.bounds.height / 2
  }

  private static func untransformedMaxY(of cell: UICollectionViewCell) -> CGFloat {
    cell.center.y + cell.bounds.height / 2
  }

  private static func itemKey(for cell: UICollectionViewCell) -> ItemKey? {
    func scan(_ view: UIView) -> ItemKey? {
      if let marker = view as? DrawerSectionHeaderTag.MarkerView {
        return marker.kind == .pinned ? .pinnedHeader : .recentsHeader
      }
      if let row = view as? DrawerRowInteraction.DrawerRowView, !row.sessionID.isEmpty {
        return .row(row.sessionID)
      }
      for sub in view.subviews {
        if let found = scan(sub) { return found }
      }
      return nil
    }
    return scan(cell.contentView)
  }

  func visibleKeyedCells(in collectionView: UICollectionView) -> [(ItemKey, UICollectionViewCell)] {
    var result: [(ItemKey, UICollectionViewCell)] = []
    for cell in collectionView.visibleCells where cell.window != nil {
      if let key = Self.itemKey(for: cell) {
        result.append((key, cell))
      }
    }
    return result
  }

  func visibleCell(for key: ItemKey, in collectionView: UICollectionView) -> UICollectionViewCell? {
    for cell in collectionView.visibleCells where cell.window != nil {
      if Self.itemKey(for: cell) == key { return cell }
    }
    return nil
  }

  func captureInitialGeometry(in collectionView: UICollectionView) {
    let keyed = visibleKeyedCells(in: collectionView)
    let stride = rowStride

    if let pinnedHdr = keyed.first(where: { $0.0 == .pinnedHeader })?.1 {
      cachedHeaderHeight = pinnedHdr.bounds.height
    } else if let recentsHdr = keyed.first(where: { $0.0 == .recentsHeader })?.1 {
      cachedHeaderHeight = recentsHdr.bounds.height
    } else {
      cachedHeaderHeight = DrawerTunables.sectionBreak.value == .header
        ? (DrawerTunables.sectionAbove.value + DrawerTunables.sectionHeight.value + DrawerTunables.sectionBelow.value)
        : max(DrawerTunables.sectionGap.value, 1)
    }

    var visiblePinnedAnchor: (index: Int, minY: CGFloat)?
    var visibleRecentAnchor: (index: Int, minY: CGFloat)?
    for (key, cell) in keyed {
      guard case let .row(id) = key else { continue }
      let minY = Self.untransformedMinY(of: cell)
      if visiblePinnedAnchor == nil, let p = pinnedIDs.firstIndex(of: id) {
        visiblePinnedAnchor = (p, minY)
      }
      if visibleRecentAnchor == nil, let r = recentIDs.firstIndex(of: id) {
        visibleRecentAnchor = (r, minY)
      }
    }

    if pinnedIDs.isEmpty {
      let hasRecentsHeader = DrawerTunables.sectionBreak.value == .header
        || showsShortcuts
        || keyed.contains(where: { $0.0 == .recentsHeader })

      let firstRecentMinY: CGFloat
      if let anchor = visibleRecentAnchor {
        firstRecentMinY = anchor.minY - CGFloat(anchor.index) * stride
      } else if let recentsHdr = keyed.first(where: { $0.0 == .recentsHeader })?.1 {
        firstRecentMinY = Self.untransformedMaxY(of: recentsHdr)
      } else {
        firstRecentMinY = 0
      }
      cachedFirstRecentMinY = firstRecentMinY

      if let recentsHdr = keyed.first(where: { $0.0 == .recentsHeader })?.1 {
        cachedTopMinY = Self.untransformedMinY(of: recentsHdr)
      } else if hasRecentsHeader {
        cachedTopMinY = firstRecentMinY - cachedHeaderHeight
      } else {
        cachedTopMinY = firstRecentMinY
      }
      cachedFirstPinnedMinY = cachedTopMinY + cachedHeaderHeight
    } else {
      let firstPinnedMinY: CGFloat
      if let anchor = visiblePinnedAnchor {
        firstPinnedMinY = anchor.minY - CGFloat(anchor.index) * stride
      } else if let pinnedHdr = keyed.first(where: { $0.0 == .pinnedHeader })?.1 {
        firstPinnedMinY = Self.untransformedMaxY(of: pinnedHdr)
      } else if let recentsHdr = keyed.first(where: { $0.0 == .recentsHeader })?.1 {
        firstPinnedMinY = Self.untransformedMinY(of: recentsHdr) - CGFloat(pinnedIDs.count) * stride
      } else if let anchor = visibleRecentAnchor {
        let firstRecentMinY = anchor.minY - CGFloat(anchor.index) * stride
        firstPinnedMinY = firstRecentMinY - cachedHeaderHeight - CGFloat(pinnedIDs.count) * stride
      } else {
        firstPinnedMinY = cachedHeaderHeight
      }
      cachedFirstPinnedMinY = firstPinnedMinY

      if let pinnedHdr = keyed.first(where: { $0.0 == .pinnedHeader })?.1 {
        cachedTopMinY = Self.untransformedMinY(of: pinnedHdr)
      } else {
        cachedTopMinY = firstPinnedMinY - cachedHeaderHeight
      }

      if let anchor = visibleRecentAnchor {
        cachedFirstRecentMinY = anchor.minY - CGFloat(anchor.index) * stride
      } else if let recentsHdr = keyed.first(where: { $0.0 == .recentsHeader })?.1 {
        cachedFirstRecentMinY = Self.untransformedMaxY(of: recentsHdr)
      } else {
        cachedFirstRecentMinY = firstPinnedMinY + CGFloat(pinnedIDs.count) * stride + cachedHeaderHeight
      }
    }

    cellSprings.removeAll()
    for (key, cell) in keyed {
      let minY = Self.untransformedMinY(of: cell)
      cellSprings[key] = makeSpring(value: minY, target: minY)
    }
  }

  private func isTopOfListVisible(in collectionView: UICollectionView) -> Bool {
    let visibleTopY = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
    return cachedTopMinY >= visibleTopY - 8
  }

  func evaluateHover(at fingerY: CGFloat, in collectionView: UICollectionView) {
    let stride = rowStride
    let H_sec = cachedHeaderHeight

    if pinnedIDs.isEmpty && !startedInPinned {
      guard isTopOfListVisible(in: collectionView) else {
        hasRevealedEmptyZone = false
        if hoverTarget != .recent {
          hoverTarget = .recent
          onZoneCrossed?(false)
        }
        return
      }
      let topMinY = cachedTopMinY
      let fullZoneHeight = H_sec + stride

      if fingerY < initialFingerY - 6 || fingerY < topMinY + H_sec * 0.85 {
        hasRevealedEmptyZone = true
      } else if fingerY > initialFingerY + 18 && hoverTarget == .recent {
        hasRevealedEmptyZone = false
      }

      let enterY = min(topMinY + fullZoneHeight + 8, initialFingerY - 14)
      let exitY = max(enterY + 18, topMinY + fullZoneHeight + 24)
      switch hoverTarget {
      case .recent:
        if hasRevealedEmptyZone && fingerY <= enterY {
          hoverTarget = .pinned(0)
          onZoneCrossed?(true)
        }
      case .pinned:
        if fingerY > exitY {
          hoverTarget = .recent
          onZoneCrossed?(false)
        }
      }
      return
    }

    let firstPinY = cachedFirstPinnedMinY
    let maxK = otherPinnedIDs.count
    let initialPinnedBottomY = firstPinY + CGFloat(pinnedIDs.count) * stride
    let visibleTopY = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
    let isPinnedBandReachable = initialPinnedBottomY + H_sec * 0.45 >= visibleTopY

    switch hoverTarget {
    case .recent:
      let enterY = startedInPinned
        ? max(firstPinY + stride * 0.6, initialPinnedBottomY - stride * 0.15)
        : initialPinnedBottomY + H_sec * 0.45
      if isPinnedBandReachable && fingerY <= enterY {
        let k = Self.slotIndex(for: fingerY, firstPinY: firstPinY, stride: stride, maxK: maxK, currentK: nil)
        hoverTarget = .pinned(k)
        onZoneCrossed?(true)
      }
    case let .pinned(currentK):
      let exitY = startedInPinned
        ? initialPinnedBottomY + H_sec * 0.60
        : initialPinnedBottomY + stride + H_sec * 0.45
      if (!startedInPinned && !isPinnedBandReachable) || fingerY > exitY {
        hoverTarget = .recent
        onZoneCrossed?(false)
      } else {
        let k = Self.slotIndex(for: fingerY, firstPinY: firstPinY, stride: stride, maxK: maxK, currentK: currentK)
        if k != currentK {
          hoverTarget = .pinned(k)
          onSlotChanged?()
        }
      }
    }
  }

  /// The pinned slot under the finger, held at `currentK` within a few
  /// points of its edges. A non-finite position (a cell or drag location
  /// mid-teardown) keeps the current slot instead of trapping in `Int(_:)`.
  static func slotIndex(
    for fingerY: CGFloat,
    firstPinY: CGFloat,
    stride: CGFloat,
    maxK: Int,
    currentK: Int?
  ) -> Int {
    guard maxK > 0, stride > 1 else { return 0 }
    let slot = floor((fingerY - firstPinY) / stride)
    guard slot.isFinite else { return currentK ?? 0 }
    let raw = Int(max(min(slot, CGFloat(maxK)), -1))
    let candidate = min(max(raw, 0), maxK)
    guard let currentK, candidate != currentK else { return candidate }
    let hysteresis: CGFloat = 5
    if candidate < currentK {
      let boundary = firstPinY + CGFloat(currentK) * stride
      if fingerY > boundary - hysteresis { return currentK }
    } else {
      let boundary = firstPinY + CGFloat(currentK + 1) * stride
      if fingerY < boundary + hysteresis { return currentK }
    }
    return candidate
  }

  // MARK: - Target Shifts & Spring Stepping

  private func targetEmptyZoneOpenHeight() -> CGFloat {
    guard pinnedIDs.isEmpty, !startedInPinned, !isCancellingEmptyZone, hasRevealedEmptyZone else { return 0 }
    if let collectionView = activeCollectionView, !isTopOfListVisible(in: collectionView) {
      return 0
    }
    return cachedHeaderHeight + rowStride
  }

  private func targetShift(for key: ItemKey, in collectionView: UICollectionView) -> CGFloat {
    guard let draggedID = activeSessionID else { return 0 }
    let stride = rowStride
    let H_sec = cachedHeaderHeight

    // Scenario B: Empty pins, dragging a recent row
    if pinnedIDs.isEmpty && !startedInPinned {
      let zoneTarget = targetEmptyZoneOpenHeight()
      switch key {
      case .pinnedHeader:
        return 0
      case .recentsHeader:
        return zoneTarget
      case let .row(id):
        if id == draggedID {
          if hoverTarget != .recent, let cell = visibleCell(for: key, in: collectionView) {
            return (cachedTopMinY + H_sec) - Self.untransformedMinY(of: cell)
          }
          return 0
        }
        guard let j = recentIDs.firstIndex(of: id) else { return zoneTarget }
        if hoverTarget != .recent {
          return j < recentInsertionIndex ? (H_sec + stride) : H_sec
        } else {
          return zoneTarget
        }
      }
    }

    // Scenario A: Existing pins, dragging a recent row
    if !startedInPinned {
      guard case let .pinned(k) = hoverTarget else { return 0 }
      switch key {
      case .pinnedHeader:
        return 0
      case .recentsHeader:
        return stride
      case let .row(id):
        if id == draggedID {
          if let cell = visibleCell(for: key, in: collectionView) {
            return (cachedFirstPinnedMinY + CGFloat(k) * stride) - Self.untransformedMinY(of: cell)
          }
          return 0
        }
        if let pinIdx = otherPinnedIDs.firstIndex(of: id) {
          return pinIdx >= k ? stride : 0
        }
        if let recIdx = recentIDs.firstIndex(of: id) {
          return recIdx < recentInsertionIndex ? stride : 0
        }
        return 0
      }
    }

    // Scenarios C & D: Started in Pinned
    let p = pinnedIDs.firstIndex(of: draggedID) ?? 0
    switch hoverTarget {
    case let .pinned(k):
      switch key {
      case .pinnedHeader, .recentsHeader:
        return 0
      case let .row(id):
        if id == draggedID {
          return CGFloat(k - p) * stride
        }
        guard let origIdx = pinnedIDs.firstIndex(of: id) else { return 0 }
        let otherIdx = origIdx < p ? origIdx : origIdx - 1
        let newIdx = otherIdx < k ? otherIdx : otherIdx + 1
        return CGFloat(newIdx - origIdx) * stride
      }

    case .recent:
      if !otherPinnedIDs.isEmpty {
        // Scenario C: >= 1 other pin remains
        switch key {
        case .pinnedHeader:
          return 0
        case .recentsHeader:
          return -stride
        case let .row(id):
          if id == draggedID {
            if let cell = visibleCell(for: key, in: collectionView) {
              let destY = recentSlotMinY(at: recentInsertionIndex, shiftBeforeR: -stride, in: collectionView)
              return destY - Self.untransformedMinY(of: cell)
            }
            return 0
          }
          if let origPinIdx = pinnedIDs.firstIndex(of: id) {
            return origPinIdx > p ? -stride : 0
          }
          if let recIdx = recentIDs.firstIndex(of: id) {
            return recIdx < recentInsertionIndex ? -stride : 0
          }
          return 0
        }
      } else {
        // Scenario D: Dragging the only pinned row into Recents
        let shiftBeforeR = -(H_sec + stride)
        switch key {
        case .pinnedHeader:
          return -H_sec * 0.25
        case .recentsHeader:
          return shiftBeforeR
        case let .row(id):
          if id == draggedID {
            if let cell = visibleCell(for: key, in: collectionView) {
              let destY = recentSlotMinY(at: recentInsertionIndex, shiftBeforeR: shiftBeforeR, in: collectionView)
              return destY - Self.untransformedMinY(of: cell)
            }
            return 0
          }
          if let recIdx = recentIDs.firstIndex(of: id) {
            return recIdx < recentInsertionIndex ? shiftBeforeR : -H_sec
          }
          return 0
        }
      }
    }
  }

  func recentSlotMinY(at r: Int, shiftBeforeR: CGFloat, in collectionView: UICollectionView) -> CGFloat {
    let stride = rowStride
    if r < recentIDs.count, let cell = visibleCell(for: .row(recentIDs[r]), in: collectionView) {
      return Self.untransformedMinY(of: cell) + shiftBeforeR
    }
    if r > 0, r - 1 < recentIDs.count, let prevCell = visibleCell(for: .row(recentIDs[r - 1]), in: collectionView) {
      return Self.untransformedMinY(of: prevCell) + shiftBeforeR + stride
    }
    for (key, cell) in visibleKeyedCells(in: collectionView) {
      if case let .row(id) = key, let j = recentIDs.firstIndex(of: id) {
        return Self.untransformedMinY(of: cell) + shiftBeforeR + CGFloat(r - j) * stride
      }
    }
    if let recentsHdr = visibleCell(for: .recentsHeader, in: collectionView) {
      return Self.untransformedMaxY(of: recentsHdr) + shiftBeforeR + CGFloat(r) * stride
    }
    return cachedFirstRecentMinY + shiftBeforeR + CGFloat(r) * stride
  }

  func retargetSprings(in collectionView: UICollectionView) {
    if !hasCommittedDrop {
      emptyZoneSpring.retarget(to: targetEmptyZoneOpenHeight())
      hoverSpring.retarget(to: hoverTarget != .recent ? 1 : 0)
    } else if isCancellingEmptyZone {
      emptyZoneSpring.retarget(to: 0)
      hoverSpring.retarget(to: 0)
    }
    for (key, cell) in visibleKeyedCells(in: collectionView) {
      let baseMinY = Self.untransformedMinY(of: cell)
      let targetY = hasCommittedDrop ? baseMinY : baseMinY + targetShift(for: key, in: collectionView)
      if cellSprings[key] != nil {
        cellSprings[key]!.retarget(to: targetY)
      } else {
        cellSprings[key] = makeSpring(value: baseMinY, target: targetY)
      }
    }
  }

  func syncCellsWithoutStepping(in collectionView: UICollectionView) {
    retargetSprings(in: collectionView)
    let activeKeys = Set(visibleKeyedCells(in: collectionView).map(\.0))
    for cell in collectionView.visibleCells where cell.window != nil {
      guard let key = Self.itemKey(for: cell), activeKeys.contains(key), let spring = cellSprings[key] else {
        if !cell.transform.isIdentity { cell.transform = .identity }
        if cell.contentView.alpha != 1 { cell.contentView.alpha = 1 }
        continue
      }
      let ty = spring.value - Self.untransformedMinY(of: cell)
      cell.transform = abs(ty) > 0.02 ? CGAffineTransform(translationX: 0, y: ty) : .identity
      if cell.contentView.alpha != 1 { cell.contentView.alpha = 1 }
    }
  }

  func step(tick: MotionDisplayLink.Tick) -> MotionDisplayLink.Action {
    guard let collectionView = activeCollectionView, collectionView.window != nil else {
      resetAllCellsAndCleanup()
      return .stop
    }
    if stepLiftedRow(dt: tick.dt, in: collectionView), !isDisplayLinkRunning {
      return .stop
    }
    retargetSprings(in: collectionView)

    var preStepValues: [String: CGFloat] = [:]
    if Self.isTraced {
      for (key, spring) in cellSprings {
        if case let .row(id) = key, id != activeSessionID {
          preStepValues[id] = spring.value
        }
      }
    }

    _ = emptyZoneSpring.step(dt: tick.dt)
    _ = hoverSpring.step(dt: tick.dt)

    let keyedCells = visibleKeyedCells(in: collectionView)
    let keyedSet = Set(keyedCells.map { ObjectIdentifier($0.1) })
    for cell in collectionView.visibleCells where !keyedSet.contains(ObjectIdentifier(cell)) {
      if !cell.transform.isIdentity { cell.transform = .identity }
      if cell.contentView.alpha != 1 { cell.contentView.alpha = 1 }
    }

    for (key, cell) in keyedCells {
      let baseMinY = Self.untransformedMinY(of: cell)
      if cellSprings[key] == nil {
        cellSprings[key] = makeSpring(value: baseMinY, target: baseMinY)
      }
      // The lifted row's hidden cell follows the finger while dragging so its
      // UIDropInteraction is always the hit-tested drop target across gaps,
      // headers, and the empty-pins drop zone.
      if case let .row(id) = key, id == activeSessionID, !hasCommittedDrop {
        let targetY = isLandingPlatter ? cellSprings[key]!.target : (lastFingerY - cell.bounds.height / 2)
        cellSprings[key]!.value = targetY
        cellSprings[key]!.velocity = 0
        collectionView.bringSubviewToFront(cell)
      } else {
        _ = cellSprings[key]!.step(dt: tick.dt)
      }
      let ty = cellSprings[key]!.value - baseMinY
      cell.transform = abs(ty) > 0.02 ? CGAffineTransform(translationX: 0, y: ty) : .identity
      if key == .pinnedHeader, startedInPinned, otherPinnedIDs.isEmpty, !hasCommittedDrop {
        cell.contentView.alpha = CGFloat(min(max(hoverSpring.value, 0), 1))
      } else if cell.contentView.alpha != 1 {
        cell.contentView.alpha = 1
      }
    }

    updateEmptyZoneView(in: collectionView)
    recordFollowFrame(in: collectionView)
    updateFingerMarker(in: collectionView.window)
    recordTraceFrame(in: collectionView, dt: tick.dt, preStepValues: preStepValues)

    if hasCommittedDrop, !isLandingPlatter, !drawsLiftedRow, allSpringsSettled(in: collectionView) {
      resetAllCellsAndCleanup()
      return .stop
    }
    return .continue
  }

  func allSpringsSettled(in collectionView: UICollectionView) -> Bool {
    if !emptyZoneSpring.isSettled { return false }
    for (key, _) in visibleKeyedCells(in: collectionView) {
      if let spring = cellSprings[key], !spring.isSettled { return false }
    }
    return true
  }

  private func updateEmptyZoneView(in collectionView: UICollectionView) {
    let shouldShow = pinnedIDs.isEmpty && !startedInPinned
      && (!hasCommittedDrop || isCancellingEmptyZone)
      && (emptyZoneSpring.value > 0.5 || emptyZoneSpring.target > 0.5)

    guard shouldShow else {
      emptyZoneHostingController?.view.isHidden = true
      return
    }

    let fullHeight = max(cachedHeaderHeight + rowStride, 1)
    let rootView = DrawerEmptyPinDropZone(
      openProgress: min(max(emptyZoneSpring.value / fullHeight, 0), 1),
      hoverProgress: min(max(hoverSpring.value, 0), 1),
      headerHeight: cachedHeaderHeight,
      reducedMotion: reducedMotion
    )

    let host: UIHostingController<DrawerEmptyPinDropZone>
    if let existing = emptyZoneHostingController {
      existing.rootView = rootView
      host = existing
    } else {
      let created = UIHostingController(rootView: rootView)
      created.view.backgroundColor = .clear
      created.view.clipsToBounds = true
      created.view.isUserInteractionEnabled = false
      emptyZoneHostingController = created
      host = created
    }

    if host.view.superview !== collectionView {
      collectionView.addSubview(host.view)
    }
    host.view.isHidden = false
    host.view.frame = CGRect(
      x: 0,
      y: cachedTopMinY,
      width: collectionView.bounds.width,
      height: max(emptyZoneSpring.value, 1)
    )
  }

  // MARK: - Per-Frame Motion Trace

  func resetTrace(in collectionView: UICollectionView) {
    guard Self.isTraced else { return }
    frameCount = 0
    maxSingleFrameDelta = 0
    maxStepChange = 0
    maxZoneJump = 0
    maxCommitJump = 0
    maxDisplacement = 0
    initialRowY.removeAll()
    lastRowY.removeAll()
    lastRowStep.removeAll()
    for (key, cell) in visibleKeyedCells(in: collectionView) {
      if case let .row(id) = key, id != activeSessionID {
        let y = cell.frame.minY
        initialRowY[id] = y
        lastRowY[id] = y
        lastRowStep[id] = 0
      }
    }
    updateTraceSummary()
  }

  private func recordTraceFrame(
    in collectionView: UICollectionView,
    dt: CGFloat,
    preStepValues: [String: CGFloat]
  ) {
    guard Self.isTraced else { return }
    frameCount += 1
    let n = max(dt * 60, 0.25)
    for (key, cell) in visibleKeyedCells(in: collectionView) {
      guard case let .row(id) = key, id != activeSessionID else { continue }
      let y = cell.frame.minY
      if let initial = initialRowY[id] {
        maxDisplacement = max(maxDisplacement, abs(y - initial))
      } else {
        initialRowY[id] = y
      }
      let springValue = cellSprings[key]?.value ?? y
      let renderMismatch = abs(y - springValue)
      if let prevY = lastRowY[id] {
        let rawDelta = abs(y - prevY)
        maxSingleFrameDelta = max(maxSingleFrameDelta, rawDelta)
        let preStep = preStepValues[id] ?? prevY
        let stateDiscontinuity = max(abs(preStep - prevY), renderMismatch)
        maxZoneJump = max(maxZoneJump, stateDiscontinuity)
        let step = (y - prevY) / n
        if let prevStep = lastRowStep[id] {
          maxStepChange = max(maxStepChange, abs(step - prevStep))
        }
        lastRowStep[id] = step
      } else {
        maxZoneJump = max(maxZoneJump, renderMismatch)
      }
      lastRowY[id] = y
    }
    updateTraceSummary()
  }

  func updateTraceSummary() {
    guard Self.isTraced else { return }
    let discontinuityMax = max(maxCommitJump, maxZoneJump)
    let hoverDesc: String = switch hoverTarget {
    case let .pinned(k): "pinned(\(k))"
    case .recent: "recent"
    }
    updateFollowSummary()
    traceSummary = String(
      format: "frames=%d maxJump=%.2f maxSingleFrameDelta=%.2f maxCommitJump=%.2f maxZoneJump=%.2f maxStepChange=%.2f maxDisplacement=%.2f hover=%@ startedPinned=%d lastY=%.1f",
      frameCount,
      discontinuityMax,
      maxSingleFrameDelta,
      maxCommitJump,
      maxZoneJump,
      maxStepChange,
      maxDisplacement,
      hoverDesc,
      startedInPinned ? 1 : 0,
      lastFingerY
    ) + followSummary
  }
}
