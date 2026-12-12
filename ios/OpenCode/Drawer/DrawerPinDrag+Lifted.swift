import UIKit

/// The dragged row the drawer draws itself (`DrawerLiftedRow`): it follows
/// the finger each frame above the drawer's header and footer, scrolls the
/// list at its edges, and springs into its slot, where the list's own row
/// takes over from wherever it is.
extension DrawerPinDrag {
  var drawsLiftedRow: Bool { liftedRow != nil }

  func beginLiftedRow(sourceView: UIView?, session: any UIDragSession, in collectionView: UICollectionView) {
    removeLiftedRow()
    defer {
      liftImage = nil
      liftTouch = nil
    }
    guard let id = activeSessionID, let image = liftImage, let sourceView, let window = collectionView.window,
          let cell = Self.cell(containing: sourceView)
    else {
      if Self.isTraced { followLiftedHost = "skip" }
      return
    }
    let center = sourceView.convert(CGPoint(x: sourceView.bounds.midX, y: sourceView.bounds.midY), to: cell)
    liftedRowOffset = CGPoint(x: center.x, y: center.y)
    let frame = sourceView.convert(sourceView.bounds, to: window)
    let finger = session.location(in: window)
    // Where the finger first touched the row; without it, where it is now.
    let touch = liftTouch.map { sourceView.convert($0, to: window) } ?? finger
    let lifted = DrawerLiftedRow(
      id: id,
      image: image,
      raised: liftRaised,
      frame: frame,
      finger: finger,
      grab: CGPoint(x: frame.midX - touch.x, y: frame.midY - touch.y),
      window: window,
      reducedMotion: reducedMotion
    )
    liftedRow = lifted
    liftedOverlayView = lifted.view
    showsSystemPreview = false
    // Over the header the system shrinks its platter to a thumbnail beside
    // the row; it draws nothing from here, drop and cancel included.
    for item in session.items { item.previewProvider = Self.invisiblePreview }
    let raised = liftRaised
    systemPreview = {
      let parameters = UIDragPreviewParameters()
      parameters.backgroundColor = .clear
      parameters.visiblePath = UIBezierPath(roundedRect: CGRect(origin: .zero, size: image.size), cornerRadius: DrawerMetrics.rowCornerRadius)
      return UIDragPreview(view: DrawerLiftView(image: image, raised: raised).sized(image.size), parameters: parameters)
    }
  }

  /// A drag preview that draws nothing: the system's platter stays out of
  /// sight while the drawer draws the row.
  static func invisiblePreview() -> UIDragPreview {
    let parameters = UIDragPreviewParameters()
    parameters.backgroundColor = .clear
    parameters.visiblePath = UIBezierPath(rect: CGRect(x: 0, y: 0, width: 1, height: 1))
    parameters.shadowPath = UIBezierPath()
    let view = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    view.backgroundColor = .clear
    return UIDragPreview(view: view, parameters: parameters)
  }

  /// The lift's counterpart of `invisiblePreview`, at the finger.
  static func invisibleLiftPreview(at point: CGPoint, in container: UIView) -> UITargetedDragPreview {
    let preview = invisiblePreview()
    let parameters = UIDragPreviewParameters()
    parameters.backgroundColor = .clear
    parameters.visiblePath = UIBezierPath(rect: CGRect(x: 0, y: 0, width: 1, height: 1))
    parameters.shadowPath = UIBezierPath()
    return UITargetedDragPreview(view: preview.view, parameters: parameters, target: UIDragPreviewTarget(container: container, center: point))
  }

  /// One display frame: the row on the finger (and the list scrolled at its
  /// edges), or landing. Returns `true` if it landed and ended the drag.
  func stepLiftedRow(dt: CGFloat, in collectionView: UICollectionView) -> Bool {
    guard let lifted = liftedRow, let window = collectionView.window else { return false }
    if !lifted.isLanding, let session = dragSession, activeSessionID != nil, !hasCommittedDrop, !isLandingPlatter {
      let finger = session.location(in: window)
      lifted.follow(finger, at: CACurrentMediaTime())
      updateDragOut(finger: finger, in: collectionView, window: window)
      if autoScroll(finger: finger, dt: dt, in: collectionView, window: window) {
        updateDrag(location: session.location(in: collectionView), in: collectionView)
      }
    }
    guard lifted.step(dt: dt, target: lifted.isLanding ? liftedLandingTarget(in: collectionView) : nil) else { return false }
    let landed = lifted.onLanded
    lifted.onLanded = nil
    landed?()
    return true
  }

  /// The finger let go: the row springs from its release into its slot,
  /// then `landed` runs.
  func landLiftedRow(in collectionView: UICollectionView, fallback: CGPoint?, landed: @escaping () -> Void) {
    guard let lifted = liftedRow else { return }
    lifted.view.alpha = 1
    lifted.onLanded = landed
    lifted.beginLanding(toward: liftedLandingTarget(in: collectionView) ?? fallback ?? lifted.view.center)
  }

  /// Where the lifted row's slot is, live, in window points: the list's
  /// copy of the row sits at its spring's target while the row lands.
  func liftedLandingTarget(in collectionView: UICollectionView) -> CGPoint? {
    guard let lifted = liftedRow, let window = collectionView.window,
          let cell = visibleCell(for: .row(lifted.id), in: collectionView) else { return nil }
    let minY = cellSprings[.row(lifted.id)]?.target ?? Self.untransformedMinY(of: cell)
    let point = CGPoint(x: cell.center.x - cell.bounds.width / 2 + liftedRowOffset.x, y: minY + liftedRowOffset.y)
    return collectionView.convert(point, to: window)
  }

  /// Where the list's row has to start for the hand-over to be seamless:
  /// the lifted row's place, in the list's coordinates.
  func liftedHandoffMinY(in collectionView: UICollectionView) -> CGFloat? {
    guard let lifted = liftedRow, let window = collectionView.window else { return nil }
    return window.convert(lifted.view.center, to: collectionView).y - liftedRowOffset.y
  }

  /// Let go over the drawer's header or footer, where no drop target takes
  /// it, the system cancels; still over the list's column, the row lands
  /// where the list shows its gap. Any other cancel (Escape, a release off
  /// the window) springs back to where the row came from.
  func dropsOnCancel(near view: UIView?) -> Bool {
    guard drawsLiftedRow, !showsSystemPreview, activeSessionID != nil, !hasCommittedDrop, !isLandingPlatter,
          let session = dragSession, let collectionView = activeCollectionView ?? Self.collectionView(containing: view),
          let window = collectionView.window
    else { return false }
    let list = collectionView.convert(collectionView.bounds, to: window)
    return Self.landsOnCancel(
      at: session.location(in: window),
      list: list,
      headerBottom: list.minY + max(collectionView.contentInset.top - DrawerTunables.topGap.value, 0),
      footerTop: list.maxY - max(collectionView.contentInset.bottom, 0),
      window: window.bounds
    )
  }

  /// Window points: over the header (above `headerBottom`) or the footer
  /// (below `footerTop`), within the list's column and the window.
  nonisolated static func landsOnCancel(at finger: CGPoint, list: CGRect, headerBottom: CGFloat, footerTop: CGFloat, window: CGRect) -> Bool {
    guard window.contains(finger), finger.x >= list.minX - 24, finger.x <= list.maxX + 24 else { return false }
    return finger.y < headerBottom || finger.y > footerTop
  }

  func removeLiftedRow() {
    liftedRow?.remove()
    liftedRow = nil
    liftedOverlayView = nil
    showsSystemPreview = false
    systemPreview = nil
  }

  /// Held within `pinEdgeBand` of the list's visible top or bottom, the list
  /// scrolls under the row, faster nearer the edge. Returns whether it moved.
  private func autoScroll(finger: CGPoint, dt: CGFloat, in collectionView: UICollectionView, window: UIWindow) -> Bool {
    let list = collectionView.convert(collectionView.bounds, to: window)
    let inset = collectionView.adjustedContentInset
    let top = list.minY + inset.top
    let bottom = list.maxY - inset.bottom
    let band = max(DrawerTunables.pinEdgeBand.value, 1)
    var depth: CGFloat = 0
    if finger.y < top + band {
      depth = -min((top + band - finger.y) / band, 1)
    } else if finger.y > bottom - band {
      depth = min((finger.y - (bottom - band)) / band, 1)
    }
    guard depth != 0 else { return false }
    let speed = DrawerTunables.pinEdgeSpeed.value * depth * abs(depth)
    let minOffset = -inset.top
    let maxOffset = max(minOffset, collectionView.contentSize.height + inset.bottom - collectionView.bounds.height)
    let current = collectionView.contentOffset.y
    let next = min(max(current + speed * dt, minOffset), maxOffset)
    guard abs(next - current) > 0.01 else { return false }
    autoScrolled += abs(next - current)
    collectionView.contentOffset.y = next
    return true
  }

  /// iPad, Multiple Windows: off the side of the list the row becomes the
  /// system's platter, which can leave the app to make a window.
  private func updateDragOut(finger: CGPoint, in collectionView: UICollectionView, window: UIWindow) {
    guard allowsDragOut, let lifted = liftedRow, let session = dragSession else { return }
    let list = collectionView.convert(collectionView.bounds, to: window)
    let outside = finger.x < list.minX - 24 || finger.x > list.maxX + 24
    guard outside != showsSystemPreview else { return }
    showsSystemPreview = outside
    lifted.view.alpha = outside ? 0 : 1
    let provider = outside ? systemPreview : Self.invisiblePreview
    for item in session.items { item.previewProvider = provider }
  }

  static func cell(containing view: UIView?) -> UICollectionViewCell? {
    var current = view
    while let node = current {
      if let cell = node as? UICollectionViewCell { return cell }
      current = node.superview
    }
    return nil
  }
}

private extension UIView {
  func sized(_ size: CGSize) -> Self {
    frame = CGRect(origin: .zero, size: size)
    return self
  }
}
