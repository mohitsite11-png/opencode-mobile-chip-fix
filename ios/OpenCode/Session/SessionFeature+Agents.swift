import ComposableArchitecture
import Foundation

/// Agent Selection (experimental `agentSelection`, OC-511): the composer's
/// agent menu. A pick is remembered per session (`sessionAgents`) and, like
/// a model pick, applied (`POST …/agent`) just before the next send; a draft
/// starts with its pick, else the Settings default (`defaultAgentID`).
extension SessionFeature {
  /// Agent Selection's part of the session's state.
  struct AgentSelectionState: Equatable, Sendable {
    /// The server's primary agents, as last listed.
    var primaryAgents: [OpenCodeAutocompleteAgent] = []
    /// The agent a draft starts with, when picked before its first send.
    var draftAgent: String?
    /// The agent each queued send was sent with, applied when its message
    /// starts or Send Now makes it a steer (as `queuedPicks`).
    var queuedPicks: [String: String] = [:]
    var queuedPickDue: String?
    /// The folder `primaryAgents` were listed from: the chip mounting again
    /// (each time the composer expands) asks only for another folder's.
    var listedDirectory: ListedDirectory?
    @Shared(.sessionAgents) var sessionAgents: [String: String] = [:]
    @Shared(.defaultAgentID) var defaultAgentID = ""
    @Shared(.knownPrimaryAgents) var knownPrimaryAgents: [OpenCodeAutocompleteAgent] = []
  }

  struct ListedDirectory: Equatable, Sendable {
    var directory: String?
  }

  /// Tries for the agents list: the first, then retries after 1 s and 2 s.
  nonisolated static let agentsAttempts = 3

  func reduceAgents(_ state: inout State, _ action: Action) -> Effect<Action> {
    switch action {
    case .agentsRequested:
      guard experimentalFeatures(.agentSelection) else { return .none }
      let directory = state.effectiveDirectory
      // Already listed for this folder: the chip shows that list.
      if !state.primaryAgents.isEmpty, state.agentSelection.listedDirectory == ListedDirectory(directory: directory) {
        return .none
      }
      let server = state.server
      let clock = clock
      return .run { send in
        // The chip asks once, when it mounts: a dropped request would leave
        // the menu on "Loading Agents…" until the app restarts, so a failure
        // retries a few times before giving up.
        var attempt = 0
        while true {
          do throws(OpenCodeClientError) {
            await send(.agentsResponse(.success(try await openCodeClient.primaryAgents(server, directory))))
            return
          } catch {
            attempt += 1
            guard attempt < Self.agentsAttempts, !Task.isCancelled else {
              await send(.agentsResponse(.failure(error)))
              return
            }
            try? await clock.sleep(for: .seconds(1 << (attempt - 1)))
          }
        }
      }
      .cancellable(id: CancelID.agents, cancelInFlight: true)

    case let .agentsResponse(.success(agents)):
      // A momentarily empty answer never replaces a list already shown.
      guard !agents.isEmpty || state.primaryAgents.isEmpty else { return .none }
      if state.primaryAgents != agents { state.primaryAgents = agents }
      let listed = ListedDirectory(directory: state.effectiveDirectory)
      if !agents.isEmpty, state.agentSelection.listedDirectory != listed { state.agentSelection.listedDirectory = listed }
      if !agents.isEmpty, state.knownPrimaryAgents != agents {
        state.agentSelection.$knownPrimaryAgents.withLock { $0 = agents }
      }
      return .none

    case let .agentsResponse(.failure(error)):
      AppLog.network.notice("Couldn’t load agents: \(error.logSummary)")
      return .none

    case let .agentPicked(id):
      guard id != state.currentAgentID else { return .none }
      haptics.play(.selection)
      if let session = state.session {
        state.agentSelection.$sessionAgents.withLock { $0[session.id] = id }
      } else {
        state.draftAgent = id
      }
      return .none

    case let .agentApplied(sessionID, agent):
      state.agentApplied(agent, sessionID: sessionID)
      return .none

    default:
      return .none
    }
  }

  /// The pick a send would apply now, while Agent Selection is on.
  func waitingAgent(_ state: State) -> String? {
    experimentalFeatures(.agentSelection) ? state.sendAgent : nil
  }

  /// A queued send's message started with its agent still waiting.
  func applyDueAgentPick(_ state: inout State) -> Effect<Action> {
    guard let agent = state.queuedAgentPickDue else { return .none }
    state.queuedAgentPickDue = nil
    guard let session = state.session else { return .none }
    return applyQueuedAgentPick(agent, sessionID: session.id, server: state.server)
  }

  /// Applies a queued send's agent once its message starts or becomes a
  /// steer. A refusal leaves the pick waiting, so the next send applies it
  /// (and fails, saying why, if it's still refused).
  func applyQueuedAgentPick(_ agent: String, sessionID: String, server: OpenCodeServer) -> Effect<Action> {
    .run { send in
      do throws(OpenCodeClientError) {
        try await openCodeClient.switchAgent(server, sessionID, agent)
        await send(.agentApplied(sessionID: sessionID, agent))
      } catch {
        AppLog.send.notice("Queued agent pick not applied: \(OpenCodeClient.logDescription(error))")
      }
    }
  }

  /// A draft's pick (or the default it started with) becomes its session's.
  func adoptDraftAgent(_ sessionID: String, in state: inout State) {
    let picked = state.draftAgent
    state.draftAgent = nil
    guard experimentalFeatures(.agentSelection), let agent = picked ?? state.defaultAgentID.nonEmpty else { return }
    if state.sessionAgents[sessionID] != agent {
      state.agentSelection.$sessionAgents.withLock { $0[sessionID] = agent }
    }
  }
}

extension SessionFeature.State {
  var primaryAgents: [OpenCodeAutocompleteAgent] {
    get { agentSelection.primaryAgents }
    set { agentSelection.primaryAgents = newValue }
  }
  var draftAgent: String? {
    get { agentSelection.draftAgent }
    set { agentSelection.draftAgent = newValue }
  }
  var queuedAgentPicks: [String: String] {
    get { agentSelection.queuedPicks }
    set { agentSelection.queuedPicks = newValue }
  }
  var queuedAgentPickDue: String? {
    get { agentSelection.queuedPickDue }
    set { agentSelection.queuedPickDue = newValue }
  }
  var sessionAgents: [String: String] { agentSelection.sessionAgents }
  var defaultAgentID: String { agentSelection.defaultAgentID }
  var knownPrimaryAgents: [OpenCodeAutocompleteAgent] { agentSelection.knownPrimaryAgents }

  /// The server has `agent` for `sessionID`. The pick stays remembered; it
  /// no longer waits once it matches.
  mutating func agentApplied(_ agent: String, sessionID: String) {
    if let index = familySessions.firstIndex(where: { $0.id == sessionID }), familySessions[index].agent != agent {
      familySessions[index].agent = agent
    }
    if session?.id == sessionID, session?.agent != agent { session?.agent = agent }
  }

  /// The agent the composer shows: this session's pick, else the agent the
  /// server reports for it; a draft's pick, else the Settings default.
  var currentAgentID: String? {
    if let session {
      return sessionAgents[session.id] ?? session.agent ?? primaryAgents.first?.id
    }
    return draftAgent ?? defaultAgentID.nonEmpty ?? primaryAgents.first?.id
  }

  var currentAgentName: String {
    let id = currentAgentID
    return primaryAgents.first { $0.id == id }?.displayName
      ?? AgentDisplayName.of(id)
      ?? "Agent"
  }

  /// The agent a send applies first, or nil when the session already has it.
  var sendAgent: String? {
    guard let session else { return draftAgent ?? defaultAgentID.nonEmpty }
    guard let picked = sessionAgents[session.id], picked != session.agent else { return nil }
    return picked
  }
}
