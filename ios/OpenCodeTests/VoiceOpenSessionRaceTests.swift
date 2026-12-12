import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
@Suite(.serialized)
struct VoiceOpenSessionRaceTests {
  let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  let now = Date(timeIntervalSince1970: 1_800_000_000)
  var root: OpenCodeSession { session("ses_root", directory: "/root") }
  var target: OpenCodeSession { session("ses_target", directory: "/target") }
  var other: OpenCodeSession { session("ses_other", directory: "/other") }

  func session(_ id: String, directory: String) -> OpenCodeSession {
    .init(id: id, title: id, projectID: "p", directory: directory, updatedAt: .distantPast)
  }

  func initial(attached: Bool = false) -> AppFeature.State {
    var app = AppFeature.State()
    var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root, target, other], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: root, cachedItems: [], now: now)
    var voice = VoiceFeature.State(server: server, session: root)
    voice.phase = .live
    voice.usesSessionDelegator = true
    home.sessionDetail?.voice = voice
    app.home = home
    app.clientTools.target = app.clientToolsTarget
    app.clientTools.status = attached ? .attached : .connecting
    if attached { app.clientTools.connection = UUID() }
    return app
  }

  func sse(_ id: String = "tool_open") -> AppFeature.Action {
    .home(.sessionDetail(.presented(.voice(.presented(.sessionDelegatorReconciledTools([
      .init(id: id, name: "ios_voice_open_session", input: .object(["session_id": .string(target.id)]))
    ]))))))
  }

  func call(_ id: String = "tool_open") -> ClientToolCall {
    .init(connection: UUID(), id: .number(1), tool: .voiceOpenSession,
      sessionID: root.id, targetSessionID: target.id, toolCallID: id)
  }

  func configure(_ dependencies: inout DependencyValues) {
    dependencies.date.now = now
    dependencies.continuousClock = TestClock()
    dependencies.openCodeClient.transcript = { _, _, _ in [] }
    dependencies.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
    dependencies.openCodeClient.runningShells = { _, _ in [] }
    dependencies.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
    dependencies.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    dependencies.openCodeClient.pendingInputs = { _, _ in [] }
    dependencies.voiceCall.retarget = {}
    dependencies.voiceCall.updateInstructions = { _, _ in }
    dependencies.clientTools.connect = { _ in AsyncStream { $0.finish() } }
    dependencies.clientTools.reply = { _, _ in true }
  }

  // These app-level races assert navigation and transport outcomes, not the
  // unrelated Home/voice bookkeeping. The coordinator has exhaustive tests.
  @Test func timedOutMCPThenManualMoveNeverOpensALateSSELookup() async {
    await withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      let clock = TestClock()
      let gates = LockIsolated<[AsyncStream<Void>.Continuation]>([])
      let started = AsyncStream<Void>.makeStream()
      let target = target
      let call = call()
      var state = initial(attached: true)
      // A pushed child keeps the root's voice effect scope alive.
      let otherIndex = state.home!.sessions.firstIndex { $0.id == other.id }!
      state.home?.sessions[otherIndex].parentID = root.id
      let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
        configure(&$0)
        $0.continuousClock = clock
        $0.openCodeClient.getSession = { _, _ in
          let gate = AsyncStream<Void>.makeStream()
          gates.withValue { $0.append(gate.continuation) }
          started.continuation.yield(())
          for await _ in gate.stream { break }
          return target
        }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(sse())
      await store.send(.clientTools(.delegate(.toolCalled(call))))
      for await _ in started.stream { break }
      await clock.advance(by: .seconds(6))
      await store.receive(.voiceOpenSession(.replied(call)))
      await store.send(.home(.sessionTapped(other.id)))
      await store.receive(.home(.sessionDetail(.presented(.voice(.presented(.targetChanged))))))
      gates.withValue { $0.forEach { $0.finish() } }
      await store.finish()
      await store.skipReceivedActions(strict: false)
      #expect(store.state.home?.topDetail?.session?.id == other.id, "A terminal open must not steal the screen later")
      #expect(gates.value.count == 1, "Attached MCP owns the ID; SSE must not start a lookup")
    }
  }

  @Test func backgroundRefusalAlsoRefusesTheSSEPath() async {
    await withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      var state = initial()
      state.isInForeground = false
      let lookups = LockIsolated(0)
      let target = target
      let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
        configure(&$0)
        $0.openCodeClient.getSession = { _, _ in lookups.withValue { $0 += 1 }; return target }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(.clientTools(.delegate(.toolCalled(call()))))
      await store.send(sse())
      await store.finish()
      #expect(lookups.value == 0)
      #expect(store.state.home?.topDetail?.session?.id == root.id)
    }
  }

  @Test func SSEOpenPinsSocketsUntilTheDrawerArrives() async {
    await withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      var state = initial()
      state.home?.isDrawerOpen = true
      let original = state.clientToolsTarget
      let target = target
      let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
        configure(&$0)
        $0.continuousClock = TestClock()
        $0.openCodeClient.getSession = { _, _ in target }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(sse())
      await store.receive(.home(.sessionDetail(.presented(.voice(.presented(.targetChanged))))))
      #expect(store.state.home?.topDetail?.session?.id == target.id)
      #expect(store.state.clientToolsTarget == original, "SSE must retain the reply socket across directories")
      await store.send(.home(.sessionDrawerArrived(isOpen: false)))
      await store.finish()
    }
  }

  @Test func aManualMoveInvalidatesAnUnattachedSSELookup() async {
    await withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      let gate = AsyncStream<Void>.makeStream()
      let started = AsyncStream<Void>.makeStream()
      let target = target
      var state = initial()
      let index = state.home!.sessions.firstIndex { $0.id == other.id }!
      state.home?.sessions[index].parentID = root.id
      let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
        configure(&$0)
        $0.openCodeClient.getSession = { _, _ in
          started.continuation.yield(())
          for await _ in gate.stream { break }
          return target
        }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(sse())
      for await _ in started.stream { break }
      await store.send(.home(.sessionTapped(other.id)))
      await store.receive(.home(.sessionDetail(.presented(.voice(.presented(.targetChanged))))))
      gate.continuation.finish()
      await store.finish()
      await store.skipReceivedActions(strict: false)
      // Even a transport delivering a result after cancellation cannot reopen it.
      await store.send(.voiceOpenSession(.loaded("tool_open", .success(target))))
      #expect(store.state.home?.topDetail?.session?.id == other.id)
      #expect(store.state.voiceOpenSession.records["tool_open"]?.outcome == "cancelled")
    }
  }

  @Test(arguments: [false, true])
  func busyIsTerminalForBothTransports(sseFirst: Bool) async {
    await withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      let gate = AsyncStream<Void>.makeStream()
      let started = AsyncStream<Void>.makeStream()
      let lookups = LockIsolated(0)
      let replies = LockIsolated<[ClientToolResult]>([])
      let target = target
      let second = call("tool_busy")
      let store = TestStore(initialState: initial()) { AppFeature() } withDependencies: {
        configure(&$0)
        $0.openCodeClient.getSession = { _, _ in
          lookups.withValue { $0 += 1 }
          started.continuation.yield(())
          for await _ in gate.stream { break }
          return target
        }
        $0.clientTools.reply = { _, reply in replies.withValue { $0.append(reply) }; return true }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(sse())
      for await _ in started.stream { break }
      if sseFirst { await store.send(sse("tool_busy")) }
      await store.send(.clientTools(.delegate(.toolCalled(second))))
      await store.receive(.voiceOpenSession(.replied(second)))
      if !sseFirst { await store.send(sse("tool_busy")) }
      gate.continuation.finish()
      await store.finish()
      await store.skipReceivedActions(strict: false)
      #expect(lookups.value == 1)
      #expect(store.state.voiceOpenSession.records["tool_busy"]?.outcome == "busy")
      #expect(replies.value == [.failure("{\"ok\":false,\"status\":\"busy\"}")])
      #expect(store.state.home?.drawerCloseRequests == 1)
    }
  }

  @Test func MCPJoiningSSEKeepsBothSocketsUntilItsReplyIsSent() async {
    await withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      let lookup = AsyncStream<Void>.makeStream()
      let started = AsyncStream<Void>.makeStream()
      let replying = AsyncStream<Void>.makeStream()
      let replyGate = AsyncStream<Void>.makeStream()
      let lookups = LockIsolated(0)
      let target = session("ses_target", directory: "/voice")
      let call = call()
      var state = initial()
      let index = state.home!.sessions.firstIndex { $0.id == target.id }!
      state.home?.sessions[index] = target
      state.home?.sessionDetail?.voice?.sessionDelegator.activeSessionID = "ses_voice"
      state.voiceDelegatorLocation = .init(sessionID: "ses_voice", directory: "/voice")
      state.delegatorClientTools.target = state.delegatorClientToolsTarget
      let primary = state.clientToolsTarget
      let delegator = state.delegatorClientToolsTarget
      let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
        configure(&$0)
        $0.openCodeClient.getSession = { _, _ in
          lookups.withValue { $0 += 1 }
          started.continuation.yield(())
          for await _ in lookup.stream { break }
          return target
        }
        $0.clientTools.reply = { _, _ in
          replying.continuation.yield(())
          for await _ in replyGate.stream { break }
          return true
        }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(sse())
      for await _ in started.stream { break }
      await store.send(.delegatorClientTools(.delegate(.toolCalled(call))))
      lookup.continuation.finish()
      for await _ in replying.stream { break }
      await store.skipReceivedActions(strict: false)
      #expect(store.state.home?.topDetail?.session?.id == target.id)
      #expect(store.state.voiceOpenSession.records["tool_open"]?.owner == .sse)
      #expect(store.state.voiceOpenSession.records["tool_open"]?.outcome == "opened")
      #expect(store.state.clientToolsTarget == primary)
      #expect(store.state.delegatorClientToolsTarget == delegator)
      #expect(lookups.value == 1)
      replyGate.continuation.finish()
      await store.receive(.voiceOpenSession(.replied(call)))
      await store.finish()
      await store.skipReceivedActions(strict: false)
      #expect(!store.state.voiceOpenSession.inFlight)
      #expect(store.state.clientToolsTarget?.directory == "/voice")
      #expect(store.state.delegatorClientToolsTarget == nil)
    }
  }
}
