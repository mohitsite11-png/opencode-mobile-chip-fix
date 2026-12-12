import UIKit

// MARK: - Image previews

/// Image previews: the list says which previews the reader
/// sees, and eases a row whose image changes its height.
extension TranscriptListViewController: AgentImageViewport {
  var imageViewportView: UIView { collectionView }

  /// Nothing while a session opens: what previews read and redraw would
  /// change cells while the list lands. Then between the header and the composer.
  var imageViewportVisibleRect: CGRect {
    guard imagesMayShow || !imageViewportIsSettling else { return .zero }
    imagesMayShow = true
    AgentImagePreviews.shared.holdEntrances(self, false)
    let insets = collectionView.adjustedContentInset
    return collectionView.bounds.inset(by: UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0))
  }

  var imageViewportIsSettling: Bool {
    !imagesMayShow && (!hasLaidOutContent || CACurrentMediaTime() < arrivalsGlideAfter)
  }

  func imageContentRevised(in view: UIView) {
    guard let cell = sequence(first: view, next: \.superview).first(where: { $0 is UICollectionViewCell }) as? UICollectionViewCell,
          let indexPath = collectionView.indexPath(for: cell),
          let item = dataSource.itemIdentifier(for: indexPath) else { return }
    revisedRows[item] = CACurrentMediaTime()
    // Its new height is measured, even mid-growth (`reusesMeasurement`).
    (cell as? TranscriptHostingCell)?.invalidateMeasurement()
  }

  /// Another session: no row keeps image state.
  func clearImagePreviewState() {
    AgentImagePreviews.shared.holdEntrances(self, false)
    imageRowGrowth.values.forEach { $0.settle() }
    imageRowGrowth = [:]
    revisedRows = [:]
    pendingLinkPreviewRepaints = []
    aboveScreenResize = 0
    aboveScreenResizeBase = nil
  }

  /// After the list's layout pass: rows above the screen that changed height
  /// move the offset by as much, so what's on screen stays put.
  func takeAboveScreenResize() {
    let delta = aboveScreenResize
    guard abs(delta) > 0.5, let base = aboveScreenResizeBase,
          abs(collectionView.contentSize.height - base) > 0.5 else { return }
    aboveScreenResize = 0
    aboveScreenResizeBase = nil
    scrollTrace?.expectOffsetChange("above-screen-resize")
    handleBehavior(.viewportRode(by: delta))
    moveOffset(to: collectionView.contentOffset.y + delta)
  }

  func noteAboveScreenResize(_ delta: CGFloat) {
    if aboveScreenResizeBase == nil { aboveScreenResizeBase = collectionView.contentSize.height }
    aboveScreenResize += delta
  }

  func imageGrowth(for stableID: String) -> AgentImageRowGrowth {
    if let growth = imageRowGrowth[stableID] { return growth }
    let growth = AgentImageRowGrowth()
    imageRowGrowth[stableID] = growth
    return growth
  }

  /// Each growing row's growth still to come, for the blocks below its
  /// images. A row that lands lets go where it lands (`fittedHeight`).
  func syncImageGrowth() {
    guard !imageRowGrowth.isEmpty else { return }
    // Rows that left the transcript keep nothing.
    if imageRowGrowth.count > messageRowsByStableID.count {
      imageRowGrowth = imageRowGrowth.filter { messageRowsByStableID[$0.key] != nil }
    }
    for (stableID, rowGrowth) in imageRowGrowth {
      guard let growth = growths[.message(stableID)] else { continue }
      rowGrowth.update(remaining: growth.target - growth.height)
    }
  }
}
