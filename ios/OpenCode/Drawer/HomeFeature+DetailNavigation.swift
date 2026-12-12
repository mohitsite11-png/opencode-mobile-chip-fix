import ComposableArchitecture
import Foundation

/// Opening a session or draft screen in place of the last one, and pushing
/// subagents over it: what each new screen inherits and what the old one
/// leaves behind.
extension HomeFeature.State {
  /// Navigation needs a timestamp only when it moves a call. Keep the
  /// reducer's clock lazy through the helpers so other switches never read it.
  mutating func makeDetail(
    for session: OpenCodeSession,
    cachedItems: [OpenCodeTranscriptItem]? = nil,
    externalTranscript: Bool = false,
    reason: String = "you opened it",
    now: @autoclosure () -> Date = Date()
  ) -> SessionFeature.State {
    let transition = beginDetailTransition(defaultReason: reason, now: now())
    var detail = SessionFeature.State(
      server: server,
      session: session,
      projects: projects,
      cachedItems: cachedItems,
      initialTranscriptRequestIsExternal: externalTranscript,
      isRunning: activeSessionIDs.contains(session.id),
      navigationID: transition.navID,
      visit: transition.visit
    )
    seedSessionSnapshot(into: &detail)
    detail.streamIsHealthy = isEventStreamLive
    let pending = pendingOpenReadState.removeValue(forKey: session.id)
    applyOpening(for: session, pending: pending, to: &detail)
    _ = unopenedSeen.removeValue(forKey: session.id)
    if let pick = waitingPicks.removeValue(forKey: session.id) {
      detail.currentModel = pick
      detail.pendingModel = pick
    }
    var voice = transition.activeVoice
    voice?.retarget(to: session, reason: transition.reason, endedAt: now())
    finishDetailTransition(&detail, activeVoice: voice, keepsIdentity: transition.keepsIdentity)
    restorePersistedDraft(into: &detail)
    if cachedItems != nil { touchCachedTranscript(for: session) }
    return detail
  }

  mutating func makeDraft(directory: String? = nil, reason: String = "you started a new session") -> SessionFeature.State {
    let transition = beginDetailTransition(defaultReason: reason, targetIsDraft: true)
    var projects = projectsByRecency
    // The voice agent can ask for a draft in a particular project, or in
    // a folder no project holds yet. Otherwise Settings › Sessions ›
    // Start In decides.
    let start = directory ?? newSessionDirectory
    if let start, let index = projects.firstIndex(where: { $0.directory == start }) {
      projects.insert(projects.remove(at: index), at: 0)
    }
    var draft = SessionFeature.State(
      server: server,
      draftProject: start.map { OpenCodeProject.folder($0, among: projects) } ?? projects.first,
      projects: projects,
      lastSessionModel: sessions.lastUsedModel,
      navigationID: transition.navID,
      visit: transition.visit
    )
    var voice = transition.activeVoice
    if let currentVoice = voice {
      let directory = draft.draftProject?.directory ?? sessionDetail?.session?.directory ?? currentVoice.target.directory
      voice?.retargetToDraft(directory: directory, model: draft.currentModel, reason: transition.reason)
    }
    finishDetailTransition(&draft, activeVoice: voice, keepsIdentity: transition.keepsIdentity)
    restorePersistedDraft(into: &draft, preservesExplicitProject: directory != nil)
    return draft
  }

  private mutating func beginDetailTransition(
    defaultReason: String,
    targetIsDraft: Bool = false,
    now: @autoclosure () -> Date = Date()
  ) -> (
    navID: Int, visit: Int, reason: String, activeVoice: VoiceFeature.State?, keepsIdentity: Bool
  ) {
    // Another session replaces the root: whatever was pushed over it goes.
    popSubagents(toDepth: 0, reason: nextMoveReason, now: now())
    rememberSession()
    syncOutgoingDetailDraft(targetIsDraft: targetIsDraft)
    let reason = nextMoveReason ?? defaultReason
    nextMoveReason = nil
    // Keeping the identity keeps a live call's or recording's effects alive.
    let activeVoice = sessionDetail?.voice.flatMap { $0.phase.isTerminal ? nil : $0 }
    let keepsIdentity = activeVoice != nil || sessionDetail?.carriedDictation != nil
    // Every move counts, identity kept or not (`selectedTranscriptFetch`).
    let fresh = nextDetailID()
    let navID = keepsIdentity ? (sessionDetail?.navigationID ?? fresh) : fresh
    return (navID, fresh, reason, activeVoice, keepsIdentity)
  }

  private mutating func finishDetailTransition(
    _ detail: inout SessionFeature.State,
    activeVoice: VoiceFeature.State?,
    keepsIdentity: Bool
  ) {
    if var voice = activeVoice {
      voice.replyWatch.activeSessionIDs = activeSessionIDs
      voice.viewing = detail.browser.viewing
      detail.voice = voice
    }
    detail.reconcileInvariants()
    // The screen swaps details in place without appearing again, so the
    // new one inherits whether it is on screen.
    detail.isVisible = sessionDetail?.isVisible ?? false
    // Its timers wait, as the last one's did, for the server and the return.
    detail.requestsConnectionIsAvailable = isConnected
    detail.isSceneActive = sessionDetail?.isSceneActive ?? true
    detail.isBackgrounded = sessionDetail?.isBackgrounded ?? false
    detail.inheritsLiveWork = keepsIdentity
    // The same identity names the Working line's runs, so their numbers carry on.
    if keepsIdentity { detail.workingRun.counter = sessionDetail?.workingRun.counter ?? 0 }
    // Raise to Talk's grace after a recording follows the screen too.
    detail.dictationEndedAt = sessionDetail?.dictationEndedAt
    carryDictation(into: &detail)
  }

  mutating func rememberSession() {
    guard let detail = sessionDetail else { return }
    remember(detail)
  }

  mutating func remember(_ detail: SessionFeature.State) {
    guard let snapshot = SessionFeature.SwitchSnapshot(detail) else { return }
    let id = snapshot.session.id
    guard !recentlyDeletedIDs.contains(id),
          sessions.contains(where: { $0.id == id }) || snapshot.session.parentID != nil else { return }
    // Deltas update the detail between cache publications. On leaving,
    // keep the words now on screen (or the row that just settled them).
    if detail.items.suffix(SessionFeature.initialFetchLimit).contains(where: \.isInProgressText)
      || transcriptCache[id]?.contains(where: \.isInProgressText) == true {
      publishTranscript(sessionID: id, items: detail.cacheableItems)
    }
    sessionSnapshots[id] = snapshot
    syncSeenWatermark(from: detail, sessionID: id)
    if let rootID = detail.familyRootID, rootID != id, sessionSnapshots[rootID] != nil {
      sessionSnapshots[rootID]?.family = snapshot.family
      sessionSnapshots[rootID]?.familyReadAt = snapshot.familyReadAt
      sessionSnapshots[rootID]?.permissions = snapshot.permissions
      sessionSnapshots[rootID]?.forms = snapshot.forms
      sessionSnapshots[rootID]?.formAnswers = snapshot.formAnswers
      sessionSnapshots[rootID]?.questionPageIndices = snapshot.questionPageIndices
      sessionSnapshots[rootID]?.collapsedRequests = snapshot.collapsedRequests
      sessionSnapshots[rootID]?.answerDrafts = snapshot.answerDrafts
      sessionSnapshots[rootID]?.hasLoadedRequests = snapshot.hasLoadedRequests
      sessionSnapshots[rootID]?.completedRequests = snapshot.completedRequests
      sessionSnapshots[rootID]?.selectedRequest = snapshot.selectedRequest
    }
    sessionSnapshotOrder.removeAll { $0 == id }
    sessionSnapshotOrder.append(id)
    while sessionSnapshotOrder.count > HomeFeature.transcriptMemoryLimit {
      sessionSnapshots[sessionSnapshotOrder.removeFirst()] = nil
    }
  }

  /// Pushes `session`, a subagent of the screen on top, over it. Its first
  /// frame comes from what the parent already knows (its transcript, its
  /// own subagents, their requests), so nothing new is read to show it.
  mutating func pushSubagent(_ session: OpenCodeSession, reason: String? = nil, now: @autoclosure () -> Date = Date()) {
    guard let parent = topDetail, parent.session?.id != session.id else { return }
    var detail = SessionFeature.State(
      server: server,
      session: session,
      projects: projects,
      cachedItems: parent.familyTranscriptCache[session.id] ?? cachedTranscriptItems(for: session),
      isRunning: activeSessionIDs.contains(session.id) || parent.activeFamilySessionIDs.contains(session.id),
      navigationID: nextPushedDetailID()
    )
    seedSessionSnapshot(into: &detail)
    detail.streamIsHealthy = isEventStreamLive || parent.streamIsHealthy
    detail.requestsConnectionIsAvailable = parent.requestsConnectionIsAvailable
    detail.isBackgrounded = parent.isBackgrounded
    applyOpening(for: session, to: &detail)
    _ = unopenedSeen.removeValue(forKey: session.id)
    if let pick = waitingPicks.removeValue(forKey: session.id) {
      detail.currentModel = pick
      detail.pendingModel = pick
    } else if sessionSnapshots[session.id] == nil,
              let pick = parent.familyPendingModels[session.id] {
      detail.currentModel = pick
      detail.pendingModel = pick
    }
    let known = Set(detail.familySessions.map(\.id))
    detail.familySessions += SessionActivity.descendants(of: session.id, in: parent.familySessions)
      .filter { !known.contains($0.id) }
    if detail.familyReadAt == nil { detail.familyReadAt = parent.familyReadAt }
    if !detail.hasLoadedPendingRequests {
      let members = Set(detail.familySessions.map(\.id))
      detail.permissionRequests = parent.permissionRequests.filter { members.contains($0.sessionID) }
      detail.formRequests = parent.formRequests.filter { members.contains($0.sessionID) }
      let formIDs = Set(detail.formRequests.map(\.id))
      detail.formAnswers = parent.formAnswers.filter { id, _ in formIDs.contains(id) }
      // A question folded or paged in the parent stays so in its subagent.
      detail.questionPageIndices = parent.questionPageIndices.filter { id, _ in formIDs.contains(id) }
      detail.requestDock.collapsedRequestIDs = parent.requestDock.collapsedRequestIDs.intersection(formIDs)
      detail.hasLoadedPendingRequests = parent.hasLoadedPendingRequests
    }
    detail.activeFamilySessionIDs.formUnion(parent.activeFamilySessionIDs)
    detail.callsFromRoot = true
    detail.isVisible = sessionDetail?.isVisible ?? false
    detail.isSceneActive = sessionDetail?.isSceneActive ?? true
    // A request it inherits docks from the first frame, as a restored
    // snapshot's does, so its parked draft comes back as the message.
    if detail.wantsRequestDock, !detail.isAnsweringRequest { detail.beginAnswering() }
    restorePersistedDraft(into: &detail)
    subagentStack.append(detail)
    markTopScreen()
    absorbSharedDrafts()
    retargetCallToTop(reason: reason ?? "you opened a subagent", now: now())
  }

  /// Only the screen on top of the stack plays a request's arrival.
  private mutating func markTopScreen() {
    let covered = !subagentStack.isEmpty
    sessionDetail?.isCovered = covered
    let top = subagentStack.last?.id
    for id in subagentStack.ids { subagentStack[id: id]?.isCovered = id != top }
  }

  /// Takes pushed subagents off down to `depth`. Their composers wait for
  /// their sessions like shared items, their transcripts stay with the
  /// parent for the next push, and a recording there ends with its words.
  mutating func popSubagents(toDepth depth: Int, reason: String? = nil, now: @autoclosure () -> Date = Date()) {
    let targetDepth = max(depth, 0)
    guard subagentStack.count > targetDepth else { return }
    for id in subagentStack.ids.dropFirst(targetDepth) {
      if subagentStack[id: id]?.hasRenderedFirstContentFrame == true, subagentStack[id: id]?.isSceneActive == true {
        subagentStack[id: id]?.noteLeaving()
      }
      subagentStack[id: id]?.isVisible = false
    }
    while subagentStack.count > targetDepth {
      var child = subagentStack.removeLast()
      // A recording's words so far live in its hold until it ends: they
      // park with the composer, as a call taking the mic keeps them.
      if let hold = child.dictationHold { child.draft = hold.text }
      remember(child)
      if let sessionID = child.session?.id {
        // While its bar answers a request, the message is the one parked
        // aside; the bar's words are an answer, never a message draft.
        parkDraft(child.parkedComposer ?? child.draftState, for: sessionID)
        let items = Array(child.cacheableItems.suffix(SessionFeature.initialFetchLimit))
        if let parentID = subagentStack.last?.id {
          subagentStack[id: parentID]?.familyTranscriptCache[sessionID] = items
        } else {
          sessionDetail?.familyTranscriptCache[sessionID] = items
        }
      }
    }
    markTopScreen()
    retargetCallToTop(reason: reason ?? "you went back", now: now())
  }

  /// Shared by the selected detail and Catch Up's inert next-card preview.
  func seedSessionSnapshot(into detail: inout SessionFeature.State) {
    guard let session = detail.session, let snapshot = sessionSnapshots[session.id],
          snapshot.session.directory == session.directory else { return }
    snapshot.restore(into: &detail)
    // Home receives run events even while this session is off screen.
    detail.activeFamilySessionIDs = activeSessionIDs
    if !isConnected { detail.familyReadAt = nil }
  }

  mutating func parkDraft(_ composer: SessionFeature.State.DraftState, for sessionID: String?) {
    parkPersistedDraft(composer, for: sessionID)
  }

  /// A recording follows the screen to the next session, as a call does:
  /// the new detail keeps the old one's identity (see `makeDetail`), so
  /// the recording's effect lives on, and it is sent wherever it is when
  /// Send is tapped. What was typed beside it stays with its own session
  /// and is back in the composer there. Catch Up keeps its own composer.
  mutating func carryDictation(into detail: inout SessionFeature.State) {
    guard let old = sessionDetail, let carried = old.carriedDictation else { return }
    if catchUp == nil, old.readsOnView {
      parkDraft(old.sessionComposer, for: old.session?.id)
    }
    detail.isSceneActive = old.isSceneActive
    detail.adoptDictation(carried)
  }
}
