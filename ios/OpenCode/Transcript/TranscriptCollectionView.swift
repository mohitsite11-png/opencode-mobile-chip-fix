import UIKit

/// Reports the end of each layout pass, so rows above the screen that resized
/// during it (Image Previews) can be compensated before the frame is drawn.
/// Under the header (or a Catch Up card's title) it gives up the
/// accessibility hit test, as touches there already reach the header: a link
/// scrolled beneath the title never takes VoiceOver's touch from it.
final class TranscriptCollectionView: UICollectionView {
  var aroundLayoutSubviews: (((() -> Void)) -> Void)?
  var didLayoutSubviews: (() -> Void)?
  /// The list joined or left a window or a superview.
  var didMove: (() -> Void)?
  /// How far down from its top the header covers the list.
  var coveredTop: () -> CGFloat = { 0 }
  /// The reply text leaves mounted in its cells (`TranscriptSelectionAnchorView`).
  let selectionRegistry = TranscriptSelectionRegistry()
  /// The reply selection laid over the content: its handles take touches first.
  weak var selectionOverlay: UIView?
  /// A hold at this point (in the list) selects reply text: code and formulas
  /// under it don't lift to drag (`TranscriptCellDragCoordinator`).
  var selectionOwnsHold: (CGPoint) -> Bool = { _ in false }

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    if let overlay = selectionOverlay, !overlay.isHidden,
       let hit = overlay.hitTest(convert(point, to: overlay), with: event) {
      return hit
    }
    return super.hitTest(point, with: event)
  }

  override func accessibilityHitTest(_ point: CGPoint, event: UIEvent?) -> Any? {
    if point.y - bounds.minY < coveredTop() { return nil }
    return super.accessibilityHitTest(point, event: event)
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    didMove?()
  }

  override func didMoveToSuperview() {
    super.didMoveToSuperview()
    didMove?()
  }

  override func layoutSubviews() {
    if let aroundLayoutSubviews {
      aroundLayoutSubviews {
        super.layoutSubviews()
        didLayoutSubviews?()
      }
    } else {
      super.layoutSubviews()
      didLayoutSubviews?()
    }
  }
}
