import UIKit

extension ComposerSendTransition {
  /// How far the top of the words in the bubble `itemID` flies into sits
  /// below the words' top as they left the composer, in `cell` or where last
  /// seen; nil without a text flight.
  func bubbleGap(itemID: String, in cell: UICollectionViewCell?) -> CGFloat? {
    guard let flight = flights[itemID], let window = flight.source.superview else { return nil }
    var destination = flight.destination
    if let cell, let marker = cell.sendLandingMarker(itemID: itemID), marker.window === window {
      destination = SentImageFlight.visibleFrame(marker, in: window)
    }
    return destination.minY + TranscriptMetrics.bubbleVertical - flight.origin.minY
  }

  static func installSnapshot(_ snapshot: UIView, frame: CGRect, alpha: CGFloat = 1, in window: UIView) {
    snapshot.frame = frame
    snapshot.alpha = alpha
    snapshot.isUserInteractionEnabled = false
    snapshot.accessibilityElementsHidden = true
    window.addSubview(snapshot)
  }

  static func animateIntoPill(
    _ snapshot: UIView,
    pill: CGRect,
    duration: TimeInterval,
    heightScale: CGFloat = 1,
    options: UIView.AnimationOptions = [.allowUserInteraction],
    completion: @escaping () -> Void = {}
  ) {
    let scale = max(0.2, min(1, pill.height / max(snapshot.frame.height, 1) * heightScale))
    // motion-allow: raw-spring -- the Send signature's own duration (`Motion.flight`'s, or the transcript's `sendPillDuration`)
    UIView.animate(springDuration: duration, bounce: 0, options: options) {
      snapshot.center = CGPoint(x: pill.midX, y: pill.midY)
      snapshot.transform = CGAffineTransform(scaleX: scale, y: scale)
      snapshot.alpha = 0
    } completion: { _ in
      snapshot.removeFromSuperview()
      completion()
    }
  }

  static func interpolate(_ from: CGRect, _ to: CGRect, _ progress: CGFloat) -> CGRect {
    CGRect(
      x: from.minX + (to.minX - from.minX) * progress,
      y: from.minY + (to.minY - from.minY) * progress,
      width: from.width + (to.width - from.width) * progress,
      height: from.height + (to.height - from.height) * progress
    )
  }
}
