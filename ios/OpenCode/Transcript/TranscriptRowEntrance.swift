import QuartzCore
import UIKit

/// A new row at the end of the transcript fades and rises a few points into
/// place. Presentation-only layer animations: the cell's model state never
/// changes, so reuse, reconfiguration, and self-sizing are unaffected.
enum RowEntrance {
  /// `arrival`: fades in on `Motion.swap` while it rises into place on
  /// `Motion.layout`.
  /// `settling`: a quiet row that lands among rows already read (a model
  /// switch above its message) fades evenly over the whole rise, so it's
  /// seen arriving rather than popping in.
  /// `withFlight`: a sent message's time stamp, held back until the
  /// flight's last stretch, then settling down into place as its bubble
  /// lands, on the send flight's own clock (`SendFlight.duration`).
  enum Style { case arrival, settling, withFlight }

  static var rise: CGFloat { Motion.entranceRise.value }
  /// Larger insertions are a refresh or a page, not arrivals.
  static let maximumRows = 4
  /// How long a row inserted off screen may still fade in when it appears.
  static let window: CFTimeInterval = 0.5

  @MainActor static func add(to cell: UICollectionViewCell, style: Style = .arrival) {
    let layer = cell.contentView.layer
    if case .withFlight = style {
      let fade = CAKeyframeAnimation(keyPath: "opacity")
      fade.values = [0, 0, 1]
      fade.keyTimes = [0, 0.35, 1]
      let settle = CAKeyframeAnimation(keyPath: "transform.translation.y")
      settle.values = [-4, -4, 0]
      settle.keyTimes = [0, 0.35, 1]
      let group = CAAnimationGroup()
      group.animations = [fade, settle]
      group.duration = TranscriptListViewController.SendFlight.duration
      group.timingFunction = CAMediaTimingFunction(name: .easeOut)
      layer.add(group, forKey: "transcript.entrance")
      return
    }
    let lift = Motion.layout.caAnimation(keyPath: "transform.translation.y", from: rise, to: 0, reduceMotion: false)
    let fade: CABasicAnimation
    if case .settling = style {
      // An even fade across the rise's beat.
      fade = CABasicAnimation(keyPath: "opacity")
      fade.fromValue = 0
      fade.toValue = 1
      fade.duration = Motion.layout.curve().duration
      fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    } else {
      fade = Motion.swap.caFade(from: 0, to: 1, reduceMotion: false)
    }
    let group = CAAnimationGroup()
    group.animations = [fade, lift]
    group.duration = max(fade.duration, lift.duration)
    layer.add(group, forKey: "transcript.entrance")
  }
}
