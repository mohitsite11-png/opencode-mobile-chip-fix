import Foundation

/// GPT-Live turn-taking, read when a call starts.
nonisolated enum VoiceTurnTunables {
  static let userQuietGap = Tunable<Double>("call.turns.userQuietGap", "Quiet Before Updates (s)", default: 2.0, in: 0.5...5, step: 0.1)
  static let micVoiceLevel = Tunable<Double>("call.turns.micVoiceLevel", "Mic Voice Level", default: 0.35, in: 0.05...0.9, step: 0.05)
  static let bargeIn = Tunable<Double>("call.turns.bargeIn", "Talk-Over Stop (s)", default: 0.6, in: 0...2, step: 0.1)
}

nonisolated extension ReplyWatch {
  /// Pure quiet-gate policy: holds wire commentary while either side is
  /// speaking or a user utterance is awaiting its reply, bounded by `maxHold`
  /// across quiet-but-not-yet-settled waiting. Active assistant speech, the
  /// assistant's post-speech `quietWindow`, and a brief pause after the latest
  /// user transcript delta are always enforced and never counted toward `maxHold`.
  struct QuietGate: Equatable, Sendable {
    var quietWindow: Duration = .zero
    var replyWait: Duration = .zero
    var maxHold: Duration = .zero
    var userPause: Duration = .milliseconds(450)
    /// How long the user must be quiet before anything goes out; zero uses
    /// the brief `userPause`.
    var userQuietGap: Duration = .zero

    private(set) var assistantSpeaking = false
    private(set) var lastAssistantSpeechAt: ContinuousClock.Instant?
    private(set) var lastUserSpeechAt: ContinuousClock.Instant?
    /// When the microphone last heard the user's voice. Transcript fragments
    /// arrive in bursts with gaps of a second or more while someone talks on.
    private(set) var lastUserVoiceAt: ContinuousClock.Instant?
    private(set) var heldSince: ContinuousClock.Instant?
    /// When the voice agent's current run of speech began.
    private(set) var assistantSpeechRunStartedAt: ContinuousClock.Instant?
    private var speakingDurationWhileHeld: Duration = .zero
    private var assistantSpeechStartedAt: ContinuousClock.Instant?

    init(
      quietWindow: Duration = .zero,
      replyWait: Duration = .zero,
      maxHold: Duration = .seconds(5),
      userPause: Duration = .milliseconds(450),
      userQuietGap: Duration = .zero
    ) {
      self.quietWindow = quietWindow
      self.replyWait = replyWait
      self.maxHold = maxHold
      self.userPause = userPause
      self.userQuietGap = userQuietGap
    }

    mutating func noteAssistantSpeaking(_ speaking: Bool, at now: ContinuousClock.Instant) {
      if speaking, !assistantSpeaking { assistantSpeechRunStartedAt = now }
      if speaking {
        if heldSince != nil, assistantSpeechStartedAt == nil {
          assistantSpeechStartedAt = now
        }
      } else if let start = assistantSpeechStartedAt {
        speakingDurationWhileHeld += max(.zero, now - start)
        assistantSpeechStartedAt = nil
      }
      assistantSpeaking = speaking
      lastAssistantSpeechAt = now
    }

    mutating func noteUserSpoke(at now: ContinuousClock.Instant) {
      if let heldSince, let previous = lastUserSpeechAt, now - previous <= quietWindow {
        let segmentStart = max(previous, heldSince)
        if now > segmentStart {
          speakingDurationWhileHeld += now - segmentStart
        }
      }
      lastUserSpeechAt = now
    }

    /// The microphone heard the user's voice: they're still talking, though
    /// no words have been transcribed for it yet.
    mutating func noteUserVoice(at now: ContinuousClock.Instant) {
      lastUserVoiceAt = now
    }

    mutating func noteHeld(at now: ContinuousClock.Instant) {
      guard heldSince == nil else { return }
      heldSince = now
      speakingDurationWhileHeld = .zero
      assistantSpeechStartedAt = assistantSpeaking ? now : nil
    }

    mutating func clearHold() {
      heldSince = nil
      speakingDurationWhileHeld = .zero
      assistantSpeechStartedAt = nil
    }

    func delay(at now: ContinuousClock.Instant) -> Duration? {
      guard quietWindow > .zero else { return nil }
      if assistantSpeaking {
        return quietWindow
      }
      var mandatoryWait = Duration.zero
      if let spoke = lastAssistantSpeechAt {
        mandatoryWait = max(mandatoryWait, quietWindow - (now - spoke))
      }
      if let userWait = userSpeechHold(at: now) {
        mandatoryWait = max(mandatoryWait, userWait)
      }
      var fullWait = mandatoryWait
      if let spoke = lastUserSpeechAt {
        let awaitingReply = lastAssistantSpeechAt.map { spoke > $0 } ?? true
        let window = awaitingReply ? max(replyWait, quietWindow) : quietWindow
        fullWait = max(fullWait, window - (now - spoke))
      }
      if maxHold > .zero, let heldSince {
        let activeAssistantSpeech = assistantSpeechStartedAt.map { max(.zero, now - $0) } ?? .zero
        let quietElapsed = max(.zero, (now - heldSince) - speakingDurationWhileHeld - activeAssistantSpeech)
        let remainingHold = max(.zero, maxHold - quietElapsed)
        fullWait = min(fullWait, max(mandatoryWait, remainingHold))
      }
      return fullWait > .zero ? fullWait : nil
    }

    /// Session context only: like `delay`, and while a reply to the user's
    /// last words is due, until it starts or `replyHold` after those words.
    func contextDelay(at now: ContinuousClock.Instant, replyHold: Duration) -> Duration? {
      let gate = delay(at: now) ?? .zero
      var due = Duration.zero
      if quietWindow > .zero, let spoke = lastUserSpeechAt, lastAssistantSpeechAt.map({ spoke > $0 }) ?? true {
        due = replyHold - (now - spoke)
      }
      let wait = max(gate, due)
      return wait > .zero ? wait : nil
    }

    /// A delegation's own answer is the reply the user is owed, so it never
    /// waits for a reply to start: only for speech in progress and the brief
    /// pauses after it. Held, the voice agent fills the gap from older
    /// results (a call answered "it was cut off" while the full answer sat
    /// here for 23 s). Once the user has asked again (`pressed`), the voice
    /// agent talking without the answer holds it at most `pressedHold` (zero:
    /// no limit) of that talk; the user's own words always hold it.
    func answerDelay(
      at now: ContinuousClock.Instant,
      readyAt: ContinuousClock.Instant,
      pressed: Bool,
      pressedHold: Duration
    ) -> Duration? {
      guard quietWindow > .zero else { return nil }
      let userWait = userSpeechHold(at: now) ?? .zero
      var assistantWait = Duration.zero
      if assistantSpeaking {
        assistantWait = quietWindow
      } else if let spoke = lastAssistantSpeechAt {
        assistantWait = quietWindow - (now - spoke)
      }
      if pressed, pressedHold > .zero, assistantSpeaking {
        let talking = now - max(readyAt, assistantSpeechRunStartedAt ?? readyAt)
        assistantWait = min(assistantWait, max(.zero, pressedHold - talking))
      }
      let wait = max(userWait, assistantWait)
      return wait > .zero ? wait : nil
    }

    /// The user is speaking (their words or voice arrived within
    /// `userQuietGap`, or the brief pause without one): how much longer to
    /// hold, or nil. Nothing caps this.
    func userSpeechHold(at now: ContinuousClock.Instant) -> Duration? {
      guard quietWindow > .zero else { return nil }
      let heard = [lastUserSpeechAt, lastUserVoiceAt].compactMap(\.self).max()
      guard let heard else { return nil }
      let gap = userQuietGap > .zero ? userQuietGap : min(quietWindow, userPause)
      let left = gap - (now - heard)
      return left > .zero ? left : nil
    }

    func holdReason(at now: ContinuousClock.Instant) -> String {
      if assistantSpeaking {
        return "assistant speaking"
      }
      if userSpeechHold(at: now) != nil {
        return "user speaking"
      }
      if let spoke = lastAssistantSpeechAt, now - spoke < quietWindow {
        return "assistant finished speaking"
      }
      return "waiting after user speech"
    }
  }
}
