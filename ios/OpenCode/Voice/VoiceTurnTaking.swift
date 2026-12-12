import Foundation

/// Who may speak when. The user always preempts the agent, and the agent never
/// starts a reply while the user is mid-utterance or an earlier reply is still
/// playing. Pure bookkeeping, fed by `VoiceCallCoordinator`; the methods that
/// return `Bool` answer whether to send `response.create` now.
///
/// Server VAD fires `speech_started` once per utterance and only interrupts a
/// response that exists at that moment, so a reply created after the user
/// started talking would play straight over them. Tool results therefore wait
/// for the floor, and several waiting results become one reply.
nonisolated struct VoiceTurnTaking: Equatable, Sendable {
  /// How long to wait for server VAD to answer the user's turn before asking
  /// for an owed reply ourselves.
  static let serverReplyGrace: Duration = .milliseconds(1_500)

  private(set) var userSpeaking = false
  /// A response is generating, or one we asked for hasn't been confirmed yet.
  private(set) var responseActive = false
  /// We sent `response.create` and are waiting for `response.created`.
  private(set) var requestInFlight = false
  /// The assistant item whose audio is still playing; it outlives `response.done`.
  private(set) var playingItemID: String?
  private(set) var isPlaying = false
  /// A tool result is waiting for the floor; one reply is owed.
  private(set) var replyOwed = false
  /// The user's turn just ended; server VAD's reply is on its way.
  private(set) var awaitingServerReply = false
  /// That reply was committed after the owed result, so it covers it.
  private var serverReplyCoversOwed = false
  /// A confirmed session can carry a reply. Between sessions owed replies
  /// wait, so nothing is sent to a socket that can't answer.
  private(set) var hasSession: Bool
  /// Another app or call holds the audio: nothing can be heard, so replies
  /// wait for it to come back. Survives a move to a new session.
  private(set) var audioInterrupted = false

  init(hasSession: Bool = true) {
    self.hasSession = hasSession
  }

  var floorIsFree: Bool { !userSpeaking && !responseActive && !isPlaying && !awaitingServerReply && !audioInterrupted }

  /// What a barge-in must undo.
  struct BargeIn: Equatable, Sendable {
    /// Truncate this item to what was heard (it may have finished generating long ago).
    var truncateItemID: String?
    /// Cancel the response still being generated.
    var cancelsResponse: Bool
  }

  /// A tool result was delivered and the model should speak about it.
  mutating func replyRequested() -> Bool {
    replyOwed = true
    // Committed before this result, the reply on its way can't see it.
    serverReplyCoversOwed = false
    return releaseOwedReply()
  }

  mutating func userStartedSpeaking() -> BargeIn {
    userSpeaking = true
    awaitingServerReply = false
    serverReplyCoversOwed = false
    let bargeIn = BargeIn(truncateItemID: isPlaying ? playingItemID : nil, cancelsResponse: responseActive && !requestInFlight)
    isPlaying = false
    playingItemID = nil
    return bargeIn
  }

  /// The user's turn ended (or they muted mid-sentence). Returns true: wait
  /// `serverReplyGrace`, then call `serverReplyTimedOut()`.
  mutating func userStoppedSpeaking() -> Bool {
    guard userSpeaking else { return false }
    userSpeaking = false
    awaitingServerReply = true
    serverReplyCoversOwed = replyOwed
    return true
  }

  /// Server VAD didn't answer the user's turn: the floor is ours again.
  mutating func serverReplyTimedOut() -> Bool {
    guard awaitingServerReply else { return false }
    awaitingServerReply = false
    return releaseOwedReply()
  }

  /// Returns true when the response must be cancelled: it began after the user
  /// started talking, so server VAD won't interrupt it.
  mutating func responseCreated() -> Bool {
    let wasRequested = requestInFlight
    requestInFlight = false
    responseActive = true
    if userSpeaking {
      // Ours crossed the user's first word: it goes, the result stays owed.
      if wasRequested { replyOwed = true }
      return true
    }
    if awaitingServerReply {
      awaitingServerReply = false
      if serverReplyCoversOwed { replyOwed = false }
    }
    serverReplyCoversOwed = false
    return false
  }

  /// The server refused our `response.create` (one was already active).
  mutating func requestRejected() {
    guard requestInFlight else { return }
    requestInFlight = false
    responseActive = false
    replyOwed = true
  }

  mutating func responseDone() -> Bool {
    responseActive = false
    requestInFlight = false
    return releaseOwedReply()
  }

  mutating func audioEnqueued(itemID: String?) {
    isPlaying = true
    if let itemID { playingItemID = itemID }
  }

  mutating func playbackDrained() -> Bool {
    isPlaying = false
    playingItemID = nil
    return releaseOwedReply()
  }

  /// The system took the audio: playback stopped without draining.
  mutating func audioWasInterrupted() {
    isPlaying = false
    playingItemID = nil
    audioInterrupted = true
  }

  /// The audio came back: reply if one is owed and the floor is free.
  mutating func audioResumed() -> Bool {
    audioInterrupted = false
    return releaseOwedReply()
  }

  /// The call moved to a new Realtime session: nothing generating or pending
  /// on the old one exists there, but local playback and owed replies carry
  /// over. A reply cut off mid-generation is owed again.
  mutating func sessionChanged() {
    if responseActive || requestInFlight { replyOwed = true }
    responseActive = false
    requestInFlight = false
    userSpeaking = false
    awaitingServerReply = false
    serverReplyCoversOwed = false
    hasSession = false
  }

  /// The new session confirmed: reply if one is owed and the floor is free.
  mutating func sessionConfirmed() -> Bool {
    hasSession = true
    return releaseOwedReply()
  }

  /// A reply is owed regardless of the floor (the user's turn went unanswered).
  mutating func owe() {
    replyOwed = true
  }

  private mutating func releaseOwedReply() -> Bool {
    guard replyOwed, hasSession, floorIsFree else { return false }
    replyOwed = false
    // Hold the floor until the server confirms, so a second result can't race it.
    responseActive = true
    requestInFlight = true
    return true
  }
}
