import UIKit

/// `-lab-pin-drag-trace`: each frame of a drag, where the finger is against
/// where the lifted row is drawn, whether anything clips it, and whether the
/// drawer's header or footer draws over it (`DrawerDragAudit`).
extension DrawerPinDrag {
  #if DEBUG
  /// `-lab-drag-finger`: a green dot at the finger's height, each frame,
  /// just past the list's trailing edge (a lifted row drawn above the app
  /// would hide it under the finger), so a recording shows the lifted row
  /// against the finger.
  nonisolated static let showsFinger = ProcessInfo.processInfo.arguments.contains("-lab-drag-finger")
  #else
  nonisolated static let showsFinger = false
  #endif

  func updateFingerMarker(in window: UIWindow?) {
    guard Self.showsFinger, let window, let session = dragSession, activeSessionID != nil, !hasCommittedDrop, !isLandingPlatter else {
      fingerMarker?.removeFromSuperview()
      fingerMarker = nil
      return
    }
    let marker = fingerMarker ?? {
      let dot = UIView(frame: CGRect(x: 0, y: 0, width: 12, height: 12))
      dot.backgroundColor = UIColor(red: 0, green: 1, blue: 0, alpha: 1)
      dot.layer.cornerRadius = 6
      dot.isUserInteractionEnabled = false
      return dot
    }()
    if marker.superview !== window { window.addSubview(marker) } else { window.bringSubviewToFront(marker) }
    fingerMarker = marker
    let list = activeCollectionView.map { $0.convert($0.bounds, to: window) } ?? window.bounds
    marker.center = CGPoint(x: list.maxX + 12, y: session.location(in: window).y)
  }

  func beginFollowTrace(sourceView: UIView?, session: any UIDragSession) {
    guard Self.isTraced else { return }
    followFrames.removeAll()
    followRunning = DrawerDragAudit.Summary()
    followStart = CACurrentMediaTime()
    followGrab = nil
    followLiftCenter = nil
    guard let sourceView, let window = sourceView.window else { return }
    let frame = sourceView.convert(sourceView.bounds, to: window)
    let finger = session.location(in: window)
    followGrab = liftedRow?.grab ?? CGPoint(x: frame.midX - finger.x, y: frame.midY - finger.y)
    followLiftCenter = liftedRow?.view.center ?? CGPoint(x: frame.midX, y: frame.midY)
  }

  func recordFollowFrame(in collectionView: UICollectionView) {
    guard Self.isTraced, let session = dragSession, let grab = followGrab,
          let window = collectionView.window, activeSessionID != nil, !hasCommittedDrop, !isLandingPlatter
    else { return }
    let finger = session.location(in: window)
    guard let (view, lifted) = liftedProbe(in: window) else {
      followMissingFrames += 1
      return
    }
    let frame = DrawerDragFrame(
      index: followFrames.count,
      time: Int((CACurrentMediaTime() - followStart) * 1000),
      finger: finger,
      expected: CGPoint(x: finger.x + grab.x, y: finger.y + grab.y),
      lifted: lifted,
      clipped: clippedHeight(of: view, frame: lifted, in: window),
      underChrome: isUnderChrome(view, frame: lifted, collectionView: collectionView, window: window)
    )
    // What's on screen is a frame behind what was set; before the first
    // frame, the row was where it lifted.
    let previous = followFrames.last ?? followLiftCenter.map {
      DrawerDragFrame(index: -1, time: 0, finger: finger, expected: $0, lifted: .zero, clipped: 0, underChrome: false)
    }
    DrawerDragAudit.accumulate(&followRunning, frame, previous: previous)
    followFrames.append(frame)
    followLiftedHost = Self.hostDescription(view, collectionView: collectionView)
  }

  /// The lifted row as drawn: this drag's overlay, or the system's drag
  /// platter (any scene window), by presentation frame in `window`.
  private func liftedProbe(in window: UIWindow) -> (UIView, CGRect)? {
    if let overlay = liftedOverlayView, overlay.window != nil {
      return (overlay, Self.presentationFrame(of: overlay, in: window))
    }
    let rowSize = CGSize(width: max(window.bounds.width * 0.5, 1), height: DrawerMetrics.rowHeight)
    var best: (UIView, CGRect)?
    func walk(_ view: UIView) {
      guard !view.isHidden, view.alpha > 0.01 else { return }
      let name = NSStringFromClass(type(of: view))
      if name.contains("Platter") || name.contains("DragPreview") {
        let frame = Self.presentationFrame(of: view, in: window)
        if frame.height > rowSize.height * 0.6, frame.height < rowSize.height * 2.2, frame.width > rowSize.width * 0.5 {
          best = (view, frame)
        }
      }
      view.subviews.forEach(walk)
    }
    for candidate in window.windowScene?.windows ?? [window] {
      walk(candidate)
    }
    return best
  }

  private static func presentationFrame(of view: UIView, in window: UIWindow) -> CGRect {
    let layer = view.layer.presentation() ?? view.layer
    guard let own = view.window else { return .zero }
    let inOwn = layer.convert(view.layer.bounds, to: own.layer.presentation() ?? own.layer)
    return own === window ? inOwn : own.convert(inOwn, to: window)
  }

  private func clippedHeight(of view: UIView, frame: CGRect, in window: UIWindow) -> CGFloat {
    var visible = frame
    var ancestor = view.superview
    while let current = ancestor, !(current is UIWindow) {
      if current.clipsToBounds || current.layer.masksToBounds {
        visible = visible.intersection(Self.presentationFrame(of: current, in: window))
      }
      ancestor = current.superview
    }
    return max(frame.height - (visible.isNull ? 0 : visible.height), 0)
  }

  private func isUnderChrome(_ view: UIView, frame: CGRect, collectionView: UICollectionView, window: UIWindow) -> Bool {
    let list = collectionView.convert(collectionView.bounds, to: window)
    let headerBottom = list.minY + max(collectionView.contentInset.top - DrawerTunables.topGap.value, 0)
    let footerTop = list.maxY - max(collectionView.contentInset.bottom, 0)
    guard frame.minY < headerBottom || frame.maxY > footerTop else { return false }
    let host = collectionView.superview ?? collectionView
    if view.isDescendant(of: host) { return true }
    if let own = view.window, own !== window, own.windowLevel < window.windowLevel { return true }
    return false
  }

  private static func hostDescription(_ view: UIView, collectionView: UICollectionView) -> String {
    let host: String
    if view.isDescendant(of: collectionView) {
      host = "list"
    } else if view.window === collectionView.window {
      host = view.superview is UIWindow ? "window" : "drawer"
    } else {
      host = "systemWindow"
    }
    return host + ":" + NSStringFromClass(type(of: view))
  }

  func updateFollowSummary() {
    guard Self.isTraced else { return }
    let s = followRunning
    let kinds = s.kinds.map(\.rawValue).joined(separator: ",")
    followSummary = String(
      format: " grab=%d followFrames=%d followGap=%.2f followLag=%.2f lagFrames=%d clipped=%.2f underChrome=%d missing=%d fingerMinY=%.1f liftedMinY=%.1f fingerMaxY=%.1f liftedMaxY=%.1f scrolled=%.1f end=%@ host=%@ findings=%@",
      followGrab == nil ? 0 : 1, s.frames, s.maxGap, s.maxLag, s.lagFrames, s.maxClipped, s.underChromeFrames, followMissingFrames,
      s.fingerMinY, s.liftedMinY, s.fingerMaxY, s.liftedMaxY, autoScrolled, followEnd, followLiftedHost, kinds.isEmpty ? "none" : kinds
    )
  }
}
