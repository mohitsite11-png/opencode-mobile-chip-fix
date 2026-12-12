import ComposableArchitecture
import Foundation

extension SessionFeature {
  /// Stop held these back before they were posted: each shows as a failed
  /// send with Retry and Delete, kept for screens that open later.
  func holdStoppedSends(_ stopped: [PendingPrompt], sessionID: String, in state: inout State) {
    for pending in stopped where state.promptStates[pending.messageID] != nil {
      let id = pending.messageID
      releaseAutoBackgroundClaim(id, in: &state)
      state.sentDeliveries[id] = nil
      state.deliveryOverrides[id] = nil
      undeliveredPrompts.keep(pending, reason: Self.stoppedReason, serverKey: state.server.persistenceID, sessionID: sessionID)
      markFailed(pending, reason: Self.stoppedReason, in: &state)
    }
    if !state.hasSteerOnItsWay, !state.isExternallyActive { state.isAwaitingReply = false }
  }

  /// A draft's Stop. Once its session exists (even before this screen has
  /// heard), it's that session's Stop: the screen moves to the session, then
  /// stops it as any session's Stop does. Before then, the session's creation
  /// and every send not yet admitted are called off, their words,
  /// attachments, and files go back to the composer ahead of anything typed
  /// since, in the order they were sent, and the next send starts afresh.
  func stopDraft(_ state: inout State) -> Effect<Action> {
    guard let draftID = state.outboxDraftID else { return .none }
    switch promptOutbox.stopDraft(.draft(draftID), serverKey: state.server.persistenceID) {
    case let .created(session):
      return .concatenate(.send(.sessionCreated(session)), .send(.interruptTapped))
    case let .cancelled(cancelled):
      state.outboxDraftID = nil
      guard !cancelled.isEmpty else { return .none }
      haptics.play(.cancel)
      for pending in cancelled.reversed() {
        let id = pending.messageID
        state.items.removeAll { Self.item($0, belongsTo: id) }
        state.queuedInputs.removeAll { $0.id == id }
        state.pendingPromptPositions[id] = nil
        state.queuedInputImages[id] = nil
        state.promptStates[id] = nil
        state.sentDeliveries[id] = nil
        state.deliveryOverrides[id] = nil
        state.optimisticPromptIDs.remove(id)
        state.cancelledInputIDs.insert(id)
        returnToComposer(pending, in: &state)
      }
      state.lastSentItemID = nil
      if !state.hasMovingLocalPrompt { state.isAwaitingReply = false }
      return .none
    }
  }

  /// Lays the outbox over what the screen restored (its cache or Home's
  /// snapshot), which never holds unadmitted sends: the session's sends
  /// still on their way, shown as the screen that sent them did and followed
  /// until they settle, and those admitted in the last couple of minutes,
  /// until the transcript has them. Running it twice adds nothing.
  func restoreOutbox(_ state: inout State) -> Effect<Action> {
    let lane: PromptOutbox.Lane
    if let session = state.session {
      lane = .session(session.id)
    } else if let draftID = state.outboxDraftID {
      lane = .draft(draftID)
    } else {
      return .none
    }
    let contents = promptOutbox.contents(serverKey: state.server.persistenceID, lane: lane)
    let promoted = Set(state.promotedPromptIDs).union(Self.promptIDs(in: state.items))
    for pending in contents.admitted {
      let id = pending.messageID
      guard state.promptStates[id] == nil, !promoted.contains(id), !state.cancelledInputIDs.contains(id),
            !state.queuedInputs.contains(where: { $0.id == id }) else { continue }
      showRestored(pending, admission: .admitted, in: &state)
    }
    var effects: [Effect<Action>] = []
    for entry in contents.unsent {
      let pending = entry.pending
      let id = pending.messageID
      guard state.promptStates[id] == nil, state.failedSends[id: id] == nil,
            !state.queuedInputs.contains(where: { $0.id == id }),
            let statuses = promptOutbox.statuses(id) else { continue }
      let restored = showRestored(pending, admission: .sent, in: &state)
      // Waiting behind a failed or stopped send, nothing is working.
      if !entry.isBlocked { state.isAwaitingReply = true }
      effects.append(follow(statuses, pending: restored, server: state.server))
    }
    promptOutbox.startIfNeeded(lane, serverKey: state.server.persistenceID)
    return .merge(effects)
  }

  /// Keeps a mid-run send in `queuedInputs` (steering in the transcript,
  /// queued in the pill) with its position, predecessor ordering, and images.
  func enqueueRunningPrompt(_ pending: PendingPrompt, isRetry: Bool = false, in state: inout State) {
    let id = pending.messageID
    let input = OpenCodePendingInput(
      id: id, text: pending.text, delivery: pending.delivery, files: pending.files.compactMap(\.reference),
      inlineFiles: Self.inlineFiles(messageID: id, attachments: pending.attachments)
    )
    // A retry goes ahead of the sends that waited behind it, as it's delivered.
    if isRetry, let behind = state.queuedInputs.firstIndex(where: { $0.id != id && state.promptStates[$0.id]?.admission == .sent }) {
      state.queuedInputs.insert(input, at: behind)
    } else {
      state.queuedInputs.append(input)
    }
    state.pendingPromptPositions[id] = .init(
      precedingPromptIDs: pendingPredecessors(state),
      precedingMessageIDs: Self.windowMessageIDs(in: state.items), requestEpoch: pending.requestEpoch
    )
    if pending.delivery == .steer { recordSteeringPredecessor(id, in: &state) }
    let images = localImages(for: pending.attachments, messageID: id)
    if !images.isEmpty { state.queuedInputImages[id] = images }
  }

  /// A send from an earlier screen, shown as that screen showed it.
  @discardableResult
  private func showRestored(_ pending: PendingPrompt, admission: State.PromptState.Admission, in state: inout State) -> PendingPrompt {
    state.nextPromptRequestEpoch += 1
    var pending = pending
    pending.requestEpoch = state.nextPromptRequestEpoch
    let id = pending.messageID
    state.promptStates[id] = .init(requestEpoch: pending.requestEpoch, admission: admission, ownsRun: pending.ownsRun)
    state.optimisticPromptIDs.insert(id)
    if pending.wasRunning {
      enqueueRunningPrompt(pending, in: &state)
      if admission == .sent { state.sentDeliveries[id] = pending.delivery }
      if pending.waitsBehindRun, let model = pending.model, state.queuedPicks[id] == nil { state.queuedPicks[id] = model }
      if pending.waitsBehindRun, let agent = pending.agent, state.queuedAgentPicks[id] == nil { state.queuedAgentPicks[id] = agent }
    } else if !Self.containsMessage(id, in: state.items) {
      let previousFirstID = state.visibleItems.first?.id
      state.items.append(contentsOf: Self.promptRows(
        messageID: id, text: pending.text, images: localImages(for: pending.attachments, messageID: id),
        attachments: pending.attachments, files: pending.files
      ))
      state.retainRenderedWindowStart(previousFirstID: previousFirstID)
      state.pinBrowsingWindowIfNeeded()
    }
    return pending
  }

  /// A delivery's outcome is this screen's when it's for the session on
  /// screen or, on a draft, for one of its own sends to the session the
  /// draft is creating (which this screen may not have heard of yet).
  static func ownsDelivery(sessionID: String?, messageID: String, in state: State) -> Bool {
    guard let sessionID else { return true }
    if let current = state.session?.id { return current == sessionID }
    return state.promptStates[messageID] != nil
  }

  /// A sent message's images under the IDs the server's decoder gives them
  /// (`<message>-img-<n>`, `n` its place among all the message's files,
  /// Pasted Text cards included), from the steering row through delivery
  /// and the read after it, so its thumbnails keep their images and never
  /// redraw as the message is delivered.
  func localImages(for attachments: [OpenCodeOutgoingAttachment], messageID: String) -> [OpenCodeImageAttachment] {
    attachments.enumerated().compactMap { index, attachment in
      attachment.isImage
        ? OpenCodeImageAttachment(
            id: "\(messageID)-img-\(index)",
            data: attachment.data,
            mediaHash: attachment.mediaHash,
            name: attachment.name,
            mime: attachment.mime,
            byteCount: attachment.byteCount
          )
        : nil
    }
  }

  /// A prompt's user rows as the server's decoder names them: images, then
  /// files, then text.
  nonisolated static func promptRows(
    messageID: String,
    text: String,
    source: OpenCodePromptSource? = nil,
    images: [OpenCodeImageAttachment],
    fileReferences: [OpenCodeFileReference],
    inlineFiles: [OpenCodeTranscriptFile]
  ) -> [OpenCodeTranscriptItem] {
    let transcriptFiles = fileReferences.enumerated().map { index, file in
      OpenCodeTranscriptFile(id: "\(messageID)-file-\(index)", name: file.name, mime: file.mime, path: file.path)
    } + inlineFiles
    var rows: [OpenCodeTranscriptItem] = []
    if !images.isEmpty { rows.append(.userImages(id: "\(messageID)-images", images: images)) }
    if !transcriptFiles.isEmpty { rows.append(.userFiles(id: "\(messageID)-files", files: transcriptFiles)) }
    if !text.isEmpty { rows.append(.userText(id: messageID, text: text, source: source)) }
    return rows
  }

  nonisolated static func promptRows(
    messageID: String,
    text: String,
    images: [OpenCodeImageAttachment],
    attachments: [OpenCodeOutgoingAttachment],
    files: [ComposerFileAttachment]
  ) -> [OpenCodeTranscriptItem] {
    promptRows(
      messageID: messageID, text: text, images: images,
      fileReferences: files.compactMap(\.reference),
      inlineFiles: inlineFiles(messageID: messageID, attachments: attachments)
    )
  }

  /// Inline attachments that aren't images, as the server's decoder names
  /// them (indices count images too): file chips and Pasted Text cards.
  nonisolated static func inlineFiles(messageID: String, attachments: [OpenCodeOutgoingAttachment]) -> [OpenCodeTranscriptFile] {
    attachments.enumerated().compactMap { index, attachment in
      guard !attachment.isImage else { return nil }
      let text = attachment.pastedText
      return OpenCodeTranscriptFile(
        id: "\(messageID)-file-inline-\(index)",
        name: attachment.name ?? (text == nil ? "File" : PastedText.name),
        mime: attachment.mime,
        text: text,
        pasted: attachment.pasted,
        mediaHash: attachment.mediaHash,
        byteCount: attachment.byteCount
      )
    }
  }

  /// Sends a failed message again from its own place in the outbox, ahead
  /// of the sends that waited behind it. In an idle session its bubble
  /// stays where it is; mid-run it becomes a pending row again.
  func retry(_ failed: FailedSend, in state: inout State) -> Effect<Action> {
    removeFailedSend(failed.id, from: &state, leavesOutbox: false, keepsBubble: !state.isRunning)
    // The same ID and delivery: the server admits an ID once, so a send
    // that landed after all can't arrive twice.
    let pending = failed.pending
    return submit(
      messageID: failed.id, text: pending.text, attachments: pending.attachments, files: pending.files,
      delivery: pending.delivery, page: pending.page, mentions: pending.mentions, chips: pending.chips,
      isRetry: true, in: &state
    )
  }

  /// The message stays where the reader saw it go, now as a failed bubble: a
  /// pending row (steering or queued) becomes one at the end. It stays
  /// optimistic, so refreshes carry it until Retry, Edit, or Delete.
  func markFailed(_ pending: PendingPrompt, reason: String, in state: inout State) {
    let id = pending.messageID
    state.promptStates[id] = nil
    state.pendingPromptPositions[id] = nil
    state.queuedInputs.removeAll { $0.id == id }
    let images = state.queuedInputImages.removeValue(forKey: id)
    if !Self.containsMessage(id, in: state.items) {
      let previousFirstID = state.visibleItems.first?.id
      state.items.append(contentsOf: Self.promptRows(
        messageID: id, text: pending.text, images: images ?? localImages(for: pending.attachments, messageID: id),
        attachments: pending.attachments, files: pending.files
      ))
      state.retainRenderedWindowStart(previousFirstID: previousFirstID)
      state.pinBrowsingWindowIfNeeded()
    }
    state.optimisticPromptIDs.insert(id)
    state.failedSends[id: id] = FailedSend(pending: pending, reason: reason)
  }

  /// Retry, Edit, and Delete all take the failed bubble away first. Edit and
  /// Delete also take it out of the outbox, so the sends behind it go on.
  func removeFailedSend(_ id: String, from state: inout State, leavesOutbox: Bool = true, keepsBubble: Bool = false) {
    state.failedSends.remove(id: id)
    if state.movingFailedSendID == id { state.movingFailedSendID = nil }
    if !keepsBubble {
      state.queuedPicks[id] = nil
      state.queuedAgentPicks[id] = nil
      state.items.removeAll { Self.item($0, belongsTo: id) }
      state.optimisticPromptIDs.remove(id)
    }
    undeliveredPrompts.resolve(messageIDs: [id])
    if leavesOutbox { promptOutbox.withdraw(id) }
    // A draft whose only sends are gone is unsent again: its project can
    // change, and the next send starts a fresh lane.
    if leavesOutbox, state.session == nil, state.failedSends.isEmpty, state.items.isEmpty,
       !state.promptStates.keys.contains(where: { $0 != id }) {
      state.outboxDraftID = nil
    }
  }

  /// Failed sends kept for this session (or this draft's failed create)
  /// that the screen doesn't show yet: leaving and coming back keeps them.
  /// One the transcript already holds from the server landed after all.
  func restoreFailedSends(_ state: inout State) {
    for entry in undeliveredPrompts.entries(serverKey: state.server.persistenceID, sessionID: state.session?.id)
    where state.failedSends[id: entry.pending.messageID] == nil {
      let id = entry.pending.messageID
      if Self.containsMessage(id, in: state.items), !state.optimisticPromptIDs.contains(id) {
        undeliveredPrompts.resolve(messageIDs: [id])
        promptOutbox.settle([id])
      } else {
        markFailed(entry.pending, reason: entry.reason, in: &state)
      }
    }
  }

  /// Hands Home the confirmed transcript again, so its cache drops what left.
  func publishCache(_ state: State) -> Effect<Action> {
    guard let session = state.session else { return .none }
    return .send(.acceptedTranscriptUpdated(sessionID: session.id, items: state.cacheableItems))
  }
}
