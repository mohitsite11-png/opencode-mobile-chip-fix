import QuartzCore
import UIKit

/// A vertical drag that starts on a control floating over the list (the
/// background-work capsule, the queued pill, Jump to latest) never reaches
/// the list's own pan: SwiftUI hit-tests the control. The control reports
/// the drag here and the list moves as under its own pan: the same begin
/// and settle, rubber-banding past either end, and on release it carries
/// the finger's velocity into a decay (or a spring back from past an end).
final class TranscriptBorrowedDrag {
  enum Phase {
    /// `shown`: the offset the drag last put the list at, so a move the
    /// list makes itself under the finger (the keyboard leaving, a ride)
    /// re-bases the drag instead of being undone by its next report.
    case dragging(start: CGFloat, shown: CGFloat, translation: CGFloat)
    /// `offset`: where the coast has the list, unrounded. The list's own
    /// offset snaps to pixels, and a spring's last steps back to an end are
    /// smaller than one: read back, they never land.
    case coasting(velocity: CGFloat, offset: CGFloat)
    /// A finger came down on the list mid-coast: the list stops, as under
    /// UIKit's own deceleration, and settles when it lifts without a drag.
    case held
  }

  var phase: Phase?
  nonisolated(unsafe) var link: CADisplayLink?
  var lastTick: CFTimeInterval = 0
  /// SwiftUI reports no end when the control leaves mid-drag; a drag that
  /// stops reporting lets go where it is.
  nonisolated(unsafe) var watchdog: Timer?

  /// UIKit's normal deceleration, per millisecond.
  static let decelerationRate: CGFloat = 0.998
  /// The spring back from past an end: critically damped, on `Motion.layout`.
  static var bounceOmega: CGFloat { Motion.layout.curve().springParameters.omega }
  /// `bounceOmega` as the coast began, read once rather than every frame.
  var coastOmega: CGFloat = TranscriptBorrowedDrag.bounceOmega
  /// Below this the coast has come to rest (points per second).
  static let restVelocity: CGFloat = 12
  static let watchdogDelay: TimeInterval = 0.5

  var isActive: Bool { phase != nil }

  // Released with its controller, which can go mid-coast; a display link
  // and a timer hold their targets until invalidated. Nonisolated: see
  // ConnectionMonitor (swiftlang/swift#88036).
  nonisolated deinit {
    link?.invalidate()
    watchdog?.invalidate()
  }

  func invalidate() {
    link?.invalidate()
    link = nil
    watchdog?.invalidate()
    watchdog = nil
    phase = nil
  }

  /// UIKit's rubber band: past an end the list moves less the further it goes.
  static func rubberBand(_ excess: CGFloat, dimension: CGFloat) -> CGFloat {
    guard dimension > 0 else { return 0 }
    let magnitude = (1 - 1 / (abs(excess) * 0.55 / dimension + 1)) * dimension
    return excess < 0 ? -magnitude : magnitude
  }

  /// The offset a drag `translation` from `start` shows, banded past the ends.
  static func draggedOffset(start: CGFloat, translation: CGFloat, bounds: ClosedRange<CGFloat>, dimension: CGFloat) -> CGFloat {
    let target = start - translation
    if target < bounds.lowerBound { return bounds.lowerBound + rubberBand(target - bounds.lowerBound, dimension: dimension) }
    if target > bounds.upperBound { return bounds.upperBound + rubberBand(target - bounds.upperBound, dimension: dimension) }
    return target
  }

  /// The start a drag reporting `translation` at `offset` has, so a drag
  /// that resumes (or begins past the slop) continues from where the list is.
  static func start(offset: CGFloat, translation: CGFloat, bounds: ClosedRange<CGFloat>, dimension: CGFloat) -> CGFloat {
    let unbanded: CGFloat
    if offset < bounds.lowerBound {
      unbanded = bounds.lowerBound + unband(offset - bounds.lowerBound, dimension: dimension)
    } else if offset > bounds.upperBound {
      unbanded = bounds.upperBound + unband(offset - bounds.upperBound, dimension: dimension)
    } else {
      unbanded = offset
    }
    return unbanded + translation
  }

  static func unband(_ banded: CGFloat, dimension: CGFloat) -> CGFloat {
    guard dimension > 0 else { return 0 }
    let fraction = min(abs(banded) / dimension, 0.99)
    let excess = (1 / (1 - fraction) - 1) * dimension / 0.55
    return banded < 0 ? -excess : excess
  }

  /// One coasting step: the offset and velocity after `dt` seconds.
  /// Inside the ends it decays like UIKit's deceleration; past one it
  /// springs back to it, carrying the velocity it crossed with.
  static func coast(
    offset: CGFloat, velocity: CGFloat, dt: CGFloat, bounds: ClosedRange<CGFloat>, omega: CGFloat = bounceOmega
  ) -> (offset: CGFloat, velocity: CGFloat) {
    let bound: CGFloat? = offset < bounds.lowerBound ? bounds.lowerBound : offset > bounds.upperBound ? bounds.upperBound : nil
    if let bound {
      // Critically damped: x'' = -ω²x - 2ωx'.
      let x = offset - bound
      let decay = exp(-omega * dt)
      let c = velocity + omega * x
      let next = (x + c * dt) * decay
      let nextVelocity = (c - omega * (x + c * dt)) * decay
      return (bound + next, nextVelocity)
    }
    let factor = pow(decelerationRate, dt * 1000)
    // The exact decay over dt: v(t) = v·r^(1000t), x = ∫v.
    let travel = velocity * (factor - 1) / (1000 * log(decelerationRate))
    return (offset + travel, velocity * factor)
  }
}

extension TranscriptListViewController {
  enum BorrowedDragEvent {
    case changed(translation: CGFloat)
    case ended(velocity: CGFloat)
  }

  func handleBorrowedDrag(_ event: BorrowedDragEvent) {
    guard isViewLoaded, collectionView != nil, !collectionView.isTracking else { return }
    switch event {
    case .changed(let translation):
      if case .dragging(var start, let shown, let lastTranslation)? = borrowedDrag.phase {
        let bounds = contentOffsetBounds
        let dimension = collectionView.bounds.height
        let offset = collectionView.contentOffset.y
        if abs(offset - shown) > 0.01 {
          start = TranscriptBorrowedDrag.start(offset: offset, translation: lastTranslation, bounds: bounds, dimension: dimension)
        }
        moveBorrowedOffset(to: TranscriptBorrowedDrag.draggedOffset(start: start, translation: translation, bounds: bounds, dimension: dimension))
        borrowedDrag.phase = .dragging(start: start, shown: collectionView.contentOffset.y, translation: translation)
      } else {
        borrowedDrag.invalidate()
        collectionView.stopScrollingAndZooming()
        // The list's own begin: the follower lets go, the keyboard leaves
        // and the list rides it, so the drag starts from where that leaves it.
        scrollViewWillBeginDragging(collectionView)
        let offset = collectionView.contentOffset.y
        let start = TranscriptBorrowedDrag.start(
          offset: offset, translation: translation, bounds: contentOffsetBounds, dimension: collectionView.bounds.height
        )
        borrowedDrag.phase = .dragging(start: start, shown: offset, translation: translation)
      }
      armBorrowedDragWatchdog()
    case .ended(let velocity):
      guard case .dragging? = borrowedDrag.phase else { return }
      borrowedDrag.watchdog?.invalidate()
      // A drag down moves the list toward its start: the offset falls.
      startBorrowedCoast(velocity: -velocity)
    }
  }

  /// A real touch on the list, or Jump to latest, takes over a borrowed drag.
  func cancelBorrowedDrag() {
    guard borrowedDrag.isActive else { return }
    borrowedDrag.invalidate()
  }

  private func armBorrowedDragWatchdog() {
    borrowedDrag.watchdog?.invalidate()
    borrowedDrag.watchdog = Timer.scheduledTimer(withTimeInterval: TranscriptBorrowedDrag.watchdogDelay, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, case .dragging? = self.borrowedDrag.phase else { return }
        self.startBorrowedCoast(velocity: 0)
      }
    }
  }

  private func startBorrowedCoast(velocity: CGFloat) {
    borrowedDrag.phase = .coasting(velocity: velocity, offset: collectionView.contentOffset.y)
    borrowedDrag.coastOmega = TranscriptBorrowedDrag.bounceOmega
    borrowedDrag.lastTick = motionClock.now()
    borrowedDrag.link?.invalidate()
    borrowedDrag.link = DisplayLinkTarget.link(
      preferredFrameRateRange: CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
    ) { [weak self] link in
      guard let self else { link.invalidate(); return }
      self.borrowedCoastTick()
    }
  }

  func borrowedCoastTick() {
    if case .held? = borrowedDrag.phase {
      // A drag the finger makes takes over in `scrollViewWillBeginDragging`.
      guard !collectionView.isTracking else { return }
      let bounds = contentOffsetBounds
      let offset = collectionView.contentOffset.y
      if offset < bounds.lowerBound - 0.5 || offset > bounds.upperBound + 0.5 {
        // Let go past an end: it springs back, as UIKit's own does.
        borrowedDrag.phase = .coasting(velocity: 0, offset: offset)
        borrowedDrag.coastOmega = TranscriptBorrowedDrag.bounceOmega
        borrowedDrag.lastTick = motionClock.now()
        return
      }
      borrowedDrag.invalidate()
      settleUserScroll(contentArrived: contentArrivedDuringDrag)
      return
    }
    guard case .coasting(let velocity, let coasted)? = borrowedDrag.phase else {
      borrowedDrag.invalidate()
      return
    }
    if collectionView.isTracking {
      borrowedDrag.phase = .held
      return
    }
    let now = motionClock.now()
    let dt = CGFloat(min(max(now - borrowedDrag.lastTick, 0), 1.0 / 30))
    borrowedDrag.lastTick = now
    let bounds = contentOffsetBounds
    // The list moved by more than its rounding (a ride, a resize): from there.
    let shown = collectionView.contentOffset.y
    let from = abs(shown - coasted) <= 1 ? coasted : shown
    let step = TranscriptBorrowedDrag.coast(offset: from, velocity: velocity, dt: dt, bounds: bounds, omega: borrowedDrag.coastOmega)
    let inside = bounds.contains(step.offset)
    let resting = abs(step.velocity) < TranscriptBorrowedDrag.restVelocity
      && (inside || min(abs(step.offset - bounds.lowerBound), abs(step.offset - bounds.upperBound)) < 0.5)
    if resting {
      moveBorrowedOffset(to: min(max(step.offset, bounds.lowerBound), bounds.upperBound))
      borrowedDrag.invalidate()
      settleUserScroll(contentArrived: contentArrivedDuringDrag)
      return
    }
    borrowedDrag.phase = .coasting(velocity: step.velocity, offset: step.offset)
    moveBorrowedOffset(to: step.offset)
  }

  private func moveBorrowedOffset(to offset: CGFloat) {
    guard abs(collectionView.contentOffset.y - offset) > 0.01 else { return }
    collectionView.contentOffset.y = offset
  }
}
