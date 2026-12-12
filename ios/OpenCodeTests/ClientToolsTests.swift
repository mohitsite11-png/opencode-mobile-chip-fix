import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct ClientToolsTests {
  private let server = OpenCodeServer(url: "https://studio.example.ts.net:4096", username: "opencode", password: "pw")
  private var target: ClientToolsTarget { ClientToolsTarget(server: server, directory: "/work/app", tools: screen) }
  private let connection = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
  private let second = UUID(uuidString: "00000000-0000-0000-0000-000000000011")!
  private let third = UUID(uuidString: "00000000-0000-0000-0000-000000000021")!
  private let screen: Set<ClientTool> = [.voiceRequestScreen]
  private let session = OpenCodeSession(id: "ses_phone", title: "Phone tools", projectID: "proj", directory: "/work/app", updatedAt: Date(timeIntervalSince1970: 1_700_000_000))

  // MARK: Protocol

  @Test func handshakeEchoesTheServersVersionAndListsTheScreenRequest() throws {
    let initialize = #"{"method":"initialize","params":{"protocolVersion":"2025-06-18"},"jsonrpc":"2.0","id":0}"#
    guard case let .send(reply) = ClientMcpProtocol.handle(initialize, connection: connection, tools: screen) else {
      Issue.record("initialize must be answered")
      return
    }
    let result = try #require(try json(reply)["result"] as? [String: Any])
    #expect(result["protocolVersion"] as? String == "2025-06-18")
    #expect((result["serverInfo"] as? [String: Any])?["name"] as? String == "ios")

    #expect(ClientMcpProtocol.handle(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, connection: connection, tools: screen) == .attached)

    guard case let .send(list) = ClientMcpProtocol.handle(#"{"method":"tools/list","jsonrpc":"2.0","id":1}"#, connection: connection, tools: screen) else {
      Issue.record("tools/list must be answered")
      return
    }
    let tools = try #require((try json(list)["result"] as? [String: Any])?["tools"] as? [[String: Any]])
    #expect(tools.compactMap { $0["name"] as? String } == ["voice_request_screen"])
    let properties = (tools[0]["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]
    #expect((properties?["reason"] as? [String: Any])?["type"] as? String == "string")
  }

  @Test func toolCallsCarryTheCallingSessionAndReasonAndUnknownToolsAreRefusedOnTheSocket() throws {
    let call = #"{"method":"tools/call","params":{"name":"voice_request_screen","arguments":{"reason":"  To check the layout. "},"_meta":{"ai.opencode/sessionID":"ses_agent"}},"jsonrpc":"2.0","id":"7"}"#
    #expect(ClientMcpProtocol.handle(call, connection: connection, tools: screen) == .call(
      ClientToolCall(connection: connection, id: .string("7"), tool: .voiceRequestScreen, sessionID: "ses_agent", reason: "To check the layout.")
    ))
    let blank = #"{"method":"tools/call","params":{"name":"voice_request_screen","arguments":{"reason":" "}},"jsonrpc":"2.0","id":8}"#
    #expect(ClientMcpProtocol.handle(blank, connection: connection, tools: screen) == .call(
      ClientToolCall(connection: connection, id: .number(8), tool: .voiceRequestScreen)
    ))

    guard case let .send(refusal) = ClientMcpProtocol.handle(#"{"method":"tools/call","params":{"name":"screenshot"},"jsonrpc":"2.0","id":3}"#, connection: connection, tools: screen) else {
      Issue.record("an unknown tool must be refused")
      return
    }
    #expect((try json(refusal)["error"] as? [String: Any])?["code"] as? Int == -32602)
    guard case let .send(pong) = ClientMcpProtocol.handle(#"{"method":"ping","jsonrpc":"2.0","id":4}"#, connection: connection, tools: screen) else {
      Issue.record("ping must be answered")
      return
    }
    #expect(try json(pong)["id"] as? Int == 4)
    guard case let .send(unknown) = ClientMcpProtocol.handle(#"{"method":"resources/list","jsonrpc":"2.0","id":5}"#, connection: connection, tools: screen) else {
      Issue.record("an unknown method must be refused")
      return
    }
    #expect((try json(unknown)["error"] as? [String: Any])?["code"] as? Int == -32601)
    #expect(ClientMcpProtocol.handle("not json", connection: connection, tools: screen) == nil)
  }

  @Test func repliesCarryTextAndBase64Images() throws {
    let reply = ClientMcpProtocol.reply(id: .number(5), result: ClientToolResult(content: [.text("Screen"), .jpeg(Data([1, 2, 3]))]))
    let object = try json(reply)
    #expect(object["id"] as? Int == 5)
    let result = try #require(object["result"] as? [String: Any])
    #expect(result["isError"] as? Bool == false)
    let content = try #require(result["content"] as? [[String: Any]])
    #expect(content[0]["text"] as? String == "Screen")
    #expect(content[1]["type"] as? String == "image")
    #expect(content[1]["data"] as? String == Data([1, 2, 3]).base64EncodedString())
    #expect(content[1]["mimeType"] as? String == "image/jpeg")

    let refused = try json(ClientMcpProtocol.reply(id: .string("x"), result: .failure("No")))
    #expect((refused["result"] as? [String: Any])?["isError"] as? Bool == true)
  }

  @Test func theSocketRequestIsScopedToTheDirectoryAndAuthorized() throws {
    let request = try #require(ClientMcpProtocol.request(for: target))
    let url = try #require(request.url)
    let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
    #expect(components.scheme == "wss")
    #expect(components.path == "/api/experimental/client-mcp")
    #expect(components.queryItems == [
      URLQueryItem(name: "location[directory]", value: "/work/app"),
      URLQueryItem(name: "name", value: "ios"),
    ])
    #expect(request.value(forHTTPHeaderField: "Authorization") == server.basicAuthorization)

    let local = ClientToolsTarget(server: OpenCodeServer(url: "http://192.168.1.4:4096", username: "opencode", password: ""), directory: "/w", tools: screen)
    #expect(ClientMcpProtocol.request(for: local)?.url?.scheme == "ws")
  }

  // MARK: Reducer

  @Test func connectsReconnectsWithBackoffAndDisconnects() async {
    let clock = TestClock()
    let sockets = LockIsolated<[AsyncStream<ClientToolsEvent>.Continuation]>([])
    let store = TestStore(initialState: ClientToolsFeature.State(tools: screen)) { ClientToolsFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.clientTools.connect = { _ in
        let (stream, continuation) = AsyncStream<ClientToolsEvent>.makeStream()
        sockets.withValue { $0.append(continuation) }
        return stream
      }
    }

    await store.send(.targetChanged(target)) {
      $0.target = target
      $0.status = .connecting
    }
    await waitForSockets(sockets, count: 1)
    sockets.value[0].yield(.attached(connection: connection))
    await store.receive(.socket(.attached(connection: connection))) {
      $0.status = .attached
      $0.connection = connection
    }

    sockets.value[0].yield(.closed(connection: connection, reason: "close code 1006"))
    sockets.value[0].finish()
    await store.receive(.socket(.closed(connection: connection, reason: "close code 1006"))) {
      $0.status = .waiting
      $0.failures = 1
      $0.connection = nil
    }
    // What its calls showed goes with it.
    await store.receive(.delegate(.disconnected(connection: connection)))
    await clock.advance(by: .milliseconds(499))
    await clock.advance(by: .milliseconds(1))
    await store.receive(\.retryElapsed) { $0.status = .connecting }
    await waitForSockets(sockets, count: 2)

    // A second failure before any handshake backs off longer.
    sockets.value[1].yield(.closed(connection: second, reason: "HTTP 502"))
    sockets.value[1].finish()
    await store.receive(.socket(.closed(connection: second, reason: "HTTP 502"))) {
      $0.status = .waiting
      $0.failures = 2
    }
    await store.receive(.delegate(.disconnected(connection: second)))
    await clock.advance(by: .milliseconds(999))
    await clock.advance(by: .milliseconds(1))
    await store.receive(\.retryElapsed) { $0.status = .connecting }
    await waitForSockets(sockets, count: 3)
    sockets.value[2].yield(.attached(connection: third))
    await store.receive(.socket(.attached(connection: third))) {
      $0.status = .attached
      $0.failures = 0
      $0.connection = third
    }

    // The same target again keeps the socket, renamed or not; nil closes it.
    var renamed = target
    renamed.server.name = "Studio"
    await store.send(.targetChanged(renamed))
    await store.send(.targetChanged(nil)) {
      $0.target = nil
      $0.status = .idle
      $0.connection = nil
    }
    await store.receive(.delegate(.disconnected(connection: third)))
    await store.finish()
  }

  @Test func aServerWithoutTheRouteIsNotRetriedUntilTheServerChanges() async {
    let clock = TestClock()
    let sockets = LockIsolated<[AsyncStream<ClientToolsEvent>.Continuation]>([])
    let store = TestStore(initialState: ClientToolsFeature.State(tools: screen)) { ClientToolsFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.clientTools.connect = { _ in
        let (stream, continuation) = AsyncStream<ClientToolsEvent>.makeStream()
        sockets.withValue { $0.append(continuation) }
        return stream
      }
    }
    #expect(ClientMcpProtocol.permanentStatuses == [404, 405, 501])

    await store.send(.targetChanged(target)) {
      $0.target = self.target
      $0.status = .connecting
    }
    await waitForSockets(sockets, count: 1)
    sockets.value[0].yield(.unavailable(connection: connection, status: 404))
    sockets.value[0].finish()
    await store.receive(.socket(.unavailable(connection: connection, status: 404))) {
      $0.status = .unavailable
      $0.unavailableServer = self.server
    }
    await store.receive(.delegate(.disconnected(connection: connection)))
    // No backoff: nothing wakes to try again.
    await clock.advance(by: .seconds(60))
    #expect(sockets.value.count == 1)

    // Backgrounding and coming back (the target goes and returns), or a
    // different tool list, still finds the same server without the route.
    await store.send(.targetChanged(nil)) {
      $0.target = nil
      $0.status = .idle
    }
    await store.send(.targetChanged(target)) {
      $0.target = self.target
      $0.status = .unavailable
    }
    var more = target
    more.tools = [.voiceRequestScreen, .voiceOpenURL]
    await store.send(.targetChanged(more)) { $0.target = more }
    await clock.advance(by: .seconds(60))
    #expect(sockets.value.count == 1)

    // A changed server (here its password) tries again.
    var changed = target
    changed.server.password = "new"
    await store.send(.targetChanged(changed)) {
      $0.target = changed
      $0.status = .connecting
      $0.unavailableServer = nil
    }
    await waitForSockets(sockets, count: 2)
    await store.send(.targetChanged(nil)) {
      $0.target = nil
      $0.status = .idle
    }
    await store.finish()
  }

  @Test func backoffDoublesToAMinute() {
    #expect((0...9).map { ClientToolsFeature.backoff(after: $0) } == [
      .milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32),
      .seconds(60), .seconds(60), .seconds(60),
    ])
  }

  /// A long backoff mid-call doesn't hold the tools back once the network
  /// is back: a reroute redials at once and starts the backoff over.
  @Test func aRerouteWakesTheBackoffAndStartsItOver() async {
    let clock = TestClock()
    let sockets = LockIsolated<[AsyncStream<ClientToolsEvent>.Continuation]>([])
    let reroutes = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: ClientToolsFeature.State(tools: screen)) { ClientToolsFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.networkPath.reroutes = { reroutes.stream }
      $0.clientTools.connect = { _ in
        let (stream, continuation) = AsyncStream<ClientToolsEvent>.makeStream()
        sockets.withValue { $0.append(continuation) }
        return stream
      }
    }
    await store.send(.targetChanged(target)) {
      $0.target = target
      $0.status = .connecting
    }
    await waitForSockets(sockets, count: 1)
    // Six failures in: the next wait is a minute.
    for index in 0..<7 {
      sockets.value[index].yield(.closed(connection: connection, reason: "close code 1006"))
      await store.receive(.socket(.closed(connection: connection, reason: "close code 1006"))) {
        $0.status = .waiting
        $0.failures = index + 1
      }
      await store.receive(.delegate(.disconnected(connection: connection)))
      guard index < 6 else { break }
      await clock.advance(by: ClientToolsFeature.backoff(after: index))
      await store.receive(\.retryElapsed) { $0.status = .connecting }
      await waitForSockets(sockets, count: index + 2)
    }
    reroutes.continuation.yield()
    await store.receive(.rerouted) {
      $0.status = .connecting
      $0.failures = 0
    }
    await waitForSockets(sockets, count: 8)

    // A dial still in progress when the route changes starts over too.
    reroutes.continuation.yield()
    await store.receive(.rerouted)
    await waitForSockets(sockets, count: 9)
    await store.send(.targetChanged(nil)) {
      $0.target = nil
      $0.status = .idle
    }
    reroutes.continuation.finish()
    await store.finish()
  }

  /// The server answering REST says nothing about its client MCP route: it
  /// wakes one wait, then the backoff runs its course.
  @Test func aServerAnswerWakesOneWaitAndKeepsTheBackoff() async {
    let clock = TestClock()
    let sockets = LockIsolated<[AsyncStream<ClientToolsEvent>.Continuation]>([])
    let answers = LockIsolated<[CheckedContinuation<Void, Never>]>([])
    let store = TestStore(initialState: ClientToolsFeature.State(tools: screen)) { ClientToolsFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.networkPath.serverAnswered = { _ in
        await withCheckedContinuation { continuation in answers.withValue { $0.append(continuation) } }
      }
      $0.clientTools.connect = { _ in
        let (stream, continuation) = AsyncStream<ClientToolsEvent>.makeStream()
        sockets.withValue { $0.append(continuation) }
        return stream
      }
    }
    await store.send(.targetChanged(target)) {
      $0.target = target
      $0.status = .connecting
    }
    await waitForSockets(sockets, count: 1)
    sockets.value[0].yield(.closed(connection: connection, reason: "HTTP 502"))
    await store.receive(.socket(.closed(connection: connection, reason: "HTTP 502"))) {
      $0.status = .waiting
      $0.failures = 1
    }
    await store.receive(.delegate(.disconnected(connection: connection)))
    await waitForSockets(answers, count: 1)
    answers.withValue { $0.removeFirst().resume() }
    await store.receive(.serverAnswered) {
      $0.status = .connecting
      $0.answerWakeUsed = true
    }
    await waitForSockets(sockets, count: 2)
    sockets.value[1].yield(.closed(connection: second, reason: "HTTP 502"))
    await store.receive(.socket(.closed(connection: second, reason: "HTTP 502"))) {
      $0.status = .waiting
      $0.failures = 2
    }
    await store.receive(.delegate(.disconnected(connection: second)))
    // No second wake: it waits out its backoff (1 s).
    await clock.advance(by: .milliseconds(999))
    #expect(sockets.value.count == 2)
    await clock.advance(by: .milliseconds(1))
    await store.receive(\.retryElapsed) { $0.status = .connecting }
    await waitForSockets(sockets, count: 3)
    #expect(answers.value.isEmpty, "Not listening for answers again until attached")
    sockets.value[2].yield(.attached(connection: third))
    await store.receive(.socket(.attached(connection: third))) {
      $0.status = .attached
      $0.failures = 0
      $0.answerWakeUsed = false
      $0.connection = third
    }
    await store.send(.targetChanged(nil)) {
      $0.target = nil
      $0.status = .idle
      $0.connection = nil
    }
    await store.receive(.delegate(.disconnected(connection: third)))
    await store.finish()
  }

  // MARK: App

  @Test func theSocketOpensForACallAndClosesWhenItEnds() async {
    var state = AppFeature.State()
    state.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.home?.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    let sockets = LockIsolated<[ClientToolsTarget]>([])
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.haptics = .recording(LockIsolated([]))
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.uuid = .incrementing
      $0.continuousClock = TestClock()
      $0.clientTools.connect = { target in
        sockets.withValue { $0.append(target) }
        return AsyncStream { _ in }
      }
    }
    let tools: Set<ClientTool> = [.voiceOpenURL, .voicePlayAudio, .voiceAudioControl]

    // An open session, in the foreground or coming back to it, isn't a call:
    // every tool refuses without one, so nothing connects.
    await store.send(.clientTools(.toolsChanged(tools))) { $0.clientTools.tools = tools }
    await store.send(.foregroundChanged(false)) { $0.isInForeground = false }
    await store.send(.foregroundChanged(true)) { $0.isInForeground = true }
    #expect(sockets.value.isEmpty)

    // Starting a call runs the whole call machinery; only the socket is checked here.
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.home(.sessionDetail(.presented(.voiceTapped))))
    await store.receive(\.clientTools.targetChanged)
    let onCall = ClientToolsTarget(server: server, directory: session.directory, tools: tools)
    #expect(store.state.home?.sessionDetail?.voice?.phase.isTerminal == false)
    #expect(store.state.clientTools.target == onCall)
    #expect(store.state.clientTools.status == .connecting)
    for _ in 0..<1_000 where sockets.value.isEmpty { await Task.yield() }
    #expect(sockets.value == [onCall])

    await store.send(.home(.sessionDetail(.presented(.voice(.presented(.delegate(.ended)))))))
    await store.receive(\.clientTools.targetChanged)
    #expect(store.state.home?.sessionDetail?.voice == nil)
    #expect(store.state.clientTools.target == nil)
    #expect(store.state.clientTools.status == .idle)
    #expect(sockets.value == [onCall])
    await store.skipInFlightEffects(strict: false)
  }

  @Test func aRequestNobodyCanSeeIsRefusedAtOnce() async {
    var state = AppFeature.State()
    state.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.home?.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    state.home?.sessionDetail?.voice = voice
    state.home?.isDrawerOpen = true
    let replies = LockIsolated<[ClientToolResult]>([])
    let (events, continuation) = AsyncStream<ClientToolsEvent>.makeStream()
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.clientTools.connect = { _ in events }
      $0.clientTools.reply = { _, result in
        replies.withValue { $0.append(result) }
        return true
      }
    }

    await store.send(.clientTools(.toolsChanged(screen))) { $0.clientTools.tools = screen }
    await store.receive(\.clientTools.targetChanged) {
      $0.clientTools.target = self.target
      $0.clientTools.status = .connecting
    }

    // The drawer covers the call's composer.
    let covered = ClientToolCall(connection: connection, id: .number(1), tool: .voiceRequestScreen, sessionID: "ses_agent")
    continuation.yield(.call(covered))
    await store.receive(.clientTools(.socket(.call(covered)))) { $0.clientTools.connection = self.connection }
    await store.receive(.clientTools(.delegate(.toolCalled(covered))))
    await store.receive(.clientTools(.refuse(covered, VoiceScreenRequestFeature.Refusal.covered)))

    // In the background the call keeps the socket, but nobody sees a card.
    await store.send(.foregroundChanged(false)) { $0.isInForeground = false }
    await store.receive(\.home.sessionDetail.presented.voice.presented.appVisibilityChanged) {
      $0.home?.sessionDetail?.voice?.isAppVisible = false
    }
    let background = ClientToolCall(connection: connection, id: .number(2), tool: .voiceRequestScreen, sessionID: "ses_agent")
    continuation.yield(.call(background))
    await store.receive(.clientTools(.socket(.call(background))))
    await store.receive(.clientTools(.delegate(.toolCalled(background))))
    await store.receive(.clientTools(.refuse(background, VoiceScreenRequestFeature.Refusal.background)))
    #expect(store.state.home?.sessionDetail?.voice?.screenRequest.pending == nil)

    await store.send(.clientTools(.toolsChanged([]))) { $0.clientTools.tools = [] }
    await store.receive(\.clientTools.targetChanged) {
      $0.clientTools.target = nil
      $0.clientTools.status = .idle
      $0.clientTools.connection = nil
    }
    await store.receive(.clientTools(.delegate(.disconnected(connection: connection))))
    await store.receive(\.home.sessionDetail.presented.voice.presented.screenRequest.connectionClosed)
    await store.receive(\.home.sessionDetail.presented.voice.presented.openLink.connectionClosed)
    await store.finish()
    #expect(replies.value == [
      .failure(VoiceScreenRequestFeature.Refusal.covered),
      .failure(VoiceScreenRequestFeature.Refusal.background),
    ])
  }

  @Test func onlyAVisibleCallsComposerTakesARequest() {
    var state = AppFeature.State()
    state.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.home?.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    #expect(state.screenRequestRefusal == VoiceScreenRequestFeature.Refusal.noCall)
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    state.home?.sessionDetail?.voice = voice
    #expect(state.screenRequestRefusal == nil)

    var covered = state
    covered.home?.showSettings()
    #expect(covered.screenRequestRefusal == VoiceScreenRequestFeature.Refusal.covered)
    covered = state
    covered.isEditingServer = true
    #expect(covered.screenRequestRefusal == VoiceScreenRequestFeature.Refusal.covered)
    covered = state
    covered.home?.sessionDetail?.activePicker = .model
    #expect(covered.screenRequestRefusal == VoiceScreenRequestFeature.Refusal.covered)
    covered = state
    covered.isInForeground = false
    #expect(covered.screenRequestRefusal == VoiceScreenRequestFeature.Refusal.background)
  }

  @Test func aPushedSubagentTakesARequestUnlessSomethingIsOpenOnIt() {
    var state = AppFeature.State()
    state.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.home?.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    state.home?.sessionDetail?.voice = voice
    let child = OpenCodeSession(id: "ses_child", title: "Subagent", projectID: "proj", directory: "/work/app", updatedAt: session.updatedAt)
    var subagent = SessionFeature.State(server: server, session: child, cachedItems: [])

    // The call's card shows on the pushed subagent's screen.
    var pushed = state
    pushed.home?.subagentStack.append(subagent)
    #expect(pushed.screenRequestRefusal == nil)

    subagent.activePicker = .model
    pushed = state
    pushed.home?.subagentStack.append(subagent)
    #expect(pushed.screenRequestRefusal == VoiceScreenRequestFeature.Refusal.covered)
  }

  @Test func theOnCallSocketUsesHomesServer() {
    var state = AppFeature.State()
    state.clientTools.tools = screen
    state.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.home?.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    var stale = server
    stale.password = "old"
    var voice = VoiceFeature.State(server: stale, session: session)
    voice.phase = .live
    state.home?.sessionDetail?.voice = voice
    #expect(state.clientToolsTarget?.server.password == "pw")
  }

  // MARK: Transport

  @Test func everyCallGetsExactlyOneReply() async throws {
    let sockets = ClientMcpSockets()
    let sent = LockIsolated<[String]>([])
    await sockets.add(connection) { text in sent.withValue { $0.append(text) } }
    let first = ClientToolCall(connection: connection, id: .number(1), tool: .voiceRequestScreen)
    let unanswered = ClientToolCall(connection: connection, id: .number(2), tool: .voiceRequestScreen)
    await sockets.received(first)
    await sockets.received(unanswered)

    #expect(await sockets.reply(first, .failure("no")))
    #expect(await sockets.reply(first, .failure("again")) == false)
    // Closing refuses what's left, once; a late reply finds nothing.
    await sockets.close(connection, refusal: "gone")
    #expect(await sockets.reply(unanswered, .failure("late")) == false)
    await sockets.close(connection, refusal: "gone")

    let replies = try sent.value.map { try json($0) }
    #expect(replies.map { $0["id"] as? Int } == [1, 2])
    let texts = replies.compactMap { (($0["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String }
    #expect(texts == ["no", "gone"])
  }

  @Test func aDelegatorSessionElsewhereGetsItsOwnSocketForTheCall() async {
    let voiceSession = OpenCodeSession(id: "ses_voice", title: "Voice", projectID: "home", directory: "/work/home", updatedAt: session.updatedAt)
    var state = AppFeature.State()
    state.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.home?.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesSessionDelegator = true
    voice.sessionDelegator.activeSessionID = voiceSession.id
    state.home?.sessionDetail?.voice = voice
    state.home?.isDrawerOpen = true
    state.voiceDelegatorLocation = ClientToolsLocation(sessionID: voiceSession.id, directory: voiceSession.directory)
    let streams = LockIsolated<[String: AsyncStream<ClientToolsEvent>.Continuation]>([:])
    let replies = LockIsolated<[ClientToolResult]>([])
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, id in
        #expect(id == voiceSession.id)
        return voiceSession
      }
      $0.clientTools.connect = { target in
        let (events, continuation) = AsyncStream<ClientToolsEvent>.makeStream()
        streams.withValue { $0[target.directory] = continuation }
        return events
      }
      $0.clientTools.reply = { _, result in
        replies.withValue { $0.append(result) }
        return true
      }
    }
    let all = Set(ClientTool.allCases)
    let home = ClientToolsTarget(server: server, directory: voiceSession.directory, tools: all)

    await store.send(.clientTools(.toolsChanged(all))) { $0.clientTools.tools = all }
    await store.receive(\.clientTools.targetChanged) {
      $0.clientTools.target = ClientToolsTarget(server: self.server, directory: self.target.directory, tools: all)
      $0.clientTools.status = .connecting
    }
    await store.receive(\.delegatorClientTools.targetChanged) {
      $0.delegatorClientTools.target = home
      $0.delegatorClientTools.status = .connecting
    }

    // A call on the second socket takes the same path: the drawer covers it.
    for _ in 0..<1_000 where streams.value[home.directory] == nil { await Task.yield() }
    let call = ClientToolCall(connection: second, id: .number(4), tool: .voiceRequestScreen, sessionID: voiceSession.id)
    streams.value[home.directory]?.yield(.call(call))
    await store.receive(.delegatorClientTools(.socket(.call(call)))) { $0.delegatorClientTools.connection = self.second }
    await store.receive(.delegatorClientTools(.delegate(.toolCalled(call))))
    await store.receive(.delegatorClientTools(.refuse(call, VoiceScreenRequestFeature.Refusal.covered)))

    // The delegator plays audio on the call: its audio calls reach the call's
    // player whatever covers the screen, and are answered once.
    let control = ClientToolCall(connection: second, id: .number(5), tool: .voiceAudioControl, action: "pause")
    streams.value[home.directory]?.yield(.call(control))
    await store.receive(.delegatorClientTools(.socket(.call(control))))
    await store.receive(.delegatorClientTools(.delegate(.toolCalled(control))))
    await store.receive(\.home.sessionDetail.presented.voice.presented.callAudio.controlRequested)
    for _ in 0..<1_000 where replies.value.count < 2 { await Task.yield() }

    // Turning experiments off keeps navigation available during the call.
    await store.send(.clientTools(.toolsChanged([]))) {
      $0.clientTools.tools = []
    }
    await store.receive(\.clientTools.targetChanged) {
      $0.clientTools.target = ClientToolsTarget(server: self.server, directory: self.target.directory, tools: [.voiceOpenSession])
      $0.clientTools.status = .connecting
    }
    await store.receive(\.delegatorClientTools.targetChanged) {
      $0.delegatorClientTools.target = ClientToolsTarget(server: self.server, directory: voiceSession.directory, tools: [.voiceOpenSession])
      $0.delegatorClientTools.status = .connecting
      $0.delegatorClientTools.connection = nil
    }
    await store.receive(.delegatorClientTools(.delegate(.disconnected(connection: second))))
    await store.receive(\.home.sessionDetail.presented.voice.presented.screenRequest.connectionClosed)
    await store.receive(\.home.sessionDetail.presented.voice.presented.openLink.connectionClosed)
    // This test covers routing while the call lives; stop its two socket streams.
    await store.skipInFlightEffects()
    #expect(replies.value == [
      .failure(VoiceScreenRequestFeature.Refusal.covered),
      .failure(VoiceCallAudioFeature.Reply.nothingPlaying),
    ])
  }

  @Test func onlyADelegatorSessionInAnotherDirectoryIsLocated() {
    var state = AppFeature.State()
    state.clientTools.tools = screen
    state.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.home?.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesSessionDelegator = true
    voice.$voiceDelegatorChoice.withLock { $0 = .automaticSession }
    voice.$voiceDelegatorSessionIDs.withLock { $0 = [VoiceDelegatorWorkspace.serverID(server): "ses_voice"] }
    state.home?.sessionDetail?.voice = voice

    // Automatic: the remembered Voice session, before its first turn.
    #expect(state.voiceDelegatorSessionID == "ses_voice")
    #expect(state.delegatorClientToolsTarget == nil)
    state.voiceDelegatorLocation = ClientToolsLocation(sessionID: "ses_voice", directory: "/work/home")
    #expect(state.delegatorClientToolsTarget == ClientToolsTarget(server: server, directory: "/work/home", tools: screen.union([.voiceOpenSession])))
    // In the call's own directory the first socket already covers it.
    state.voiceDelegatorLocation = ClientToolsLocation(sessionID: "ses_voice", directory: "/work/app")
    #expect(state.delegatorClientToolsTarget == nil)

    var other = state
    other.home?.sessionDetail?.voice?.sessionDelegator.activeSessionID = session.id
    #expect(other.voiceDelegatorSessionID == nil)
    other = state
    other.home?.sessionDetail?.voice?.$voiceDelegatorChoice.withLock { $0 = .viewedSession }
    #expect(other.voiceDelegatorSessionID == nil)
    other = state
    other.home?.sessionDetail?.voice?.phase = .ended
    #expect(other.voiceDelegatorSessionID == nil)
    other = state
    other.home?.sessionDetail?.voice?.usesSessionDelegator = false
    #expect(other.voiceDelegatorSessionID == nil)
    other = state
    other.clientTools.tools = []
    #expect(other.voiceDelegatorSessionID == nil)
    voice.$voiceDelegatorChoice.withLock { $0 = .builtIn }
    voice.$voiceDelegatorSessionIDs.withLock { $0 = [:] }
  }

  @Test func nothingIsOfferedWhileTheExperimentIsOff() {
    var state = AppFeature.State()
    state.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.home?.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    state.home?.sessionDetail?.voice = voice
    #expect(state.clientToolsTarget == nil)
    state.clientTools.tools = screen
    #expect(state.clientToolsTarget == target)
    // Turning on another tool's experiment reconnects with both listed.
    state.clientTools.tools = [.voiceRequestScreen, .voicePlayAudio, .voiceAudioControl]
    #expect(state.clientToolsTarget?.tools == [.voiceRequestScreen, .voicePlayAudio, .voiceAudioControl])
  }

  @Test func audioToolsAreListedOnlyWhenOfferedAndCarryTheirArguments() throws {
    let audio: Set<ClientTool> = [.voicePlayAudio, .voiceAudioControl]
    guard case let .send(list) = ClientMcpProtocol.handle(#"{"method":"tools/list","jsonrpc":"2.0","id":1}"#, connection: connection, tools: audio) else {
      Issue.record("tools/list must be answered")
      return
    }
    let tools = try #require((try json(list)["result"] as? [String: Any])?["tools"] as? [[String: Any]])
    #expect(tools.compactMap { $0["name"] as? String } == ["voice_play_audio", "voice_audio_control"])
    #expect(tools.allSatisfy { ($0["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool == false })
    #expect((tools[0]["inputSchema"] as? [String: Any])?["required"] as? [String] == ["url"])

    let play = #"{"method":"tools/call","params":{"name":"voice_play_audio","arguments":{"url":" https://example.com/song.mp3 ","title":"Song"}},"jsonrpc":"2.0","id":2}"#
    #expect(ClientMcpProtocol.handle(play, connection: connection, tools: audio) == .call(
      ClientToolCall(connection: connection, id: .number(2), tool: .voicePlayAudio, url: "https://example.com/song.mp3", title: "Song")
    ))
    let control = #"{"method":"tools/call","params":{"name":"voice_audio_control","arguments":{"action":"pause"}},"jsonrpc":"2.0","id":3}"#
    #expect(ClientMcpProtocol.handle(control, connection: connection, tools: audio) == .call(
      ClientToolCall(connection: connection, id: .number(3), tool: .voiceAudioControl, action: "pause")
    ))
    // A tool whose experiment is off is unknown to the server.
    let screen = #"{"method":"tools/call","params":{"name":"voice_request_screen"},"jsonrpc":"2.0","id":4}"#
    guard case let .send(refusal) = ClientMcpProtocol.handle(screen, connection: connection, tools: audio) else {
      Issue.record("a tool not offered must be refused")
      return
    }
    #expect((try json(refusal)["error"] as? [String: Any])?["code"] as? Int == -32602)
  }

  private func json(_ text: String) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
  }

  private func waitForSockets<T: Sendable>(_ sockets: LockIsolated<[T]>, count: Int) async {
    for _ in 0..<1_000 where sockets.value.count < count { await Task.yield() }
    #expect(sockets.value.count == count)
  }
}
