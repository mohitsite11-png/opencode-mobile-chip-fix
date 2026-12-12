import CoreGraphics
import Testing
@testable import OpenCode

/// Holding the mic: progress toward lock (up) and cancel (left) follows the
/// finger wherever it goes; the leading target arms at its line, with
/// hysteresis on the way back and no axis latch.
struct DictationHoldTrackerTests {
  private func track(_ points: [(CGFloat, CGFloat)]) -> DictationHoldTracker {
    var tracker = DictationHoldTracker()
    for (x, y) in points { tracker.update(CGSize(width: x, height: y)) }
    return tracker
  }

  /// Every armed state along a path, in order, without repeats.
  private func arms(_ points: [(CGFloat, CGFloat)]) -> [DictationHoldTracker.Arm?] {
    var tracker = DictationHoldTracker()
    var seen: [DictationHoldTracker.Arm?] = [nil]
    for (x, y) in points {
      tracker.update(CGSize(width: x, height: y))
      if seen.last! != tracker.armed { seen.append(tracker.armed) }
    }
    return seen
  }

  @Test func slidingUpArmsLockAt56Points() {
    #expect(track([(0, -20), (0, -55)]).armed == nil)
    #expect(track([(0, -20), (0, -56)]).armed == .lock)
  }

  @Test func slidingLeftArmsCancelAt96Points() {
    #expect(track([(-20, 0), (-95, 0)]).armed == nil)
    #expect(track([(-20, 0), (-96, 0)]).armed == .cancel)
  }

  @Test func eachDisarmsNinePointsShortOfItsLine() {
    #expect(track([(0, -60), (0, -48)]).armed == .lock)
    #expect(track([(0, -60), (0, -46)]).armed == nil)
    #expect(track([(-100, 0), (-88, 0)]).armed == .cancel)
    #expect(track([(-100, 0), (-86, 0)]).armed == nil)
  }

  /// One drag: past cancel, then up past lock, without returning to the start.
  @Test func oneDragSwingsFromCancelToLock() {
    let path = [(-40, 0), (-100, 0), (-100, -20), (-90, -50), (-70, -80), (-40, -100)].map { (CGFloat($0.0), CGFloat($0.1)) }
    #expect(arms(path) == [nil, .cancel, .lock], "Cancel hands straight over to lock")
    #expect(track(path).armed == .lock)
  }

  @Test func andBackFromLockToCancel() {
    let path = [(0, -70), (-40, -70), (-90, -40), (-110, -10)].map { (CGFloat($0.0), CGFloat($0.1)) }
    #expect(arms(path).last! == .cancel)
    #expect(arms(path).contains(.lock))
  }

  /// Reversing toward the start disarms; coming back out re-arms.
  @Test func reversingDisarmsAndReArms() {
    #expect(arms([(0, -60), (0, -20), (0, -60)]) == [nil, .lock, nil, .lock])
    #expect(arms([(-100, 0), (-40, 0), (-100, 0)]) == [nil, .cancel, nil, .cancel])
  }

  /// The leading target wins a diagonal; none arms until one reaches its line.
  @Test func theLeadingTargetWinsADiagonal() {
    #expect(track([(-60, -60)]).armed == .lock)
    #expect(track([(-120, -40)]).armed == .cancel)
    #expect(track([(-40, -40)]).armed == nil)
  }

  /// A finger trembling on a line or on the boundary between the two arms
  /// once and stays put.
  @Test func jitterAtABoundaryNeverFlickers() {
    let onTheLockLine = (0..<20).map { (CGFloat(0), CGFloat($0 % 2 == 0 ? -56 : -52)) }
    #expect(arms(onTheLockLine) == [nil, .lock])
    // Both past their lines, near equal progress (lock 1.43, cancel 1.40–1.50).
    let betweenThem = (0..<20).map { (CGFloat($0 % 2 == 0 ? -134 : -144), CGFloat(-80)) }
    #expect(arms(betweenThem).count == 2)
  }

  /// Feedback blends between the targets near 45° instead of switching.
  @Test func feedbackBlendsAroundTheDiagonal() {
    #expect(DictationHoldTracker.weights(CGSize(width: 0, height: -50)).lock == 1)
    #expect(DictationHoldTracker.weights(CGSize(width: -50, height: 0)).cancel == 1)
    let diagonal = DictationHoldTracker.weights(CGSize(width: -50, height: -50))
    #expect(abs(diagonal.lock - 0.5) < 0.01)
    let nearUp = DictationHoldTracker.weights(CGSize(width: -30, height: -50)).lock
    #expect(nearUp > 0.5 && nearUp < 1)
  }

  @Test func onlyShortStillPressesAreTaps() {
    #expect(track([(2, 3)]).isTap(after: 0.2))
    #expect(!track([(2, 3)]).isTap(after: 0.31))
    #expect(!track([(12, 0), (2, 0)]).isTap(after: 0.2))
    #expect(!track([(0, -20), (0, -60)]).isTap(after: 0.2))
  }

  /// The system taking the touch (Control Center, a call banner, another
  /// finger, a scroll view, the app leaving) is not a lift, whenever it comes.
  @Test func aCancelledTouchIsNeverATapOrARelease() {
    let still = track([(2, 3)])
    #expect(still.ending(after: 0.1, cancelled: true) == .interrupted)
    #expect(still.ending(after: 1.2, cancelled: true) == .interrupted)
    #expect(track([(0, -20), (0, -60)]).ending(after: 1.2, cancelled: true) == .interrupted)
    #expect(still.ending(after: 0.1, cancelled: false) == .tap)
    #expect(still.ending(after: 1.2, cancelled: false) == .release)
  }

  /// What one recording's hold showed never carries into the next: the
  /// second starts at the mic's size, with no lock target or chevrons.
  @Test func aSecondDictationStartsWithNoCircleOrGuides() {
    var visuals = DictationHoldVisuals()
    // The first: held long enough to grow, then slid up to lock.
    visuals.begin()
    visuals.showsGuides = true
    for start in [false, true] {
      var next = visuals
      // Ended (the bar left), or a new press began without an end between.
      if start { next.begin() } else { next.end() }
      let pose = DictationBarPose(
        hold: .init(text: ""),
        phase: .preparing,
        drag: DictationDrag(),
        reducedMotion: false,
        visuals: next
      )
      #expect(!pose.guidesShown, "start: \(start)")
      #expect(!pose.showsGrownCircle, "start: \(start)")
    }
  }

  /// Switching sessions or drafts while the dictation bar is fading out (or
  /// when an answer dictation is dropped on switch) immediately hides the
  /// previous session's leaving hold and folded-composer state on the new
  /// `taskIdentity`, whereas a carried dictation keeps its hold.
  @Test func dictationHoldRetentionDropsLeavingHoldAcrossSessionAndDraftSwitches() {
    let firstIdentity = SessionFeature.State.TaskIdentity(serverID: "srv", visit: 1, sessionID: "ses_1")
    let secondIdentity = SessionFeature.State.TaskIdentity(serverID: "srv", visit: 2, sessionID: "ses_2")
    let hold = SessionFeature.State.DictationHold(text: "Dictated on session 1", isLocked: true)

    var retention = DictationHoldRetention()
    #expect(retention.identity == nil)
    #expect(retention.settledRecording(recording: false, for: firstIdentity) == false)

    // First press on a freshly mounted SessionView (identity == nil) adopts
    // firstIdentity while keeping settledRecording == false so the 0.28s
    // composer-controls fade task runs instead of jumping to true on frame 0.
    retention.holdChanged(to: hold, identity: firstIdentity, recording: true)
    #expect(retention.identity == firstIdentity)
    #expect(retention.settledRecording(recording: true, for: firstIdentity) == false)
    retention.settledRecording = true
    // Dictation ends on session 1: leavingHold stays while its bar fades out.
    retention.holdChanged(to: nil, identity: firstIdentity, recording: false)
    #expect(retention.shownHold(active: nil, for: firstIdentity) == hold)
    #expect(retention.settledRecording(recording: false, for: firstIdentity) == true)

    // Switching to session 2 before the 220ms fade finishes never shows session 1's bar.
    #expect(retention.shownHold(active: nil, for: secondIdentity) == nil)
    #expect(retention.leavingHold(for: secondIdentity) == nil)
    #expect(retention.settledRecording(recording: false, for: secondIdentity) == false)

    retention.syncIdentity(secondIdentity, activeHold: nil, recording: false)
    #expect(retention.leavingHold == nil)
    #expect(retention.settledRecording == false)

    // When a recording is carried onto session 2, its adopted hold is shown and retained.
    let carriedHold = SessionFeature.State.DictationHold(text: "Carried to session 2", isLocked: true)
    let thirdIdentity = SessionFeature.State.TaskIdentity(serverID: "srv", visit: 3, sessionID: "ses_3")
    retention.syncIdentity(thirdIdentity, activeHold: carriedHold, recording: true)
    #expect(retention.shownHold(active: carriedHold, for: thirdIdentity) == carriedHold)
    #expect(retention.settledRecording(recording: true, for: thirdIdentity) == true)
  }
}

/// The mic's press reports each ending once, including when the mic's view
/// goes away mid-press and UIKit reports nothing more.
@MainActor
struct MicPressTests {
  private final class Events {
    var log: [String] = []
  }

  private func press(_ events: Events) -> MicPress {
    MicPress(callbacks: MicPressCallbacks(
      onBegan: { events.log.append("began") },
      onDrag: { _ in },
      onArmed: { _ in },
      onReleased: { events.log.append("released") },
      onLocked: { events.log.append("locked") },
      onInterrupted: { events.log.append("interrupted") }
    ))
  }

  @Test func aPressTornDownMidHoldEndsAsAnInterruption() async {
    let events = Events()
    var held: MicPress? = press(events)
    held?.began(at: ProcessInfo.processInfo.systemUptime)
    held = nil
    await Task.yield()
    #expect(events.log == ["began", "interrupted"])
  }

  @Test func aFinishedPressTornDownReportsNothingMore() async {
    let events = Events()
    var tapped: MicPress? = press(events)
    tapped?.began(at: ProcessInfo.processInfo.systemUptime)
    tapped?.ended(after: 0.05, cancelled: false)
    tapped = nil
    await Task.yield()
    #expect(events.log == ["began", "locked"])
  }

  @Test func aHeldReleaseAndASystemCancelEndOnce() {
    let events = Events()
    let held = press(events)
    held.began(at: ProcessInfo.processInfo.systemUptime)
    held.ended(after: 1, cancelled: false)
    held.ended(after: 1, cancelled: true)
    held.began(at: ProcessInfo.processInfo.systemUptime)
    held.ended(after: 1, cancelled: true)
    #expect(events.log == ["began", "released", "began", "interrupted"])
  }
}
