import ComposableArchitecture
import Foundation

/// The phone's tools for a call (links, audio, and Share Screen with Agents
/// while its experiment is on): keeps one client MCP socket to a server and
/// directory, so agents there get the tools offered
/// (`ios_voice_request_screen`, `ios_voice_open_url`, `ios_voice_play_audio`,
/// `ios_voice_audio_control`). Reconnects with backoff, except to a server
/// without the route; `AppFeature` runs one per `Slot`, sets each target
/// and hands each call to the call on screen.
@Reducer
struct ClientToolsFeature {
  @ObservableState
  struct State: Equatable {
    /// The tools the phone offers (the screen only while its experiment is on).
    var tools: Set<ClientTool> = []
    var target: ClientToolsTarget?
    var status: Status = .idle
    /// Closes since the server last finished a handshake: the backoff step.
    var failures = 0
    /// A request reaching the server already woke one wait since the socket
    /// was last attached. The server answering REST says nothing about the
    /// client MCP route, so it can't keep cutting the backoff short.
    var answerWakeUsed = false
    /// The socket calls are arriving on; its going clears what they showed.
    var connection: UUID?
    var slot: Slot = .session
    /// A server that answered the handshake with no such route: no socket
    /// to it again until the target's server changes or the app restarts.
    var unavailableServer: OpenCodeServer?

    var isEnabled: Bool { !tools.isEmpty }

    nonisolated enum Slot: String, Equatable, Hashable, Sendable {
      /// The open session's directory, or on a call the call's
      /// (`AppFeature.clientToolsTarget`).
      case session
      /// The directory of the session a call's delegator steers, when it's
      /// another (`AppFeature.delegatorClientToolsTarget`).
      case delegator
    }

    enum Status: Equatable {
      case idle
      case connecting
      case attached
      /// Closed; trying again after the backoff.
      case waiting
      /// The server has no client MCP route (`unavailableServer`).
      case unavailable
    }
  }

  enum Action: Equatable {
    case toolsChanged(Set<ClientTool>)
    case targetChanged(ClientToolsTarget?)
    case socket(ClientToolsEvent)
    case retryElapsed
    /// The network path changed: a dial in progress or a wait to redial
    /// goes again at once, with the backoff started over.
    case rerouted
    /// A request reached the server while waiting to redial: try once now
    /// (`answerWakeUsed`), keeping the backoff where it was.
    case serverAnswered
    /// Answers a call nobody on the phone can take.
    case refuse(ClientToolCall, String)
    case delegate(Delegate)

    @CasePathable
    enum Delegate: Equatable {
      /// `AppFeature` hands it to the call, or sends `refuse`.
      case toolCalled(ClientToolCall)
      /// The socket closed or was torn down: its unanswered calls are
      /// refused by the client, and anything showing them goes.
      case disconnected(connection: UUID)
    }
  }

  nonisolated enum CancelID: Hashable { case socket(State.Slot), reroutes(State.Slot) }

  /// 0.5 s doubling to a minute. A call can last a long time, in the
  /// background too, so a server that stays away isn't redialled every few
  /// seconds; a reroute redials at once instead.
  static func backoff(after failures: Int) -> Duration {
    .milliseconds(min(500 * (1 << min(failures, 7)), 60_000))
  }

  @Dependency(\.clientTools) var clientTools
  @Dependency(\.continuousClock) var clock
  @Dependency(\.networkPath) var networkPath

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case let .toolsChanged(tools):
        state.tools = tools
        return .none

      case let .targetChanged(target):
        guard target != state.target else { return .none }
        state.target = target
        state.failures = 0
        state.answerWakeUsed = false
        let disconnected = dropConnection(&state)
        let stop = Effect<Action>.merge(.cancel(id: CancelID.socket(state.slot)), .cancel(id: CancelID.reroutes(state.slot)))
        guard let target else {
          AppLog.network.info("client tools (\(state.slot.rawValue)): disconnected")
          state.status = .idle
          return .merge(disconnected, stop)
        }
        if let server = state.unavailableServer, ClientToolsTarget.sameConnection(server, target.server) {
          state.status = .unavailable
          return .merge(disconnected, stop)
        }
        state.unavailableServer = nil
        let networkPath = networkPath
        return .merge(
          disconnected,
          connect(&state),
          .run { send in
            for await _ in networkPath.reroutes() { await send(.rerouted) }
          }
          .cancellable(id: CancelID.reroutes(state.slot), cancelInFlight: true)
        )

      case let .socket(.attached(connection)):
        state.status = .attached
        state.failures = 0
        state.answerWakeUsed = false
        state.connection = connection
        AppLog.network.info("client tools (\(state.slot.rawValue)): attached")
        return .none

      case let .socket(.call(call)):
        state.connection = call.connection
        AppLog.network.info("client tools: \(call.tool.rawValue) called")
        return .send(.delegate(.toolCalled(call)))

      case let .socket(.closed(connection, reason)):
        if state.connection == connection { state.connection = nil }
        let disconnected: Effect<Action> = .send(.delegate(.disconnected(connection: connection)))
        guard state.target != nil else { return disconnected }
        let delay = Self.backoff(after: state.failures)
        state.failures += 1
        state.status = .waiting
        AppLog.network.notice("client tools (\(state.slot.rawValue)): closed (\(reason)), retry in \(delay.logSummary), sooner if the route changes\(state.answerWakeUsed ? "" : " or the server answers")")
        let networkPath = networkPath
        let server = state.target?.server.persistenceID ?? ""
        let listensForAnswers = !state.answerWakeUsed
        return .merge(
          disconnected,
          .run { [clock] send in
            let answered = await withTaskGroup(of: Bool.self) { group in
              group.addTask { (try? await clock.sleep(for: delay)) == nil }
              if listensForAnswers {
                group.addTask {
                  await networkPath.serverAnswered(server)
                  return !Task.isCancelled
                }
              }
              let first = await group.next() ?? false
              group.cancelAll()
              return first
            }
            guard !Task.isCancelled else { return }
            await send(answered ? .serverAnswered : .retryElapsed)
          }
          .cancellable(id: CancelID.socket(state.slot), cancelInFlight: true)
        )

      case let .socket(.unavailable(connection, status)):
        if state.connection == connection { state.connection = nil }
        let disconnected: Effect<Action> = .send(.delegate(.disconnected(connection: connection)))
        guard let target = state.target else { return disconnected }
        state.status = .unavailable
        state.unavailableServer = target.server
        AppLog.network.notice("client tools (\(state.slot.rawValue)): the server has no client MCP route (HTTP \(status)), not retrying")
        return disconnected

      case .retryElapsed:
        guard state.target != nil, state.status != .unavailable else { return .none }
        return connect(&state)

      case .rerouted:
        guard state.target != nil, state.status == .connecting || state.status == .waiting else { return .none }
        AppLog.network.info("client tools (\(state.slot.rawValue)): route changed, dialling again")
        state.failures = 0
        state.answerWakeUsed = false
        return connect(&state)

      case .serverAnswered:
        guard state.target != nil, state.status == .waiting else { return .none }
        state.answerWakeUsed = true
        return connect(&state)

      case let .refuse(call, message):
        AppLog.network.info("client tools: \(call.tool.rawValue) refused")
        let clientTools = clientTools
        return .run { _ in _ = await clientTools.reply(call, .failure(message)) }

      case .delegate:
        return .none
      }
    }
  }

  /// Tearing the socket down: whatever its calls showed goes now, before
  /// the client refuses them as the socket closes.
  private func dropConnection(_ state: inout State) -> Effect<Action> {
    guard let connection = state.connection else { return .none }
    state.connection = nil
    return .send(.delegate(.disconnected(connection: connection)))
  }

  private func connect(_ state: inout State) -> Effect<Action> {
    guard let target = state.target else { return .none }
    state.status = .connecting
    let clientTools = clientTools
    return .run { send in
      for await event in clientTools.connect(target) {
        await send(.socket(event))
      }
    }
    .cancellable(id: CancelID.socket(state.slot), cancelInFlight: true)
  }
}
