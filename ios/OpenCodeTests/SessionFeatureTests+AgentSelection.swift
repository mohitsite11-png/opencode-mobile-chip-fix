import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Agent Selection (experimental, OC-511).
@MainActor
extension SessionFeatureTests {
  private static let agents = [
    OpenCodeAutocompleteAgent(id: "build", name: "build", mode: "primary"),
    OpenCodeAutocompleteAgent(id: "plan", name: "plan", mode: "primary"),
  ]

  /// Records each switch and prompt; the reply's wait and reads never end,
  /// so only the send itself is under test.
  private func agentStore(
    _ state: SessionFeature.State,
    enabled: Bool = true,
    calls: LockIsolated<[String]>,
    refuseAgent: Bool = false
  ) -> TestStoreOf<SessionFeature> {
    TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.experimentalFeatures = enabled ? .enabling([.agentSelection]) : .enabling([])
      $0.openCodeClient.switchAgent = { _, sessionID, agent throws(OpenCodeClientError) in
        calls.withValue { $0.append("agent \(sessionID) \(agent)") }
        if refuseAgent { throw OpenCodeClientError(message: "Agent not found", statusCode: 400) }
      }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, delivery in calls.withValue { $0.append("prompt \(text) \(delivery)") } }
      $0.openCodeClient.setPendingInputDelivery = { _, _, _, delivery in calls.withValue { $0.append("deliver \(delivery)") } }
      $0.openCodeClient.pendingInputs = { _, _ in try? await Task.sleep(for: .seconds(3600)); return [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
      $0.openCodeClient.message = { _, _, _ in try? await Task.sleep(for: .seconds(3600)); return [] }
      $0.openCodeClient.getSession = { _, _ in try? await Task.sleep(for: .seconds(3600)); return testSession() }
      $0.openCodeClient.transcript = { _, _, _ in try? await Task.sleep(for: .seconds(3600)); return [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in try? await Task.sleep(for: .seconds(3600)); return .init(permissions: []) }
    }
  }

  /// The agent keys are app-wide: every test leaves them as it found them.
  private func resetAgentKeys() {
    @Shared(.sessionAgents) var sessionAgents
    @Shared(.defaultAgentID) var defaultAgentID
    @Shared(.knownPrimaryAgents) var knownPrimaryAgents
    $sessionAgents.withLock { $0 = [:] }
    $defaultAgentID.withLock { $0 = "" }
    $knownPrimaryAgents.withLock { $0 = [] }
  }

  private func agentSession(_ agent: String? = "build", id: String = "ses_1") -> OpenCodeSession {
    testSession(id: id, agent: agent)
  }

  @Test
  func onlyVisiblePrimaryAgentsAreChoosable() {
    let agents = [
      OpenCodeAutocompleteAgent(id: "build", name: "build", mode: "primary"),
      OpenCodeAutocompleteAgent(id: "general", name: "general", mode: "subagent"),
      OpenCodeAutocompleteAgent(id: "title", name: "title", mode: "primary", hidden: true),
      OpenCodeAutocompleteAgent(id: "reviewer", name: "Reviewer", mode: "all"),
    ]
    #expect(OpenCodeAutocompleteAgent.choosable(agents).map(\.id) == ["build", "reviewer"])
    #expect(agents[0].displayName == "Build")
    #expect(agents[3].displayName == "Reviewer")
  }

  /// A failed list request retries, so the menu doesn't stay on "Loading
  /// Agents…" until the app restarts.
  @Test
  func aFailedAgentsRequestRetries() async {
    defer { resetAgentKeys() }
    let tries = LockIsolated(0)
    let agents = Self.agents
    let store = TestStore(initialState: makeState(session: agentSession())) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.experimentalFeatures = .enabling([.agentSelection])
      $0.openCodeClient.primaryAgents = { _, _ throws(OpenCodeClientError) in
        tries.withValue { $0 += 1 }
        if tries.value < 3 { throw OpenCodeClientError(message: "offline") }
        return agents
      }
    }
    await store.send(.agentsRequested)
    await store.receive(\.agentsResponse.success) {
      $0.primaryAgents = Self.agents
      $0.agentSelection.listedDirectory = .init(directory: $0.effectiveDirectory)
      $0.agentSelection.$knownPrimaryAgents.withLock { $0 = Self.agents }
    }
    #expect(tries.value == 3)
  }

  /// The server's agents changed (`agent.updated`): a list already shown is
  /// read again; with none listed yet there's nothing to replace.
  @Test
  func anAgentCatalogChangeListsTheAgentsAgain() async {
    defer { resetAgentKeys() }
    let asked = LockIsolated(0)
    let reviewer = OpenCodeAutocompleteAgent(id: "reviewer", name: "Reviewer", mode: "primary")
    let updated = Self.agents + [reviewer]
    // Held until `agentsRequested` is asserted, so the shared list it writes
    // lands with its own response.
    let release = AsyncStream.makeStream(of: Void.self)
    let store = TestStore(initialState: makeState(session: agentSession())) { SessionFeature() } withDependencies: {
      $0.experimentalFeatures = .enabling([.agentSelection])
      $0.openCodeClient.primaryAgents = { _, _ in
        asked.withValue { $0 += 1 }
        for await _ in release.stream { break }
        return updated
      }
    }
    await store.send(.catalogChanged(.agents))
    #expect(asked.value == 0)

    await store.send(.agentsResponse(.success(Self.agents))) {
      $0.primaryAgents = Self.agents
      $0.agentSelection.listedDirectory = .init(directory: $0.effectiveDirectory)
      $0.agentSelection.$knownPrimaryAgents.withLock { $0 = Self.agents }
    }
    await store.send(.catalogChanged(.agents)) {
      $0.agentSelection.listedDirectory = nil
    }
    await store.receive(\.agentsRequested)
    release.continuation.yield()
    await store.receive(\.agentsResponse.success) {
      $0.primaryAgents = updated
      $0.agentSelection.listedDirectory = .init(directory: $0.effectiveDirectory)
      $0.agentSelection.$knownPrimaryAgents.withLock { $0 = updated }
    }
    #expect(asked.value == 1)
  }

  /// The chip mounts each time the composer expands: once its folder's list
  /// is in, mounting again asks the server for nothing.
  @Test
  func expandingTheComposerAgainDoesNotListAgentsAgain() async {
    defer { resetAgentKeys() }
    let asked = LockIsolated(0)
    let agents = Self.agents
    let store = TestStore(initialState: makeState(session: agentSession())) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.experimentalFeatures = .enabling([.agentSelection])
      $0.openCodeClient.primaryAgents = { _, _ throws(OpenCodeClientError) in
        asked.withValue { $0 += 1 }
        return agents
      }
    }
    await store.send(.agentsRequested)
    await store.receive(\.agentsResponse.success) {
      $0.primaryAgents = Self.agents
      $0.agentSelection.listedDirectory = .init(directory: $0.effectiveDirectory)
      $0.agentSelection.$knownPrimaryAgents.withLock { $0 = Self.agents }
    }
    await store.send(.agentsRequested)
    await store.send(.agentsRequested)
    #expect(asked.value == 1, "Listed once for the folder")
  }

  /// After the last try the failure is reported once, not retried forever.
  @Test
  func agentsRequestGivesUpAfterTheLastTry() async {
    defer { resetAgentKeys() }
    let tries = LockIsolated(0)
    let store = TestStore(initialState: makeState(session: agentSession())) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.experimentalFeatures = .enabling([.agentSelection])
      $0.openCodeClient.primaryAgents = { _, _ throws(OpenCodeClientError) in
        tries.withValue { $0 += 1 }
        throw OpenCodeClientError(message: "offline")
      }
    }
    await store.send(.agentsRequested)
    await store.receive(\.agentsResponse.failure)
    #expect(tries.value == SessionFeature.agentsAttempts)
  }

  /// Moving a new session's draft to another project lists that project's
  /// agents, not the ones of the project it started in (TestFlight build 702).
  @Test
  func aDraftMovedToAnotherProjectListsThatProjectsAgents() async {
    defer { resetAgentKeys() }
    let first = OpenCodeProject(id: "p1", name: "one", directory: "/srv/one")
    let second = OpenCodeProject(id: "p2", name: "two", directory: "/srv/two")
    let manager = [OpenCodeAutocompleteAgent(id: "manager", name: "Manager", mode: "primary")]
    let asked = LockIsolated<[String?]>([])
    var state = SessionFeature.State(server: testServer, draftProject: first, projects: [first, second])
    state.primaryAgents = Self.agents
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.experimentalFeatures = .enabling([.agentSelection])
      $0.openCodeClient.primaryAgents = { _, directory throws(OpenCodeClientError) in
        asked.withValue { $0.append(directory) }
        return manager
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.draftProjectTapped(second)) {
      $0.draftProject = second
      $0.primaryAgents = []
    }
    await store.receive(\.agentsRequested)
    await store.receive(\.agentsResponse.success) { $0.primaryAgents = manager }
    #expect(asked.value == ["/srv/two"])
  }

  /// The list is kept for Settings; a pick is remembered for its session.
  @Test
  func aPickIsRememberedForItsSession() async {
    defer { resetAgentKeys() }
    let store = agentStore(makeState(session: agentSession()), calls: .init([]))
    await store.send(.agentsResponse(.success(Self.agents))) {
      $0.primaryAgents = Self.agents
      $0.agentSelection.listedDirectory = .init(directory: $0.effectiveDirectory)
      $0.agentSelection.$knownPrimaryAgents.withLock { $0 = Self.agents }
    }
    #expect(store.state.currentAgentName == "Build")
    await store.send(.agentPicked("plan")) {
      $0.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": "plan"] }
    }
    #expect(store.state.currentAgentName == "Plan")
    #expect(store.state.sendAgent == "plan")
    // The one already chosen is no change.
    await store.send(.agentPicked("plan"))
  }

  /// A pick is applied just before the prompt; once the session has it,
  /// the next send switches nothing.
  @Test
  func aPickedAgentIsAppliedOnceBeforeThePrompt() async {
    defer { resetAgentKeys() }
    let calls = LockIsolated<[String]>([])
    let store = agentStore(makeState(session: agentSession(), draft: "hello"), calls: calls)
    await store.send(.agentPicked("plan")) {
      $0.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": "plan"] }
    }
    await store.send(.sendTapped) { expectOptimisticSend(&$0) }
    await store.receive(.agentApplied(sessionID: "ses_1", "plan")) {
      $0.session?.agent = "plan"
      $0.familySessions[0].agent = "plan"
    }
    await store.receive(.promptAdmitted(sessionID: "ses_1", messageID: Self.sentID, requestEpoch: 1)) {
      $0.promptStates[Self.sentID]?.admission = .admitted
    }
    #expect(calls.value == ["agent ses_1 plan", "prompt hello steer"])
    #expect(store.state.sendAgent == nil, "The session has it now")
    await store.skipInFlightEffects()
  }

  /// Back to the session's first agent: it's switched again, never left on
  /// the one picked in between.
  @Test
  func switchingBackToTheInitialAgentAppliesIt() async {
    defer { resetAgentKeys() }
    let calls = LockIsolated<[String]>([])
    var state = makeState(session: agentSession("plan"), draft: "hello")
    state.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": "plan"] }
    let store = agentStore(state, calls: calls)
    #expect(store.state.sendAgent == nil)
    await store.send(.agentPicked("build")) {
      $0.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": "build"] }
    }
    await store.send(.sendTapped) { expectOptimisticSend(&$0) }
    await store.receive(.agentApplied(sessionID: "ses_1", "build")) {
      $0.session?.agent = "build"
      $0.familySessions[0].agent = "build"
    }
    await store.receive(.promptAdmitted(sessionID: "ses_1", messageID: Self.sentID, requestEpoch: 1)) {
      $0.promptStates[Self.sentID]?.admission = .admitted
    }
    #expect(calls.value == ["agent ses_1 build", "prompt hello steer"])
    await store.skipInFlightEffects()
  }

  /// A refused agent fails the send, saying why, rather than posting it to
  /// the old agent. The pick keeps waiting.
  @Test
  func aRefusedAgentFailsTheSendWithoutPostingIt() async {
    defer { resetAgentKeys() }
    let calls = LockIsolated<[String]>([])
    var state = makeState(session: agentSession(), draft: "hello")
    state.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": "plan"] }
    let store = agentStore(state, calls: calls, refuseAgent: true)
    await store.send(.sendTapped) { expectOptimisticSend(&$0) }
    await store.receive(\.promptFailed) {
      $0.promptStates = [:]
      $0.isAwaitingReply = false
      $0.failedSends = [.init(
        pending: .init(messageID: Self.sentID, text: "hello", attachments: [], requestEpoch: 1, agent: "plan"),
        reason: "Couldn’t switch agent: Agent not found"
      )]
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: "ses_1", items: []))
    #expect(calls.value == ["agent ses_1 plan"], "Never posted")
    #expect(store.state.session?.agent == "build")
    #expect(store.state.sendAgent == "plan")
  }

  /// Off, nothing changes: even a remembered pick sends no switch.
  @Test
  func agentSelectionOffSendsNoAgent() async {
    defer { resetAgentKeys() }
    let calls = LockIsolated<[String]>([])
    var state = makeState(session: agentSession(), draft: "hello")
    state.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": "plan"] }
    let store = agentStore(state, enabled: false, calls: calls)
    await store.send(.agentsRequested)
    await store.send(.sendTapped) { expectOptimisticSend(&$0) }
    await store.receive(.promptAdmitted(sessionID: "ses_1", messageID: Self.sentID, requestEpoch: 1)) {
      $0.promptStates[Self.sentID]?.admission = .admitted
    }
    #expect(calls.value == ["prompt hello steer"])
    await store.skipInFlightEffects()
  }

  /// A queued send never switches the run it waits behind: its agent applies
  /// when its message starts.
  @Test
  func aQueuedSendAppliesItsAgentWhenItStarts() async {
    defer { resetAgentKeys() }
    let calls = LockIsolated<[String]>([])
    var state = makeState(session: agentSession(), draft: "Do this afterwards")
    state.isExternallyActive = true
    state.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": "plan"] }
    let store = agentStore(state, calls: calls)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.queueTapped)
    await store.receive(\.promptAdmitted)
    store.exhaustivity = .on
    #expect(calls.value == ["prompt Do this afterwards queue"], "The running turn keeps its agent")
    #expect(store.state.queuedAgentPicks == [Self.sentID: "plan"])

    // The run ends and the queued message starts: history has it.
    let epoch = store.state.promptStates[Self.sentID]?.requestEpoch ?? store.state.pendingPromptPositions[Self.sentID]?.requestEpoch
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.promptEchoResponse(
      sessionID: "ses_1", messageID: Self.sentID, requestEpoch: epoch ?? -1,
      items: [.userText(id: Self.sentID, text: "Do this afterwards")]
    ))
    store.exhaustivity = .on
    #expect(store.state.queuedAgentPicks.isEmpty)
    await store.receive(.agentApplied(sessionID: "ses_1", "plan")) {
      $0.session?.agent = "plan"
      $0.familySessions[0].agent = "plan"
    }
    #expect(calls.value.last == "agent ses_1 plan")
    await store.skipInFlightEffects()
  }

  /// Send Now makes a queued send a steer, which applies its agent at once;
  /// Move to Queue makes a waiting pick wait with the message again.
  @Test
  func sendNowAppliesAndMoveToQueueKeepsTheQueuedAgent() async {
    defer { resetAgentKeys() }
    let calls = LockIsolated<[String]>([])
    var state = makeState(session: agentSession(), draft: "Do this afterwards")
    state.isExternallyActive = true
    state.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": "plan"] }
    let store = agentStore(state, calls: calls)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.queueTapped)
    await store.receive(\.promptAdmitted)
    await store.send(.pendingInputSendNowTapped(Self.sentID))
    store.exhaustivity = .on
    #expect(store.state.queuedAgentPicks.isEmpty)
    await store.receive(.pendingInputsRequested(sessionID: "ses_1"))
    await store.receive(.agentApplied(sessionID: "ses_1", "plan")) {
      $0.session?.agent = "plan"
      $0.familySessions[0].agent = "plan"
    }
    #expect(calls.value.contains("agent ses_1 plan"))

    // A newer pick waits; Move to Queue takes it along.
    await store.send(.agentPicked("build")) {
      $0.agentSelection.$sessionAgents.withLock { $0 = ["ses_1": "build"] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingInputMoveToQueueTapped(Self.sentID))
    store.exhaustivity = .on
    #expect(store.state.queuedAgentPicks == [Self.sentID: "build"])
    await store.receive(.pendingInputsRequested(sessionID: "ses_1"))
    await store.skipInFlightEffects()
  }

  /// A draft starts with the Settings default, which its session then keeps.
  @Test
  func aDraftStartsWithTheDefaultAgent() async {
    defer { resetAgentKeys() }
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    var created = testSession(id: "ses_new", title: "Untitled session", directory: "/tmp/demo")
    created.agent = "build"
    var state = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    state.draft = "hello"
    state.agentSelection.$defaultAgentID.withLock { $0 = "plan" }
    let calls = LockIsolated<[String]>([])
    let store = agentStore(state, calls: calls)
    store.dependencies.openCodeClient.createSession = { [created] _, _, _ in created }
    #expect(store.state.currentAgentID == "plan")
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.receive(\.sessionCreated)
    store.exhaustivity = .on
    #expect(store.state.sessionAgents == ["ses_new": "plan"])
    #expect(store.state.draftAgent == nil)
    await store.receive(.agentApplied(sessionID: "ses_new", "plan")) {
      $0.session?.agent = "plan"
      $0.familySessions[0].agent = "plan"
    }
    await store.receive(.promptAdmitted(sessionID: "ses_new", messageID: Self.sentID, requestEpoch: 1)) {
      $0.promptStates[Self.sentID]?.admission = .admitted
    }
    #expect(calls.value == ["agent ses_new plan", "prompt hello steer"])
    await store.skipInFlightEffects()
  }
}
