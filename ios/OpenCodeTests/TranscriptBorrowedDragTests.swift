import CoreGraphics
import ComposableArchitecture
import QuartzCore
import UIKit
import Testing
@testable import OpenCode

/// The physics a drag borrowed from a control over the list runs on
/// (`TranscriptBorrowedDrag`): UIKit's rubber band, its deceleration, and a
/// spring back from past an end.
struct TranscriptBorrowedDragTests {
  private let bounds: ClosedRange<CGFloat> = -100...900

  @Test func aDragInsideTheEndsFollowsTheFinger() {
    let offset = TranscriptBorrowedDrag.draggedOffset(start: 900, translation: 160, bounds: bounds, dimension: 800)
    #expect(offset == 740)
  }

  @Test func pastAnEndTheListMovesLessThanTheFinger() {
    let offset = TranscriptBorrowedDrag.draggedOffset(start: 900, translation: -200, bounds: bounds, dimension: 800)
    #expect(offset > 900 && offset < 1000)
  }

  @Test func aResumedDragContinuesFromWhereTheListIs() {
    for offset in [500, 960, -140] as [CGFloat] {
      let start = TranscriptBorrowedDrag.start(offset: offset, translation: 40, bounds: bounds, dimension: 800)
      let shown = TranscriptBorrowedDrag.draggedOffset(start: start, translation: 40, bounds: bounds, dimension: 800)
      #expect(abs(shown - offset) < 0.01)
    }
  }

  @Test func aFlingDeceleratesSmoothlyToRest() {
    var state = (offset: CGFloat(500), velocity: CGFloat(-800))
    var previousStep = CGFloat.infinity
    for _ in 0..<600 {
      let next = TranscriptBorrowedDrag.coast(offset: state.offset, velocity: state.velocity, dt: 1.0 / 120, bounds: bounds)
      let step = abs(next.offset - state.offset)
      #expect(step <= previousStep + 0.001)
      previousStep = step
      state = next
    }
    #expect(abs(state.velocity) < TranscriptBorrowedDrag.restVelocity)
    #expect(state.offset < 500 && state.offset > bounds.lowerBound)
  }

  @Test func pastAnEndItSpringsBackWithoutOvershooting() {
    var state = (offset: CGFloat(960), velocity: CGFloat(400))
    var furthest = state.offset
    for _ in 0..<240 {
      state = TranscriptBorrowedDrag.coast(offset: state.offset, velocity: state.velocity, dt: 1.0 / 120, bounds: bounds)
      furthest = max(furthest, state.offset)
      #expect(state.offset >= bounds.upperBound - 0.5)
    }
    #expect(furthest < 1000)
    #expect(abs(state.offset - bounds.upperBound) < 0.5)
  }
}

/// Whether a drag on a control is the transcript's (`BorrowedDragVerdict`).
struct BorrowedDragVerdictTests {
  /// Review finding: a sideways drag the drawer or back swipe takes is
  /// cancelled with no end; its verdict left the next vertical drag dead.
  @Test func aCancelledSidewaysDragDoesNotDecideTheNext() {
    var verdict = BorrowedDragVerdict()
    let sideways = verdict.isVertical(start: CGPoint(x: 100, y: 700), translation: CGSize(width: 30, height: 2))
    let next = verdict.isVertical(start: CGPoint(x: 140, y: 705), translation: CGSize(width: 1, height: -20))
    #expect(!sideways)
    #expect(next)
  }

  @Test func aDragKeepsTheVerdictItFirstReported() {
    var verdict = BorrowedDragVerdict()
    let start = CGPoint(x: 100, y: 700)
    let first = verdict.isVertical(start: start, translation: CGSize(width: 0, height: -12))
    let later = verdict.isVertical(start: start, translation: CGSize(width: 80, height: -14))
    let ended = verdict.end(start: start, translation: CGSize(width: 90, height: -14))
    #expect(first && later && ended)
  }
}

/// The list's side of a borrowed drag (`handleBorrowedDrag`).
@MainActor
struct TranscriptBorrowedDragListTests {
  private func harness(
    _ id: String, clock: TestMotionClock = TestMotionClock()
  ) throws -> (TranscriptListViewController, TranscriptListViewController.Configuration, UICollectionView, UIWindow) {
    try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: id, count: 60)
    }
  }

  /// Review finding: a move the list makes itself under the finger (the
  /// keyboard leaving, a ride) was undone by the drag's next report.
  @Test func aMoveTheListMakesMidDragRebasesTheDrag() throws {
    let (controller, _, list, window) = try harness("borrowed-rebase")
    defer { window.isHidden = true }
    controller.handleBorrowedDrag(.changed(translation: 12))
    controller.handleBorrowedDrag(.changed(translation: 40))
    let dragged = list.contentOffset.y
    controller.moveOffset(to: dragged - 50)
    controller.handleBorrowedDrag(.changed(translation: 50))
    #expect(abs(list.contentOffset.y - (dragged - 60)) < 0.5, "Offset \(list.contentOffset.y), expected \(dragged - 60)")
  }

  /// Review finding: a borrowed drag or its coast outlived the list's
  /// session, a tap on the status bar, the app leaving, and a page over it.
  @Test func aBorrowedDragEndsWhenTheListMovesOn() async throws {
    let (controller, config, list, window) = try harness("borrowed-cancel")
    defer { window.isHidden = true }
    func borrow() {
      controller.handleBorrowedDrag(.changed(translation: 12))
      controller.handleBorrowedDrag(.changed(translation: 30))
      #expect(controller.borrowedDrag.isActive)
      #expect(controller.isUserScrolling)
    }

    borrow()
    _ = controller.scrollViewShouldScrollToTop(list)
    #expect(!controller.borrowedDrag.isActive, "Scroll to top")
    controller.scrollViewDidScrollToTop(list)

    borrow()
    controller.handleBorrowedDrag(.ended(velocity: -900))
    #expect(controller.borrowedDrag.isActive, "Coasting")
    let scene = window.windowScene
    NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
    #expect(!controller.borrowedDrag.isActive, "Background")
    NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)

    borrow()
    controller.view.isHidden = true
    // Visibility reaches the list on the main actor's next turn (never inside
    // Core Animation's KVO callback).
    #expect(await eventually { !controller.borrowedDrag.isActive }, "Covered")
    controller.view.isHidden = false

    borrow()
    var next = config
    next.sessionID = "borrowed-cancel-2"
    controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    #expect(!controller.borrowedDrag.isActive, "Session change")
  }

  /// A fling coasting into the top rubber band, caught by a finger that
  /// lifts without a drag, springs back to the end. It stayed in the band.
  @Test func aCoastCaughtPastAnEndSpringsBackWhenReleased() throws {
    let clock = TestMotionClock()
    let (controller, _, list, window) = try harness("borrowed-held", clock: clock)
    defer { window.isHidden = true }
    controller.handleBorrowedDrag(.changed(translation: 12))
    controller.handleBorrowedDrag(.changed(translation: 30))
    let top = controller.contentOffsetBounds.lowerBound
    controller.moveOffset(to: top - 60)
    // A finger on the list caught the coast there (`isTracking`), then lifted.
    controller.borrowedDrag.phase = .held
    controller.borrowedCoastTick()
    #expect(controller.borrowedDrag.isActive, "Released past the top")
    for _ in 0..<240 where controller.borrowedDrag.isActive {
      clock.now += 1.0 / 120
      controller.borrowedCoastTick()
    }
    #expect(!controller.borrowedDrag.isActive)
    #expect(abs(list.contentOffset.y - top) < 0.5, "Offset \(list.contentOffset.y), top \(top)")
  }

  /// Review finding: a coast's display link outlived its controller.
  @Test func theDragsLinkEndsWithIt() {
    weak var link: CADisplayLink?
    var drag: TranscriptBorrowedDrag? = TranscriptBorrowedDrag()
    autoreleasepool {
      let made = DisplayLinkTarget.link { _ in }
      drag?.link = made
      link = made
    }
    autoreleasepool { drag = nil }
    #expect(link == nil)
  }
}
