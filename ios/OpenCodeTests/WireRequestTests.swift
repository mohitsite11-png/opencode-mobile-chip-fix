import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Exact request bodies and failure handling for the live HTTP transport,
/// captured below URLSession.
struct WireRequestTests {

  @Test func previewEnrollmentExchangesOnlyPublicKeysOnTheSavedHTTPSOrigin() async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: #"{"output":{"publicKey":"server-public"}}"#) }
    defer { fixture.close() }
    let url = try #require(URL(string: "https://relay.example/v2/notify/sealed"))
    var server = fixture.server
    server.alternateURLs = [server.url]
    server.url = "http://local.example"
    let key = try await OpenCodeClient.pairNotificationPreview(server: server, callbackURL: url, ref: "ref", publicKey: "phone-public")
    #expect(key == "server-public")
    let request = try #require(fixture.requests.first)
    #expect(request.route == "POST /api/rpc/mobile-notifications/pair")
    #expect(try request.json() == ["input": ["ref": "ref", "publicKey": "phone-public", "callbackURL": url.absoluteString]] as NSDictionary)
    server.alternateURLs = []
    await #expect(throws: OpenCodeClientError.self) {
      try await OpenCodeClient.pairNotificationPreview(server: server, callbackURL: url, ref: "ref", publicKey: "phone-public")
    }
    #expect(fixture.requests.count == 1)
  }

  @Test func restoringACallbackWithoutItsDeviceKeyMintsANewCapability() {
    let relay = URL(string: "https://relay.example")!, now = Date(timeIntervalSince1970: 100)
    let cached = SessionNotifications.Callback(url: relay.appending(path: "v2/notify/test"), expiresAt: now.addingTimeInterval(30 * 86400), token: "device", environment: "development", phonePublicKey: "old")
    func reuse(_ publicKey: String?) -> Bool {
      cached.isReusable(token: "device", environment: "development", publicKey: publicKey, relay: relay, now: now)
    }
    #expect(reuse("old"))
    #expect(!reuse("new"))
    #expect(reuse(nil), "A temporarily locked keychain is not a new device identity")
  }

  @Test func oldOrForeignNotificationCapabilitiesNeverReachAPrompt() {
    let relay = URL(string: "https://relay.example")!
    #expect(SessionNotifications.isEncryptedCallback(relay.appending(path: "v2/notify/a_B-3"), relay: relay))
    for address in ["https://relay.example/v1/notify/abc", "http://relay.example/v2/notify/abc",
                    "https://relay.example:444/v2/notify/abc", "https://other.example/v2/notify/abc",
                    "https://user@relay.example/v2/notify/abc", "https://relay.example/v2/notify/a%2Fb",
                    "https://relay.example/v2/notify/abc?extra=1", "https://relay.example/v2/notify/abc#extra"] {
      #expect(!SessionNotifications.isEncryptedCallback(URL(string: address)!, relay: relay))
    }
  }

  @Test func phoneSendCarriesItsNotificationCallback() async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: "{}") }
    defer { fixture.close() }
    let callback = URL(string: "https://relay.example/v2/notify/sealed")!

    try await PromptNotification.$callbackURL.withValue(callback) {
      try await OpenCodeClient.liveValue.sendPrompt(fixture.server, "ses_1", "hello", [], [], "msg_1", .steer)
    }

    let request = try #require(fixture.requests.first)
    #expect(try request.json() == [
      "id": "msg_1", "text": "hello", "delivery": "steer",
      "metadata": ["notification": ["callbackURL": callback.absoluteString]],
    ] as NSDictionary)
  }

  @Test func aSendToAFolderThatIsGoneSaysSo() async throws {
    let fixture = WireFixture { _ in
      .json(status: 404, body: #"{"_tag":"LocationNotFoundError","location":{"directory":"/work/linked"},"message":"Location not found: /work/linked"}"#)
    }
    defer { fixture.close() }

    await #expect {
      try await OpenCodeClient.liveValue.sendPrompt(fixture.server, "ses_1", "hello", [], [], "msg_1", .steer)
    } throws: { error in
      guard let error = error as? OpenCodeClientError else { return false }
      return error.isLocationMissing && error.statusCode == 404 && error.message == OpenCodeClientError.folderGoneMessage
    }
    // A bare 404 (a missing route or message) isn't a missing folder.
    #expect(!OpenCodeClientError.isLocationMissing(status: 404, body: Data()))
    #expect(!OpenCodeClientError.isLocationMissing(status: 404, body: Data(#"{"_tag":"NotFoundError"}"#.utf8)))
    #expect(!OpenCodeClientError.isLocationMissing(status: 400, body: Data(#"{"_tag":"LocationNotFoundError"}"#.utf8)))
  }

  @Test func movingASessionPostsItsNewFolderOnce() async throws {
    let fixture = WireFixture { _ in .status(204) }
    defer { fixture.close() }

    try await OpenCodeClient.liveValue.moveSession(fixture.server, "ses_1", "/work/repo")

    let request = try #require(fixture.requests.first)
    #expect(fixture.requests.count == 1)
    #expect(request.route == "POST /api/session/ses_1/move")
    #expect(try request.json() == ["directory": "/work/repo"] as NSDictionary)
  }

  @Test(arguments: [
    (#"{"data":[{"id":"opencode.plan","state":{"status":"active"}},{"source":{"type":"x"}},{"id":"opencode-notify-callback","state":{"status":"active"}}]}"#, OpenCodeNotifyPluginStatus.active),
    (#"{"data":[{"id":"opencode-notify-callback","state":{"status":"failed"}}]}"#, .inactive),
    (#"{"data":[{"id":"opencode.plan","state":{"status":"active"}}]}"#, .missing),
  ])
  func notifyPluginStatusReadsThePluginList(body: String, expected: OpenCodeNotifyPluginStatus) async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: body) }
    defer { fixture.close() }

    let status = try await OpenCodeClient.liveValue.notifyPluginStatus(fixture.server)

    #expect(status == expected)
    let request = try #require(fixture.requests.first)
    #expect(request.method == "GET")
    #expect(request.path == "/api/plugin")
    #expect(request.query == nil, "A location-scoped read would boot that location's services")
  }

  /// Stop asks the server to resume steering messages, as the web app and
  /// the TUI do, and reads whether a run was going.
  @Test(arguments: [true, false])
  func interruptResumesSteeringAndReadsWhetherARunWasGoing(_ interrupted: Bool) async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: #"{"interrupted":\#(interrupted)}"#) }
    defer { fixture.close() }

    let result = try await OpenCodeClient.liveValue.interrupt(fixture.server, "ses_1")

    #expect(result == interrupted)
    let request = try #require(fixture.requests.first)
    #expect(fixture.requests.count == 1)
    #expect(request.method == "POST")
    #expect(request.path == "/api/session/ses_1/interrupt")
    #expect(request.queryItems == [URLQueryItem(name: "resume", value: "true")])
  }

  @Test func interruptWithoutItsAnswerIsAnError() async {
    let fixture = WireFixture { _ in .json(status: 200, body: "{}") }
    defer { fixture.close() }

    await #expect(throws: OpenCodeClientError.self) {
      _ = try await OpenCodeClient.liveValue.interrupt(fixture.server, "ses_1")
    }
  }

  @Test func sendsWithoutACallbackCarryNoNotificationMetadata() async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: "{}") }
    defer { fixture.close() }

    _ = try await OpenCodeClient.liveValue.sendDeliveredPrompt(fixture.server, "ses_1", "steer", .steer)

    let body = try #require(fixture.requests.first).json()
    #expect(body["metadata"] == nil)
  }

  @Test(arguments: [OpenCodeDelivery.steer, .queue])
  func composerPromptPostsFilesAndExplicitDelivery(_ delivery: OpenCodeDelivery) async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: "{}") }
    defer { fixture.close() }
    let image = OpenCodeOutgoingAttachment(data: Data([1, 2]), mime: "image/png")

    try await OpenCodeClient.liveValue.sendPrompt(fixture.server, "ses_1", "hello", [image], [], "msg_1", delivery)

    let request = try #require(fixture.requests.first)
    #expect(fixture.requests.count == 1)
    #expect(request.method == "POST")
    #expect(request.path == "/api/session/ses_1/prompt")
    #expect(try request.json() == [
      "id": "msg_1", "text": "hello", "files": [["uri": image.dataURL]], "delivery": delivery.rawValue,
    ] as NSDictionary)
  }

  @Test func voicePromptPostsDeliveryWithGeneratedID() async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: "{}") }
    defer { fixture.close() }

    let messageID = try await OpenCodeClient.liveValue.sendDeliveredPrompt(fixture.server, "ses_1", "steer", .steer)

    let request = try #require(fixture.requests.first)
    #expect(messageID.hasPrefix("msg_"))
    #expect(request.path == "/api/session/ses_1/prompt")
    #expect(try request.json() == ["id": messageID, "text": "steer", "delivery": "steer"] as NSDictionary)
  }

  @Test func runningShellsReadOnlyTheSessionLocation() async throws {
    let fixture = WireFixture { _ in
      .json(status: 200, body: #"{"location":{"directory":"/a b"},"data":[{"id":"sh_1","status":"running","command":"bun dev","cwd":"/a b","shell":"/bin/zsh","file":"/tmp/o","metadata":{"sessionID":"ses_1"},"time":{"started":1}},{"id":"sh_2","status":"exited","command":"ls","cwd":"/a b","shell":"/bin/zsh","file":"/tmp/p","metadata":{},"time":{"started":1}}]}"#)
    }
    defer { fixture.close() }

    let shells = try await OpenCodeClient.liveValue.runningShells(fixture.server, "/a b")

    #expect(shells == [OpenCodeShell(
      id: "sh_1", command: "bun dev", sessionID: "ses_1", isListed: true, startedAt: Date(timeIntervalSince1970: 0.001)
    )])
    let request = try #require(fixture.requests.first)
    #expect(request.method == "GET")
    #expect(request.path == "/api/shell")
    #expect(request.queryItems == [URLQueryItem(name: "location[directory]", value: "/a b")])
  }

  @Test func shellDetailOutputAndStopUseTheShellRoutes() async throws {
    let fixture = WireFixture { request in
      switch (request.method, request.path) {
      case ("GET", "/api/shell/sh_1"):
        .json(status: 200, body: #"{"location":{"directory":"/a b"},"data":{"id":"sh_1","status":"exited","command":"bun test","cwd":"/a b","shell":"/bin/zsh","file":"/tmp/o","exit":1,"metadata":{"sessionID":"ses_1"},"time":{"started":1000,"completed":4000}}}"#)
      case ("GET", "/api/shell/sh_1/output"):
        .json(status: 200, body: #"{"location":{"directory":"/a b"},"data":{"output":"FAIL\n","cursor":105,"size":105,"truncated":false}}"#)
      default:
        .json(status: 204, body: "")
      }
    }
    defer { fixture.close() }

    let shell = try await OpenCodeClient.liveValue.shell(fixture.server, "/a b", "sh_1")
    #expect(shell.status == .exited)
    #expect(shell.exitCode == 1)
    #expect(shell.startedAt == Date(timeIntervalSince1970: 1))
    #expect(shell.completedAt == Date(timeIntervalSince1970: 4))
    let page = try await OpenCodeClient.liveValue.shellOutput(fixture.server, "/a b", "sh_1", 100, 65_536)
    #expect(page == OpenCodeShellOutputPage(output: "FAIL\n", cursor: 105, size: 105))
    try await OpenCodeClient.liveValue.stopShell(fixture.server, "/a b", "sh_1")
    try await OpenCodeClient.liveValue.moveToBackground(fixture.server, "ses_1")

    let requests = fixture.requests
    #expect(requests.map(\.route) == [
      "GET /api/shell/sh_1", "GET /api/shell/sh_1/output", "DELETE /api/shell/sh_1", "POST /api/session/ses_1/background",
    ])
    #expect(requests[1].queryItems == [
      URLQueryItem(name: "location[directory]", value: "/a b"),
      URLQueryItem(name: "cursor", value: "100"),
      URLQueryItem(name: "limit", value: "65536"),
    ])
    #expect(requests[2].queryItems == [URLQueryItem(name: "location[directory]", value: "/a b")])
  }

  @Test func serverEndpointReplacesPathQueryAndFragment() {
    let server = OpenCodeServer(url: "  https://host.example:4096/base?token=x#part \n", username: "u", password: "p")
    #expect(server.endpoint(path: "/api/event")?.absoluteString == "https://host.example:4096/api/event")
    #expect(server.endpoint(path: "/api/model", query: [URLQueryItem(name: "directory", value: "/a b")])?.absoluteString
      == "https://host.example:4096/api/model?directory=/a%20b")
    #expect(server.basicAuthorization == "Basic " + Data("u:p".utf8).base64EncodedString())
    #expect(OpenCodeServer(url: "https://host.example", username: "u", password: "").basicAuthorization == nil)
    for url in ["ftp://example.invalid", "https://", "not a url"] {
      #expect(OpenCodeServer(url: url, username: "", password: "").endpoint(path: "/api/event") == nil)
    }
  }

  @Test func imageRequestReadsProjectFilesThroughTheServer() {
    let server = OpenCodeServer(url: "https://host.example:4096", username: "u", password: "p")
    let file = server.imageRequest(for: "/work/proj/shots/a b/ü 100%.png", in: "/work/proj")
    #expect(file?.url?.absoluteString
      == "https://host.example:4096/api/fs/read/shots/a%20b/%C3%BC%20100%25.png?location%5Bdirectory%5D=/work/proj")
    #expect(file?.value(forHTTPHeaderField: "Authorization") == server.basicAuthorization)
    #expect(server.imageRequest(for: "file:///work/proj/a%20b.png", in: "/work/proj")?.url?.path == "/api/fs/read/a b.png")
    #expect(server.imageRequest(for: "sandbox:docs/x.png", in: "/work/proj")?.url?.path == "/api/fs/read/docs/x.png")
    #expect(server.imageRequest(for: "/elsewhere/x.png", in: "/work/proj") == nil)
    #expect(server.imageRequest(for: "x.png", in: nil) == nil)

    let remote = server.imageRequest(for: "https://cdn.example/x.png", in: nil)
    #expect(remote?.url?.absoluteString == "https://cdn.example/x.png")
    #expect(remote?.value(forHTTPHeaderField: "Authorization") == nil)
  }

  @Test func assistantReplyStopsAtNextUserMessageSoSteersDoNotDuplicateFinalAnswer() async throws {
    let voice1 = VoiceHandoff.format(instruction: "First voice request", transcriptDelta: [])
    let voice2 = VoiceHandoff.format(instruction: "Second voice request", transcriptDelta: [])
    let voice3 = VoiceHandoff.format(instruction: "Third voice request", transcriptDelta: [])
    struct Message: Encodable {
      struct Part: Encodable {
        var type: String
        var text: String?
      }
      var id: String
      var type: String
      var time = ["created": 1]
      var content: [Part]
    }
    struct Payload: Encodable { var data: [Message] }
    let payload = Payload(data: [
      Message(id: "msg_a4", type: "assistant", content: [.init(type: "text", text: "Final answer after typed steer.")]),
      Message(id: "msg_typed", type: "user", content: [.init(type: "text", text: "Typed composer steer mid-run")]),
      Message(id: "msg_a3", type: "assistant", content: [.init(type: "text", text: nil)]),
      Message(id: "msg_3", type: "user", content: [.init(type: "text", text: voice3)]),
      Message(id: "msg_a2", type: "assistant", content: [.init(type: "text", text: "Interim answer for second request.")]),
      Message(id: "msg_2", type: "user", content: [.init(type: "text", text: voice2)]),
      Message(id: "msg_a1", type: "assistant", content: [.init(type: "text", text: nil)]),
      Message(id: "msg_1", type: "user", content: [.init(type: "text", text: voice1)]),
    ])
    let body = String(data: try JSONEncoder().encode(payload), encoding: .utf8)!
    let fixture = WireFixture { _ in .json(status: 200, body: body) }
    defer { fixture.close() }

    let first = try await OpenCodeClient.liveValue.assistantReply(fixture.server, "ses_1", "msg_1")
    let second = try await OpenCodeClient.liveValue.assistantReply(fixture.server, "ses_1", "msg_2")
    let third = try await OpenCodeClient.liveValue.assistantReply(fixture.server, "ses_1", "msg_3")

    #expect(first == nil, "msg_1 had no text before the next voice delegation msg_2; must not steal msg_2's reply")
    #expect(second == "Interim answer for second request.")
    #expect(third == "Final answer after typed steer.", "A typed composer steer mid-run must still return the final assistant reply for msg_3")
  }

  @Test func waitForIdleRewaitsWhenWaitTimesOutWhileSessionRemainsActive() async throws {
    let waitAttempts = LockIsolated(0)
    let fixture = WireFixture { request in
      switch (request.method, request.path) {
      case ("POST", "/api/experimental/session/ses_1/wait"):
        let attempt = waitAttempts.withValue { $0 += 1; return $0 }
        return attempt < 3 ? .json(status: 500, body: "{}") : .json(status: 204, body: "")
      case ("GET", "/api/session/active"):
        return .json(status: 200, body: #"{"data":{"ses_1":{"type":"busy"}}}"#)
      default:
        return .json(status: 404, body: "{}")
      }
    }
    defer { fixture.close() }

    try await withDependencies {
      $0.continuousClock = ImmediateClock()
    } operation: {
      try await OpenCodeClient.liveValue.waitForIdle(fixture.server, "ses_1")
    }
    #expect(waitAttempts.value == 3)
  }

  @Test func waitForIdleDoesNotRetryClientErrorsAndBoundsFastActiveRetries() async throws {
    let fourXXAttempts = LockIsolated(0)
    let activeChecks = LockIsolated(0)
    let nonRetryable = WireFixture { request in
      switch (request.method, request.path) {
      case ("POST", "/api/experimental/session/ses_1/wait"):
        fourXXAttempts.withValue { $0 += 1 }
        return .json(status: 404, body: "{}")
      case ("GET", "/api/session/active"):
        activeChecks.withValue { $0 += 1 }
        return .json(status: 200, body: #"{"data":{"ses_1":{"type":"busy"}}}"#)
      default:
        return .json(status: 404, body: "{}")
      }
    }
    defer { nonRetryable.close() }

    await #expect(throws: OpenCodeClientError.self) {
      try await OpenCodeClient.liveValue.waitForIdle(nonRetryable.server, "ses_1")
    }
    #expect(fourXXAttempts.value == 1, "4xx (other than 408/429) must not retry")
    #expect(activeChecks.value == 0)

    let fastFailAttempts = LockIsolated(0)
    let wedgedActiveChecks = LockIsolated(0)
    let wedged = WireFixture { request in
      switch (request.method, request.path) {
      case ("POST", "/api/experimental/session/ses_1/wait"):
        fastFailAttempts.withValue { $0 += 1 }
        return .json(status: 500, body: "{}")
      case ("GET", "/api/session/active"):
        wedgedActiveChecks.withValue { $0 += 1 }
        return .json(status: 200, body: #"{"data":{"ses_1":{"type":"busy"}}}"#)
      default:
        return .json(status: 404, body: "{}")
      }
    }
    defer { wedged.close() }

    await #expect(throws: OpenCodeClientError.self) {
      try await withDependencies {
        $0.continuousClock = ImmediateClock()
      } operation: {
        try await OpenCodeClient.liveValue.waitForIdle(wedged.server, "ses_1")
      }
    }
    #expect(fastFailAttempts.value == 12, "Fast-failing /wait with active=true must terminate at the pass bound")
    #expect(wedgedActiveChecks.value == 11)
  }

  @Test func waitForIdleReturnsImmediatelyWhenWaitFailsAndSessionIsNoLongerActive() async throws {
    #expect(OpenCodeClient.waitPollTimeout == 25)
    let waitAttempts = LockIsolated(0)
    let activeChecks = LockIsolated(0)
    let fixture = WireFixture { request in
      switch (request.method, request.path) {
      case ("POST", "/api/experimental/session/ses_1/wait"):
        waitAttempts.withValue { $0 += 1 }
        return .json(status: 502, body: "{}")
      case ("GET", "/api/session/active"):
        activeChecks.withValue { $0 += 1 }
        return .json(status: 200, body: #"{"data":{}}"#)
      case ("GET", "/api/session/ses_1/message"):
        return .json(status: 200, body: #"""
        {"data":[
          {"id":"msg_a1","type":"assistant","time":{"created":2},"content":[{"type":"text","text":"Finished during the network blip."}]},
          {"id":"msg_1","type":"user","time":{"created":1},"content":[{"type":"text","text":"Run the tests"}]}
        ]}
        """#)
      default:
        return .json(status: 404, body: "{}")
      }
    }
    defer { fixture.close() }

    try await withDependencies {
      $0.continuousClock = ImmediateClock()
    } operation: {
      try await OpenCodeClient.liveValue.waitForIdle(fixture.server, "ses_1")
      let reply = try await OpenCodeClient.liveValue.assistantReply(fixture.server, "ses_1", "msg_1")
      #expect(reply == "Finished during the network blip.")
    }
    #expect(waitAttempts.value == 1)
    #expect(activeChecks.value == 1)
  }

  @Test func modelCatalogUsesLocationBootTimeout() async throws {
    let fixture = WireFixture { request in
      switch (request.method, request.path) {
      case ("GET", "/api/model"):
        return .json(status: 200, body: #"""
        {"data":[{"id":"gpt-5.4","modelID":"gpt-5.4","providerID":"openai","name":"GPT-5.4","enabled":true,"status":"active"}]}
        """#)
      case ("GET", "/api/model/default"):
        return .json(status: 200, body: #"""
        {"data":{"id":"gpt-5.4","modelID":"gpt-5.4","providerID":"openai","name":"GPT-5.4","enabled":true,"status":"active"}}
        """#)
      case ("GET", "/api/config"):
        return .json(status: 200, body: "[]")
      default:
        return .json(status: 404, body: "{}")
      }
    }
    defer { fixture.close() }

    let catalog = try await OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/cold-boot")
    #expect(catalog.models.map(\.modelID) == ["gpt-5.4"])
    #expect(catalog.defaultModel?.modelID == "gpt-5.4")
    #expect(catalog.configuredModel == nil, "No config sets `model`: the default is the server's fallback")
    #expect(fixture.requests.map(\.route).sorted() == ["GET /api/config", "GET /api/model", "GET /api/model/default"])
    #expect(fixture.requests.allSatisfy { $0.queryValue("location[directory]") == "/work/cold-boot" })
    #expect(fixture.requests.allSatisfy { $0.timeoutInterval == OpenCodeClient.locationBootTimeout })
  }

  /// A cold catalog costs one round trip: the default is asked for while the
  /// list is still loading, and failing it leaves the list.
  @Test func modelCatalogReadsTheListAndDefaultTogether() async throws {
    let fixture = WireFixture { request in
      // Held open: the list never finishes, so only a concurrent read asks for the default.
      request.route == "GET /api/model" ? .open(status: 200, body: "") : .json(status: 200, body: "{}")
    }
    defer { fixture.close() }
    let held = Task { try await OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/held") }
    defer { held.cancel() }
    for _ in 0..<500 where fixture.requests.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(Set(fixture.requests.map(\.route)) == ["GET /api/config", "GET /api/model", "GET /api/model/default"])

    let failing = WireFixture { request in
      request.route == "GET /api/model"
        ? .json(status: 200, body: #"{"data":[{"id":"gpt-5.4","modelID":"gpt-5.4","providerID":"openai","name":"GPT-5.4","enabled":true,"status":"active"}]}"#)
        : .status(404)
    }
    defer { failing.close() }
    let catalog = try await OpenCodeClient.liveValue.modelCatalog(failing.server, "/work/no-default")
    #expect(catalog.models.map(\.modelID) == ["gpt-5.4"])
    #expect(catalog.defaultModel == nil)
    #expect(catalog.configuredModel == nil)
  }

  /// The highest-priority document naming `model` is the configured one, in
  /// either spelling; an unread config names none (the server's default is
  /// its newest model unless a config sets one).
  @Test func modelCatalogReadsTheConfiguredModel() async throws {
    let model = #"{"id":"gpt-5.4","modelID":"gpt-5.4","providerID":"openai","name":"GPT-5.4","enabled":true,"status":"active"}"#
    func catalog(config: WireFixture.Reply) async throws -> OpenCodeModelCatalog {
      let fixture = WireFixture { request in
        switch request.route {
        case "GET /api/model": .json(status: 200, body: #"{"data":["# + model + "]}")
        case "GET /api/model/default": .json(status: 200, body: #"{"data":"# + model + "}")
        case "GET /api/config": config
        default: .status(404)
        }
      }
      defer { fixture.close() }
      return try await OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/configured")
    }

    let explicit = try await catalog(config: .json(status: 200, body: #"""
    [{"type":"document","info":{"model":"openai/gpt-4.1"}},
     {"type":"directory","path":"/home/kit/.opencode"},
     {"type":"document","path":"/home/kit/.config/opencode/opencode.json","info":{"model":{"providerID":"anthropic","model":"claude-opus-5-5","variant":"max"}}},
     {"type":"document","info":{}}]
    """#))
    #expect(explicit.configuredModel == OpenCodeModelRef(id: "claude-opus-5-5", providerID: "anthropic", variant: "max"))

    let short = try await catalog(config: .json(status: 200, body: #"[{"type":"document","info":{"model":"openai/gpt-5.4#high"}}]"#))
    #expect(short.configuredModel == OpenCodeModelRef(id: "gpt-5.4", providerID: "openai", variant: "high"))

    let unread = try await catalog(config: .status(404))
    #expect(unread.configuredModel == nil)
    #expect(unread.defaultModel?.modelID == "gpt-5.4")
  }

}
