import QuartzCore
import SwiftUI
import UIKit

extension TranscriptListViewController {
  struct LeavingEmptySnapshot {
    var picture: UIView
    var viewportOffset: CGPoint
    var size: CGSize
    /// The loading mark's copy, which plays its own hand-off (`TranscriptMarkHandoff`), and its host.
    var markOwner: AnyObject?
    var hold: Double = 0
  }

  func captureLeavingEmptySnapshot(wasLoading: Bool) -> LeavingEmptySnapshot? {
    // Cold launch already owns the cover and minimum hold. A second leaving
    // mark would show through that cover's fade at a smaller size and position.
    if wasLoading, LaunchBloomController.coldLaunchController.isRunning { return nil }
    guard collectionView.bounds.width > 0, collectionView.bounds.height > 0,
          let cell = visibleCell(for: .empty), cell.frame.intersects(collectionView.bounds),
          cell.contentView.alpha > 0.05 else {
      MarkHandoffTrace.record("nocap:cell", in: view.window)
      return nil
    }
    let frame = cell.convert(cell.contentView.frame, to: collectionView)
    let viewportOffset = CGPoint(x: frame.minX - collectionView.bounds.minX, y: frame.minY - collectionView.bounds.minY)
    if wasLoading, let emptyLoadingSince {
      let now = AnimationTimeScale.shared.referenceNow()
      guard let hold = MarkLoadingTiming(start: emptyLoadingSince).handoffDelay(at: now) else {
        MarkHandoffTrace.record("nocap:early", in: view.window)
        return nil
      }
      // A host of its own (not a cell's content view), so it draws and runs its clock while the
      // row it copies is gone.
      let host = UIHostingController(rootView: hostedRow(tuning: layoutTuning) {
        TranscriptEmptyView(
          isLoading: true,
          showsEmptyState: false,
          loadingSince: emptyLoadingSince
        )
      })
      host.safeAreaRegions = []
      host.sizingOptions = []
      host.view.backgroundColor = .clear
      host.view.clipsToBounds = false
      return LeavingEmptySnapshot(
        picture: host.view,
        viewportOffset: viewportOffset,
        size: frame.size,
        markOwner: host,
        hold: hold
      )
    }
    guard let picture = cell.contentView.snapshotView(afterScreenUpdates: false) else { return nil }
    return LeavingEmptySnapshot(
      picture: picture,
      viewportOffset: viewportOffset,
      size: frame.size
    )
  }

  func animateLeavingEmpty(_ snapshot: LeavingEmptySnapshot, fadesInTranscript: Bool) {
    let frame = CGRect(
      x: collectionView.bounds.minX + snapshot.viewportOffset.x,
      y: collectionView.bounds.minY + snapshot.viewportOffset.y,
      width: snapshot.size.width,
      height: snapshot.size.height
    )
    if TranscriptMotionTrace.isActive {
      TranscriptMotionTrace.shared.note("exit", ["id": Self.traceID(.empty)])
    }
    if let markOwner = snapshot.markOwner {
      LabMarks.mark("session_loading_handoff", sessionID: configuration.sessionID, values: [
        "holdMs": Int(snapshot.hold * 1000),
        "fadeMs": Int(Motion.swapInDuration.value * 1000),
      ])
      beginMarkHandoff(picture: snapshot.picture, owner: markOwner, frame: frame, hold: snapshot.hold)
      return
    }
    // The empty row leaves on the frame the rows arrive: out on `Motion.swap`'s
    // exit, in on its entrance.
    snapshot.picture.frame = frame
    snapshot.picture.isUserInteractionEnabled = false
    snapshot.picture.accessibilityElementsHidden = true
    collectionView.addSubview(snapshot.picture)
    fadingPictures.append(snapshot.picture)
    Motion.swap.animate(.exit, reduceMotion: reduceMotion) {
      snapshot.picture.alpha = 0
    } completion: { [weak self] _ in
      snapshot.picture.removeFromSuperview()
      self?.fadingPictures.removeAll { $0 === snapshot.picture }
    }
    guard fadesInTranscript else { return }
    for indexPath in collectionView.indexPathsForVisibleItems {
      guard let item = dataSource.itemIdentifier(for: indexPath), sendFlights[item] == nil,
            let cell = collectionView.cellForItem(at: indexPath) else { continue }
      cell.contentView.layer.add(Motion.swap.caFade(from: 0, to: 1, reduceMotion: reduceMotion), forKey: "transcript.entrance")
    }
  }

  /// Lay out the content once, then crossfade it with the still mark in place.
  private func beginMarkHandoff(picture: UIView, owner: AnyObject, frame: CGRect, hold: Double) {
    markHandoff?.cancel()
    UIView.performWithoutAnimation { collectionView.layoutIfNeeded() }
    let handoff = TranscriptMarkHandoff(
      picture: picture, owner: owner, frame: frame, collectionView: collectionView, hold: hold
    )
    handoff.onFinish = { [weak self, weak handoff] in
      if let self, self.markHandoff === handoff { self.markHandoff = nil }
    }
    markHandoff = handoff
  }

  /// Leaves a picture of each visible row fading out where it was (on
  /// `Motion.swap`'s exit), in the list's content, so it scrolls with what's
  /// around it.
  func fadeOut(_ items: Set<ItemID>) {
    let visible = collectionView.bounds
    for item in items {
      if item == .empty { continue }
      guard let cell = visibleCell(for: item), cell.frame.intersects(visible), cell.contentView.alpha > 0.5,
            let picture = cell.contentView.snapshotView(afterScreenUpdates: false) else { continue }
      picture.frame = cell.convert(cell.contentView.frame, to: collectionView)
      picture.isUserInteractionEnabled = false
      picture.accessibilityElementsHidden = true
      collectionView.addSubview(picture)
      fadingPictures.append(picture)
      if TranscriptMotionTrace.isActive {
        TranscriptMotionTrace.shared.note("exit", ["id": Self.traceID(item)])
      }
      Motion.swap.animate(.exit, reduceMotion: false) {
        picture.alpha = 0
      } completion: { [weak self] _ in
        picture.removeFromSuperview()
        self?.fadingPictures.removeAll { $0 === picture }
      }
    }
  }

  func releaseDemotedCell(_ cell: UICollectionViewCell) {
    guard let index = demotedCells.firstIndex(where: { $0 === cell }) else { return }
    demotedCells.remove(at: index)
    cell.contentView.alpha = 1
  }


  func beginEntrances(of items: [ItemID], style: RowEntrance.Style = .arrival) {
    let now = CACurrentMediaTime()
    pendingEntrances = pendingEntrances.filter { now - $0.value.time < RowEntrance.window }
    for item in items {
      if let cell = visibleCell(for: item) {
        RowEntrance.add(to: cell, style: style)
      } else {
        pendingEntrances[item] = (now, style)
      }
    }
  }


  var isShowingEmptyRow: Bool {
    isViewLoaded && dataSource != nil
      && collectionView.bounds.width > 0 && collectionView.bounds.height > 0
      && dataSource.snapshot().itemIdentifiers == [.empty]
  }

  func fittedEmptyHeight(measured: CGFloat, forObstruction obstruction: CGFloat? = nil) -> CGFloat {
    if measured > 0 { settledHeights[.empty] = measured }
    guard isViewLoaded, collectionView.bounds.height > 0 else { return measured }
    let effectiveObstruction = obstruction
      ?? (keyboardMove?.landsOnArrival == true ? keyboardMove?.writes ?? bottomObstruction : bottomObstruction)
    let available = max(
      0,
      collectionView.bounds.height
        - collectionView.adjustedContentInset.top
        - collectionView.safeAreaInsets.bottom
        - effectiveObstruction
    )
    return max(measured, available)
  }

  func syncEmptyCellHeightIfNeeded() {
    guard !isSyncingEmptyHeight, isShowingEmptyRow else { return }
    let targetHeight = fittedEmptyHeight(measured: settledHeights[.empty] ?? 0)
    let currentHeight = layoutFrame(for: .empty)?.height ?? 0
    guard abs(targetHeight - currentHeight) > 0.5 else { return }
    isSyncingEmptyHeight = true
    defer { isSyncingEmptyHeight = false }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    UIView.performWithoutAnimation {
      visibleCell(for: .empty)?.invalidateIntrinsicContentSize()
      collectionView.collectionViewLayout.invalidateLayout()
      collectionView.layoutIfNeeded()
    }
    CATransaction.commit()
  }
}
