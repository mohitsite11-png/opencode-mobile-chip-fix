import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// This phone's own read receipts (`POST /view`) and the `session.viewed`
/// echo the event stream drops: a receipt that can't echo any more never
/// swallows a desktop read at the same idle.
@MainActor
struct NewMessagesReceiptTests {
  private let items: [OpenCodeTranscriptItem] = [
    .userText(id: "u1", text: "u1"), .assistantMarkdown(id: "a1", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply a1")),
    .userText(id: "u2", text: "u2"), .assistantMarkdown(id: "a2", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply a2")),
  ]

  private func session(_ id: String, updated: TimeInterval) -> OpenCodeSession {
    .init(id: id, title: id, projectID: "project", directory: "/project", updatedAt: Date(timeIntervalSince1970: updated),
          idleMilliseconds: 2_000, viewedMilliseconds: 1_000)
  }

  nonisolated private static func viewedFrame(_ sessionID: String, idle: Int64) -> String {
    #"data: {"type":"session.viewed","data":{"sessionID":"\#(sessionID)","idle":\#(idle)}}"# + "\n\n"
  }

  /// A server whose `/view` answers `view` and whose event stream sends a
  /// `session.viewed` for `ses_target` at idle 2000, then ends.
  private func fixture(view: WireFixture.Reply) -> WireFixture {
    WireFixture(scheme: "http") { request in
      request.path.hasSuffix("/view") ? view : .json(status: 200, body: Self.viewedFrame("ses_target", idle: 2_000))
    }
  }

  /// One connection's events, as the client delivers them.
  private func streamedEvents(_ server: OpenCodeServer, receipts: SelfViewReceipts) async -> [OpenCodeServerEvent] {
    await withDependencies { $0.selfViewReceipts = receipts } operation: {
      var events: [OpenCodeServerEvent] = []
      do {
        for try await event in OpenCodeClient.liveValue.events(server) { events.append(event) }
      } catch { /* The stream ending is its expected terminal error. */ }
      return events
    }
  }

  private func store(server: OpenCodeServer, receipts: SelfViewReceipts) -> TestStoreOf<HomeFeature> {
    let current = session("ses_current", updated: 30), target = session("ses_target", updated: 20)
    var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [current, target], activeSessionIDs: []))
    home.transcriptCache = [current.id: [], target.id: items]
    home.unopenedSeen[target.id] = ["u1", "a1"]
    home.sessionDetail = home.makeDetail(for: current, cachedItems: [])
    let cached = self.items
    return TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.selfViewReceipts = receipts
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.uuid = .incrementing
      $0.openCodeClient.transcript = { _, _, _ in cached }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Missing", statusCode: 404) }
      $0.openCodeClient.getSession = { _, id in .init(id: id, title: id, projectID: "project", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10)) }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.contextUsage = { _, _ in .inconclusive }
      $0.openCodeClient.viewSession = OpenCodeClient.requestViewSession
    }
  }

  private func select(_ id: String, in state: inout HomeFeature.State) {
    let session = state.sessions.first { $0.id == id }!
    state.$lastViewedSessionIDs.withLock { $0[state.server.persistenceID] = session.id }
    state.markReadLocally(session)
    state.sessionDetail = state.makeDetail(for: session, cachedItems: items)
  }

  /// Opening sends a receipt that fails: nothing will echo, so the desktop's
  /// read at the same idle still clears New.
  @Test func aFailedReceiptLeavesADesktopReadAtTheSameIdleToClearNew() async {
    let receipts = SelfViewReceipts(), wire = fixture(view: .status(500))
    defer { wire.close() }
    let store = store(server: wire.server, receipts: receipts)
    await store.send(.sessionTapped("ses_target")) { self.select("ses_target", in: &$0) }
    await store.finish()
    #expect(store.state.sessionDetail?.newMessages == NewMessagesMark(itemID: "a2", lastItemID: "a2", generation: 1))
    #expect(receipts.pendingCount == 0)
    let events = await streamedEvents(wire.server, receipts: receipts)
    #expect(events == [.sessionViewChanged(sessionID: "ses_target", idle: 2_000)])
    await store.send(.serverEvent(.sessionViewChanged(sessionID: "ses_target", idle: 2_000))) { $0.clearUnseenBaseline(for: "ses_target") }
    #expect(store.state.sessionDetail?.newMessages == nil)
  }

  /// The receipt landed, then the stream reconnected: its echo went out on
  /// the stream that dropped, so a read on the new one is the desktop's.
  @Test func aReconnectDropsAnAnsweredReceiptSoTheNextReadClearsNew() async {
    let receipts = SelfViewReceipts(), wire = fixture(view: .status(204))
    defer { wire.close() }
    let store = store(server: wire.server, receipts: receipts)
    await store.send(.sessionTapped("ses_target")) { self.select("ses_target", in: &$0) }
    await store.receive(.viewAcknowledged(sessionID: "ses_target", idle: 2_000))
    #expect(store.state.sessionDetail?.newMessages == NewMessagesMark(itemID: "a2", lastItemID: "a2", generation: 1))
    #expect(receipts.pendingCount == 1)
    let events = await streamedEvents(wire.server, receipts: receipts)
    #expect(receipts.pendingCount == 0)
    #expect(events == [.sessionViewChanged(sessionID: "ses_target", idle: 2_000)])
    await store.send(.serverEvent(.sessionViewChanged(sessionID: "ses_target", idle: 2_000))) { $0.clearUnseenBaseline(for: "ses_target") }
    #expect(store.state.sessionDetail?.newMessages == nil)
  }

  /// A receipt still in flight when the stream connects echoes on it, and
  /// that echo is dropped.
  @Test func aReceiptInFlightAcrossAConnectStillSwallowsItsEcho() async {
    let receipts = SelfViewReceipts(), wire = fixture(view: .status(204))
    defer { wire.close() }
    _ = receipts.begin(serverID: wire.server.persistenceID, sessionID: "ses_target", idle: 2_000)
    #expect(await streamedEvents(wire.server, receipts: receipts) == [])
    #expect(receipts.pendingCount == 0)
  }

  @Test func receiptsMatchOnceExpireAfterTheirGraceAndStayPerServer() {
    let clock = LockIsolated(ContinuousClock.now)
    let receipts = SelfViewReceipts { clock.value }
    let answered = receipts.begin(serverID: "a", sessionID: "s", idle: 1)
    receipts.answered(answered)
    #expect(!receipts.consumeEcho(serverID: "b", sessionID: "s", idle: 1))
    #expect(!receipts.consumeEcho(serverID: "a", sessionID: "s", idle: 2))
    #expect(receipts.consumeEcho(serverID: "a", sessionID: "s", idle: 1))
    #expect(!receipts.consumeEcho(serverID: "a", sessionID: "s", idle: 1))

    receipts.answered(receipts.begin(serverID: "a", sessionID: "s", idle: 1))
    clock.withValue { $0 = $0.advanced(by: .milliseconds(600)) }
    #expect(!receipts.consumeEcho(serverID: "a", sessionID: "s", idle: 1))

    receipts.failed(receipts.begin(serverID: "a", sessionID: "s", idle: 1))
    #expect(!receipts.consumeEcho(serverID: "a", sessionID: "s", idle: 1))

    _ = receipts.begin(serverID: "a", sessionID: "inFlight", idle: 1)
    receipts.answered(receipts.begin(serverID: "a", sessionID: "answered", idle: 1))
    receipts.answered(receipts.begin(serverID: "b", sessionID: "answered", idle: 1))
    receipts.streamConnected(serverID: "a")
    #expect(receipts.pendingCount == 2)
    #expect(!receipts.consumeEcho(serverID: "a", sessionID: "answered", idle: 1))
    #expect(receipts.consumeEcho(serverID: "a", sessionID: "inFlight", idle: 1))
    #expect(receipts.consumeEcho(serverID: "b", sessionID: "answered", idle: 1))

    _ = receipts.begin(serverID: "a", sessionID: "lost", idle: 1)
    clock.withValue { $0 = $0.advanced(by: .seconds(11)) }
    #expect(receipts.pendingCount == 0)
  }
}
