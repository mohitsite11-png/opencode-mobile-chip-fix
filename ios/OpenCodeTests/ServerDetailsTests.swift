import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Settings › Developer › Server Details (OC-513).
@MainActor
@Suite("Server Details")
struct ServerDetailsTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "secret")

  nonisolated private static let capabilities = OpenCodeServerCapabilities(
    location: "/Users/kit",
    mcpServers: [
      OpenCodeMCPServer(name: "github", status: .connected),
      OpenCodeMCPServer(name: "playwright", status: .disabled),
    ],
    skills: [OpenCodeAutocompleteSkill(id: "puckett", name: "puckett", description: "Interface Craft")],
    accounts: [OpenCodeAccount(integrationID: "openai", provider: "OpenAI", label: "default", method: .oauth)]
  )

  @Test func decodesEveryMCPStatus() throws {
    let json = Data("""
    {"location":{"directory":"/Users/kit"},"data":[
      {"name":"a","status":{"status":"connected"}},
      {"name":"b","status":{"status":"pending"}},
      {"name":"c","status":{"status":"disabled"}},
      {"name":"d","status":{"status":"failed","error":"exited"}},
      {"name":"e","status":{"status":"needs_auth","error":"Sign in"},"integrationID":"linear"},
      {"name":"f","status":{"status":"later"}}
    ]}
    """.utf8)
    let payload = try OpenCodeClient.decoded(OpenCodeClient.LocatedPayload<[OpenCodeClient.MCPServerPayload]>.self, from: json)
    #expect(payload.location?.directory == "/Users/kit")
    #expect(payload.data.map(\.server.status) == [
      .connected, .pending, .disabled, .failed("exited"), .needsAuth("Sign in"), .unknown("later"),
    ])
    #expect(payload.data[4].server.integrationID == "linear")
  }

  @Test func decodesCredentialAndEnvironmentAccounts() throws {
    let json = Data("""
    {"location":{"directory":"/Users/kit"},"data":[
      {"id":"opencode","name":"OpenCode Console","methods":[],"connections":[
        {"type":"credential","id":"cred_1","label":"Anomaly","method":"oauth"}]},
      {"id":"openai","name":"OpenAI","methods":[],"connections":[
        {"type":"credential","id":"cred_2","label":"default","method":"oauth"},
        {"type":"env","name":"OPENAI_API_KEY"}]},
      {"id":"linear","name":"Linear","methods":[],"connections":[]}
    ]}
    """.utf8)
    let payload = try OpenCodeClient.decoded(OpenCodeClient.LocatedPayload<[OpenCodeClient.IntegrationPayload]>.self, from: json)
    let accounts = payload.data.flatMap(\.accounts)
    #expect(accounts.map(\.provider) == ["OpenCode Console", "OpenAI", "OpenAI"])
    #expect(accounts.map(\.method) == [.oauth, .oauth, .environment])
    #expect(accounts.map(\.subtitle) == ["Anomaly", nil, "Key from OPENAI_API_KEY"])
  }

  @Test func loadsOnceOnAppear() async {
    let store = TestStore(initialState: ServerDetailsFeature.State(server: server)) {
      ServerDetailsFeature()
    } withDependencies: {
      $0.openCodeClient.serverCapabilities = { _ in Self.capabilities }
    }
    await store.send(.task) { $0.isLoading = true }
    await store.receive(\.loaded) {
      $0.isLoading = false
      $0.capabilities = Self.capabilities
    }
    await store.send(.task)
  }

  @Test func loadFailureKeepsTheError() async {
    let store = TestStore(initialState: ServerDetailsFeature.State(server: server)) {
      ServerDetailsFeature()
    } withDependencies: {
      $0.openCodeClient.serverCapabilities = { _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
    }
    await store.send(.task) { $0.isLoading = true }
    await store.receive(\.loadFailed) {
      $0.isLoading = false
      $0.error = "Offline"
    }
  }

  @Test func connectingAnMCPServerRereadsTheList() async {
    let calls = LockIsolated<[String]>([])
    var connected = Self.capabilities
    connected.mcpServers[1].status = .connected
    let reloaded = connected
    var initial = ServerDetailsFeature.State(server: server)
    initial.capabilities = Self.capabilities
    let store = TestStore(initialState: initial) {
      ServerDetailsFeature()
    } withDependencies: {
      $0.openCodeClient.setMCPConnected = { _, name, isConnected in
        calls.withValue { $0.append("\(name):\(isConnected)") }
      }
      $0.openCodeClient.serverCapabilities = { _ in reloaded }
    }
    await store.send(.connectTapped("playwright")) {
      $0.changingMCP = ["playwright"]
    }
    await store.receive(\.mcpChanged) {
      $0.changingMCP = []
      $0.isLoading = true
    }
    await store.receive(\.loaded) {
      $0.isLoading = false
      $0.capabilities = reloaded
    }
    #expect(calls.value == ["playwright:true"])
  }

  @Test func failedMCPChangeSaysWhich() async {
    var initial = ServerDetailsFeature.State(server: server)
    initial.capabilities = Self.capabilities
    let store = TestStore(initialState: initial) {
      ServerDetailsFeature()
    } withDependencies: {
      $0.openCodeClient.setMCPConnected = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "404")
      }
      $0.openCodeClient.serverCapabilities = { _ in Self.capabilities }
    }
    await store.send(.disconnectTapped("github")) {
      $0.changingMCP = ["github"]
    }
    await store.receive(\.mcpChangeFailed) {
      $0.changingMCP = []
      $0.mcpError = "Couldn’t change github"
      $0.isLoading = true
    }
    await store.receive(\.loaded) {
      $0.isLoading = false
    }
  }

  @Test func problemsListSignInFirstAndHideWhileConnecting() {
    var state = ServerDetailsFeature.State(server: server)
    state.capabilities = OpenCodeServerCapabilities(
      location: nil,
      mcpServers: [
        OpenCodeMCPServer(name: "sentry", status: .failed("exited")),
        OpenCodeMCPServer(name: "github", status: .connected),
        OpenCodeMCPServer(name: "linear", status: .needsAuth("Sign in"), integrationID: "linear"),
      ],
      skills: [],
      accounts: []
    )
    #expect(state.problems.map(\.name) == ["linear", "sentry"])
    state.changingMCP = ["sentry"]
    #expect(state.problems.map(\.name) == ["linear"])
    #expect(state.mcpServers.first { $0.name == "sentry" }?.status == .pending)
  }

  private static let needsAuth = OpenCodeServerCapabilities(
    location: nil,
    mcpServers: [OpenCodeMCPServer(name: "linear", status: .needsAuth("Sign in"), integrationID: "linear")],
    skills: [],
    accounts: []
  )

  @Test func signInOpensThePageWaitsForItThenConnects() async {
    let clock = TestClock()
    let opened = LockIsolated<[URL]>([])
    let polls = LockIsolated(0)
    let connected = LockIsolated<[String]>([])
    let attempt = OpenCodeOAuthAttempt(attemptID: "att_1", url: URL(string: "https://linear.app/oauth")!, instructions: "", mode: .auto)
    var reloaded = Self.needsAuth
    reloaded.mcpServers[0].status = .connected
    let after = reloaded
    var initial = ServerDetailsFeature.State(server: server)
    initial.capabilities = Self.needsAuth
    let store = TestStore(initialState: initial) {
      ServerDetailsFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.openURL = OpenURLEffect { url in opened.withValue { $0.append(url) }; return true }
      $0.openCodeClient.startIntegrationOAuth = { _, id in
        #expect(id == "linear")
        return attempt
      }
      $0.openCodeClient.integrationOAuthStatus = { _, _, _ in
        polls.withValue { $0 += 1 }
        return polls.value >= 2 ? .complete : .pending
      }
      $0.openCodeClient.setMCPConnected = { _, name, _ in connected.withValue { $0.append(name) } }
      $0.openCodeClient.serverCapabilities = { _ in after }
    }
    let signIn = ServerDetailsFeature.SignIn(mcp: "linear", integrationID: "linear", attempt: attempt)
    await store.send(.signInTapped("linear")) {
      $0.changingMCP = ["linear"]
      $0.signingIn = "linear"
    }
    await store.receive(\.signInStarted) { $0.signIn = signIn }
    await clock.advance(by: .seconds(4))
    await store.receive(\.signInFinished) {
      $0.signIn = nil
      $0.signingIn = nil
    }
    await store.receive(\.mcpChanged) {
      $0.changingMCP = []
      $0.isLoading = true
    }
    await store.receive(\.loaded) {
      $0.isLoading = false
      $0.capabilities = after
    }
    #expect(opened.value == [attempt.url])
    #expect(connected.value == ["linear"])
  }

  @Test func codeSignInCanBeCancelled() async {
    let cancelled = LockIsolated<[String]>([])
    let attempt = OpenCodeOAuthAttempt(attemptID: "att_2", url: URL(string: "https://example.com/device")!, instructions: "Paste the code", mode: .code)
    var initial = ServerDetailsFeature.State(server: server)
    initial.capabilities = Self.needsAuth
    let store = TestStore(initialState: initial) {
      ServerDetailsFeature()
    } withDependencies: {
      $0.openURL = OpenURLEffect { _ in true }
      $0.openCodeClient.startIntegrationOAuth = { _, _ in attempt }
      $0.openCodeClient.cancelIntegrationOAuth = { _, _, id in cancelled.withValue { $0.append(id) } }
    }
    await store.send(.signInTapped("linear")) {
      $0.changingMCP = ["linear"]
      $0.signingIn = "linear"
    }
    await store.receive(\.signInStarted) {
      $0.signIn = ServerDetailsFeature.SignIn(mcp: "linear", integrationID: "linear", attempt: attempt)
      $0.awaitingCode = true
    }
    await store.send(.codeCancelled) {
      $0.awaitingCode = false
      $0.signIn = nil
      $0.signingIn = nil
      $0.changingMCP = []
    }
    await store.finish()
    #expect(cancelled.value == ["att_2"])
  }

  @Test func failedSignInSaysWhich() async {
    var initial = ServerDetailsFeature.State(server: server)
    initial.capabilities = Self.needsAuth
    let store = TestStore(initialState: initial) {
      ServerDetailsFeature()
    } withDependencies: {
      $0.openCodeClient.startIntegrationOAuth = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "nope") }
    }
    await store.send(.signInTapped("linear")) {
      $0.changingMCP = ["linear"]
      $0.signingIn = "linear"
    }
    await store.receive(\.signInFinished) {
      $0.changingMCP = []
      $0.signingIn = nil
      $0.mcpError = "Couldn’t sign in to linear"
    }
  }

  @Test func brandsUseKnownMarksElseMonograms() {
    let github = ServerBrand.mcp("github-enterprise") { _ in true }
    #expect(github.name == "GitHub")
    #expect(github.asset == "mcp-github")
    let custom = ServerBrand.mcp("browser-control") { _ in true }
    #expect(custom.asset == nil)
    #expect(custom.monogram == "BC")
    #expect(ServerBrand.monogram("exa") == "Ex")
    #expect(ServerBrand.mcp("browser-control") { _ in true } == custom, "Monogram colours are stable")
  }

  @Test func leavingThePageStopsSignInPolling() async {
    let clock = TestClock()
    let polls = LockIsolated(0)
    let cancelled = LockIsolated<[String]>([])
    let attempt = OpenCodeOAuthAttempt(attemptID: "att_3", url: URL(string: "https://linear.app/oauth")!, instructions: "", mode: .auto)
    var initial = ServerDetailsFeature.State(server: server)
    initial.capabilities = Self.needsAuth
    let store = TestStore(initialState: initial) {
      ServerDetailsFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.openURL = OpenURLEffect { _ in true }
      $0.openCodeClient.startIntegrationOAuth = { _, _ in attempt }
      $0.openCodeClient.integrationOAuthStatus = { _, _, _ in
        polls.withValue { $0 += 1 }
        return .pending
      }
      $0.openCodeClient.cancelIntegrationOAuth = { _, _, id in cancelled.withValue { $0.append(id) } }
    }
    await store.send(.signInTapped("linear")) {
      $0.changingMCP = ["linear"]
      $0.signingIn = "linear"
    }
    await store.receive(\.signInStarted) {
      $0.signIn = ServerDetailsFeature.SignIn(mcp: "linear", integrationID: "linear", attempt: attempt)
    }
    await clock.advance(by: .seconds(2))
    await store.send(.disappeared) {
      $0.changingMCP = []
      $0.signingIn = nil
      $0.signIn = nil
    }
    let pollsAtLeave = polls.value
    await clock.advance(by: .seconds(60))
    await store.finish()
    #expect(polls.value == pollsAtLeave)
    #expect(cancelled.value == ["att_3"])
  }

  @Test func leavingWhileLoadingCancelsTheRead() async {
    let store = TestStore(initialState: ServerDetailsFeature.State(server: server)) {
      ServerDetailsFeature()
    } withDependencies: {
      $0.openCodeClient.serverCapabilities = { _ in
        try? await Task.sleep(for: .seconds(60))
        return Self.capabilities
      }
    }
    await store.send(.task) { $0.isLoading = true }
    await store.send(.disappeared) { $0.isLoading = false }
    await store.finish()
  }

  @Test func onlyMCPConnectIsRetriedWhenUnsent() {
    #expect(OpenCodeClient.mcpConnectionIdempotency(connected: true) == .unsafe)
    #expect(OpenCodeClient.mcpConnectionIdempotency(connected: false) == .idempotent)
  }
}
