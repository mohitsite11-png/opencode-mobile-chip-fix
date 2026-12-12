import ComposableArchitecture
import Foundation

/// Counts the transcript rows a reconciliation walks while a test holds it,
/// so the test can prove a refresh works on the rows it touched, not on
/// every row of a long session.
nonisolated enum TranscriptScan {
#if DEBUG
  @TaskLocal static var tally: NewMessagesMark.Tally?
  static func record(_ rows: Int) { tally?.add(rows) }
#else
  static func record(_ rows: Int) {}
#endif
}

extension SessionFeature {

  /// Splices a freshly fetched window of newest messages into what we show.
  ///
  /// Every fetch returns the *newest N messages*, so a poll's window is often
  /// shorter than a transcript already expanded by the full-history fetch —
  /// and its item count can even shrink as the window slides over tool-heavy
  /// messages. Comparing counts therefore froze the transcript and new
  /// messages stopped appearing, so instead: keep everything older than the
  /// window, adopt the window, and carry client-only rows forward.
  nonisolated static func mergeTranscript(
    fetched: [OpenCodeTranscriptItem],
    into existing: [OpenCodeTranscriptItem],
    preserveInProgressText: Bool = false,
    optimisticPromptIDs: Set<String> = [],
    projectedMessageIDs: Set<String> = [],
    echoedPromptIDs: Set<String> = [],
    pendingNoticeIDs: Set<String> = []
  ) -> [OpenCodeTranscriptItem] {
    guard !fetched.isEmpty else { return existing }
    let windowIDs = Set(fetched.map(\.id))
    // The usual watchdog/reconnect response is the same trailing window.
    // Prove only that window's content; the older prefix needs ID checks, not
    // classification, copying, or deep equality. Rewritten history and local
    // rows that must move to the tail still take the general merge below.
    if existing.count >= fetched.count,
       existing.suffix(fetched.count).elementsEqual(fetched),
       existing.dropLast(fetched.count).allSatisfy({ item in
         !windowIDs.contains(item.id) && !item.id.hasPrefix("info-")
           && (optimisticPromptIDs.isEmpty || TranscriptEntry.promptID(for: item).map(optimisticPromptIDs.contains) != true)
       }) {
      return existing
    }
    // REST has no unfinished text/tool payload until its durable boundary.
    // A page fetched while an SSE projection is live must not erase a row
    // merely because that message's part is still absent from the snapshot.
    let windowStart = existing.firstIndex { $0.id == fetched[0].id }
    var older: [OpenCodeTranscriptItem] = []
    var trailing: [OpenCodeTranscriptItem] = []
    var retainedIDs: Set<String> = []
    var hasServerRows = false
    let protectedMessages = projectedMessageIDs.union(echoedPromptIDs)
    // Classify once. Only the overlapping suffix can contain unpersisted
    // parts; don't build two full-history arrays and then filter them again.
    for (index, item) in existing.enumerated() {
      if windowIDs.contains(item.id) {
        hasServerRows = true
      } else if index >= (windowStart ?? 0),
                (preserveInProgressText && item.isInProgressText) || pendingNoticeIDs.contains(item.id)
                  || (!protectedMessages.isEmpty && protectedMessages.contains(Self.messageID(for: item))) {
        retainedIDs.insert(item.id)
      } else if item.id.hasPrefix("info-")
                  || (!optimisticPromptIDs.isEmpty && TranscriptEntry.promptID(for: item).map(optimisticPromptIDs.contains) == true) {
        trailing.append(item)
      } else {
        hasServerRows = true
        if windowStart == nil || index < windowStart! { older.append(item) }
      }
    }

    let merged = older + fetched
    guard !retainedIDs.isEmpty else { return merged + trailing }
    // Rows held for the stream all sit at or after the window's first row,
    // and so do the rows they're placed against: link only that span (the
    // window, a screen or two), never every row of a long session. With no
    // overlap at all, that span is everything.
    let existingStart = windowStart ?? existing.startIndex
    let mergedStart = windowStart == nil ? merged.startIndex : older.count
    let span = existing[existingStart...]
    var linked = 0
    // Past the window's first row, only the window survives.
    let survivingIDs = windowStart == nil ? Set(merged.map(\.id)) : windowIDs
    // Keep an unpersisted part before the next surviving row, rather than
    // moving it behind later steering messages on every page refresh.
    var nextSurvivor: [String: String] = [:]
    var successor: String?
    for item in span.reversed() {
      linked += 1
      if retainedIDs.contains(item.id) {
        nextSurvivor[item.id] = successor
      } else if survivingIDs.contains(item.id) {
        successor = item.id
      }
    }
    // A new steering echo may have no old successor. Anchor after the part's
    // own fetched siblings, then fall back to its predecessor's whole message.
    var messageEnds: [String: Int] = [:]
    var positions: [String: Int] = [:]
    positions.reserveCapacity(merged.count - mergedStart)
    for index in merged.indices[mergedStart...] {
      linked += 1
      positions[merged[index].id] = index
      messageEnds[Self.messageID(for: merged[index])] = index + 1
    }
    // A message with no row in the span ends where its last older row does.
    func messageEnd(_ messageID: String) -> Int? {
      if let end = messageEnds[messageID] { return end }
      guard mergedStart > merged.startIndex else { return nil }
      return merged[..<mergedStart].lastIndex { Self.messageID(for: $0) == messageID }.map { $0 + 1 }
    }
    var buckets: [Int: [OpenCodeTranscriptItem]] = [:]
    var predecessor: OpenCodeTranscriptItem?
    for item in span {
      linked += 1
      if retainedIDs.contains(item.id) {
        let insertion = nextSurvivor[item.id].flatMap { positions[$0] }
          ?? messageEnd(Self.messageID(for: item))
          ?? predecessor.flatMap { messageEnd(Self.messageID(for: $0)) }
          // An echo older than a window that jumped ahead of held history
          // goes before it; with no history held (a session still loading)
          // it's the newest row.
          ?? (echoedPromptIDs.contains(Self.messageID(for: item)) && hasServerRows ? merged.startIndex : merged.endIndex)
        buckets[insertion, default: []].append(item)
      } else if survivingIDs.contains(item.id) {
        predecessor = item
      }
    }
    TranscriptScan.record(linked)
    var result: [OpenCodeTranscriptItem] = []
    result.reserveCapacity(merged.count + retainedIDs.count + trailing.count)
    // Rows go in only from the first bucket on (an echo can go first of all).
    let plainEnd = min(mergedStart, buckets.keys.min() ?? merged.endIndex)
    result.append(contentsOf: merged[..<plainEnd])
    for index in merged.indices[plainEnd...] {
      result += buckets[index] ?? []
      result.append(merged[index])
    }
    return result + (buckets[merged.endIndex] ?? []) + trailing
  }

  nonisolated static func messageID(for item: OpenCodeTranscriptItem) -> String {
    if let promptID = TranscriptEntry.promptID(for: item) { return promptID }
    switch item {
    case let .tool(_, call):
      return call.messageID ?? item.id.range(of: "-tool-").map { String(item.id[..<$0.lowerBound]) } ?? item.id
    case .assistantMarkdown:
      return item.id.range(of: "-text-", options: .backwards).map { String(item.id[..<$0.lowerBound]) } ?? item.id
    case let .runError(id, error):
      // An assistant message's error carries its ID with `-error`; an idle message's is its own.
      return error.beforeReply ? id : String(id.dropLast("-error".count))
    case let .runRetry(id, _):
      return String(id.dropLast("-retry".count))
    default:
      return item.id
    }
  }

  /// A replacement read (one message, or Home's bounded cache) carries
  /// only unfinished text across. Matching rows anchor it in read order.
  nonisolated static func preservingInProgressText(
    _ fetched: [OpenCodeTranscriptItem], from existing: [OpenCodeTranscriptItem]
  ) -> [OpenCodeTranscriptItem] {
    guard existing.contains(where: \.isInProgressText) else { return fetched }
    let ids = Set(fetched.map(\.id))
    let anchorsAndText = existing.filter { $0.isInProgressText || ids.contains($0.id) }
    return mergeTranscript(fetched: fetched, into: anchorsAndText, preserveInProgressText: true)
  }

  /// Which of `ids` are rows in `items`, looking from the end (live parts
  /// are recent) and stopping once all are found.
  nonisolated static func ids(_ ids: Set<String>, in items: [OpenCodeTranscriptItem]) -> Set<String> {
    guard !ids.isEmpty else { return [] }
    var found: Set<String> = []
    for item in items.reversed() where ids.contains(item.id) {
      found.insert(item.id)
      if found.count == ids.count { break }
    }
    return found
  }

  nonisolated static func promptIDs(in items: [OpenCodeTranscriptItem]) -> Set<String> {
    Set(items.compactMap(TranscriptEntry.promptID(for:)))
  }

  /// The screen left (or the app went to the background): its receipt and
  /// the reads it started for the reader stop, and the return reads again.
  func leaveScreen(_ state: inout State) -> Effect<Action> {
    if !state.initialTranscriptRequestIsExternal { state.isLoading = false }
    state.familyRead.cancel()
    return .merge(
      .cancel(id: CancelID.viewReceipt),
      .cancel(id: CancelID.familyRefresh),
      .cancel(id: CancelID.shells),
      .cancel(id: CancelID.jobs),
      abandonRefresh(&state)
    )
  }

  /// A glance at Control Center that went on into the background leaves now.
  func leaveAfterGlance(_ state: inout State) -> Effect<Action> {
    guard state.isHiddenForGlance else { return .none }
    state.isHiddenForGlance = false
    // The return from the background reads again, and that read marks it.
    state.glanceReceipt = nil
    return leaveScreen(&state)
  }

  /// The event stream, transcript refreshes, and the screen's lifecycle.
  func reduceStream(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case let .eventStreamConnected(server):
      state.server = server
      state.streamIsHealthy = true
      if state.voice?.serverVoiceSupport != nil, state.voice?.serverVoiceSupport != .unknown {
        state.voice?.serverVoiceSupport = .unknown
      }
      let retune = pendingWorkAfterStreamConnected(&state)
      state.streamSupportsProjection = false
      // A failed first read used to leave the chip on its slug until the
      // picker was opened. Retry after contact returns, even if a transcript
      // refresh is already in flight. Keep any last-known display names.
      let models = state.modelsLoadError != nil ? loadModelsIfNeeded(&state) : .none
      // A new socket epoch invalidates delta accumulators, not rendered
      // parts: unfinished text/tools are still absent from REST. Keep their
      // row protection until reconciliation can echo them or the run ends.
      // A text row streamed before the gap keeps its words: `.textDelta`
      // leaves a row it has no accumulator for until `.textEnded`.
      state.liveText.removeAll(keepingCapacity: true)
      state.lastProjectedMessageID = nil
      // Shell events are ephemeral: an exit may have been missed. The
      // reconnect's re-list replaces every listed shell.
      for index in state.shells.indices { state.shells[index].isListed = true }
      let shells = Effect<Action>.merge(refreshShells(&state), refreshJobs(&state))
      // A resume read that beat the socket handshake is already the REST
      // hydration for this epoch. Do not cancel it and start the same bytes
      // again; subsequent events are buffered against that in-flight read.
      if state.refresh != nil { return .merge(models, retune, shells, watchdog(&state)) }
      return .merge(models, .send(.refreshRequested(.reconnect)), retune, shells, watchdog(&state))

    case let .contentBatch(sessionID, events):
      guard state.session?.id == sessionID else { return .none }
#if PERF
      PerfFrameLatency.begin("delta_batch", ["events": events.count])
#endif
      // Writes below go in only when they change something: an in-place
      // write tells every reader it changed, and most batches (reasoning,
      // a running turn's) leave these as they were.
      var run = state.workingRun
      run.batchArriving(events, sessionID: sessionID, isRunning: state.isRunning, items: state.items)
      if run != state.workingRun { state.workingRun = run }
      state.isExternallyActive = true
      state.streamIsHealthy = true
      state.streamSupportsProjection = true
      let retune = retunePendingWork(&state)
      // Streaming text survives a refresh through `liveText`; replaying its
      // deltas afterwards would append them a second time. Reasoning events
      // project no transcript items and need not be buffered either.
      if state.refresh != nil {
        let raced = events.filter {
          switch $0 {
          case .textDelta, .reasoningStarted, .reasoningDelta, .reasoningEnded: false
          default: true
          }
        }
        if !raced.isEmpty { state.refresh?.racedEvents.append(contentsOf: raced) }
        if let count = state.refresh?.racedEvents.count, count > 512 {
          state.refresh?.racedEvents.removeFirst(count - 512)
        }
      }
      let previousFirstID = state.firstVisibleItemID
      if !state.isSceneActive, state.hasRenderedFirstContentFrame,
         state.newMessagesBaseline == nil, events.contains(where: \.projectsRows) {
        state.noteLeaving()
      }
      // Rows streaming in front of the reader before the return's read
      // settles are seen: that read mustn't mark them.
      let watchesBatch = state.watchesTranscript && state.newMessagesBaseline != nil
      for event in events {
        if event.projectsRows {
          if !state.projectedMessageIDs.contains(event.messageID) { state.projectedMessageIDs.insert(event.messageID) }
          state.lastProjectedMessageID = event.messageID
        }
        if case .stepEnded = event { state.contextNeedsRead = true }
        if let insertedID = applyLiveEvent(event, to: &state), watchesBatch {
          state.noteWatched(itemID: insertedID)
        }
      }
      state.retainRenderedWindowStart(previousFirstID: previousFirstID)
      state.pinBrowsingWindowIfNeeded()
      // Kept alive in the background, the stream brings what arrives
      // while the reader is away.
      if !state.watchesTranscript {
        state.updateNewMessagesMark(settles: false, keptShapes: NewMessagesFold.keepsShapes(events))
      }
      // Live events add only the agent's rows, never the reader's own
      // message: nothing here can clear the mark (a read's merge can).
      LabMarks.streamingMark("stream_delta_batch", sessionID: sessionID)
      // A flush can contain text.ended followed by step.ended for a
      // different bookkeeping message. Prefer the durable boundary that
      // actually projected a row; that is the message REST must settle.
      let settledEvent = events.last(where: { $0.isDurableBoundary && $0.projectsRows })
        ?? events.last(where: \.isDurableBoundary)
      let settledMessageID: String?
      if let settledEvent {
        settledMessageID = settledEvent.projectsRows
          ? settledEvent.messageID
          : (state.lastProjectedMessageID ?? settledEvent.messageID)
      } else {
        settledMessageID = nil
      }
      let settles = settledMessageID != nil
      if settles { LabMarks.mark("stream_settled", sessionID: sessionID) }
      return .merge(
        settledMessageID.map { .send(.refreshRequested(.settlement(messageID: $0))) } ?? .none,
        retune,
        watchdog(&state)
      )

    case let .watchdogElapsed(generation):
      return watchdogElapsed(&state, generation: generation)

    case let .messageInvalidated(sessionID):
      guard state.session?.id == sessionID else { return .none }
      return .send(.refreshRequested(.invalidation))

    case let .refreshRequested(reason):
      guard let session = state.session else { return .none }
      let backgroundWork = refreshBackgroundWork(&state, for: reason)
      if let refresh = state.refresh {
        // A terminal page read must not be downgraded by a later part or
        // inbox invalidation while this older request is still in flight.
        if refresh.followup == .runState { return backgroundWork }
        // Lifecycle duplicates coalesce into the read already in flight.
        // Only a content/run invalidation proves that read may have raced a
        // newer server mutation and therefore earns one follow-up.
        if case let .settlement(messageID) = reason,
           refresh.reason == .settlement(messageID: messageID) {
          // Text/tool/step boundaries for one assistant message commonly
          // arrive together. The in-flight read has a 200 ms coalescing
          // delay and will observe all of them.
        } else if reason.messageID != nil, let followup = refresh.followup, followup.messageID == nil {
          // A whole page read already follows (the return's, which settles
          // what's new): it covers this message too.
        } else if case .settlement = refresh.reason {
          // A later request for a complete window must run after the
          // targeted read; neither scope may overwrite a newer read.
          state.refresh?.followup = reason
        } else if reason.requiresFollowup {
          state.refresh?.followup = reason
        }
        return backgroundWork
      }
      state.nextRefreshID += 1
      let requestID = state.nextRefreshID
      state.refresh = .init(id: requestID, reason: reason)
      LabMarks.mark("refresh_start(\(reason.label))", sessionID: session.id)
      let cue = state.isVisible && (reason == .resume || reason == .reconnect || (reason == .open && !state.initialTranscriptIsFresh))
        ? beginResync(&state, refreshID: requestID)
        : .none
      return .merge(
        cue,
        backgroundWork,
        authoritativeRefresh(
          server: state.server,
          session: session,
          requestID: requestID,
          reason: reason,
          messageIsInWindow: reason.messageID.map {
            Self.containsMessage($0, in: state.items)
          } ?? false,
          readsContext: state.contextNeedsRead
        )
      )

    case let .refreshResponse(sessionID, requestID, result):
      guard state.session?.id == sessionID, let inFlight = state.refresh, inFlight.id == requestID else {
        LabMarks.mark("refresh_rejected_stale", sessionID: sessionID)
        return .none
      }
      state.refresh = nil
      let followup: Effect<Action> = inFlight.followup.map { .send(.refreshRequested($0)) } ?? .none
      LabMarks.mark("refresh_end(\(inFlight.reason.label))", sessionID: sessionID)
      let settleCue = settleResync(&state, refreshID: requestID)
      switch result {
      case let .failure(error):
        state.isLoading = false
        state.refreshFailed = !state.items.isEmpty
        // A failed read after the return can't say what's new; a later one
        // mustn't call what arrived in front of the reader new.
        if state.isVisible, inFlight.followup == nil {
          state.newMessagesBaseline = nil
          state.newMessagesBaselineTimestamp = nil
          state.newMessagesUnread = false
          state.newMessagesEarlierBaseline = nil
        }
        if state.cacheableItems.isEmpty, !state.initialTranscriptIsFresh { state.loadError = error.message }
        return .merge(
          settleCue,
          followup,
          !state.hasRenderedFirstContentFrame && state.items.isEmpty ? .send(.firstContentFrameRendered) : .none
        )
      case let .success(refresh):
        if !state.isExternallyActive {
          // Any read can be the first to echo a prompt delivered after idle.
          // Retire its wait before deciding whether projection can settle.
          reconcilePromptEchoes(in: refresh.items, state: &state)
          if !state.hasPendingLocalPrompt { state.isAwaitingReply = false }
        }
        let preserveProjection = state.isRunning || inFlight.followup == .runState
        // Only the rows this read could touch are indexed: the raced
        // events' parts, and the settled message's own rows while the
        // reader watches. Never a set of every row in a long session.
        let racedIDs: Set<String> = preserveProjection
          ? Set(inFlight.racedEvents.compactMap(\.transcriptItemID)).subtracting(refresh.items.map(\.id))
          : []
        let racedBefore = Self.ids(racedIDs, in: state.items)
        let watchedMessage: MessageRows? = if case let .message(messageID) = refresh.scope,
          state.watchesTranscript, state.newMessagesBaseline != nil { MessageRows(messageID) } else { nil }
        let messageRowsBefore = watchedMessage.map { rows in Set(state.items.lazy.filter(rows.contains).map(\.id)) } ?? []
        switch refresh.scope {
        case .page:
          applyAuthoritative(refresh.items, pageCursor: refresh.pageCursor, to: &state, preserveProjection: preserveProjection)
        case let .message(messageID):
          applyAuthoritativeMessage(refresh.items, messageID: messageID, to: &state, preserveProjection: preserveProjection)
        }
        state.refreshFailed = false
        // A carried row already contains the events received during this
        // read. Replay only onto replaced/missing parts; otherwise a tool's
        // input deltas append twice (or input.started resets its payload).
        let retainedIDs = Self.ids(racedBefore, in: state.items)
        let replayEvents = inFlight.racedEvents.filter { preserveProjection && $0.transcriptItemID.map(retainedIDs.contains) != true }
        var replayedRows: [String] = []
        if !replayEvents.isEmpty {
          let previousFirstID = state.firstVisibleItemID
          for event in replayEvents {
            if let inserted = applyLiveEvent(event, to: &state) { replayedRows.append(inserted) }
          }
          state.retainRenderedWindowStart(previousFirstID: previousFirstID)
          state.pinBrowsingWindowIfNeeded()
        }
        switch refresh.context {
        case let .measured(usage):
          state.contextUsage = usage
          state.contextNeedsRead = false
        case .empty:
          state.contextUsage = nil
          state.contextNeedsRead = false
        case .inconclusive:
          break
        }
        // The page read after the reader's return settles what arrived
        // while they were away.
        // One message's read in front of the reader brings what they're
        // watching: only the page read settles, or a read while away marks.
        let returned = state.watchesTranscript
        let settles = returned && {
          if case .page = refresh.scope { true } else { false }
        }()
        if settles || !returned {
          state.updateNewMessagesMark(settles: settles)
        } else if let watchedMessage {
          // Only a message read gets here: what it added is that message's
          // rows, and any row a raced event brought back.
          let added = state.items.lazy.filter(watchedMessage.contains).map(\.id).filter { !messageRowsBefore.contains($0) }
          for id in added { state.noteWatched(itemID: id) }
          for id in replayedRows { state.noteWatched(itemID: id) }
        }
        if state.newMessages != nil { state.clearNewMessagesAfterOwnPrompt() }
        var observed = refresh.observed
        if let current = state.session, observed.id == current.id {
          if !refresh.observedIsRead || inFlight.revertChanged {
            observed.revertMessageID = current.revertMessageID
          }
          // Only a page read reads the session; a message read carries the
          // copy it started with, which may predate a move.
          if !refresh.observedIsRead || inFlight.directoryChanged {
            observed.directory = current.directory
          }
          if !refresh.observedIsRead || inFlight.modelChanged, let model = current.model {
            observed.model = model
          } else if refresh.observedIsRead {
            state.adoptServerModel(observed.model)
          }
        }
        state.updateObservedSession(observed)
        return .merge(
          settleCue,
          .send(.acceptedTranscriptUpdated(sessionID: sessionID, items: state.cacheableItems)),
          acknowledgeViewed(refresh.observed, in: &state),
          followup,
          !state.hasRenderedFirstContentFrame && state.items.isEmpty ? .send(.firstContentFrameRendered) : .none
        )
      }

    case let .sceneActiveChanged(isActive):
      let wasBackgrounded = state.isBackgrounded
      // A screen swapped in while away may not have seen the scene go.
      let returning = isActive && (!state.isSceneActive || wasBackgrounded)
      state.isSceneActive = isActive
      if isActive { state.isBackgrounded = false }
      if state.watchesTranscript { state.absorbFittingNewMessages() }
      guard returning else { return .none }
      // Polls stopped for the background, not for a glance at Control Center.
      let polls = wasBackgrounded ? resumeServerPolling(&state) : .none
      // Reads wait out the background: a Stop the server took reads on
      // from here, and a read that failed or was dropped must not leave
      // Working up with nothing running.
      if state.isInterrupting, state.stopAttempt?.acknowledged == true { return .merge(polls, settleStop(state)) }
      guard state.isAwaitingReply, !state.isExternallyActive, !state.isSubmittingPrompt else { return polls }
      return .merge(polls, confirmRunState(state, after: .zero))

    case let .activeSessionsRead(activeIDs):
      // Through the reducer, so a subagent first seen running here moves the
      // timers to the running cadence (`timedReadCadence`).
      state.activeFamilySessionIDs = activeIDs
      return .none

    case let .pollingPauseChanged(paused):
      // Covered, the timed reads stop. Back on top, they start again at once,
      // and the transcript is read only if the watchdog came due meanwhile
      // (with none armed, nothing would have read): the stream kept bringing
      // changes, so a look at Settings costs no read.
      state.isPollingPaused = paused
      if paused { state.pausedWatchdogDeadline = state.watchdogSchedule?.deadline }
      guard state.pollsServer else { return quietServerPolling(&state) }
      let deadline = state.pausedWatchdogDeadline
      state.pausedWatchdogDeadline = nil
      let due = deadline.map { deadline in watchdogClock.map { $0.now >= deadline } ?? true } ?? false
      let reads = due && state.hasRenderedFirstContentFrame && state.session != nil
      return .merge(resumeServerPolling(&state), reads ? .send(.refreshRequested(.watchdog)) : .none)

    case let .visibilityChanged(visible):
      guard visible != state.isVisible else { return .none }
      let isGlanceReturn = visible && state.isHiddenForGlance
      state.isHiddenForGlance = false
      let isForegroundResume = visible && !state.isVisible && state.hasRenderedFirstContentFrame && !isGlanceReturn
      state.isVisible = visible
      if isForegroundResume {
        LabMarks.mark("session_resume", sessionID: state.session?.id)
      }
      // In front of the reader again: what fit on screen while they were
      // away is what they're looking at.
      if state.watchesTranscript { state.absorbFittingNewMessages() }
      guard visible else {
        // A glance at Control Center (the scene inactive, not in the
        // background) only hides the screen: its reads carry on, and going
        // on into the background leaves (`leaveAfterGlance`).
        if !state.isSceneActive, !state.isBackgrounded {
          state.isHiddenForGlance = true
          return releaseDictationHold(.left)
        }
        if state.hasRenderedFirstContentFrame, state.isSceneActive { state.noteLeaving() }
        return .merge(releaseDictationHold(.left), leaveScreen(&state))
      }
      let models = state.modelsLoadError != nil ? loadModelsIfNeeded(&state) : .none
      guard state.hasRenderedFirstContentFrame else {
        if state.initialTranscriptIsFresh, state.newMessagesBaseline != nil {
          state.updateNewMessagesMark(settles: true)
        }
        return .merge(
          models,
          state.session != nil && state.cacheableItems.isEmpty && !state.initialTranscriptIsFresh
            && !state.initialTranscriptRequestIsExternal && !state.inheritsLiveWork && state.refresh == nil && state.loadError == nil
            ? .send(.refreshRequested(.open)) : .none
        )
      }
      // Back from a glance: nothing stopped, so nothing reads again. A read
      // accepted meanwhile owes its receipt; one still out sends its own.
      if isGlanceReturn {
        return .merge(models, sendGlanceReceipt(&state))
      }
      // A message's read started while away doesn't read the page: the
      // return still needs one, after it.
      if let refresh = state.refresh, !state.initialTranscriptIsFresh, refresh.reason.messageID == nil {
        return .merge(
          models,
          beginResync(&state, refreshID: refresh.id),
          refreshBackgroundWork(&state, for: .resume)
        )
      }
      return .merge(models, .send(.refreshRequested(isForegroundResume ? .resume : .open)))

    case let .resyncDelayElapsed(refreshID):
      guard var resync = state.resync, resync.refreshID == refreshID else { return .none }
      if resync.responseReceived {
        state.resync = nil
      } else {
        resync.isShown = true
        state.resync = resync
        return .run { send in
          try await clock.sleep(for: Self.resyncCueMinimum)
          await send(.resyncMinimumElapsed)
        }
        .cancellable(id: CancelID.resyncMinimum, cancelInFlight: true)
      }
      return .none

    case .resyncMinimumElapsed:
      // Counts from when the cue first showed, across the reads it carries;
      // clearing the cue cancels it, so it never outlives its cue.
      guard var resync = state.resync, resync.isShown else { return .none }
      if resync.responseReceived { state.resync = nil }
      else { resync.minimumElapsed = true; state.resync = resync }
      return .none

    case .acceptedTranscriptUpdated:
      return .none

    case let .viewAcknowledged(sessionID, idle):
      let viewedIdle = max(state.viewedIdle[sessionID] ?? 0, idle)
      if state.viewedIdle[sessionID] != viewedIdle { state.viewedIdle[sessionID] = viewedIdle }
      if state.session?.id == sessionID {
        let viewed = max(state.session?.viewedMilliseconds ?? 0, idle)
        if state.session?.viewedMilliseconds != viewed { state.session?.viewedMilliseconds = viewed }
      }
      return .none

    case .task:
      // Failed sends, and sends still on their way, outlive the screen
      // that sent them.
      restorePersistedComposer(&state)
      restoreFailedSends(&state)
      let outbox = restoreOutbox(&state)
      // A screen that opens on a waiting request answers it from the bar.
      if state.wantsRequestDock, !state.isAnsweringRequest { state.beginAnswering() }
      // An answer's recording carried from the last screen ends here.
      // Audio held after dictating into the last session's draft lets go.
      let discard: Effect<Action> = .merge(
        DictationFeature.discardPending(&state.dictation, dictation: dictation).map(Action.dictation),
        releaseDictationHold(.left)
      )
      // A live call or recording carried here keeps this screen's identity,
      // so the previous session's loops must stop before this one's start.
      let stopSessionWork: Effect<Action> = .merge(discard, !state.inheritsLiveWork ? .none : .merge(
        [CancelID.models, .requests, .inbox, .inboxFetch, .promptEcho, .requestsRetry, .requestsChanged, .freshness, .watchdog,
         .earlierHistory, .familyRefresh, .shells, .jobs, .revert, .backgroundHint, .viewReceipt, .resyncDelay, .resyncMinimum,
         .autocompleteCatalog, .autocompleteCommands, .autocompleteFiles, .autocompleteSessions, .autocompleteAutoRun,
         .autocompleteCommand, .autocompleteCommandWait, .windowReset]
          .map { Effect.cancel(id: $0) }
      ))
      if state.inheritsLiveWork {
        if sessionTimers.watchdog || state.watchdogSchedule != nil {
          state.watchdogSchedule = nil
          state.watchdogGeneration &+= 1
        }
        state.isUndoingLastMessage = false
        state.supersedeRunWork()
      }
      state.inheritsLiveWork = false
      guard state.session != nil else {
        let loadModels = loadModelsIfNeeded(&state)
        return .merge(stopSessionWork, loadModels, outbox, .run { _ in await dictation.prepare() })
      }
      if state.loadError != nil, state.items.isEmpty { state.isLoading = true }
      state.loadError = nil
      guard !state.initialTranscriptRequestIsExternal else { return .merge(stopSessionWork, outbox) }
      // Navigation activation owns freshness; cached paint does not wait for
      // visibility or the first UIKit frame.
      return .merge(.concatenate(stopSessionWork, .send(.refreshRequested(.open))), outbox)

    case let .workingRunElapsed(id):
      state.workingRun.elapsed(id)
      return .none

    case let .previewStateReplaced(next):
      state = next
      return .none

    case .firstContentFrameRendered:
      guard !state.hasRenderedFirstContentFrame, state.session != nil else { return .none }
      LabMarks.mark("session_chrome_first_frame:background=\(state.hasBackgroundWork),context=\(state.contextFraction != nil),queued=\(state.queuedInputs.count),requests=\(state.permissionRequests.count + state.formRequests.count),working=\(state.isRunning)", sessionID: state.session?.id)
      state.hasRenderedFirstContentFrame = true
      state.initialTranscriptRequestIsExternal = false
      let loadModels = loadModelsIfNeeded(&state)
      // Pending work polls once the family is known (see familyResponse);
      // record the attempt so a failure there counts as the initial one.
      state.requestLoadAttempt = .initial
      state.requestLoadError = nil
      let backgroundHint = scheduleBackgroundHint(&state)
      return .merge(
        .run { _ in await dictation.prepare() },
        state.familyReadAt.map { date.now.timeIntervalSince($0) < 5 } == true
          ? pollPendingWork(&state) : refreshFamily(&state),
        refreshShells(&state),
        refreshJobs(&state),
        backgroundHint,
        loadModels,
        state.initialTranscriptIsFresh || state.loadError != nil ? .none : .send(.refreshRequested(.open))
      )

    default:
      passes = true
      return .none
    }
  }

  /// REST can already be ahead of a raced event. Tool input is writable only
  /// while streaming, and progress must never restart a settled tool.
  @discardableResult
  private func applyLiveEvent(_ event: OpenCodeLiveContentEvent, to state: inout State) -> String? {
    switch event {
    case let .textStarted(messageID, ordinal):
      state.liveText["\(messageID)-text-\(ordinal)"] = state.liveText["\(messageID)-text-\(ordinal)"] ?? ""
      return nil
    case let .textDelta(messageID, ordinal, delta, accumulatedText):
      let id = "\(messageID)-text-\(ordinal)"
      // A row with no accumulator streamed before a gap (a reconnect, or a
      // stream that shed this part's deltas): the deltas it missed are gone,
      // so appending would lose text from its middle and starting from ""
      // would shrink it to its tail. It stays as it is until `.textEnded`
      // brings the whole text.
      let next: String
      if let accumulatedText {
        // The socket may have streamed for a while before this detail opened.
        next = accumulatedText
      } else if let text = state.liveText[id] {
        next = text + delta
      } else {
        guard !state.items.contains(where: { $0.id == id }) else { return nil }
        next = delta
      }
      state.liveText[id] = next
      return upsertLiveText(id: id, text: next, streaming: true, in: &state)
    case let .textEnded(messageID, ordinal, text):
      let id = "\(messageID)-text-\(ordinal)"
      let insertedID = upsertLiveText(id: id, text: text, in: &state)
      state.liveText[id] = nil
      return insertedID
    case let .toolInputStarted(messageID, toolID, name):
      return upsertLiveTool(messageID: messageID, toolID: toolID, defaultInput: .string(""), in: &state) { call in
        guard call.status == .streaming else { return }
        call.name = name
      }
    case let .toolInputDelta(messageID, toolID, delta):
      return upsertLiveTool(messageID: messageID, toolID: toolID, defaultInput: .string(""), in: &state) { call in
        guard call.status == .streaming, case .string = call.input else { return }
        call.input = .string((call.input.string ?? "") + delta)
      }
    case let .toolInputEnded(messageID, toolID, text):
      return upsertLiveTool(messageID: messageID, toolID: toolID, defaultInput: .string(""), in: &state) { call in
        guard call.status == .streaming, case .string = call.input else { return }
        call.input = .string(text)
      }
    case let .toolCalled(messageID, toolID, input):
      return upsertLiveTool(messageID: messageID, toolID: toolID, in: &state) { call in
        guard call.status == .streaming else { return }
        call.status = .running
        call.input = input
      }
    case let .toolProgress(messageID, toolID, metadata):
      return upsertLiveTool(messageID: messageID, toolID: toolID, in: &state) { call in
        guard call.status == .streaming || call.status == .running else { return }
        call.status = .running
        call.metadata = metadata
      }
    case let .toolSucceeded(messageID, toolID, output, metadata):
      return upsertLiveTool(messageID: messageID, toolID: toolID, in: &state) { call in
        call.status = .completed
        call.output = output
        call.metadata = metadata
      }
    case let .toolFailed(messageID, toolID, error, errorType, output, metadata):
      return upsertLiveTool(messageID: messageID, toolID: toolID, in: &state) { call in
        call.status = .error
        call.error = error
        call.errorType = errorType
        call.output = output
        call.metadata = metadata
      }
    case .stepStarted, .stepStreamed, .stepEnded, .reasoningStarted, .reasoningDelta, .reasoningEnded:
      return nil
    }
  }

  /// `streaming` text is still arriving: a last line holding only a block's
  /// marker waits for its first word (`holdingPendingMarker`). The event
  /// batcher has usually projected this text already (`markdownStream`);
  /// otherwise only its live tail parses here.
  @discardableResult
  func upsertLiveText(id: String, text: String, streaming: Bool = false, in state: inout State) -> String? {
    let text = streaming ? OpenCodeMarkdownBlock.holdingPendingMarker(text) : text
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    let index = state.items.lastIndex(where: { $0.id == id })
    let item = OpenCodeTranscriptItem.assistantMarkdown(
      id: id, blocks: markdownStream.blocks(id, text, streaming), inProgress: streaming ? true : nil
    )
    if let index {
      state.replaceItem(at: index, with: item)
      return nil
    } else {
      state.items.insert(item, at: Self.liveInsertionIndex(messageID: Self.messageID(for: item), in: state.items))
      return id
    }
  }

  /// Where a message's new live part goes: at the end, but ahead of a model
  /// switch recorded while the message was under way (a steering send's),
  /// since history keeps the message's parts together before it. IDs are
  /// ascending, so a switch with a later ID than the message came after it
  /// began; a later step's message starts after the switch and goes below.
  nonisolated private static func liveInsertionIndex(messageID: String, in items: [OpenCodeTranscriptItem]) -> Int {
    let rows = MessageRows(messageID)
    let floor = items.lastIndex(where: rows.contains)
      ?? items.lastIndex(where: { TranscriptEntry.promptID(for: $0) != nil })
    let start = floor.map { $0 + 1 } ?? items.startIndex
    return items[start...].firstIndex { item in
      guard case let .modelSwitch(id, _, _, _) = item else { return false }
      return messageID.hasPrefix("msg_") && id.hasPrefix("msg_") && id > messageID
    } ?? items.endIndex
  }

  @discardableResult
  private func upsertLiveTool(
    messageID: String,
    toolID: String,
    defaultInput: OpenCodeJSONValue = .object([:]),
    in state: inout State,
    update: (inout OpenCodeToolCall) -> Void
  ) -> String? {
    let id = "\(messageID)-tool-\(toolID)"
    let index = state.items.lastIndex(where: { $0.id == id })
    var call = index.flatMap {
      guard case let .tool(_, existing) = state.items[$0] else { return nil }
      return existing
    } ?? OpenCodeToolCall(
      callID: toolID,
      messageID: messageID,
      name: "tool",
      status: .streaming,
      input: defaultInput,
      output: [],
      error: nil,
      metadata: [:]
    )
    update(&call)
    let item = OpenCodeTranscriptItem.tool(id: id, call: call)
    if let index {
      state.replaceItem(at: index, with: item)
    } else {
      state.items.insert(item, at: Self.liveInsertionIndex(messageID: messageID, in: state.items))
    }
    if let shellID = call.metadata["shellID"]?.string,
       state.shellToolStatuses[shellID] != call.status {
      state.shellToolStatuses[shellID] = call.status
    }
    if (call.name == "subagent" || call.name == "task"),
       let sessionID = call.metadata["sessionID"]?.string,
       !sessionID.isEmpty,
       !state.subagentToolSessionIDs.contains(sessionID) {
      state.subagentToolSessionIDs.insert(sessionID)
    }
    if let script = State.scriptLabel(call), state.scriptLabels[script.jobID] != script.label {
      state.scriptLabels[script.jobID] = script.label
    }
    return index == nil ? id : nil
  }
}
