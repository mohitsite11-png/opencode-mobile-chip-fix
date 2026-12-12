import ComposableArchitecture
import Foundation
extension SessionFeature {

  static func catalog(_ models: [OpenCodeModel], offers ref: OpenCodeModelRef) -> Bool {
    models.contains { $0.ref.sameModel(as: ref) }
  }

  /// Models, projects, the family, shells, and the Session sheet.
  func reduceModelsAndFamily(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case .modelListOpened:
      // Sent once the list's glass has grown (the view taps as it opens):
      // every action here costs the whole app's reducers, and the growth's
      // first frame must not wait for them.
      return reloadModels(&state)

    case .modelListClosed:
      if !state.modelFilter.isEmpty { state.modelFilter = "" }
      if state.showsAllModels { state.showsAllModels = false }
      return .none

    case .showAllModelsToggled:
      state.showsAllModels.toggle()
      return .none

    case .modelButtonTapped:
      state.activePicker = .model
      if !state.modelFilter.isEmpty { state.modelFilter = "" }
      if state.showsAllModels { state.showsAllModels = false }
      // With models already listed, refresh them behind the open picker so
      // providers or config changed on the computer show up.
      return reloadModels(&state)

    case .catalogChanged(.models):
      // The first read can land before a cold server's plugins have loaded
      // theirs. A burst of these restarts one read (`cancelInFlight`).
      return reloadModels(&state)

    case .catalogChanged(.agents):
      // Only a list already shown is stale; one never listed is asked for
      // when the chip opens.
      guard state.agentSelection.listedDirectory != nil else { return .none }
      state.agentSelection.listedDirectory = nil
      return .send(.agentsRequested)

    case let .modelsResponse(.success(catalog)):
      let serverID = state.server.persistenceID
      var names = state.modelDisplayNamesByServer[serverID] ?? ModelDisplayNames()
      names.remember(catalog.models)
      if !names.entries.isEmpty, state.modelDisplayNamesByServer[serverID] != names {
        state.$modelDisplayNamesByServer.withLock { $0[serverID] = names }
      }
      // Every write here redraws whatever reads it, the open picker and the
      // composer's chip included, and the refetch lands while the picker is
      // still opening: an unchanged catalogue writes nothing.
      if state.isLoadingModels { state.isLoadingModels = false }
      if state.modelsLoadError != nil { state.modelsLoadError = nil }
      // A momentarily empty answer never replaces a list already shown.
      if !catalog.models.isEmpty || state.models.isEmpty, state.models != catalog.models {
        state.models = catalog.models
      }
      // A pick whose provider or model went away (often one saved before a
      // relaunch) falls back to the session's model rather than fail the send.
      if let pending = state.pendingModel, !state.models.isEmpty, !Self.catalog(state.models, offers: pending) {
        state.pendingModel = nil
        state.currentModel = state.session?.model ?? catalog.defaultModel?.ref
      }
      // A draft starts on the configured model, else the last one picked,
      // else its last session's, at the level last picked for it; until the
      // catalog lands it has none, and a send leaves the choice to the
      // server. Until a pick replaces it, each later read chooses again: a
      // cold server's first list can lack the providers that offer it.
      if state.session == nil {
        let choosesAgain = state.currentModel == nil
          || (state.currentModel == state.automaticModel && !catalog.models.isEmpty)
        if choosesAgain {
          let model = catalog.newSessionModel(
            levels: state.modelVariants, recents: state.recentModelIDs, lastSession: state.lastSessionModel
          )
          if state.currentModel != model { state.currentModel = model }
          if state.automaticModel != model { state.automaticModel = model }
        }
      } else if state.currentModel == nil {
        state.currentModel = catalog.defaultModel?.ref
      }
      return .none

    case let .modelsResponse(.failure(error)):
      state.isLoadingModels = false
      if state.models.isEmpty {
        state.modelsLoadError = error.localizedDescription
      }
      return .none

    case let .modelPicked(model):
      // Keep the reasoning variant when the new model offers it too.
      let variant = state.currentModel?.variant.flatMap { model.variants.contains($0) ? $0 : nil }
      let ref = model.ref(variant: variant)
      if ref != state.currentModel { haptics.play(.selection) }
      pick(ref, in: &state)
      state.activePicker = nil
      return .none

    case let .modelPickedWithLevel(model, explicitLevel, ticked):
      let scale = ModelLevelScale(variants: model.variants)
      let normalized = explicitLevel.flatMap { $0 != "default" && scale.levels.contains($0) ? $0 : nil }
      let ref = model.ref(variant: normalized)
      let changes = state.currentModel.map(model.matches) != true || state.currentLevel != normalized
      if changes, !ticked { haptics.play(.selection) }
      pick(ref, in: &state)
      if scale.isAdjustable {
        let storedVariant = normalized ?? "default"
        if state.modelVariants[model.id] != storedVariant {
          state.$modelVariants.withLock { $0[model.id] = storedVariant }
        }
      }
      rememberPick(model.id, in: &state)
      state.activePicker = nil
      return .none

    case let .modelLevelPicked(model, level):
      let picker = state.activePicker
      let effect = reduceModelsAndFamily(&state, .modelPickedWithLevel(model, level), &passes)
      state.activePicker = picker
      return effect

    case let .modelRowLevelChanged(model, level):
      let scale = ModelLevelScale(variants: model.variants)
      guard scale.isAdjustable else { return .none }
      let normalized = level.flatMap { $0 != "default" && scale.levels.contains($0) ? $0 : nil }
      let storedVariant = normalized ?? "default"
      let isCurrent = state.currentModelInfo?.id == model.id
      let previousLevel = isCurrent ? state.currentLevel : state.rememberedLevel(for: model)
      guard normalized != previousLevel || state.modelVariants[model.id] != storedVariant else { return .none }
      if normalized != previousLevel { haptics.play(.selection) }
      if state.modelVariants[model.id] != storedVariant {
        state.$modelVariants.withLock { $0[model.id] = storedVariant }
      }
      if isCurrent {
        pick(model.ref(variant: normalized), in: &state)
      }
      return .none

    case let .variantPicked(variant):
      // The same model at another reasoning effort; the picker stays open.
      guard let current = state.currentModel, current.variant != variant else { return .none }
      haptics.play(.selection)
      pick(OpenCodeModelRef(id: current.id, providerID: current.providerID, variant: variant), in: &state)
      return .none

    case let .toggleFavoriteModel(model):
      haptics.play(.selection)
      state.$favoriteModelIDs.withLock { ids in
        if ids.contains(model.id) {
          ids.remove(model.id)
        } else {
          ids.insert(model.id)
        }
      }
      return .none

    case .projectButtonTapped:
      guard state.canChooseProject else { return .none }
      state.openProjectPicker()
      return .none

    case let .projectPicked(project):
      // Only the picker's own choice; a system action opening a draft is quiet.
      return pickProject(project, byHand: state.activePicker == .project, &state)

    case let .draftProjectTapped(project):
      return pickProject(project, byHand: true, &state)

    case let .starterPromptTapped(text):
      // Typed in, not sent: the person sends it, as with What’s New’s Try It.
      guard state.canChooseProject, state.starterPrompts.contains(text), !state.hasPromptContent else { return .none }
      haptics.play(.tap)
      state.setTyped(text)
      state.composerFocusRequest += 1
      return .none

    case let .subagentTapped(id):
      guard let selected = state.familySessions.first(where: { $0.id == id }),
            selected.id != state.session?.id else { return .none }
      state.activePicker = nil
      return .send(.delegate(.openSubagent(selected)))

    case let .familyPicked(id):
      // Sends still on their way carry on in the outbox, and come back
      // with their session.
      guard let current = state.session,
            let selected = state.familySessions.first(where: { $0.id == id }),
            selected.id != current.id else {
        state.activePicker = nil
        return .none
      }
      // Read the target first: caching the outgoing transcript may evict it.
      let selectedItems = state.familyTranscriptCache[selected.id]
      // What one session's reader saw says nothing about another's.
      state.newMessages = nil
      state.newMessagesBaseline = nil
      state.newMessagesBaselineTimestamp = nil
      state.newMessagesUnread = false
      state.newMessagesEarlierBaseline = nil
      state.newMessagesWatched = []
      state.newMessagesFitThrough = nil
      cacheFamilyTranscript(state.itemsWithoutFailedSends, sessionID: current.id, in: &state)
      // A recording follows the screen, as across Home's switches: what
      // was typed beside it stays in this session's composer.
      let carried = state.carriedDictation
      state.familyDrafts[current.id] = state.sessionComposer
      state.sendAfterUploads = nil
      forgetSharedSend(&state)
      // The sheet acts on one session: its in-flight work must not land on
      // the next one. The server still finishes it and announces the result.
      // A call that already ended doesn't follow the screen to another session.
      let endedCall: Effect<Action> = state.voice?.phase.isTerminal == true ? .cancel(id: CancelID.voiceExit) : .none
      if state.voice?.phase.isTerminal == true { state.voice = nil }
      state.sessionSheet = nil
      state.session = selected
      if state.readsOnView, let idle = selected.idleMilliseconds {
        state.session?.viewedMilliseconds = max(selected.viewedMilliseconds ?? 0, idle)
      }
      state.items = selectedItems ?? []
      state.syncShellToolStatuses()
      state.isLoading = selectedItems == nil
      let leavingPick = state.pendingModel
      state.familyPendingModels[current.id] = leavingPick
      let returningPick = state.familyPendingModels.removeValue(forKey: selected.id)
      state.pendingModel = returningPick
      state.currentModel = returningPick ?? selected.model
      state.contextUsage = nil
      state.contextNeedsRead = false
      state.isExternallyActive = state.activeFamilySessionIDs.contains(selected.id)
      state.isAwaitingReply = false
      state.isUndoingLastMessage = false
      state.supersedeRunWork()
      state.autocomplete = ComposerAutocompleteState()
      state.setSessionComposer(state.familyDrafts[selected.id] ?? .init())
      // Answering, the bar and its recording stay as they are.
      if let carried, !state.isAnsweringRequest { state.adoptDictation(carried) }
      state.queuedInputs = []
      state.pendingPromptPositions = [:]
      state.echoedPromptIDs = []
      state.pendingNoticeIDs = []
      state.queuedInputImages = [:]
      state.cancelledInputIDs = []
      state.sentDeliveries = [:]
      state.deliveryOverrides = [:]
      state.failedSends = []
      state.movingFailedSendID = nil
      state.promptStates = [:]
      restorePersistedComposer(&state)
      restoreFailedSends(&state)
      let outbox = restoreOutbox(&state)
      state.shells = []
      state.restoredShellIDs = []
      state.endedShellIDs = []
      state.jobs = [:]
      state.jobChangesDuringRefresh = [:]
      state.stoppingIDs = []
      state.shellOutput = nil
      // The parent's page never stays over a subagent (or back).
      let closesPage = closeBrowser(&state)
      state.movableWorkKey = nil
      state.movedWorkKeys = []
      state.autoBackgroundClaims = [:]
      state.loadError = nil
      state.activePicker = nil
      state.visibleLimit = Self.baseVisibleLimit
      state.browsingWindowStartID = nil
      state.earlierHistory = .unknownEdge
      state.earlierHistoryInsertionID = nil
      state.earlierHistoryError = nil
      state.earlierHistoryRetriesOnReconnect = false
      state.historyGeneration += 1
      state.earlierHistoryGeneration += 1
      state.refreshFailed = false
      state.initialTranscriptIsFresh = false
      state.resetLiveProjection()
      state.lastSentItemID = nil
      // Its cached rows are the ones the reader had on screen there (left,
      // or popped back from): what the read brings past them is new.
      if selectedItems != nil {
        state.noteOpening(seen: nil)
      }
      let abandon = abandonRefresh(&state)
      let requests = startPendingWork(&state, attempt: .initial)
      return .merge(
        .cancel(id: CancelID.earlierHistory),
        .cancel(id: CancelID.promptEcho),
        .cancel(id: CancelID.inboxFetch),
        .cancel(id: CancelID.autocompleteCatalog),
        .cancel(id: CancelID.autocompleteCommands),
        .cancel(id: CancelID.autocompleteFiles),
        .cancel(id: CancelID.autocompleteSessions),
        .cancel(id: CancelID.autocompleteAutoRun),
        .cancel(id: CancelID.autocompleteCommand),
        .cancel(id: CancelID.autocompleteCommandWait),
        .cancel(id: CancelID.revert),
        .cancel(id: CancelID.windowReset),
        .cancel(id: SessionSheetFeature.CancelID.autoRenameFailure),
        endedCall,
        closesPage,
        abandon,
        .send(.refreshRequested(.open)),
        requests,
        refreshShells(&state),
        refreshJobs(&state),
        watchdog(&state),
        outbox
      )

    case .familyRefreshRequested:
      // Subagents starting in a burst each ask: the walk in flight finishes
      // and one more follows it, instead of starting over each time. Shells
      // aren't family: a new stream relists them (`eventStreamConnected`).
      return refreshFamily(&state, coalescing: true)

    case let .shellsResponse(sessionID, .success(listed)):
      guard state.session?.id == sessionID else { return .none }
      let listed = listed.filter { $0.sessionID == sessionID && !state.endedShellIDs.contains($0.id) }
      let listedIDs = Set(listed.map(\.id))
      // A shell can start while the list is in flight; keep live arrivals.
      state.shells = listed + state.shells.filter {
        !$0.isListed && !listedIDs.contains($0.id) && !state.restoredShellIDs.contains($0.id)
      }
      state.restoredShellIDs = []
      return .none

    case .shellsResponse(_, .failure):
      return .none

    case let .shellStarted(shell):
      guard shell.sessionID == state.session?.id,
            !state.shells.contains(where: { $0.id == shell.id }) else { return .none }
      state.shells.append(shell)
      return .none

    case let .shellEnded(shellID):
      state.shells.removeAll { $0.id == shellID }
      state.endedShellIDs.insert(shellID)
      return .none

    case let .jobsResponse(sessionID, .success(listed)):
      guard state.session?.id == sessionID else { return .none }
      var jobs = Dictionary(listed.filter(\.isRunning).map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
      // Updates that raced the read are newer than what it listed.
      for (id, change) in state.jobChangesDuringRefresh { jobs[id] = change }
      if !state.jobChangesDuringRefresh.isEmpty { state.jobChangesDuringRefresh = [:] }
      if state.jobs != jobs { state.jobs = jobs }
      return .none

    case .jobsResponse(_, .failure):
      return .none

    case let .jobUpdated(job):
      // Only this screen's tree; an end is kept too, since a read on its
      // way may still list the job.
      let owned = state.ownsJob(job)
      let running = job.isRunning && owned
      guard owned || state.jobs[job.id] != nil else { return .none }
      state.jobChangesDuringRefresh.updateValue(running ? job : nil, forKey: job.id)
      if running {
        if state.jobs[job.id] != job { state.jobs[job.id] = job }
      } else if state.jobs[job.id] != nil {
        state.jobs[job.id] = nil
      }
      return .none

    case let .stopScriptTapped(jobID):
      guard state.stoppingIDs.insert(jobID).inserted else { return .none }
      haptics.play(.cancel)
      let server = state.server
      let openCodeClient = openCodeClient
      return .run { send in
        let failed = (try? await openCodeClient.cancelJob(server, jobID)) == nil
        await send(.stopFinished(id: jobID, failure: failed ? "Couldn’t stop script" : nil))
      }

    case let .stopSubagentTapped(sessionID):
      guard state.stoppingIDs.insert(sessionID).inserted else { return .none }
      haptics.play(.cancel)
      let server = state.server
      let interrupts = state.activeFamilySessionIDs.contains(sessionID)
      let jobIDs = state.runningJobIDs(inTreeOf: sessionID)
      let openCodeClient = openCodeClient
      return .run { send in
        let failed = await withTaskGroup(of: Bool.self) { group in
          if interrupts {
            group.addTask { (try? await openCodeClient.interrupt(server, sessionID)) == nil }
          }
          for id in jobIDs {
            group.addTask { (try? await openCodeClient.cancelJob(server, id)) == nil }
          }
          var failed = false
          for await result in group where result { failed = true }
          return failed
        }
        await send(.stopFinished(id: sessionID, failure: failed ? "Couldn’t stop subagent" : nil))
      }

    case let .stopFinished(id, failure):
      state.stoppingIDs.remove(id)
      guard let failure else { return .none }
      haptics.play(.error)
      appendInfo(&state, failure)
      return .none

    case .sessionInfoTapped:
      guard state.ensureSessionSheet() else { return .none }
      haptics.play(.tap)
      state.activePicker = .session
      return .none

    case .reportProblemTapped:
      return .send(.delegate(.reportProblem))

    case .sendFeedbackTapped:
      return .send(.delegate(.sendFeedback))

    case let .sessionMenu(action):
      guard state.ensureSessionSheet() else { return .none }
      return .send(.sessionSheet(action))

    case let .sessionSheet(.delegate(delegate)):
      guard let sessionID = state.sessionSheet?.sessionID else { return .none }
      switch delegate {
      case let .renamed(title):
        return .send(.familySessionRenamed(sessionID: sessionID, title: title))
      case let .compacted(model):
        if let model { state.modelApplied(model, sessionID: sessionID) }
        if state.activePicker == .session { state.activePicker = nil }
        // The queued compaction shows as a pending row, then the
        // transcript's compaction rule as it runs and settles.
        return state.session?.id == sessionID ? .send(.inputQueueChanged(deliveredID: nil)) : .none
      case let .forked(session):
        if state.activePicker == .session { state.activePicker = nil }
        return .send(.delegate(.openSession(session)))
      case .togglePin:
        return .send(.delegate(.togglePin(sessionID)))
      case .toggleRead:
        return .send(.delegate(.toggleRead(sessionID)))
      case .toggleMute:
        return .send(.delegate(.toggleMute(sessionID)))
      case .toggleOpenAtLaunch:
        return .send(.delegate(.toggleOpenAtLaunch(sessionID)))
      case let .alwaysNotifyChanged(isOn):
        if let index = state.familySessions.firstIndex(where: { $0.id == sessionID }) {
          state.familySessions[index].alwaysNotify = isOn
        }
        if state.session?.id == sessionID { state.session?.alwaysNotify = isOn }
        return .none
      case .archiveSession:
        return .send(.delegate(.archiveSession(sessionID)))
      case .deleteSession:
        if state.activePicker == .session { state.activePicker = nil }
        return .send(.delegate(.deleteSession(sessionID)))
      }

    case .sessionSheet, .delegate:
      return .none

    case .agentsRequested, .agentsResponse, .agentPicked, .agentApplied:
      return reduceAgents(&state, action)

    default:
      passes = true
      return .none
    }
  }

  /// Moves the draft to `project`. A choice made by hand that changes it plays
  /// `.selection`; the project already chosen plays nothing.
  private func pickProject(_ project: OpenCodeProject, byHand: Bool, _ state: inout State) -> Effect<Action> {
    // Once the first send has left, it goes where it was sent.
    guard state.canChooseProject else {
      if state.activePicker == .project { state.activePicker = nil }
      return .none
    }
    let changes = state.draftProject.map { $0.id != project.id && $0.directory != project.directory } ?? true
    if byHand, changes { haptics.play(.selection) }
    let movesFolder = state.draftProject?.directory != project.directory
    state.draftProject = project
    state.activePicker = nil
    state.voice?.moveDraft(to: project.directory)
    // Each folder has its own agents: the last folder's list isn't this one's,
    // so it's dropped and asked for again from the new folder.
    guard movesFolder, experimentalFeatures(.agentSelection) else { return .none }
    if !state.primaryAgents.isEmpty { state.primaryAgents = [] }
    return .send(.agentsRequested)
  }

  /// Family switching retains only a small working set. Eight sessions covers
  /// the largest lab family with room for the root while bounding duplicated
  /// transcript rows; the selected session itself remains fully expanded.
  private func cacheFamilyTranscript(
    _ items: [OpenCodeTranscriptItem],
    sessionID: String,
    in state: inout State
  ) {
    state.familyTranscriptCache[sessionID] = Array(items.suffix(Self.initialFetchLimit))
    while state.familyTranscriptCache.count > 8 {
      let protected = Set([state.session?.id, state.familyRootID].compactMap { $0 })
      guard let evicted = state.familyTranscriptCache.keys.first(where: { !protected.contains($0) }) else { break }
      state.familyTranscriptCache[evicted] = nil
    }
  }

  /// A model the person chose (`OpenCodeModel.id`) leads `recentModelIDs`,
  /// which a new session starts on.
  func rememberPick(_ id: String, in state: inout State) {
    let updatedRecents = Array(([id] + state.recentModelIDs.filter { $0 != id }).prefix(10))
    if state.recentModelIDs != updatedRecents {
      state.$recentModelIDs.withLock { $0 = updatedRecents }
    }
  }

  /// Loads the model catalog once per session view — needed up front so the
  /// composer can show the model's display name instead of its raw ID.
  func loadModelsIfNeeded(_ state: inout State) -> Effect<Action> {
    guard state.models.isEmpty, !state.isLoadingModels else { return .none }
    return reloadModels(&state)
  }

  /// Starts or restarts a model catalog read for the picker, cancelling any
  /// earlier in-flight read so a retry while loading is never dropped.
  func reloadModels(_ state: inout State) -> Effect<Action> {
    if state.models.isEmpty { state.isLoadingModels = true }
    if state.modelsLoadError != nil { state.modelsLoadError = nil }
    return fetchModels(state)
  }

  private func fetchModels(_ state: State) -> Effect<Action> {
    let server = state.server
    let directory = state.session?.directory ?? state.draftProject?.directory
    return .run { send in
      do throws(OpenCodeClientError) {
        let catalog = try await openCodeClient.modelCatalog(server, directory)
        guard !Task.isCancelled else { return }
        await send(.modelsResponse(.success(catalog)))
      } catch {
        guard !Task.isCancelled else { return }
        await send(.modelsResponse(.failure(error)))
      }
    }
    .cancellable(id: CancelID.models, cancelInFlight: true)
  }
}
