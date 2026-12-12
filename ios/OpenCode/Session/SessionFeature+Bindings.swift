import ComposableArchitecture
import Foundation
extension SessionFeature {

  /// The call, Raise to Talk, bindings, and the Project sheet's folders.
  func reduceCallAndBindings(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case .raisedToEar:
      // Starts a call, never ends one: the ear isn't a toggle. Nor from a
      // screen under another, which the reader can't see.
      guard state.voice == nil, state.isVoiceAvailable, !state.isCovered else { return .none }
      // The phone comes near the face while dictating too; a call would
      // take the mic and end the recording.
      guard !state.dictationBlocksRaise(at: date.now) else { return .none }
      CallTrigger.raiseToTalk.log()
      if let waiting = callAfterDictation(&state, atEar: true) { return waiting }
      // In order: the call must exist before it hears it's at the ear.
      return .concatenate(.send(.voiceTapped), .send(.atEarChanged(true)))

    case let .atEarChanged(atEar):
      guard state.voice != nil else { return .none }
      return .send(.voice(.presented(.atEarChanged(atEar))))

    case let .copyTextTapped(text):
      guard !text.isEmpty else { return .none }
      haptics.play(.tap)
      let pasteboard = pasteboard
      return .run { _ in await pasteboard.setString(text) }

    case let .quoteTextTapped(text):
      guard let quoted = MarkdownQuote.blockquote(from: text) else { return .none }
      let base = state.hasLiveDictation ? state.composerWithoutDictation.text : state.draft
      state.setTyped(MarkdownQuote.append(quoted, to: base))
      if state.isAnsweringRequest { state.applyBarEdit() } else { state.clearEditedUndoDraft() }
      state.composerFocusRequest += 1
      haptics.play(.tap)
      return .none

    case .voiceTapped:
      if state.voice != nil {
        return .send(.voice(.presented(.endTapped)))
      }
      if let waiting = callAfterDictation(&state, atEar: false) { return waiting }
      return startCall(&state)

    case let .callAudioYielded(atEar):
      guard state.voice == nil else { return .none }
      let start = startCall(&state)
      guard atEar, state.voice != nil else { return start }
      return .merge(start, .send(.atEarChanged(true)))

    case let .callSessionResponse(result):
      guard state.callSessionID != nil else { return .none }
      state.callSessionID = nil
      guard case let .success(session) = result, state.session == nil else { return .none }
      return .send(.sessionCreated(session))

    case let .voice(.presented(.delegate(.sessionCreated(session)))):
      // The call's first request on this draft created its session.
      guard state.session == nil else { return .none }
      return .send(.sessionCreated(session))

    case let .voice(.presented(.delegate(.promptAdmitted(sessionID)))):
      guard state.session?.id == sessionID else { return .none }
      return .send(.voicePromptAdmitted(sessionID: sessionID))

    case let .voicePromptAdmitted(sessionID):
      guard state.session?.id == sessionID else { return .none }
      // Spoken into the session, it reads what's above it, as a send does.
      state.noteOwnSend()
      // Reuse the outbox's delivery/echo guards: an early SSE delivery stays
      // delivered, and a late admission never duplicates an existing row.
      let restored = restoreOutbox(&state)
      return .merge(
        restored,
        fetchQueuedInputs(server: state.server, sessionID: sessionID),
        .send(.refreshRequested(.invalidation))
      )

    case let .voice(.presented(.delegate(.openSession(session, toolID)))):
      // The delegator moved the screen; Home switches sessions, and the
      // call follows.
      return .send(.delegate(.openSession(session, toolID: toolID)))
    case let .voice(.presented(.delegate(.setPinned(session, pinned)))):
      return .send(.delegate(.setPinned(session, pinned)))
    case let .voice(.presented(.delegate(.openDraft(directory)))):
      return .send(.delegate(.openDraft(directory)))
    case let .voice(.presented(.delegate(.modelSwitched(sessionID, model)))):
      // The delegator already saved it on the server (a draft keeps it for
      // its first send); only the model button follows, and a pick waiting
      // for the next send gives way to it. Asked for aloud, it's a pick like
      // one from the picker: a new session starts on it.
      rememberPick("\(model.providerID)/\(model.id)", in: &state)
      guard sessionID == state.session?.id else {
        // A family member off screen: its pick gives way too.
        if let sessionID, let index = state.familySessions.firstIndex(where: { $0.id == sessionID }) {
          state.familySessions[index].model = model
          state.familyPendingModels[sessionID] = nil
        }
        return .none
      }
      state.currentModel = model
      state.pendingModel = nil
      if let sessionID { state.modelApplied(model, sessionID: sessionID) }
      return .none

    case let .voice(.presented(.delegate(.pendingModelApplied(sessionID, model)))):
      // A delegation applied the pick before its prompt, as a typed send
      // would; one picked since still waits.
      state.modelApplied(model, sessionID: sessionID)
      return .none

    case let .modelApplied(sessionID, model):
      state.modelApplied(model, sessionID: sessionID)
      return .none

    case let .voice(.presented(.delegate(.pickWaiting(sessionID, model)))):
      // A session the call created couldn't take the draft's model: it
      // waits here, shown on the model button, for the next send.
      guard state.session?.id == sessionID else { return .none }
      state.currentModel = model
      state.pendingModel = model
      return .none

    case .voice(.presented(.delegate(.ended))):
      // A call hung up from its bar stays while the scope sweeps out, then
      // the composer returns; a dismissed failure was never showing the bar.
      guard state.voice?.phase == .ended else {
        state.voice = nil
        return .none
      }
      return .run { send in
        try await clock.sleep(for: .seconds(DotScopeSimulation.exitDuration))
        await send(.voiceExitFinished)
      }
      .cancellable(id: CancelID.voiceExit, cancelInFlight: true)

    case .voice(.presented(.start)):
      // Try Again on a failed call: like starting one, it takes the mic,
      // and the words heard so far wait in the draft.
      return .merge(.cancel(id: CancelID.voiceExit), yieldDictation(&state))

    case .voiceExitFinished:
      if state.voice?.phase == .ended { state.voice = nil }
      return .none

    case .voice:
      return .none

    case .binding(\.draft):
      return draftEdited(&state)

    case let .autocomplete(.textEdited(text, caret)):
      // The binding's edit and the caret it left, in one pass.
      if state.draft != text { state.draft = text }
      let edited = draftEdited(&state)
      guard case let .moved(offset) = caret else { return edited }
      return .merge(edited, reduceAutocomplete(.caretChanged(offset), &state))

    case let .autocomplete(action):
      return reduceAutocomplete(action, &state)

    case .projectPickerDismissed:
      // Folders are browsed only while the Project sheet is open. Cleared
      // once it has gone, so its stack never changes while it slides away.
      if state.activePicker != .project { state.folderBrowser = nil }
      // Session Media's history reads end with its sheet.
      if state.activePicker != .media { state.sessionMedia = nil }
      return .none

    case let .folderBrowser(.presented(.delegate(.selected(directory)))):
      return .send(.projectPicked(.folder(directory, among: state.projects)))

    case .folderBrowser:
      return .none

    case .composerSwipedUp:
      guard !state.hasLiveDictation, state.dictationHold == nil else { return .none }
      haptics.play(.tap)
      state.composerFocusRequest += 1
      return .none

    case .binding:
      return .none

    // Everything else goes on down the chain. Listed rather than `default`,
    // so a new action won't compile until it's routed.
    case .task, .firstContentFrameRendered, .previewStateReplaced, .workingRunElapsed, .visibilityChanged,
         .resyncDelayElapsed, .resyncMinimumElapsed, .viewAcknowledged, .refreshRequested, .refreshResponse, .watchdogElapsed,
         .acceptedTranscriptUpdated, .eventStreamConnected, .contentBatch, .messageInvalidated,
         .externalRunStateChanged, .transcriptBrowsingChanged, .renderedWindowSettled, .newMessagesPassed, .newMessagesFit,
         .showEarlierTapped, .fillEarlierHistory, .earlierHistoryResponse,
         .sendTapped, .sharedSendRequested, .queueTapped, .returnKeyTapped, .commandReturnTapped, .nonSendNewlineInserted, .dictation, .sceneActiveChanged,
         .sceneEnteredBackground, .pollingPauseChanged, .browser, .linkMenu, .linkTapped,
         .universalLinkResponse, .sessionLinksAppeared, .visibleScreenChanged, .deferredSendReady, .interruptTapped, .interruptAcknowledged,
         .interruptFailed, .interruptResumed, .runStateRead, .strandedSteerSendFailed, .sessionCreated,
         .promptFailed, .promptAdmitted, .promptEchoResponse, .remotePromptMissing, .replyCompleted,
         .transcriptResponse, .modelButtonTapped, .modelListOpened, .modelListClosed, .modelsResponse, .catalogChanged,
         .modelPicked, .modelPickedWithLevel, .modelLevelPicked, .modelRowLevelChanged,
         .variantPicked, .toggleFavoriteModel, .showAllModelsToggled, .agentsRequested, .agentsResponse, .agentPicked, .agentApplied,
         .projectButtonTapped, .projectPicked,
         .draftProjectTapped, .starterPromptTapped, .familyPicked, .subagentTapped, .familyRefreshRequested, .familyResponse, .sessionSnapshotUpdated,
         .familyRunStateChanged, .activeSessionsRead, .familySessionRenamed, .familySessionDeleted, .shellsResponse,
         .shellStarted, .shellEnded, .jobsResponse, .jobUpdated, .stopScriptTapped, .stopSubagentTapped, .stopFinished, .shellOutputTapped, .shellOutput, .backgroundHintElapsed,
         .moveToBackgroundTapped, .moveToBackgroundFinished, .autoBackgroundClaimLapsed, .composerAttachments,
         .failedSendRetryTapped, .failedSendEditTapped, .failedSendDeleteTapped,
         .failedSendMoveTapped, .missingFolderMoved, .missingFolderMoveFailed, .sessionMoved,
         .runErrorActionTapped, .lastMessageUndone, .revertToHereTapped,
         .messageReverted, .redoTapped, .redone, .revertChanged,
         .pendingRequestsResponse, .requestsConnectionChanged, .pendingInputsResponse,
         .pendingInputsRequested, .inputQueueChanged, .pendingInputSendNowTapped,
         .pendingInputMoveToQueueTapped, .pendingInputCancelTapped, .pendingInputUpdateFailed,
         .inputEnqueued, .inputCancelled, .requestsChanged, .requestDock, .sessionInfoTapped, .reportProblemTapped, .sendFeedbackTapped, .sessionMenu,
         .sessionSheet, .sessionMediaTapped, .sessionMedia, .delegate:
      passes = true
      return .none
    }
  }

  /// Dictation must let go of the audio session before a call configures
  /// it. While it's recording, finalizing or holding the session, the call
  /// starts only once it has (`callAudioYielded`); otherwise at once.
  private func callAfterDictation(_ state: inout State, atEar: Bool) -> Effect<Action>? {
    guard state.dictationPhase != .idle || dictation.holdsAudio() else { return nil }
    guard state.callsFromRoot || state.session != nil || state.draftProject != nil else { return nil }
    return .concatenate(yieldDictation(&state), .send(.callAudioYielded(atEar: atEar)))
  }

  /// Starts a call on this screen's session or draft, or asks the root to.
  private func startCall(_ state: inout State) -> Effect<Action> {
    if state.callsFromRoot {
      // The call takes the mic, as below; the root owns the call.
      return .merge(yieldDictation(&state), .send(.delegate(.callRequested)))
    }
    return .merge(warmPhoneConnection(state), startOwnCall(&state))
  }

  /// A phone-key GPT-Live call warms its connection as it starts, while its
  /// audio and context get ready: the screen stops warming after a quiet minute.
  private func warmPhoneConnection(_ state: State) -> Effect<Action> {
    guard state.voiceRoute.warmsPhoneConnection,
          let key = state.openAIAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty
    else { return .none }
    @Dependency(\.liveSocketWarmer) var liveSocketWarmer
    return .run { _ in liveSocketWarmer.warm(key) }
  }

  private func startOwnCall(_ state: inout State) -> Effect<Action> {
    if let session = state.session {
      // The call takes the mic: like any interruption, the words heard
      // so far wait in the draft.
      let stop = yieldDictation(&state)
      var voice = VoiceFeature.State(server: state.server, session: session)
      var active = state.activeFamilySessionIDs
      if state.isRunning { active.insert(session.id) }
      voice.replyWatch.activeSessionIDs = active
      voice.viewing = state.browser.viewing
      state.voice = voice
      state.syncVoiceTarget()
      return stop
    }
    // On a draft the call starts at once and an empty session is created
    // in the draft's project for it; the call moves onto it when it
    // lands. Should that fail, the call's first request creates it.
    guard let project = state.draftProject else {
      state.openProjectPicker()
      return .none
    }
    let stop = yieldDictation(&state)
    var voice = VoiceFeature.State(server: state.server, draftDirectory: project.directory, model: state.currentModel)
    voice.replyWatch.activeSessionIDs = state.activeFamilySessionIDs
    voice.viewing = state.browser.viewing
    state.voice = voice
    guard state.canChooseProject else { return stop }
    let sessionID = serverID.sessionID()
    state.callSessionID = sessionID
    // A request the call makes before it lands creates the same session.
    state.voice?.draftSessionID = sessionID
    let server = state.server
    let create: Effect<Action> = .run { send in
      do throws(OpenCodeClientError) {
        await send(.callSessionResponse(.success(try await openCodeClient.createSession(server, project.directory, sessionID))))
      } catch {
        await send(.callSessionResponse(.failure(error)))
      }
    }
    return .merge(stop, create)
  }

  /// The draft changed in the field. A keyboard edit mid-dictation wins: stop
  /// transcribing rather than letting the next volatile result clobber what
  /// the user typed. Return's newline alone is a send, not a new answer.
  private func draftEdited(_ state: inout State) -> Effect<Action> {
    if !state.isOnlyReturn(state.draft) { state.applyBarEdit() }
    state.clearEditedUndoDraft()
    return .merge(
      stopDictation(&state),
      ComposerAutocompleteReducer.draftChanged(
        in: &state,
        client: openCodeClient,
        clock: clock,
        cancelCatalogID: CancelID.autocompleteCatalog,
        cancelCommandsID: CancelID.autocompleteCommands,
        cancelFilesID: CancelID.autocompleteFiles,
        cancelSessionsID: CancelID.autocompleteSessions,
        cancelAutoRunID: CancelID.autocompleteAutoRun
      )
    )
  }

  private func reduceAutocomplete(_ action: ComposerAutocompleteAction, _ state: inout State) -> Effect<Action> {
    ComposerAutocompleteReducer.reduce(
      action,
      in: &state,
      client: openCodeClient,
      clock: clock,
      uuid: { uuid() },
      haptics: haptics,
      cancelCatalogID: CancelID.autocompleteCatalog,
      cancelCommandsID: CancelID.autocompleteCommands,
      cancelFilesID: CancelID.autocompleteFiles,
      cancelSessionsID: CancelID.autocompleteSessions,
      cancelAutoRunID: CancelID.autocompleteAutoRun,
      cancelCommandWaitID: CancelID.autocompleteCommandWait
    )
  }
}
