import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

extension VoiceSessionDelegatorTests {
  /// Same response shape as the reported top-level, busy session in another
  /// project. Identifiers, title, model and directory are synthetic.
  nonisolated private static let openSessionPayload = #"""
    {"data":{"id":"ses_target","projectID":"project_other","agent":"build",
    "model":{"id":"model","providerID":"provider","variant":"high"},
    "cost":755.010638000001,"tokens":{"input":28073466,"output":2072070,
    "reasoning":782865,"cache":{"read":1127606976,"write":87903149}},
    "outcome":"succeeded","time":{"created":1790678006275,"updated":1793726943216,
    "busy":1793726904392,"idle":1793726879330,"viewed":1793554079330},
    "title":"Other Project","permissions":[{"action":"browser","resource":"*","effect":"allow"}],
    "location":{"directory":"/work/other-project"}}}
    """#

  @Test func openSessionLoadsAnotherProjectsBusySessionThroughTheLiveDecoder() async throws {
    let restore = preserveSettings(); defer { restore() }
    let fixture = WireFixture { _ in .json(status: 200, body: Self.openSessionPayload) }
    defer { fixture.close() }
    let payload = try JSONDecoder().decode(
      OpenCodeClient.DataPayload<OpenCodeClient.SessionPayload>.self,
      from: Data(Self.openSessionPayload.utf8)
    )
    let target = OpenCodeClient.session(from: payload.data)
    let call = ClientToolCall(connection: UUID(), id: .number(1), tool: .voiceOpenSession, sessionID: "ses_voice", targetSessionID: target.id)
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    var initial = VoiceOpenSessionFeature.State()
    initial.environment.screen.live = true
    let key = VoiceOpenSessionFeature.State.key(call)
    let store = TestStore(initialState: initial) { VoiceOpenSessionFeature() } withDependencies: {
      $0.openCodeClient.getSession = OpenCodeClient.liveValue.getSession
      $0.continuousClock = clock
      $0.clientTools.reply = { _, result in replies.withValue { $0.append(result) }; return true }
    }
    await store.send(.requested(call, fixture.server)) {
      $0.records[key] = .init(owner: .mcp)
      $0.active = .init(id: key, targetID: target.id, generation: 0, stage: .loading, waiters: [call])
    }
    await store.receive(.loaded(key, .success(target))) { $0.active?.stage = .navigating }
    await store.receive(.delegate(key, target))
    #expect(replies.value.isEmpty)
    await clock.advance(by: .seconds(6))
    await store.receive(.timedOut(key)) {
      $0.active = nil
      $0.records[key]?.outcome = "timed_out"
      $0.replies = [call]
    }
    await store.receive(.replied(call)) { $0.replies = [] }
    await store.finish()
    #expect(replies.value == [.failure("{\"ok\":false,\"status\":\"timed_out\"}")])
    #expect(fixture.requests.count == 1)
    #expect(fixture.requests.first?.route == "GET /api/session/ses_target")
    #expect(fixture.requests.first?.query == nil)
  }

  enum OpenStartingScreen: CaseIterable { case drawer, catchUp, subagent, call }

  @Test(arguments: OpenStartingScreen.allCases)
  func voiceOpenOutsideRecentsClosesTheDrawerAndKeepsTheCall(screen: OpenStartingScreen) async throws {
    try await withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      $0.date.now = Date(timeIntervalSince1970: 1_800_000_000)
    } operation: {
    let restore = preserveSettings(); defer { restore() }
    let payload = try JSONDecoder().decode(
      OpenCodeClient.DataPayload<OpenCodeClient.SessionPayload>.self,
      from: Data(Self.openSessionPayload.utf8)
    )
    let target = OpenCodeClient.session(from: payload.data)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: [target.id]))
    state.sessionDetail = state.makeDetail(for: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesSessionDelegator = true
    voice.sessionDelegator.activeSessionID = "ses_voice"
    state.sessionDetail?.voice = voice
    state.isDrawerOpen = screen == .drawer
    if screen == .catchUp { state.catchUp = .init(queue: [session.id], returnSessionID: session.id) }
    if screen == .subagent {
      var child = session
      child.id = "ses_child"
      child.parentID = session.id
      state.pushSubagent(child, now: Date(timeIntervalSince1970: 1_800_000_000))
    }
    let navigationID = state.sessionDetail?.navigationID
    let transcript = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_800_000_000)
      $0.openCodeClient.getSession = { _, _ in target }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.transcript = { _, _, _ in
        for await _ in transcript.stream { break }
        return []
      }
      $0.voiceCall.retarget = {}
      $0.voiceCall.updateInstructions = { _, _ in }
    }
    await store.send(.sessionDetail(.presented(.delegate(.openSession(target))))) {
      $0.clearSessionCovers(target.id)
      $0.sessions.insert(target, at: 0)
      $0.nextMoveReason = VoiceFeature.State.MoveReason.agentSwitched
      $0.drawerCloseRequests += 1
      // The synchronous sessionTapped effect writes these shared keys before
      // send returns; assert those writes as well as its queued value state.
      $0.$lastViewedSessionIDs.withLock { $0[self.server.persistenceID] = target.id }
      $0.$sessionReadDates.withLock { $0[store.state.sessionKey(target.id)] = target.updatedAt }
    }
    await store.receive(.sessionTapped(target.id)) {
      $0.leaveCatchUp()
      $0.$lastViewedSessionIDs.withLock { $0[self.server.persistenceID] = target.id }
      $0.markReadLocally(target)
      $0.selectedTranscriptFetch = .init(sessionID: target.id, transition: $0.detailGeneration)
    }
    await store.receive(.sessionNavigationReady(target.id)) {
      let readTarget = $0.sessions.first { $0.id == target.id }!
      $0.sessionDetail = $0.makeDetail(for: readTarget, externalTranscript: true, now: Date(timeIntervalSince1970: 1_800_000_000))
      let transition = $0.detailGeneration
      $0.selectedTranscriptFetch?.transition = transition
      $0.voiceCallActivity = .init(phase: .live, isMuted: false, startedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }
    await store.receive(.sessionDetail(.presented(.voice(.presented(.targetChanged)))))
    await store.receive(.viewAcknowledged(sessionID: target.id, idle: target.idleMilliseconds!))
    #expect(store.state.topDetail?.session?.id == target.id)
    #expect(store.state.sessionDetail?.navigationID == navigationID)
    #expect(store.state.sessionDetail?.voice?.phase == .live)
    #expect(store.state.sessionDetail?.voice?.target.sessionID == target.id)
    #expect(store.state.catchUp == nil)
    #expect(store.state.subagentStack.isEmpty)
    if screen == .drawer {
      await store.send(.sessionDrawerArrived(isOpen: false)) { $0.isDrawerOpen = false }
    }
    #expect(!store.state.isDrawerOpen)
    // End this test at the navigation boundary; cancel its external transcript read.
    await store.skipInFlightEffects()
    transcript.continuation.finish()
    }
  }
}
