import ComposableArchitecture
import Foundation

extension HomeFeature {
  func reduceCatchUp(into state: inout State, action: Action) -> Effect<Action> {
    switch action {
    case .catchUp(.tapped):
      let queue = state.catchUpSessions.map(\.id)
      guard !queue.isEmpty else { return .none }
      let detail = state.sessionDetail
      let returnSessionID = detail?.isDraft == false ? detail?.familyRootID : nil
      let returnComposerSessionID = detail?.isDraft == false && detail?.session?.id != returnSessionID
        ? detail?.session?.id
        : nil
      // Catch Up takes over an open drawer without it arriving shut.
      state.isDrawerOpen = false
      state.catchUp = CatchUp(
        queue: queue,
        returnSessionID: returnSessionID,
        returnComposerSessionID: returnComposerSessionID,
        returnComposer: detail?.sessionComposer ?? .init()
      )
      return .merge(
        .cancel(id: CancelID.selectedTranscript),
        openCatchUpCard(&state)
      )

    case let .catchUp(.cardDismissed(sessionID, disposition)):
      guard var catchUp = state.catchUp, catchUp.queue.first == sessionID,
            var session = state.sessions.first(where: { $0.id == sessionID }) else { return .none }
      // The card may have observed a newer idle watermark than the list.
      if let observed = state.sessionDetail?.session, observed.id == sessionID,
         (observed.idleMilliseconds ?? -1) > (session.idleMilliseconds ?? -1) {
        session.idleMilliseconds = observed.idleMilliseconds
      }
      catchUp.dismissFront(
        session: session,
        disposition: disposition,
        neededAttention: state.attentionSessionIDs.contains(sessionID)
      )
      state.catchUp = catchUp
      let seenBeforeCard = state.sessionDetail?.session?.id == sessionID ? state.sessionDetail?.catchUpOpeningSeen : nil
      let cancelBackground = openCatchUpCard(&state)
      // The card's flight plays its own haptic (CatchUpStackController).
      guard disposition == .markRead else {
        // Kept unread: what the card showed is still new next time.
        if let seenBeforeCard {
          state.sessionSnapshots[sessionID]?.seenItemIDs = seenBeforeCard
          if !seenBeforeCard.isEmpty { state.unopenedSeen[sessionID] = seenBeforeCard }
        }
        return cancelBackground
      }
      state.markReadLocally(session)
      state.clearUnseenBaseline(for: session.id)
      return .merge(cancelBackground, acknowledgeView(session, server: state.server))

    case .catchUp(.undoTapped):
      guard let card = state.catchUpState.consumeLastUndone() else { return .none }
      if card.disposition == .markRead, let session = state.sessions.first(where: { $0.id == card.sessionID }) {
        state.markUnreadLocally(session)
      }
      // A receipt still in flight would otherwise clear the restored unread.
      return .merge(
        openCatchUpCard(&state),
        .cancel(id: CancelID.viewReceipt(card.sessionID))
      )

    case .catchUp(.exitTapped):
      guard state.catchUpState.exitingStack != nil || state.catchUp != nil else { return .none }
      return handBackFromCatchUp(&state)

    case .catchUp(.finished):
      guard state.catchUpState.exitingStack != nil else { return .none }
      // A card kept unread or a request still waiting: Catch Up closes all
      // the same, but the row isn't all caught up. (State only: the child's
      // timer started in this same action; its guard keeps `.success` silent.)
      if !state.catchUpSessions.isEmpty { state.catchUpState.justFinished = false }
      return handBackFromCatchUp(&state)

    case .catchUp(.openTapped):
      guard let catchUp = state.catchUp, let detail = state.sessionDetail, let rootID = detail.familyRootID,
            catchUp.queue.first == rootID,
            var root = state.sessions.first(where: { $0.id == rootID }) else { return .none }
      // The card may have observed a newer idle watermark than the list.
      if let observed = detail.session?.id == rootID ? detail.session : detail.familySessions.first(where: { $0.id == rootID }),
          (observed.idleMilliseconds ?? -1) > (root.idleMilliseconds ?? -1) {
        root.idleMilliseconds = observed.idleMilliseconds
      }
      // The card already is the session: keep it, its draft, and any
      // subagent the reader opened, and let it read as any open session.
      state.leaveCatchUp()
      var receipts = [openViewedSession(root, cachedItems: nil, opensDetail: false, into: &state)]
      state.promoteCatchUpDetail()
      state.sessionDetail?.markViewed(root)
      // A subagent on screen reads too, as it would had it been picked.
      if let shown = detail.session, shown.id != rootID, let idle = shown.idleMilliseconds,
         idle > (shown.viewedMilliseconds ?? -1) {
        state.sessionDetail?.markViewed(shown)
        receipts.append(acknowledgeShownSubagent(shown.id, idle: idle, server: state.server))
      }
      return .merge(receipts)

    case .catchUp(.markAllReadTapped):
      // Waiting sessions keep their unread state as well as their request:
      // what led up to the question is still unseen.
      let status = state.statusSnapshot()
      let unread = state.sessions.filter { status.indicator(for: $0) == .unread }
      guard !unread.isEmpty else { return .none }
      haptics.play(.selection)
      return markReadTogether(unread, &state)

    case .catchUp(.markAllReceiptResponse):
      guard let resolved = state.catchUpState.consumeLastResolvedReceipt() else { return .none }
      if resolved.succeeded {
        state.noteViewAcknowledged(sessionID: resolved.sessionID, idle: resolved.backup.idle)
      } else {
        state.restoreRead(resolved.sessionID, from: resolved.backup)
        state.reconcileCatchUp()
      }
      return .none

    default:
      return .none
    }
  }

  /// Back to the drawer Catch Up was opened from (a sidebar returns on its own).
  private func handBackFromCatchUp(_ state: inout State) -> Effect<Action> {
    let previousID = state.sessionDetail?.session?.id
    state.returnFromCatchUp()
    if state.showsDrawerLabel { state.isDrawerOpen = true }
    guard let openedID = state.sessionDetail?.session?.id, openedID != previousID else { return .none }
    return cancelBackgroundTranscriptReads(&state, including: [openedID])
  }

  private func openCatchUpCard(_ state: inout State) -> Effect<Action> {
    guard state.openCatchUpCard() else { return .none }
    return cancelBackgroundTranscriptReads(&state, including: state.sessionDetail?.session.map { [$0.id] } ?? [])
  }
}
