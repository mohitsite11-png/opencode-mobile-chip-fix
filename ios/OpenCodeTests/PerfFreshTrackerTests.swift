import Dispatch
import Testing
@testable import OpenCode

/// `PerfFreshTracker`: a snapshot counts as on screen only once a transcript
/// on screen reports a configuration of that revision rendered, at the next
/// frame, however many frames that takes.
struct PerfFreshTrackerTests {
  private let session = "ses_a"
  private let transcript = 1

  /// A transcript on screen with rows of `session` laid out from `revision`.
  private func showing(revision: Int? = nil) -> PerfFreshTracker {
    var tracker = PerfFreshTracker()
    tracker.appeared(token: transcript)
    tracker.rowsShown(session, token: transcript)
    tracker.rendered(session, revision: revision, token: transcript)
    return tracker
  }

  @Test func aChangedSnapshotWaitsForItsDelayedUpdate() {
    var tracker = showing()
    let revision = tracker.applied(session, at: .now())
    #expect(tracker.isWaiting)
    // The transcript's update is held back well past a few frames: the
    // cached rows it shows don't count.
    for _ in 0..<10 { #expect(tracker.nextFrame().isEmpty) }
    tracker.rendered(session, revision: revision, token: transcript)
    #expect(tracker.nextFrame().map(\.sessionID) == [session])
    #expect(!tracker.isWaiting)
  }

  @Test func anUpdateCarryingAnOlderRevisionDoesNotCount() {
    var tracker = showing()
    let first = tracker.applied(session, at: .now())
    tracker.rendered(session, revision: first, token: transcript)
    let second = tracker.applied(session, at: .now())
    tracker.rendered(session, revision: first, token: transcript)
    #expect(tracker.nextFrame().isEmpty)
    tracker.rendered(session, revision: nil, token: transcript)
    #expect(tracker.nextFrame().isEmpty)
    tracker.rendered(session, revision: second, token: transcript)
    #expect(tracker.nextFrame().map(\.sessionID) == [session])
  }

  @Test func aTranscriptOffScreenOrWithoutRowsDoesNotCount() {
    var tracker = showing()
    let revision = tracker.applied(session, at: .now())
    tracker.rendered(session, revision: revision, token: transcript)
    tracker.disappeared(token: transcript)
    #expect(!tracker.isWaiting)
    #expect(tracker.nextFrame().isEmpty)
    tracker.appeared(token: transcript)
    tracker.rowsHidden(token: transcript)
    #expect(tracker.nextFrame().isEmpty)
    tracker.rowsShown(session, token: transcript)
    #expect(tracker.nextFrame().map(\.sessionID) == [session])
  }

  @Test func theLastTranscriptToAppearIsInFront() {
    var tracker = showing()
    tracker.appeared(token: 2)
    tracker.rowsShown("ses_child", token: 2)
    #expect(tracker.activeSessionID == "ses_child")
    tracker.disappeared(token: 2)
    #expect(tracker.activeSessionID == session)
    tracker.released(token: transcript)
    #expect(tracker.activeSessionID == nil)
  }
}
