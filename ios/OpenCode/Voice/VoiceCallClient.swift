import Dependencies
import Foundation
import OSLog

nonisolated let voiceLog = AppLog.voice

/// At most one call at a time, like dictation. Starting a call ends any
/// previous one; the control methods address the current call.
nonisolated enum VoiceDelegationCloseReason: String, Equatable, Sendable {
  case superseded
  case coveredByInterimSpeech
  case movedSession
}

nonisolated struct VoiceCallClient: Sendable {
  var start: @Sendable (_ apiKey: String, _ config: RealtimeSessionConfig) async throws -> AsyncThrowingStream<VoiceCallEvent, any Error>
  var completeFunction: @Sendable (_ callID: String, _ output: String) async -> Void
  /// What a delegation's work is doing right now, for its spoken "still
  /// working" line (`VoiceProgressLine`); nil when no named tool is running.
  var noteProgressActivity: @Sendable (_ callID: String, _ activity: String?) async -> Void = { _, _ in }
  /// No spoken "still working" line for this delegation any more (its
  /// delegator gave its own status).
  var stopProgressLine: @Sendable (_ callID: String) async -> Void = { _ in }
  /// Speaks news that belongs to no open delegation (work a delegation
  /// started has finished since, or an interim line): `session.commentary.append`
  /// with no ID.
  var announce: @Sendable (_ sessionID: String?, _ promptIDs: [String], _ text: String) async -> Void = { _, _, _ in }
  /// Drops un-flushed announcements whose every prompt the delegator already
  /// answered.
  var cancelPendingAnnouncements: @Sendable (_ promptIDs: [String]) async -> Void = { _ in }

  func announce(_ text: String) async {
    await announce(nil, [], text)
  }

  func announce(sessionID: String?, promptIDs: [String] = [], _ text: String) async {
    await announce(sessionID, promptIDs, text)
  }
  /// Closes an abandoned or superseded delegation cleanly on the wire without
  /// triggering duplicate speech.
  var closeDelegation: @Sendable (_ callID: String, _ reason: VoiceDelegationCloseReason) async -> Void = { _, _ in }
  /// The call moved to another session. Only the instructions that follow
  /// change; nothing in flight is dropped or cut off.
  var retarget: @Sendable () async -> Void = {}
  var setMuted: @Sendable (Bool) async -> Void
  /// Raise to Talk: route the call to the earpiece while at the ear.
  var setAtEar: @Sendable (Bool) async -> Void = { _ in }
  /// Replaces the live model's instructions (`full`, used for `session.update`
  /// and future `session.start`s) and, on GPT-Live, appends a concise
  /// retarget `delta` (`session.instructions.append`) when provided.
  var updateInstructions: @Sendable (_ full: String, _ delta: String?) async -> Void
  var end: @Sendable () async -> Void
  /// Server Voice: the next round of a delegation GPT-Live runs on its
  /// Responses backend (its tool calls, or its answer).
  var delegatorRound: @Sendable (_ delegationID: String) async -> Result<VoiceDelegator.Response, OpenCodeClientError> = { _ in
    .failure(OpenCodeClientError(message: "The voice call has no delegator."))
  }
  /// Server Voice: tool results for that backend, then a request to continue.
  var submitDelegatorInput: @Sendable (_ delegationID: String, _ input: [VoiceDelegator.InputItem]) async -> Bool = { _, _ in false }
  /// Server Voice: the backend delegator's new instructions, as the screen moves.
  var updateDelegatorInstructions: @Sendable (_ instructions: String) async -> Void = { _ in }
  /// GPT-Live: returns when the user next says words, so a delegator wait
  /// can end and free the voice agent to answer them. Otherwise it returns
  /// only once cancelled.
  var nextUserWords: @Sendable () async -> Void = { await VoiceCallClient.untilCancelled() }

  var delegatorRounds: VoiceDelegatorRounds {
    VoiceDelegatorRounds(next: delegatorRound, submit: submitDelegatorInput)
  }

  static func untilCancelled() async {
    while !Task.isCancelled {
      try? await Task.sleep(for: .seconds(3_600))
    }
  }
}

nonisolated extension VoiceCallClient: DependencyKey {
  static let liveValue: Self = {
#if DEBUG
    if VoiceLabDemo.isEnabled { return VoiceLabDemo.call }
#endif
    let host = VoiceCallHost()
    return Self(
      start: { apiKey, config in
        @Dependency(\.realtime) var realtime
        @Dependency(\.live) var live
        @Dependency(\.geminiLive) var geminiLive
        @Dependency(\.voiceAudio) var voiceAudio
        return try await host.start(
          apiKey: apiKey,
          config: config,
          realtime: realtime,
          live: live,
          gemini: geminiLive,
          audio: voiceAudio
        )
      },
      completeFunction: { callID, output in await host.completeFunction(callID: callID, output: output) },
      noteProgressActivity: { callID, activity in await host.noteProgressActivity(callID: callID, activity: activity) },
      stopProgressLine: { callID in await host.stopProgressLine(callID: callID) },
      announce: { sessionID, promptIDs, text in await host.announce(text, sessionID: sessionID, promptIDs: promptIDs) },
      cancelPendingAnnouncements: { promptIDs in await host.cancelPendingAnnouncements(promptIDs: promptIDs) },
      closeDelegation: { callID, reason in await host.closeDelegation(callID: callID, reason: reason) },
      retarget: { await host.retarget() },
      setMuted: { muted in await host.setMuted(muted) },
      setAtEar: { atEar in await host.setAtEar(atEar) },
      updateInstructions: { full, delta in await host.updateInstructions(full: full, delta: delta) },
      end: { await host.end() },
      delegatorRound: { delegationID in await host.delegatorRound(delegationID: delegationID) },
      submitDelegatorInput: { delegationID, input in await host.submitDelegatorInput(delegationID: delegationID, input: input) },
      updateDelegatorInstructions: { instructions in await host.updateDelegatorInstructions(instructions) },
      nextUserWords: { await host.nextUserWords() }
    )
  }()

  static let testValue = Self(
    start: { _, _ in .finished() },
    completeFunction: { _, _ in },
    closeDelegation: { _, _ in },
    setMuted: { _ in },
    updateInstructions: { _, _ in },
    end: {}
  )
}

nonisolated extension DependencyValues {
  var voiceCall: VoiceCallClient {
    get { self[VoiceCallClient.self] }
    set { self[VoiceCallClient.self] = newValue }
  }
}

/// The time a live call's holds and settles read and sleep on. Tests drive
/// it by hand so a hold never depends on how fast the machine is. Timers
/// sleep until a deadline taken when they're set, so one that starts late
/// still ends on time.
nonisolated struct VoiceCallClock: Sendable {
  var now: @Sendable () -> ContinuousClock.Instant
  var sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void

  static let live = Self(now: { .now }, sleepUntil: { try await Task.sleep(until: $0, clock: .continuous) })

  init(
    now: @escaping @Sendable () -> ContinuousClock.Instant,
    sleepUntil: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void
  ) {
    self.now = now
    self.sleepUntil = sleepUntil
  }

  /// A timer set now for `duration`.
  func deadline(after duration: Duration) -> ContinuousClock.Instant { now() + duration }

  func sleep(until deadline: ContinuousClock.Instant) async throws { try await sleepUntil(deadline) }
}

/// When a call moves to a new voice session. Sessions end at their duration
/// limit, so a long call prepares a seeded replacement ahead of time and
/// swaps at a quiet moment; a dropped socket is replaced the same way.
nonisolated struct VoiceCallTiming: Equatable, Sendable {
  /// Open the replacement this long after a session started.
  var rotateAfter: TimeInterval = 55 * 60
  /// Past this, swap even mid-turn rather than meet the hard limit.
  var forceRotateAfter: TimeInterval = 58 * 60
  /// Pauses before each reconnect attempt after an unexpected close.
  var retryDelays: [TimeInterval] = [0.5, 2.5, 6]
  /// Brief window after `session.delegation.created` for the final input
  /// transcript fragment to land before assembling the delegated prompt.
  var liveDelegationSettle: Duration = .milliseconds(180)
  /// Idle pause after the last `session.output_transcript.delta` before
  /// settling an assistant caption when no audio buffers remain queued.
  var liveTranscriptSettle: Duration = .milliseconds(450)
  /// How long a settled delegation waits for GPT-Live's spoken acknowledgement
  /// ("Checking the upload test.") to finish, to show it in the session as the
  /// voice agent's framing. Measured against the live service
  /// (`scripts/live-delegation-timing.ts`): the acknowledgement starts 0.1–0.6 s
  /// after `session.delegation.created` and finishes 0.5–1.5 s after it, so a
  /// 1 s wait past the settle catches about half; the rest go out with the
  /// user's words as their label rather than holding the request longer.
  var liveAcknowledgementWait: Duration = .seconds(1)
  /// How long after the voice agent says it's acting ("Opening.") on a
  /// request no delegation took the call waits for GPT-Live's delegation
  /// before making it itself (`VoiceActionClaim`). The delegation comes
  /// before its acknowledgement, so this only covers a late event. Zero: off
  /// (the coordinator tests' default).
  var liveUnbackedClaimWait: Duration = .zero
  /// Realtime transcribes a turn after it ends, sometimes after the reply that
  /// delegates it: how long a `delegate` call waits for the user's words.
  var realtimeTranscriptWait: Duration = .seconds(1)
  /// GPT-Live stops speaking the instant it receives any append
  /// (instructions, thinking, or commentary), measured against gpt-live-1,
  /// so appends wait until neither side has spoken for this long. Zero sends
  /// at once (the coordinator tests' default).
  var liveAppendQuiet: Duration = .zero
  /// After the user speaks, a reply is coming even while it's quiet: appends
  /// wait until it starts, or until this long passes without one.
  var liveAppendReplyWait: Duration = .zero
  /// Session context (instructions) has nothing to say, and cutting off the
  /// reply the user is owed costs the turn: held alone, it waits for that
  /// reply to start, up to this long after the user's last words.
  var liveContextReplyHold: Duration = .zero
  /// Maximum time an append may be held while assistant audio is not playing,
  /// so continuous user fragments or background noise cannot hold a completion
  /// notice forever.
  var liveAppendMaxHold: Duration = .zero
  /// Once the user has spoken since a delegation began, how long its answer
  /// may wait behind the voice agent talking without it before it goes out
  /// anyway (and stops that speech).
  var liveAnswerPressedHold: Duration = .zero
  /// A request's own last words can land just after its delegation; words
  /// this long after it are the user asking again.
  var liveAnswerPressedAfter: Duration = .seconds(1)
  /// A result (an announcement, or a delegation's answer) waits for speech
  /// in progress at most this long from when it was ready, then goes out
  /// even if that cuts the speech off. Zero: no limit.
  var liveResultMaxHold: Duration = .zero
  /// The longer limit while the voice agent is speaking a delegation's
  /// answer (or is about to), so a result never cuts the answer off.
  var liveAnswerSpeakingHold: Duration = .zero
  /// After a delegation's answer goes out, how long results wait at most for
  /// the voice agent to start speaking it. An append before it starts can
  /// replace it.
  var liveAnswerStartWait: Duration = .zero
  /// How long the user must have been quiet (no words transcribed and no
  /// voice on the microphone) before anything held for them is sent. Zero:
  /// a brief pause after their last transcript fragment (`liveAppendQuiet`,
  /// at most 450 ms), the coordinator tests' default.
  var liveUserQuietGap: Duration = .zero
  /// Microphone level (`VoiceAudioLevels` scale, 0–1) at which a capture
  /// chunk counts as the user's voice. Zero: the microphone isn't read.
  var liveMicVoiceLevel: Float = 0
  /// The microphone counts as the user talking only while their words were
  /// transcribed this recently, so a noise with no words never holds updates.
  var liveMicVoiceWordWindow: Duration = .seconds(6)
  /// The user talking over the voice agent this long (their voice on the
  /// microphone, with words transcribed over its speech) stops its audio.
  /// Zero: off, full duplex.
  var liveBargeIn: Duration = .zero
  /// The spoken "still working" line while a delegation is out
  /// (`VoiceProgressLine`). Zero `firstAfter`: off, the coordinator tests'
  /// default.
  var liveProgress = VoiceProgressLine.Timing()

  var quietGate: ReplyWatch.QuietGate {
    ReplyWatch.QuietGate(
      quietWindow: liveAppendQuiet,
      replyWait: liveAppendReplyWait,
      maxHold: liveAppendMaxHold,
      userQuietGap: liveUserQuietGap
    )
  }

  static let sessionDelegatorUnbackedClaimWait: Duration = .milliseconds(900)

  static var live: Self {
    var timing = Self()
#if DEBUG
    // The lab's stand-in server can expire sessions in seconds.
    if let value = ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_ROTATE_AFTER"], let seconds = TimeInterval(value) {
      timing = Self(rotateAfter: seconds, forceRotateAfter: seconds * 1.5, retryDelays: [0.5, 1.5, 3])
    }
#endif
    timing.liveAppendQuiet = .milliseconds(900)
    timing.liveAppendReplyWait = .milliseconds(1_500)
    timing.liveContextReplyHold = .seconds(8)
    // No caps: an update waits for a real quiet moment however long that
    // takes (Kit's Oct 30 call: a 5 s cap sent one 1.5 s into a pause in his
    // dictation, and the voice agent talked over him for 9 s).
    timing.liveAppendMaxHold = .zero
    timing.liveUserQuietGap = .milliseconds(Int((VoiceTurnTunables.userQuietGap.value * 1_000).rounded()))
    timing.liveMicVoiceLevel = Float(VoiceTurnTunables.micVoiceLevel.value)
    timing.liveBargeIn = .milliseconds(Int((VoiceTurnTunables.bargeIn.value * 1_000).rounded()))
    timing.liveProgress = VoiceProgressLine.Timing(
      firstAfter: .milliseconds(Int((VoiceProgressTunables.firstAfter.value * 1_000).rounded())),
      quiet: .milliseconds(Int((VoiceProgressTunables.quiet.value * 1_000).rounded())),
      again: .milliseconds(Int((VoiceProgressTunables.again.value * 1_000).rounded()))
    )
    timing.liveAnswerPressedHold = .milliseconds(2_500)
    timing.liveResultMaxHold = .zero
    timing.liveAnswerSpeakingHold = .seconds(15)
    timing.liveAnswerStartWait = .milliseconds(1_200)
    timing.liveUnbackedClaimWait = .milliseconds(1_500)
    return timing
  }

  func rotationDeadlines(openedAt: Date, expiresAt: Date?, defaultLimit: TimeInterval) -> (prepareAt: Date, forceAt: Date) {
    let limit = expiresAt.map { $0.timeIntervalSince(openedAt) } ?? defaultLimit
    // Five minutes' warning to find a quiet moment, two to force it; a short
    // session (the lab's) keeps those margins in proportion.
    return (
      openedAt.addingTimeInterval(min(rotateAfter, limit - min(5 * 60, limit * 0.25))),
      openedAt.addingTimeInterval(min(forceRotateAfter, limit - min(2 * 60, limit * 0.1)))
    )
  }
}
