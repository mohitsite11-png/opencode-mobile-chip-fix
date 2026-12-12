import ComposableArchitecture
import CoreGraphics
import QuartzCore
import Testing
@testable import OpenCode

/// Bottom chrome moves as one (docs/transcript.md): the list rides the
/// composer's drawn top on its way to a new height.
struct BottomChromeTests {
  @Test func ridesWhereTheComposerIsDrawnOnItsWay() {
    // Shrinking 180 → 100 (an attachment removed, the dictation fold).
    #expect(BottomChrome.ride(placed: 150, from: 180, to: 100) == 150)
    // Growing 100 → 180 (Transcribe, cancel, an attachment added).
    #expect(BottomChrome.ride(placed: 120, from: 100, to: 180) == 120)
  }

  @Test func anOvershootRidesToTheTarget() {
    #expect(BottomChrome.ride(placed: 96, from: 180, to: 100) == 100)
    #expect(BottomChrome.ride(placed: 190, from: 100, to: 180) == 180)
  }

  @Test func ignoresAComposerDrawnElsewhere() {
    // Moving away from the target, or nowhere to go.
    #expect(BottomChrome.ride(placed: 200, from: 180, to: 100) == nil)
    #expect(BottomChrome.ride(placed: 90, from: 100, to: 180) == nil)
    #expect(BottomChrome.ride(placed: 140, from: 100, to: 100.2) == nil)
  }
}

/// A New Session draft's composer collapsing (146 → 96 pt) while the session
/// it became settles in: the reader at the end rides each drawn height in the
/// same call, with no settle spring or pin to catch up after
/// a hitch.
@MainActor
@Suite(.serialized)
struct BottomChromeRideTests {
  @Test func aCollapsingComposerCarriesTheSettlingEndInTheSameFrame() throws {
    let clock = TestMotionClock()
    let (controller, _, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "draft-collapse", reduceMotion: false)
    }
    defer { window.isHidden = true }
    controller.stopBottomSpring()
    controller.hasLaidOutContent = true
    controller.updateComposerHeight(146)
    controller.applyBottomInset()
    controller.stopBottomSpring()
    controller.moveOffset(to: controller.contentOffsetBounds.upperBound)
    controller.arrivalsGlideAfter = CACurrentMediaTime() + 10
    controller.targetComposerHeight = 96
    // Drawn heights, the third after four dropped frames.
    for height: CGFloat in [141.2, 131.1, 113.2, 100, 96] {
      let before = list.contentOffset.y
      controller.updateComposerHeight(height)
      #expect(abs(list.contentOffset.y - controller.contentOffsetBounds.upperBound) < 0.5)
      #expect(list.contentOffset.y < before)
      #expect(controller.bottomSpring == nil)
    }
  }

  /// Timeline motion audit (keyboard-steer f1149): the composer collapsing
  /// after a steering send while the follower glides to the new end. Held,
  /// the glide passed the shrunken end and drifted back down for 14 frames,
  /// turning Working back; ridden, the rows come down with the composer.
  @Test func aComposerCollapsingUnderAGlideRidesItDown() throws {
    let clock = TestMotionClock()
    let (controller, _, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "glide-collapse", count: 30, reduceMotion: false)
    }
    defer { window.isHidden = true }
    controller.stopBottomSpring()
    controller.hasLaidOutContent = true
    controller.updateComposerHeight(146)
    controller.applyBottomInset()
    controller.stopBottomSpring()
    controller.arrivalsGlideAfter = 0
    controller.moveOffset(to: controller.contentOffsetBounds.upperBound - 24)
    let frames = MotionFrameSampler(controller, list, clock: clock)
    controller.springToBottom(kind: .arrival)
    controller.targetComposerHeight = 96
    var passed: CGFloat = 0
    for height: CGFloat in [146, 141.2, 131.1, 113.2, 100, 96] {
      // A send's flight in the air: the inset lands on the next turn of the
      // run loop (`applyBottomInset`), not ridden in the composer's call.
      controller.composerHeight = height
      controller.applyBottomInset()
      frames.stepFrame()
      passed = max(passed, list.contentOffset.y - controller.contentOffsetBounds.upperBound)
    }
    while frames.stepFrame() {
      passed = max(passed, list.contentOffset.y - controller.contentOffsetBounds.upperBound)
    }
    #expect(passed < 0.5, "The glide passed the end by \(passed) pt")
    #expect(abs(list.contentOffset.y - controller.contentOffsetBounds.upperBound) < 0.5)
  }
}
