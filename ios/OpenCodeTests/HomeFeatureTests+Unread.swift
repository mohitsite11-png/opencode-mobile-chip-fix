import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

/// Opening or marking a session read clears its unread indicator at once.
extension HomeFeatureTests {
  @Test
  func markReadClearsServerUnreadIndicatorBeforeReceiptCompletes() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(
      id: "ses_unread", title: "Unread", projectID: "p", directory: "/project",
      updatedAt: .now, idleMilliseconds: 2000, viewedMilliseconds: 1000
    )
    let state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
    }
    #expect(store.state.indicator(for: session) == .unread)
    await store.send(.markRead(session.id)) {
      $0.sessions[0].viewedMilliseconds = 2000
      $0.locallyViewedMilliseconds[session.id] = 2000
      $0.$sessionReadDates.withLock { $0[state.sessionKey(session.id)] = session.updatedAt }
      $0.setSeenWatermark(SessionSeenWatermark(itemID: nil, viewedMilliseconds: 2000), for: session.id)
    }
    #expect(store.state.indicator(for: store.state.sessions[0]) == .none)
    await store.finish()
  }

  @Test
  func openingSessionClearsUnreadInTheSelectionStep() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(
      id: "ses_open", title: "Open me", projectID: "p", directory: "/project",
      updatedAt: Date(timeIntervalSince1970: 10), idleMilliseconds: 2_000, viewedMilliseconds: 1_000
    )
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.transcriptCache[session.id] = []
    state.$manuallyUnreadSessionKeys.withLock { _ = $0.insert(state.sessionKey(session.id)) }
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
    }

    await store.send(.sessionTapped(session.id)) {
      $0.sessions[0].viewedMilliseconds = 2_000
      $0.locallyViewedMilliseconds[session.id] = 2_000
      $0.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = session.id }
      $0.$sessionReadDates.withLock { $0[state.sessionKey(session.id)] = session.updatedAt }
      $0.$manuallyUnreadSessionKeys.withLock { _ = $0.remove(state.sessionKey(session.id)) }
      $0.detailGeneration = 2
      $0.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [], navigationID: 2)
      $0.sessionDetail?.newMessagesBaseline = []
      $0.sessionDetail?.newMessagesUnread = true
    }
    #expect(store.state.indicator(for: store.state.sessions[0]) == .none)
    await store.finish()
  }
}
