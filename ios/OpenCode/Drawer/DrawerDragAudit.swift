import CoreGraphics
import Foundation

/// One display frame of a drawer row drag (`-lab-pin-drag-trace`), in window
/// points: where the finger is, where the lifted row belongs (the finger plus
/// where it was grabbed), and where the lifted row was drawn.
nonisolated struct DrawerDragFrame: Equatable, Sendable {
  var index: Int
  /// ms since the drag's first frame.
  var time: Int
  var finger: CGPoint
  /// The finger plus the grab offset taken at the lift.
  var expected: CGPoint
  /// The lifted row's presentation frame.
  var lifted: CGRect
  /// How much of the lifted row's height a clipping ancestor cuts off (the
  /// screen's own edge excluded).
  var clipped: CGFloat
  /// The drawer's header or footer chrome draws over the lifted row where
  /// they overlap.
  var underChrome: Bool
}

/// The checks `MotionAuditDetector` runs on list rows, for a lifted drawer
/// row: it must track the finger 1:1, never be clipped, and float above the
/// drawer's chrome.
nonisolated enum DrawerDragAudit {
  /// How far the lifted row may sit from the finger once a frame's latency
  /// is allowed: it may show where the finger was on the frame before.
  static let followThreshold: CGFloat = 1
  static let clipThreshold: CGFloat = 0.5

  struct Summary: Equatable, Sendable {
    var frames = 0
    /// The largest distance from where the finger puts the row, this frame.
    var maxGap: CGFloat = 0
    /// The same, allowing one frame of latency.
    var maxLag: CGFloat = 0
    var lagFrames = 0
    var maxClipped: CGFloat = 0
    var underChromeFrames = 0
    /// How far up the finger went and the lifted row's centre followed.
    var fingerMinY: CGFloat = .infinity
    var liftedMinY: CGFloat = .infinity
    var fingerMaxY: CGFloat = -.infinity
    var liftedMaxY: CGFloat = -.infinity

    /// The finding kinds these frames add up to, as `findings(in:)` reports them.
    var kinds: [MotionFinding.Kind] {
      var kinds: [MotionFinding.Kind] = []
      if lagFrames > 0 { kinds.append(.followLag) }
      if maxClipped > clipThreshold { kinds.append(.liftedClipped) }
      if underChromeFrames > 0 { kinds.append(.underlap) }
      return kinds
    }
  }

  static func lag(_ frame: DrawerDragFrame, previous: DrawerDragFrame?) -> (gap: CGFloat, lag: CGFloat) {
    let center = CGPoint(x: frame.lifted.midX, y: frame.lifted.midY)
    let gap = hypot(center.x - frame.expected.x, center.y - frame.expected.y)
    guard let previous else { return (gap, gap) }
    let behind = hypot(center.x - previous.expected.x, center.y - previous.expected.y)
    return (gap, min(gap, behind))
  }

  static func summarize(_ frames: [DrawerDragFrame]) -> Summary {
    var summary = Summary()
    var previous: DrawerDragFrame?
    for frame in frames {
      accumulate(&summary, frame, previous: previous)
      previous = frame
    }
    return summary
  }

  static func accumulate(_ summary: inout Summary, _ frame: DrawerDragFrame, previous: DrawerDragFrame?) {
    let (gap, lag) = lag(frame, previous: previous)
    summary.frames += 1
    summary.maxGap = max(summary.maxGap, gap)
    summary.maxLag = max(summary.maxLag, lag)
    if lag > followThreshold { summary.lagFrames += 1 }
    summary.maxClipped = max(summary.maxClipped, frame.clipped)
    if frame.underChrome { summary.underChromeFrames += 1 }
    summary.fingerMinY = min(summary.fingerMinY, frame.expected.y)
    summary.fingerMaxY = max(summary.fingerMaxY, frame.expected.y)
    summary.liftedMinY = min(summary.liftedMinY, frame.lifted.midY)
    summary.liftedMaxY = max(summary.liftedMaxY, frame.lifted.midY)
  }

  static func findings(in frames: [DrawerDragFrame], row: String = "lifted") -> [MotionFinding] {
    var findings: [MotionFinding] = []
    var previous: DrawerDragFrame?
    for frame in frames {
      func add(_ kind: MotionFinding.Kind, _ detail: String, _ magnitude: CGFloat) {
        findings.append(MotionFinding(
          kind: kind, frame: frame.index, time: frame.time, rows: [row], detail: detail,
          magnitudePt: (Double(magnitude) * 10).rounded() / 10
        ))
      }
      let (_, lag) = lag(frame, previous: previous)
      if lag > followThreshold {
        add(.followLag, String(format: "%.1f pt from the finger after a frame", lag), lag)
      }
      if frame.clipped > clipThreshold {
        add(.liftedClipped, String(format: "%.1f pt cut off", frame.clipped), frame.clipped)
      }
      if frame.underChrome {
        add(.underlap, "the drawer's chrome draws over it", frame.lifted.height)
      }
      previous = frame
    }
    return findings
  }
}
