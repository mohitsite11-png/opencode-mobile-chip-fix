import Dependencies
import Foundation

/// Full-duplex GPT-Live coordinator (`wss://api.openai.com/v1/live/sessions`).
/// Produces the same `VoiceCallEvent` stream as `VoiceCallCoordinator`, while
/// speaking GPT-Live's continuous audio stream, client delegations, context
/// appends (`thinking`, `commentary`, `instructions`), input muting, and
/// `session.input`-seeded session rotation/recovery.
actor LiveCallCoordinator: VoiceSessionCoordinator {
  typealias Connection = LiveConnection

  struct Utterance: Equatable {
    var id: String
    var rawText: String
    var startMilliseconds: Int?
    var endMilliseconds: Int?
    var delegated = false
    /// For a reply: when the user last said words before it started. Only
    /// those can be what it answers or claims to act on.
    var userWordsBefore: ContinuousClock.Instant? = nil
  }

  /// A settled delegation waiting for the voice agent's spoken acknowledgement.
  struct Acknowledgement {
    /// `offset_ms` of the delegation: the acknowledgement starts at or after it.
    var offset: Int?
    var settledAt: ContinuousClock.Instant
    /// The assistant utterance that acknowledges it, once one has started.
    var utteranceID: String?
    var deadline: Task<Void, Never>?
  }

  /// Open or detached delegation waiting on `completeFunction` or `closeDelegation`.
  struct DelegationRecord: Equatable {
    /// Active socket ID when created on GPT-Live (`nil` when client-minted or detached across a connection change).
    var socketID: Int?
    /// Spoken claim when client-minted (`client_claim_N`).
    var claim: String?
    /// When the delegation's request settled, so its answer knows whether the user spoke again since.
    var delegatedAt: ContinuousClock.Instant?
  }

  typealias PendingAppend = LiveOutboundItem

  let timing: VoiceCallTiming
  let clock: VoiceCallClock
  let diagnostics: DiagnosticsRecorder
  var lifecycle = VoiceSessionLifecycle<LiveConnection, PendingAppend>()
  var defaultSessionLimit: TimeInterval { 120 * 60 }
  var defaultDiagnosticDomain: String { "LiveClient" }
  var expiredDiagnosticDomain: String { "OpenAILive" }
  var hasActiveDelegations: Bool {
    !delegations.isEmpty
      || !pendingDelegationTasks.isEmpty
      || !acknowledgements.isEmpty
      || !serverDelegationIDs.isEmpty
      || !serverDelegations.isEmpty
  }
  var canSwapToStandby: Bool {
    !assistantAudioPlaying
      && currentAssistantUtterance == nil
      && !audioInterrupted
      && !hasActiveDelegations
  }

  /// One sender at a time on the socket, first come first served: a batch
  /// (an answer's chunks, held appends, results) goes out whole, in order,
  /// even when a send suspends, so nothing ever lands between its parts.
  /// Unlike the speech gate, no limit lifts it. Whoever gets it checks the
  /// speech gate again, since someone may have started talking meanwhile,
  /// and holds the slot only across the sends themselves.
  var sendSlotTaken = false
  var sendSlotWaiters: [(id: Int, continuation: CheckedContinuation<Bool, Never>)] = []
  var nextSendSlotWaiter = 0
  var outbound = LiveOutboundQueue()
  var outboundFlushTask: Task<Void, Never>?
  var outboundFlushGeneration = 0

  private var apiKey = ""
  var live: LiveClient?
  var config: LiveSessionConfig?
  var nextEventNumber = 0
  private var isMuted = false
  private var muteKeepAliveTask: Task<Void, Never>?

  var nextUserUtteranceNumber = 1
  var nextAssistantUtteranceNumber = 1
  var currentUserUtterance: Utterance?
  var currentAssistantUtterance: Utterance?
  var assistantSettleTask: Task<Void, Never>?
  var pendingDelegationTasks: [String: Task<Void, Never>] = [:]
  var delegationOffsets: [String: Int] = [:]
  var acknowledgements: [String: Acknowledgement] = [:]
  /// `retarget()` ran ahead of the instructions it pairs with.
  var movedSinceInstructions = false
  var assistantAudioPlaying = false
  /// Milliseconds of quiet after speech that still play, so pauses between
  /// words survive while the stream's long silences are skipped.
  var speechAudioHangover = 0
  static let speechHangoverMilliseconds = 300
  var audioInterrupted = false
  /// The current run of the user's voice on the microphone: when it began
  /// and when it was last heard (`noteMicLevel`).
  var micVoiceStartedAt: ContinuousClock.Instant?
  var micVoiceLastAt: ContinuousClock.Instant?
  /// The user talked over the voice agent and its audio was stopped
  /// (`yieldToUser`): the rest of that speech is dropped until the stream
  /// goes quiet, with how long it has been quiet so far.
  var droppingAssistantSpeech = false
  var droppedQuietMilliseconds = 0
  static let micVoiceGapTolerance: Duration = .milliseconds(250)
  static let droppedSpeechEndsAfterMilliseconds = 500
  /// Pure quiet-gate policy holding wire appends until neither side is speaking.
  var quietGate: ReplyWatch.QuietGate
  /// Each delegation still out, for its spoken "still working" line
  /// (`VoiceProgressLine`), and the timer waiting for that line.
  var progressLines: [String: VoiceProgressLine.Tracker] = [:]
  var progressTasks: [String: Task<Void, Never>] = [:]
  var lastCommentarySentAt: ContinuousClock.Instant?

  var history = VoiceTurnHistory()
  /// Results the voice agent was given, for seeding a replacement session.
  var results = VoiceResultRecord()
  var seenDelegationIDs: Set<String> = []
  var delegations: [String: DelegationRecord] = [:]
  var serverDelegationSettledAt: [String: ContinuousClock.Instant] = [:]
  var openDelegations: Set<String> {
    guard let socketID = active?.id else { return [] }
    return Set(delegations.compactMap { $0.value.socketID == socketID ? $0.key : nil })
  }
  /// When the latest delegation's request settled, so answers know whether the
  /// user has asked again since.
  var lastDelegatedAt: ContinuousClock.Instant?
  /// When the user last said words, not just a tag ("[gasp").
  var lastUserWordsAt: ContinuousClock.Instant?
  /// Delegator waits that end when the user next says words (`nextUserWords`).
  var userWordWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
  /// The voice agent speaking a delegation's answer, which results don't cut
  /// off: sent and not started yet (for `liveAnswerStartWait`), being spoken,
  /// or paused for less than `liveAppendQuiet` mid-answer, each with when it
  /// was sent (`liveAnswerSpeakingHold` counts from then). Nil otherwise, so
  /// later speech isn't taken for it.
  var answerSpeech: AnswerSpeech?

  enum AnswerSpeech: Equatable {
    case awaiting(since: ContinuousClock.Instant)
    case speaking(sentAt: ContinuousClock.Instant)
    case paused(at: ContinuousClock.Instant, sentAt: ContinuousClock.Instant)
  }
  /// When GPT-Live last created a delegation (or the call made one for it).
  var lastDelegationCreatedAt: ContinuousClock.Instant?
  /// Waiting to see whether a claim ("Opening.") gets its delegation.
  var unbackedClaimTask: Task<Void, Never>?
  var unbackedOutcomeTask: Task<Void, Never>?
  var verifiedUtteranceIDs: Set<String> = []
  var nextClientDelegationNumber = 1
  /// Server Voice: delegations GPT-Live runs on its Responses backend, from
  /// creation until the call answers them (`completeFunction`).
  var serverDelegationIDs: Set<String> = []
  /// Their backend rounds while the session they belong to lasts: the phone
  /// runs each round's tool calls and returns the results.
  var serverDelegations: [String: ServerDelegation] = [:]

  struct ServerDelegation {
    var socketID: Int
    var calls: [VoiceDelegator.ToolCall] = []
    var text: [String] = []
    var rounds: [Result<VoiceDelegator.Response, OpenCodeClientError>] = []
    var waiter: CheckedContinuation<Result<VoiceDelegator.Response, OpenCodeClientError>, Never>?
  }

  var delegatesToResponses: Bool {
    if case .responses = config?.delegation { true } else { false }
  }

  init(
    timing: VoiceCallTiming = .live,
    clock: VoiceCallClock = .live,
    diagnostics: DiagnosticsRecorder = .shared,
    callLogMarker: (@Sendable (String) -> Void)? = nil
  ) {
    @Dependency(\.voiceCallLog) var voiceCallLog
    self.timing = timing
    self.clock = clock
    self.diagnostics = diagnostics
    self.quietGate = timing.quietGate
    self.voiceCallLog = voiceCallLog
    self.callLogMarker = callLogMarker ?? { voiceCallLog.noteCurrent(.marker, $0) }
  }

  let voiceCallLog: VoiceCallLogClient
  /// A marker on the open call's log.
  let callLogMarker: @Sendable (String) -> Void

  func start(
    apiKey: String,
    config: LiveSessionConfig,
    live: LiveClient,
    audio audioClient: VoiceAudioClient
  ) async throws -> AsyncThrowingStream<VoiceCallEvent, any Error> {
    guard !finished, !Task.isCancelled else { throw CancellationError() }
    self.apiKey = apiKey
    self.live = live
    self.config = config
    self.atEar = config.isAtEar
    let initialAtEar = self.atEar
    // The audio engine and the session start together: neither needs the
    // other until the session has started, and in series they added up.
    async let startedAudio: Result<VoiceAudioSession, any Error> = {
      do { return .success(try await audioClient.start(atEar: initialAtEar)) } catch { return .failure(error) }
    }()
    let socket: Socket
    do {
      socket = try await open(seeded: false)
    } catch {
      if case let .success(audio) = await startedAudio { await audio.stop() }
      throw error
    }
    // Active at once, so its session.started is handled even if it beats
    // the audio engine; the audio joins when it's ready.
    active = socket
    switch await startedAudio {
    case let .success(audio):
      guard !finished, !Task.isCancelled else {
        await audio.stop()
        active = nil
        await discard(socket)
        throw CancellationError()
      }
      self.audio = audio
      if self.atEar != initialAtEar {
        await audio.setAtEar(self.atEar)
      }
      if hasConnected { await audio.noteConnected() }
    case let .failure(error):
      active = nil
      await discard(socket)
      throw error
    }

    guard let audio else { throw CancellationError() }
    return makeEventStream(audio: audio, yieldConnectedIfReady: true)
  }

  // MARK: Responses delegation (Server Voice)

  /// One event from a Responses delegation's backend. A finished response is
  /// a round: its tool calls for the phone to run, or the answer, which
  /// GPT-Live is handed and speaks itself.
  func handleResponseEvent(delegationID: String?, _ event: LiveResponseEvent) {
    // Uncorrelated events can only belong to the one running.
    let id = delegationID ?? (serverDelegations.count == 1 ? serverDelegations.keys.first : nil)
    guard let id, serverDelegations[id] != nil else { return }
    switch event {
    case let .functionCall(call):
      serverDelegations[id]?.calls.append(call)
    case let .message(text):
      serverDelegations[id]?.text.append(text)
    case let .finished(responseID, status, error):
      guard var entry = serverDelegations[id] else { return }
      let response = VoiceDelegator.Response(id: responseID ?? "", calls: entry.calls, text: entry.text.joined(separator: " "))
      entry.calls = []
      entry.text = []
      serverDelegations[id] = entry
      guard status == "completed" else {
        voiceLog.notice("GPT-Live delegator response \(status)")
        deliverRound(id, .failure(OpenCodeClientError(message: error ?? "The delegator stopped (\(status)).")))
        return
      }
      if response.calls.isEmpty {
        // The voice agent has the answer now: results don't cut it off, and
        // a "still working" line would come after it.
        stopProgressLine(id)
        noteAnswerDelivered()
      }
      deliverRound(id, .success(response))
    case .created, .ignored:
      break
    }
  }

  private func deliverRound(_ id: String, _ round: Result<VoiceDelegator.Response, OpenCodeClientError>) {
    if let waiter = serverDelegations[id]?.waiter {
      serverDelegations[id]?.waiter = nil
      waiter.resume(returning: round)
    } else {
      serverDelegations[id]?.rounds.append(round)
    }
  }

  /// The delegation's next backend round, waiting for it to finish.
  func delegatorRound(delegationID id: String) async -> Result<VoiceDelegator.Response, OpenCodeClientError> {
    guard !finished, var entry = serverDelegations[id], entry.waiter == nil else {
      return .failure(OpenCodeClientError(message: "That request’s voice connection closed."))
    }
    if !entry.rounds.isEmpty {
      let round = entry.rounds.removeFirst()
      serverDelegations[id] = entry
      return round
    }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if Task.isCancelled || finished || serverDelegations[id] == nil {
          continuation.resume(returning: .failure(OpenCodeClientError(message: "Cancelled")))
        } else {
          serverDelegations[id]?.waiter = continuation
        }
      }
    } onCancel: {
      Task { await self.stopWaitingForRound(id) }
    }
  }

  /// Returns when the user next says words (not just a tag), or once the
  /// caller is cancelled. GPT-Live takes no new turn while a delegation is
  /// open, so a delegator wait gives way to the user.
  func nextUserWords() async {
    let id = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if Task.isCancelled {
          continuation.resume()
        } else {
          userWordWaiters[id] = continuation
        }
      }
    } onCancel: {
      Task { await self.stopWaitingForUserWords(id) }
    }
  }

  private func stopWaitingForUserWords(_ id: UUID) {
    userWordWaiters.removeValue(forKey: id)?.resume()
  }

  func resumeUserWordWaiters() {
    let waiters = userWordWaiters.values
    userWordWaiters.removeAll()
    for waiter in waiters { waiter.resume() }
  }

  private func stopWaitingForRound(_ id: String) {
    guard let waiter = serverDelegations[id]?.waiter else { return }
    serverDelegations[id]?.waiter = nil
    waiter.resume(returning: .failure(OpenCodeClientError(message: "Cancelled")))
  }

  /// Tool results for the backend, then `response.create`: appending alone
  /// doesn't resume it. They go straight out: they reach the backend, not
  /// the voice agent, so they never cut anyone off.
  func submitDelegatorInput(delegationID id: String, input: [VoiceDelegator.InputItem]) async -> Bool {
    guard let entry = serverDelegations[id], let socket = active, socket.id == entry.socketID, socket.ready else { return false }
    do {
      for item in input {
        try await socket.connection.sendControl(.responseItemCreate(eventID: nextEventID("item"), item: item.liveItem), named: "live.response_item_create")
      }
      try await socket.connection.sendControl(.responseCreate(eventID: nextEventID("continue")), named: "live.response_create")
      return true
    } catch {
      voiceLog.notice("GPT-Live delegator results not sent")
      return false
    }
  }

  /// What the app shows changed: the backend's instructions follow, on this
  /// session and any later one.
  func updateDelegatorInstructions(_ instructions: String) async {
    guard var config, case var .responses(backend) = config.delegation, backend.instructions != instructions else { return }
    backend.instructions = instructions
    config.delegation = .responses(backend)
    self.config = config
    for socket in [active, standby].compactMap({ $0 }) where socket.ready {
      await socket.connection.sendControlIfPossible(.updateDelegatorInstructions(eventID: nextEventID("delegator"), instructions: instructions), named: "live.delegator_instructions")
    }
  }

  /// No more rounds for this delegation: a wait gives up with `reason`.
  func endServerDelegation(_ id: String, _ reason: String) {
    stopProgressLine(id)
    guard let entry = serverDelegations.removeValue(forKey: id) else { return }
    entry.waiter?.resume(returning: .failure(OpenCodeClientError(message: reason)))
  }

  func setMuted(_ muted: Bool) async {
    isMuted = muted
    await audio?.setMuted(muted)
    updateMuteKeepAlive()
    guard let socket = active, socket.ready, socket.attached else { return }
    let eventID = nextEventID(muted ? "mute" : "unmute")
    await socket.connection.sendControlIfPossible(muted ? .mute(eventID: eventID) : .unmute(eventID: eventID), named: "live.mute_state")
  }

  func updateInstructions(full: String, delta: String? = nil) async {
    guard var config else { return }
    config.instructions = full
    self.config = config
    if delta?.hasPrefix(VoiceInstructions.retargetPrefix) == true {
      // The call usually drops its waits as it moves (`retarget()`); doing it
      // again here would drop the new session's.
      if !movedSinceInstructions {
        await retarget()
      }
      movedSinceInstructions = false
      dropHeldContext()
    }
    let appended = delta ?? full
    for chunk in LiveContentChunker.chunks(appended) {
      let append = PendingAppend(role: .context, kind: .instructions, delegationID: nil, content: chunk)
      await sendAppend(append)
      if let standby {
        if standby.ready {
          await sendAppendIfPossible(append, on: standby.connection)
        } else {
          self.standby?.pendingAppends.append(append)
        }
      }
    }
  }

  // MARK: Sockets & Recovery

  func open(seeded: Bool) async throws -> Socket {
    guard let live, var config else { throw RealtimeClientError.closed("The voice connection is closed.") }
    let mark = history.mark
    if seeded {
      config.input = seedMessages()
    }
    return try await openSocket(seeded: seeded) {
      try await live.connect(apiKey, config)
    } seed: { _ in
      history.noteSeeded(at: mark)
    }
  }

  static let seedHeader = "This voice call continues from an earlier connection; keep its context and carry on naturally without mentioning reconnecting. The turns that follow are what was said, for context only: your own earlier replies are unverified unless backed by an outcome listed below, never finish or repeat an earlier reply of yours, and when the user corrected you, the correction stands."

  private func seedMessages() -> [LiveInputMessage] {
    var header = Self.seedHeader
    let running = delegations.count + pendingDelegationTasks.count + acknowledgements.count
    if running > 0 {
      let subject = running == 1 ? "One request you delegated is" : "\(running) requests you delegated are"
      header += " \(subject) still running in the coding session; results will arrive as commentary updates."
    }
    if !results.entries.isEmpty {
      header += "\n\nAlready-spoken outcomes from earlier on this call, oldest first (silent memory only — the user already heard these, so never repeat or re-announce them unless asked). They are the only work you can report; a recap lists these and nothing else:\n"
        + results.entries.map { "- \($0)" }.joined(separator: "\n")
    }
    let unread = outbound.unreadResultEntries
    if !unread.isEmpty {
      header += "\n\nUnread results that arrived while reconnecting (not spoken to the user yet; deliver them once, or use them right away if the user asks):\n"
        + unread.map { "- \($0)" }.joined(separator: "\n")
    }
    var messages = [LiveInputMessage(role: .developer, text: header)]
    for turn in history.turns.suffix(12) {
      let text = String(turn.text.prefix(600))
      if turn.role == .assistant, turn.cutOff {
        // As an assistant message the next session carries on from it.
        messages.append(LiveInputMessage(
          role: .developer,
          text: "Your reply here was cut off; the user heard only part of: “\(text)”. Don't finish it or say it again."
        ))
        continue
      }
      let role: LiveInputMessage.Role = turn.role == .user ? .user : .assistant
      messages.append(LiveInputMessage(role: role, text: text))
    }
    return messages
  }

  func activate(_ socket: Socket) async {
    let previous = active
    var activated = socket
    activated.attached = false
    active = activated
    if standby?.id == socket.id { standby = nil }
    // Before any await: a result or event arriving while the old socket
    // closes must already see the new session, and waits for `attached()`
    // before sending on it.
    retireSessionState()
    if let previous, previous.id != socket.id {
      previous.task?.cancel()
    }
    // Attach the new session (mute, catch-up, undelivered) before awaiting
    // the old socket's close so reentrant sends never jump ahead of catch-up.
    if activated.ready, continuation != nil, let current = active, current.id == socket.id {
      await attached(current)
    }
    if let previous, previous.id != socket.id {
      await previous.connection.close()
    }
  }

  /// Nothing in flight on the old session exists on the next one.
  func retireSessionState() {
    for task in pendingDelegationTasks.values { task.cancel() }
    pendingDelegationTasks.removeAll()
    unbackedOutcomeTask?.cancel()
    unbackedOutcomeTask = nil
    // A reply still playing or mid-sentence won't finish on the next session.
    settleAssistantUtterance(cutOff: assistantAudioPlaying || currentAssistantUtterance.map { !Self.endsSentence($0.rawText) } == true)
    // Delegations waiting on an acknowledgement go now, before the old
    // session's delegations become orphans.
    flushAcknowledgements()
    if assistantAudioPlaying {
      noteAssistantSpeech(false)
    }
    assistantAudioPlaying = false
    speechAudioHangover = 0
    droppingAssistantSpeech = false
    answerSpeech = nil
    for id in Array(delegations.keys) {
      delegations[id]?.socketID = nil
    }
    outbound.detachFromRetiredSocket(activeSocketID: active?.id)
    // A Responses delegation lives in its session: the next one can't continue it.
    for id in Array(serverDelegations.keys) {
      endServerDelegation(id, "The voice connection was replaced before that request finished.")
    }
  }

  func attached(_ socket: Socket) async {
    noteSocketAttached(resetLinkQuality: true)
    if isMuted {
      await socket.connection.sendControlIfPossible(.mute(eventID: nextEventID("mute")), named: "live.mute")
    }
    if let catchUp = history.catchUp(seeded: socket.seeded) {
      // Said between seeding this session and its confirmation.
      for chunk in LiveContentChunker.chunks(catchUp.text) {
        let item = PendingAppend(role: .context, kind: .thinking, delegationID: nil, content: chunk)
        guard await sendAppendIfPossible(item, on: socket.connection) else { return }
      }
      history.noteSeeded(at: catchUp.mark)
      callLogMarker("Sent catch-up transcript to the voice agent on the new session (\(catchUp.lines) line\(catchUp.lines == 1 ? "" : "s"))")
    }
    let standbyAppends = active?.id == socket.id ? (active?.pendingAppends ?? []) : socket.pendingAppends
    if active?.id == socket.id { active?.pendingAppends = [] }
    for item in standbyAppends {
      guard active?.id == socket.id else { return }
      guard await sendAppendIfPossible(item, on: socket.connection) else { return }
    }
    guard active?.id == socket.id else { return }
    active?.attached = true
    scheduleRotation(for: socket)
    if !outbound.isEmpty { scheduleOutboundFlush(restart: true) }
  }

  // MARK: Events & Audio

  func forwardCapture(_ chunk: Data) async {
    if timing.liveMicVoiceLevel > 0, !isMuted {
      await noteMicLevel(VoiceAudioLevels.rmsLevel(pcm16: chunk))
    }
    guard active?.ready == true else { return }
    let started = ContinuousClock.now
    uplinkSendStarted()
    try? await connection?.send(.appendAudio(chunk)) // correct-allow: try-optional-write -- audio chunks: per-chunk logging would spam (expires 2027-01-20, approved by Kit)
    audio?.quality?.sent(after: .now - started)
    uplinkSendFinished()
  }

  private func updateMuteKeepAlive() {
    muteKeepAliveTask?.cancel()
    muteKeepAliveTask = nil
    guard isMuted else { return }
    // On WebSocket, GPT-Live advances its timeline from input audio frames;
    // zeroed chunks while muted let the assistant keep speaking delegated results.
    let silence = Data(count: PCM.chunkFrames * 2)
    muteKeepAliveTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(100))
        guard !Task.isCancelled else { return }
        await self?.forwardCapture(silence)
      }
    }
  }

  func finish(error: (any Error)?) async {
    guard !finished else { return }
    finished = true
    for task in pendingDelegationTasks.values { task.cancel() }
    pendingDelegationTasks.removeAll()
    for acknowledgement in acknowledgements.values { acknowledgement.deadline?.cancel() }
    acknowledgements.removeAll()
    assistantSettleTask?.cancel()
    unbackedClaimTask?.cancel()
    unbackedClaimTask = nil
    unbackedOutcomeTask?.cancel()
    unbackedOutcomeTask = nil
    muteKeepAliveTask?.cancel()
    outboundFlushTask?.cancel()
    outboundFlushTask = nil
    quietGate.clearHold()
    outbound.removeAll()
    for task in progressTasks.values { task.cancel() }
    progressTasks.removeAll()
    progressLines.removeAll()
    rejectSendSlotWaiters()
    for id in Array(serverDelegations.keys) { endServerDelegation(id, "The voice call ended.") }
    await finishLifecycle(error: error)
  }
}
