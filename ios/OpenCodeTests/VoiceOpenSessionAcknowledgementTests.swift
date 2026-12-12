import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct VoiceOpenSessionAcknowledgementTests {
  let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  let call = ClientToolCall(connection: UUID(), id: .number(1), tool: .voiceOpenSession, sessionID: "ses_voice", targetSessionID: "ses_target", toolCallID: "tool_open")
  var ready: VoiceOpenSessionFeature.State {
    var state = VoiceOpenSessionFeature.State()
    state.environment.screen.live = true
    return state
  }
  var operation: VoiceOpenSessionFeature.Operation {
    .init(id: "tool_open", targetID: "ses_target", generation: 0, stage: .loading, waiters: [call])
  }

  @Test func wireRequestKeepsCallerSeparateFromDestination() {
    let wire = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"voice_open_session","arguments":{"session_id":"ses_target"},"_meta":{"ai.opencode/sessionID":"ses_voice"}}}"#
    var legacy = call
    legacy.toolCallID = nil
    #expect(ClientMcpProtocol.handle(wire, connection: call.connection, tools: [.voiceOpenSession]) == .call(legacy))
  }

  @Test func wireRequestPreservesTheServerToolIDForSSECorrelation() {
    let wire = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"voice_open_session","arguments":{"session_id":"ses_target","tool_call_id":"tool_open"},"_meta":{"ai.opencode/sessionID":"ses_voice"}}}"#
    #expect(ClientMcpProtocol.handle(wire, connection: call.connection, tools: [.voiceOpenSession]) == .call(call))
  }

  @Test(arguments: [404, 503])
  func lookupFailuresAreReturned(status: Int) async {
    let replies = LockIsolated<[ClientToolResult]>([])
    let error = OpenCodeClientError(message: "Lookup failed", statusCode: status)
    let result = status == 404 ? "not_found" : "failed"
    let store = TestStore(initialState: ready) { VoiceOpenSessionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.openCodeClient.getSession = { (_, _) async throws(OpenCodeClientError) in throw error }
      $0.clientTools.reply = { _, result in replies.withValue { $0.append(result) }; return true }
    }
    await store.send(.requested(call, server)) {
      $0.active = operation
      $0.records["tool_open"] = .init(owner: .mcp)
    }
    await store.receive(.loaded("tool_open", .failure(error))) {
      $0.active = nil
      $0.records["tool_open"]?.outcome = result
      $0.replies = [call]
    }
    await store.receive(.replied(call)) { $0.replies = [] }
    // Terminal failures also suppress future SSE replays for the same ID.
    await store.send(.fallback(toolID: "tool_open", targetID: "ses_target", server: server))
    await store.finish()
    #expect(replies.value == [.failure("{\"ok\":false,\"status\":\"\(result)\"}")])
  }

  @Test func missingNavigationTimesOutAndIgnoresLateLookup() async {
    let clock = TestClock()
    let target = OpenCodeSession(id: "ses_target", title: "Target", projectID: "other", directory: "/other", updatedAt: .distantPast)
    let store = TestStore(initialState: ready) { VoiceOpenSessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.getSession = { _, _ in target }
      $0.clientTools.reply = { _, _ in true }
    }
    await store.send(.requested(call, server)) {
      $0.active = operation
      $0.records["tool_open"] = .init(owner: .mcp)
    }
    await store.receive(.loaded("tool_open", .success(target))) { $0.active?.stage = .navigating }
    await store.receive(.delegate("tool_open", target))
    await clock.advance(by: .seconds(6))
    await store.receive(.timedOut("tool_open")) {
      $0.active = nil
      $0.records["tool_open"]?.outcome = "timed_out"
      $0.replies = [call]
    }
    await store.receive(.replied(call)) { $0.replies = [] }
    await store.send(.loaded("tool_open", .success(target)))
    await store.send(.fallback(toolID: "tool_open", targetID: target.id, server: server))
    await store.finish()
  }

  @Test func closedSocketCancelsLookupAndFinishesTheID() async {
    let cancelled = LockIsolated(false)
    let gate = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: ready) { VoiceOpenSessionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.openCodeClient.getSession = { (_, _) async throws(OpenCodeClientError) in
        await withTaskCancellationHandler {
          for await _ in gate.stream { break }
        } onCancel: { cancelled.setValue(true) }
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.clientTools.reply = { _, _ in true }
    }
    await store.send(.requested(call, server)) {
      $0.active = operation
      $0.records["tool_open"] = .init(owner: .mcp)
    }
    await store.send(.connectionClosed(call.connection)) {
      $0.active = nil
      $0.records["tool_open"]?.outcome = "cancelled"
      $0.replies = [call]
    }
    await store.receive(.replied(call)) { $0.replies = [] }
    await store.send(.fallback(toolID: "tool_open", targetID: "ses_target", server: server))
    await store.finish()
    #expect(cancelled.value)
    gate.continuation.finish()
  }

  @Test func navigationToolNeedsNoExperimentAndPinsBothReplySockets() {
    var app = AppFeature.State()
    let session = OpenCodeSession(id: "ses_current", title: "Current", projectID: "p", directory: "/current", updatedAt: .distantPast)
    app.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    app.home?.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesSessionDelegator = true
    voice.sessionDelegator.activeSessionID = "ses_voice"
    app.home?.sessionDetail?.voice = voice
    app.voiceDelegatorLocation = .init(sessionID: "ses_voice", directory: "/voice")
    let primary = ClientToolsTarget(server: server, directory: "/current", tools: [.voiceOpenSession])
    let delegator = ClientToolsTarget(server: server, directory: "/voice", tools: [.voiceOpenSession])
    #expect(app.clientTools.tools.isEmpty)
    #expect(app.clientToolsTarget == primary)
    #expect(app.delegatorClientToolsTarget == delegator)
    app.clientTools.target = primary
    app.delegatorClientTools.target = delegator
    app.voiceOpenSession.active = operation
    app.home?.sessionDetail?.voice?.target.directory = "/voice"
    #expect(app.clientToolsTarget == primary)
    #expect(app.delegatorClientToolsTarget == delegator)
    app.voiceOpenSession.active = nil
    app.voiceOpenSession.replies = [call]
    #expect(app.delegatorClientToolsTarget == delegator)
    app.voiceOpenSession.replies = []
    #expect(app.clientToolsTarget?.directory == "/voice")
    #expect(app.delegatorClientToolsTarget == nil)
  }
}
