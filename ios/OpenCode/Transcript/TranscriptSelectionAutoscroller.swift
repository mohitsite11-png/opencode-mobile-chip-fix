import QuartzCore
import UIKit

/// Scrolls the transcript while a selection drag holds near the top or
/// bottom of what the reader can see (below the header, above the composer
/// and keyboard), every frame, so a finger held still keeps the selection
/// growing. Runs only during such a drag.
final class TranscriptSelectionAutoscroller {
  /// How deep the edge zones reach into the visible list.
  nonisolated static let edge: CGFloat = 56
  nonisolated static let minimumSpeed: CGFloat = 60
  nonisolated static let maximumSpeed: CGFloat = 960

  nonisolated(unsafe) var link: CADisplayLink?
  var lastTick: CFTimeInterval = 0
  /// The drag's finger in the list's frame (its viewport), while it holds.
  var finger: CGPoint?
  /// The list has moved under this drag (it's the reader's scroll until it settles).
  var hasScrolled = false

  var isRunning: Bool { link != nil }

  // Released with its controller; the link holds its target until invalidated.
  nonisolated deinit {
    link?.invalidate()
  }

  func stop() {
    link?.invalidate()
    link = nil
    finger = nil
  }

  /// Points per second (negative scrolls up) for a finger at `y` in a list
  /// whose visible text runs from `top` to `bottom`: nothing in the middle,
  /// easing in quadratically across each edge zone, full speed past it.
  nonisolated static func velocity(y: CGFloat, top: CGFloat, bottom: CGFloat) -> CGFloat {
    let zone = min(edge, max(0, (bottom - top) / 3))
    guard zone > 0 else { return 0 }
    if y < top + zone {
      let depth = min(1, (top + zone - y) / zone)
      return -(minimumSpeed + (maximumSpeed - minimumSpeed) * depth * depth)
    }
    if y > bottom - zone {
      let depth = min(1, (y - (bottom - zone)) / zone)
      return minimumSpeed + (maximumSpeed - minimumSpeed) * depth * depth
    }
    return 0
  }

  /// The offset after `dt` seconds at `velocity`, kept within `bounds`.
  nonisolated static func step(offset: CGFloat, velocity: CGFloat, dt: CGFloat, bounds: ClosedRange<CGFloat>) -> CGFloat {
    min(max(offset + velocity * dt, bounds.lowerBound), bounds.upperBound)
  }
}
