import ComposableArchitecture
import Foundation

extension SessionFeature.State {
  /// Nil when there's nothing to show: the send failed or was cancelled,
  /// or the turn ended (or was stopped) without prose.
  var browserPeek: BrowserPeek? {
    guard browser.isOpen, let id = browser.peekMessageID,
          failedSends[id: id] == nil, !cancelledInputIDs.contains(id) else { return nil }
    if let sent = items.lastIndex(where: { TranscriptEntry.promptID(for: $0) == id }) {
      let reply = items[items.index(after: sent)...].reversed().lazy.compactMap { item -> AttributedString? in
        guard case let .assistantMarkdown(_, blocks, _) = item else { return nil }
        return Self.peekText(blocks)
      }.first { !$0.characters.isEmpty }
      if let reply { return BrowserPeek(text: reply) }
    }
    // Working while the message is on its way or its turn runs.
    let waiting = promptStates[id] != nil || queuedInputs.contains { $0.id == id }
    return waiting || isRunning || isAwaitingReply ? BrowserPeek(text: nil) : nil
  }

  /// The browser's Ask is queued, on its way, or its turn runs: the page over
  /// the session shows what it brings, so the session stays current.
  /// Answered, failed or cancelled, it no longer counts.
  var browserAskIsLive: Bool {
    guard browser.isOpen, let id = browser.peekMessageID,
          failedSends[id: id] == nil, !cancelledInputIDs.contains(id) else { return false }
    return promptStates[id] != nil || queuedInputs.contains { $0.id == id } || isRunning
  }

  /// What `BrowserPage`'s reply capsule shows without reading `SessionFeature` directly.
  var browserReplyStatus: BrowserReplyStatus? {
    guard let peek = browserPeek else { return nil }
    if peek.text != nil { return .ready }
    return hasPendingRequests ? .needsInput : .working
  }
}

extension SessionFeature {

  /// Opens a public web link in the app that claims it as a universal link,
  /// falling back to the in-app browser or Safari when none does.
  private func openLink(_ url: URL, in state: inout State) -> Effect<Action> {
    // Pairing links are redeemed by AppFeature directly; never hand a
    // single-use `/auth/connect/<code>` URL to Safari or the in-app browser.
    guard !OpenCodePairingLink.shouldHandleOpenURL(url), !BrowserLinkPolicy.isInstallLink(url) else {
      return dropLinkProbe(&state)
    }
    // Excluded links (private hosts, credentials, signed queries) never
    // reach the system's universal-link lookup.
    guard BrowserLinkPolicy.isPublicWebPage(url) else {
      return .merge(dropLinkProbe(&state), openWithoutApps(url))
    }
    // A later tap supersedes this one.
    let probe = LinkProbe(id: uuid(), url: url, sessionID: state.session?.id)
    state.linkProbe = probe
    let universalLinks = universalLinks
    return .run { send in
      await send(.universalLinkResponse(id: probe.id, openedInApp: universalLinks.open(url)))
    }
    .cancellable(id: CancelID.universalLink, cancelInFlight: true)
  }

  /// A reply's web link as it opens without Open Links in Apps: the in-app
  /// browser when it's on and takes the link, else the system (Safari).
  private func openWithoutApps(_ url: URL) -> Effect<Action> {
    if case let .inAppBrowser(page) = BrowserLinkPolicy.route(url, inAppBrowser: experimentalFeatures(.inAppBrowser)) {
      return .send(.browser(.open(page)))
    }
    let openURL = openURL
    return .run { _ in await openURL(url) }
  }

  /// Session IDs this transcript links, in its replies' Markdown, for
  /// resolving before their rows draw (a fresh REST window).
  func sessionLinksIn(_ items: [OpenCodeTranscriptItem]) -> Effect<Action> {
    var seen = Set<String>()
    let ids = items.flatMap(\.sessionLinkIDs).filter { seen.insert($0).inserted }
    return ids.isEmpty ? .none : .send(.sessionLinksAppeared(ids))
  }

  /// A linked session ID: Home opens it (a subagent pushed over this
  /// screen). The session on screen opens nothing.
  private func openSessionLink(_ id: String, _ state: inout State) -> Effect<Action> {
    let drop = dropLinkProbe(&state)
    guard id != state.session?.id else { return drop }
    return .merge(drop, .send(.delegate(.openSessionLink(id))))
  }

  /// Forgets a link tap still waiting on the system, so its answer opens nothing.
  private func dropLinkProbe(_ state: inout State) -> Effect<Action> {
    guard state.linkProbe != nil else { return .none }
    state.linkProbe = nil
    return .cancel(id: CancelID.universalLink)
  }

  /// Closes the in-app browser at once and forgets its page.
  func closeBrowser(_ state: inout State) -> Effect<Action> {
    guard let id = state.browser.close() else { return .none }
    let pageReader = pageReader
    return .run { _ in await pageReader.discard(id) }
  }

  /// Local items need IDs that survive server refreshes replacing `items`;
  /// count-based IDs would collide after a refresh resets the count.
  func appendInfo(_ state: inout State, _ text: String) {
    state.items.append(.info(id: "info-\(uuid())", text: text))
  }

  /// How long a shell must block the run before the manual move is offered
  /// (the TUI's `BACKGROUND_TOOL_HINT_DELAY`).
  static let backgroundHintDelay: TimeInterval = 3

  /// The browser, links, background work, and family updates.
  func reduceBrowserAndBackgroundWork(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case let .shellOutputTapped(shellID):
      guard let session = state.session, let shell = state.shells.first(where: { $0.id == shellID }) else { return .none }
      state.shellOutput = ShellOutputFeature.State(server: state.server, directory: session.directory, shell: shell)
      return .none

    case .browser(.askSent):
      // Ask about this page: the question goes with the page attached, and
      // its reply shows in the page's capsule.
      guard state.session != nil || state.draftProject != nil,
            let ask = state.browser.takeAsk(messageID: serverID.messageID())
      else { return .none }
      haptics.play(.tap)
      return submit(messageID: ask.messageID, text: ask.text, attachments: [], files: [], delivery: .steer, page: ask.page, isRetry: false, in: &state)

    case let .linkTapped(url):
      if let id = SessionLink.id(from: url) { return openSessionLink(id, &state) }
      return openLink(url, in: &state)

    case let .sessionLinksAppeared(ids):
      var unknown: [String] = []
      for id in ids where state.sessionLinks[id] == nil {
        if let session = state.session?.id == id ? state.session : state.familySessions.first(where: { $0.id == id }) {
          state.sessionLinks[id] = SessionLinkTarget(session)
        } else {
          state.sessionLinks[id] = .resolving
          unknown.append(id)
        }
      }
      return unknown.isEmpty ? .none : .send(.delegate(.resolveSessionLinks(unknown)))


    case let .universalLinkResponse(id, openedInApp):
      // Only the latest tap's own answer, on the session it was tapped in.
      // Leaving the session ends its effects, so a tap whose answer comes
      // after a switch opens nothing, here or in Safari: it belonged to the
      // session the reader left. An app that took it has opened regardless.
      // A screen pushed over this one (a subagent) hides it: nothing opens
      // under the reader, in Safari or in this screen's hidden browser.
      guard let probe = state.linkProbe, probe.id == id, probe.sessionID == state.session?.id,
            !state.isCovered else { return .none }
      state.linkProbe = nil
      return openedInApp ? .none : openWithoutApps(probe.url)

    case .visibleScreenChanged:
      return dropLinkProbe(&state)

    case let .linkMenu(action, url), let .browser(.linkMenu(action, url)):
      switch action {
      case .openInAppBrowser:
        // Navigation: quiet, like a tap on the link.
        let drop = dropLinkProbe(&state)
        guard case let .inAppBrowser(page) = BrowserLinkPolicy.route(url, inAppBrowser: experimentalFeatures(.inAppBrowser)) else {
          return drop
        }
        return .merge(drop, .send(.browser(.open(page))))
      case .openInSafari:
        guard !OpenCodePairingLink.shouldHandleOpenURL(url), !BrowserLinkPolicy.isInstallLink(url) else {
          return dropLinkProbe(&state)
        }
        haptics.play(.selection)
        return .merge(dropLinkProbe(&state), .run { _ in await openURL(url) })
      case .openInApp:
        // Navigation: quiet, like a tap on the link.
        return openLink(url, in: &state)
      case .copy:
        guard let shareURL = OpenCodePairingLink.shareableURL(for: url) else { return .none }
        haptics.play(.tap)
        return .run { _ in await pasteboard.setURL(shareURL) }
      case .share:
        guard OpenCodePairingLink.shareableURL(for: url) != nil else { return .none }
        haptics.play(.selection)
        return .none
      case .openSession:
        guard let id = SessionLink.id(from: url) else { return .none }
        return openSessionLink(id, &state)
      case .copySessionID:
        guard let id = SessionLink.id(from: url) else { return .none }
        haptics.play(.tap)
        let pasteboard = pasteboard
        return .run { _ in await pasteboard.setString(id) }
      }

    case .browser(.open):
      // A page opening is a later navigation than any tap still waiting.
      return dropLinkProbe(&state)

    case .shellOutput, .browser:
      return .none

    case let .backgroundHintElapsed(key):
      guard state.foregroundWork?.key == key else { return .none }
      state.movableWorkKey = key
      return .none

    case .moveToBackgroundTapped:
      guard let session = state.session, state.showsMoveToBackground, let key = state.movableWorkKey else { return .none }
      state.movedWorkKeys.insert(key)
      haptics.play(.tap)
      let server = state.server
      return .run { send in
        do throws(OpenCodeClientError) {
          try await openCodeClient.moveToBackground(server, session.id)
          await send(.moveToBackgroundFinished(sessionID: session.id, key: key, nil))
        } catch {
          await send(.moveToBackgroundFinished(sessionID: session.id, key: key, error))
        }
      }
      .cancellable(id: CancelID.moveToBackground, cancelInFlight: true)

    case let .autoBackgroundClaimLapsed(messageID, requestEpoch):
      // Never a retry's fresh claim.
      // A delivery can settle the send (clearing its state) before the
      // outbox reports the claim unused; that claim still lapses.
      guard state.promptStates[messageID].map({ $0.requestEpoch == requestEpoch }) ?? true else { return .none }
      releaseAutoBackgroundClaim(messageID, in: &state)
      return .none

    case let .moveToBackgroundFinished(sessionID, key, error, isAutomatic):
      guard state.session?.id == sessionID else { return .none }
      state.autoBackgroundClaims = state.autoBackgroundClaims.filter { $0.value != key }
      if let error {
        state.movedWorkKeys.remove(key)
        guard !isAutomatic else { return .none }
        haptics.play(.error)
        appendInfo(&state, "Couldn’t move to background: \(error.message)")
        return .none
      }
      // Moved even if its send let the claim go meanwhile.
      state.movedWorkKeys.insert(key)
      // The moved shell (or script) now outlives its tool call; list it for the capsule.
      return .merge(refreshShells(&state), refreshJobs(&state))

    case let .familyResponse(.success(family)):
      let queued = state.familyRead.finish()
      // A previous session's response, still in flight when a live call
      // or recording carried this screen to another session.
      if let rootID = state.familyRootID, !family.sessions.contains(where: { $0.id == rootID }) {
        return queued ? refreshFamily(&state) : .none
      }
      // A read queued behind this one may find more: only the last answer
      // makes the family fresh, so leaving and coming back still reads it.
      let applied = applyFamily(&state, family, isLatest: !queued)
      // After applying: a new read forgets the run changes this one keeps.
      return queued ? .merge(applied, refreshFamily(&state)) : applied

    case let .familyResponse(.failure(error)):
      AppLog.network.notice("Family read failed: \(error.logSummary)")
      let queued = state.familyRead.finish() ? refreshFamily(&state) : .none
      guard state.requestsConnectionIsAvailable, state.pendingWorkPollSeconds == nil else { return queued }
      return .merge(queued, pollPendingWork(&state))

    case let .sessionSnapshotUpdated(session):
      guard let selected = state.session, selected.id == session.id else { return .none }
      state.updateObservedSession(session)
      // Home's list snapshot is metadata only. The event/reconnect/resume
      // that caused it already routes through the single content owner.
      return state.streamIsHealthy ? .none : .send(.refreshRequested(.snapshot))

    case let .familyRunStateChanged(sessionID, isRunning):
      state.familyRunChanges[sessionID] = isRunning
      if isRunning { state.activeFamilySessionIDs.insert(sessionID) }
      else { state.activeFamilySessionIDs.remove(sessionID) }
      guard state.session?.id == sessionID else { return .none }
      return .send(.externalRunStateChanged(isRunning: isRunning))

    case let .familySessionRenamed(sessionID, title):
      state.renameVoiceTarget(sessionID: sessionID, title: title)
      guard let index = state.familySessions.firstIndex(where: { $0.id == sessionID }) else { return .none }
      state.familySessions[index].title = title
      if state.session?.id == sessionID { state.session?.title = title }
      return .none

    case let .familySessionDeleted(sessionID):
      state.familySessions.removeAll { $0.id == sessionID }
      state.activeFamilySessionIDs.remove(sessionID)
      state.familyTranscriptCache[sessionID] = nil
      // Its requests went with it. Left here, reconciliation would keep
      // them for an owner it never rediscovers, docked forever.
      state.pruneRequests { $0.sessionID == sessionID }
      if state.session?.id == sessionID,
         let rootID = state.familyRootID,
         state.familySessions.contains(where: { $0.id == rootID }) {
        return .send(.familyPicked(rootID))
      }
      return pollPendingWork(&state)

    default:
      passes = true
      return .none
    }
  }

  /// Initial cached work does not trigger onChange; activation arms its hint
  /// too, using the server's start time rather than restarting three seconds.
  func scheduleBackgroundHint(_ state: inout State) -> Effect<Action> {
    guard state.offersManualMoveToBackground, let work = state.foregroundWork else {
      state.movableWorkKey = nil
      return .cancel(id: CancelID.backgroundHint)
    }
    guard state.movableWorkKey != work.key else { return .none }
    state.movableWorkKey = nil
    let elapsed = work.startedAt.map { date.now.timeIntervalSince($0) } ?? 0
    let delay = min(Self.backgroundHintDelay, max(0, Self.backgroundHintDelay - elapsed))
    return .run { send in
      try await clock.sleep(for: .milliseconds(Int(delay * 1_000)))
      await send(.backgroundHintElapsed(work.key))
    }
    .cancellable(id: CancelID.backgroundHint, cancelInFlight: true)
  }

  /// Re-reads the open session's subagent family and running shells on resume
  /// and (when visible with active or background work) watchdog reconciliation,
  /// bounded to the open session, so subagents, shells, or external active runs
  /// that finished while away or without a live event clear promptly without
  /// polling idle locations.
  func refreshBackgroundWork(_ state: inout State, for reason: RefreshReason) -> Effect<Action> {
    switch reason {
    case .resume:
      return .merge(refreshFamily(&state), refreshShells(&state), refreshJobs(&state))
    case .watchdog where state.isVisible
           && (state.hasBackgroundWork || state.isExternallyActive || !state.activeFamilySessionIDs.isEmpty || !state.shells.isEmpty):
      return .merge(refreshFamily(&state), refreshShells(&state))
    default:
      return .none
    }
  }

  /// A family read's answer for this screen's family. `isLatest`: no read is
  /// queued behind it, so the family counts as fresh from now.
  private func applyFamily(_ state: inout State, _ family: OpenCodeSessionFamily, isLatest: Bool) -> Effect<Action> {
    if isLatest { state.familyReadAt = date.now }
    let selectedWasActive = state.isExternallyActive
    let previousFamilyIDs = state.familySessions.map(\.id)
    // Discovery requests can overlap invalidations. A narrower response
    // must not temporarily forget an already-discovered child: that would
    // disable its task card and reject the child request response already
    // being submitted. Explicit deletion events retire family members.
    state.familySessions = family.sessions + state.familySessions.filter { previous in
      !family.sessions.contains(where: { $0.id == previous.id })
    }
    if let current = state.session,
       let index = state.familySessions.firstIndex(where: { $0.id == current.id }),
       state.familySessions[index].updatedAt <= current.updatedAt {
      state.familySessions[index].revertMessageID = current.revertMessageID
    }
    let familyIDsChanged = state.familySessions.map(\.id) != previousFamilyIDs
    var active = family.activeSessionIDs
    for (sessionID, isRunning) in state.familyRunChanges {
      if isRunning { active.insert(sessionID) } else { active.remove(sessionID) }
    }
    state.activeFamilySessionIDs = active
    guard let selected = state.session else { return .none }
    if !family.sessions.contains(where: { $0.id == selected.id }),
       let rootID = state.familyRootID,
       family.sessions.contains(where: { $0.id == rootID }) {
      return .send(.familyPicked(rootID))
    }
    let selectedIsActive = active.contains(selected.id)
    let shouldPoll = state.requestsConnectionIsAvailable
      && (state.pendingWorkPollSeconds == nil || familyIDsChanged)
    let poll = shouldPoll ? pollPendingWork(&state) : .none
    return selectedIsActive == selectedWasActive
      ? poll
      : .merge(poll, .send(.externalRunStateChanged(isRunning: selectedIsActive)))
  }

  /// Reads the family again. `coalescing`: while a read is in flight, one
  /// more follows it instead of this replacing it.
  func refreshFamily(_ state: inout State, coalescing: Bool = false) -> Effect<Action> {
    guard let rootID = state.familyRootID,
          let root = state.familySessions.first(where: { $0.id == rootID }) else { return .none }
    if coalescing {
      guard state.familyRead.request() else { return .none }
    } else {
      state.familyRead.restart()
    }
    // The new read's active status postdates every change seen so far.
    state.familyRunChanges = [:]
    let server = state.server
    return .run { send in
      do throws(OpenCodeClientError) {
        await send(.familyResponse(.success(try await openCodeClient.sessionFamily(server, root))))
      } catch {
        await send(.familyResponse(.failure(error)))
      }
    }
    .cancellable(id: CancelID.familyRefresh, cancelInFlight: true)
  }

  func refreshShells(_ state: inout State) -> Effect<Action> {
    guard let session = state.session else { return .none }
    if !state.shells.isEmpty {
      state.restoredShellIDs = Set(state.shells.map(\.id))
    }
    let server = state.server
    return .run { send in
      do throws(OpenCodeClientError) {
        let shells = try await openCodeClient.runningShells(server, session.directory)
        await send(.shellsResponse(sessionID: session.id, .success(shells)))
      } catch {
        await send(.shellsResponse(sessionID: session.id, .failure(error)))
      }
    }
    .cancellable(id: CancelID.shells, cancelInFlight: true)
  }

  /// Lists the running jobs in the open session's tree: on open, a new
  /// stream, a return to the foreground and a move to the background, never
  /// on a timer. `jobUpdated` keeps them between reads.
  func refreshJobs(_ state: inout State) -> Effect<Action> {
    guard let session = state.session else { return .none }
    // The new read postdates every update seen so far.
    if !state.jobChangesDuringRefresh.isEmpty { state.jobChangesDuringRefresh = [:] }
    let server = state.server
    return .run { send in
      do throws(OpenCodeClientError) {
        let jobs = try await openCodeClient.runningJobs(server, session.id)
        await send(.jobsResponse(sessionID: session.id, .success(jobs)))
      } catch {
        await send(.jobsResponse(sessionID: session.id, .failure(error)))
      }
    }
    .cancellable(id: CancelID.jobs, cancelInFlight: true)
  }
}

extension SessionFeature.State {
  /// Home's answers for linked session IDs this screen asked about; others are ignored.
  mutating func applySessionLinks(_ targets: [String: SessionLinkTarget]) {
    for (id, target) in targets where sessionLinks[id] != nil && sessionLinks[id] != target {
      sessionLinks[id] = target
    }
  }

  /// Drops IDs still waiting on a lookup that failed, so the next look asks again.
  mutating func forgetSessionLinks(_ ids: [String]) {
    for id in ids where sessionLinks[id] == .resolving {
      sessionLinks[id] = nil
    }
  }
}

/// One background read at a time: asking while one is in flight queues a
/// single read after it, instead of cancelling it and starting over (ten
/// subagents starting at once used to restart the family walk ten times).
/// Effect bookkeeping, not anything a screen shows, so it's never compared:
/// tests assert the reads themselves.
nonisolated struct CoalescedRead: Equatable, Sendable {
  private(set) var isInFlight = false
  private(set) var isQueued = false

  /// Whether to start a read now. If one is in flight, one more is queued
  /// to follow it instead.
  mutating func request() -> Bool {
    guard isInFlight else {
      isInFlight = true
      return true
    }
    isQueued = true
    return false
  }

  /// A read starts now, replacing any in flight.
  mutating func restart() {
    isInFlight = true
    isQueued = false
  }

  /// The read in flight answered: whether one was queued to start now.
  mutating func finish() -> Bool {
    defer { cancel() }
    return isQueued
  }

  /// The read in flight was cancelled, and anything queued with it.
  mutating func cancel() {
    isInFlight = false
    isQueued = false
  }

  static func == (lhs: Self, rhs: Self) -> Bool { true }
}
