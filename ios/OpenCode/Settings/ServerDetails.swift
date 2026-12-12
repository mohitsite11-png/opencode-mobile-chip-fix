import ComposableArchitecture
import Foundation

/// Settings › Developer › Server Details (OC-513, D-125
/// Overview Tiles): the server's MCP servers, provider sign-ins and skills as
/// three tiles that open into trays, with problems as banners on top. One read
/// of each, for the server's own folder; actions use the routes the server has.
@Reducer
struct ServerDetailsFeature {
  /// What a tray shows: a tile's full list, or one MCP server.
  enum Tray: Hashable, Identifiable, Sendable {
    case mcp, accounts, skills
    case server(String)

    var id: String {
      switch self {
      case .mcp: "mcp"
      case .accounts: "accounts"
      case .skills: "skills"
      case let .server(name): "server:\(name)"
      }
    }
  }

  /// An integration sign-in in flight for an MCP server that needs one.
  struct SignIn: Equatable, Sendable {
    var mcp: String
    var integrationID: String
    var attempt: OpenCodeOAuthAttempt
  }

  @ObservableState
  struct State: Equatable {
    var server: OpenCodeServer
    var capabilities: OpenCodeServerCapabilities?
    var isLoading = false
    var error: String?
    /// MCP servers waiting on Connect, Retry, Disconnect or a sign-in: shown
    /// as connecting until the server answers.
    var changingMCP: Set<String> = []
    var mcpError: String?
    var tray: Tray?
    /// The MCP server a sign-in runs for, from the tap until it settles.
    var signingIn: String?
    var signIn: SignIn?
    /// The sign-in page shows a code to paste back (`code` mode).
    var awaitingCode = false

    /// The server as the person sees it, connecting while an action is in flight.
    func displayed(_ mcp: OpenCodeMCPServer) -> OpenCodeMCPServer {
      guard changingMCP.contains(mcp.name) else { return mcp }
      var shown = mcp
      shown.status = .pending
      return shown
    }

    var mcpServers: [OpenCodeMCPServer] { (capabilities?.mcpServers ?? []).map(displayed) }

    /// Servers that need the person, as banners: sign-in first, then failures.
    var problems: [OpenCodeMCPServer] {
      let all = mcpServers
      return all.filter { if case .needsAuth = $0.status { true } else { false } }
        + all.filter { if case .failed = $0.status { true } else { false } }
    }
  }

  @CasePathable
  enum Action: Equatable {
    case task
    /// The page left the screen (or its server changed): stop loading and
    /// any sign-in so nothing polls in the background.
    case disappeared
    case refreshPulled
    case loaded(OpenCodeServerCapabilities)
    case loadFailed(String)
    case trayChanged(Tray?)
    /// Connect an Off server, or Retry a failed one.
    case connectTapped(String)
    case disconnectTapped(String)
    case signInTapped(String)
    case mcpChanged(name: String)
    case mcpChangeFailed(name: String, message: String)
    case signInStarted(SignIn)
    case signInFinished(name: String, OpenCodeOAuthStatus)
    case codeSubmitted(String)
    case codeCancelled

    static func primaryAction(for mcp: OpenCodeMCPServer) -> Self? {
      switch mcp.status {
      case .needsAuth: .signInTapped(mcp.name)
      case .connected: .disconnectTapped(mcp.name)
      case .pending: nil
      default: .connectTapped(mcp.name)
      }
    }
  }

  nonisolated private enum CancelID: Hashable, Sendable {
    case load, signIn
  }

  /// How long a sign-in waits for the page to finish (`auto` mode).
  static let signInPollInterval: Duration = .seconds(2)
  static let signInPollLimit = 150

  @Dependency(\.openCodeClient) private var client
  @Dependency(\.openURL) private var openURL
  @Dependency(\.continuousClock) private var clock
  @Dependency(\.haptics) private var haptics

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .task:
        guard state.capabilities == nil else { return .none }
        return load(&state)

      case .disappeared:
        state.isLoading = false
        let signIn = state.signIn
        if let name = state.signingIn {
          state.changingMCP.remove(name)
          state.signingIn = nil
        }
        state.signIn = nil
        state.awaitingCode = false
        let server = state.server
        return .merge(
          .cancel(id: CancelID.load),
          .cancel(id: CancelID.signIn),
          .run { _ in
            guard let signIn else { return }
            try? await client.cancelIntegrationOAuth(server, signIn.integrationID, signIn.attempt.attemptID)
          }
        )

      case .refreshPulled:
        return load(&state)

      case let .loaded(capabilities):
        state.isLoading = false
        state.error = nil
        if state.capabilities != capabilities { state.capabilities = capabilities }
        return .none

      case let .loadFailed(message):
        state.isLoading = false
        state.error = message
        return .none

      case let .trayChanged(tray):
        if state.tray != tray { state.tray = tray }
        return .none

      case let .connectTapped(name):
        return setConnected(&state, name, true)

      case let .disconnectTapped(name):
        return setConnected(&state, name, false)

      case let .signInTapped(name):
        guard !state.changingMCP.contains(name), state.signingIn == nil else { return .none }
        guard let integrationID = state.capabilities?.mcpServers.first(where: { $0.name == name })?.integrationID else {
          // No integration to sign in with: connecting runs the server's own auth.
          return setConnected(&state, name, true)
        }
        state.changingMCP.insert(name)
        state.signingIn = name
        state.mcpError = nil
        let server = state.server
        return .merge(
          .run { _ in await haptics.play(.tap) },
          .run { send in
            do throws(OpenCodeClientError) {
              let attempt = try await client.startIntegrationOAuth(server, integrationID)
              await send(.signInStarted(SignIn(mcp: name, integrationID: integrationID, attempt: attempt)))
            } catch {
              await send(.signInFinished(name: name, .failed(error.message)))
            }
          }
          .cancellable(id: CancelID.signIn, cancelInFlight: true)
        )

      case let .signInStarted(signIn):
        state.signIn = signIn
        let server = state.server
        let open: Effect<Action> = .run { _ in await openURL(signIn.attempt.url) }
        guard signIn.attempt.mode == .auto else {
          state.awaitingCode = true
          return open
        }
        return .merge(
          open,
          .run { send in
            let status = await NetworkRetry.$policy.withValue(.once) {
              await poll(server, signIn)
            }
            await send(.signInFinished(name: signIn.mcp, status))
          }
          .cancellable(id: CancelID.signIn, cancelInFlight: true)
        )

      case let .codeSubmitted(code):
        guard let signIn = state.signIn, state.awaitingCode else { return .none }
        state.awaitingCode = false
        let server = state.server
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        return .run { send in
          do throws(OpenCodeClientError) {
            try await client.completeIntegrationOAuth(server, signIn.integrationID, signIn.attempt.attemptID, trimmed)
            await send(.signInFinished(name: signIn.mcp, .complete))
          } catch {
            await send(.signInFinished(name: signIn.mcp, .failed(error.message)))
          }
        }
        .cancellable(id: CancelID.signIn, cancelInFlight: true)

      case .codeCancelled:
        guard let signIn = state.signIn else { return .none }
        state.awaitingCode = false
        state.signIn = nil
        state.signingIn = nil
        state.changingMCP.remove(signIn.mcp)
        let server = state.server
        return .merge(
          .cancel(id: CancelID.signIn),
          .run { _ in try? await client.cancelIntegrationOAuth(server, signIn.integrationID, signIn.attempt.attemptID) }
        )

      case let .signInFinished(name, status):
        state.signIn = nil
        state.signingIn = nil
        state.awaitingCode = false
        guard status == .complete else {
          state.changingMCP.remove(name)
          AppLog.network.notice("MCP sign-in ended without completing")
          state.mcpError = "Couldn’t sign in to \(name)"
          return .none
        }
        return changeConnection(state.server, name, true)

      case let .mcpChanged(name):
        state.changingMCP.remove(name)
        return load(&state)

      case let .mcpChangeFailed(name, message):
        state.changingMCP.remove(name)
        AppLog.network.notice("MCP connection change failed: \(message.count) chars")
        state.mcpError = "Couldn’t change \(name)"
        return load(&state)
      }
    }
  }

  private func setConnected(_ state: inout State, _ name: String, _ connected: Bool) -> Effect<Action> {
    guard !state.changingMCP.contains(name) else { return .none }
    state.changingMCP.insert(name)
    state.mcpError = nil
    return .merge(
      .run { _ in await haptics.play(.tap) },
      changeConnection(state.server, name, connected)
    )
  }

  private func changeConnection(_ server: OpenCodeServer, _ name: String, _ connected: Bool) -> Effect<Action> {
    .run { send in
      do throws(OpenCodeClientError) {
        try await client.setMCPConnected(server, name, connected)
        await send(.mcpChanged(name: name))
      } catch {
        await send(.mcpChangeFailed(name: name, message: error.message))
      }
    }
  }

  private func poll(_ server: OpenCodeServer, _ signIn: SignIn) async -> OpenCodeOAuthStatus {
    for _ in 0..<Self.signInPollLimit {
      do {
        try await clock.sleep(for: Self.signInPollInterval)
        let status = try await client.integrationOAuthStatus(server, signIn.integrationID, signIn.attempt.attemptID)
        if status != .pending { return status }
      } catch is CancellationError {
        return .expired
      } catch {
        continue
      }
    }
    return .expired
  }

  private func load(_ state: inout State) -> Effect<Action> {
    state.isLoading = true
    let server = state.server
    return .run { send in
      do throws(OpenCodeClientError) {
        await send(.loaded(try await client.serverCapabilities(server)))
      } catch {
        await send(.loadFailed(error.message))
      }
    }
    .cancellable(id: CancelID.load, cancelInFlight: true)
  }
}
