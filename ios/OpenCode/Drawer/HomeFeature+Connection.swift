import ComposableArchitecture
import Foundation

extension HomeFeature {
  func reduceConnection(into state: inout State, action: Action) -> Effect<Action> {
    switch action {
    case .task:
      LabMarks.mark("home_task_started")
      // A launch has already chosen its session (`restoreInitialSession`).
      state.forgetAppLeft()
      if state.isConnected { state.initializeInbox() }
      // A restored session was open before any change could publish it.
      eventStreamFocus.publish(sceneWindow.id, state.streamFocusSessionIDs)
      let voiceLiveActivity = voiceLiveActivity
      let dictationLiveActivity = dictationLiveActivity
      return .merge(
        state.isConnected
          ? .merge(refreshAttention(state), resolveActiveAncestry(state))
          : refreshSnapshot(&state),
        .run { send in
          for await command in voiceLiveActivity.commands() {
            await send(.voiceCallCommand(command))
          }
        }
        .cancellable(id: CancelID.voiceCallCommands, cancelInFlight: true),
        .run { send in
          for await command in dictationLiveActivity.commands() {
            await send(.dictationCommand(command))
          }
        }
        .cancellable(id: CancelID.dictationCommands, cancelInFlight: true)
      )

    case .transcriptCacheFlushRequested:
      // Leaving the app is when the share sheet becomes reachable: it
      // offers these sessions and sends with this server's credentials.
      shareInbox.publishTargets(state.shareTargetsPublication)
      shareInbox.publishCredentials(ShareCredentials(server: state.server), true)
      return .merge(
        .run { _ in
          await transcriptCachePersistence.flush()
          await backgroundFileWrites.flush()
        },
        flushPersistedComposer(state)
      )

    case .sceneEnteredBackground:
      if let sessionID = state.sessionDetail?.session?.id {
        state.syncSeenItemsFromOpenDetail(sessionID: sessionID)
      }
      state.appLeft(at: appAwayDate.now)
      return .merge(publishAppBadge(state), waitToSettleSessionActivity(state))

    case var .serverConnected(server):
      state.unsettleNotices()
      // The stream started before any rename since; the name on screen wins.
      server.name = state.server.name
      state.server = server
      // The share sheet offers this server's sessions and sends with its
      // credentials, as soon as it's connected.
      shareInbox.publishTargets(state.shareTargetsPublication)
      let openCodeClient = openCodeClient
      let connected = server
      return .merge(
        .send(.serverEvent(.connected)),
        // Where Settings › Sessions › Start In's Default Directory starts,
        // read again on every connect as Rune desktop does.
        .run { send in
          if let directory = await openCodeClient.defaultDirectory(connected) {
            await send(.defaultDirectoryLoaded(directory))
          }
        },
        state.sessionDetail == nil ? .none : .send(.sessionDetail(.presented(.eventStreamConnected(server)))),
        forwardToSubagents(state, .eventStreamConnected(server)),
        publishShareCredentials(server)
      )

    case .eventStreamFailed:
      state.unsettleNotices()
      return requestsDisconnected(state)

    case .connectionLost:
      state.unsettleNotices()
      // Speculative reads would only retry against a server that's gone;
      // the reconnect's snapshot reads what they were for again.
      return .merge(
        .cancel(id: CancelID.refresh),
        .cancel(id: CancelID.attention),
        .cancel(id: CancelID.snapshotRetry),
        cancelBackgroundTranscriptReads(&state),
        requestsDisconnected(state)
      )

    case .snapshotFailed:
      guard !state.isEventStreamLive else { return .none }
      state.unsettleNotices()
      return requestsDisconnected(state)

    case .snapshotRetryRequested:
      return refreshSnapshot(&state)

    case .lastKnownActivityExpired:
      return .none

    case .networkRerouted:
      guard state.isStreaming, !state.credentialsRejected, !state.connection.isInBackground else { return .none }
      state.unsettleNotices()
      return refreshSnapshot(&state)

    case .retryConnectionTapped:
      guard !state.credentialsRejected else { return .none }
      state.unsettleNotices()
      return refreshSnapshot(&state)

    case .sceneWillEnterForeground:
      return returnToApp(&state)

    case .sceneBecameActive:
      // Usually decided already on the way in (`sceneWillEnterForeground`);
      // a return that skipped it decides now.
      let returned = returnToApp(&state)
      // Decided on the connection's state before it settles this action.
      guard state.connection.resyncsWhenActive(silence: serverLink.streamSilence(state.server.persistenceID)) else { return returned }
      state.unsettleNotices()
      return .merge(returned, refreshSnapshot(&state))

    case .reconnectingGraceElapsed, .offlineGraceElapsed:
      return .none

    case let .defaultDirectoryLoaded(directory):
      if state.defaultDirectory != directory { state.defaultDirectory = directory }
      return .none

    case var .snapshotRefreshed(snapshot):
      if state.noticeReadiness == .unsettled { state.noticeReadiness = .listed }
      let wasConnected = state.isConnected
      let previousAttentionDirectories = Self.attentionDirectories(state)
      let incomingSessionIDs = Set(snapshot.sessions.map(\.id))
      state.recentlyDeletedIDs = state.recentlyDeletedIDs.filter(incomingSessionIDs.contains)
      snapshot.sessions.removeAll { state.recentlyDeletedIDs.contains($0.id) }
      // Runs that started or ended after the snapshot's active read.
      let readActiveIDs = snapshot.activeSessionIDs
      let runChanges = state.runChangesDuringRefresh
      for (sessionID, isRunning) in runChanges {
        if isRunning { snapshot.activeSessionIDs.insert(sessionID) } else { snapshot.activeSessionIDs.remove(sessionID) }
      }
      state.runChangesDuringRefresh = [:]
      snapshot.activeSessionIDs.subtract(state.recentlyDeletedIDs)
      let previousUpdatedAt = Dictionary(uniqueKeysWithValues: state.sessions.map { ($0.id, $0.updatedAt) })
      for index in snapshot.sessions.indices {
        let sessionID = snapshot.sessions[index].id
        if let local = state.localActivity[sessionID] {
          if snapshot.sessions[index].updatedAt > local.serverUpdatedAt {
            state.localActivity[sessionID] = nil
          } else {
            snapshot.sessions[index].updatedAt = local.sentAt
          }
        }
        guard let local = state.locallyViewedMilliseconds[sessionID] else { continue }
        if (snapshot.sessions[index].viewedMilliseconds ?? -1) >= local {
          state.locallyViewedMilliseconds[sessionID] = nil
        } else {
          snapshot.sessions[index].viewedMilliseconds = local
        }
      }
      // Every run's end reads the projects again, icons and all. Keeping the
      // same array when nothing changed lets every later comparison of it
      // (the open screen's, the share sheet's, the saved snapshot's) stop at
      // its identity instead of walking each icon.
      if state.projects != snapshot.projects { state.projects = snapshot.projects }
      state.snapshotLoaded = true
      // The list is one page of the newest roots, not the whole server.
      // Whatever is open or pinned and fell off that page is unknown, not
      // gone — deletion arrives as its own event — so keep the last copy
      // instead of kicking the reader to a draft or silently dropping a pin.
      // Older pages the drawer read (or is reading: its cursor follows the
      // rows already listed) stay too, and their cursor goes on, as do
      // search results the person acted on.
      let openRootID = state.sessionDetail?.familyRootID
      let keepsOlderPages = state.sessionPages.olderPagesLoaded > 0 || state.sessionPages.older.isLoading
      let adopted = state.sessionPages.adoptedIDs
      let carried = state.sessions.filter { session in
        !incomingSessionIDs.contains(session.id)
          && !state.recentlyDeletedIDs.contains(session.id)
          && (keepsOlderPages || session.id == openRootID || state.isPinned(session.id) || adopted.contains(session.id))
      }
      state.sessions = snapshot.sessions + carried
      if !keepsOlderPages, !state.sessionPages.older.isLoading,
         state.sessionPages.older.next != snapshot.nextCursor || state.sessionPages.older.failed {
        state.sessionPages.older.next = snapshot.nextCursor
        state.sessionPages.older.failed = false
      }
      // A search typed before the list knew it had more pages asks now.
      let searchesServer = state.sessionPages.search == nil ? sessionSearchChanged(&state) : .none
      state.activeSessionIDs = snapshot.activeSessionIDs
      state.activeSessionParents.merge(snapshot.activeSessionParents ?? [:]) { _, new in new }
      if state.activeSessionParents.count > Self.parentLinkLimit {
        state.activeSessionParents = SessionActivity.ancestry(of: state.activeSessionIDs, parents: state.activeSessionParents)
      }
      // A run that started mid-request after the active read may belong to
      // a subagent whose ancestry that request didn't look up.
      let parents = runChanges.isEmpty ? [:] : state.knownParents
      let unattributed = runChanges.contains { sessionID, isRunning in
        isRunning && !readActiveIDs.contains(sessionID) && !state.isAttributed(sessionID, parents: parents)
      }
      // Each screen hears what runs through its reducer, so its timers can
      // follow a subagent the list is first to show running.
      let detailActivity: Effect<Action> = state.sessionDetail.map {
        $0.session != nil && $0.activeFamilySessionIDs != snapshot.activeSessionIDs
      } == true ? .send(.sessionDetail(.presented(.activeSessionsRead(snapshot.activeSessionIDs)))) : .none
      let subagentRuns = Effect<Action>.merge(state.subagentStack.compactMap { child -> Effect<Action>? in
        guard let childID = child.session?.id else { return nil }
        let running = snapshot.activeSessionIDs.contains(childID)
        return Effect<Action>.merge(
          child.activeFamilySessionIDs == snapshot.activeSessionIDs
            ? .none : .send(.subagentStack(.element(id: child.id, action: .activeSessionsRead(snapshot.activeSessionIDs)))),
          child.isExternallyActive == running
            ? .none : .send(.subagentStack(.element(id: child.id, action: .externalRunStateChanged(isRunning: running)))),
          wasConnected ? .none : .send(.subagentStack(.element(id: child.id, action: .requestsConnectionChanged(true))))
        )
      })
      if state.sessionDetail?.isVisible == true, state.sessionDetail?.readsOnView == true,
         let selectedID = state.sessionDetail?.session?.id,
         let selected = state.sessions.first(where: { $0.id == selectedID }) {
        state.markReadLocally(selected)
      }
      let projects = state.projects
      if let openID = state.sessionDetail?.familyRootID,
         !state.sessions.contains(where: { $0.id == openID }) {
        if state.lastViewedSessionIDs[state.server.persistenceID] != nil {
          state.$lastViewedSessionIDs.withLock { $0[state.server.persistenceID] = nil }
        }
        state.sessionDetail = state.makeDraft(reason: VoiceFeature.State.MoveReason.sessionWentAway)
      } else if state.sessionDetail?.isDraft == true {
        // A draft opened before the first snapshot (cold launch, empty
        // cache) has no folders to offer; refresh its choices as the list
        // arrives so the Project picker is never empty on a live server.
        let recents = state.projectsByRecency
        state.sessionDetail?.projects = recents
        if state.sessionDetail?.draftProject == nil {
          let start = state.newSessionDirectory
          state.sessionDetail?.draftProject = start.map { OpenCodeProject.folder($0, among: recents) } ?? recents.first
        }
      } else if let detail = state.sessionDetail, detail.projects != projects {
        // A session finds its project's folder here (Move to).
        state.sessionDetail?.projects = projects
      }
      for id in state.subagentStack.ids where state.subagentStack[id: id]?.projects != projects {
        state.subagentStack[id: id]?.projects = projects
      }
      let currentUpdatedAt = Dictionary(uniqueKeysWithValues: state.sessions.map { ($0.id, $0.updatedAt) })
      // A cached session that changed is read again rather than dropped, so
      // opening it shows what's new without waiting for the read.
      let changedCached = state.transcriptCache.keys.filter { sessionID in
        guard let current = currentUpdatedAt[sessionID] else { return false }
        return previousUpdatedAt[sessionID].map { $0 != current } ?? false
      }
      state.transcriptCache = state.transcriptCache.filter { currentUpdatedAt[$0.key] != nil }
      state.dirtyCachedTranscriptIDs.removeAll { currentUpdatedAt[$0] == nil }
      for sessionID in changedCached.sorted() {
        state.noteDirtyCachedTranscript(sessionID)
      }
      state.restoreTranscriptCache()
      state.connectionStatus = .connected
      state.connectionErrorMessage = nil
      state.credentialsRejected = false
      state.snapshotFailures = 0
      state.lastKnownActivityDeadline = nil
      if !state.connection.isRecoverySettled { state.connection.settleRecovery() }
      state.initializeInbox()
      let needsAttentionRefresh = !wasConnected
        || !state.isEventStreamLive
        || state.noticeReadiness != .settled
        || Set(Self.attentionDirectories(state)) != Set(previousAttentionDirectories)
      let attention = needsAttentionRefresh ? refreshAttention(state) : .none
      let ancestry = resolveActiveAncestry(state)
      // A few at a time, behind the open session's own read.
      let refreshChanged = drainDirtyCachedTranscripts(&state)
      let prefetch = prefetchTranscripts(state)
      let voiceSnapshot = Effect<Action>.merge(
        notifyVoiceSnapshot(&state, activeIDs: snapshot.activeSessionIDs),
        .cancel(id: CancelID.snapshotRetry),
        .cancel(id: CancelID.lastKnownActivity),
        .cancel(id: CancelID.connectionGrace),
        unattributed ? refreshSnapshot(&state) : .none
      )
      // The open screen hears the server is back, a draft too: a draft that
      // becomes a session in place starts its polls from there.
      let detailReconnected: Effect<Action> = wasConnected || state.sessionDetail == nil
        ? .none : .send(.sessionDetail(.presented(.requestsConnectionChanged(true))))
      // A whole run can start and finish while disconnected. Even idle →
      // idle must revalidate the transcript, not just the working indicator.
      if let detail = state.sessionDetail, let openID = detail.session?.id {
        let update = snapshot.sessions.first(where: { $0.id == openID }).map {
          Effect<Action>.send(.sessionDetail(.presented(.sessionSnapshotUpdated($0))))
        } ?? .none
        let runState = snapshot.activeSessionIDs.contains(openID)
        return .merge(
          attention,
          ancestry,
          prefetch,
          refreshChanged,
          voiceSnapshot,
          detailActivity,
          subagentRuns,
          searchesServer,
          update,
          detail.isExternallyActive == runState
            ? .none
            : .send(.sessionDetail(.presented(.externalRunStateChanged(isRunning: runState)))),
          detailReconnected
        )
      }
      return .merge(attention, ancestry, prefetch, refreshChanged, voiceSnapshot, detailActivity, subagentRuns, searchesServer, detailReconnected)

    case let .activeAncestryResolved(parents):
      let previousDirectories = Self.attentionDirectories(state)
      var added = false
      for (childID, parentID) in parents where state.activeSessionParents[childID] != parentID {
        state.activeSessionParents[childID] = parentID
        added = true
      }
      guard added else { return .none }
      if state.activeSessionParents.count > Self.parentLinkLimit {
        state.activeSessionParents = SessionActivity.ancestry(of: state.activeSessionIDs, parents: state.activeSessionParents)
      }
      state.persistSnapshot(at: snapshotDate.now)
      let known = state.knownParents
      let activeIDs = state.activeSessionIDs
      let reread = { (screen: SessionFeature.State) in
        activeIDs.contains { Self.joinsUnlisted(screen, $0, parents: known) }
      }
      let pushed = forwardToSubagents(state, .familyRefreshRequested, where: reread)
      let detailReread = state.sessionDetail.map {
        reread($0) ? Effect<Action>.send(.sessionDetail(.presented(.familyRefreshRequested))) : .none
      } ?? .none
      // Only a new directory needs a read; the same ones reordered don't.
      let attention = Set(Self.attentionDirectories(state)) == Set(previousDirectories) ? .none : refreshAttention(state)
      return .merge(attention, pushed, detailReread)

    case let .attentionRefreshed(sessionIDs):
      state.attentionSessionIDs = sessionIDs
      // The read the list started: from here on, changes are news.
      if state.noticeReadiness == .listed { state.noticeReadiness = .settled }
      for (id, snapshot) in state.sessionSnapshots {
        let rootID = snapshot.family.first(where: { $0.parentID == nil })?.id
          ?? snapshot.session.parentID ?? id
        guard !sessionIDs.contains(rootID) else { continue }
        // Written back only when pruning changed it: each write reruns the
        // snapshots' `didSet` (busy roots, Catch Up's preview).
        var pruned = snapshot
        pruned.pruneRequests { $0 is OpenCodePermissionRequest || $0.sessionID != "global" }
        if pruned != snapshot { state.sessionSnapshots[id] = pruned }
      }
      return .none

    default:
      return .none
    }
  }

  /// Debounced and serialized: event bursts (subagent swarms finishing)
  /// coalesce into one fetch, and cancel-in-flight guarantees an older
  /// response can never land after a newer one and resurrect stale state.
  /// Execution events from here until the response are re-applied over it.
  func refreshSnapshot(_ state: inout State) -> Effect<Action> {
    let server = state.server
    return .run { send in
      try await clock.sleep(for: .milliseconds(250))
      do {
        LabMarks.mark("home_snapshot_request")
        let snapshot = try await openCodeClient.homeSnapshot(server)
        LabMarks.mark("home_snapshot_response")
        guard !Task.isCancelled else { return }
        await send(.snapshotRefreshed(snapshot))
      } catch {
        guard !Task.isCancelled else { return }
        await send(.snapshotFailed)
      }
    }
    .cancellable(id: CancelID.refresh, cancelInFlight: true)
  }

  /// Upper bound on directories one attention refresh may query.
  static let attentionDirectoryLimit = 8

  /// Directories that can actually hold a pending request. Every
  /// location-scoped read makes the server boot that directory's full
  /// service graph (MCP servers, watchers, plugins) and keep it for an hour,
  /// so asking about all historical directories on each Home refresh once
  /// booted 152 graphs and ~900 child processes. A request can only pend
  /// inside a booted graph, and a session blocked on one is still running,
  /// so running roots, roots already flagged, and the open session cover it.
  static func attentionDirectories(_ state: State) -> [String] {
    let busy = state.busySessionIDs
    let hot = state.sessions
      .filter {
        busy.contains($0.id)
          || state.attentionSessionIDs.contains($0.id)
          || $0.id == state.sessionDetail?.session?.id
      }
      .sorted { $0.updatedAt > $1.updatedAt }
    var seen: Set<String> = []
    return hot.compactMap { seen.insert($0.directory).inserted ? $0.directory : nil }
      .prefix(attentionDirectoryLimit)
      .map { $0 }
  }

  func refreshAttention(_ state: State) -> Effect<Action> {
    let server = state.server
    let roots = state.sessions
    let directories = Self.attentionDirectories(state)
    let board = voiceSessionBoard
    return .run { send in
      try await clock.sleep(for: .milliseconds(150))
      if let sessionIDs = try? await openCodeClient.homeAttention(server, roots, directories) {
        await send(.attentionRefreshed(sessionIDs))
        board.attentionRead(server.persistenceID, true)
      } else if !Task.isCancelled {
        // Kept rows stay on screen, but the delegator reports them as unknown.
        board.attentionRead(server.persistenceID, false)
      }
    }
    .cancellable(id: CancelID.attention, cancelInFlight: true)
  }
}
