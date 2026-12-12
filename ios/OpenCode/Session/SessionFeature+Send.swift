import ComposableArchitecture
import Foundation
extension SessionFeature {
  nonisolated struct PendingPrompt: Equatable, Sendable {
    /// A queued send posted mid-run: the run it waits behind keeps its model.
    var waitsBehindRun: Bool { wasRunning && delivery == .queue }
    var messageID: String
    var text: String
    var attachments: [OpenCodeOutgoingAttachment]
    var files: [ComposerFileAttachment] = []
    var wasRunning = false
    /// Voice owns its run separately; remembering its row must not keep a
    /// composer's `isAwaitingReply` alive after the server reports idle.
    var ownsRun = true
    var delivery: OpenCodeDelivery = .steer
    var requestEpoch: Int
    /// Applied (`POST …/model`) just before the prompt, as the TUI does: a
    /// pick made since the last send, or a draft's model.
    var model: OpenCodeModelRef?
    /// Agent Selection: applied (`POST …/agent`) just before the prompt, like
    /// `model`, when the session doesn't have it yet.
    var agent: String?
    /// Sent from the in-app browser's open page: read at delivery and
    /// folded into the body (`PromptPageContext`).
    var page: PageShareRequest?
    /// Structured autocomplete mentions folded into `PromptBody`.
    var mentions: OpenCodeAutocompleteMentions?
    /// Chosen autocomplete chips carried with the prompt for edit/restore.
    var chips: [ComposerAutocompleteChip] = []
  }

  /// Sends, failed sends, run errors, and undo.
  func reduceSending(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case .sharedSendRequested:
      guard let send = state.sharedSend else { return .none }
      state.sharedSend = nil
      // A pending request holds the composer: the share stays a draft.
      guard !state.hasPendingRequests else {
        state.composerFocusRequest += 1
        return .none
      }
      state.sharedMessageID = send.messageID
      state.sharedSessionID = send.sessionID
      // No finger asked for it: no tap.
      return sendComposer(delivery: .steer, isDeferred: true, in: &state)

    case .sendTapped, .queueTapped:
      let delivery: OpenCodeDelivery = if case .queueTapped = action { .queue } else { .steer }
      // Dictated into the draft, then sent: the audio held for another
      // press isn't needed.
      return .merge(releaseDictationHold(.sent), sendComposer(delivery: delivery, in: &state))

    case let .failedSendRetryTapped(id):
      // A move on its way sends it again once the session has moved.
      guard state.movingFailedSendID == nil, let failed = state.failedSends[id: id],
            state.session != nil || state.draftProject != nil else { return .none }
      haptics.play(.tap)
      return retry(failed, in: &state)

    case let .failedSendMoveTapped(id):
      guard state.movingFailedSendID == nil, let failed = state.failedSends[id: id], failed.isFolderGone,
            let session = state.session, let target = state.missingFolderMoveTarget else { return .none }
      haptics.play(.tap)
      state.movingFailedSendID = id
      let server = state.server
      AppLog.send.notice("\(id): \(session.id)'s folder is gone, moving it to its project's folder")
      return .run { send in
        do throws(OpenCodeClientError) {
          try await openCodeClient.moveSession(server, session.id, target.directory)
          await send(.missingFolderMoved(sessionID: session.id, messageID: failed.id, directory: target.directory))
        } catch {
          await send(.missingFolderMoveFailed(sessionID: session.id, messageID: failed.id, error))
        }
      }
      .cancellable(id: CancelID.missingFolderMove, cancelInFlight: true)

    case let .missingFolderMoved(sessionID, messageID, directory):
      if state.movingFailedSendID == messageID { state.movingFailedSendID = nil }
      AppLog.send.notice("\(sessionID) moved to its project's folder")
      // The server's move event says the same; the send can't wait for it.
      let moved = sessionMoved(sessionID, to: directory, in: &state)
      guard state.session?.id == sessionID, let failed = state.failedSends[id: messageID] else { return moved }
      return .merge(moved, retry(failed, in: &state))

    case let .missingFolderMoveFailed(sessionID, messageID, error):
      if state.movingFailedSendID == messageID { state.movingFailedSendID = nil }
      guard state.session?.id == sessionID, state.failedSends[id: messageID] != nil else { return .none }
      AppLog.send.error("\(sessionID) couldn’t move to its project's folder: \(error.logSummary)")
      state.failedSends[id: messageID]?.reason = FailedSend.moveFailedReason
      haptics.play(.error)
      return .none

    case let .sessionMoved(sessionID, directory):
      return sessionMoved(sessionID, to: directory, in: &state)

    case let .failedSendEditTapped(id):
      guard let failed = state.failedSends[id: id] else { return .none }
      haptics.play(.tap)
      removeFailedSend(id, from: &state)
      let cache = publishCache(state)
      returnToComposer(failed.pending, in: &state)
      // The sends that waited behind it go on.
      if state.hasMovingLocalPrompt { state.isAwaitingReply = true }
      return cache

    case let .failedSendDeleteTapped(id):
      guard state.failedSends[id: id] != nil else { return .none }
      haptics.play(.tap)
      removeFailedSend(id, from: &state)
      if state.hasMovingLocalPrompt { state.isAwaitingReply = true }
      return publishCache(state)

    case let .runErrorActionTapped(action):
      guard state.actionableRunErrorActions.contains(action), let session = state.session else { return .none }
      switch action {
      case .tryAgain:
        // V2 has no retry: the agent picks up from where the run stopped,
        // as a person would ask it in the TUI.
        haptics.play(.tap)
        let messageID = serverID.messageID()
        return submit(
          messageID: messageID, text: Self.tryAgainPrompt, attachments: [], files: [],
          delivery: .steer, page: nil, isRetry: false, in: &state
        )
      case .edit:
        guard let message = state.editableLastMessage, !state.isUndoingLastMessage else { return .none }
        haptics.play(.tap)
        state.isUndoingLastMessage = true
        let server = state.server
        // Like the TUI's /undo: hide the message and what followed, roll
        // back its file changes, and give its words back to edit.
        return .run { send in
          do throws(OpenCodeClientError) {
            try await openCodeClient.stageRevert(server, session.id, message.id)
            await send(.lastMessageUndone(sessionID: session.id, messageID: message.id, text: message.text, nil))
          } catch {
            await send(.lastMessageUndone(sessionID: session.id, messageID: message.id, text: message.text, error))
          }
        }
        .cancellable(id: CancelID.revert, cancelInFlight: true)
      case .compact:
        return .send(.sessionMenu(.compactTapped))
      case .switchModel:
        return .send(.modelButtonTapped)
      }

    case let .lastMessageUndone(sessionID, messageID, text, error):
      guard state.session?.id == sessionID else { return .none }
      guard !state.isRunning, state.isUndoingLastMessage else {
        state.isUndoingLastMessage = false
        return .none
      }
      state.isUndoingLastMessage = false
      if let error {
        haptics.play(.error)
        appendInfo(&state, "Couldn’t undo the message: \(error.message)")
        return .none
      }
      state.setRevertMessageID(messageID)
      fillComposerDraft(
        PendingPrompt(messageID: messageID, text: text, attachments: [], requestEpoch: 0),
        focus: false,
        in: &state
      )
      return publishCache(state)

    case let .revertToHereTapped(messageID):
      guard !state.isRunning,
            !state.isUndoingLastMessage,
            let session = state.session,
            let restored = state.restoredPrompt(for: messageID, uuid: uuid)
      else { return .none }
      haptics.play(.confirm)
      return stageRevert(messageID: messageID, sessionID: session.id, restoring: restored, into: &state)

    case let .messageReverted(sessionID, messageID, restored, error):
      guard state.session?.id == sessionID else { return .none }
      guard !state.isRunning, state.isUndoingLastMessage else {
        state.isUndoingLastMessage = false
        return .none
      }
      state.isUndoingLastMessage = false
      if let error { return reportRevertError(error, in: &state) }
      state.setRevertMessageID(messageID)
      fillComposerDraft(restored, in: &state)
      return publishCache(state)

    case .redoTapped:
      guard let session = state.session, session.revertMessageID != nil else { return .none }
      state.isUndoingLastMessage = false
      haptics.play(.tap)
      let server = state.server
      return .run { send in
        do throws(OpenCodeClientError) {
          try await openCodeClient.clearRevert(server, session.id)
          await send(.redone(sessionID: session.id, nil))
        } catch {
          await send(.redone(sessionID: session.id, error))
        }
      }
      .cancellable(id: CancelID.revert, cancelInFlight: true)

    case let .redone(sessionID, error):
      guard state.session?.id == sessionID else { return .none }
      if let error { return reportRevertError(error, in: &state) }
      // The turn is back, so its words leave the composer, unless the
      // reader has started editing them (then, like the TUI and desktop,
      // Redo leaves the composer alone).
      state.setRevertMessageID(nil)
      state.clearUntouchedUndoDraft()
      return publishCache(state)

    case let .revertChanged(sessionID, messageID, committed):
      guard state.session?.id == sessionID else { return .none }
      if committed {
        state.clearUntouchedUndoDraft()
        state.dropUndone()
        state.setRevertMessageID(nil)
      } else {
        if messageID == nil { state.clearUntouchedUndoDraft() }
        state.setRevertMessageID(messageID)
      }
      return .send(.refreshRequested(.invalidation))

    case let .nonSendNewlineInserted(text):
      guard !state.hasLiveDictation, state.dictationHold == nil else { return .none }
      state.nonSendNewlineDraft = text
      return .none

    case .returnKeyTapped:
      // A vertical-axis TextField inserts "\n" instead of firing onSubmit;
      // the view detects that single appended newline and routes it here.
      guard state.returnKeySends,
            state.nonSendNewlineDraft != state.draft,
            state.draft.hasSuffix("\n") else { return .none }
      state.draft.removeLast()
      if state.isAnsweringRequest {
        // The answer stands as it is: a choice, or the bar's words.
        return sendRequestBar(&state)
      }
      guard state.hasPromptContent else { return .none }
      return .send(.sendTapped)

    case .commandReturnTapped:
      guard !state.hasLiveDictation, state.dictationHold == nil else { return .none }
      if state.isAnsweringRequest {
        return sendRequestBar(&state)
      }
      guard state.canSendPrompt else { return .none }
      return .send(.sendTapped)

    default:
      passes = true
      return .none
    }
  }

  /// Sends the composer's draft, or answers the docked request when the bar holds it.
  func sendComposer(
    delivery: OpenCodeDelivery,
    isDeferred: Bool = false,
    keepsDictation: Bool = false,
    in state: inout State
  ) -> Effect<Action> {
    state.dictationSendPending = false
    // The bar is a pending request's answer: Send answers it.
    if state.isAnsweringRequest { return sendRequestBar(&state) }
    // Earlier sends still on their way never hold this one up: the
    // outbox delivers them in order while each shows at once.
    // A lingering keyboard submit must not turn an answer into chat input.
    // A recorded message finalizing on its own (`sendingDictation`) was
    // sent before the request arrived: it goes as the message it was.
    guard !state.hasPendingRequests || keepsDictation else { return .none }
    LabMarks.mark("send_tap", sessionID: state.session?.id)
    // Both delivery modes are admitted to the inbox. Steering promotes at
    // the next step; an explicit queue waits until the response completes.
    let typed = state.draft.trimmingCharacters(in: .whitespacesAndNewlines)
    let rawDraft = state.draft
    // A shared location rides at the top of the text, where the agent
    // reads it and the transcript turns it into a card.
    let text = state.pendingLocation?.prompt(with: typed) ?? typed
    let attachments = state.pendingAttachments
    let files = state.pendingFiles
    guard state.hasPromptContent else {
      forgetSharedSend(&state)
      return .none
    }
    if state.session == nil, state.draftProject == nil {
      forgetSharedSend(&state)
      state.openProjectPicker()
      return .none
    }
    guard !files.contains(where: \.isFailed) else {
      forgetSharedSend(&state)
      state.sendAfterUploads = nil
      haptics.play(.error)
      return .none
    }
    if files.contains(where: \.isUploading) {
      // The message goes as soon as the last upload lands.
      if !isDeferred { haptics.play(.tap) }
      state.sendAfterUploads = delivery
      return .none
    }
    state.sendAfterUploads = nil
    if !isDeferred {
      haptics.play(.tap)
      playSendSound(state)
    }
    let stopDictating = keepsDictation ? .none : stopDictation(&state)
    state.dictationError = nil
    let savedDraft = state.draftState
    let sentChips = state.autocomplete.chips
    let autocompleteResolution = !sentChips.isEmpty
      ? ComposerAutocompleteDraftResolution.resolve(draft: rawDraft, sentPromptText: text, chips: sentChips)
      : nil
    state.autocomplete.clearForSend()
    state.draftState = .init()
    if case let .command(cmd) = autocompleteResolution {
      state.sharedMessageID = nil
      let existingSessionID = state.session?.id
      let draftDirectory = state.draftProject?.directory
      let clientSessionID: String? = if existingSessionID == nil {
        state.sharedSessionID ?? state.callSessionID ?? serverID.sessionID()
      } else {
        nil
      }
      state.sharedSessionID = nil
      let cancelRevert = state.settleRevertForNewPrompt()
      state.noteOwnSend()
      state.supersedeRunWork()
      let windowReset = state.browsingWindowStartID != nil ? scheduleWindowReset(state) : .none
      state.browsingWindowStartID = nil
      state.isAwaitingReply = true
      let server = state.server
      let openCodeClient = openCodeClient
      AppLog.send.info("command send: session=\(existingSessionID ?? clientSessionID ?? "none") length=\(cmd.argumentsText.count)")
      return .merge(
        stopDictating,
        .cancel(id: CancelID.autocompleteAutoRun),
        cancelRevert,
        windowReset,
        .run { send in
          do throws(OpenCodeClientError) {
            let sessionID: String
            if let existingSessionID {
              sessionID = existingSessionID
            } else if let draftDirectory {
              let created = try await openCodeClient.createSession(server, draftDirectory, clientSessionID)
              await send(.sessionCreated(created))
              sessionID = created.id
            } else {
              return
            }
            try await openCodeClient.sendCommand(
              server,
              sessionID,
              cmd.name,
              cmd.argumentsText,
              cmd.mentions,
              delivery
            )
            await send(.autocomplete(.commandFinished(.success(sessionID))))
          } catch {
            await send(
              .autocomplete(
                .commandFinished(
                  .failure(ComposerCommandFailure(error: error, draft: savedDraft))
                )
              )
            )
          }
        }
        .cancellable(id: CancelID.autocompleteCommand, cancelInFlight: true)
      )
    }
    let messageID = state.sharedMessageID ?? serverID.messageID()
    state.sharedMessageID = nil
    var mentions: OpenCodeAutocompleteMentions?
    var sentText = text
    if case let .prompt(augmentation) = autocompleteResolution {
      if !augmentation.mentions.isEmpty { mentions = augmentation.mentions }
      // Session chips go as `@session:<id>`, as desktop sends them.
      if let rewritten = augmentation.text { sentText = rewritten }
    }
    // Their titles are known: the sent bubble's chips show them at once.
    for case let .session(session) in sentChips.map(\.item.payload) where state.sessionLinks[session.id] == nil {
      state.sessionLinks[session.id] = .session(title: session.title, parentID: nil)
    }
    return .merge(
      stopDictating,
      .cancel(id: CancelID.autocompleteAutoRun),
      submit(
        messageID: messageID,
        text: sentText,
        attachments: attachments,
        files: files,
        delivery: delivery,
        page: nil,
        mentions: mentions,
        chips: sentChips,
        isRetry: false,
        in: &state
      )
    )
  }

  /// A finished recording that won't be sent: its words go to the draft of
  /// the session it was meant for, here, in a subagent of this family, or
  /// through Home for another session.
  func keepUnsent(_ sending: State.SendingDictation, in state: inout State) -> Effect<Action> {
    if sending.sessionID == state.session?.id {
      state.keepAsDraft(sending.draft)
      return .none
    }
    if let target = sending.sessionID, state.familySessions.contains(where: { $0.id == target }) {
      state.familyDrafts[target, default: .init()].append(sending.draft)
      return .none
    }
    let target = SharedDraftTarget(sessionID: sending.sessionID)
    return .send(.delegate(.keepDraft(target, SharedComposerDraft(composer: sending.draft))))
  }

  /// Streams one composer file to the server. Progress and the result route
  /// back by ID, so a family switch that parks the draft keeps it moving.
  func upload(_ id: UUID, in state: inout State) -> Effect<Action> {
    var target: ComposerFileAttachment?
    updateFile(id, in: &state) { file in
      file.status = .uploading(sent: 0)
      target = file
    }
    guard let file = target else { return .none }
    return ComposerAttachmentsFeature.upload(
      file,
      server: state.server,
      directory: state.effectiveDirectory,
      supportsFileUploads: state.supportsFileUploads,
      openCodeClient: openCodeClient
    )
    .map(Action.composerAttachments)
  }

  /// Applies `change` to the file wherever its draft currently lives.
  func updateFile(_ id: UUID, in state: inout State, _ change: (inout ComposerFileAttachment) -> Void) {
    if let index = state.pendingFiles.firstIndex(where: { $0.id == id }) {
      change(&state.pendingFiles[index])
      return
    }
    if let index = state.parkedComposer?.files.firstIndex(where: { $0.id == id }) {
      change(&state.parkedComposer!.files[index])
      return
    }
    for key in state.familyDrafts.keys {
      guard let index = state.familyDrafts[key]?.files.firstIndex(where: { $0.id == id }) else { continue }
      change(&state.familyDrafts[key]!.files[index])
      return
    }
  }

  /// Completes a send that was waiting on uploads once none remain in flight.
  func sendIfUploadsFinished(_ state: inout State) -> Effect<Action> {
    // A request took the composer meanwhile: the message keeps waiting,
    // with its uploads, and goes once the composer is the session's again.
    guard !state.isAnsweringRequest else { return .none }
    guard let delivery = state.sendAfterUploads, !state.isUploadingFiles else { return .none }
    state.sendAfterUploads = nil
    guard state.hasPromptContent else {
      forgetSharedSend(&state)
      return .none
    }
    return .send(.deferredSendReady(delivery))
  }

  /// The share sheet's IDs belong to its one send; a send that didn't go
  /// never hands them to the next one the person makes.
  func forgetSharedSend(_ state: inout State) {
    state.sharedMessageID = nil
    state.sharedSessionID = nil
  }

  /// Shows a message as sent and delivers it: a bubble in an idle session, a
  /// pending row (steering or queued) mid-run. A retry reuses the failed
  /// message's ID and doesn't fly from the composer, which it never left.
  func submit(
    messageID: String,
    text: String,
    attachments: [OpenCodeOutgoingAttachment],
    files: [ComposerFileAttachment],
    delivery: OpenCodeDelivery,
    page: PageShareRequest? = nil,
    mentions: OpenCodeAutocompleteMentions? = nil,
    chips: [ComposerAutocompleteChip] = [],
    isRetry: Bool,
    in state: inout State
  ) -> Effect<Action> {
    let target: SendTarget
    if let session = state.session {
      target = .existing(sessionID: session.id)
    } else if let directory = persistedDraftDirectory(for: messageID, isRetry: isRetry, in: state) ?? state.draftProject?.directory {
      state.draftProject = OpenCodeProject.folder(directory, among: state.projects)
      target = .newSession(directory: directory)
    } else {
      return .none
    }
    // A new prompt makes a staged undo final on the server, which drops what
    // it hid: they go here too, rather than coming back with the next read.
    let cancelRevert = state.settleRevertForNewPrompt()
    // Like a chat app, sending reads everything above it.
    state.noteOwnSend()
    // The composer's model as it is now, even for a retry: a pick made
    // since the send failed goes with it.
    let model = state.sendModel
    let agent = experimentalFeatures(.agentSelection) ? state.sendAgent : nil
    // Every send before the session exists goes to the one its first send creates.
    let lane: PromptOutbox.Lane
    if let session = state.session {
      lane = .session(session.id)
    } else {
      if state.outboxDraftID == nil { state.outboxDraftID = messageID }
      lane = .draft(state.outboxDraftID ?? messageID)
    }
    // A send moves the session on: a Stop still trying, or a read about the
    // run before, must not act on the run this send starts.
    state.supersedeRunWork()
    let wasRunning = state.isRunning
    let wasBrowsing = state.browsingWindowStartID != nil
    // Sending returns a browsing reader to the end: the window lets go of
    // the rows they were reading in this same update, not one frame into
    // the list's glide back.
    if !isRetry { state.browsingWindowStartID = nil }
    // Behind a failed or stopped send nothing goes until the reader acts, so
    // nothing is working; a retry is what lets the lane go again.
    if isRetry || !promptOutbox.isHeld(lane, serverKey: state.server.persistenceID) {
      state.isAwaitingReply = true
    }
    state.nextPromptRequestEpoch += 1
    let requestEpoch = state.nextPromptRequestEpoch
    state.promptStates[messageID] = .init(requestEpoch: requestEpoch)
    state.optimisticPromptIDs.insert(messageID)
    let pending = PendingPrompt(
      messageID: messageID, text: text, attachments: attachments, files: files,
      wasRunning: wasRunning, delivery: delivery, requestEpoch: requestEpoch, model: model, agent: agent, page: page,
      mentions: mentions, chips: chips
    )
    if wasRunning {
      enqueueRunningPrompt(pending, isRetry: isRetry, in: &state)
      state.sentDeliveries[messageID] = delivery
      if delivery == .queue, let model { state.queuedPicks[messageID] = model }
      if delivery == .queue, let agent { state.queuedAgentPicks[messageID] = agent }
      // A steering send flies off the composer into its dim bubble, like an
      // idle send into its bubble; a queued one flies into the pill instead.
      if !isRetry {
        state.lastSentItemID = messageID
        state.sendGeneration += 1
      }
    } else if isRetry, Self.containsMessage(messageID, in: state.items) {
      // A retried bubble keeps its place, ahead of the sends that waited behind it.
    } else {
      let previousFirstID = wasBrowsing ? nil : state.visibleItems.first?.id
      let rows = Self.promptRows(messageID: messageID, text: text, images: localImages(for: attachments, messageID: messageID), attachments: attachments, files: files)
      state.items.append(contentsOf: rows)
      state.retainRenderedWindowStart(previousFirstID: previousFirstID)
      if !isRetry, let last = rows.last {
        state.lastSentItemID = last.id
        state.sendGeneration += 1
      }
    }
    // Not waiting behind a run (a retry once it ended), it applies its own model.
    if !pending.waitsBehindRun {
      state.queuedPicks[messageID] = nil
      state.queuedAgentPicks[messageID] = nil
    }
    let backgroundKey = delivery == .steer ? claimAutoBackground(for: messageID, in: &state) : nil
    // A New Session the share sheet may already have made is the one this creates.
    let newSessionID = state.sharedSessionID
    state.sharedSessionID = nil
    return .merge(
      cancelRevert,
      wasBrowsing && !isRetry ? scheduleWindowReset(state) : .none,
      deliver(
        pending: pending, to: target, lane: lane, server: state.server,
        reconcileFirst: isRetry, backgroundKey: backgroundKey,
        // A call's or share sheet's session being made here: the send creates that one.
        newSessionID: newSessionID ?? (state.session == nil ? state.callSessionID : nil)
      )
    )
  }

  /// A steer moves the run's blocking shells to the background
  /// first, so the agent reads it next. Claimed once: work already moved, or
  /// being moved, isn't again.
  func claimAutoBackground(for messageID: String, in state: inout State) -> String? {
    guard let key = state.foregroundWork?.key,
          !state.movedWorkKeys.contains(key) else { return nil }
    state.movedWorkKeys.insert(key)
    state.autoBackgroundClaims[messageID] = key
    return key
  }

  func releaseAutoBackgroundClaim(_ messageID: String, in state: inout State) {
    guard let key = state.autoBackgroundClaims.removeValue(forKey: messageID) else { return }
    state.movedWorkKeys.remove(key)
  }

  /// Sound Effects' Send, only when Send Sound is on: the `.tap` already answers the finger.
  private func playSendSound(_ state: State) {
    guard !state.callOwnsAudio, experimentalFeatures(.soundEffects) else { return }
    @Shared(.soundEffectsSend) var sendSound
    if sendSound { soundEffects.play(.send) }
  }

  /// A pick waits for the next send. A draft's model goes with every send
  /// until its session exists (`sendModel`).
  func pick(_ model: OpenCodeModelRef, in state: inout State) {
    state.currentModel = model
    if state.session != nil { state.pendingModel = model }
  }

  /// `sessionID` now lives in `directory`. On its own screen, what was read
  /// in the old folder (requests, models, shells) is read again in the new
  /// one, and a read already on its way keeps the new folder.
  func sessionMoved(_ sessionID: String, to directory: String, in state: inout State) -> Effect<Action> {
    if let index = state.familySessions.firstIndex(where: { $0.id == sessionID }),
       state.familySessions[index].directory != directory {
      state.familySessions[index].directory = directory
    }
    state.voice?.sessionMoved(sessionID, to: directory)
    guard state.session?.id == sessionID, state.session?.directory != directory else { return .none }
    state.session?.directory = directory
    state.refresh?.directoryChanged = true
    return .merge(
      startPendingWork(&state, attempt: .initial),
      state.models.isEmpty ? reloadModels(&state) : .none,
      refreshShells(&state)
    )
  }

  /// Hands one prompt to the outbox, which delivers its lane's sends in
  /// order, and follows it: the run that follows, then the reply.
  func deliver(
    pending: PendingPrompt,
    to target: SendTarget,
    lane: PromptOutbox.Lane,
    server: OpenCodeServer,
    reconcileFirst: Bool = false,
    backgroundKey: String? = nil,
    newSessionID: String? = nil
  ) -> Effect<Action> {
    let job = Self.deliveryJob(
      to: target, server: server, reconcileFirst: reconcileFirst,
      client: openCodeClient, clock: clock, networkPath: networkPath, undeliveredPrompts: undeliveredPrompts,
      sessionNotifications: sessionNotifications, pageReader: pageReader
    )
    let destination = switch lane {
    case let .session(id): id
    case .draft: "a new session"
    }
    AppLog.send.info(
      "\(pending.messageID) \(reconcileFirst ? "retried" : "queued") for \(destination): \(pending.text.count) characters, "
        + "\(pending.attachments.count) attachments, \(pending.files.count) files, \(pending.delivery.rawValue)"
    )
    // Enqueued now, in the order of the taps; the effect only listens.
    let directory: String? = if case let .newSession(dir) = target { dir } else { nil }
    let statuses = promptOutbox.enqueue(
      pending, lane: lane, serverKey: server.persistenceID,
      backgroundKey: backgroundKey, newSessionID: newSessionID, directory: directory, job: job
    )
    return follow(statuses, pending: pending, server: server)
  }

  /// Reports a send's progress to this screen. Leaving the screen stops only
  /// the reporting: the outbox delivers it regardless.
  func follow(_ statuses: AsyncStream<PromptOutbox.Status>, pending: PendingPrompt, server: OpenCodeServer) -> Effect<Action> {
    let openCodeClient = openCodeClient
    let messageID = pending.messageID
    let requestEpoch = pending.requestEpoch
    return .run { send in
      var settled: (DeliveryOutcome, PendingPrompt)?
      for await status in statuses {
        switch status {
        case let .backgroundMoved(sessionID, key, error):
          await send(.moveToBackgroundFinished(sessionID: sessionID, key: key, error, isAutomatic: true))
        case let .updateFailed(sessionID, restoring, error):
          await send(.pendingInputUpdateFailed(sessionID: sessionID, inputID: messageID, restoring: restoring, error))
        case let .settled(outcome, current):
          settled = (outcome, current)
        case .backgroundUnused:
          await send(.autoBackgroundClaimLapsed(messageID: messageID, requestEpoch: requestEpoch))
        case .withdrawn, .stopped:
          return
        }
      }
      guard let settled else { return }
      let (outcome, current) = settled
      var latest = current
      latest.requestEpoch = requestEpoch
      let sessionID: String
      switch outcome {
      case let .failed(id, created, error):
        if let created { await send(.sessionCreated(created)) }
        await send(.promptFailed(sessionID: id, error, latest))
        return
      case .withdrawn:
        return
      case let .sent(id, created, appliedModel, appliedAgent):
        if let created { await send(.sessionCreated(created)) }
        if let appliedModel { await send(.modelApplied(sessionID: id, appliedModel)) }
        if let appliedAgent { await send(.agentApplied(sessionID: id, appliedAgent)) }
        sessionID = id
      }
      await send(.promptAdmitted(sessionID: sessionID, messageID: messageID, requestEpoch: requestEpoch))
      if latest.wasRunning {
        await send(.pendingInputsRequested(sessionID: sessionID))
      }
      // The optimistic local bubble covers the interim; wait for the run to
      // finish, then load the reply. Token streaming arrives with /api/event.
      do { try await openCodeClient.waitForIdle(server, sessionID) }
      catch { return }
      guard !Task.isCancelled else { return }
      await send(.replyCompleted(sessionID: sessionID))
    }
  }
}
