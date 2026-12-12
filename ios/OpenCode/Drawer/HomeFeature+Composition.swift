import ComposableArchitecture
import Foundation

extension HomeFeature {
  var builtBody: some Reducer<State, Action> {
    bodyCache.noteBuilt()
    let full = fullBody
    let sessions = detailSessionsCore
    return Reduce { state, action in
      let isFastStreamAction: Bool = switch action {
      case let .serverEvent(.contentBatch(sessionID, events)):
        state.activeSessionIDs.contains(sessionID)
          || !events.contains { if case .stepStarted = $0 { true } else { false } }
      case .serverEvent(.messageInvalidated),
           .transcriptPrefetched,
           .cachedTranscriptRefreshed:
        true
      case .sessionDetail(.presented(.contentBatch)),
           .sessionDetail(.presented(.familyRunStateChanged)):
        state.sessionDetail != nil
      default:
        false
      }
      var effect = isFastStreamAction
        ? sessions._reduce(into: &state, action: action)
        : full._reduce(into: &state, action: action)
      // The fast path skips the watches below it, the followed run's too.
      if isFastStreamAction, state.streamMovesSessionActivity(action) {
        effect = .merge(effect, syncSessionActivity(&state))
      }
      // Unread or waiting work arriving, by whatever action (a failed
      // receipt included), ends an All Caught Up finish: its `.success` and
      // rest are cancelled, and clearing that work never replays it.
      guard state.catchUpState.justFinished, !state.catchUpSessions.isEmpty else { return effect }
      return .merge(effect, .send(.catchUp(.workArrived)))
    }
  }

  var fullBody: some Reducer<State, Action> {
    // What’s New read on the pushed page is seen once the page closes, so
    // its dots stay while you read and the drawer's row leaves on the way
    // back. One watch over every way it closes: a binding or an action.
    CombineReducers { homeReducers }
      .onChange(of: \.isSettingsShown) { _, state in
        state.closesWhatsNew ? .send(.whatsNew(.closed)) : .none
      }
      .onChange(of: \.search) { _, state in
        sessionSearchChanged(&state)
      }
      // Only the screen on top shows its transcript: a subagent pushed over
      // it, its browser or Settings covers it (what arrives is new there).
      .onChange(of: \.transcriptCoverIsStale) { _, state in
        state.syncTranscriptCover()
        return .none
      }
      // A covered screen's timers stop until it's back (`syncPollingPause`).
      .onChange(of: \.pollingPauseIsStale) { _, state in
        state.syncPollingPause()
      }
      // The stream sheds other sessions' deltas under load, never these.
      // Watched over all of Home, so Catch Up reconciling to another card
      // counts too.
      .onChange(of: \.streamFocusSessionIDs) { _, state in
        eventStreamFocus.publish(sceneWindow.id, state.streamFocusSessionIDs)
        return .none
      }
  }

  @ReducerBuilder<State, Action>
  var homeReducers: some Reducer<State, Action> {
#if !APP_STORE
    let tracesFeature = TraceUploadsFeature()
#endif
    let whatsNewFeature = WhatsNewFeature()
    BindingReducer()
#if !APP_STORE
    Scope(\.traces, action: \.traces) { tracesFeature }
#endif
    Scope(\.feedback, action: \.feedback) { FeedbackFeature() }
    Scope(\.whatsNew, action: \.whatsNew) {
      whatsNewFeature
    }

    // Save the outgoing member before the presented reducer selects another
    // one. Drawer navigation instead saves in makeDetail/makeDraft.
    Reduce { state, action in
      if case .sessionDetail(.presented(.familyPicked)) = action { state.rememberSession() }
      return .none
    }

    // In-App Notices follow Home's live state, never the push.
    detailReducer
    .onChange(of: { (state: State) -> InAppNoticeInput in noticeInput(state) }) { (old: InAppNoticeInput, state: inout State) -> Effect<Action> in
      inAppNoticeSignalChanged(from: old, to: noticeInput(state), state: &state)
    }
    // A session on screen clears its delivered notifications.
    .onChange(of: { (state: State) -> State.Viewing in state.viewing }) { (_: State.Viewing, state: inout State) -> Effect<Action> in
      let threads = state.viewedNotificationThreads
      guard !threads.isEmpty else { return .none }
      let deliveredNotifications = deliveredNotifications
      return .run { _ in await deliveredNotifications.removeAll(threads) }
    }
    // A request answered on any device clears its needs-input notifications.
    .onChange(of: { (state: State) -> Set<String> in state.attentionSessionIDs }) { (old: Set<String>, state: inout State) -> Effect<Action> in
      let answered = old.subtracting(state.attentionSessionIDs)
      guard !answered.isEmpty, state.isConnected else { return .none }
      let deliveredNotifications = deliveredNotifications
      return .run { _ in await deliveredNotifications.removeNeedsInput(answered) }
    }
    // The icon's badge counts what Catch Up holds.
    .onChange(of: \.appBadgePublication) { old, state in
      let next = state.appBadgePublication.ledger
      guard next != old.ledger else { return .none }
      return publishAppBadge(state, ledger: next)
    }

    // Whatever replaced the detail an uncached tap's read belongs to (New
    // Session, a voice draft, Catch Up, a deletion, another tap) ends it.
    Reduce<State, Action> { state, _ in
      guard let fetch = state.selectedTranscriptFetch, fetch.transition != state.detailGeneration else { return .none }
      state.selectedTranscriptFetch = nil
      return .cancel(id: CancelID.selectedTranscript)
    }

    // The pairing's drawer opens only over the bare draft it was asked on:
    // after any action that navigates or presents anything, it's dropped.
    Reduce<State, Action> { state, _ in
      guard state.drawerOpenRequest != nil, !state.opensDrawerForPairing else { return .none }
      AppLog.app.info("paired computer drawer open dropped")
      state.drawerOpenRequest = nil
      return .none
    }

    // The label steps aside for the drawer, Settings, Catch Up, and the
    // session it names once that's on screen.
    Reduce<State, Action> { state, _ in
      guard var notice = state.inAppNotice else { return .none }
      if state.isDrawerOpen || state.isSettingsShown || state.catchUp != nil {
        state.inAppNotice = nil
        return .cancel(id: CancelID.inAppNotice)
      }
      let openIDs = state.openSessionIDs
      guard notice.events.contains(where: { openIDs.contains($0.sessionID) }) else { return .none }
      notice.events.removeAll { openIDs.contains($0.sessionID) }
      state.inAppNotice = notice.events.isEmpty ? nil : notice
      return notice.events.isEmpty ? .cancel(id: CancelID.inAppNotice) : .none
    }

    // Absorbing shared files is a pure state change; start their uploads here.
    Reduce<State, Action> { state, _ in
      guard state.sessionDetail?.unstartedUploadIDs.isEmpty == false else { return .none }
      return .send(.sessionDetail(.presented(.queuedUploadsStarted)))
    }

    Reduce { state, action in
      // Only list and attention changes move the stack; skip the transcript's
      // own high-frequency traffic and actions that already maintain `catchUp`
      // or only update the transcript cache.
      switch action {
      case .sessionDetail, .subagentStack,
           .serverEvent(.contentBatch), .serverEvent(.messageInvalidated),
           .catchUp,
           .transcriptPrefetched, .cachedTranscriptRefreshed, .selectedTranscriptResponse,
           .viewAcknowledged, .feedback:
        return .none
#if !APP_STORE
      case .traces:
        return .none
#endif
      default: break
      }
      let front = state.catchUp?.queue.first
      state.reconcileCatchUp()
      guard state.catchUp?.queue.first != front, let openedID = state.catchUp?.queue.first else { return .none }
      return cancelBackgroundTranscriptReads(&state, including: [openedID])
    }
  }

  /// `detailChain`, and what the share sheet hands over or is offered.
  /// (Its own chain: one more modifier on `detailChain` is past what the
  /// type checker takes in reasonable time.)
  var detailReducer: some Reducer<State, Action> {
    let chain = detailChain
    return Reduce { state, action in
      // A popped subagent's view stays in SessionPageStack for its exit
      // animation, and async UI callbacks or queued forwards can land after
      // its state has left subagentStack. Drop them before `.forEach`.
      if case let .subagentStack(.element(id, _)) = action, state.subagentStack[id: id] == nil {
        return .none
      }
      if case .sessionDetail = action, state.sessionDetail == nil {
        return .none
      }
      return chain._reduce(into: &state, action: action)
    }
    // The share sheet offers what the drawer does, kept current for a share
    // sheet opened over the app (an iPad's other app, or the app's own).
    // The client builds the targets off the main actor and writes only a change.
    .onChange(of: { (state: State) -> ShareTargetsPublication in state.shareTargetsPublication }) { (_: ShareTargetsPublication, state: inout State) -> Effect<Action> in
      guard state.hasConnected else { return .none }
      shareInbox.publishTargets(state.shareTargetsPublication)
      return .none
    }
    // A Send Later share sends itself once its composer has it.
    .onChange(of: { (state: State) -> Bool in state.sessionDetail?.sharedSend != nil }) { (_: Bool, state: inout State) -> Effect<Action> in
      guard state.sessionDetail?.sharedSend != nil else { return .none }
      return .send(.sessionDetail(.presented(.sharedSendRequested)))
    }
  }

  /// Home's own actions, the open session's, and what follows the open
  /// session (its page, call, recording, and what Home publishes).
  var detailChain: some Reducer<State, Action> {
    // Two named halves: one chain of every modifier took the type checker
    // over ten seconds.
    detailSessions
    // Whoever moves a live call (the drawer, New Session, a draft's project)
    // only edits its target; the voice model hears about it here.
    .onChange(of: { (state: State) -> VoiceFeature.State.Placement? in
      state.sessionDetail?.voice?.placement
    }) { (old: VoiceFeature.State.Placement?, state: inout State) -> Effect<Action> in
      guard let old, let new = state.sessionDetail?.voice?.placement else { return .none }
      // Releasing what was let go clears it; that alone isn't a move.
      guard old.target != new.target || !new.abandonedCallIDs.isEmpty else { return .none }
      return .send(.sessionDetail(.presented(.voice(.presented(.targetChanged)))))
    }
    // The Live Activity follows the call wherever it moves; it is pushed
    // only when what it shows changes, never per second.
    .onChange(of: { (state: State) -> VoiceLiveActivity.Call? in
      state.sessionDetail?.voice.map(VoiceLiveActivity.Call.init)
    }) { (_: VoiceLiveActivity.Call?, state: inout State) -> Effect<Action> in
      let call = state.sessionDetail?.voice.map(VoiceLiveActivity.Call.init)
      let content = VoiceLiveActivity.content(for: call, previous: state.voiceCallActivity, now: now)
      guard content != state.voiceCallActivity else { return .none }
      state.voiceCallActivity = content
      let attributes = call.map(VoiceLiveActivity.attributes)
      let voiceLiveActivity = voiceLiveActivity
      return .run { _ in await voiceLiveActivity.update(content, attributes) }
    }
    // Siri, Shortcuts, quick actions and Spotlight offer what the drawer does.
    .onChange(of: { (state: State) -> SystemPublication in state.systemPublication }) { (_: SystemPublication, state: inout State) -> Effect<Action> in
      publishToSystem(state)
      return .none
    }
    // The call's delegator reads what the drawer shows from here.
    .onChange(of: { (state: State) -> State.VoiceSessionBoardInput? in state.voiceSessionBoardInput }) { (_: State.VoiceSessionBoardInput?, state: inout State) -> Effect<Action> in
      voiceSessionBoard.publish(state.voiceSessionBoard)
      return .none
    }
    // The recording's Live Activity follows it across sessions, pushed only
    // when what it shows changes. A call starting stops the recording, and
    // the call's own activity takes over.
    .onChange(of: { (state: State) -> DictationLiveActivity.Recording? in
      DictationLiveActivity.recording(in: state.recordingDetail)
    }) { (_: DictationLiveActivity.Recording?, state: inout State) -> Effect<Action> in
      let recording = DictationLiveActivity.recording(in: state.recordingDetail)
      let content = DictationLiveActivity.content(for: recording, previous: state.dictationActivity, now: now)
      guard content != state.dictationActivity else { return .none }
      state.dictationActivity = content
      let attributes = recording.map { DictationActivityAttributes(serverID: $0.serverID) }
      let dictationLiveActivity = dictationLiveActivity
      return .run { _ in await dictationLiveActivity.update(content, attributes) }
    }
    // A run a send started follows its session's state here, from wherever
    // it changes (stream, snapshots, the open screen, the background wait).
    .onChange(of: { (state: State) -> SessionLiveActivity.Run? in state.sessionActivityRun }) { (_: SessionLiveActivity.Run?, state: inout State) -> Effect<Action> in
      syncSessionActivity(&state)
    }
    .onChange(of: { (state: State) -> [String: State.Indicator] in
      LabMarks.isEnabled ? state.sessionIndicators : [:]
    }) { (old: [String: State.Indicator], state: inout State) -> Effect<Action> in
      let current = state.sessionIndicators
      for (sessionID, indicator) in current where old[sessionID] != indicator {
        LabMarks.mark("indicator:\(indicator.labMarkName)", sessionID: sessionID)
      }
      return .none
    }
  }

  var detailSessionsCore: some Reducer<State, Action> {
    let catchUp = CatchUpFeature()
    let settings = HomeSettingsFeature()
    let notifications = HomeNotificationsFeature()
    let connection = HomeConnectionFeature()
    let session = SessionFeature(bodyCache: bodyCache.session)
    let onboarding = OnboardingPlaygroundFeature()
    let inboxSidebar = InboxSidebarFeature()
    return CombineReducers {
      Scope(\.catchUpState, action: \.catchUp) {
        catchUp
      }
      // Home first coordinates against the previous child state (permission
      // changes and connection recovery), then the children settle that action.
      Reduce(core)
      Scope(\.settings, action: \.settings) { settings }
      Scope(\.notifications, action: \.notifications) { notifications }
      Scope(\.inboxSidebar, action: \.inboxSidebar) { inboxSidebar }
      Scope(\.connection, action: \.connection) { connection }
    }
    .ifLet(\.$sessionDetail, action: \.sessionDetail) {
      session
    }
    .ifLet(\.$onboardingPlayground, action: \.onboardingPlayground) {
      onboarding
    }
    .ifLet(\.$welcome, action: \.welcome) {
      WelcomeFeature()
    }
    .forEach(\.subagentStack, action: \.subagentStack) {
      session
    }
  }

  /// Home's own actions, the open session and its pushed subagents, and the
  /// pages and recordings those take with them when they go.
  var detailSessions: some Reducer<State, Action> {
    detailSessionsCore
    // A pushed subagent that leaves takes its page with it, and a recording
    // still running there stops (its words wait in its parked composer).
    .onChange(of: { (state: State) -> [Int: StackLeftovers] in
      state.subagentStack.isEmpty ? [:] : Dictionary(uniqueKeysWithValues: state.subagentStack.map { ($0.id, StackLeftovers($0)) })
    }) { (old: [Int: StackLeftovers], state: inout State) -> Effect<Action> in
      let remaining = Set(state.subagentStack.ids)
      let gone = old.filter { !remaining.contains($0.key) }.map(\.value)
      guard !gone.isEmpty else { return .none }
      let dictation = dictation
      return .merge(
        gone.compactMap(\.pageID).map { discardPage($0) } + gone.compactMap(\.livePress).map { press -> Effect<Action> in
          .run { _ in await dictation.cancel(press) }
        }
      )
    }
    // A link tap waits on the system only while the screen it was tapped on
    // stays the one on screen. Whatever changes that (another session, a
    // subagent pushed or popped, a family switch in place, Catch Up moving
    // to another card or running out) drops the tap: its answer must open
    // nothing. Only the screen that was on top can hold one (a screen
    // beneath dropped its tap when covered), and a screen that left ended
    // its own effects.
    .onChange(of: \.visibleScreen) { (old: VisibleScreen, state: inout State) -> Effect<Action> in
      guard let id = old.navigationID else { return .none }
      if old.stackDepth > 0 {
        guard state.subagentStack[id: id]?.linkProbe != nil else { return .none }
        return .send(.subagentStack(.element(id: id, action: .visibleScreenChanged)))
      }
      guard state.sessionDetail?.navigationID == id, state.sessionDetail?.linkProbe != nil else { return .none }
      return .send(.sessionDetail(.presented(.visibleScreenChanged)))
    }
    // A session replaced on screen (the drawer, New Session, Catch Up, a
    // delete) or one that left takes its in-app browser page with it.
    .onChange(of: { (state: State) -> UUID? in state.sessionDetail?.browser.pageID }) { (old: UUID?, state: inout State) -> Effect<Action> in
      guard let old, old != state.sessionDetail?.browser.pageID else { return .none }
      return discardPage(old)
    }
    .onChange(of: \.isInitialTranscriptInFlight) { (wasInFlight: Bool, state: inout State) -> Effect<Action> in
      guard wasInFlight, !state.isInitialTranscriptInFlight else { return .none }
      return settleForegroundTranscriptLoad(&state)
    }
  }
}
