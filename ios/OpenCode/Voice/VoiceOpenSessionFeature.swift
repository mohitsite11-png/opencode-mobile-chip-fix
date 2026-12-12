import ComposableArchitecture
import Foundation

/// One owner and one terminal outcome per server tool call, across MCP and SSE.
/// App owns this reducer so moving or replacing the session cannot cancel it.
@Reducer
struct VoiceOpenSessionFeature {
  enum Owner: Equatable { case mcp, sse }
  enum Stage: Equatable { case waitingForMCP, loading, navigating }

  struct Record: Equatable {
    var owner: Owner
    var outcome: String?
  }

  struct Operation: Equatable {
    var id: String
    var targetID: String
    var generation: Int
    var stage: Stage
    var waiters: [ClientToolCall] = []
    var authorized = false
    var committed = false
    var arrived = false
  }

  struct Screen: Equatable {
    var sessionID: String?
    var visible: Bool
    var live: Bool
  }

  /// Navigation identity changes even when a live call preserves its view ID,
  /// and on push/pop/back to an earlier screen. Visibility is separate: closing
  /// the drawer or a sheet to reveal the destination is not a new navigation.
  struct Navigation: Equatable {
    var rootGeneration: Int
    var stack: [Int]
    var sessionID: String?
    var browserID: UUID?
    var catchUp: Bool
    var settings = false
    var whatsNew = false
    var deletion: String?
    var presentations: [Presentation] = []
  }

  struct Presentation: Equatable {
    var picker: String?
    var folder: Bool
    var shell: String?
  }

  struct Environment: Equatable {
    var screen = Screen(sessionID: nil, visible: false, live: false)
    var foreground = true
    var attached = false
    var navigation: Navigation?
    var callID: UUID?
  }

  @ObservableState
  struct State: Equatable {
    var active: Operation?
    var records: [String: Record] = [:]
    /// Responses retain both sockets until the transport has sent them.
    var replies: [ClientToolCall] = []
    var environment = Environment()
    var generation = 0

    var inFlight: Bool { active != nil || !replies.isEmpty }

    struct Observation: Equatable {
      var active: Operation?
      var environment: Environment
      var generation: Int
    }
    var observation: Observation { .init(active: active, environment: environment, generation: generation) }

    mutating func observe(_ next: Environment) {
      if environment.navigation != next.navigation || environment.callID != next.callID { generation += 1 }
      environment = next
    }

    static func key(_ call: ClientToolCall) -> String {
      call.toolCallID ?? "mcp:\(call.connection):\(call.id)"
    }
  }

  enum Action: Equatable {
    case requested(ClientToolCall, OpenCodeServer)
    case fallback(toolID: String, targetID: String, server: OpenCodeServer)
    case refused(ClientToolCall, String)
    case loaded(String, Result<OpenCodeSession, OpenCodeClientError>)
    case environmentChanged
    case timedOut(String)
    case connectionClosed(UUID)
    case replied(ClientToolCall)
    case delegate(String, OpenCodeSession)
  }

  @Dependency(\.openCodeClient) var client
  @Dependency(\.clientTools) var clientTools
  @Dependency(\.continuousClock) var clock
  nonisolated enum CancelID { case lookup, timeout }

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case let .requested(call, server):
        let id = State.key(call)
        if let outcome = state.records[id]?.outcome {
          return reply(call, status: outcome, &state)
        }
        if let refusal = refusal(state) {
          return refuse(call, status: refusal, &state)
        }
        if var active = state.active, active.id == id {
          if !active.waiters.contains(call) { active.waiters.append(call) }
          if active.targetID != call.targetSessionID {
            state.active = active
            return finish(&state, status: "failed")
          }
          let needsLookup = active.stage == .waitingForMCP
          if needsLookup { active.stage = .loading }
          state.active = active
          if active.generation != state.generation { return finish(&state, status: "cancelled") }
          return needsLookup ? lookup(id, targetID: active.targetID, server: server) : .none
        }
        guard state.active == nil else { return refuse(call, status: "busy", &state) }
        guard let target = call.targetSessionID, target.hasPrefix("ses_") else {
          return refuse(call, status: "not_found", &state)
        }
        state.records[id] = Record(owner: .mcp)
        state.active = Operation(id: id, targetID: target, generation: state.generation, stage: .loading, waiters: [call])
        return .merge(lookup(id, targetID: target, server: server), deadline(id))

      case let .fallback(id, targetID, server):
        // MCP reservations, refusals and completed calls all suppress SSE.
        guard state.records[id] == nil else { return .none }
        let owner: Owner = state.environment.attached ? .mcp : .sse
        state.records[id] = Record(owner: owner)
        if let refusal = refusal(state) {
          state.records[id]?.outcome = refusal
          return .none
        }
        guard state.active == nil else {
          state.records[id]?.outcome = "busy"
          return .none
        }
        guard targetID.hasPrefix("ses_") else {
          state.records[id]?.outcome = "not_found"
          return .none
        }
        // An attached MCP path owns the call even when SSE arrives first.
        // It gets the same bounded deadline; SSE never starts a second lookup.
        state.active = Operation(id: id, targetID: targetID, generation: state.generation,
          stage: owner == .mcp ? .waitingForMCP : .loading)
        return .merge(deadline(id), owner == .sse ? lookup(id, targetID: targetID, server: server) : .none)

      case let .refused(call, status):
        return refuse(call, status: status, &state)

      case let .loaded(id, result):
        guard state.active?.id == id, state.active?.stage == .loading else { return .none }
        if let refusal = refusal(state) { return finish(&state, status: refusal) }
        guard state.active?.generation == state.generation else { return finish(&state, status: "cancelled") }
        switch result {
        case let .success(session):
          guard session.id == state.active?.targetID else { return finish(&state, status: "failed") }
          state.active?.stage = .navigating
          return .send(.delegate(id, session))
        case let .failure(error):
          AppLog.voice.notice("Open session lookup failed status=\(error.logSummary)")
          return finish(&state, status: error.statusCode == 404 ? "not_found" : "failed")
        }

      case .environmentChanged:
        return reconcile(&state)

      case let .timedOut(id):
        guard state.active?.id == id else { return .none }
        return finish(&state, status: "timed_out")

      case let .connectionClosed(connection):
        guard state.active?.waiters.contains(where: { $0.connection == connection }) == true else { return .none }
        return finish(&state, status: "cancelled")

      case let .replied(call):
        state.replies.removeAll { $0 == call }
        return .none

      case .delegate:
        // App checks the generation again before authorizing Home's navigation.
        return .none
      }
    }
  }

  private func refusal(_ state: State) -> String? {
    if !state.environment.screen.live { return "call_ended" }
    if !state.environment.foreground { return "background" }
    return nil
  }

  private func reconcile(_ state: inout State) -> Effect<Action> {
    guard var active = state.active else { return .none }
    if let refusal = refusal(state) { return finish(&state, status: refusal) }
    let onTarget = state.environment.screen.sessionID == active.targetID
    if active.generation != state.generation {
      guard active.committed, !active.arrived, onTarget else { return finish(&state, status: "cancelled") }
      active.generation = state.generation
    }
    if active.committed && onTarget { active.arrived = true }
    state.active = active
    guard active.committed, onTarget, state.environment.screen.visible else { return .none }
    return finish(&state, status: "opened")
  }

  private func refuse(_ call: ClientToolCall, status: String, _ state: inout State) -> Effect<Action> {
    let id = State.key(call)
    if let outcome = state.records[id]?.outcome { return reply(call, status: outcome, &state) }
    if state.active?.id == id {
      if state.active?.waiters.contains(call) == false { state.active?.waiters.append(call) }
      return finish(&state, status: status)
    }
    state.records[id] = Record(owner: state.records[id]?.owner ?? .mcp, outcome: status)
    return reply(call, status: status, &state)
  }

  private func finish(_ state: inout State, status: String) -> Effect<Action> {
    guard let active = state.active else { return .none }
    state.records[active.id]?.outcome = status
    state.active = nil
    AppLog.voice.info("Open session result status=\(status)")
    return .merge([.cancel(id: CancelID.lookup), .cancel(id: CancelID.timeout)]
      + active.waiters.map { reply($0, status: status, &state) })
  }

  private func lookup(_ id: String, targetID: String, server: OpenCodeServer) -> Effect<Action> {
    .run { send in
      let result: Result<OpenCodeSession, OpenCodeClientError>
      do throws(OpenCodeClientError) { result = .success(try await client.getSession(server, targetID)) }
      catch { result = .failure(error) }
      guard !Task.isCancelled else { return }
      await send(.loaded(id, result))
    }.cancellable(id: CancelID.lookup)
  }

  private func deadline(_ id: String) -> Effect<Action> {
    .run { send in
      try await clock.sleep(for: .seconds(6))
      await send(.timedOut(id))
    }.cancellable(id: CancelID.timeout)
  }

  private func reply(_ call: ClientToolCall, status: String, _ state: inout State) -> Effect<Action> {
    guard !state.replies.contains(call) else { return .none }
    state.replies.append(call)
    return .run { send in
      let result = ClientToolResult(content: [.text("{\"ok\":\(status == "opened"),\"status\":\"\(status)\"}")], isError: status != "opened")
      _ = await clientTools.reply(call, result)
      await send(.replied(call))
    }
  }
}
