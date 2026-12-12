import Foundation

extension LiveCallCoordinator {
  private static let progressRetry: Duration = .milliseconds(250)
  static let activeDelegationAnnouncementCap: Duration = .seconds(15)

  /// A result nobody is waiting on in this turn: it speaks as soon as it
  /// won't cut anyone off (within `liveResultMaxHold` of the voice agent's
  /// speech, when that's set; never of the user's).
  func announce(_ text: String, sessionID: String? = nil, promptIDs: [String] = []) async {
    let announcementID = nextEventID("ann")
    let now = clock.now()
    let role = LiveOutboundRole.announcement(
      id: announcementID,
      sessionID: sessionID,
      promptIDs: promptIDs,
      enqueuedAt: now
    )
    let items = LiveContentChunker.chunks(text).map {
      PendingAppend(role: role, kind: .commentary, delegationID: nil, content: $0, enqueuedAt: now)
    }
    guard !items.isEmpty else { return }
    if let delay = channelDelay(for: role, at: now) {
      hold(items)
      voiceCallLog.noteCurrent(
        .marker,
        "Held notice so it doesn't cut off speech (\(ReplyWatch.milliseconds(delay))ms, \(quietGate.holdReason(at: now))): \(VoiceWorkClient.excerpt(text, limit: 120))"
      )
      return
    }
    if outbound.hasEligibleItems(forSocket: active?.id) {
      hold(items)
      return
    }
    guard await acquireSendSlot() else { return }
    defer { releaseSendSlot() }
    if outbound.hasEligibleItems(forSocket: active?.id)
      || channelDelay(for: role, at: clock.now(), holdingSlot: true) != nil {
      hold(items)
      return
    }
    await sendBatch(items)
  }

  /// Unified channel-free policy across answers, announcements, session
  /// context, wire closures, and ephemeral progress lines. Nil when `role`
  /// may go on the wire immediately.
  func channelDelay(
    for role: LiveOutboundRole,
    at now: ContinuousClock.Instant,
    holdingSlot: Bool = false
  ) -> Duration? {
    guard !finished else { return nil }
    switch role {
    case .progress:
      var wait = Duration.zero
      let busy = !outbound.isEmpty || outboundFlushTask != nil
        || !pendingDelegationTasks.isEmpty || !acknowledgements.isEmpty
        || (sendSlotTaken && !holdingSlot)
        || active?.ready != true || active?.attached != true
      if busy { wait = Self.progressRetry }
      if let quiet = quietGate.delay(at: now) { wait = max(wait, quiet) }
      if let protection = answerProtection(at: now) { wait = max(wait, protection) }
      return wait > .zero ? wait : nil

    case let .answer(readyAt, delegatedAt):
      guard timing.liveAppendQuiet > .zero else { return nil }
      let answer = PendingAppend.Answer(readyAt: readyAt, delegatedAt: delegatedAt)
      let wait = quietGate.answerDelay(
        at: now,
        readyAt: readyAt,
        pressed: isPressed(answer),
        pressedHold: timing.liveAnswerPressedHold
      )
      let heldSince = min(readyAt, outbound.oldestResultAt ?? readyAt)
      return wait.flatMap { limited($0, heldFor: now - heldSince, at: now) }

    case let .announcement(_, sessionID, _, enqueuedAt):
      guard timing.liveAppendQuiet > .zero else { return nil }
      var wait = (!pendingDelegationTasks.isEmpty || !acknowledgements.isEmpty) ? Duration.milliseconds(200) : .zero
      if let quiet = quietGate.delay(at: now) { wait = max(wait, quiet) }
      let oldest = outbound.oldestAnnouncementAt.map { min($0, enqueuedAt) } ?? enqueuedAt
      var result = limited(wait, heldFor: now - oldest, at: now) ?? .zero
      if sessionID != nil, hasActiveDelegations {
        let delegationHold = max(.zero, Self.activeDelegationAnnouncementCap - (now - oldest))
        result = max(result, delegationHold)
      }
      return result > .zero ? result : nil

    case .context:
      guard timing.liveAppendQuiet > .zero else { return nil }
      if let firstAnswer = outbound.items.first(where: \.isAnswer) {
        return channelDelay(for: firstAnswer.role, at: now, holdingSlot: holdingSlot)
      }
      var wait = timing.liveContextReplyHold > .zero
        ? (quietGate.contextDelay(at: now, replyHold: timing.liveContextReplyHold) ?? .zero)
        : (quietGate.delay(at: now) ?? .zero)
      if let protection = answerProtection(at: now) { wait = max(wait, protection) }
      return wait > .zero ? wait : nil
    }
  }

  /// `wait`, bounded by `liveResultMaxHold` (zero: none) except for user
  /// speech and `answerProtection`, which always hold on their own clocks.
  private func limited(_ wait: Duration, heldFor held: Duration, at now: ContinuousClock.Instant) -> Duration? {
    var result = wait
    let limit = timing.liveResultMaxHold
    if limit > .zero { result = min(result, max(.zero, limit - held)) }
    if let userHold = quietGate.userSpeechHold(at: now) { result = max(result, userHold) }
    if let protection = answerProtection(at: now) { result = max(result, protection) }
    return result > .zero ? result : nil
  }

  /// How long a delegation's answer still holds what would cut it off: its
  /// start (`liveAnswerStartWait`), then its speech and the short pauses in
  /// it, until `liveAnswerSpeakingHold` after it was sent. Nil when there's
  /// none to protect.
  func answerProtection(at now: ContinuousClock.Instant) -> Duration? {
    let left: Duration
    switch answerSpeech {
    case .awaiting:
      return answerStartDelay(at: now)
    case let .speaking(sentAt):
      guard quietGate.assistantSpeaking else { return nil }
      left = min(timing.liveAppendQuiet, timing.liveAnswerSpeakingHold - (now - sentAt))
    case let .paused(at, sentAt):
      left = min(timing.liveAppendQuiet - (now - at), timing.liveAnswerSpeakingHold - (now - sentAt))
    case nil:
      return nil
    }
    return left > .zero ? left : nil
  }

  private func answerStartDelay(at now: ContinuousClock.Instant) -> Duration? {
    guard case let .awaiting(since) = answerSpeech else { return nil }
    let left = timing.liveAnswerStartWait - (now - since)
    return left > .zero ? left : nil
  }

  func noteAnswerDelivered() {
    answerSpeech = timing.liveAnswerStartWait > .zero ? .awaiting(since: clock.now()) : nil
  }

  /// The voice agent started or stopped speaking, or (`frame`) a frame of its
  /// speech arrived. Speech arriving while an answer is awaited is that
  /// answer, even when it follows earlier speech without a break.
  func noteAssistantSpeech(_ speaking: Bool, frame: Bool = false) {
    let now = clock.now()
    let changed = speaking != quietGate.assistantSpeaking
    quietGate.noteAssistantSpeaking(speaking, at: now)
    if speaking, changed || frame, case let .awaiting(since) = answerSpeech {
      answerSpeech = answerStartDelay(at: now) != nil ? .speaking(sentAt: since) : nil
      return
    }
    guard changed else { return }
    switch answerSpeech {
    case let .speaking(sentAt) where !speaking:
      answerSpeech = .paused(at: now, sentAt: sentAt)
    case let .paused(at, sentAt) where speaking:
      answerSpeech = now - at < timing.liveAppendQuiet ? .speaking(sentAt: sentAt) : nil
    default:
      break
    }
  }

#if DEBUG
  var pendingAppendCount: Int { outbound.count }
#endif

  func acquireSendSlot() async -> Bool {
    guard !finished, !Task.isCancelled else { return false }
    guard sendSlotTaken else {
      sendSlotTaken = true
      return true
    }
    nextSendSlotWaiter += 1
    let id = nextSendSlotWaiter
    let granted = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if Task.isCancelled || finished {
          continuation.resume(returning: false)
        } else {
          sendSlotWaiters.append((id, continuation))
        }
      }
    } onCancel: {
      Task { await self.stopWaitingForSendSlot(id) }
    }
    if granted, finished || Task.isCancelled {
      releaseSendSlot()
      return false
    }
    return granted
  }

  private func stopWaitingForSendSlot(_ id: Int) {
    guard let index = sendSlotWaiters.firstIndex(where: { $0.id == id }) else { return }
    sendSlotWaiters.remove(at: index).continuation.resume(returning: false)
  }

  func releaseSendSlot() {
    if sendSlotWaiters.isEmpty {
      sendSlotTaken = false
    } else {
      sendSlotWaiters.removeFirst().continuation.resume(returning: true)
    }
  }

  func rejectSendSlotWaiters() {
    let waiters = sendSlotWaiters
    sendSlotWaiters = []
    for waiter in waiters { waiter.continuation.resume(returning: false) }
  }

  /// Enqueues appends for the next quiet moment and schedules the single
  /// outbound flush task (`restart` wakes earlier when a shorter-hold item
  /// joins behind context).
  func hold(_ appends: [PendingAppend]) {
    guard !appends.isEmpty else { return }
    let now = clock.now()
    quietGate.noteHeld(at: now)
    outbound.enqueue(appends, at: now)
    scheduleOutboundFlush(restart: appends.contains { $0.role != .context })
  }

  func cancelPendingAnnouncements(promptIDs: [String]) async {
    let removed = outbound.cancelAnnouncements(promptIDs: Set(promptIDs))
    if removed > 0 {
      voiceCallLog.noteCurrent(.marker, "Suppressed held notice for \(promptIDs.joined(separator: ", ")) (answered by delegator)")
    }
    if outbound.isEmpty { clearOutboundHold() }
  }

  func closeDelegation(callID: String, reason _: VoiceDelegationCloseReason) async {
    stopProgressLine(callID)
    pendingDelegationTasks[callID]?.cancel()
    pendingDelegationTasks.removeValue(forKey: callID)
    acknowledgements.removeValue(forKey: callID)?.deadline?.cancel()
    delegationOffsets.removeValue(forKey: callID)
    serverDelegationSettledAt.removeValue(forKey: callID)
    let removed = delegations.removeValue(forKey: callID)
    let removedServer = serverDelegationIDs.remove(callID) != nil
    endServerDelegation(callID, "The request was dropped.")
    if removed != nil || removedServer {
      await finishDelegationRelease()
    }
  }

  private func finishDelegationRelease() async {
    await discardStandbyAndRescheduleRotation()
    if !hasActiveDelegations, !outbound.isEmpty { scheduleOutboundFlush(restart: true) }
  }

  func retarget() async {
    movedSinceInstructions = true
  }

  func dropHeldContext() {
    let dropped = outbound.dropContext()
    guard dropped > 0 else { return }
    callLogMarker("Dropped \(dropped) held context update(s) for a newer move")
    if outbound.isEmpty { clearOutboundHold() }
  }

  func completeFunction(callID: String, output: String) async {
    stopProgressLine(callID)
    if serverDelegationIDs.remove(callID) != nil {
      endServerDelegation(callID, "The request finished.")
      let settledAt = serverDelegationSettledAt.removeValue(forKey: callID)
      let chunks = LiveContentChunker.commentaryChunks(from: output)
      if !chunks.isEmpty {
        let role = LiveOutboundRole.answer(readyAt: clock.now(), delegatedAt: settledAt)
        await sendAnswerBatch(Self.orphanCommentaryAppends(from: chunks, role: role, lead: ""))
      }
      await finishDelegationRelease()
      return
    }
    let record = delegations.removeValue(forKey: callID)
    let role = LiveOutboundRole.answer(readyAt: clock.now(), delegatedAt: record?.delegatedAt)
    let text = callID.hasPrefix("client_verify_") && !VoiceActionClaim.correctsVoice(output) ? "" : output
    let chunks = LiveContentChunker.commentaryChunks(from: text)
    guard !chunks.isEmpty else {
      if record != nil { await finishDelegationRelease() }
      return
    }

    if callID.hasPrefix("client_verify_") || record?.claim != nil {
      let lead = record?.claim.map { "\(Self.claimLeadPrefix)\($0)”: " } ?? Self.verifyLead
      await sendAnswerBatch(Self.orphanCommentaryAppends(from: chunks, role: role, lead: lead))
      await finishDelegationRelease()
      return
    }
    guard let socket = active, socket.ready, record?.socketID == socket.id else {
      await sendAnswerBatch(Self.orphanCommentaryAppends(from: chunks, role: role))
      if record != nil { await finishDelegationRelease() }
      return
    }
    let socketID = socket.id
    let appends = chunks.map {
      PendingAppend(role: role, kind: .commentary, delegationID: callID, content: $0, socketID: socketID)
    }
    if !socket.attached || outbound.hasAnswers(forSocket: socketID) || channelDelay(for: role, at: clock.now()) != nil {
      hold(appends)
    } else {
      switch await sendAnswer(appends, socketID: socketID) {
      case .sent, .dropped:
        break
      case .held:
        hold(appends)
      case .sessionChanged:
        await sendAnswerBatch(Self.orphanCommentaryAppends(from: chunks, role: role))
      }
    }
    await finishDelegationRelease()
  }

  private enum AnswerSend { case sent, held, sessionChanged, dropped }

  private func sendAnswer(_ appends: [PendingAppend], socketID: Int?) async -> AnswerSend {
    guard let role = appends.first?.role else { return .dropped }
    guard await acquireSendSlot() else { return .dropped }
    defer { releaseSendSlot() }
    guard let socket = active, socket.id == socketID, socket.ready, socket.attached else { return .sessionChanged }
    if outbound.hasAnswers(forSocket: socketID) || channelDelay(for: role, at: clock.now(), holdingSlot: true) != nil {
      return .held
    }
    await sendBatch(appends) { rest in
      Self.orphanCommentaryAppends(from: rest.map(\.content), role: role)
    }
    return .sent
  }

  private func sendAnswerBatch(_ appends: [PendingAppend]) async {
    guard let role = appends.first?.role else { return }
    let now = clock.now()
    if outbound.hasAnswers(forSocket: active?.id) || channelDelay(for: role, at: now) != nil {
      holdLogged(appends)
      return
    }
    guard await acquireSendSlot() else { return }
    defer { releaseSendSlot() }
    if outbound.hasAnswers(forSocket: active?.id) || channelDelay(for: role, at: clock.now(), holdingSlot: true) != nil {
      holdLogged(appends)
      return
    }
    await sendBatch(appends)
  }

  static let claimLeadPrefix = "Result of the request you acknowledged with “"
  static let verifyLead = "Correction to your last statement (state only this correction to the user): "
  static let earlierConnectionLead = "Result of an earlier request you delegated: "

  private static func orphanCommentaryAppends(
    from remainingChunks: [String],
    role: LiveOutboundRole,
    lead: String = earlierConnectionLead
  ) -> [PendingAppend] {
    var result: [PendingAppend] = []
    for (offset, chunk) in remainingChunks.enumerated() {
      let content = offset == 0 ? lead + chunk : chunk
      for bounded in LiveContentChunker.chunks(content) {
        result.append(PendingAppend(role: role, kind: .commentary, delegationID: nil, content: bounded))
      }
    }
    return result
  }

  func sendAppend(_ append: PendingAppend) async {
    let now = clock.now()
    if outbound.hasEligibleItems(forSocket: active?.id) || channelDelay(for: append.role, at: now) != nil {
      holdLogged([append])
      return
    }
    guard await acquireSendSlot() else { return }
    defer { releaseSendSlot() }
    if outbound.hasEligibleItems(forSocket: active?.id) || channelDelay(for: append.role, at: clock.now(), holdingSlot: true) != nil {
      holdLogged([append])
      return
    }
    await sendBatch([append])
  }

  private func holdLogged(_ appends: [PendingAppend]) {
    guard let first = appends.first else { return }
    let now = clock.now()
    hold(appends)
    if first.kind == .commentary, let delay = channelDelay(for: first.role, at: now) {
      let ms = ReplyWatch.milliseconds(delay)
      voiceCallLog.noteCurrent(
        .marker,
        "Held notice (\(ms)ms quiet gate, \(quietGate.holdReason(at: now))): \(VoiceWorkClient.excerpt(first.content, limit: 120))"
      )
    }
  }

  private func isPressed(_ answer: PendingAppend.Answer) -> Bool {
    guard let delegated = answer.delegatedAt, let words = lastUserWordsAt,
          words - delegated > timing.liveAnswerPressedAfter
    else { return false }
    return lastDelegatedAt.map { $0 <= words } ?? true
  }

  nonisolated static func hasWords(_ delta: String) -> Bool {
    var inTag = false
    for character in delta {
      if character == "[" {
        inTag = true
      } else if character == "]" || character.isWhitespace {
        inTag = false
      } else if !inTag, character.isLetter {
        return true
      }
    }
    return false
  }

  func scheduleOutboundFlush(restart: Bool = false) {
    guard outboundFlushTask == nil || restart else { return }
    outboundFlushGeneration += 1
    let generation = outboundFlushGeneration
    outboundFlushTask = Task { [weak self, clock] in
      while let self, !Task.isCancelled {
        guard let deadline = await self.outboundFlushStep(generation) else { return }
        try? await clock.sleep(until: deadline)
      }
    }
  }

  private func clearOutboundHold() {
    quietGate.clearHold()
    outboundFlushTask = nil
    outboundFlushGeneration += 1
  }

  private func nextOutboundDelay(forSocket socketID: Int, at now: ContinuousClock.Instant, holdingSlot: Bool = false) -> Duration? {
    let roles = outbound.candidateRoles(forSocket: socketID)
    guard !roles.isEmpty else { return nil }
    var minimum: Duration?
    for role in roles {
      guard let delay = channelDelay(for: role, at: now, holdingSlot: holdingSlot) else {
        return nil
      }
      minimum = minimum.map { min($0, delay) } ?? delay
    }
    return minimum
  }

  private func outboundFlushStep(_ generation: Int) async -> ContinuousClock.Instant? {
    guard generation == outboundFlushGeneration, !finished else { return nil }
    guard let socket = active, socket.ready, socket.attached else {
      outboundFlushTask = nil
      return nil
    }
    guard outbound.hasEligibleItems(forSocket: socket.id) else {
      outboundFlushTask = nil
      if outbound.isEmpty { quietGate.clearHold() }
      return nil
    }
    let now = clock.now()
    if let delay = nextOutboundDelay(forSocket: socket.id, at: now) {
      let step = timing.liveAppendQuiet > .zero ? min(delay, max(timing.liveAppendQuiet, .milliseconds(50))) : delay
      return now + step
    }
    await flushOutbound()
    return nil
  }

  private func flushOutbound() async {
    outboundFlushTask = nil
    outboundFlushGeneration += 1
    guard await acquireSendSlot() else { return }
    defer { releaseSendSlot() }
    guard !finished, let socket = active, socket.ready, socket.attached else { return }
    guard outbound.hasEligibleItems(forSocket: socket.id) else {
      if outbound.isEmpty { quietGate.clearHold() }
      return
    }
    let now = clock.now()
    if nextOutboundDelay(forSocket: socket.id, at: now, holdingSlot: true) != nil {
      scheduleOutboundFlush()
      return
    }
    var nextQueue = outbound
    let batch = nextQueue.popReadyBatch(forSocket: socket.id) { role in
      channelDelay(for: role, at: now, holdingSlot: true) == nil
    }
    outbound = nextQueue
    if outbound.isEmpty { quietGate.clearHold() }
    let drained = await sendBatch(batch)
    if drained > 0 {
      callLogMarker("Sent \(drained) undelivered append\(drained == 1 ? "" : "s") to the voice agent on the new session")
    }
    if !finished, let current = active, current.ready, current.attached,
       outbound.hasEligibleItems(forSocket: current.id) {
      scheduleOutboundFlush()
    }
  }

  @discardableResult
  private func sendBatch(
    _ appends: [PendingAppend],
    rest rewrite: ([PendingAppend]) -> [PendingAppend] = { $0.map { var append = $0; append.delegationID = nil; return append } }
  ) async -> Int {
    let startedOn = active?.id
    var drainedFromEarlier = 0
    for index in appends.indices {
      guard !finished else { return drainedFromEarlier }
      if let startedOn, active?.id != startedOn {
        requeue(rewrite(Array(appends[index...])), failedOn: startedOn)
        return drainedFromEarlier
      }
      switch await deliverAppend(appends[index]) {
      case .sent:
        if appends[index].fromEarlierSocket { drainedFromEarlier += 1 }
      case .queued:
        break
      case let .failed(socketID):
        guard !finished else { return drainedFromEarlier }
        requeue(rewrite(Array(appends[index...])), failedOn: socketID)
        return drainedFromEarlier
      }
    }
    return drainedFromEarlier
  }

  private enum Delivery { case sent, queued, failed(socketID: Int) }

  private func deliverAppend(_ append: PendingAppend) async -> Delivery {
    guard !finished else { return .queued }
    var append = append
    if let socketID = append.socketID, socketID != active?.id { append.delegationID = nil }
    guard let socket = active, socket.ready, socket.attached else {
      var fallback = append
      let sameReadySocket = active?.ready == true && fallback.socketID != nil && fallback.socketID == active?.id
      if !sameReadySocket {
        fallback.delegationID = nil
        fallback.fromEarlierSocket = true
      }
      outbound.enqueue([fallback], at: clock.now())
      if append.kind == .commentary {
        voiceCallLog.noteCurrent(
          .marker,
          "Queued notice for voice reconnect: \(VoiceWorkClient.excerpt(append.content, limit: 120))"
        )
      }
      return .queued
    }
    let note = deliveryNote(for: append)
    if append.isAnswer { noteAnswerDelivered() }
    do {
      try await sendAppendThrowing(append, on: socket.connection)
      droppingAssistantSpeech = false
      if let note { callLogMarker(note) }
      if append.kind == .commentary, let enqueuedAt = append.enqueuedAt {
        let heldMs = ReplyWatch.milliseconds(clock.now() - enqueuedAt)
        voiceCallLog.noteCurrent(
          .marker,
          "Sent held notice (after \(heldMs)ms): \(VoiceWorkClient.excerpt(append.content, limit: 120))"
        )
        voiceCallLog.noteCurrent(.injected, append.content)
      }
      return .sent
    } catch {
      return .failed(socketID: socket.id)
    }
  }

  private func requeue(_ appends: [PendingAppend], failedOn socketID: Int) {
    guard !finished, !appends.isEmpty else { return }
    let marked = appends.map { item in
      var copy = item
      copy.fromEarlierSocket = true
      copy.afterSocketID = socketID
      return copy
    }
    outbound.requeueFront(marked)
    if let current = active, current.id != socketID, current.ready, current.attached {
      scheduleOutboundFlush(restart: true)
    }
  }

  private func deliveryNote(for append: PendingAppend) -> String? {
    guard append.kind != .commentary || append.enqueuedAt == nil else { return nil }
    let now = clock.now()
    let seconds = { (duration: Duration) in String(format: "%.1f s", duration.seconds) }
    let held = append.enqueuedAt.map { now - $0 } ?? .zero
    var text = "Sent \(append.kind.rawValue) to the voice agent · held \(seconds(held))"
    if quietGate.assistantSpeaking {
      text += " · while it was speaking"
    } else if let spoke = quietGate.lastAssistantSpeechAt {
      text += " · it last spoke \(seconds(now - spoke)) before"
    }
    if assistantAudioPlaying { text += " · while its audio played" }
    return text
  }

  static let spokenDirectiveLead = "Speak this to the user now (do not mention this instruction): "

  static func spokenDirectiveContent(_ raw: String) -> String {
    var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    for lead in [earlierConnectionLead, verifyLead] where cleaned.hasPrefix(lead) {
      cleaned = String(cleaned.dropFirst(lead.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if cleaned.hasPrefix(claimLeadPrefix), let end = cleaned.range(of: "”: ") {
      cleaned = String(cleaned[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    cleaned = cleaned
      .replacingOccurrences(of: ": [COMPLETE] ", with: ": ")
      .replacingOccurrences(of: ": [COMPLETE]", with: ": ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.hasPrefix("[COMPLETE]") {
      cleaned = String(cleaned.dropFirst("[COMPLETE]".count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard !cleaned.isEmpty else { return "" }
    if cleaned.hasPrefix(spokenDirectiveLead)
      || cleaned.hasPrefix("Say ")
      || cleaned.hasPrefix("Briefly tell ") {
      return cleaned
    }
    return spokenDirectiveLead + cleaned
  }

  func sendAppendThrowing(_ append: PendingAppend, on connection: LiveConnection) async throws {
    if append.instructionIntent == .spokenDirective,
       append.delegationID == nil,
       config?.unboundSpeechUsesInstructions == true {
      let directive = Self.spokenDirectiveContent(append.content)
      guard !directive.isEmpty else { return }
      for chunk in LiveContentChunker.chunks(directive) {
        let eventID = nextEventID(LiveAppendKind.instructions.rawValue)
        try await connection.sendControl(
          .appendInstructions(eventID: eventID, delegationID: nil, content: chunk),
          named: "live.append"
        )
      }
      lastCommentarySentAt = clock.now()
      if append.origin == nil { results.record(append.content) }
      return
    }
    let wireKind = append.kind
    let eventID = nextEventID(wireKind.rawValue)
    let command: LiveCommand = switch wireKind {
    case .instructions:
      .appendInstructions(eventID: eventID, delegationID: append.delegationID, content: append.content)
    case .thinking:
      .appendThinking(eventID: eventID, delegationID: append.delegationID, content: append.content)
    case .commentary:
      .appendCommentary(eventID: eventID, delegationID: append.delegationID, content: append.content)
    }
    try await connection.sendControl(command, named: "live.append")
    guard append.kind == .commentary else { return }
    lastCommentarySentAt = clock.now()
    if append.origin == nil { results.record(append.content) }
  }

  @discardableResult
  func sendAppendIfPossible(_ append: PendingAppend, on connection: LiveConnection) async -> Bool {
    do {
      try await sendAppendThrowing(append, on: connection)
      return true
    } catch {
      return false
    }
  }

  func nextEventID(_ prefix: String) -> String {
    nextEventNumber += 1
    return "\(prefix)_\(nextEventNumber)"
  }
}
