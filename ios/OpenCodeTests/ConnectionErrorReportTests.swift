import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct ConnectionErrorReportTests {
  @Test
  func cancelledLookupReturnsImmediately() async {
    let started = ContinuousClock.now
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return await ConnectionFailureDetail.resolve("100.64.0.1")
    }
    #expect(await task.value.isEmpty)
    #expect(ContinuousClock.now - started < .seconds(0.5))
  }

  @Test
  func mixedDNSAnswersDoNotProveThePublicAddressWasTried() {
    let detail = ConnectionFailureDetail(url: URL(string: "https://studio.test.ts.net:4096")!,
      error: URLError(.timedOut), addresses: ["100.64.0.1", "34.117.59.81"])
    #expect(!detail.hasTailnetDNSMismatch)
    #expect(!detail.text.contains("Use Tailscale DNS"))
  }

  @Test
  func liveHealthFailureRetainsURLLoadingCodeWithoutRetrying() async throws {
    let fixture = WireFixture { _ in .failure(.timedOut) }
    defer { fixture.close() }
    let failure = await #expect(throws: OpenCodeClientError.self) {
      try await OpenCodeClient.liveValue.health(fixture.server)
    }
    let detail = try #require(failure?.connectionFailures.first)
    #expect(detail.endpoint == "https://\(fixture.host):443")
    #expect(detail.errorLabel == "URLError -1001 timedOut")
    #expect(failure?.transport == .timedOut)
    #expect(fixture.requests.count == 1)
    #expect(!detail.logSummary.contains(fixture.host))
  }

  @Test
  func httpFailuresStillIdentifyTheCandidate() {
    let detail = ConnectionFailureDetail(url: URL(string: "https://box.example")!,
      error: OpenCodeClientError(message: "The server rejected these credentials.", statusCode: 401))
    #expect(detail.text == "HTTP 401 · https://box.example:443\nResolved address: Unknown")
    #expect(!detail.hasTailnetDNSMismatch)
  }

  @Test(arguments: ["100.64.0.0", "100.127.255.255", "100.100.100.100",
                    "fd7a:115c:a1e0::1", "FD7A:115C:A1E0:ffff::1", "::ffff:100.64.0.1",
                    "fd7a:115c:a1e0::1%utun3", "::ffff:100.64.0.1%utun3"])
  func tailnetRanges(address: String) {
    #expect(ConnectionFailureDetail.isTailnetAddress(address))
  }

  @Test(arguments: ["100.63.255.255", "100.128.0.0", "34.117.59.81", "192.168.1.1",
                    "fd7a:115c:a1df::1", "fd7a:115c:a1e1::1", "2606:4700::1", "::1",
                    "::ffff:34.117.59.81", "::ffff:100.63.255.255", "::ffff:100.128.0.0"])
  func outsideTailnetRanges(address: String) {
    #expect(!ConnectionFailureDetail.isTailnetAddress(address))
    let detail = ConnectionFailureDetail(url: URL(string: "https://studio.test.ts.net:4096")!,
      error: URLError(.timedOut), addresses: [address])
    #expect(detail.hasTailnetDNSMismatch)
  }

  @Test(arguments: ["example.com", "ts.net", "not-ts.net", "studio.ts.net.example.com"])
  func otherHostsNeverGetTailnetAdvice(host: String) {
    let detail = ConnectionFailureDetail(url: URL(string: "https://\(host)")!,
      error: URLError(.timedOut), addresses: ["34.117.59.81"])
    #expect(!detail.hasTailnetDNSMismatch)
    #expect(!detail.text.contains("Use Tailscale DNS"))
  }

  @Test
  func unknownAndTailnetResolutionsDoNotClaimDNSMismatch() {
    for addresses in [[], ["100.64.1.2", "fd7a:115c:a1e0::2"]] {
      let detail = ConnectionFailureDetail(url: URL(string: "https://studio.test.ts.net")!,
        error: URLError(.cannotFindHost), addresses: addresses)
      #expect(!detail.hasTailnetDNSMismatch)
      #expect(detail.endpoint == "https://studio.test.ts.net:443")
      #expect(detail.errorLabel == "URLError -1003 cannotFindHost")
    }
  }

  @Test
  func shareableEvidenceAndLogProjectionKeepCredentialsOut() {
    let url = URL(string: "https://user:password@studio.test.ts.net:4096/auth/connect/pair-secret?token=secret#fragment")!
    let error = URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: url])
    let detail = ConnectionFailureDetail(url: url, error: error, addresses: ["34.117.59.81"])
    #expect(detail.errorLabel == "URLError -1001 timedOut")
    #expect(detail.endpoint == "https://studio.test.ts.net:4096")
    #expect(detail.text.contains("34.117.59.81"))
    #expect(detail.text.contains("Use Tailscale DNS settings"))
    for secret in ["user", "password", "pair-secret", "token=", "fragment"] {
      #expect(!detail.text.contains(secret))
    }
    #expect(detail.logSummary == "code=-1001 tailnetAddress=false")
    #expect(OpenCodeClient.logDescription(error) == "URLError -1001")
    for privateValue in ["studio", "ts.net", "4096", "34.117.59.81", "password", "pair-secret"] {
      #expect(!detail.logSummary.contains(privateValue))
      #expect(!OpenCodeClient.logDescription(error).contains(privateValue))
    }
  }

  @Test
  func connectionFailurePreservesEveryCandidateInStateAndReport() async {
    let server = OpenCodeServer(url: "https://studio.test.ts.net:4096", username: "opencode", password: "",
      alternateURLs: ["http://studio.local:4096"])
    let details = [
      ConnectionFailureDetail(url: URL(string: server.url)!, error: URLError(.timedOut), addresses: ["34.117.59.81"]),
      ConnectionFailureDetail(url: URL(string: "http://studio.local:4096")!, error: URLError(.cannotFindHost)),
    ]
    var state = AppFeature.State()
    state.connectionGeneration = 2
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { candidate throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: OpenCodeClientError.unreachableMessage,
          connectionFailures: details.filter { $0.endpoint == candidate.url })
      }
    }
    let error = OpenCodeClientError(message: OpenCodeClientError.unreachableMessage, connectionFailures: details)
    await store.send(.serverTapped(server)) {
      $0.load(server)
      $0.connection = .connecting
      $0.connectionGeneration = 3
      $0.connectionAttempt = .init(id: 3, server: server)
    }
    await store.receive(\.healthResponse) {
      $0.connectionAttempt = nil
      $0.connection = .failed(message: error.message,
        context: .init(server: server, phase: .connect, attempt: 3, details: details))
    }
    await store.send(.healthResponse(attemptID: 2, .failure(.unreachable(.notSent))))
    let report = store.state.errorReport(appVersion: "1", build: "2", generatedAt: Date(timeIntervalSince1970: 0))!
    #expect(report.contains("Candidate 1: URLError -1003 cannotFindHost · http://studio.local:4096"))
    #expect(report.contains("Candidate 2: URLError -1001 timedOut · https://studio.test.ts.net:4096"))
    #expect(report.contains("Resolved address (lookup after failure): 34.117.59.81"))
    await store.finish()
  }

  @Test
  func reportContainsOnlySafeTargetAndExplicitMetadata() {
    let server = OpenCodeServer(
      url: "https://url-user:url-password@box.example:4096/private/path?token=query-secret#fragment-secret",
      username: "auth-user", password: "auth-password"
    )
    var state = AppFeature.State()
    state.connection = .failed(
      message: "Server returned HTTP 503.",
      context: .init(server: server, phase: .loadSessions, attempt: 7)
    )

    #expect(state.errorReport(appVersion: "1.2.3", build: "45", generatedAt: Date(timeIntervalSince1970: 0)) == """
      OpenCode connection error
      App: OpenCode 1.2.3 (45)
      Report generated at: 1970-01-01T00:00:00Z
      Phase: Load sessions
      Server: box.example:4096
      Attempt: 7

      Message:
      Server returned HTTP 503.
      """)
  }

  @Test(arguments: [
    "not a URL with private data",
    "https://",
    "https://example.com:invalid/private?secret=value",
    "file:///private/secret",
    "https://box%0Asecret.example/private",
    "https://box%40secret.example/private",
    "https://user:userinfo-secret@:invalid/path?token=query-secret",
    "not-a-url?token=query-secret",
  ])
  func malformedAddressesNeverFallBackToRawInput(url: String) {
    let context = AppFeature.FailureContext(
      server: .init(url: url, username: "private", password: "secret"), phase: .connect, attempt: 1,
      details: [ConnectionFailureDetail(url: URL(string: "https://safe.example")!, error: URLError(.badURL))]
    )
    #expect(context.target == "Unavailable (invalid address)")
    #expect(context.friendlyName == "server")
    var state = AppFeature.State()
    state.connection = .failed(message: "Couldn’t connect", context: context)
    let report = state.errorReport(appVersion: "1", build: "2", generatedAt: .distantPast)!
    #expect(report.contains("Couldn’t connect to server\n"))
    #expect(!report.contains("userinfo-secret"))
    #expect(!report.contains("query-secret"))
  }

  @Test
  func targetPreservesIPv6PortAndLongHostnameWithoutTruncation() {
    let ipv6 = AppFeature.FailureContext(
      server: .init(url: "http://[::1]:4096/private?token=secret", username: "", password: ""),
      phase: .connect, attempt: 1
    )
    #expect(ipv6.target == "[::1]:4096")
    let host = String(repeating: "long-hostname.", count: 12) + "example.com"
    let long = AppFeature.FailureContext(
      server: .init(url: "https://\(host):8443/private", username: "", password: ""),
      phase: .connect, attempt: 2
    )
    #expect(long.target == "\(host):8443")
  }

  @Test(arguments: [false, true])
  func acceptedFailureKeepsItsTargetAfterStaleResponsesAndFormEdits(afterHealth: Bool) async {
    let first = OpenCodeServer(url: "https://a.example", username: "alice", password: "a-secret")
    let selected = OpenCodeServer(
      url: "https://b.example/private?token=secret", username: "bob", password: "b-secret",
      alternateURLs: ["https://b-alternate.example:4096"]
    )
    let winner = selected.at(url: "https://b-alternate.example:4096")
    var state = AppFeature.State()
    state.connectionGeneration = 2
    state.connectionAttempt = .init(id: 2, server: selected)
    state.connection = afterHealth ? .loadingHome(winner) : .connecting
    // The failure context must come from the attempt, not these unrelated fields.
    state.serverURL = "https://form.example/private?token=other-secret"
    state.username = "form-user"
    state.password = "form-secret"
    let store = TestStore(initialState: state) { AppFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let error = OpenCodeClientError(message: "Server returned HTTP 503.")

    if afterHealth {
      await store.send(.homeResponse(attemptID: 2, .failure(error)))
    } else {
      await store.send(.healthResponse(attemptID: 2, .failure(error)))
    }
    let expected = AppFeature.FailureContext(
      server: afterHealth ? winner : selected, phase: afterHealth ? .loadSessions : .connect, attempt: 2
    )
    #expect(store.state.errorContext == expected)

    await store.send(.healthResponse(attemptID: 1, .success(first)))
    await store.send(.healthResponse(attemptID: 1, .failure(.init(message: "Stale A health failure"))))
    await store.send(.homeResponse(attemptID: 1, .success(.init(projects: [], sessions: [], activeSessionIDs: []))))
    await store.send(.homeResponse(attemptID: 1, .failure(.init(message: "Stale A home failure"))))
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed("https://edited.example")))

    #expect(store.state.errorContext == expected)
    #expect(store.state.errorMessage == error.message)
    let report = store.state.errorReport(appVersion: "1", build: "2", generatedAt: Date(timeIntervalSince1970: 0))
    #expect(report?.contains("Server: \(afterHealth ? "b-alternate.example:4096" : "b.example")") == true)
    #expect(report?.contains("Attempt: 2") == true)
    #expect(report?.contains("secret") == false)
    #expect(report?.contains("form.example") == false)
    #expect(report?.contains("edited.example") == false)
    await store.finish()
  }

  @Test
  func invalidPairingCodeReportsOnlyTheSafeMessage() async {
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pairingCodeScanned("invalid QR containing a private password"))
    #expect(store.state.errorContext == nil)
    let report = store.state.errorReport(appVersion: "1", build: "2", generatedAt: Date(timeIntervalSince1970: 0))
    #expect(report?.contains("That isn’t an OpenCode pairing code.") == true)
    #expect(report?.contains("private password") == false)
    #expect(report?.contains("Server:") == false)
    #expect(report?.contains("Attempt:") == false)
    await store.finish()
  }
}
