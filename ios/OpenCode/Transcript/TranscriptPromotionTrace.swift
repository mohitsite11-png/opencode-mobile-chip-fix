import QuartzCore
import UIKit

#if DEBUG
/// Samples a promotion on screen from presentation layers, as UIKit and
/// SwiftUI draw it, and posts `[ms, bubbleY, bubbleAlpha, workingY, offset]` frames.
final class PromotionTrace {
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-promotion-trace")
  typealias Point = (y: CGFloat, alpha: CGFloat)
  /// One frame: the promoted bubble, Working, the list's offset, the
  /// promoted row itself, where its surfaces start (a sent image), and the
  /// opacity of its morph's picture of how it looked (its leaving label).
  struct Sample {
    var bubble: Point?
    var working: Point?
    var offset: CGFloat
    var row: Point?
    var surfaces: Point?
    var picture: CGFloat?
    /// The leaving label's picture (its top and opacity), and the bottom of
    /// the row above the promoted one, which it must never cross.
    var label: Point? = nil
    var rowAboveBottom: CGFloat? = nil
  }
  private let sessionID: String?
  private let sample: () -> Sample?
  private var link: CADisplayLink?
  private var startedAt: CFTimeInterval = 0
  private var frames: [[Double]] = []

  init(sessionID: String?, sample: @escaping () -> Sample?) {
    self.sessionID = sessionID
    self.sample = sample
  }

  /// Where everything is drawn now (the motion's first pose), then every
  /// frame for a second.
  func start() {
    startedAt = CACurrentMediaTime()
    record(at: startedAt)
    link = DisplayLinkTarget.link { [weak self] link in
      guard let self else { return }
      // Presentation is computed for the moment it's read, which a late
      // callback puts after the frame's timestamp: stamp it with that.
      let now = CACurrentMediaTime()
      record(at: now)
      if now - startedAt > 1.0 { finish() }
    }
  }

  func finish() {
    guard let link else { return }
    link.invalidate()
    self.link = nil
    LabMarks.promotionTrace(sessionID: sessionID, frames: frames)
  }

  private func record(at time: CFTimeInterval) {
    guard let points = sample() else { return }
    frames.append([
      ((time - startedAt) * 1000).rounded(),
      Double(points.bubble?.y ?? -1), Double(points.bubble?.alpha ?? 0),
      Double(points.working?.y ?? -1), Double(points.offset),
      Double(points.row?.y ?? -1), Double(points.surfaces?.y ?? -1), Double(points.surfaces?.alpha ?? -1),
      Double(points.picture ?? -1),
      Double(points.label?.y ?? -1), Double(points.label?.alpha ?? -1), Double(points.rowAboveBottom ?? -1),
    ])
  }

  /// A layer's top on screen and its drawn opacity, through every ancestor's
  /// presentation (animated frames, scrolling, fades).
  static func screen(_ layer: CALayer, in root: CALayer) -> Point? {
    TranscriptMotionTrace.screen(layer, in: root)
  }
}
#endif

