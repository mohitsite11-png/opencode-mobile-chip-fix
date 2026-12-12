import ComposableArchitecture
import Foundation

/// The window reset's wait on the clocks the glide runs on: slowed with
/// animation slow motion and the lab's jump slow motion, so it never cuts a
/// slowed glide short.
private enum WindowResetDelay {
  static func wall(_ virtual: Duration) -> Duration {
    let seconds = Double(virtual.components.seconds) + Double(virtual.components.attoseconds) / 1e18
    return .seconds(AnimationTimeScale.shared.wallSeconds(forVirtual: seconds * JumpGlide.slowmo))
  }
}

extension SessionFeature {

  /// The New divider, earlier history, and transcript reads.
  func reduceHistory(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case let .newMessagesPassed(generation):
      if state.newMessages?.generation == generation {
        state.newMessages = nil
        state.newMessagesEarlierBaseline = nil
      }
      return .none

    case let .newMessagesFit(generation):
      guard let mark = state.newMessages, mark.generation == generation else { return .none }
      state.newMessages = nil
      state.newMessagesEarlierBaseline = nil
      state.newMessagesFitThrough = mark.lastItemID ?? state.items.last?.id
      if state.watchesTranscript { state.absorbFittingNewMessages() }
      return .none

    case let .transcriptBrowsingChanged(isBrowsing):
      if isBrowsing {
        if state.browsingWindowStartID == nil {
          state.browsingWindowStartID = state.firstVisibleItemID
        }
        return .cancel(id: CancelID.windowReset)
      } else {
        let previousFirstID = state.visibleItems.first?.id
        state.browsingWindowStartID = nil
        state.retainRenderedWindowStart(previousFirstID: previousFirstID)
        return scheduleWindowReset(state)
      }

    case .renderedWindowSettled:
      guard state.browsingWindowStartID == nil, state.hasRenderedFirstContentFrame, !state.isLoadingEarlier else { return .none }
      let limit = state.settledVisibleLimit
      if limit < state.visibleLimit { state.visibleLimit = limit }
      return .none

    case .showEarlierTapped:
      guard !state.isLoadingEarlier, state.hasEarlierItems, state.session != nil else { return .none }
      state.visibleLimit += 40
      state.pinBrowsingWindowIfNeeded()
      // Paging back in is browsing: the window mustn't settle under it.
      return .merge(.cancel(id: CancelID.windowReset), loadEarlierHistory(&state))

    case .fillEarlierHistory:
      return loadEarlierHistory(&state)

    case let .earlierHistoryResponse(sessionID, generation, cursor, result):
      guard state.session?.id == sessionID, state.earlierHistoryGeneration == generation,
            case let .loading(requestCursor, reachedLoadedItems) = state.earlierHistory,
            requestCursor == cursor else { return .none }
      let retryPhase: State.EarlierHistory = reachedLoadedItems
        ? .paging(cursor: cursor)
        : .seekingOverlap(cursor: cursor)
      state.earlierHistory = retryPhase
      // Home caches the newest rows and the read watermark; an older page
      // changes neither unless it lands among them or moves the divider.
      let cachedTail = Self.cacheTailIDs(state)
      let previousMark = state.newMessages
      // A divider at the top of the window: the page puts seen rows above
      // it, which moves Home's seen watermark.
      let markWasFirst = previousMark != nil && previousMark?.itemID == state.items.first?.id
      // Only rows this page added can link sessions not looked up yet.
      var added: [OpenCodeTranscriptItem] = []
      switch result {
      case let .failure(error):
        // No HTTP status means the request never reached the server. The
        // connection state already covers that; don't open a chat on an
        // error banner for a page nobody asked for yet.
        if error.statusCode == nil {
          state.earlierHistoryRetriesOnReconnect = true
        } else {
          state.earlierHistoryError = error.message
        }
      case let .success(page):
        guard page.next == nil || page.next != cursor else {
          state.earlierHistoryError = "Couldn’t load earlier messages"
          return .none
        }
        if let merged = Self.mergeOlderPage(
          page.items, into: state.items, before: state.earlierHistoryInsertionID,
          reachedLoadedItems: reachedLoadedItems, id: \.id
        ) {
          if merged != state.items {
            added = page.items
            state.items = merged
            state.syncShellToolStatuses()
          }
          state.earlierHistoryInsertionID = page.items.first?.id ?? state.earlierHistoryInsertionID
          state.earlierHistory = page.next.map { .paging(cursor: $0) } ?? .exhausted
          if !added.isEmpty {
            state.recomputeNewMessagesAfterEarlierHistory()
          } else if state.earlierHistory == .exhausted {
            state.newMessagesEarlierBaseline = nil
          }
        } else {
          // A busy session can advance past the initial window while paging starts.
          // Walk back to an overlap before treating unknown rows as older content.
          if page.next == nil && !page.items.isEmpty {
            state.earlierHistory = .seekingOverlap(cursor: nil)
            state.earlierHistoryError = "Couldn’t load earlier messages"
            return .none
          }
          state.earlierHistory = page.next.map { .seekingOverlap(cursor: $0) } ?? .exhausted
        }
        state.earlierHistoryError = nil
        state.pinBrowsingWindowIfNeeded()
      }
      // The first cursor page mostly overlaps the newest REST window. Keep
      // filling the visible limit the user already requested instead of
      // relying on another top-edge callback during the prepend transition.
      let failed: Bool
      if case .success = result { failed = false } else { failed = true }
      PerfTimeline.olderPageApplied(sessionID, exhausted: state.earlierHistory == .exhausted, failed: failed)
      guard !failed else { return .none }
      let publishes = state.newMessages != previousMark || Self.cacheTailIDs(state) != cachedTail
        || (markWasFirst && state.newMessages != nil && state.newMessages?.itemID != state.items.first?.id)
      return .merge(
        sessionLinksIn(added),
        publishes ? .send(.acceptedTranscriptUpdated(sessionID: sessionID, items: state.cacheableItems)) : .none,
        state.earlierHistory != .exhausted && state.visibleLimit >= state.items.count
          ? .send(.fillEarlierHistory)
          : .none
      )

    case let .transcriptResponse(sessionID, .success(items), pageCursor):
      guard state.session?.id == sessionID else { return .none }
      let completedInitialRequest = state.initialTranscriptRequestIsExternal
      if completedInitialRequest { state.initialTranscriptIsFresh = true }
      acceptWindow(items, pageCursor: pageCursor, into: &state)
      state.updateNewMessagesMark(settles: state.isVisible)
      return .merge(
        sessionLinksIn(items),
        .send(.acceptedTranscriptUpdated(sessionID: sessionID, items: state.cacheableItems)),
        // An empty transcript never renders a content frame of its own.
        completedInitialRequest && state.items.isEmpty ? .send(.firstContentFrameRendered) : .none
      )

    case let .transcriptResponse(sessionID, .failure(error), _):
      guard state.session?.id == sessionID else { return .none }
      state.initialTranscriptRequestIsExternal = false
      state.isLoading = false
      if state.cacheableItems.isEmpty, !state.initialTranscriptIsFresh {
        state.loadError = error.message
      }
      return state.items.isEmpty ? .send(.firstContentFrameRendered) : .none

    default:
      // Every other action matched a case earlier in the chain.
      return .none
    }
  }

  /// The IDs of the newest rows, enough to cover Home's cached
  /// `initialFetchLimit` rows of `cacheableItems` (each send left out of it
  /// is at most three rows).
  static func cacheTailIDs(_ state: State) -> [String] {
    let excluded = state.optimisticPromptIDs.count + state.failedSends.count
    return state.items.suffix(initialFetchLimit + 3 * excluded).map(\.id)
  }

  /// O(loaded + page) reconciliation. Index IDs once, splice through integer
  /// links, then materialize once. Older values never replace newer ones, and
  /// unknown rows after the last known anchor remain ignored. Indexing newly
  /// inserted nodes also preserves the reverse-scan rule for repeated page IDs.
  /// `nil` means a disjoint page must keep seeking overlap.
  nonisolated static func mergeOlderPage<Item, ID: Hashable>(
    _ page: [Item], into existing: [Item], before anchor: ID?,
    reachedLoadedItems: Bool, id: (Item) -> ID
  ) -> [Item]? {
    var positions: [ID: Int] = [:]
    positions.reserveCapacity(existing.count + page.count)
    for (index, item) in existing.enumerated() {
      let key = id(item)
      if positions[key] == nil { positions[key] = index }
    }
    let pageIDs = page.map(id)
    guard pageIDs.contains(where: { positions[$0] != nil }) else {
      guard reachedLoadedItems || existing.isEmpty else { return nil }
      guard !page.isEmpty else { return existing }
      let insertion = anchor.flatMap { positions[$0] } ?? 0
      return Array(existing[..<insertion]) + page + existing[insertion...]
    }
    guard pageIDs.contains(where: { positions[$0] == nil }) else { return existing }
    var values = existing
    var previous = existing.indices.map { $0 - 1 }
    var next = existing.indices.map { $0 + 1 < existing.count ? $0 + 1 : -1 }
    var first = existing.isEmpty ? -1 : 0
    var insertion = anchor.flatMap { positions[$0] }
    for index in page.indices.reversed() {
      if let known = positions[pageIDs[index]] {
        insertion = known
      } else if let anchor = insertion {
        let node = values.count
        let predecessor = previous[anchor]
        values.append(page[index])
        previous.append(predecessor)
        next.append(anchor)
        if predecessor < 0 { first = node } else { next[predecessor] = node }
        previous[anchor] = node
        positions[pageIDs[index]] = node
        // The old reverse loop inserted at the same numeric index, so the
        // next unknown row belongs immediately before this inserted row.
        insertion = node
      }
    }
    guard values.count != existing.count else { return existing }
    var result: [Item] = []
    result.reserveCapacity(values.count)
    var node = first
    while node >= 0 {
      result.append(values[node])
      node = next[node]
    }
    return result
  }

  private func loadEarlierHistory(_ state: inout State) -> Effect<Action> {
    guard !state.isLoadingEarlier, state.hasEarlierItems,
          let sessionID = state.session?.id,
          state.visibleLimit >= state.items.count, state.earlierHistory != .exhausted else { return .none }
    let cursor: String?
    let reachedLoadedItems: Bool
    switch state.earlierHistory {
    case .unknownEdge:
      cursor = nil
      reachedLoadedItems = false
    case let .seekingOverlap(next):
      cursor = next
      reachedLoadedItems = false
    case let .paging(next):
      cursor = next
      reachedLoadedItems = true
    case .loading, .exhausted:
      return .none
    }
    state.earlierHistory = .loading(cursor: cursor, reachedLoadedItems: reachedLoadedItems)
    state.earlierHistoryError = nil
    PerfTimeline.olderPageRequested(sessionID)
    let server = state.server
    let generation = state.earlierHistoryGeneration
    return .run { send in
      do throws(OpenCodeClientError) {
        let page = try await openCodeClient.historyPage(server, sessionID, cursor)
        guard !Task.isCancelled else { return }
        await send(.earlierHistoryResponse(sessionID: sessionID, generation: generation, cursor: cursor, .success(page)))
      } catch {
        guard !Task.isCancelled else { return }
        await send(.earlierHistoryResponse(sessionID: sessionID, generation: generation, cursor: cursor, .failure(error)))
      }
    }
    .cancellable(id: CancelID.earlierHistory, cancelInFlight: true)
  }

  /// The window keeps the rows a returning reader glides past; once they've
  /// been at the end a moment it lets go of the history paged in above
  /// (`renderedWindowSettled`), so every later update works on a screen or
  /// two of rows rather than everything they paged through.
  func scheduleWindowReset(_ state: State) -> Effect<Action> {
    guard sessionTimers.windowReset, state.visibleLimit > Self.baseVisibleLimit else { return .none }
    let delay = WindowResetDelay.wall(Self.windowResetDelay)
    return .run { send in
      try await clock.sleep(for: delay)
      await send(.renderedWindowSettled)
    }
    .cancellable(id: CancelID.windowReset, cancelInFlight: true)
  }

  /// Drops the in-flight read and its resync cue. A late response no longer
  /// matches `refresh` and is rejected as stale.
  func abandonRefresh(_ state: inout State) -> Effect<Action> {
    state.refresh = nil
    state.resync = nil
    return .merge(
      .cancel(id: CancelID.freshness),
      .cancel(id: CancelID.resyncDelay),
      .cancel(id: CancelID.resyncMinimum)
    )
  }

  /// Drops entries whose keys are no longer in `live`.
  static func prune<Value>(_ values: inout [String: Value], to live: Set<String>) {
    if values.keys.contains(where: { !live.contains($0) }) {
      values = values.filter { live.contains($0.key) }
    }
  }

  /// Bar drafts are keyed by request or "request/field" (`answerTarget`).
  static func pruneAnswerDrafts(_ drafts: inout [String: String], to live: Set<String>) {
    func isLive(_ key: String) -> Bool {
      live.contains(key) || key.firstIndex(of: "/").map { live.contains(String(key[..<$0])) } == true
    }
    if drafts.keys.contains(where: { !isLive($0) }) {
      drafts = drafts.filter { isLive($0.key) }
    }
  }

  /// A quick read never shows the cue; once shown it holds long enough to
  /// read as one breath rather than a flicker.
  static let resyncCueDelay: Duration = .milliseconds(350)
  static let resyncCueMinimum: Duration = .milliseconds(900)

  func beginResync(_ state: inout State, refreshID: Int) -> Effect<Action> {
    guard state.session != nil else { return .none }
    // A read starting while the title breathes keeps it breathing: it now
    // waits on this read, and its minimum still counts from when it showed.
    if var resync = state.resync, resync.isShown {
      resync.refreshID = refreshID
      resync.responseReceived = false
      state.resync = resync
      return .none
    }
    state.resync = .init(refreshID: refreshID)
    return .run { send in
      try await clock.sleep(for: Self.resyncCueDelay)
      await send(.resyncDelayElapsed(refreshID: refreshID))
    }
    .cancellable(id: CancelID.resyncDelay, cancelInFlight: true)
  }

  func settleResync(_ state: inout State, refreshID: Int) -> Effect<Action> {
    guard var resync = state.resync, resync.refreshID == refreshID else { return .none }
    if !resync.isShown || resync.minimumElapsed {
      state.resync = nil
      return .merge(.cancel(id: CancelID.resyncDelay), .cancel(id: CancelID.resyncMinimum))
    } else {
      resync.responseReceived = true
      state.resync = resync
      return .none
    }
  }
}
