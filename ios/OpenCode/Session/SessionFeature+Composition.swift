import ComposableArchitecture
import Foundation

extension SessionFeature {
  nonisolated enum CancelID: Hashable, Sendable { case universalLink, models, requests, inbox, inboxFetch, promptEcho, requestsRetry, requestsChanged, freshness, watchdog, earlierHistory, familyRefresh, shells, jobs, revert, interrupt(Int), interruptSettle(Int), runEndCheck(Int), strandedSteer(Int), backgroundHint, moveToBackground, viewReceipt, resyncDelay, resyncMinimum, voiceExit, voiceViewing, autocompleteCatalog, autocompleteCommands, autocompleteFiles, autocompleteSessions, autocompleteAutoRun, autocompleteCommand, autocompleteCommandWait, agents, missingFolderMove, windowReset }

  final class BodyCache: @unchecked Sendable {
    var reduce: ((inout State, Action) -> Effect<Action>)?
    private(set) var buildCount = 0

    func noteBuilt() { buildCount += 1 }
  }

  @ReducerBuilder<State, Action>
  var sessionReducers: some Reducer<State, Action> {
    let browser = BrowserFeature()
    let dictation = DictationFeature()
    let requestDock = RequestDockFeature()
    let composerAttachments = ComposerAttachmentsFeature()
    let core = coreChain
    BindingReducer()

    Scope(\.browser, action: \.browser) {
      browser
    }

    Scope(\.dictation, action: \.dictation) {
      dictation
    }

    Scope(\.requestDock, action: \.requestDock) {
      requestDock
    }

    Scope(\.composerAttachments, action: \.composerAttachments) {
      composerAttachments
    }

    Reduce { state, action in
      switch action {
      case .shellOutput where state.shellOutput == nil,
           .sessionSheet where state.sessionSheet == nil,
           .folderBrowser where state.folderBrowser == nil,
           .sessionMedia where state.sessionMedia == nil,
           .voice where state.voice == nil:
        return .none
      default:
        return core._reduce(into: &state, action: action)
      }
    }
  }

  var builtBody: some Reducer<State, Action> {
    bodyCache.noteBuilt()
    let full = fullBody
    let stream = streamChain
    return Reduce { state, action in
      switch action {
      case .contentBatch, .familyRunStateChanged:
        return stream._reduce(into: &state, action: action)
      default:
        return full._reduce(into: &state, action: action)
      }
    }
  }

  var fullBody: some Reducer<State, Action> {
    CombineReducers { sessionReducers }
    // A pending request takes the composer as its answer and gives it back
    // as it was (D-31 B); paging or switching requests moves the bar's words.
    .onChange(of: { state -> State.AnswerContext in state.answerContext }) { (old, state: inout State) -> Effect<Action> in
      reconcileAnswering(from: old, in: &state)
    }
    .onChange(of: { state -> Bool in state.composingRetiresStarterPrompts }) { (_, state: inout State) -> Effect<Action> in
      if state.composingRetiresStarterPrompts { state.starterPrompts = [] }
      return .none
    }
    .onChange(of: { state -> PersistedComposerWatch in state.persistedComposerWatch }) { (old, state: inout State) -> Effect<Action> in
      reconcilePersistedComposer(from: old, in: &state)
    }
    .onChange(of: { state -> PersistedSessionWatch in state.persistedSessionWatch }) { (old, state: inout State) -> Effect<Action> in
      reconcilePersistedSession(from: old, in: &state)
    }
    // Each admission and answer of a voice prompt re-reads the pinned
    // session and retunes the watchdog, as a typed send and its reply do.
    // The reply itself lands through the normal transcript path. (Explicit
    // closure types keep this body within the type checker's budget.)
    .onChange(of: { state -> [String] in state.voice?.admittedPromptIDs ?? [] }) { (_, state: inout State) -> Effect<Action> in
      guard let session = state.session, state.voice?.target.sessionID == session.id else { return .none }
      return .merge(.send(.refreshRequested(.runState)), watchdog(&state))
    }
    // The call mirrors whether the family is blocked on a native approval
    // the call cannot settle.
    .onChange(of: { state -> Bool? in
      guard let voice = state.voice, voice.target.sessionID == state.session?.id else { return nil }
      return state.hasPendingRequests
    }) { (_, state: inout State) -> Effect<Action> in
      let needsInput = state.hasPendingRequests
      state.voice?.targetNeedsInput = needsInput
      return .none
    }
    // A compaction in the call's session drops the delegation header from its
    // context, so the next delegation explains itself again (D4a).
    .onChange(of: { state -> VoiceFeature.State.CompactionMark? in state.voiceCompaction }) { (_, state: inout State) -> Effect<Action> in
      guard let mark = state.voiceCompaction else { return .none }
      return .send(.voice(.presented(.compactionObserved(mark))))
    }
    // The call hears which page is open over the session. Debounced, so a
    // burst of navigation sends one update; scrolling sends none.
    .onChange(of: { state -> VoiceViewingPage?? in
      guard let voice = state.voice, voice.target.sessionID == state.session?.id else { return nil }
      return .some(state.browser.viewing)
    }) { (_, state: inout State) -> Effect<Action> in
      // Nothing to say when the call already knows (a call starting with no page).
      guard let voice = state.voice else { return .cancel(id: CancelID.voiceViewing) }
      guard voice.viewing != state.browser.viewing else { return .none }
      let page = state.browser.viewing
      let clock = clock
      return .run { send in
        try await clock.sleep(for: .milliseconds(600))
        await send(.voice(.presented(.viewingChanged(page))))
      }
      .cancellable(id: CancelID.voiceViewing, cancelInFlight: true)
    }
    // A call on a draft creates its session with the draft's model; on a
    // session, its next delegation applies a pick still waiting.
    .onChange(of: { state -> OpenCodeModelRef? in state.sendModel }) { (_, state: inout State) -> Effect<Action> in
      state.syncVoiceModel()
      let model = state.pendingModel
      state.sessionSheet?.pendingModel = model
      return .none
    }
    // When the attached session gets a generated or edited title, tell the voice model.
    .onChange(of: { state -> VoiceSessionName in
      VoiceSessionName(sessionID: state.voice?.target.sessionID, title: state.voice?.sessionTitle)
    }) { (old, state: inout State) -> Effect<Action> in
      guard let sessionID = state.voice?.target.sessionID,
            old.sessionID == sessionID,
            let title = state.voice?.sessionTitle,
            old.title != title
      else { return .none }
      return .send(.voice(.presented(.sessionRenamed(title))))
    }
  }

  /// One function per run of cases, tried in this order: a single closure of
  /// every case took the type checker about a minute. A helper that doesn't
  /// take the action sets `passes`, and the next runs after it returns. Had
  /// each helper's `default` call the next, an action late in the chain held
  /// all their unoptimized frames at once and overflowed a phone's 1 MB main
  /// thread in Debug (`SessionFeatureStackBudgetTests`).
  static let coreSteps: [(SessionFeature) -> (inout State, Action, inout Bool) -> Effect<Action>] = [
    reduceCallAndBindings, reduceStream, reducePendingInputs, reduceSending, reduceDictation,
    reduceRunLifecycle, reduceModelsAndFamily, reduceBrowserAndBackgroundWork, reduceAttachments,
    reduceRequests, reduceSessionMedia, reduceHistory,
  ]

  func reduceCore(_ state: inout State, _ action: Action) -> Effect<Action> {
    for step in Self.coreSteps {
      var passes = false
      let effect = step(self)(&state, action, &passes)
      if !passes { return effect }
    }
    return .none
  }

  var coreReducers: some Reducer<State, Action> {
    Reduce(reduceCore)
    .onChange(of: { state -> State.ForegroundWork? in
      state.offersManualMoveToBackground ? state.foregroundWork : nil
    }) { (_, state: inout State) -> Effect<Action> in
      scheduleBackgroundHint(&state)
    }
    // One place cancels superseded run-state work: Stop's retries and reads,
    // the read after a run's end, and Send Now's wake.
    .onChange(of: { state -> Int in state.runWorkGeneration }) { (old: Int, _: inout State) -> Effect<Action> in
      .merge(
        .cancel(id: CancelID.interrupt(old)), .cancel(id: CancelID.interruptSettle(old)),
        .cancel(id: CancelID.runEndCheck(old)), .cancel(id: CancelID.strandedSteer(old))
      )
    }
    // In the action that starts or ends a run, so the transcript's first
    // frame after it already has Starting Up or the finale.
    .onChange(of: { state -> WorkingRun.Signal in state.workingRunSignal }) { (old, state: inout State) -> Effect<Action> in
      let new = state.workingRunSignal
      let finale = state.workingRun.finale
      state.updateWorkingRun(from: old)
      let next: WorkingRun.Finale? = state.workingRun.finale
      var event: String?
      if new.isRunning != old.isRunning {
        if new.isRunning {
          event = "start"
        } else if let next, next != finale {
          event = next.kind == .pending ? "pending" : "finale"
        } else {
          event = "end"
        }
      } else if let next, next != finale, finale?.kind == .pending {
        event = "finale"
      }
      if let event { LabMarks.mark("working_run:" + event, sessionID: new.sessionID) }
      return .none
    }
  }

  var streamChain: some Reducer<State, Action> {
    coreReducers
    // A queued send's message started with its pick still waiting.
    .onChange(of: { state -> OpenCodeModelRef? in state.queuedPickDue }) { (_, state: inout State) -> Effect<Action> in
      applyDueModelPick(&state)
    }
    .onChange(of: { state -> String? in state.queuedAgentPickDue }) { (_, state: inout State) -> Effect<Action> in applyDueAgentPick(&state) }
    // A run starting or settling, a request or a queued message, the
    // stream's health: running timers move to the cadence that now fits.
    .onChange(of: { state -> State.TimedReadCadence in state.timedReadCadence }) { (old, state: inout State) -> Effect<Action> in
      let new = state.timedReadCadence
      return .merge(
        old.pendingWork != new.pendingWork ? retunePendingWork(&state) : .none,
        old.watchdog != new.watchdog && state.watchdogSchedule != nil ? watchdog(&state) : .none
      )
    }
  }

  var coreChain: some Reducer<State, Action> {
    let shellOutput = ShellOutputFeature()
    let sessionSheet = SessionSheetFeature()
    let folderBrowser = FolderBrowserFeature()
    let sessionMedia = SessionMediaFeature()
    let voice = VoiceFeature()
    return streamChain
    .ifLet(\.$shellOutput, action: \.shellOutput) {
      shellOutput
    }
    // Plain optional `.ifLet` (not `\.$sessionSheet`): `sessionSheet` runs
    // header `…` menu actions and confirmations while the sheet is closed and
    // keeps in-flight fork/export work alive across sheet dismissal.
    .ifLet(\.sessionSheet, action: \.sessionSheet) {
      sessionSheet
    }
    .ifLet(\.$folderBrowser, action: \.folderBrowser) {
      folderBrowser
    }
    .ifLet(\.$sessionMedia, action: \.sessionMedia) {
      sessionMedia
    }
    .ifLet(\.$voice, action: \.voice) {
      voice
    }
  }
}

extension SessionFeature.State {
  /// What the composer's chrome needs from the draft (`draftShape`): it
  /// changes as the first character comes or the last one goes, not on
  /// every keystroke.
  nonisolated struct DraftShape: Equatable, Sendable {
    var isEmpty = true
    /// Something besides whitespace: there's text to send.
    var hasText = false

    init() {}

    init(_ draft: String) {
      isEmpty = draft.isEmpty
      hasText = draft.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }
  }
}

