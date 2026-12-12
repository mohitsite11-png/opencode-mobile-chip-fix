import ComposableArchitecture
import Foundation
extension SessionFeature.State {
  /// A read receipt: the session, and the idle watermark a read showed.
  nonisolated struct ViewReceipt: Equatable, Sendable {
    var sessionID: String
    var idle: Int64
  }
}

extension SessionFeature {
  nonisolated enum RefreshReason: Equatable, Sendable {
    case open, resume, reconnect, runState, invalidation, settlement(messageID: String), watchdog, snapshot

    var label: String {
      switch self {
      case .open: "open"
      case .resume: "resume"
      case .reconnect: "reconnect"
      case .runState: "runState"
      case .invalidation: "invalidation"
      case .settlement: "settlement"
      case .watchdog: "watchdog"
      case .snapshot: "snapshot"
      }
    }

    var messageID: String? {
      guard case let .settlement(messageID) = self else { return nil }
      return messageID
    }

    var requiresFollowup: Bool {
      switch self {
      case .invalidation, .settlement, .runState: true
      default: false
      }
    }
  }


  /// Reconciliation is only a watchdog when projection is healthy. Without a
  /// proven content event, active sessions retain the short fallback cadence.
  struct WatchdogSchedule: Equatable, Sendable {
    var sessionID: String
    var interval: Duration
    var deadline: AnyClock<Duration>.Instant
  }

  func watchdog(_ state: inout State) -> Effect<Action> {
    // Individual watchdog tests opt in through `sessionTimers` and inject a
    // TestClock. Other reducer tests do not inherit a perpetual timer.
    guard sessionTimers.watchdog, let watchdogClock else { return .none }
    // No session (a draft), a server that isn't answering, an app in the
    // background or a covered screen: no reconciliation timer. A reconnect,
    // the return or the uncover re-arms it.
    guard let session = state.session, state.pollsServer else {
      // Covered, what arrives still moves the deadline the watchdog would
      // have had, so the uncover reads only once it's truly due.
      if state.isPollingPaused, state.pausedWatchdogDeadline != nil, let session = state.session {
        state.pausedWatchdogDeadline = watchdogClock.now.advanced(by: watchdogInterval(state, session: session))
      }
      return stopWatchdog(&state)
    }
    let interval = watchdogInterval(state, session: session)
    let schedule = WatchdogSchedule(
      sessionID: session.id, interval: interval,
      deadline: watchdogClock.now.advanced(by: interval)
    )
    let previous = state.watchdogSchedule
    state.watchdogSchedule = schedule
    // Batches move the inactivity deadline without cancelling the sleeper.
    // Only a session/cadence transition replaces the outstanding effect.
    guard previous?.sessionID != schedule.sessionID || previous?.interval != interval else { return .none }
    state.watchdogGeneration &+= 1
    return sleepWatchdog(schedule, generation: state.watchdogGeneration)
  }

  private func watchdogInterval(_ state: State, session: OpenCodeSession) -> Duration {
    let seconds = state.watchdogSeconds
    // Stable per-session jitter avoids synchronized clients while remaining
    // deterministic within one process and friendly to TestClock.
    let jitter = abs(session.id.hashValue % max(1, seconds / 5 + 1))
    return .seconds(seconds + jitter)
  }

  func watchdogElapsed(_ state: inout State, generation: Int) -> Effect<Action> {
    guard let watchdogClock, generation == state.watchdogGeneration, var schedule = state.watchdogSchedule,
          schedule.sessionID == state.session?.id else { return .none }
    let due = watchdogClock.now >= schedule.deadline
    if due {
      schedule.deadline = watchdogClock.now.advanced(by: schedule.interval)
      state.watchdogSchedule = schedule
    }
    // If content arrived during the sleep, wait just its remaining quiet
    // time. This keeps the exact trailing inactivity deadline, not a rounded
    // polling tick, while effect starts are bounded by timer wakes.
    return .merge(
      due ? .send(.refreshRequested(.watchdog)) : .none,
      sleepWatchdog(schedule, generation: generation)
    )
  }

  private func stopWatchdog(_ state: inout State) -> Effect<Action> {
    if state.watchdogSchedule != nil {
      state.watchdogSchedule = nil
      state.watchdogGeneration &+= 1
    }
    return .cancel(id: CancelID.watchdog)
  }

  /// Stops every timed read of the server: the pending-work polls and the
  /// watchdog. Requests that answer the person (replies, sends) carry on.
  func quietServerPolling(_ state: inout State) -> Effect<Action> {
    state.pendingWorkPollSeconds = nil
    return .merge(
      [CancelID.requests, .inbox, .inboxFetch, .requestsRetry, .requestsChanged].map { Effect.cancel(id: $0) } + [stopWatchdog(&state)]
    )
  }

  /// Back in front (or uncovered) with the server reachable: polls and the
  /// watchdog start again at once, and a request read that was owed its
  /// retry gets it.
  func resumeServerPolling(_ state: inout State) -> Effect<Action> {
    guard state.pollsServer, state.session != nil else { return .none }
    let watchdog = watchdog(&state)
    guard state.hasRenderedFirstContentFrame else { return watchdog }
    let owesRetry = state.requestFailureAwaitingReconnect && state.requestLoadAttempt == nil
    return .merge(watchdog, owesRetry ? startPendingWork(&state, attempt: .reconnect) : pollPendingWork(&state))
  }

  private func sleepWatchdog(_ schedule: WatchdogSchedule, generation: Int) -> Effect<Action> {
    guard let clock = watchdogClock else { return .none }
    return .run { send in
      try await clock.sleep(until: schedule.deadline)
      await send(.watchdogElapsed(generation: generation))
    }
    .cancellable(id: CancelID.watchdog, cancelInFlight: true)
  }

  /// Permission/question prompts and queued input are both ephemeral server
  /// state that a dropped event stream would desync, so one timer re-reads
  /// both while the session is open. (Re)starting it reads at once and
  /// adopts the cadence the session warrants (`pendingWorkPollCadence`).
  /// Nothing reads while the server isn't answering; in the background (a
  /// reconnect during a call) or under a cover it reads once, and the return
  /// or the uncover starts the timer. Each loop waits for its own read
  /// before the next tick, so a slow server isn't asked again over it.
  func pollPendingWork(_ state: inout State) -> Effect<Action> {
    guard let session = state.session, state.requestsConnectionIsAvailable else {
      state.pendingWorkPollSeconds = nil
      return .none
    }
    let seconds = state.pendingWorkPollCadence
    let repeats = state.pollsServer
    state.pendingWorkPollSeconds = repeats ? seconds : nil
    let server = state.server
    let family = state.familySessions.map(\.id)
    // Tests that drive the watchdog's TestClock drive these sleeps too.
    let clock = watchdogClock ?? AnyClock(ContinuousClock())
    let requests = Effect<Action>.run { send in
      while !Task.isCancelled {
        await readPendingRequests(server: server, session: session, family: family, send: send)
        guard repeats else { return }
        try await clock.sleep(for: .seconds(seconds))
      }
    }
    .cancellable(id: CancelID.requests, cancelInFlight: true)
    let inbox = Effect<Action>.run { send in
      while !Task.isCancelled {
        await readQueuedInputs(server: server, sessionID: session.id, send: send)
        guard repeats else { return }
        try await clock.sleep(for: .seconds(seconds))
      }
    }
    .cancellable(id: CancelID.inbox, cancelInFlight: true)
    return .merge(requests, inbox)
  }

  func fetchQueuedInputs(server: OpenCodeServer, sessionID: String) -> Effect<Action> {
    .run { send in await readQueuedInputs(server: server, sessionID: sessionID, send: send) }
      .cancellable(id: CancelID.inboxFetch, cancelInFlight: true)
  }

  private func readQueuedInputs(server: OpenCodeServer, sessionID: String, send: Send<Action>) async {
    if let inputs = try? await openCodeClient.pendingInputs(server, sessionID) {
      guard !Task.isCancelled else { return }
      await send(.pendingInputsResponse(sessionID: sessionID, inputs))
    }
  }

  func startPendingWork(_ state: inout State, attempt: State.RequestLoadAttempt) -> Effect<Action> {
    guard state.session != nil else { return .none }
    state.requestLoadAttempt = attempt
    state.requestLoadError = nil
    state.requestArrivalsAreLive = false
    return pollPendingWork(&state)
  }

  /// A running poll keeps the cadence it started with; restart it when the
  /// session warrants another (the stream's health, a run starting or
  /// settling). `timedReadCadence`'s watch calls this.
  func retunePendingWork(_ state: inout State) -> Effect<Action> {
    guard let running = state.pendingWorkPollSeconds, running != state.pendingWorkPollCadence else { return .none }
    return pollPendingWork(&state)
  }

  /// The stream connected (again): what it may have missed while it was down
  /// is read now, as `requestsConnectionChanged(true)` does after an outage.
  /// A poll on the settled cadence restarts, which reads at once; any other
  /// retunes as the stream's health warrants.
  func pendingWorkAfterStreamConnected(_ state: inout State) -> Effect<Action> {
    state.pendingWorkPollSeconds == State.settledPendingWorkSeconds ? pollPendingWork(&state) : retunePendingWork(&state)
  }

  func refreshRequests(_ state: State) -> Effect<Action> {
    guard let session = state.session else { return .none }
    let server = state.server
    let family = state.familySessions.map(\.id)
    return .run { send in await readPendingRequests(server: server, session: session, family: family, send: send) }
      .cancellable(id: CancelID.requestsChanged, cancelInFlight: true)
  }

  /// Reads the requests pending anywhere in the selected session's family.
  private func readPendingRequests(
    server: OpenCodeServer,
    session: OpenCodeSession,
    family: [String],
    send: Send<Action>
  ) async {
    do throws(OpenCodeClientError) {
      let requests = try await openCodeClient.familyPendingRequests(server, family, session.directory)
      await send(.pendingRequestsResponse(sessionID: session.id, .success(requests)))
    } catch {
      await send(.pendingRequestsResponse(sessionID: session.id, .failure(error)))
    }
  }

  /// Sends the read receipt for an idle watermark the visible screen has just
  /// shown from an accepted authoritative read. Hidden by a glance at Control
  /// Center, it waits for the return (`glanceReceipt`).
  func acknowledgeViewed(_ observed: OpenCodeSession, in state: inout State) -> Effect<Action> {
    guard state.readsOnView,
          let idle = observed.idleMilliseconds,
          idle > (observed.viewedMilliseconds ?? -1) else { return .none }
    let receipt = State.ViewReceipt(sessionID: observed.id, idle: idle)
    if state.isHiddenForGlance {
      if idle > (state.glanceReceipt?.idle ?? -1) { state.glanceReceipt = receipt }
      return .none
    }
    return sendViewReceipt(receipt, in: state)
  }

  /// Back from a glance: the receipt a read accepted meanwhile was owed.
  /// Only what that read showed is marked, never Home's newer metadata.
  func sendGlanceReceipt(_ state: inout State) -> Effect<Action> {
    guard let receipt = state.glanceReceipt else { return .none }
    state.glanceReceipt = nil
    guard receipt.sessionID == state.session?.id else { return .none }
    return sendViewReceipt(receipt, in: state)
  }

  private func sendViewReceipt(_ receipt: State.ViewReceipt, in state: State) -> Effect<Action> {
    let (sessionID, idle) = (receipt.sessionID, receipt.idle)
    guard state.isVisible, idle > (state.viewedIdle[sessionID] ?? -1) else { return .none }
    let server = state.server
    return .run { send in
      do {
        try await openCodeClient.viewSession(server, sessionID, idle)
        await send(.viewAcknowledged(sessionID: sessionID, idle: idle))
      } catch {
        AppLog.network.notice("Couldn’t mark session viewed: \(OpenCodeClient.logDescription(error))")
      }
    }
    .cancellable(id: CancelID.viewReceipt, cancelInFlight: true)
  }

  func authoritativeRefresh(
    server: OpenCodeServer,
    session: OpenCodeSession,
    requestID: Int,
    reason: RefreshReason,
    messageIsInWindow: Bool,
    readsContext: Bool
  ) -> Effect<Action> {
    let client = openCodeClient
    @Sendable func readContext() async -> OpenCodeContextReading {
      (try? await client.contextUsage(server, session.id)) ?? .inconclusive
    }
    @Sendable func readSession() async -> OpenCodeSession? {
      try? await client.getSession(server, session.id)
    }
    return .run { send in
      do throws(OpenCodeClientError) {
        let observed: OpenCodeSession
        var observedIsRead = false
        let items: [OpenCodeTranscriptItem]
        let scope: AuthoritativeRefresh.Scope
        let context: OpenCodeContextReading
        var pageCursor: AuthoritativeRefresh.PageCursor?
        if let messageID = reason.messageID, messageIsInWindow {
          // A short trailing coalescing window absorbs text/tool/step endings
          // for the same durable assistant message into one authoritative GET.
          do { try await clock.sleep(for: .milliseconds(200)) }
          catch { return }
          observed = session
          // A settled message changes the context only when its step ended.
          async let reading = readsContext ? readContext() : .inconclusive
          items = try await openCodeClient.message(server, session.id, messageID)
          context = await reading
          scope = .message(messageID)
        } else {
          async let sessionRead = readSession()
          let loaded = try await openCodeClient.transcriptWithContextUsageAndCursor(server, session.id, Self.initialFetchLimit)
          let read = await sessionRead
          observed = read ?? session
          observedIsRead = read != nil
          items = loaded.items
          context = loaded.context
          pageCursor = loaded.pageCursor
          scope = .page
        }
        guard !Task.isCancelled else { return }
        await send(.refreshResponse(
          sessionID: session.id,
          requestID: requestID,
          .success(.init(
            observed: observed,
            items: items,
            scope: scope,
            context: context,
            observedIsRead: observedIsRead,
            pageCursor: pageCursor
          ))
        ))
      } catch {
        guard !Task.isCancelled else { return }
        await send(.refreshResponse(sessionID: session.id, requestID: requestID, .failure(error)))
      }
    }
    .cancellable(id: CancelID.freshness)
  }

  func applyAuthoritative(
    _ items: [OpenCodeTranscriptItem],
    pageCursor: AuthoritativeRefresh.PageCursor? = nil,
    to state: inout State,
    preserveProjection: Bool
  ) {
    state.initialTranscriptIsFresh = true
    acceptWindow(items, pageCursor: pageCursor, into: &state, preserveProjection: preserveProjection)
    // Events received before this request began may describe an unfinished
    // value absent from the REST projection. Reapply by semantic part ID.
    for (id, text) in state.liveText { upsertLiveText(id: id, text: text, streaming: true, in: &state) }
  }

  /// Adopts a newest-messages window and settles the prompts it echoes.
  func acceptWindow(
    _ items: [OpenCodeTranscriptItem],
    pageCursor: AuthoritativeRefresh.PageCursor? = nil,
    into state: inout State,
    preserveProjection: Bool? = nil
  ) {
    // A newest window can pass a pending prompt using assistant messages
    // alone. Keep that prompt in paged history rather than appending its
    // targeted echo below the newer replies. Compare messages, not parts:
    // replacing a projected part or removing a notice is not a window jump.
    let windowItemIDs = Set(items.map(\.id))
    let windowIDs = Self.windowMessageIDs(in: items)
    for (id, position) in state.pendingPromptPositions {
      state.pendingPromptPositions[id]?.isBeforeWindow = !windowIDs.isEmpty && !position.precedingMessageIDs.isEmpty
        && windowIDs.isDisjoint(with: position.precedingMessageIDs.union(position.precedingPromptIDs))
    }
    let nonDurableIDs = state.projectedMessageIDs.union(state.echoedPromptIDs).union(state.optimisticPromptIDs).union(state.failedSends.ids)
    let pendingNoticeIDs = state.pendingNoticeIDs
    func isDurable(_ item: OpenCodeTranscriptItem) -> Bool {
      !item.isInProgressText && !item.id.hasPrefix("info-") && !pendingNoticeIDs.contains(item.id)
        && (nonDurableIDs.isEmpty || !nonDurableIDs.contains(Self.messageID(for: item)))
    }
    // From the top until a durable row outside the window: in a long
    // session that's the first row, not every row.
    var hasDurableRows = false
    var allDurableRowsInWindow = true
    var scanned = 0
    for item in state.items {
      scanned += 1
      guard isDurable(item) else { continue }
      hasDurableRows = true
      if !windowItemIDs.contains(item.id) {
        allDurableRowsInWindow = false
        break
      }
    }
    // The window's first row is near the end: looked for from there.
    let firstFetchedIsDurable = items.first.map { first in
      state.items.reversed().contains { scanned += 1; return $0.id == first.id && isDurable($0) }
    } ?? false
    TranscriptScan.record(scanned)
    let preserveProjection = preserveProjection ?? (state.isRunning || state.refresh?.followup == .runState)
    if !preserveProjection { state.resetLiveProjection() }
    LabMarks.mark("session_data", sessionID: state.session?.id)
    state.initialTranscriptRequestIsExternal = false
    state.isLoading = false
    state.loadError = nil
    if hasDurableRows, !items.isEmpty, !firstFetchedIsDurable {
      // Reaching the oldest message once doesn't mean future refreshes can't
      // skip an interval. Reopen the cursor chain so browsing fills that gap.
      if !allDurableRowsInWindow || state.earlierHistory != .unknownEdge {
        state.earlierHistoryGeneration += 1
      }
      state.earlierHistory = .unknownEdge
      state.earlierHistoryInsertionID = nil
      state.earlierHistoryError = nil
    }
    let previousFirstID = state.firstVisibleItemID
    let merged = Self.mergeTranscript(
      fetched: items, into: state.items,
      preserveInProgressText: preserveProjection,
      optimisticPromptIDs: state.optimisticPromptIDs,
      projectedMessageIDs: preserveProjection ? state.projectedMessageIDs : [],
      echoedPromptIDs: state.echoedPromptIDs,
      pendingNoticeIDs: state.pendingNoticeIDs
    )
    if !state.isLoadingEarlier, let pageCursor,
       allDurableRowsInWindow,
       merged.first?.id == items.first?.id {
      if let next = pageCursor.next {
        state.earlierHistory = .paging(cursor: next)
        state.earlierHistoryInsertionID = items.first?.id
      } else {
        state.earlierHistory = .exhausted
        state.earlierHistoryInsertionID = nil
      }
    }
    reconcilePromptEchoes(in: items, state: &state)
    if merged != state.items {
      state.items = merged
      state.syncShellToolStatuses()
    }
    state.retainRenderedWindowStart(previousFirstID: previousFirstID)
    state.pinBrowsingWindowIfNeeded()
    settleFailedSends(Self.promptIDs(in: items), in: &state)
    if let revision = PerfTimeline.snapshotApplied(state.session?.id) { state.perfSnapshotRevision = revision }
  }

  /// A send reported as failed reached the server after all: its failed
  /// state goes, here and in `UndeliveredPrompts` (even if this screen never
  /// showed it). A transcript echo has already replaced the bubble's rows;
  /// one still in the inbox keeps its bubble until its echo.
  func settleFailedSends(_ messageIDs: Set<String>, in state: inout State) {
    guard !messageIDs.isEmpty else { return }
    undeliveredPrompts.resolve(messageIDs: messageIDs)
    for id in messageIDs where state.failedSends[id: id] != nil {
      state.failedSends.remove(id: id)
    }
    // A failed send the server had after all no longer holds back the rest.
    promptOutbox.settle(messageIDs)
  }

  func applyAuthoritativeMessage(
    _ fetched: [OpenCodeTranscriptItem],
    messageID: String,
    to state: inout State,
    preserveProjection: Bool? = nil
  ) {
    LabMarks.mark("session_data", sessionID: state.session?.id)
    let rows = MessageRows(messageID)
    let indexes = state.items.indices.filter { rows.contains(state.items[$0]) }
    guard let insertion = indexes.first else { return }
    // A durable boundary belongs to a part, not the whole message. A sibling
    // tool can have started before this read (so it is not in racedEvents)
    // and still have no REST payload. Use the same protection as page reads.
    let preserveProjection = preserveProjection ?? (state.isRunning || state.refresh?.followup == .runState)
    let replacement: [OpenCodeTranscriptItem]
    if preserveProjection && state.projectedMessageIDs.contains(messageID) {
      replacement = Self.mergeTranscript(
        fetched: fetched, into: indexes.map { state.items[$0] }, projectedMessageIDs: [messageID]
      )
    } else if preserveProjection {
      replacement = Self.preservingInProgressText(fetched, from: indexes.map { state.items[$0] })
    } else {
      replacement = fetched
    }
    if !preserveProjection { state.resetLiveProjection() }
    // A notice shown between this message's parts (a shell finishing after a
    // read, with the next paragraph streamed below it) stays after the part
    // it followed, inside that Used N group. Moved below the whole message it
    // would be an Updates row of its own until a page read placed it.
    var notices: [(after: String, item: OpenCodeTranscriptItem)] = []
    var part = state.items[insertion].id
    for item in state.items[insertion...(indexes.last ?? insertion)] {
      if rows.contains(item) { part = item.id }
      else if case .notice = item { notices.append((part, item)) }
    }
    let noticeIDs = Set(notices.map(\.item.id))
    let replacementIDs = Set(replacement.map(\.id))
    let placed = replacement.flatMap { item in [item] + notices.filter { $0.after == item.id }.map(\.item) }
      + notices.filter { !replacementIDs.contains($0.after) }.map(\.item)
    let previousFirstID = state.firstVisibleItemID
    let range = insertion...indexes.last!
    // Check before entering the observable array's mutation accessor. Equal
    // remove/insert still copies storage and invalidates transcript observers.
    // Comparing the whole span also detects interleaved non-message rows,
    // whose existing remove/insert semantics must be preserved.
    if !state.items[range].elementsEqual(placed) {
      state.items.removeAll { rows.contains($0) || noticeIDs.contains($0.id) }
      state.items.insert(contentsOf: placed, at: min(insertion, state.items.endIndex))
      state.syncShellToolStatuses()
    }
    reconcilePromptEchoes(in: fetched, state: &state)
    for (id, text) in state.liveText where id.hasPrefix("\(messageID)-") {
      upsertLiveText(id: id, text: text, streaming: true, in: &state)
    }
    state.retainRenderedWindowStart(previousFirstID: previousFirstID)
    state.pinBrowsingWindowIfNeeded()
  }
}
