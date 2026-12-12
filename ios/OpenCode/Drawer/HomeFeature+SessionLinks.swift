import ComposableArchitecture
import Foundation

/// Session IDs linked in transcripts (`SessionLink`): their titles come from
/// sessions already loaded (the list, the open families), then one cached
/// fetch per unknown ID, a few at a time and the rest queued. A tap opens the
/// session on this server; a subagent pushes over the screen on top.
extension HomeFeature {
  /// Lookups in flight at once; the rest wait in `linkedSessionQueue`.
  static let linkedSessionFetchLimit = 6

  func resolveSessionLinks(_ ids: [String], into state: inout State) -> Effect<Action> {
    var answers: [String: SessionLinkTarget] = [:]
    for id in ids {
      if let session = state.linkedSession(id) {
        answers[id] = SessionLinkTarget(session)
      } else if state.missingLinkedSessionIDs.contains(id) {
        answers[id] = .missing
      } else if !state.linkedSessionFetches.contains(id), !state.linkedSessionQueue.contains(id) {
        state.linkedSessionQueue.append(id)
      }
    }
    state.applySessionLinks(answers)
    return startLinkedSessionFetches(&state)
  }

  /// Starts queued lookups while fewer than the limit are in flight.
  private func startLinkedSessionFetches(_ state: inout State) -> Effect<Action> {
    var effects: [Effect<Action>] = []
    let server = state.server
    let client = openCodeClient
    while state.linkedSessionFetches.count < Self.linkedSessionFetchLimit, !state.linkedSessionQueue.isEmpty {
      let id = state.linkedSessionQueue.removeFirst()
      state.linkedSessionFetches.insert(id)
      effects.append(.run { send in
        do throws(OpenCodeClientError) {
          await send(.linkedSessionFetched(id, .success(try await client.getSession(server, id))))
        } catch {
          await send(.linkedSessionFetched(id, .failure(error)))
        }
      })
    }
    return .merge(effects)
  }

  func openSessionLink(_ id: String, into state: inout State) -> Effect<Action> {
    if let session = state.linkedSession(id) {
      state.pendingLinkedSessionOpen = nil
      return .merge(.cancel(id: CancelID.linkedSessionOpen), openLinkedSession(session, into: &state))
    }
    state.pendingLinkedSessionOpen = PendingLinkedSessionOpen(id: id, screen: state.linkScreen)
    let server = state.server
    let client = openCodeClient
    return .run { send in
      do throws(OpenCodeClientError) {
        await send(.linkedSessionOpened(id, .success(try await client.getSession(server, id))))
      } catch {
        await send(.linkedSessionOpened(id, .failure(error)))
      }
    }
    .cancellable(id: CancelID.linkedSessionOpen, cancelInFlight: true)
  }

  func reduceSessionLinks(into state: inout State, action: Action) -> Effect<Action> {
    switch action {
    case let .linkedSessionFetched(id, result):
      state.linkedSessionFetches.remove(id)
      learnLinkedSession(id, result, into: &state)
      return startLinkedSessionFetches(&state)

    case let .linkedSessionOpened(id, result):
      learnLinkedSession(id, result, into: &state)
      // Only the latest tap, and only while its screen is still on top: a
      // person who moved on isn't taken somewhere they no longer are.
      guard let pending = state.pendingLinkedSessionOpen, pending.id == id else { return .none }
      state.pendingLinkedSessionOpen = nil
      guard pending.screen == state.linkScreen else { return .none }
      guard case let .success(session) = result, session.id == id else {
        haptics.play(.error)
        return .none
      }
      return openLinkedSession(session, into: &state)

    default:
      return .none
    }
  }

  private func learnLinkedSession(_ id: String, _ result: Result<OpenCodeSession, OpenCodeClientError>, into state: inout State) {
    switch result {
    case let .success(session) where session.id == id:
      state.linkedSessions[id] = session
      state.applySessionLinks([id: SessionLinkTarget(session)])
    case let .failure(error) where error.statusCode == 404:
      state.missingLinkedSessionIDs.insert(id)
      state.applySessionLinks([id: .missing])
    default:
      // Unreachable or odd: screens forget they asked, so the next look asks again.
      state.forgetSessionLinks([id])
    }
  }

  private func openLinkedSession(_ session: OpenCodeSession, into state: inout State) -> Effect<Action> {
    guard state.topDetail?.session?.id != session.id else { return .none }
    if session.parentID != nil {
      return reduceSessionDetail(into: &state, action: .delegate(.openSubagent(session)))
    }
    if !state.sessions.contains(where: { $0.id == session.id }) {
      state.sessions.insert(session, at: 0)
    }
    state.nextMoveReason = "a session link was tapped"
    return .send(.sessionTapped(session.id))
  }
}

/// A tapped session link waiting on its lookup (`HomeFeature.State.pendingLinkedSessionOpen`).
nonisolated struct PendingLinkedSessionOpen: Equatable, Sendable {
  /// The screen on top when it was tapped.
  struct Screen: Equatable, Sendable {
    var sessionID: String?
    var navigationID: Int
    var visit: Int
    var depth: Int
  }

  var id: String
  var screen: Screen?
}

extension HomeFeature.State {
  /// The screen on top, as a tapped link remembers it.
  var linkScreen: PendingLinkedSessionOpen.Screen? {
    topDetail.map {
      .init(sessionID: $0.session?.id, navigationID: $0.navigationID, visit: $0.visit, depth: subagentStack.count)
    }
  }

  /// A session already at hand: the list, a lookup, or an open screen's family.
  func linkedSession(_ id: String) -> OpenCodeSession? {
    if let session = sessions.first(where: { $0.id == id }) ?? linkedSessions[id] { return session }
    for screen in [sessionDetail].compactMap({ $0 }) + subagentStack {
      if let session = screen.session?.id == id ? screen.session : screen.familySessions.first(where: { $0.id == id }) {
        return session
      }
    }
    return nil
  }

  /// Hands each open screen the answers for IDs it asked about.
  mutating func applySessionLinks(_ targets: [String: SessionLinkTarget]) {
    guard !targets.isEmpty else { return }
    sessionDetail?.applySessionLinks(targets)
    for id in subagentStack.ids {
      subagentStack[id: id]?.applySessionLinks(targets)
    }
  }

  /// A lookup that failed: screens still waiting on it may ask again.
  mutating func forgetSessionLinks(_ ids: [String]) {
    sessionDetail?.forgetSessionLinks(ids)
    for id in subagentStack.ids {
      subagentStack[id: id]?.forgetSessionLinks(ids)
    }
  }
}
