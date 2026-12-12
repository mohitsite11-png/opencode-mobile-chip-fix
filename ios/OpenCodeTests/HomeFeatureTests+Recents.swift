import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

private var openSession: OpenCodeSession {
  OpenCodeSession(id: "ses_open", title: "Open", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10))
}

private var newerSession: OpenCodeSession {
  OpenCodeSession(id: "ses_newer", title: "Newer", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 50))
}

extension HomeFeatureTests {
  @Test func sendingMovesTheSessionToTheTopOfRecentsBeforeTheServerCatchesUp() async {
    let store = recentsSendStore(now: Date(timeIntervalSince1970: 100))
    #expect(store.state.recentSessions.map(\.id) == [newerSession.id, openSession.id])

    await store.send(.sessionDetail(.presented(.sendTapped)))
    #expect(store.state.recentSessions.map(\.id) == [openSession.id, newerSession.id])
    #expect(!store.state.isUnread(store.state.sessions.first { $0.id == openSession.id }!), "The reader's own send is not unread")

    // A list fetched before the server recorded the send must not demote it.
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [newerSession, openSession], activeSessionIDs: [])))
    #expect(store.state.recentSessions.map(\.id) == [openSession.id, newerSession.id])

    // Once the server reports the send, the server wins again.
    var caughtUp = openSession
    caughtUp.updatedAt = Date(timeIntervalSince1970: 120)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [newerSession, caughtUp], activeSessionIDs: [])))
    #expect(store.state.sessions.first { $0.id == openSession.id }?.updatedAt == caughtUp.updatedAt)
    #expect(store.state.localActivity.isEmpty)
    await store.skipInFlightEffects()
  }

  /// Dictation's Send (and release-to-send) goes out through
  /// `deferredSendReady`, not `sendTapped`; a queued send through `queueTapped`.
  @Test(arguments: ["dictationSend", "dictationQueue", "queueTapped"])
  func everySendPathMovesTheSessionToTheTopOfRecents(_ path: String) async {
    let send: SessionFeature.Action = switch path {
    case "dictationSend": .deferredSendReady(.steer)
    case "dictationQueue": .deferredSendReady(.queue)
    default: .queueTapped
    }
    let store = recentsSendStore(now: Date(timeIntervalSince1970: 100))

    await store.send(.sessionDetail(.presented(send)))
    #expect(store.state.recentSessions.map(\.id) == [openSession.id, newerSession.id])
    await store.skipInFlightEffects()
  }

  @Test func serverTimeBehindAFastPhoneClockStillSettlesTheLocalSend() async {
    // The phone's clock runs an hour ahead of the server's.
    let store = recentsSendStore(now: Date(timeIntervalSince1970: 3_600))

    await store.send(.sessionDetail(.presented(.sendTapped)))
    #expect(store.state.recentSessions.map(\.id) == [openSession.id, newerSession.id])

    var caughtUp = openSession
    caughtUp.updatedAt = Date(timeIntervalSince1970: 60)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [newerSession, caughtUp], activeSessionIDs: [])))
    #expect(store.state.sessions.first { $0.id == openSession.id }?.updatedAt == caughtUp.updatedAt)
    #expect(store.state.localActivity.isEmpty)
    #expect(store.state.recentSessions.map(\.id) == [openSession.id, newerSession.id])
    await store.skipInFlightEffects()
  }

  /// `openSession` is on screen with a draft, behind `newerSession`.
  private func recentsSendStore(now: Date) -> TestStoreOf<HomeFeature> {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = openSession
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [newerSession, openSession], activeSessionIDs: []))
    state.sessionDetail = SessionFeature.State(server: server, session: openSession, cachedItems: [])
    state.sessionDetail?.draft = "Ship it"
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = now
      $0.uuid = .incrementing
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }
}
