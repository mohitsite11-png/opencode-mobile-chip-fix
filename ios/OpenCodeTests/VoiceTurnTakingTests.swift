import Testing
@testable import OpenCode

struct VoiceTurnTakingTests {
  @Test func aToolResultWaitsWhileTheUserIsTalking() {
    var turns = VoiceTurnTaking()
    _ = turns.userStartedSpeaking()
    let first = turns.replyRequested()
    let second = turns.replyRequested()
    #expect(!first, "Never start a reply mid-utterance")
    #expect(!second, "A second result joins the same owed reply")
    // Server VAD answers the user's turn; that reply covers the owed results.
    let stopped = turns.userStoppedSpeaking()
    let cancel = turns.responseCreated()
    let timedOut = turns.serverReplyTimedOut()
    let afterDone = turns.responseDone()
    #expect(stopped && !cancel && !timedOut && !afterDone, "No second reply once the server answered")
  }

  @Test func theOwedReplyGoesOutIfTheServerDoesNotAnswerTheTurn() {
    var turns = VoiceTurnTaking()
    _ = turns.userStartedSpeaking()
    _ = turns.replyRequested()
    _ = turns.userStoppedSpeaking()
    let timedOut = turns.serverReplyTimedOut()
    let again = turns.serverReplyTimedOut()
    #expect(timedOut && !again)
  }

  @Test func aResultBetweenTheTurnEndingAndTheServerReplyIsSpokenAfterIt() {
    var turns = VoiceTurnTaking()
    _ = turns.userStartedSpeaking()
    _ = turns.userStoppedSpeaking()
    // The server's reply was committed before this result: it can't cover it.
    let now = turns.replyRequested()
    let cancel = turns.responseCreated()
    let afterDone = turns.responseDone()
    #expect(!now, "Don't race the server's reply already on its way")
    #expect(!cancel)
    #expect(afterDone, "…then speak about the result")
  }

  @Test func backToBackResultsSendOneRequest() {
    var turns = VoiceTurnTaking()
    let first = turns.replyRequested()
    let second = turns.replyRequested()
    #expect(first && !second, "The first request holds the floor until the server confirms")
    let cancel = turns.responseCreated()
    let afterDone = turns.responseDone()
    #expect(!cancel)
    #expect(afterDone, "The second result gets its own reply afterwards")
  }

  @Test func aRequestedReplyCreatedAfterTheUserStartsTalkingIsCancelled() {
    var turns = VoiceTurnTaking()
    _ = turns.replyRequested()
    let bargeIn = turns.userStartedSpeaking()
    #expect(bargeIn == .init(truncateItemID: nil, cancelsResponse: false), "Nothing exists to cancel yet")
    let cancel = turns.responseCreated()
    #expect(cancel, "Server VAD won't interrupt it: cancel it ourselves")
    #expect(turns.replyOwed, "The result stays owed")
    _ = turns.responseDone()
    _ = turns.userStoppedSpeaking()
    let timedOut = turns.serverReplyTimedOut()
    #expect(timedOut)
  }

  @Test func aRejectedRequestStaysOwed() {
    var turns = VoiceTurnTaking()
    _ = turns.replyRequested()
    turns.requestRejected()
    #expect(turns.replyOwed && !turns.responseActive)
  }

  @Test func aResultArrivingMidReplyWaitsForThePlaybackToFinish() {
    var turns = VoiceTurnTaking()
    _ = turns.responseCreated()
    turns.audioEnqueued(itemID: "item_1")
    let now = turns.replyRequested()
    // Generation ends long before the speaker does: still not our turn.
    let afterDone = turns.responseDone()
    let afterDrain = turns.playbackDrained()
    #expect(!now && !afterDone)
    #expect(afterDrain, "Queued, not spoken over the first reply")
  }

  @Test func bargeInTruncatesTheItemStillPlayingAfterItsResponseFinished() {
    var turns = VoiceTurnTaking()
    _ = turns.responseCreated()
    turns.audioEnqueued(itemID: "item_1")
    _ = turns.responseDone()
    let bargeIn = turns.userStartedSpeaking()
    #expect(bargeIn == .init(truncateItemID: "item_1", cancelsResponse: false))
    #expect(!turns.isPlaying)
  }

  @Test func bargeInCancelsAResponseThatHasNotSpokenYet() {
    var turns = VoiceTurnTaking()
    _ = turns.responseCreated()
    let bargeIn = turns.userStartedSpeaking()
    #expect(bargeIn == .init(truncateItemID: nil, cancelsResponse: true))
  }

  @Test func mutingMidSentenceEndsTheTurn() {
    var turns = VoiceTurnTaking()
    _ = turns.userStartedSpeaking()
    _ = turns.replyRequested()
    // The coordinator treats a mute mid-sentence as the end of the turn.
    let stopped = turns.userStoppedSpeaking()
    let timedOut = turns.serverReplyTimedOut()
    #expect(stopped && timedOut)
  }

  @Test func aFreeFloorRepliesAtOnce() {
    var turns = VoiceTurnTaking()
    let now = turns.replyRequested()
    #expect(now && !turns.replyOwed)
  }
}
