import ComposableArchitecture
import Foundation

extension HomeFeature {
  func reduceDrawer(into state: inout State, action: Action) -> Effect<Action> {
    switch action {
    case .settingsTapped:
      state.showSettings()
      return .none

    case let .sessionDrawerArrived(isOpen):
      state.isDrawerOpen = isOpen
      // Server Flow: a switch-back note is seen once, with the drawer.
      guard isOpen else {
        state.serverSwitchNote = nil
        return .none
      }
      // The reader is about to choose a session: read the likeliest ones
      // again now, so the one they open already has what's new.
      let likely = state.sessionsByPriority().prefix(Self.prefetchCount).map(\.id)
      // Ahead of any read still waiting out its delay.
      return .merge(likely.map { refreshCachedTranscript(&state, $0, freshFor: 5, force: true) })

    case let .drawerRowPressed(sessionID):
      // The tap usually follows within a few hundred milliseconds.
      return refreshCachedTranscript(&state, sessionID, freshFor: 2, force: true)

    case let .cachedTranscriptRefreshed(sessionID, items):
      state.fetchingTranscripts.remove(sessionID)
      guard state.refreshingTranscripts.remove(sessionID) != nil else { return .none }
      // The opened session owns its entry.
      guard let items, canCacheBackgroundTranscript(state, sessionID: sessionID) else { return .none }
      state.transcriptReadAt[sessionID] = now
      state.noteUnopenedCopy(sessionID: sessionID)
      let refreshed = state.activeSessionIDs.contains(sessionID)
        ? SessionFeature.preservingInProgressText(items, from: state.transcriptCache[sessionID] ?? []) : items
      state.publishTranscript(sessionID: sessionID, items: refreshed)
      state.persistTranscriptCache(including: sessionID)
      return .none

    case let .viewAcknowledged(sessionID, idle):
      state.noteViewAcknowledged(sessionID: sessionID, idle: idle)
      return .none

    case let .transcriptPrefetched(sessionID, items):
      // Fill an empty slot only; an opened session owns its entry.
      guard canCacheBackgroundTranscript(state, sessionID: sessionID),
            state.transcriptCache[sessionID] == nil else { return .none }
      state.publishTranscript(sessionID: sessionID, items: items)
      state.persistTranscriptCache(including: sessionID)
      return .none

    case let .selectedTranscriptResponse(sessionID, result, pageCursor):
      guard let fetch = state.selectedTranscriptFetch, fetch.sessionID == sessionID,
            fetch.transition == state.detailGeneration,
            state.sessionDetail?.session?.id == sessionID else { return .none }
      state.selectedTranscriptFetch = nil
      if case let .success(items) = result {
        state.publishTranscript(sessionID: sessionID, items: items)
        state.persistTranscriptCache(including: sessionID)
      }
      return .send(.sessionDetail(.presented(.transcriptResponse(sessionID: sessionID, result, pageCursor: pageCursor))))

    case let .sessionNavigationReady(sessionID):
      guard state.selectedTranscriptFetch?.sessionID == sessionID,
            let session = state.sessions.first(where: { $0.id == sessionID }) else { return .none }
      let reason = state.nextMoveReason
      state.sessionDetail = state.makeDetail(for: session, externalTranscript: true, now: now)
      let transitions = state.detailGeneration
      state.selectedTranscriptFetch?.transition = transitions
      state.pushPendingSubagent(reason: reason, now: now)
      LabMarks.mark("session_navigation_started", sessionID: sessionID)
      return .none

    case .newSessionTapped:
      // A draft is local; the server is only needed on first send, which
      // reports failure in the transcript. The event stream drops often on
      // a phone, so a retrying connection must not dead-end the button.
      // Only a confirmed outage blocks it.
      guard state.connectionStatus != .disconnected else { return .none }
      state.leaveCatchUp()
      state.sessionDetail = state.makeDraft(reason: "you tapped New Session")
      return .none

    case .drawerCallTapped:
      guard state.drawerShowsCallButton else { return .none }
      // A live call: its orb, floating above the open drawer, grows into
      // the call's card (the orb's own tap, with its haptic). Never an End:
      // that's on the card.
      if state.drawerCallIsLive {
        return .send(.sessionDetail(.presented(.voice(.presented(.floatingStage(.orbTapped))))))
      }
      guard state.connectionStatus != .disconnected else { return .none }
      // The screen on top's own call: dictation yields first, and a pushed
      // subagent asks the root, which owns the call. No haptic here: the
      // call's start plays it. The drawer stays open under the orb.
      if let detail = state.sessionDetail, detail.session != nil || detail.draftProject != nil {
        CallTrigger.drawer.log()
        if let top = state.subagentStack.ids.last {
          return .send(.subagentStack(.element(id: top, action: .voiceTapped)))
        }
        return .send(.sessionDetail(.presented(.voiceTapped)))
      }
      // Nothing behind it to call: Start Voice Call's Last Viewed path.
      return openSystemDestination(.lastViewed, startsCall: true, trigger: .drawer, &state)

    case .pairedComputerOpened:
      // A computer just paired opens the drawer on its sessions, newest
      // first, for the person to pick one. With none, or something already
      // on screen, nothing moves.
      let roots = state.sessions.filter { $0.parentID == nil }.count
      guard roots > 0, state.sessionDetail?.isDraft != false, state.catchUp == nil else {
        AppLog.app.info("paired computer keeps draft sessions=\(roots)")
        return .none
      }
      AppLog.app.info("paired computer opens drawer sessions=\(roots)")
      state.drawerOpenRequest = state.detailGeneration
      return .none

    case .firstComputerPaired:
      // The install's first computer opens a new session in its latest
      // project, with starter prompts, ready to send. With no project
      // but the home folder, or something already on screen, it lands
      // as any new computer does.
      guard state.sessionDetail?.isDraft != false, state.catchUp == nil,
            let project = state.firstSessionProject else {
        AppLog.app.info("first computer has no project to open projects=\(state.projects.count)")
        return reduceDrawer(into: &state, action: .pairedComputerOpened)
      }
      AppLog.app.info("first computer opens a ready session projects=\(state.projects.count)")
      state.sessionDetail = state.makeDraft(directory: project.directory, reason: "you paired your first computer")
      state.sessionDetail?.starterPrompts = SessionFeature.State.firstSessionStarters
      return .none

    case .drawerOpenRequestHandled:
      state.drawerOpenRequest = nil
      return .none

    case let .sessionTapped(sessionID):
      // Navigation and cached transcripts do not require a live event stream.
      guard let session = state.sessions.first(where: { $0.id == sessionID }) else { return .none }
      let moveReason = state.nextMoveReason
      if state.pendingSubagentPush?.parentID != sessionID { state.pendingSubagentPush = nil }
      // A subagent (a link, a notification, the voice agent) lands pushed
      // over its parent when the parent is at hand; otherwise on its own.
      // Already pushed: go back to it, never rebuild it as the root.
      if session.parentID != nil, state.catchUp == nil,
         let index = state.subagentStack.firstIndex(where: { $0.session?.id == sessionID }) {
        state.nextMoveReason = nil
        state.popSubagents(toDepth: index + 1, reason: moveReason, now: now)
        return acknowledgeView(session, server: state.server)
      }
      if let parentID = session.parentID, state.topDetail?.session?.id != sessionID {
        if let index = state.subagentStack.firstIndex(where: { $0.session?.id == parentID }), state.catchUp == nil {
          state.nextMoveReason = nil
          state.popSubagents(toDepth: index + 1, reason: moveReason, now: now)
          state.pushSubagent(session, reason: moveReason, now: now)
          return cancelBackgroundTranscriptReads(&state, including: [sessionID])
        }
        if state.sessionDetail?.session?.id == parentID, state.catchUp == nil {
          state.nextMoveReason = nil
          state.popSubagents(toDepth: 0, reason: moveReason, now: now)
          state.pushSubagent(session, reason: moveReason, now: now)
          return cancelBackgroundTranscriptReads(&state, including: [sessionID])
        }
        if state.sessions.contains(where: { $0.id == parentID }) {
          state.pendingSubagentPush = session
          if state.voiceNavigationToolID != nil { return reduceDrawer(into: &state, action: .sessionTapped(parentID)) }
          return .send(.sessionTapped(parentID))
        }
      }
      // Opening a session leaves the stack for the session it names.
      state.leaveCatchUp()
      // Sessions you open are the Share Sheet's suggestions.
      if session.parentID == nil { shareInbox.donateSuggestion(state.server.persistenceID, sessionID, session.title) }
      // Re-opening the session already on screen (a repeated row tap) must
      // not rebuild it and lose the composer draft.
      if state.sessionDetail?.session?.id == sessionID {
        let view = openViewedSession(session, cachedItems: nil, opensDetail: false, into: &state)
        state.nextMoveReason = nil
        state.promoteCatchUpDetail()
        // The drawer's row for the session on screen goes back to it, from
        // under any page or subagent.
        if state.sessionDetail?.browser.isOpen == true { state.sessionDetail?.browser.close() }
        state.popSubagents(toDepth: 0, reason: moveReason, now: now)
        state.pushPendingSubagent(reason: moveReason, now: now)
        guard let pushedID = state.subagentStack.last?.session?.id else {
          return view
        }
        return .merge(
          cancelBackgroundTranscriptReads(&state, including: [sessionID, pushedID]),
          view
        )
      }
      LabMarks.mark("session_tap", sessionID: sessionID)
      PerfTimeline.switchStarted(sessionID)
      // The opened session reads itself; background reads step aside so it
      // gets the connection.
      guard let cachedItems = state.cachedTranscriptItems(for: session) else {
        let view = openViewedSession(session, cachedItems: nil, opensDetail: false, into: &state)
        let server = state.server
        state.selectedTranscriptFetch = SelectedTranscriptFetch(sessionID: sessionID, transition: state.detailGeneration)
        // An authorized voice open commits in the guarded Home action. Only
        // the transcript load is asynchronous; no delayed navigation action
        // can arrive after the shared operation times out or is refused.
        let voiceNavigation = state.voiceNavigationToolID != nil
        if voiceNavigation {
          let reason = state.nextMoveReason
          state.sessionDetail = state.makeDetail(for: session, externalTranscript: true, now: now)
          let generation = state.detailGeneration
          state.selectedTranscriptFetch?.transition = generation
          state.pushPendingSubagent(reason: reason, now: now)
        }
        return .merge(
          cancelBackgroundTranscriptReads(&state, including: [sessionID]),
          view,
          .run { send in
            LabMarks.mark("selected_transcript_effect_started", sessionID: sessionID)
            async let loaded = selectedTranscript(server: server, sessionID: sessionID)
            if !voiceNavigation { await send(.sessionNavigationReady(sessionID)) }
            let (result, pageCursor) = await loaded
            await send(.selectedTranscriptResponse(sessionID: sessionID, result, pageCursor: pageCursor))
          }
          .cancellable(id: CancelID.selectedTranscript, cancelInFlight: true)
        )
      }
      let view = openViewedSession(session, cachedItems: cachedItems, into: &state)
      LabMarks.mark("session_navigation_started", sessionID: sessionID)
      return .merge(
        view,
        .cancel(id: CancelID.selectedTranscript)
      )

    case let .togglePin(sessionID):
      guard state.sessions.contains(where: { $0.id == sessionID }) else { return .none }
      haptics.play(.selection)
      let key = state.sessionKey(sessionID)
      if state.isPinned(sessionID) {
        state.$pinnedSessionKeys.withLock { $0.removeAll { $0 == key } }
      } else {
        state.$pinnedSessionKeys.withLock { $0.append(key) }
      }
      return .none

    case let .toggleMute(sessionID):
      guard state.sessions.contains(where: { $0.id == sessionID }) else { return .none }
      haptics.play(.selection)
      let key = state.sessionKey(sessionID)
      if state.isMuted(sessionID) {
        state.$mutedSessionKeys.withLock { _ = $0.remove(key) }
      } else {
        state.$mutedSessionKeys.withLock { _ = $0.insert(key) }
      }
      // A muted card leaves the stack unless it is the one on screen.
      state.reconcileCatchUp()
      return .none

    case let .toggleHidden(sessionID):
      guard state.sessions.contains(where: { $0.id == sessionID }) else { return .none }
      haptics.play(.selection)
      let key = state.sessionKey(sessionID)
      if state.isHidden(sessionID) {
        state.$hiddenSessionKeys.withLock { _ = $0.remove(key) }
      } else {
        state.$hiddenSessionKeys.withLock { _ = $0.insert(key) }
      }
      return .none

    case let .toggleOpenAtLaunch(sessionID):
      guard state.sessions.contains(where: { $0.id == sessionID }) else { return .none }
      haptics.play(.selection)
      state.toggleOpenAtLaunch(sessionID)
      return .none

    case let .movePinUp(id):
      let ids = state.pinnedSessions.map(\.id)
      guard let index = ids.firstIndex(of: id), index > 0 else { return .none }
      return movePin(&state, id: id, before: ids[index - 1])

    case let .movePinDown(id):
      let ids = state.pinnedSessions.map(\.id)
      guard let index = ids.firstIndex(of: id), index + 1 < ids.count else { return .none }
      let next = index + 2 < ids.count ? ids[index + 2] : nil
      return movePin(&state, id: id, before: next)

    case .drawerPinZoneCrossed:
      haptics.play(.threshold)
      return .none

    case .drawerPinSlotChanged:
      haptics.play(.selection)
      return .none

    case let .drawerRowDropReleased(sessionID, pinnedIndex):
      if willChangePins(state, id: sessionID, at: pinnedIndex) {
        haptics.play(.snap)
      }
      return .none

    case let .drawerRowDropped(sessionID, pinnedIndex):
      return dropPin(&state, id: sessionID, at: pinnedIndex)

    case let .deleteSessionTapped(sessionID):
      state.pendingDeletion = state.sessions.first { $0.id == sessionID }
      state.deletionError = nil
      return .none

    case .deleteSessionCancelled:
      state.pendingDeletion = nil
      return .none

    case .deleteSessionConfirmed:
      guard let session = state.pendingDeletion,
            let backup = hideSession(&state, session: session)
      else {
        state.pendingDeletion = nil
        return .none
      }
      state.pendingDeletion = nil
      state.deletionError = nil
      haptics.play(.confirm)
      let server = state.server
      let deletion = Effect<Action>.run { send in
        do throws(OpenCodeClientError) {
          try await openCodeClient.deleteSession(server, session.id)
          await send(.deleteSessionResponse(sessionID: session.id, backup: backup, error: nil))
        } catch {
          await send(.deleteSessionResponse(sessionID: session.id, backup: backup, error: error))
        }
      }
      .cancellable(id: CancelID.deleteSession(session.id), cancelInFlight: true)
      let cancelSelected: Bool
      if state.selectedTranscriptFetch?.sessionID == session.id {
        state.selectedTranscriptFetch = nil
        cancelSelected = true
      } else {
        cancelSelected = backup.replacementDraftID != nil
      }
      return .merge(
        .cancel(id: CancelID.prefetch),
        cancelSelected ? .cancel(id: CancelID.selectedTranscript) : .none,
        deletion
      )

    case let .deleteSessionResponse(sessionID, backup, error):
      guard let error else {
        state.purgeSession(sessionID)
        shareInbox.removeSuggestions(state.server.persistenceID, [sessionID])
        return .none
      }
      state.recentlyDeletedIDs.remove(sessionID)
      restoreSession(&state, from: backup)
      state.deletionError = "Couldn’t delete “\(backup.session.title)”. \(error.message)"
      haptics.play(.error)
      return .run { send in
        try await clock.sleep(for: .seconds(3))
        await send(.clearDeletionError)
      }
      .cancellable(id: CancelID.deletionError, cancelInFlight: true)

    case .clearDeletionError:
      state.deletionError = nil
      return .none

    case let .markRead(sessionID):
      guard let session = state.sessions.first(where: { $0.id == sessionID }) else { return .none }
      haptics.play(.selection)
      state.markReadLocally(session)
      state.clearUnseenBaseline(for: session.id)
      return acknowledgeView(session, server: state.server)

    case let .markUnread(sessionID):
      guard let session = state.sessions.first(where: { $0.id == sessionID }) else { return .none }
      haptics.play(.selection)
      state.markUnreadLocally(session)
      // A receipt still in flight would otherwise mark it read again.
      return .cancel(id: CancelID.viewReceipt(sessionID))

    case let .playgroundSetSessionDetail(detail):
      state.sessionDetail = detail
      return .none

    case let .playgroundReplaceState(next):
      state = next
      return .none

    default:
      return .none
    }
  }

  /// Marks `session` as the last-viewed, locally read session and, when
  /// `opensDetail` is true and it isn't already on screen, opens its detail,
  /// pushes any pending subagent, and cancels background transcript reads,
  /// then acknowledges the view.
  func openViewedSession(
    _ session: OpenCodeSession,
    cachedItems: [OpenCodeTranscriptItem]?,
    opensDetail: Bool = true,
    reason: String = "you opened it",
    into state: inout State
  ) -> Effect<Action> {
    if state.lastViewedSessionIDs[state.server.persistenceID] != session.id {
      state.$lastViewedSessionIDs.withLock { $0[state.server.persistenceID] = session.id }
    }
    state.markReadLocally(session)
    let openedNewDetail = opensDetail && state.sessionDetail?.session?.id != session.id
    if openedNewDetail {
      let moveReason = state.nextMoveReason
      state.sessionDetail = state.makeDetail(for: session, cachedItems: cachedItems, reason: reason, now: now)
      state.pushPendingSubagent(reason: moveReason, now: now)
    }
    return .merge(
      openedNewDetail ? cancelBackgroundTranscriptReads(&state, including: [session.id]) : .none,
      acknowledgeView(session, server: state.server)
    )
  }

  func hideSession(_ state: inout State, session: OpenCodeSession) -> DeletionBackup? {
    guard let sessionIndex = state.sessions.firstIndex(where: { $0.id == session.id }) else { return nil }
    let wasOpen = state.sessionDetail?.familyRootID == session.id
    let openItems = wasOpen ? state.sessionDetail?.cacheableItems ?? [] : []
    var backup = DeletionBackup(
      session: session,
      sessionIndex: sessionIndex,
      wasActive: state.activeSessionIDs.contains(session.id),
      neededAttention: state.attentionSessionIDs.contains(session.id),
      runChangeDuringRefresh: state.runChangesDuringRefresh[session.id],
      openItems: openItems
    )
    state.recentlyDeletedIDs.insert(session.id)
    state.sessions.remove(at: sessionIndex)
    state.activeSessionIDs.remove(session.id)
    state.attentionSessionIDs.remove(session.id)
    state.runChangesDuringRefresh[session.id] = nil
    if wasOpen {
      state.sessionDetail = state.makeDraft(reason: "you deleted the session")
      backup.replacementDraftID = state.sessionDetail?.navigationID
    }
    return backup
  }

  func restoreSession(_ state: inout State, from backup: DeletionBackup) {
    guard !state.sessions.contains(where: { $0.id == backup.session.id }) else { return }
    state.sessions.insert(backup.session, at: min(backup.sessionIndex, state.sessions.endIndex))
    if backup.wasActive { state.activeSessionIDs.insert(backup.session.id) }
    if backup.neededAttention { state.attentionSessionIDs.insert(backup.session.id) }
    if let change = backup.runChangeDuringRefresh { state.runChangesDuringRefresh[backup.session.id] = change }
    // Reopen only if the reader is still looking at the untouched draft the
    // deletion left behind; anywhere else they have moved on.
    if let draftID = backup.replacementDraftID, let detail = state.sessionDetail,
       detail.navigationID == draftID, detail.isDraft, !detail.hasPromptContent {
      state.sessionDetail = state.makeDetail(for: backup.session, cachedItems: backup.openItems, reason: "you undid a delete")
    }
  }

  private func canCacheBackgroundTranscript(_ state: State, sessionID: String) -> Bool {
    state.topDetail?.session?.id != sessionID
      && state.sessionDetail?.session?.id != sessionID
      && state.selectedTranscriptFetch?.sessionID != sessionID
      && state.sessions.contains(where: { $0.id == sessionID })
      && !state.recentlyDeletedIDs.contains(sessionID)
  }

  private func insertPinKey(_ state: inout State, key: String, before targetKey: String?) {
    state.$pinnedSessionKeys.withLock { keys in
      keys.removeAll { $0 == key }
      if let targetKey, let index = keys.firstIndex(of: targetKey) {
        keys.insert(key, at: index)
      } else {
        // Server-scoped keys for other servers retain their relative order;
        // this server's pin moves to the end of its visible sequence.
        let insertion = keys.lastIndex { $0.hasPrefix("\(state.server.persistenceID)|") }
          .map { keys.index(after: $0) } ?? keys.endIndex
        keys.insert(key, at: insertion)
      }
    }
  }

  func movePin(_ state: inout State, id: String, before targetID: String?) -> Effect<Action> {
    let key = state.sessionKey(id)
    guard state.pinnedSessionKeys.contains(key) else { return .none }
    let targetKey = targetID.map(state.sessionKey)
    guard targetKey != key else { return .none }
    insertPinKey(&state, key: key, before: targetKey)
    haptics.play(.selection)
    return .none
  }

  func willChangePins(_ state: State, id: String, at pinnedIndex: Int?) -> Bool {
    guard state.sessions.contains(where: { $0.id == id }) else { return false }
    let wasPinned = state.isPinned(id)
    guard let pinnedIndex else { return wasPinned }
    guard wasPinned else { return true }
    let otherCount = state.pinnedSessions.count - 1
    let clamped = min(max(pinnedIndex, 0), max(otherCount, 0))
    return state.pinnedSessions.firstIndex(where: { $0.id == id }) != clamped
  }

  func dropPin(_ state: inout State, id: String, at pinnedIndex: Int?) -> Effect<Action> {
    guard willChangePins(state, id: id, at: pinnedIndex) else { return .none }
    let key = state.sessionKey(id)
    guard let pinnedIndex else {
      state.$pinnedSessionKeys.withLock { $0.removeAll { $0 == key } }
      return .none
    }
    let otherIDs = state.pinnedSessions.map(\.id).filter { $0 != id }
    let clamped = min(max(pinnedIndex, 0), otherIDs.count)
    let targetKey = clamped < otherIDs.count ? state.sessionKey(otherIDs[clamped]) : nil
    insertPinKey(&state, key: key, before: targetKey)
    return .none
  }
}

/// The drawer's Call button: whether it's offered, and on what.
extension HomeFeature.State {
  /// The drawer offers a call (its orb floats above the open drawer): with
  /// Voice set up, and with
  /// something to call: the session or project draft behind the drawer, or
  /// the session Start Voice Call's Last Viewed path would open. A draft
  /// with no project and no session to fall back on offers none, rather
  /// than opening a project picker behind the drawer.
  var drawerOffersCall: Bool {
    guard let detail = sessionDetail else { return lastViewedOrNewestSession != nil }
    guard detail.isVoiceAvailable else { return false }
    return detail.session != nil || detail.draftProject != nil || lastViewedOrNewestSession != nil
  }

  /// A call is on the screen behind the drawer, live or still showing how it
  /// ended (until the call lets go of the screen, as the composer's call
  /// button used to wait): the Call button shows it, and a tap brings it
  /// forward. A redial before then would start under the last call's exit.
  var drawerCallIsLive: Bool {
    sessionDetail?.voice != nil
  }

  /// The drawer's Call button: offered, or showing the live call.
  var drawerShowsCallButton: Bool {
    drawerOffersCall || drawerCallIsLive
  }

  /// The session Start Voice Call's Last Viewed path opens: the last one
  /// viewed on this server, else the newest unarchived root session.
  var lastViewedOrNewestSession: OpenCodeSession? {
    lastViewedSessionIDs[server.persistenceID].flatMap { id in sessions.first { $0.id == id } }
      ?? sessions.filter { $0.parentID == nil && !$0.isArchived }.max { $0.updatedAt < $1.updatedAt }
  }
}
