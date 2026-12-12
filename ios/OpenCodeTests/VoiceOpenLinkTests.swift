import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct VoiceOpenLinkTests {
  private let connection = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
  private let second = UUID(uuidString: "00000000-0000-0000-0000-000000000013")!
  private let uber = URL(string: "https://m.uber.com/ul/?action=setPickup&pickup=my_location")!
  private var call: ClientToolCall {
    ClientToolCall(connection: connection, id: .number(1), tool: .voiceOpenURL, sessionID: "ses_voice", url: uber.absoluteString, title: "Uber")
  }

  private func makeStore(
    _ clock: TestClock<Duration>,
    replies: LockIsolated<[ClientToolResult]>,
    haptics: LockIsolated<[String]>,
    opened: LockIsolated<[URL]> = LockIsolated([]),
    opens: Bool = true
  ) -> TestStoreOf<VoiceOpenLinkFeature> {
    TestStore(initialState: VoiceOpenLinkFeature.State()) { VoiceOpenLinkFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.haptics = .recording(haptics)
      $0.openURL = OpenURLEffect { url in
        opened.withValue { $0.append(url) }
        return opens
      }
      $0.clientTools.reply = { _, result in
        replies.withValue { $0.append(result) }
        return true
      }
    }
  }

  // MARK: Feature

  @Test func openHandsTheLinkToTheSystemAndSaysItOpened() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let opened = LockIsolated<[URL]>([])
    let store = makeStore(clock, replies: replies, haptics: haptics, opened: opened)

    await store.send(.requested(call)) { $0.pending = call }
    await store.send(.openTapped) { $0.pending = nil }
    // The minute's timer went with the card.
    await clock.advance(by: .seconds(60))
    await store.finish()

    #expect(haptics.value == ["tap"])
    #expect(opened.value == [uber])
    #expect(replies.value == [ClientToolResult(content: [.text("Opened Uber (m.uber.com) on the user's phone.")])])
  }

  @Test func aLinkNothingOpensSaysSo() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let opened = LockIsolated<[URL]>([])
    let store = makeStore(clock, replies: replies, haptics: haptics, opened: opened, opens: false)
    var app = call
    app.url = "priority-pass://lounges"
    app.title = nil

    await store.send(.requested(app)) { $0.pending = app }
    await store.send(.openTapped) { $0.pending = nil }
    await store.finish()

    #expect(opened.value == [URL(string: "priority-pass://lounges")!])
    #expect(replies.value == [.failure(VoiceOpenLinkFeature.Refusal.failed)])
  }

  @Test func notNowRefusesWithoutOpening() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let opened = LockIsolated<[URL]>([])
    let store = makeStore(clock, replies: replies, haptics: haptics, opened: opened)

    await store.send(.requested(call)) { $0.pending = call }
    await store.send(.notNowTapped) { $0.pending = nil }
    await clock.advance(by: .seconds(60))
    await store.finish()

    #expect(haptics.value == ["cancel"])
    #expect(opened.value.isEmpty)
    #expect(replies.value == [.failure(VoiceOpenLinkFeature.Refusal.declined)])
  }

  @Test func noAnswerWithinAMinuteTimesOut() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let opened = LockIsolated<[URL]>([])
    let store = makeStore(clock, replies: replies, haptics: haptics, opened: opened)

    await store.send(.requested(call)) { $0.pending = call }
    await clock.advance(by: .seconds(59))
    #expect(replies.value.isEmpty)
    await clock.advance(by: .seconds(1))
    await store.receive(.timedOut) { $0.pending = nil }
    // A late tap on a card that's gone opens nothing.
    await store.send(.openTapped)
    await store.finish()

    #expect(haptics.value.isEmpty)
    #expect(opened.value.isEmpty)
    #expect(replies.value == [.failure(VoiceOpenLinkFeature.Refusal.timedOut)])
  }

  @Test func theCallEndingRefusesTheLink() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let store = makeStore(clock, replies: replies, haptics: haptics)

    await store.send(.requested(call)) { $0.pending = call }
    await store.send(.callEnded) { $0.pending = nil }
    await clock.advance(by: .seconds(60))
    await store.finish()

    #expect(replies.value == [.failure(VoiceOpenLinkFeature.Refusal.callEnded)])
  }

  @Test func theSocketClosingTakesTheCardWithoutAReply() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let store = makeStore(clock, replies: replies, haptics: haptics)

    await store.send(.requested(call)) { $0.pending = call }
    // Another socket closing leaves it.
    await store.send(.connectionClosed(second))
    await store.send(.connectionClosed(connection)) { $0.pending = nil }
    await clock.advance(by: .seconds(60))
    await store.finish()

    #expect(replies.value.isEmpty)
  }

  @Test func aSecondRequestOrABadLinkIsRefusedWithoutACard() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let store = makeStore(clock, replies: replies, haptics: haptics)
    var bad = call
    bad.id = .number(3)
    bad.url = "javascript:alert(1)"
    await store.send(.requested(bad))

    var next = call
    next.id = .number(2)
    await store.send(.requested(call)) { $0.pending = call }
    await store.send(.requested(next))
    await store.send(.callEnded) { $0.pending = nil }
    await store.finish()

    #expect(replies.value == [
      .failure(VoiceOpenLinkFeature.Refusal.scheme("javascript")),
      .failure(VoiceOpenLinkFeature.Refusal.busy),
      .failure(VoiceOpenLinkFeature.Refusal.callEnded),
    ])
  }

  @Test func onlyHttpsAndAppLinksAreOpened() {
    func check(_ url: String?) -> Result<URL, VoiceOpenLinkFeature.Failure> {
      VoiceOpenLinkFeature.link(for: ClientToolCall(connection: connection, id: .number(1), tool: .voiceOpenURL, url: url))
    }
    #expect(check("https://m.uber.com/ul/?action=setPickup") == .success(URL(string: "https://m.uber.com/ul/?action=setPickup")!))
    #expect(check("HTTPS://www.avianca.com/en/") == .success(URL(string: "HTTPS://www.avianca.com/en/")!))
    #expect(check("uber://?action=setPickup") == .success(URL(string: "uber://?action=setPickup")!))
    #expect(check("priority-pass://lounges") == .success(URL(string: "priority-pass://lounges")!))
    for scheme in ["javascript", "file", "data", "tel", "sms", "facetime", "mailto", "http", "shortcuts", "opencode", "itms-services"] {
      #expect(check("\(scheme)://x/y") == .failure(.init(VoiceOpenLinkFeature.Refusal.scheme(scheme))), "\(scheme)")
    }
    #expect(check("TEL:+15551234567") == .failure(.init(VoiceOpenLinkFeature.Refusal.scheme("tel"))))
    #expect(check(nil) == .failure(.init(VoiceOpenLinkFeature.Refusal.missing)))
    #expect(check("m.uber.com/ul") == .failure(.init(VoiceOpenLinkFeature.Refusal.invalid)))
    #expect(check("https:///nohost") == .failure(.init(VoiceOpenLinkFeature.Refusal.invalid)))
    #expect(check("not a link") == .failure(.init(VoiceOpenLinkFeature.Refusal.invalid)))
  }

  @Test func theCardNamesWhatItOpensAndWhere() {
    #expect(VoiceOpenLinkFeature.cardTitle("Uber") == "Open Uber?")
    #expect(VoiceOpenLinkFeature.cardTitle("Open Uber?") == "Open Uber?")
    #expect(VoiceOpenLinkFeature.cardTitle(nil) == "Open Link?")
    #expect(VoiceOpenLinkFeature.displayHost(uber) == "m.uber.com")
    #expect(VoiceOpenLinkFeature.displayHost(URL(string: "priority-pass://lounges")!) == "lounges")
    #expect(VoiceOpenLinkFeature.displayHost(URL(string: "uber:?action=x")!) == "uber")
  }

  // MARK: App

  private let server = OpenCodeServer(url: "https://studio.example.ts.net:4096", username: "opencode", password: "pw")
  private let session = OpenCodeSession(id: "ses_phone", title: "Phone tools", projectID: "proj", directory: "/work/app", updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
  private let voiceSession = OpenCodeSession(id: "ses_voice", title: "Voice", projectID: "home", directory: "/work/home", updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
  private let both: Set<ClientTool> = [.voiceRequestScreen, .voiceOpenURL]
  private let links: Set<ClientTool> = [.voiceOpenURL]

  private func liveCallState(delegatorElsewhere: Bool = false) -> AppFeature.State {
    var state = AppFeature.State()
    state.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.home?.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    if delegatorElsewhere {
      voice.usesSessionDelegator = true
      voice.sessionDelegator.activeSessionID = voiceSession.id
    }
    state.home?.sessionDetail?.voice = voice
    return state
  }

  @Test func bothSocketsOfferTheLinkAndPutItOnTheCallsCard() async {
    let clock = TestClock()
    let streams = LockIsolated<[String: AsyncStream<ClientToolsEvent>.Continuation]>([:])
    let replies = LockIsolated<[ClientToolResult]>([])
    let opened = LockIsolated<[URL]>([])
    let voiceSession = voiceSession
    var initial = liveCallState(delegatorElsewhere: true)
    initial.voiceDelegatorLocation = .init(sessionID: voiceSession.id, directory: voiceSession.directory)
    let store = TestStore(initialState: initial) { AppFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.getSession = { _, _ in voiceSession }
      $0.openURL = OpenURLEffect { url in
        opened.withValue { $0.append(url) }
        return true
      }
      $0.clientTools.connect = { target in
        #expect(target.tools == [.voiceOpenURL, .voiceOpenSession] || target.tools == [.voiceOpenSession])
        let (events, continuation) = AsyncStream<ClientToolsEvent>.makeStream()
        streams.withValue { $0[target.directory] = continuation }
        return events
      }
      $0.clientTools.reply = { _, result in
        replies.withValue { $0.append(result) }
        return true
      }
    }
    let callTarget = ClientToolsTarget(server: server, directory: session.directory, tools: links.union([.voiceOpenSession]))
    let home = ClientToolsTarget(server: server, directory: voiceSession.directory, tools: links.union([.voiceOpenSession]))

    await store.send(.clientTools(.toolsChanged(links))) { $0.clientTools.tools = self.links }
    await store.receive(\.clientTools.targetChanged) {
      $0.clientTools.target = callTarget
      $0.clientTools.status = .connecting
    }
    await store.receive(\.delegatorClientTools.targetChanged) {
      $0.delegatorClientTools.target = home
      $0.delegatorClientTools.status = .connecting
    }
    for _ in 0..<1_000 where streams.value.count < 2 { await Task.yield() }

    // The call's own socket: Open.
    let first = call
    streams.value[session.directory]?.yield(.call(first))
    await store.receive(.clientTools(.socket(.call(first)))) { $0.clientTools.connection = self.connection }
    await store.receive(.clientTools(.delegate(.toolCalled(first))))
    await store.receive(\.home.sessionDetail.presented.voice.presented.openLink.requested) {
      $0.home?.sessionDetail?.voice?.openLink.pending = first
      $0.home?.sessionDetail?.voice?.floatingStage.isHeld = true
    }
    await store.send(.home(.sessionDetail(.presented(.voice(.presented(.openLink(.openTapped))))))) {
      $0.home?.sessionDetail?.voice?.openLink.pending = nil
      $0.home?.sessionDetail?.voice?.floatingStage.isHeld = false
    }

    // The delegator's socket in ~/code/home: Not Now.
    var fromHome = call
    fromHome.connection = second
    fromHome.id = .number(2)
    fromHome.url = "https://www.avianca.com/en/"
    fromHome.title = nil
    streams.value[voiceSession.directory]?.yield(.call(fromHome))
    await store.receive(.delegatorClientTools(.socket(.call(fromHome)))) { $0.delegatorClientTools.connection = self.second }
    await store.receive(.delegatorClientTools(.delegate(.toolCalled(fromHome))))
    await store.receive(\.home.sessionDetail.presented.voice.presented.openLink.requested) {
      $0.home?.sessionDetail?.voice?.openLink.pending = fromHome
      $0.home?.sessionDetail?.voice?.floatingStage.isHeld = true
    }
    await store.send(.home(.sessionDetail(.presented(.voice(.presented(.openLink(.notNowTapped))))))) {
      $0.home?.sessionDetail?.voice?.openLink.pending = nil
      $0.home?.sessionDetail?.voice?.floatingStage.isHeld = false
    }

    // Turning off links retains the call's navigation sockets.
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.clientTools(.toolsChanged([])))
    await store.skipReceivedActions()
    await store.skipInFlightEffects()
    #expect(store.state.clientTools.target?.tools == [.voiceOpenSession])
    #expect(store.state.delegatorClientTools.target?.tools == [.voiceOpenSession])

    #expect(opened.value == [uber])
    #expect(replies.value == [
      ClientToolResult(content: [.text("Opened Uber (m.uber.com) on the user's phone.")]),
      .failure(VoiceOpenLinkFeature.Refusal.declined),
    ])
  }

  @Test func aBackgroundedPhoneOrABadLinkIsRefusedAtOnce() async {
    let replies = LockIsolated<[ClientToolResult]>([])
    let (events, continuation) = AsyncStream<ClientToolsEvent>.makeStream()
    let store = TestStore(initialState: liveCallState()) { AppFeature() } withDependencies: {
      $0.openURL = OpenURLEffect { _ in
        Issue.record("Nothing opens without a tap")
        return false
      }
      $0.clientTools.connect = { _ in events }
      $0.clientTools.reply = { _, result in
        replies.withValue { $0.append(result) }
        return true
      }
    }

    await store.send(.clientTools(.toolsChanged(both))) { $0.clientTools.tools = self.both }
    await store.receive(\.clientTools.targetChanged) {
      $0.clientTools.target = ClientToolsTarget(server: self.server, directory: "/work/app", tools: self.both)
      $0.clientTools.status = .connecting
    }

    // A bad scheme is refused for what it is, even with the card free.
    var bad = call
    bad.url = "tel:+15551234567"
    continuation.yield(.call(bad))
    await store.receive(.clientTools(.socket(.call(bad)))) { $0.clientTools.connection = self.connection }
    await store.receive(.clientTools(.delegate(.toolCalled(bad))))
    await store.receive(.clientTools(.refuse(bad, VoiceOpenLinkFeature.Refusal.scheme("tel"))))

    // Locked or backgrounded: iOS opens nothing, so it's refused now.
    await store.send(.foregroundChanged(false)) { $0.isInForeground = false }
    await store.receive(\.home.sessionDetail.presented.voice.presented.appVisibilityChanged) {
      $0.home?.sessionDetail?.voice?.isAppVisible = false
    }
    var background = call
    background.id = .number(2)
    continuation.yield(.call(background))
    await store.receive(.clientTools(.socket(.call(background))))
    await store.receive(.clientTools(.delegate(.toolCalled(background))))
    await store.receive(.clientTools(.refuse(background, VoiceOpenLinkFeature.Refusal.background)))
    #expect(store.state.home?.sessionDetail?.voice?.openLink.pending == nil)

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
      .failure(VoiceOpenLinkFeature.Refusal.scheme("tel")),
      .failure("The phone isn’t showing OpenCode, so I couldn’t open it. Text the link instead."),
    ])
  }

  @Test func aLinkWaitsForNoOtherCardAndNeedsALiveCall() {
    var state = liveCallState()
    #expect(state.openLinkRefusal == nil)
    state.home?.sessionDetail?.voice?.screenRequest.pending = ClientToolCall(connection: connection, id: .number(9), tool: .voiceRequestScreen)
    #expect(state.openLinkRefusal == VoiceOpenLinkFeature.Refusal.busy)
    state.home?.sessionDetail?.voice?.screenRequest.pending = nil
    state.home?.sessionDetail?.voice?.openLink.pending = call
    #expect(state.screenRequestRefusal == VoiceScreenRequestFeature.Refusal.otherRequest)

    var covered = liveCallState()
    covered.home?.isDrawerOpen = true
    #expect(covered.openLinkRefusal == VoiceOpenLinkFeature.Refusal.covered)
    var ended = liveCallState()
    ended.home?.sessionDetail?.voice?.phase = .ended
    #expect(ended.openLinkRefusal == VoiceOpenLinkFeature.Refusal.noCall)
  }

  // MARK: Protocol

  @Test func theSocketListsOnlyWhatsOnAndParsesTheLink() throws {
    func list(_ tools: Set<ClientTool>) throws -> [String] {
      guard case let .send(text) = ClientMcpProtocol.handle(#"{"method":"tools/list","jsonrpc":"2.0","id":1}"#, connection: connection, tools: tools) else {
        Issue.record("tools/list must be answered")
        return []
      }
      let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
      let listed = try #require((object["result"] as? [String: Any])?["tools"] as? [[String: Any]])
      if let open = listed.first(where: { $0["name"] as? String == "voice_open_url" }) {
        #expect((open["inputSchema"] as? [String: Any])?["required"] as? [String] == ["url"])
        #expect((open["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool == false)
      }
      return listed.compactMap { $0["name"] as? String }
    }
    #expect(try list(both) == ["voice_request_screen", "voice_open_url"])
    #expect(try list(links) == ["voice_open_url"])

    let text = #"{"method":"tools/call","params":{"name":"voice_open_url","arguments":{"url":" https://m.uber.com/ul/ ","title":"Uber"},"_meta":{"ai.opencode/sessionID":"ses_agent"}},"jsonrpc":"2.0","id":5}"#
    #expect(ClientMcpProtocol.handle(text, connection: connection, tools: links) == .call(
      ClientToolCall(connection: connection, id: .number(5), tool: .voiceOpenURL, sessionID: "ses_agent", url: "https://m.uber.com/ul/", title: "Uber")
    ))
    // A tool whose experiment is off is unknown to the socket.
    guard case .send = ClientMcpProtocol.handle(text, connection: connection, tools: [.voiceRequestScreen]) else {
      Issue.record("an unoffered tool must be refused on the socket")
      return
    }
  }
}

extension VoiceFeatureTests {
  private var linkCall: ClientToolCall {
    ClientToolCall(connection: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!, id: .number(1), tool: .voiceOpenURL, sessionID: "ses_voice", url: "https://m.uber.com/ul/", title: "Uber")
  }

  @Test func endingTheCallRefusesItsLinkAndReleasesTheOrb() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let (store, _) = await startExhaustiveCall {
      $0.continuousClock = clock
      $0.clientTools.reply = { _, result in
        replies.withValue { $0.append(result) }
        return true
      }
    }
    await store.send(.openLink(.requested(linkCall))) {
      $0.openLink.pending = self.linkCall
      $0.floatingStage.isHeld = true
    }
    await hangUp(store) {
      $0.openLink.pending = nil
      $0.floatingStage.isHeld = false
    }
    await store.receive(\.delegate.ended)
    await store.finish()
    #expect(replies.value == [.failure(VoiceOpenLinkFeature.Refusal.callEnded)])
  }
}
