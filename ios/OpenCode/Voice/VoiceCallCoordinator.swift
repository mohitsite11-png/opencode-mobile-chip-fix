import Foundation

actor VoiceCallCoordinator: VoiceSessionCoordinator {
  typealias Connection = RealtimeConnection
  typealias PendingAppend = Never

  let timing: VoiceCallTiming
  let diagnostics: DiagnosticsRecorder
  var lifecycle = VoiceSessionLifecycle<RealtimeConnection, Never>()
  var defaultSessionLimit: TimeInterval { 60 * 60 }
  var defaultDiagnosticDomain: String { "RealtimeClient" }
  var expiredDiagnosticDomain: String { "OpenAIRealtime" }
  var canSwapToStandby: Bool { floor.floorIsFree }

  private var apiKey = ""
  private var realtime: RealtimeClient?
  private var config: RealtimeSessionConfig?
  private var currentResponseID: String?
  /// Audio for this response is still in flight after a barge-in; drop it.
  private var cancelledResponseID: String?
  private var cancelledItemID: String?
  /// The floor: the user preempts the agent, and replies wait for it.
  private var floor = VoiceTurnTaking(hasSession: false)
  private var serverReplyTimeout: Task<Void, Never>?
  private var lastAssistantItemID: String?
  /// The user's last turn hasn't been answered yet.
  private var awaitingAnswer = false
  /// A reply began after the user's last turn started, so it answers that
  /// turn even when its transcript arrives later.
  private var answeredTurn = false
  /// What was said, for seeding a replacement session.
  private var history = VoiceTurnHistory()
  /// Tool calls the active session is waiting on.
  private var openCalls: Set<String> = []
  /// Tool calls from retired sessions: their results arrive as system messages.
  private var orphanCalls: Set<String> = []
  /// Context to deliver once a session is attached again.
  private var undelivered: [String] = []
  /// Ended turns whose transcript hasn't arrived yet.
  private var transcriptsOwed = 0
  /// `delegate` calls waiting for those transcripts, so the request carries the user's words.
  private var heldDelegations: [(event: VoiceCallEvent, deadline: Task<Void, Never>)] = []

  init(timing: VoiceCallTiming = .live, diagnostics: DiagnosticsRecorder = .shared) {
    self.timing = timing
    self.diagnostics = diagnostics
  }

  func start(
    apiKey: String,
    config: RealtimeSessionConfig,
    realtime: RealtimeClient,
    audio audioClient: VoiceAudioClient
  ) async throws -> AsyncThrowingStream<VoiceCallEvent, any Error> {
    self.apiKey = apiKey
    self.realtime = realtime
    self.config = config
    return try await startAudioThenSocket(atEar: config.isAtEar, audio: audioClient)
  }

  /// Delivers a tool result and asks the model to speak once it is free. A
  /// result whose call belonged to a retired session goes in as context.
  func completeFunction(callID: String, output: String) async {
    let orphaned = orphanCalls.remove(callID) != nil
    openCalls.remove(callID)
    let context = "Result of an earlier request, made before the call moved to this connection:\n\(output)"
    guard !orphaned, let socket = active, socket.ready else {
      await deliver(context)
      return
    }
    do {
      try await socket.connection.sendControl(.functionOutput(callID: callID, output: output), named: "realtime.function_output")
    } catch {
      await deliver(context)
      return
    }
    await requestResponse()
  }

  func closeDelegation(callID: String, reason: VoiceDelegationCloseReason) async {
    let wasOpen = openCalls.remove(callID) != nil
    let wasOrphan = orphanCalls.remove(callID) != nil
    if wasOpen, let socket = active, socket.ready {
      _ = await socket.connection.sendControlIfPossible(
        .functionOutput(callID: callID, output: "{\"status\":\"\(reason.rawValue)\"}"),
        named: "realtime.function_output"
      )
    }
    if wasOpen || wasOrphan {
      await discardStandbyAndRescheduleRotation()
    }
  }

  func setMuted(_ muted: Bool) async {
    await audio?.setMuted(muted)
    // Muted mid-sentence, the server hears no more audio and never says the
    // turn ended: end it here so owed replies aren't stuck behind it.
    // The commit transcribes the turn but creates no reply, so the reply is
    // owed: the server's own, if one raced the mute, covers it.
    if muted, floor.userSpeaking {
      floor.owe()
      _ = floor.userStoppedSpeaking()
      transcriptsOwed += 1
      await connection?.sendControlIfPossible(.commitAudio, named: "realtime.commit_audio")
      awaitServerReply()
    }
  }

  /// Sends `session.update` with the call's config and new instructions.
  func updateInstructions(_ instructions: String) async {
    guard var config else { return }
    config.instructions = instructions
    self.config = config
    await connection?.sendControlIfPossible(.sessionUpdate(config), named: "realtime.session_update")
    await standby?.connection.sendControlIfPossible(.sessionUpdate(config), named: "realtime.session_update")
  }

  // MARK: Sockets

  func open(seeded: Bool) async throws -> Socket {
    guard let realtime, let config else { throw RealtimeClientError.closed("The voice connection is closed.") }
    return try await openSocket(seeded: seeded) {
      try await realtime.connect(apiKey, config)
    } seed: { connection in
      let mark = history.mark
      try await connection.sendControl(
        .systemMessage(history.seedText(runningRequests: openCalls.count + orphanCalls.count)),
        named: "realtime.seed"
      )
      guard isRunning else { throw CancellationError() }
      history.noteSeeded(at: mark)
    }
  }

  func activate(_ socket: Socket) async {
    let previous = active
    active = socket
    if standby?.id == socket.id { standby = nil }
    // Before any await: a result or event arriving while the old socket
    // closes must already see the new session.
    retireSessionState()
    if let previous, previous.id != socket.id {
      previous.task?.cancel()
      await previous.connection.close()
    }
    // A confirmed standby attaches now; otherwise its `session.created` does.
    if socket.ready, continuation != nil, let active, active.id == socket.id {
      await attached(active)
    }
  }

  /// Nothing in flight on the old session exists on the next one.
  func retireSessionState() {
    // The old session's transcripts won't arrive now.
    transcriptsOwed = 0
    releaseHeldDelegations()
    orphanCalls.formUnion(openCalls)
    openCalls = []
    currentResponseID = nil
    cancelledResponseID = nil
    cancelledItemID = nil
    lastAssistantItemID = nil
    serverReplyTimeout?.cancel()
    // A response cut off mid-way is owed again, once the next session confirms.
    floor.sessionChanged()
  }

  /// The active session is confirmed: deliver what waited for it and plan its successor.
  private func attached(_ socket: Socket) async {
    noteSocketAttached()
    if let catchUp = history.catchUp(seeded: socket.seeded) {
      // Said between seeding this session and its confirmation.
      guard await socket.connection.sendControlIfPossible(.systemMessage(catchUp.text), named: "realtime.catch_up") else { return }
      history.noteSeeded(at: catchUp.mark)
    }
    while !undelivered.isEmpty {
      guard active?.id == socket.id else { return }
      let text = undelivered.removeFirst()
      do {
        try await socket.connection.sendControl(.systemMessage(text), named: "realtime.queued_context")
      } catch {
        // The session is going away; the next one gets it.
        undelivered.insert(text, at: 0)
        return
      }
    }
    guard active?.id == socket.id else { return }
    if awaitingAnswer { floor.owe() }
    awaitingAnswer = false
    if floor.sessionConfirmed() {
      await socket.connection.sendControlIfPossible(.responseCreate, named: "realtime.response_create")
    }
    scheduleRotation(for: socket)
  }

  // MARK: Events

  /// Every frame captured once the call connected goes to the server (the
  /// engine's `CaptureGate` drops those from before). Dropping frames splices the
  /// server's timestamp-free audio stream, welding the words before a gap to
  /// the words after it; the device's echo cancellation keeps the agent out.
  func forwardCapture(_ chunk: Data) async {
    uplinkSendStarted()
    try? await connection?.send(.appendAudio(chunk)) // correct-allow: try-optional-write -- audio chunks: per-chunk logging would spam (expires 2027-01-20, approved by Kit)
    uplinkSendFinished()
  }

  /// Asks for a reply once the floor is free: never over the user, never
  /// over a reply still playing. Without a session it waits for the next one.
  private func requestResponse() async {
    guard connection != nil, active?.ready == true else {
      floor.owe()
      return
    }
    if floor.replyRequested() {
      await connection?.sendControlIfPossible(.responseCreate, named: "realtime.response_create")
    }
  }

  private func awaitServerReply() {
    // Server VAD answers the turn (covering results owed before it); ask
    // ourselves only if it doesn't.
    serverReplyTimeout?.cancel()
    serverReplyTimeout = Task { [weak self] in
      try? await Task.sleep(for: VoiceTurnTaking.serverReplyGrace)
      guard !Task.isCancelled else { return }
      await self?.serverReplyDidTimeOut()
    }
  }

  private func serverReplyDidTimeOut() async {
    // Between sessions the floor keeps the reply owed for the next one.
    if floor.serverReplyTimedOut() {
      await connection?.sendControlIfPossible(.responseCreate, named: "realtime.response_create")
    }
  }

  private func deliver(_ text: String) async {
    guard let socket = active, socket.ready else {
      undelivered.append(text)
      floor.owe()
      return
    }
    do {
      try await socket.connection.sendControl(.systemMessage(text), named: "realtime.context")
    } catch {
      undelivered.append(text)
      floor.owe()
      return
    }
    await requestResponse()
  }

  func handle(_ event: RealtimeServerEvent, socket id: Int) async {
    if standby?.id == id {
      // A replacement only confirms itself; the active session carries the call.
      if case let .sessionCreated(expiresAt) = event {
        standby?.ready = true
        standby?.expiresAt = expiresAt
        await swapToStandby()
      }
      return
    }
    guard active?.id == id else { return }
    switch event {
    case let .sessionCreated(expiresAt):
      await noteSessionConfirmed(expiresAt: expiresAt)
      if let active { await attached(active) }
      // A new session has its own path.
      setLinkPoor(false)
    case let .linkQuality(poor):
      setLinkPoor(poor)
    case .ignored:
      break
    case .speechStarted:
      // The user always wins: cut the speaker, and tell the server how much
      // was actually heard, even when the reply finished generating long ago.
      serverReplyTimeout?.cancel()
      answeredTurn = false
      let bargeIn = floor.userStartedSpeaking()
      if bargeIn.cancelsResponse {
        cancelledResponseID = currentResponseID
        cancelledItemID = bargeIn.truncateItemID ?? lastAssistantItemID
      }
      currentResponseID = nil
      let playedMilliseconds = await audio?.flush() ?? 0
      voiceLog.info("Speech started; playing \(bargeIn.truncateItemID != nil), generating \(bargeIn.cancelsResponse), heard \(playedMilliseconds) ms")
      if let itemID = bargeIn.truncateItemID {
        await connection?.sendControlIfPossible(.truncate(itemID: itemID, audioEndMilliseconds: playedMilliseconds), named: "realtime.truncate")
      }
      if bargeIn.cancelsResponse {
        await connection?.sendControlIfPossible(.responseCancel, named: "realtime.response_cancel")
      }
      continuation?.yield(.userSpeechStarted)
    case .speechStopped:
      transcriptsOwed += 1
      if floor.userStoppedSpeaking() { awaitServerReply() }
      await swapToStandby()
    case let .inputTranscript(itemID, text, final):
      if final {
        // Realtime usually transcribes a turn after its reply has started,
        // sometimes after it finished: that reply answers it.
        let said = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if said, !answeredTurn, !floor.responseActive { awaitingAnswer = true }
        record(.user, text)
        transcriptsOwed = max(0, transcriptsOwed - 1)
      }
      continuation?.yield(.userTranscript(itemID: itemID, text: text, final: final))
      if final, transcriptsOwed == 0 { releaseHeldDelegations() }
    case let .outputAudio(responseID, itemID, pcm):
      if let cancelledResponseID, responseID == cancelledResponseID { return }
      if let cancelledItemID, itemID == cancelledItemID { return }
      if let itemID { lastAssistantItemID = itemID }
      // Nothing plays while another app holds the audio: don't mark the floor
      // as playing audio that will never drain.
      guard !floor.audioInterrupted else { return }
      if pcm.count >= 2 { floor.audioEnqueued(itemID: itemID) }
      await audio?.enqueue(pcm, itemID)
    case let .outputTranscriptDelta(itemID, delta):
      if let itemID { lastAssistantItemID = itemID }
      continuation?.yield(.assistantDelta(itemID: itemID, delta: delta))
    case let .outputTranscriptDone(itemID, text):
      if itemID == nil || itemID != cancelledItemID { awaitingAnswer = false }
      record(.assistant, text)
      continuation?.yield(.assistantDone(itemID: itemID, text: text))
    case let .functionCall(callID, name, arguments):
      openCalls.insert(callID)
      let event = VoiceCallEvent.functionCall(callID: callID, name: name, arguments: arguments)
      guard name == "delegate", transcriptsOwed > 0, timing.realtimeTranscriptWait > .zero else {
        continuation?.yield(event)
        return
      }
      let wait = timing.realtimeTranscriptWait
      heldDelegations.append((event, Task { [weak self] in
        try? await Task.sleep(for: wait)
        guard !Task.isCancelled else { return }
        await self?.transcriptWaitTimedOut()
      }))
    case let .responseCreated(id):
      currentResponseID = id
      lastAssistantItemID = nil
      serverReplyTimeout?.cancel()
      awaitingAnswer = false
      if floor.responseCreated() {
        // It began after the user started talking; server VAD won't stop it.
        cancelledResponseID = id
        currentResponseID = nil
        await connection?.sendControlIfPossible(.responseCancel, named: "realtime.response_cancel")
      } else {
        answeredTurn = true
      }
    case let .responseDone(id):
      if id != cancelledResponseID { awaitingAnswer = false }
      if id == cancelledResponseID {
        cancelledResponseID = nil
        cancelledItemID = nil
        if let currentResponseID, currentResponseID != id { return }
      }
      if currentResponseID == id { currentResponseID = nil }
      if floor.responseDone() {
        await connection?.sendControlIfPossible(.responseCreate, named: "realtime.response_create")
      }
      await swapToStandby()
    case let .error(error) where error.code == "conversation_already_has_active_response":
      // Our reply lost a race with one already under way; it stays owed.
      floor.requestRejected()
    case let .error(error):
      switch error.disposition {
      case .harmless:
        voiceLog.debug("Realtime race ignored: \(error.code ?? "no code")")
      case .sessionExpired:
        await socketLost(id, .expired(error))
      case .fatal:
        continuation?.yield(.serviceError(error.message))
        await finish(error: RealtimeClientError.closed(error.message))
      }
    }
  }

  private func releaseHeldDelegations() {
    let held = heldDelegations
    heldDelegations = []
    for (event, deadline) in held {
      deadline.cancel()
      continuation?.yield(event)
    }
  }

  private func transcriptWaitTimedOut() {
    // A transcript that never came is no longer owed.
    transcriptsOwed = 0
    releaseHeldDelegations()
  }

  private func record(_ role: VoiceTranscriptTail.Role, _ text: String) {
    history.append(role: role, text: text)
  }

  func handle(_ event: VoiceAudioEvent) async {
    switch event {
    case .playbackDrained:
      continuation?.yield(.assistantPlaybackFinished)
      if floor.playbackDrained() {
        await connection?.sendControlIfPossible(.responseCreate, named: "realtime.response_create")
      }
      await swapToStandby()
    case .interrupted:
      floor.audioWasInterrupted()
      continuation?.yield(.audioInterrupted)
    case .resumed:
      continuation?.yield(.audioResumed)
      if floor.audioResumed() {
        await connection?.sendControlIfPossible(.responseCreate, named: "realtime.response_create")
      }
    case .routeChanged:
      continuation?.yield(.routeChanged)
    case .mediaServicesReset:
      continuation?.yield(.serviceError("Audio was reset by the system. Start the call again."))
      await finish(error: nil)
    }
  }

  func finish(error: (any Error)?) async {
    guard !finished else { return }
    finished = true
    serverReplyTimeout?.cancel()
    for held in heldDelegations { held.deadline.cancel() }
    heldDelegations = []
    await finishLifecycle(error: error)
  }
}
