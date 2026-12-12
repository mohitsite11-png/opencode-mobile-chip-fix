import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A voice call waits on the delegator's tools and its reply watch, so their
/// network work has one latency budget: optional steps are bounded, required
/// ones share the request policy's window once, and a reply wait's loop is
/// its only retry layer.
@MainActor
struct VoiceLatencyBudgetTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let ear = OpenCodeSession(id: "ses_ear", title: "Fix the earpiece routing", projectID: "ios", directory: "/Users/kit/opencode-ios", updatedAt: Date(timeIntervalSince1970: 400))
  private let docs = OpenCodeSession(id: "ses_docs", title: "Docs refresh", projectID: "web", directory: "/Users/kit/website", updatedAt: Date(timeIntervalSince1970: 200))
  /// Short slices so a test that hits one finishes quickly.
  private let quick = VoiceDelegatorWorkspace.Latency(total: .seconds(30), optional: .milliseconds(200), upload: .milliseconds(200))

  nonisolated private static func hang() async { try? await Task.sleep(for: .seconds(60)) }

  private func workspace(
    _ client: OpenCodeClient,
    viewing: OpenCodeSession? = nil,
    draftModel: OpenCodeModelRef? = nil,
    viewingModel: OpenCodeModelRef? = nil,
    board: VoiceSessionBoard? = nil,
    callLog: VoiceCallLog? = nil,
    latency: VoiceDelegatorWorkspace.Latency? = nil,
    server: OpenCodeServer? = nil,
    effects: VoiceDelegatorWorkspace.Effects = .init(open: { _ in }, explained: { _ in }, note: { _ in })
  ) -> VoiceDelegatorWorkspace {
    VoiceDelegatorWorkspace(
      client: client,
      start: .init(
        server: server ?? self.server,
        viewing: viewing,
        draftDirectory: "/Users/kit/opencode-ios",
        draftModel: draftModel,
        viewingModel: viewingModel,
        transcriptDelta: [],
        explained: [],
        board: { board },
        callLogSnapshot: { callLog },
        latency: latency ?? quick
      ),
      effects: effects
    )
  }

  private func object(_ workspace: VoiceDelegatorWorkspace, _ name: String, _ arguments: String) async throws -> [String: Any] {
    let output = await workspace.run(.init(callID: "c", name: name, arguments: arguments))
    return try #require((try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any], "\(output)")
  }

  private func elapsed(_ work: () async throws -> Void) async rethrows -> Duration {
    let clock = ContinuousClock()
    let start = clock.now
    try await work()
    return start.duration(to: clock.now)
  }

  // MARK: search_sessions

  @Test func drawerMatchesDontWaitForAHangingServerSearch() async throws {
    var client = OpenCodeClient.testValue
    client.searchSessions = { _, _, _ in await Self.hang(); return [] }
    let board = VoiceSessionBoard(serverID: server.persistenceID, sessions: [ear, docs], busyIDs: [], attentionIDs: [], unreadIDs: [], pinnedIDs: [], attentionDirectories: [], isLive: true, attentionKnown: true)
    let tools = workspace(client, board: board)
    var output = ""
    let took = await elapsed { output = await tools.run(.init(callID: "c", name: "search_sessions", arguments: #"{"query":"earpiece"}"#)) }
    #expect(output.contains(ear.id))
    #expect(took < .seconds(2), "Took \(took): the server's search is extra once the drawer matched")
  }

  @Test func withoutDrawerMatchesBothQueriesShareOneBudget() async throws {
    // The phrase finds nothing after 28 s of the 30 s budget; its fallback
    // term gets the 2 s left (two tries), not a fresh window (five).
    let clock = ScriptedClock()
    let fallbacks = LockIsolated(0)
    let fixture = WireFixture { request in
      guard request.path == "/api/session" else { return .status(404) }
      if request.queryValue("search") == "the earpiece routing" {
        clock.advance(by: .seconds(28))
        return .json(status: 200, body: #"{"data":[]}"#)
      }
      fallbacks.withValue { $0 += 1 }
      return .failure(.networkConnectionLost)
    }
    defer { fixture.close() }
    let board = VoiceSessionBoard(serverID: fixture.server.persistenceID, sessions: [docs], busyIDs: [], attentionIDs: [], unreadIDs: [], pinnedIDs: [], attentionDirectories: [], isLive: true, attentionKnown: true)
    let tools = workspace(.liveValue, board: board, latency: .standard, server: fixture.server)
    let output = await NetworkRetry.$policy.withValue(.request) {
      await NetworkRetry.$clock.withValue(clock) {
        await NetworkRetry.$environment.withValue(.online(unit: 1)) {
          await tools.run(.init(callID: "c", name: "search_sessions", arguments: #"{"query":"the earpiece routing"}"#))
        }
      }
    }
    #expect(output.contains("Couldn’t search sessions"))
    #expect(fallbacks.value == 2)
  }

  // MARK: create_session

  @Test func aChosenModelThatCouldntBeSetIsReportedNotSkipped() async throws {
    var client = OpenCodeClient.testValue
    client.createSession = { _, directory, id in OpenCodeSession(id: "ses_new", title: "New", projectID: "p", directory: directory, updatedAt: .distantPast) }
    client.switchModel = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "The server returned HTTP 500.", statusCode: 500) }
    client.getSession = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "unused") }
    let opus = OpenCodeModelRef(id: "claude-opus-4-6", providerID: "anthropic", variant: "max")
    let result = try await object(workspace(client, draftModel: opus), "create_session", #"{"directory":"/Users/kit/opencode-ios"}"#)
    #expect(result["created"] as? String == "ses_new")
    #expect((result["model_error"] as? String)?.contains("model couldn’t be set") == true)
  }

  @Test func optionalStepsAroundACreateAreBounded() async throws {
    // The server's default model needs a catalog read, and the fresh read
    // of the new session hangs too. Neither holds it up.
    let switched = LockIsolated(0)
    var client = OpenCodeClient.testValue
    client.modelCatalog = { _, _ in await Self.hang(); return OpenCodeModelCatalog(models: [], defaultModel: nil) }
    client.createSession = { _, directory, _ in OpenCodeSession(id: "ses_new", title: "New", projectID: "p", directory: directory, updatedAt: .distantPast) }
    client.switchModel = { _, _, _ in switched.withValue { $0 += 1 } }
    client.getSession = { _, _ throws(OpenCodeClientError) in await Self.hang(); throw OpenCodeClientError(message: "hung") }
    var result: [String: Any] = [:]
    let took = try await elapsed {
      result = try await object(workspace(client, viewing: docs), "create_session", #"{"directory":"/Users/kit/website"}"#)
    }
    #expect(result["created"] as? String == "ses_new")
    #expect(result["model_error"] == nil)
    #expect(switched.value == 0, "No model was known in time; the server's default stands")
    #expect(took < .seconds(2), "Took \(took)")
  }

  @Test func aCreateAndItsModelShareOneBudget() async throws {
    // Creating takes 24.75 s of the 30 s budget (one 12 s timeout, a 0.75 s
    // wait, then 12 s to succeed): the chosen model gets what's left, 5.25 s,
    // so two tries, not the five a fresh window allows.
    let clock = ScriptedClock()
    let creates = LockIsolated(0)
    let models = LockIsolated(0)
    let fixture = WireFixture { request in
      switch request.route {
      case "POST /api/session":
        clock.advance(by: .seconds(12))
        return creates.withValue { $0 += 1; return $0 } == 1
          ? .failure(.timedOut)
          : .json(status: 200, body: #"{"data":{"id":"ses_new","title":"New","projectID":"p","location":{"directory":"/p"},"time":{"created":1,"updated":2}}}"#)
      case "POST /api/session/ses_new/model":
        models.withValue { $0 += 1 }
        clock.advance(by: .seconds(4))
        return .failure(.timedOut)
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }
    let opus = OpenCodeModelRef(id: "claude-opus-4-6", providerID: "anthropic", variant: "max")
    let tools = workspace(.liveValue, draftModel: opus, latency: .standard, server: fixture.server)
    let output = await NetworkRetry.$policy.withValue(.request) {
      await NetworkRetry.$clock.withValue(clock) {
        await NetworkRetry.$environment.withValue(.online(unit: 0.5)) {
          await tools.run(.init(callID: "c", name: "create_session", arguments: #"{"directory":"/p"}"#))
        }
      }
    }
    let result = try #require((try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any], "\(output)")
    #expect(result["created"] as? String == "ses_new")
    #expect(result["model_error"] != nil)
    #expect(creates.value == 2)
    #expect(models.value == 2)
  }

  @Test func aRefusedChosenModelSendsNothingAndKeepsThePick() async throws {
    let calls = LockIsolated<[String]>([])
    let opened = LockIsolated<[OpenCodeSession]>([])
    var client = OpenCodeClient.testValue
    client.createSession = { _, directory, _ in OpenCodeSession(id: "ses_new", title: "New", projectID: "p", directory: directory, updatedAt: .distantPast) }
    client.switchModel = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Unknown model", statusCode: 400) }
    client.getSession = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "unused") }
    client.sendDeliveredPrompt = { _, id, _, _ in calls.withValue { $0.append("prompt \(id)") }; return "msg_1" }
    let opus = OpenCodeModelRef(id: "claude-opus-4-6", providerID: "anthropic", variant: "max")
    let effects = VoiceDelegatorWorkspace.Effects(
      open: { session in opened.withValue { $0.append(session) } },
      keptPick: { id, ref in calls.withValue { $0.append("kept \(id) \(ref.id)") } },
      explained: { _ in },
      note: { _ in }
    )
    let tools = workspace(client, draftModel: opus, effects: effects)
    let result = try await object(tools, "create_session", #"{"directory":"/Users/kit/opencode-ios","text":"Fix the earpiece"}"#)
    #expect(result["created"] as? String == "ses_new")
    #expect((result["model_error"] as? String)?.contains("nothing was sent") == true)
    #expect(opened.value.map(\.id) == ["ses_new"])
    #expect(calls.value == ["kept ses_new claude-opus-4-6"], "No prompt on the server's default model")
  }

  @Test func aSetModelShowsOnTheOpenedSessionWithoutAFreshRead() async throws {
    let opened = LockIsolated<[OpenCodeSession]>([])
    var client = OpenCodeClient.testValue
    client.createSession = { _, directory, _ in OpenCodeSession(id: "ses_new", title: "New", projectID: "p", directory: directory, updatedAt: .distantPast) }
    client.switchModel = { _, _, _ in }
    client.getSession = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    let opus = OpenCodeModelRef(id: "claude-opus-4-6", providerID: "anthropic", variant: "max")
    let effects = VoiceDelegatorWorkspace.Effects(open: { session in opened.withValue { $0.append(session) } }, explained: { _ in }, note: { _ in })
    _ = try await object(workspace(client, draftModel: opus, effects: effects), "create_session", #"{"directory":"/Users/kit/opencode-ios"}"#)
    #expect(opened.value.first?.model == opus)
  }

  @Test func aPickAppliedBeforeASendSharesTheToolsBudget() async throws {
    // The screen's pick takes 28 s of the 30 s budget: the prompt gets the
    // 2 s left (two tries), not a fresh window (five).
    let clock = ScriptedClock()
    let prompts = LockIsolated(0)
    let fixture = WireFixture { request in
      switch request.route {
      case "POST /api/session/ses_ear/model":
        clock.advance(by: .seconds(28))
        return .status(204)
      case "POST /api/session/ses_ear/prompt":
        prompts.withValue { $0 += 1 }
        return .failure(.networkConnectionLost)
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }
    let opus = OpenCodeModelRef(id: "claude-opus-4-6", providerID: "anthropic", variant: "max")
    let applied = LockIsolated(0)
    let effects = VoiceDelegatorWorkspace.Effects(open: { _ in }, appliedPick: { _, _ in applied.withValue { $0 += 1 } }, explained: { _ in }, note: { _ in })
    let tools = workspace(.liveValue, viewing: ear, viewingModel: opus, latency: .standard, server: fixture.server, effects: effects)
    let output = await NetworkRetry.$policy.withValue(.request) {
      await NetworkRetry.$clock.withValue(clock) {
        await NetworkRetry.$environment.withValue(.online(unit: 1)) {
          await tools.run(.init(callID: "c", name: "send_message", arguments: #"{"text":"Fix it"}"#))
        }
      }
    }
    #expect(output.contains("error"))
    #expect(prompts.value == 2)
    #expect(applied.value == 0, "No prompt carried it, so the pick still waits")
  }

  @Test func aRefusedPickFailsTheSendAndSaysWhy() async throws {
    let prompts = LockIsolated(0)
    var client = OpenCodeClient.testValue
    client.switchModel = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Unknown model", statusCode: 400) }
    client.sendDeliveredPrompt = { _, _, _, _ in prompts.withValue { $0 += 1 }; return "msg_1" }
    client.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    let opus = OpenCodeModelRef(id: "claude-opus-4-6", providerID: "anthropic", variant: "max")
    let result = try await object(workspace(client, viewing: ear, viewingModel: opus), "send_message", #"{"text":"Fix it"}"#)
    #expect(result["error"] as? String == "Couldn’t switch model: Unknown model")
    #expect(prompts.value == 0)
  }

  @Test func aDelegationsModelAndPromptShareOneBudget() async throws {
    // Realtime: the same budget for the pick and the prompt it goes with.
    let clock = ScriptedClock()
    let prompts = LockIsolated(0)
    let fixture = WireFixture { request in
      switch request.route {
      case "POST /api/session/ses_ear/model":
        clock.advance(by: .seconds(28))
        return .status(204)
      case "POST /api/session/ses_ear/prompt":
        prompts.withValue { $0 += 1 }
        return .failure(.networkConnectionLost)
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }
    let opus = OpenCodeModelRef(id: "claude-opus-4-6", providerID: "anthropic", variant: "max")
    let target = VoiceWorkTarget(server: fixture.server, sessionID: "ses_ear", directory: "/p", model: opus)
    await #expect(throws: OpenCodeClientError.self) {
      try await withDependencies { $0.openCodeClient = .liveValue } operation: {
        try await NetworkRetry.$policy.withValue(.request) {
          try await NetworkRetry.$clock.withValue(clock) {
            try await NetworkRetry.$environment.withValue(.online(unit: 1)) {
              _ = try await VoiceWorkClient.liveValue.submit(target, "Fix it")
            }
          }
        }
      }
    }
    #expect(prompts.value == 2)
  }

  // MARK: Riding out a drop (OC-236)

  /// The tool under the shared policy, on a scripted clock with fixed jitter.
  private func riding(_ tools: VoiceDelegatorWorkspace, _ name: String, _ arguments: String, clock: ScriptedClock = ScriptedClock()) async -> String {
    await NetworkRetry.$policy.withValue(.request) {
      await NetworkRetry.$clock.withValue(clock) {
        await NetworkRetry.$environment.withValue(.online(unit: 1)) {
          await tools.run(.init(callID: "c", name: name, arguments: arguments))
        }
      }
    }
  }

  nonisolated private static let earSession = #"{"data":{"id":"ses_ear","title":"Fix the earpiece routing","projectID":"ios","location":{"directory":"/p"},"time":{"created":1,"updated":2}}}"#

  @Test func aSendRidesOutADroppedConnectionUnderOneID() async throws {
    // Kit's call: the link to the Mac dropped as the delegator sent. The
    // prompt goes again under the same ID once the connection is back.
    let prompts = LockIsolated(0)
    let fixture = WireFixture { request in
      switch request.route {
      case "POST /api/session/ses_ear/background": return .status(204)
      case "POST /api/session/ses_ear/prompt":
        return prompts.withValue { $0 += 1; return $0 } == 1 ? .failure(.networkConnectionLost) : .json(status: 200, body: #"{"data":{}}"#)
      default: return .status(404)
      }
    }
    defer { fixture.close() }
    let output = await riding(workspace(.liveValue, viewing: ear, latency: .standard, server: fixture.server), "send_message", #"{"text":"Fix it"}"#)
    let result = try #require((try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any], "\(output)")
    let sentIDs = try fixture.requests.filter { $0.route.hasSuffix("/prompt") }.map { try #require($0.json()["id"] as? String) }
    #expect(sentIDs.count == 2)
    #expect(Set(sentIDs).count == 1, "One ID, which the server admits once")
    #expect(result["message_id"] as? String == sentIDs.first)
  }

  @Test func aSteersBackgroundMoveIsTriedOnceAndLeavesThePromptItsBudget() async throws {
    // A move that never left isn't retried for 30 s ahead of the steer.
    let moves = LockIsolated(0)
    let fixture = WireFixture { request in
      switch request.route {
      case "POST /api/session/ses_ear/background":
        moves.withValue { $0 += 1 }
        return .failure(.cannotConnectToHost)
      case "POST /api/session/ses_ear/prompt": return .json(status: 200, body: #"{"data":{}}"#)
      default: return .status(404)
      }
    }
    defer { fixture.close() }
    let clock = ScriptedClock()
    let output = await riding(workspace(.liveValue, viewing: ear, latency: .standard, server: fixture.server), "send_message", #"{"text":"Fix it"}"#, clock: clock)
    #expect(output.contains("message_id"), "\(output)")
    #expect(moves.value == 1)
    #expect(clock.sleeps.isEmpty, "Nothing waited ahead of the steer")
  }

  @Test func everyStepOfAToolSharesItsBudget() async throws {
    // cancel_queued marks no step required: finding the session takes 28 s
    // of the 30 s budget, so the cancel gets the 2 s left (two tries), not
    // a fresh window (five).
    let clock = ScriptedClock()
    let cancels = LockIsolated(0)
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/session/ses_ear":
        clock.advance(by: .seconds(28))
        return .json(status: 200, body: Self.earSession)
      case "DELETE /api/session/ses_ear/inbox/msg_q":
        cancels.withValue { $0 += 1 }
        return .failure(.networkConnectionLost)
      default: return .status(404)
      }
    }
    defer { fixture.close() }
    let output = await riding(workspace(.liveValue, latency: .standard, server: fixture.server), "cancel_queued", #"{"session_id":"ses_ear","message_id":"msg_q"}"#, clock: clock)
    #expect(output.contains("\"attempts\":2"), "\(output)")
    #expect(cancels.value == 2)
  }

  @Test func aSendWhoseAnswerWasLostIsReadBackBeforeItsCalledAFailure() async throws {
    // Every attempt times out after the server may have taken it; the
    // inbox shows it did, so it's sent, not a failure to repeat.
    let posted = LockIsolated<String?>(nil)
    let fixture = WireFixture { request in
      switch request.route {
      case "POST /api/session/ses_ear/background": return .status(204)
      case "POST /api/session/ses_ear/prompt":
        posted.withValue { $0 = (try? request.json())?["id"] as? String }
        return .failure(.timedOut)
      case let route where route.hasPrefix("GET /api/session/ses_ear/message/"): return .status(404)
      case "GET /api/session/ses_ear/inbox":
        let id = posted.value ?? ""
        return .json(status: 200, body: #"{"data":[{"id":"\#(id)","type":"user","delivery":"steer","payload":{"text":"Fix it"}}]}"#)
      default: return .status(404)
      }
    }
    defer { fixture.close() }
    let output = await riding(workspace(.liveValue, viewing: ear, latency: .standard, server: fixture.server), "send_message", #"{"text":"Fix it"}"#)
    let result = try #require((try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any], "\(output)")
    #expect(result["error"] == nil)
    #expect(result["message_id"] as? String == posted.value)
  }

  @Test func aSendWhoseFirstAttemptMayHaveLandedIsReadBackThoughTheLastNeverLeft() async throws {
    // The connection broke after the first POST went out, then the route
    // went down. The last error says "never sent", but the first may have
    // landed: the inbox decides.
    let posted = LockIsolated<[String]>([])
    let fixture = WireFixture { request in
      switch request.route {
      case "POST /api/session/ses_ear/background": return .status(204)
      case "POST /api/session/ses_ear/prompt":
        let count = posted.withValue { $0.append((try? request.json())?["id"] as? String ?? ""); return $0.count }
        return .failure(count == 1 ? .networkConnectionLost : .cannotConnectToHost)
      case let route where route.hasPrefix("GET /api/session/ses_ear/message/"): return .status(404)
      case "GET /api/session/ses_ear/inbox":
        let id = posted.value.first ?? ""
        return .json(status: 200, body: #"{"data":[{"id":"\#(id)","type":"user","delivery":"steer","payload":{"text":"Fix it"}}]}"#)
      default: return .status(404)
      }
    }
    defer { fixture.close() }
    let output = await riding(workspace(.liveValue, viewing: ear, latency: .standard, server: fixture.server), "send_message", #"{"text":"Fix it"}"#)
    let result = try #require((try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any], "\(output)")
    #expect(posted.value.count == 5)
    #expect(Set(posted.value).count == 1)
    #expect(result["error"] == nil, "\(output)")
    #expect(result["message_id"] as? String == posted.value.first)
  }

  @Test func aSessionCreatedBeforeItsMessageFailedIsStillReported() async throws {
    var client = OpenCodeClient.testValue
    client.createSession = { _, directory, _ in OpenCodeSession(id: "ses_new", title: "New", projectID: "p", directory: directory, updatedAt: .distantPast) }
    client.modelCatalog = { _, _ in OpenCodeModelCatalog(models: [], defaultModel: nil) }
    client.getSession = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    client.sendDeliveredPrompt = { _, _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "The server returned HTTP 500.", statusCode: 500) }
    let result = try await object(workspace(client, viewing: docs), "create_session", #"{"directory":"/Users/kit/opencode-ios","text":"Fix the earpiece"}"#)
    #expect(result["created"] as? String == "ses_new", "The delegator must not create it again")
    #expect(result["send_error"] as? String == "The server returned HTTP 500.")
  }

  @Test func aSendThatCantBeConfirmedSaysItMayHaveArrived() async throws {
    let fixture = WireFixture { request in
      switch request.route {
      case "POST /api/session/ses_ear/background": return .status(204)
      default: return .failure(.timedOut)
      }
    }
    defer { fixture.close() }
    let output = await riding(workspace(.liveValue, viewing: ear, latency: .standard, server: fixture.server), "send_message", #"{"text":"Fix it"}"#)
    let result = try #require((try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any], "\(output)")
    #expect(result["may_have_arrived"] as? Bool == true)
    #expect((result["message_id"] as? String)?.hasPrefix("msg_") == true)
    #expect((result["error"] as? String)?.contains("may have arrived") == true)
  }

  // MARK: send_call_log

  @Test func aHangingLogUploadFallsBackInlineInOnePrompt() async throws {
    let prompts = LockIsolated<[String]>([])
    var client = OpenCodeClient.testValue
    client.uploadFile = { _, _, _, _ in
      AsyncThrowingStream { continuation in
        let task = Task { await Self.hang(); continuation.finish() }
        continuation.onTermination = { _ in task.cancel() }
      }
    }
    client.sendDeliveredPrompt = { _, _, text, _ in
      prompts.withValue { $0.append(text) }
      return "msg_log"
    }
    client.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    var log = VoiceCallLog(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_000), title: "Voice lab", engine: "gptLive")
    log.notes.append(.init(id: 1, t: 1, kind: .marker, text: "Marker one"))
    var result: [String: Any] = [:]
    let took = try await elapsed {
      result = try await object(workspace(client, viewing: ear, callLog: log), "send_call_log", #"{"note":"Why did it stall?"}"#)
    }
    #expect(result["call_log_attached"] as? Bool == true)
    #expect(prompts.value.count == 1, "Sent once, with the log inline")
    #expect(prompts.value.first?.contains("Marker one") == true)
    #expect(took < .seconds(2), "Took \(took)")
  }

  // MARK: Retargeting a live call

  @Test func aMoveUpdatesTheInstructionsWithoutWaitingForContext() async throws {
    let updates = LockIsolated<[String]>([])
    var state = VoiceFeature.State(server: server, session: ear)
    state.phase = .live
    let store = TestStore(initialState: state) { VoiceFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.retarget = {}
      $0.voiceCall.updateInstructions = { full, _ in updates.withValue { $0.append(full) } }
      $0.voiceWork.recentMessages = { _, _, _ in await Self.hang(); return ["never"] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let took = await elapsed {
      await store.send(.targetChanged)
      for _ in 0..<200 where updates.value.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
    }
    #expect(updates.value.count == 1)
    #expect(took < .seconds(1.5), "Took \(took): context waits at most \(VoiceFeature.contextDeadline)")
    await store.skipInFlightEffects(strict: false)
  }

  @Test func aNewerMoveCancelsTheOlderOnesUpdate() async throws {
    let updates = LockIsolated(0)
    let reads = LockIsolated(0)
    var state = VoiceFeature.State(server: server, session: ear)
    state.phase = .live
    let store = TestStore(initialState: state) { VoiceFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.retarget = {}
      $0.voiceCall.updateInstructions = { _, _ in updates.withValue { $0 += 1 } }
      $0.voiceWork.recentMessages = { _, _, _ in
        // The first read is slow; the second answers at once.
        if reads.withValue({ $0 += 1; return $0 }) == 1 { try? await Task.sleep(for: .milliseconds(300)) }
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.targetChanged)
    try await Task.sleep(for: .milliseconds(50))
    await store.send(.targetChanged)
    try await Task.sleep(for: .milliseconds(900))
    #expect(updates.value == 1, "Only the current target's instructions go out")
    await store.skipInFlightEffects(strict: false)
  }

  // MARK: Reply waits own their retries

  @Test func aWorkWaitsReadsGoOnceEach() async {
    let policies = LockIsolated<[RetryPolicy?]>([])
    let attempts = LockIsolated(0)
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: ear)) { VoiceFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.continuousClock = ImmediateClock()
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceWork.submit = { _, _ in VoiceWorkAdmission(promptID: "msg_once") }
      $0.voiceWork.checkSessionActive = { _, _ in policies.withValue { $0.append(NetworkRetry.policy) }; return true }
      $0.voiceWork.awaitReply = { _, _, _ throws(OpenCodeClientError) in
        policies.withValue { $0.append(NetworkRetry.policy) }
        if attempts.withValue({ $0 += 1; return $0 }) == 1 { throw OpenCodeClientError.unreachable(.interrupted) }
        return "Done."
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.state.$apiKey.withLock { $0 = "sk-test" }
    await store.send(.callEvent(.userTranscript(itemID: "item_1", text: "run it", final: true)))
    await store.send(.callEvent(.functionCall(callID: "call_once", name: "delegate", arguments: .object(["text": .string("Run it.")]))))
    await store.receive(\.workAdmitted)
    await store.receive(\.workReplied)
    #expect(policies.value.count == 3)
    #expect(policies.value.allSatisfy { $0 == .once }, "The loop is the only retry layer")
    await store.finish()
  }

  @Test func aFailingConnectionCostsAVoiceWaitOneWaitAndOneProbe() async {
    // The live reply wait under the watch's `.once`: one `/wait`, one probe,
    // back to the watch, with no request policy inside.
    let routes = LockIsolated<[String]>([])
    let fixture = WireFixture { request in
      routes.withValue { $0.append(request.route) }
      return .failure(.networkConnectionLost)
    }
    defer { fixture.close() }
    await #expect(throws: OpenCodeClientError.self) {
      try await withDependencies {
        $0.openCodeClient = .liveValue
        $0.continuousClock = ImmediateClock()
      } operation: {
        try await NetworkRetry.$policy.withValue(.once) {
          _ = try await VoiceWorkClient.liveValue.awaitReply(fixture.server, "ses_1", "msg_1")
        }
      }
    }
    #expect(routes.value == ["POST /api/experimental/session/ses_1/wait", "GET /api/session/active"])
  }
}
