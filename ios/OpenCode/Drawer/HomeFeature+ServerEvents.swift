import ComposableArchitecture
import Foundation

extension HomeFeature {
  func reduceServerEvent(into state: inout State, event: OpenCodeServerEvent) -> Effect<Action> {
    switch event {
    case let .sessionViewChanged(sessionID, idle):
      // The event carries the watermark, so unread updates in place rather
      // than refetching the list on every view (which also cancelled the
      // snapshot in flight). `OpenCodeClient` consumes the SSE echo of this
      // device's own `POST /view`, so an event here means another client read
      // the session.
      var becameRead = true
      if let index = state.sessions.firstIndex(where: { $0.id == sessionID }) {
        let next = max(state.sessions[index].viewedMilliseconds ?? 0, idle)
        if state.sessions[index].viewedMilliseconds != next { state.sessions[index].viewedMilliseconds = next }
        if let sessionIdle = state.sessions[index].idleMilliseconds {
          becameRead = idle >= sessionIdle
        }
      }
      let key = state.sessionKey(sessionID)
      if state.manuallyUnreadSessionKeys.contains(key) {
        state.$manuallyUnreadSessionKeys.withLock { _ = $0.remove(key) }
      }
      if becameRead {
        state.clearUnseenBaseline(for: sessionID)
      }
      return .none

    case .connected:
      // A new stream may have missed events; its snapshot is the truth.
      state.runChangesDuringRefresh = [:]
      @Shared(.serverVoiceSupportByServer) var supportByServer: [String: ServerVoiceSupport]
      if supportByServer[state.server.persistenceID] != nil {
        $supportByServer.withLock { $0.removeValue(forKey: state.server.persistenceID) }
      }
      // It may have been set up, updated or come back since: what Voice
      // Provider knew of it, and anything still being asked, no longer counts.
      VoiceModelsCache.invalidate(serverID: state.server.persistenceID)
      if state.sessionDetail?.voice?.serverVoiceSupport != nil,
         state.sessionDetail?.voice?.serverVoiceSupport != .unknown {
        state.sessionDetail?.voice?.serverVoiceSupport = .unknown
      }
      let voiceReconnect: Effect<Action> = state.sessionDetail?.voice?.hasActiveSessionDelegatorTurn == true
        ? .send(.sessionDetail(.presented(.voice(.presented(.sessionDelegatorStreamReconnected)))))
        : .none
      return .merge(familyAndListRefresh(&state), voiceReconnect)

    case let .sessionCreated(sessionID, parentID):
      guard let parentID else { return familyAndListRefresh(&state) }
      // A subagent: the root list is unchanged, and its parent never changes.
      if state.activeSessionParents[sessionID] != parentID {
        state.activeSessionParents[sessionID] = parentID
      }
      let parents = state.knownParents
      state.invalidateSnapshotFamilyReads { $0.family.contains { $0.id == parentID } }
      let rereadDetail: Bool
      if let detail = state.sessionDetail {
        rereadDetail = detail.session == nil
          || detail.familySessions.contains(where: { $0.id == parentID })
          || Self.joinsUnlisted(detail, sessionID, parents: parents)
          || !state.isAttributed(parentID, parents: parents)
      } else {
        rereadDetail = false
      }
      if rereadDetail, state.sessionDetail?.familyReadAt != nil {
        state.sessionDetail?.familyReadAt = nil
      }
      for id in state.subagentStack.ids {
        if let screen = state.subagentStack[id: id],
           screen.familySessions.contains(where: { $0.id == parentID })
             || Self.joinsUnlisted(screen, sessionID, parents: parents) {
          state.subagentStack[id: id]?.familyReadAt = nil
        }
      }
      return .merge(
        rereadDetail ? .send(.sessionDetail(.presented(.familyRefreshRequested))) : .none,
        forwardToSubagentFamilies(state, member: parentID, .familyRefreshRequested)
      )

    case let .contentBatch(sessionID, events):
      noteSessionActivityStep(&state, sessionID: sessionID, events: events)
      // A cached session's copy follows its live events, one read per pause.
      let refresh = state.transcriptCache[sessionID] == nil
        ? Effect<Action>.none
        : refreshCachedTranscript(&state, sessionID, after: Self.cachedTranscriptRefreshDelay, force: true)
      let notify = Effect<Action>.merge(notifyVoiceContentBatch(state, sessionID: sessionID, events: events), refresh)
      // Like the TUI's subagent footer, a new step means the session runs,
      // even when its start came before this stream connected. (An open
      // session's screen reads the batch itself.)
      guard !state.activeSessionIDs.contains(sessionID),
            events.contains(where: { if case .stepStarted = $0 { true } else { false } })
      else { return notify }
      return .merge(noteRunStarted(&state, sessionID: sessionID), notify)

    case let .messageInvalidated(sessionID):
      // A cached copy off screen is read again before it's trusted.
      state.noteDirtyCachedTranscript(sessionID)
      return forwardToSession(state, sessionID: sessionID, .messageInvalidated(sessionID: sessionID))

    case let .revertChanged(sessionID, messageID, committed):
      if let index = state.sessions.firstIndex(where: { $0.id == sessionID }), state.sessions[index].revertMessageID != messageID {
        state.sessions[index].revertMessageID = messageID
      }
      if let snapshot = state.sessionSnapshots[sessionID], snapshot.session.revertMessageID != messageID {
        state.sessionSnapshots[sessionID]?.session.revertMessageID = messageID
      }
      state.noteDirtyCachedTranscript(sessionID)
      guard state.sessionDetail?.session?.id == sessionID else { return .none }
      return .send(.sessionDetail(.presented(.revertChanged(sessionID: sessionID, messageID: messageID, committed: committed))))

    case let .inputQueueChanged(sessionID, inputID):
      // A send of this phone's delivered while its session was off screen
      // shows as sent when the session opens.
      if let inputID {
        promptOutbox.markDelivered(inputID)
        // Off screen, its pending row would otherwise come back on entry.
        removeSnapshotQueuedInput(&state, sessionID: sessionID, inputID: inputID)
      }
      // Queued work lives outside projected history, so only the open
      // session cares; the list already reorders on execution events.
      return forwardToSession(state, sessionID: sessionID, .inputQueueChanged(deliveredID: inputID))

    case let .inputEnqueued(sessionID, input):
      return forwardToSession(state, sessionID: sessionID, .inputEnqueued(input))

    case let .inputCancelled(sessionID, inputID):
      promptOutbox.forgetAdmitted(inputID)
      removeSnapshotQueuedInput(&state, sessionID: sessionID, inputID: inputID)
      return forwardToSession(state, sessionID: sessionID, .inputCancelled(inputID))

    case let .attentionChanged(askedSessionID):
      // A request on a root we already list can light up now; the
      // authoritative refetch settles child-owned requests and removals.
      if let askedSessionID, !state.attentionSessionIDs.contains(askedSessionID),
         state.sessions.contains(where: { $0.id == askedSessionID }) {
        state.attentionSessionIDs.insert(askedSessionID)
      }
      return .merge(
        refreshAttention(state),
        forwardToScreens(state, .requestsChanged) { $0.session != nil }
      )

    case let .shellStarted(shell):
      guard let sessionID = shell.sessionID else { return .none }
      return forwardToSession(state, sessionID: sessionID, .shellStarted(shell))

    case let .shellEnded(shellID):
      for id in state.sessionSnapshots.keys where state.sessionSnapshots[id]?.shells.contains(where: { $0.id == shellID }) == true {
        state.sessionSnapshots[id]?.shells.removeAll { $0.id == shellID }
      }
      return forwardToScreens(state, .shellEnded(shellID))

    case let .jobUpdated(job):
      for id in state.sessionSnapshots.keys {
        guard var snapshot = state.sessionSnapshots[id] else { continue }
        snapshot.apply(job)
        if snapshot != state.sessionSnapshots[id] { state.sessionSnapshots[id] = snapshot }
      }
      // Each screen keeps the jobs of its own tree.
      return forwardToScreens(state, .jobUpdated(job)) { $0.session != nil }

    case let .executionStarted(sessionID):
      let parents = state.knownParents
      let unattributed = !state.isAttributed(sessionID, parents: parents)
      if unattributed {
        state.invalidateSnapshotFamilyReads { !$0.family.contains { $0.id == sessionID } }
      }
      if state.sessionDetail?.voice?.replyWatch.activeSessionIDs.contains(sessionID) == false {
        state.sessionDetail?.voice?.replyWatch.setSessionActive(sessionID, true)
      }
      let changed = SessionFeature.Action.familyRunStateChanged(sessionID: sessionID, isRunning: true)
      let started = noteRunStarted(&state, sessionID: sessionID)
      // Every open screen whose family it may belong to hears it, listed or
      // not. One whose family Home's parent links say it joins, but that
      // hasn't listed it, reads again: its last read's active status may
      // predate this start, and the ancestry pass only follows sessions that
      // status reports running.
      let reread = { (screen: SessionFeature.State) in Self.joinsUnlisted(screen, sessionID, parents: parents) }
      let receivesRunState = { (screen: SessionFeature.State) in
        Self.shouldForwardFamilyRunState(to: screen, sessionID: sessionID, unattributed: unattributed, parents: parents)
      }
      let pushed = Effect<Action>.merge(
        forwardToSubagents(state, changed, where: receivesRunState),
        forwardToSubagents(state, .familyRefreshRequested, where: reread)
      )
      guard let detail = state.sessionDetail, detail.session != nil else { return .merge(started, pushed) }
      return .merge(
        started,
        pushed,
        receivesRunState(detail) ? .send(.sessionDetail(.presented(changed))) : .none,
        reread(detail) ? .send(.sessionDetail(.presented(.familyRefreshRequested))) : .none
      )

    case let .executionEnded(sessionID):
      if state.activeSessionIDs.remove(sessionID) != nil { state.persistSnapshot(at: snapshotDate.now) }
      state.runChangesDuringRefresh[sessionID] = false
      let parents = state.knownParents
      let unattributed = !state.isAttributed(sessionID, parents: parents)
      let receivesRunState = { (screen: SessionFeature.State) in
        Self.shouldForwardFamilyRunState(to: screen, sessionID: sessionID, unattributed: unattributed, parents: parents)
      }
      let notifyVoice = Effect<Action>.merge(
        notifyVoiceExecutionEnded(&state, sessionID: sessionID),
        forwardToSubagents(state, .familyRunStateChanged(sessionID: sessionID, isRunning: false), where: receivesRunState)
      )
      // Refetch for updatedAt/ordering; if the finished run belongs to
      // the open session, stop its working indicator and pull the reply.
      // Unlisted members too, as for a start.
      guard let detail = state.sessionDetail, detail.session != nil else { return .merge(refreshSnapshot(&state), notifyVoice) }
      return .merge(
        refreshSnapshot(&state),
        receivesRunState(detail)
          ? .send(.sessionDetail(.presented(.familyRunStateChanged(sessionID: sessionID, isRunning: false))))
          : .none,
        notifyVoice
      )

    case let .sessionRenamed(sessionID, title):
      state.sessionSnapshots[sessionID]?.session.title = title
      for id in state.sessionSnapshots.keys {
        if let index = state.sessionSnapshots[id]?.family.firstIndex(where: { $0.id == sessionID }) {
          state.sessionSnapshots[id]?.family[index].title = title
        }
      }
      if let index = state.sessions.firstIndex(where: { $0.id == sessionID }) {
        state.sessions[index].title = title
      }
      if let index = state.sessionPages.search?.results.firstIndex(where: { $0.id == sessionID }) {
        state.sessionPages.search?.results[index].title = title
      }
      let pushed = forwardToSubagentFamilies(state, member: sessionID, .familySessionRenamed(sessionID: sessionID, title: title))
      guard let detail = state.sessionDetail,
            detail.familySessions.contains(where: { $0.id == sessionID }) || detail.voice?.target.sessionID == sessionID
      else { return pushed }
      return .merge(.send(.sessionDetail(.presented(.familySessionRenamed(sessionID: sessionID, title: title)))), pushed)

    case let .sessionDeleted(sessionID):
      // A pushed subagent that went away goes back to its parent, before the
      // purge, so popping can't save it again.
      if let index = state.subagentStack.firstIndex(where: { $0.session?.id == sessionID }) {
        state.popSubagents(toDepth: index)
      }
      let cancelSelected: Effect<Action>
      if state.selectedTranscriptFetch?.sessionID == sessionID {
        state.selectedTranscriptFetch = nil
        cancelSelected = .cancel(id: CancelID.selectedTranscript)
      } else {
        cancelSelected = .none
      }
      state.purgeSession(sessionID)
      state.recentlyDeletedIDs.remove(sessionID)
      let voiceDeleted: Effect<Action> = state.sessionDetail?.voice?.usesSessionDelegator == true
        ? .send(.sessionDetail(.presented(.voice(.presented(.sessionDelegatorSessionDeleted(sessionID))))))
        : .none
      let pushed = forwardToSubagentFamilies(state, member: sessionID, .familySessionDeleted(sessionID))
      // A subagent the family read hasn't listed may still own a docked request.
      guard let detail = state.sessionDetail,
            detail.familySessions.contains(where: { $0.id == sessionID }) || detail.waitingSessionIDs.contains(sessionID)
      else { return .merge(cancelSelected, voiceDeleted, pushed) }
      if detail.familyRootID == sessionID {
        state.sessionDetail = state.makeDraft(reason: VoiceFeature.State.MoveReason.sessionWentAway)
        return .merge(cancelSelected, voiceDeleted)
      }
      return .merge(cancelSelected, voiceDeleted, .send(.sessionDetail(.presented(.familySessionDeleted(sessionID)))), pushed)

    case let .sessionArchiveChanged(sessionID, isArchived):
      // Kept in place, so an open session stays open; the lists hide it.
      // The refresh replaces a snapshot read before the change, and brings
      // back one unarchived elsewhere that fell off the listed page.
      if let index = state.sessions.firstIndex(where: { $0.id == sessionID }),
         state.sessions[index].isArchived != isArchived {
        state.sessions[index].archivedMilliseconds = isArchived ? Int64(now.timeIntervalSince1970 * 1_000) : nil
      }
      if isArchived {
        state.sessionPages.search?.results.removeAll { $0.id == sessionID }
        state.markGone(sessionID)
        // The Archived page lists it first, once its list is read.
        if let session = state.sessions.first(where: { $0.id == sessionID }) {
          state.inboxSidebarStatus.archived.insert(session)
        }
      } else {
        state.sessionPages.olderGoneIDs.remove(sessionID)
        state.sessionPages.searchGoneIDs.remove(sessionID)
        state.inboxSidebarStatus.archived.remove(sessionID)
      }
      return refreshSnapshot(&state)

    case let .projectUpdated(project):
      // An echo of what Home has already changes nothing, and so writes nothing.
      if !state.projects.contains(project) { state.projects.upsert(project) }
      if state.sessionDetail?.projects.contains(project) == false { state.sessionDetail?.projects.upsert(project) }
      if state.sessionDetail?.draftProject?.id == project.id, state.sessionDetail?.draftProject != project {
        state.sessionDetail?.draftProject = project
      }
      for index in state.subagentStack.indices where !state.subagentStack[index].projects.contains(project) {
        state.subagentStack[index].projects.upsert(project)
      }
      return .none

    case let .catalogChanged(kind, directory):
      // A screen on the server's own folder (no directory) can't tell, so
      // it reads again too.
      return forwardToScreens(state, .catalogChanged(kind)) { screen in
        directory == nil || screen.effectiveDirectory == nil || screen.effectiveDirectory == directory
      }

    case let .sessionMoved(sessionID, directory):
      // REST stays authoritative: the next snapshot and reads replace this.
      return .merge(
        sessionMoved(&state, sessionID: sessionID, directory: directory),
        forwardToSession(state, sessionID: sessionID, .messageInvalidated(sessionID: sessionID))
      )
    }
  }

  /// Home's record of a run starting: kept over the next snapshot, with the
  /// family link that keeps its root lit after a switch away, and persisted.
  /// A newly spawned child may not be discovered yet: refreshes metadata so
  /// its ancestors light up even when that parent isn't open.
  func noteRunStarted(_ state: inout State, sessionID: String) -> Effect<Action> {
    let parents = state.knownParents
    state.recordActiveAncestry(of: [sessionID], parents: parents)
    let started = state.activeSessionIDs.insert(sessionID).inserted
    state.runChangesDuringRefresh[sessionID] = true
    if started { state.persistSnapshot(at: snapshotDate.now) }
    return state.isAttributed(sessionID, parents: parents) ? .none : refreshSnapshot(&state)
  }

  /// A new stream or a new root: every family may have changed.
  func familyAndListRefresh(_ state: inout State) -> Effect<Action> {
    state.invalidateSnapshotFamilyReads()
    state.sessionDetail?.familyReadAt = nil
    for id in state.subagentStack.ids { state.subagentStack[id: id]?.familyReadAt = nil }
    let refresh = Effect<Action>.merge(refreshSnapshot(&state), forwardToSubagents(state, .familyRefreshRequested))
    guard state.sessionDetail != nil else { return refresh }
    return .merge(refresh, .send(.sessionDetail(.presented(.familyRefreshRequested))))
  }

  private func removeSnapshotQueuedInput(_ state: inout State, sessionID: String, inputID: String) {
    state.sessionSnapshots[sessionID]?.queued.removeAll { $0.id == inputID }
    state.sessionSnapshots[sessionID]?.positions[inputID] = nil
  }
}

extension HomeFeature {
  /// `sessionID` now lives in `directory` (this phone's Move to, or the
  /// server's `session.moved`): Home's copies follow, so attention reads stop
  /// asking the old folder, and every screen holding it hears.
  func sessionMoved(_ state: inout State, sessionID: String, directory: String) -> Effect<Action> {
    if let index = state.sessions.firstIndex(where: { $0.id == sessionID }), state.sessions[index].directory != directory {
      state.sessions[index].directory = directory
    }
    if let current = state.sessionSnapshots[sessionID]?.session.directory, current != directory {
      state.sessionSnapshots[sessionID]?.session.directory = directory
    }
    for id in state.sessionSnapshots.keys {
      if let index = state.sessionSnapshots[id]?.family.firstIndex(where: { $0.id == sessionID && $0.directory != directory }) {
        state.sessionSnapshots[id]?.family[index].directory = directory
      }
    }
    return forwardToScreens(state, .sessionMoved(sessionID: sessionID, directory: directory)) { screen in
      screen.familySessions.contains { $0.id == sessionID && $0.directory != directory }
        || (screen.voice?.target.sessionID == sessionID && screen.voice?.target.directory != directory)
    }
  }
}

private extension [OpenCodeProject] {
  /// Replaces the project with its ID, or puts a new one first.
  mutating func upsert(_ project: OpenCodeProject) {
    if let index = firstIndex(where: { $0.id == project.id }) {
      if self[index] != project { self[index] = project }
    } else {
      insert(project, at: 0)
    }
  }
}
