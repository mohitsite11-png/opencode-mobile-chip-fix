import ComposableArchitecture
import Foundation

extension HomeFeature {
  func core(into state: inout State, action: Action) -> Effect<Action> {
    defer {
      state.absorbSharedDrafts()
      switch action {
      case .snapshotRefreshed, .defaultDirectoryLoaded,
           .serverEvent(.sessionRenamed), .serverEvent(.sessionDeleted), .serverEvent(.sessionArchiveChanged),
           .serverEvent(.projectUpdated), .serverEvent(.sessionMoved),
           .sessionDetail(.presented(.missingFolderMoved)),
           .sessionDetail(.presented(.sessionCreated)), .deleteSessionConfirmed,
           .deleteSessionResponse, .inboxSidebar(.selection(.deleteConfirmed)),
           .inboxSidebar(.selection(.deleteFinished)), .transcriptCacheFlushRequested:
        state.persistSnapshot(at: snapshotDate.now)
      default:
        break
      }
    }
    switch action {
    case .catchUp:
      return reduceCatchUp(into: &state, action: action)

    case .notificationSettingsRequested,
         .notificationPermissionLoaded,
         .enableNotificationsTapped,
         .notificationPermissionRequested,
         .notificationSettingsOpened,
         .notifyPluginCheckRequested,
         .notifyPluginChecked,
         .notifyPluginSetUpTapped:
      return reduceNotifications(into: &state, action: action)

    case .task,
         .transcriptCacheFlushRequested,
         .sceneEnteredBackground,
         .sceneWillEnterForeground,
         .connectionLost,
         .eventStreamFailed,
         .serverConnected,
         .snapshotFailed,
         .snapshotRetryRequested,
         .lastKnownActivityExpired,
         .retryConnectionTapped,
         .sceneBecameActive,
         .reconnectingGraceElapsed,
         .offlineGraceElapsed,
         .networkRerouted,
         .snapshotRefreshed,
         .defaultDirectoryLoaded,
         .activeAncestryResolved,
         .attentionRefreshed:
      return reduceConnection(into: &state, action: action)

    case let .serverEvent(event):
      return reduceServerEvent(into: &state, event: event)

    case let .sessionPages(pagesAction):
      return reduceSessionPages(into: &state, action: pagesAction)

    case .serverSwitchNoteActionTapped:
      guard let note = state.serverSwitchNote else { return .none }
      state.serverSwitchNote = nil
      return .send(note.reason == .signInFailed ? .pairServerRequested : .serverSwitchTapped(note.server))

    case let .sessionActivitySettled(sessionID, items):
      noteSessionActivitySettled(&state, sessionID: sessionID, items: items)
      return .none

    case .voiceCallCommand,
         .dictationCommand,
         .sharesReceived,
         .systemActionOpened,
         .systemPublishRequested:
      return reduceSystemAndShares(into: &state, action: action)

    case let .sessionDetail(.presented(detailAction)):
      return reduceSessionDetail(into: &state, action: detailAction)

    case let .subagentStack(.element(id, detailAction)):
      let effect = reduceSubagent(into: &state, id: id, action: detailAction)
      switch detailAction {
      case .task:
        guard let detail = state.subagentStack[id: id],
              !detail.initialTranscriptRequestIsExternal,
              let sessionID = detail.session?.id else { return effect }
        return .merge(effect, cancelBackgroundTranscriptReads(&state, including: [sessionID]))
      case let .refreshRequested(reason) where [.open, .resume, .reconnect].contains(reason):
        let sessionID = state.subagentStack[id: id]?.session?.id
        return .merge(effect, cancelBackgroundTranscriptReads(&state, including: sessionID.map { [$0] } ?? []))
      default:
        return effect
      }

    case .linkedSessionFetched, .linkedSessionOpened:
      return reduceSessionLinks(into: &state, action: action)

    case let .subagentsPopped(depth):
      state.popSubagents(toDepth: depth)
      return .none

    case let .sessionTapped(id), let .togglePin(id), let .toggleMute(id), let .toggleHidden(id), let .toggleOpenAtLaunch(id), let .markRead(id), let .markUnread(id),
         let .deleteSessionTapped(id):
      state.adoptSearchResult(id)
      return reduceDrawer(into: &state, action: action)

    case let .drawerRowDropReleased(id, _), let .drawerRowDropped(id, _):
      state.adoptSearchResult(id)
      return reduceDrawer(into: &state, action: action)

    case .settingsTapped,
         .sessionDrawerArrived,
         .newSessionTapped,
         .drawerCallTapped,
         .sessionNavigationReady,
         .selectedTranscriptResponse,
         .transcriptPrefetched,
         .cachedTranscriptRefreshed,
         .drawerRowPressed,
         .movePinUp,
         .movePinDown,
         .drawerPinZoneCrossed,
         .drawerPinSlotChanged,
         .deleteSessionCancelled,
         .deleteSessionConfirmed,
         .deleteSessionResponse,
         .clearDeletionError,
         .viewAcknowledged,
         .playgroundSetSessionDetail,
         .playgroundReplaceState,
         .pairedComputerOpened,
         .firstComputerPaired,
         .drawerOpenRequestHandled:
      return reduceDrawer(into: &state, action: action)

    case let .inAppNoticeExpired(id):
      guard state.inAppNotice?.id == id else { return .none }
      state.inAppNotice = nil
      return .none

    case let .drawerLabelAvailabilityChanged(shows):
      state.showsDrawerLabel = shows
      // A sidebar takes over an open drawer without it arriving shut.
      if !shows { state.isDrawerOpen = false }
      return .none

    case .whatsNew(.buttonTapped):
      // Pushed over the open drawer, like Settings.
      state.settingsVoicePage = nil
      state.isSettingsShown = true
      return .none

    case let .whatsNew(.tryTapped(destination, entryID)):
      return tryWhatsNew(destination, from: entryID, &state)

    case .inAppNoticeTapped:
      guard let notice = state.inAppNotice else { return .none }
      state.inAppNotice = nil
      let cancel = Effect<Action>.cancel(id: CancelID.inAppNotice)
      guard case let .session(sessionID) = notice.target else { return cancel }
      return .merge(cancel, .send(.sessionTapped(sessionID)))

    case let .serverRenamed(server, name):
      // Named here as well as in AppFeature (which persists it), so the
      // publications watching this reducer see the new name and republish.
      guard server.persistenceID == state.server.persistenceID else { return .none }
      let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
      state.server.name = trimmed.isEmpty ? nil : trimmed
      return .none

    case .settings(.onboardingPlaygroundOpened):
      // A sandbox: its own state and simulated server, never this one.
      state.onboardingPlayground = OnboardingPlaygroundFeature.State()
      return .none

    case .settings(.welcomeOpened):
      state.welcome = WelcomeFeature.State(isPreview: true)
      return .none

    case .settings(.experimentalFeatureChanged(.sessionLiveActivity, false)),
         .settings(.experimentalFeatureApplied(.sessionLiveActivity, false)):
      return stopSessionActivity(&state)

    case .settings:
      return .none

    case let .inboxSidebar(.archiveResponse(sessionID, _, nil)):
      return archiveConfirmed(&state, sessionID: sessionID)

    case let .inboxSidebar(.archived(.unarchiveResponse(session, nil))):
      return unarchiveConfirmed(&state, session: session)

    case let .inboxSidebar(.archived(.rowTapped(sessionID))):
      state.listArchivedSession(sessionID)
      return .none

    case let .inboxSidebar(.archived(.deleteSwiped(sessionID))):
      state.listArchivedSession(sessionID)
      return reduceDrawer(into: &state, action: .deleteSessionTapped(sessionID))

    case let .inboxSidebar(.selection(selectionAction)):
      return reduceInboxSelection(into: &state, action: selectionAction)

    case .binding, .sessionDetail(.dismiss), .onboardingPlayground, .welcome, .serverSwitchTapped,
         .editServerRequested, .serverRemovalConfirmed, .pairServerRequested, .addServerRequested,
         .openIOSSettingsRequested,
         .whatsNew, .feedback, .inboxSidebar:
      return .none
#if !APP_STORE
    case .traces:
      return .none
#endif
    }
  }
}
