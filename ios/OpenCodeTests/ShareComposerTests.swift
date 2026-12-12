import ComposableArchitecture
import Foundation
import Intents
import Security
import Testing
@testable import OpenCode

// The share sheet's composer (OC-218): the credentials the app shares with
// it, its sends, what it hands the app, and the app taking those over.

nonisolated private let server = OpenCodeServer(
  url: "http://studio.tail1234.ts.net:4096", username: "opencode", password: "secret",
  alternateURLs: ["http://192.168.1.20:4096"], headers: [.init(name: "CF-Access-Client-Id", value: "abc")]
)

// MARK: Credentials

struct ShareCredentialsTests {
  @Test func publishingWritesOnlyChangesAndKeepsTheLastCallback() {
    let writes = LockIsolated(0)
    let memory = ShareCredentialStore.inMemory()
    let store = ShareCredentialStore(
      load: memory.load,
      save: { writes.withValue { $0 += 1 }; memory.save($0) },
      remove: memory.remove
    )
    let callback = URL(string: "https://relay.example/v2/notify/sealed")!
    ShareCredentials.publish(ShareCredentials(server: server, callbackURL: callback), to: store)
    // Leaving the app republishes without a callback: the last one stays, unwritten.
    ShareCredentials.publish(ShareCredentials(server: server), to: store)
    #expect(writes.value == 1)
    #expect(store.load()?.callbackURL == callback)
    #expect(store.load()?.server == server)

    var renamed = server
    renamed.password = "rotated"
    ShareCredentials.publish(ShareCredentials(server: renamed), to: store)
    #expect(writes.value == 2)
    #expect(store.load()?.server.password == "rotated")
    #expect(store.load()?.callbackURL == callback)
  }

  @Test func upgradingShareKeepsTheServerButDropsThePlaintextCallback() {
    let store = ShareCredentialStore.inMemory()
    var old = ShareCredentials(server: server, callbackURL: URL(string: "https://relay.example/v1/notify/sealed"))
    old.version = 1
    store.save(old)
    #expect(store.load()?.server == server)
    #expect(store.load()?.callbackURL == nil)
  }

  @Test func aCallbackKnownToBeGoneIsCleared() {
    let store = ShareCredentialStore.inMemory()
    ShareCredentials.publish(ShareCredentials(server: server, callbackURL: URL(string: "https://relay.example/a")!), to: store)
    // Notifications turned off: the authoritative answer has no callback.
    ShareCredentials.publish(ShareCredentials(server: server), to: store, keepsCallback: false)
    #expect(store.load()?.callbackURL == nil)
  }

  @Test func anotherServersCredentialsDontInheritTheCallback() {
    let store = ShareCredentialStore.inMemory()
    ShareCredentials.publish(ShareCredentials(server: server, callbackURL: URL(string: "https://relay.example/a")!), to: store)
    let other = OpenCodeServer(url: "http://other.local:4096", username: "opencode", password: "x")
    ShareCredentials.publish(ShareCredentials(server: other), to: store)
    #expect(store.load()?.serverID == other.persistenceID)
    #expect(store.load()?.callbackURL == nil)
  }

  @Test func removingAServerForgetsItsCredentialsOnly() {
    let store = ShareCredentialStore.inMemory()
    let queue = DispatchQueue(label: "share-test")
    let inbox = ShareInboxClient.live(credentials: store, queue: queue)
    inbox.publishCredentials(ShareCredentials(server: server), true)
    inbox.removeTargets("someone-else")
    queue.sync {}
    #expect(store.load() != nil)
    inbox.removeTargets(server.persistenceID)
    queue.sync {}
    #expect(store.load() == nil)
  }

  /// Leaving the app republishes credentials: the keychain is read on the
  /// share queue, never on the caller's (main) thread, and an unchanged
  /// item isn't written again.
  @MainActor
  @Test func publishingCredentialsReadsTheKeychainOffTheCallersThread() {
    let memory = ShareCredentialStore.inMemory()
    let reads = LockIsolated(0), mainReads = LockIsolated(0), writes = LockIsolated(0)
    let store = ShareCredentialStore(
      load: {
        reads.withValue { $0 += 1 }
        if Thread.isMainThread { mainReads.withValue { $0 += 1 } }
        return memory.load()
      },
      save: { writes.withValue { $0 += 1 }; memory.save($0) },
      remove: memory.remove
    )
    let queue = DispatchQueue(label: "share-test")
    let inbox = ShareInboxClient.live(credentials: store, queue: queue)
    for _ in 0..<3 { inbox.publishCredentials(ShareCredentials(server: server), true) }
    queue.sync {}
    #expect(reads.value == 3)
    #expect(mainReads.value == 0)
    #expect(writes.value == 1)
  }

  /// Leaving the app republishes the share sheet's sessions, usually the
  /// ones already written: those aren't written again.
  @Test func republishingTheSameTargetsWritesOnce() throws {
    let directory = FileManager.default.temporaryDirectory.appending(component: "share-targets-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(component: "share-targets.json")
    let queue = DispatchQueue(label: "share-test")
    let inbox = ShareInboxClient.live(credentials: .inMemory(), queue: queue, targetsURL: url)
    let session = OpenCodeSession(id: "ses_1", title: "One", projectID: "p", directory: "/work", updatedAt: Date(timeIntervalSince1970: 10))
    let publication = ShareTargetsPublication(
      hasConnected: true, server: server, sessions: [session], projects: [],
      pinnedSessionKeys: [], lastViewedSessionID: nil, draftProject: nil
    )
    inbox.publishTargets(publication)
    queue.sync {}
    #expect(ShareTargets.load(from: url) == publication.targets())
    // Gone from disk, an unchanged publish doesn't bring it back: it wrote
    // nothing. Nor does a run's activity, which moves the session's time only.
    ShareTargets.remove(at: url)
    for _ in 0..<3 { inbox.publishTargets(publication) }
    var touched = publication
    for tick in 1...20 {
      touched.sessions[0].updatedAt = Date(timeIntervalSince1970: 10 + Double(tick))
      inbox.publishTargets(touched)
    }
    queue.sync {}
    #expect(ShareTargets.load(from: url) == nil)
    var renamed = publication
    renamed.sessions[0].title = "Renamed"
    inbox.publishTargets(renamed)
    queue.sync {}
    #expect(ShareTargets.load(from: url) == renamed.targets())
    // Removing the server forgets what was written, so it's written again.
    inbox.removeTargets(server.persistenceID)
    inbox.publishTargets(renamed)
    queue.sync {}
    #expect(ShareTargets.load(from: url) == renamed.targets())
  }

  /// The real keychain path (without the App Group's access group, which a
  /// test host may not be signed for).
  @Test func keychainItemRoundTripsUpdatesAndRemoves() async {
    let probe = await Self.probeKeychainWithRetry()
    if probe == errSecMissingEntitlement, Self.isUnsignedTestHost {
      withKnownIssue("Test host was built unsigned (CODE_SIGNING_ALLOWED=NO), so securityd returned errSecMissingEntitlement (-34018)") {
        Issue.record("Skipped keychain round-trip because the unsigned test host returned errSecMissingEntitlement (-34018)")
      }
      return
    }
    let store = ShareCredentialStore.keychain(service: "ai.opencode.test.share.\(UUID().uuidString)", accessGroup: nil)
    defer { store.remove() }
    #expect(store.load() == nil)
    store.save(ShareCredentials(server: server))
    if store.load() == nil, Self.keychainProbeStatus() == errSecMissingEntitlement {
      if await Self.probeKeychainWithRetry() == errSecMissingEntitlement, Self.isUnsignedTestHost {
        withKnownIssue("Test host was built unsigned (CODE_SIGNING_ALLOWED=NO), so securityd returned errSecMissingEntitlement (-34018)") {
          Issue.record("Skipped keychain round-trip because the unsigned test host returned errSecMissingEntitlement (-34018)")
        }
        return
      }
      store.save(ShareCredentials(server: server))
    }
    #expect(store.load()?.server == server, "Keychain write failed: a probe item answers \(Self.keychainProbeStatus())")
    var changed = server
    changed.password = "new"
    store.save(ShareCredentials(server: changed))
    #expect(store.load()?.server.password == "new")
    store.remove()
    #expect(store.load() == nil)
  }

  /// True only when the test runner explicitly marks the host as an unsigned
  /// build (`OPENCODE_UNSIGNED_TEST_HOST=1` alongside `CODE_SIGNING_ALLOWED=NO`).
  /// Fails closed so a signed host with broken entitlements fails the test normally.
  private static var isUnsignedTestHost: Bool {
    ProcessInfo.processInfo.environment["OPENCODE_UNSIGNED_TEST_HOST"] == "1"
  }

  private static func probeKeychainWithRetry(attempts: Int = 3) async -> OSStatus {
    var status = keychainProbeStatus()
    for _ in 1..<attempts where status == errSecMissingEntitlement {
      try? await Task.sleep(for: .milliseconds(50))
      status = keychainProbeStatus()
    }
    return status
  }

  /// What adding a throwaway item to the default access group answers, so
  /// an intermittent failure names its OSStatus (−34018: the simulator's
  /// keychain didn't see the host's entitlements).
  private static func keychainProbeStatus() -> OSStatus {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "ai.opencode.test.probe.\(UUID().uuidString)",
      kSecAttrAccount as String: "probe",
    ]
    var add = query
    add[kSecValueData as String] = Data("probe".utf8)
    let status = SecItemAdd(add as CFDictionary, nil)
    SecItemDelete(query as CFDictionary)
    return status
  }

  /// The extension sends to the same private-network servers as the app,
  /// so it needs the same App Transport Security exceptions.
  @Test func extensionTransportSecurityMatchesTheApp() throws {
    let app = try #require(Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? NSDictionary)
    let appex = try #require(Bundle.main.builtInPlugInsURL?.appending(component: "OpenCodeShare.appex"))
    let share = try #require(Bundle(url: appex)?.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? NSDictionary)
    #expect(app == share)
    let attributes = Bundle(url: appex)?.object(forInfoDictionaryKey: "NSExtension") as? [String: Any]
    let intents = (attributes?["NSExtensionAttributes"] as? [String: Any])?["IntentsSupported"] as? [String]
    #expect(intents == ["INSendMessageIntent"])
  }
}

// MARK: Handoff format

struct ShareHandoffDeliveryTests {
  @Test func sharesFromBeforeTheSheetSentStayDrafts() throws {
    let json = #"{"version":1,"id":"6F9619FF-8B86-D011-B42D-00CF4FC964FF","createdAt":0,"serverID":"s","target":{"newSession":{"projectID":"p"}},"text":"hi","images":[]}"#
    let handoff = try JSONDecoder().decode(ShareHandoff.self, from: Data(json.utf8))
    #expect(handoff.resolvedDelivery == .draft)
    #expect(handoff.messageID == nil)
  }

  @Test func targetsFromBeforeProjectsAndDirectoriesStillDecode() throws {
    let json = #"{"version":1,"serverID":"s","serverName":"Studio","newSessionProject":{"id":"p","name":"Work"},"pinned":[],"recents":[{"id":"ses_1","title":"T","projectID":"p","projectName":"Work"}]}"#
    let targets = try JSONDecoder().decode(ShareTargets.self, from: Data(json.utf8))
    #expect(targets.newSessionProjects == [.init(id: "p", name: "Work")])
    #expect(targets.recents.first?.directory == nil)
  }
}

// MARK: Sending

/// Records each request and answers from a script.
nonisolated private final class FakeServer: @unchecked Sendable {
  struct Seen: Equatable {
    var method: String
    var host: String
    var path: String
    var query: [String: String]
    var body: Data?
  }

  private let lock = NSLock()
  private var seen: [Seen] = []
  private var answers: [(Seen) throws -> (Int, Data)]

  init(_ answers: [(Seen) throws -> (Int, Data)]) { self.answers = answers }

  var requests: [Seen] { lock.withLock { seen } }

  var transport: ShareSender.Transport {
    { request, body in
      let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
      let data: Data? = switch body {
      case .none: nil
      case let .data(bytes): bytes
      case let .file(url): try? Data(contentsOf: url)
      }
      let entry = Seen(
        method: request.httpMethod ?? "GET",
        host: components.host ?? "",
        path: components.path,
        query: Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a }),
        body: data
      )
      #expect(request.value(forHTTPHeaderField: "Authorization") == server.basicAuthorization)
      #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "abc")
      let answer = self.lock.withLock { () -> ((Seen) throws -> (Int, Data)) in
        self.seen.append(entry)
        return self.answers.isEmpty ? { _ in (200, Data("{}".utf8)) } : self.answers.removeFirst()
      }
      let (status, payload) = try answer(entry)
      return (payload, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
  }
}

nonisolated private func ok(_ json: String = "{}") -> (FakeServer.Seen) throws -> (Int, Data) { { _ in (200, Data(json.utf8)) } }
nonisolated private func status(_ code: Int) -> (FakeServer.Seen) throws -> (Int, Data) { { _ in (code, Data()) } }
nonisolated private func offline(_: FakeServer.Seen) throws -> (Int, Data) { throw URLError(.cannotConnectToHost) }

private func sender(_ fake: FakeServer) -> ShareSender {
  var sender = ShareSender(server: server, transport: fake.transport)
  sender.sleep = { _ in }
  return sender
}

private func json(_ data: Data?) throws -> NSDictionary {
  let bytes = try #require(data)
  let object = try JSONSerialization.jsonObject(with: bytes)
  return try #require(object as? NSDictionary)
}

private func sorted<T: Encodable>(_ value: T) throws -> NSDictionary {
  let encoder = JSONEncoder()
  encoder.outputFormatting = .sortedKeys
  return try json(encoder.encode(value))
}

struct ShareSenderTests {
  private let image = ShareSendRequest.Image(data: Data([0xFF, 0xD8, 0x01]), mime: "image/jpeg")
  private let callback = URL(string: "https://relay.example/v2/notify/sealed")!

  /// The sheet's prompt is the app's prompt, byte for byte, for the same
  /// message: text, images inline, uploaded files as reference lines.
  @Test func promptBodyMatchesTheApps() throws {
    let file = ShareFileReference(name: "crash.pdf", mime: "application/pdf", path: "/tmp/uploads/x/crash.pdf")
    let share = ShareSender.promptBody(
      messageID: "msg_1", text: "What failed?", images: [image], files: [file], callbackURL: callback
    )
    let app = OpenCodeClient.promptBody(
      messageID: "msg_1", text: "What failed?",
      attachments: [OpenCodeOutgoingAttachment(data: image.data, mime: image.mime)],
      files: [OpenCodeFileReference(name: file.name, mime: file.mime, path: file.path)],
      delivery: .steer, callbackURL: callback
    )
    #expect(try sorted(share) == sorted(app))

    let plainShare = ShareSender.promptBody(messageID: "msg_2", text: "Hi", images: [], files: [], callbackURL: nil)
    let plainApp = OpenCodeClient.promptBody(messageID: "msg_2", text: "Hi", attachments: [], files: [], delivery: .steer)
    #expect(try sorted(plainShare) == sorted(plainApp))
  }

  @Test func sendsToASessionInOneRequest() async throws {
    let fake = FakeServer([ok()])
    let sent = try await sender(fake).send(.init(
      target: .session(id: "ses_a", directory: "/work"), messageID: "msg_a", text: "Look", images: [image], callbackURL: callback
    ))
    #expect(sent == "ses_a")
    #expect(fake.requests.map(\.path) == ["/api/session/ses_a/prompt"])
    let body = try json(fake.requests[0].body)
    #expect(body["id"] as? String == "msg_a")
    #expect(body["delivery"] as? String == "steer")
    #expect(((body["metadata"] as? NSDictionary)?["notification"] as? NSDictionary)?["callbackURL"] as? String == callback.absoluteString)
  }

  @Test func newSessionIsCreatedWithItsOwnIDFirst() async throws {
    let fake = FakeServer([ok(), ok()])
    let sent = try await sender(fake).send(.init(
      target: .newSession(id: "ses_new", directory: "/work"), messageID: "msg_b", text: "Start here"
    ))
    #expect(sent == "ses_new")
    #expect(fake.requests.map(\.path) == ["/api/session", "/api/session/ses_new/prompt"])
    let create = try json(fake.requests[0].body)
    #expect(create["id"] as? String == "ses_new")
    #expect((create["location"] as? NSDictionary)?["directory"] as? String == "/work")
  }

  @Test func filesUploadIntoTheSessionsFolderThenAreReferenced() async throws {
    let staged = try stagedFile("notes.md", contents: "# Notes")
    defer { ComposerFileStaging.discard(staged.url) }
    let fake = FakeServer([
      ok(#"{"paths":{"tmp":"/srv/tmp"}}"#),
      { seen in (200, Data(#"{"data":{"path":"\#(seen.query["path"] ?? "")"}}"#.utf8)) },
      ok(),
    ])
    _ = try await sender(fake).send(.init(
      target: .session(id: "ses_f", directory: "/work"), messageID: "msg_f", text: "Summarize", files: [staged]
    ))
    #expect(fake.requests.map(\.path) == ["/api/info", "/api/experimental/fs/write", "/api/session/ses_f/prompt"])
    let write = fake.requests[1]
    let path = "/srv/tmp/uploads/\(staged.id.uuidString.lowercased())/notes.md"
    #expect(write.query == ["location[directory]": "/work", "path": path])
    #expect(write.body == Data("# Notes".utf8))
    let prompt = try json(fake.requests[2].body)
    #expect(prompt["text"] as? String == "Summarize\nAttached file: `\(path)`")
    #expect(((prompt["metadata"] as? NSDictionary)?["attachments"] as? [NSDictionary])?.first?["path"] as? String == path)
  }

  @Test func busyAnswersAreRetriedUnderTheSameID() async throws {
    let fake = FakeServer([status(503), status(502), ok()])
    _ = try await sender(fake).send(.init(target: .session(id: "ses_r", directory: nil), messageID: "msg_r", text: "Again"))
    #expect(fake.requests.count == 3)
    #expect(Set(fake.requests.map { try? json($0.body)["id"] as? String }) == ["msg_r"])
  }

  @Test func refusalsAreNotRetried() async {
    let fake = FakeServer([status(401)])
    await #expect(throws: ShareSendFailure.rejected(status: 401)) {
      _ = try await sender(fake).send(.init(target: .session(id: "ses_x", directory: nil), messageID: "msg_x", text: "No"))
    }
    #expect(fake.requests.count == 1)
  }

  @Test func anotherAddressTakesOverWhenTheFirstIsUnreachable() async throws {
    let fake = FakeServer([offline, ok(), ok()])
    _ = try await sender(fake).send(.init(target: .session(id: "ses_l", directory: nil), messageID: "msg_l", text: "Hi"))
    #expect(fake.requests.map(\.host) == ["studio.tail1234.ts.net", "192.168.1.20", "192.168.1.20"])
    #expect(fake.requests.map(\.path) == ["/api/session/ses_l/prompt", "/api/info", "/api/session/ses_l/prompt"])
  }

  @Test func unreachableEndsWithinTheBudget() async {
    let clock = LockIsolated(ContinuousClock.now)
    let fake = FakeServer(Array(repeating: offline, count: 50))
    var sender = sender(fake)
    sender.now = { clock.value }
    sender.sleep = { duration in clock.withValue { $0 = $0.advanced(by: duration) } }
    await #expect(throws: ShareSendFailure.unreachable) {
      _ = try await sender.send(.init(target: .session(id: "ses_u", directory: nil), messageID: "msg_u", text: "Hi"))
    }
    #expect(fake.requests.count < 20)
  }

  @Test func filesPastTheLimitAreLeftForTheApp() async throws {
    var big = try stagedFile("movie.mov", contents: "x")
    defer { ComposerFileStaging.discard(big.url) }
    big.size = ShareSender.maximumFileBytes + 1
    let fake = FakeServer([])
    await #expect(throws: ShareSendFailure.tooLarge) {
      _ = try await sender(fake).send(.init(target: .session(id: "ses_b", directory: "/w"), messageID: "msg_b", text: "", files: [big]))
    }
    #expect(fake.requests.isEmpty)
  }

  @Test func newIDsHaveTheServersShape() {
    #expect(ShareSendRequest.newMessageID().wholeMatch(of: /msg_[0-9a-f]{12}[0-9A-Za-z]{14}/) != nil)
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(ServerID.newSessionID(at: date, entropy: "abc") == "ses_ce7a3afffffeabc00000000000")
  }

  private func stagedFile(_ name: String, contents: String) throws -> ComposerStagedFile {
    let source = FileManager.default.temporaryDirectory.appending(component: "\(UUID().uuidString)-\(name)")
    try Data(contents.utf8).write(to: source)
    defer { try? FileManager.default.removeItem(at: source) }
    return try ComposerFileStaging.stage(source, name: name)
  }
}

// MARK: The sheet's decisions

struct ShareCompositionTests {
  private let key = ShareConversation.serverKey(for: server.persistenceID)
  private let work = ShareTargets.Project(id: "proj", name: "Work", directory: "/work")
  private let pinned = ShareTargets.Session(id: "ses_pin", title: "Pinned", projectID: "proj", projectName: "Work", directory: "/work")
  private let recent = ShareTargets.Session(id: "ses_recent", title: "Recent", projectID: "proj", projectName: "Work", directory: "/work")

  private var targets: ShareTargets {
    ShareTargets(
      serverID: server.persistenceID, serverName: "Studio", lastViewedSessionID: recent.id,
      newSessionProject: work, pinned: [pinned], recents: [recent], projects: [work]
    )
  }

  @Test func aSuggestionOpensOnItsSessionElseTheLastViewed() {
    let named = ShareConversation.identifier(serverKey: key, sessionID: pinned.id)
    #expect(ShareComposition.initialDestination(targets, conversation: named) == .session(pinned))
    // A bare session ID without a server key still resolves on the active server.
    #expect(ShareComposition.initialDestination(targets, conversation: pinned.id) == .session(pinned))
    // Another server's session isn't on offer here.
    #expect(ShareComposition.initialDestination(targets, conversation: "beef01:\(pinned.id)") == .session(recent))
    #expect(ShareComposition.initialDestination(targets, conversation: nil) == .session(recent))
    var fresh = targets
    fresh.lastViewedSessionID = nil
    #expect(ShareComposition.initialDestination(fresh, conversation: nil) == .newSession(work))
  }

  @Test func requestsNameTheirFolder() {
    let toSession = ShareComposition.request(
      to: .session(recent), messageID: "msg", newSessionID: "ses_n", text: "t", images: [], files: [], callbackURL: nil
    )
    #expect(toSession?.target == .session(id: recent.id, directory: "/work"))
    let toNew = ShareComposition.request(
      to: .newSession(work), messageID: "msg", newSessionID: "ses_n", text: "t", images: [], files: [], callbackURL: nil
    )
    #expect(toNew?.target == .newSession(id: "ses_n", directory: "/work"))
    // A project published before folders were: only the app can start it.
    #expect(ShareComposition.request(
      to: .newSession(.init(id: "p", name: "Old")), messageID: "m", newSessionID: "s", text: "", images: [], files: [], callbackURL: nil
    ) == nil)
  }

  @Test func problemsSayWhatHappenedAndWhetherToTryAgain() {
    #expect(ShareComposition.problem(.unreachable, serverName: "Studio") == .init(message: "Couldn’t reach Studio", canRetry: true))
    #expect(ShareComposition.problem(.rejected(status: 401), serverName: "Studio").canRetry == false)
    #expect(ShareComposition.problem(.tooLarge, serverName: "Studio").canRetry == false)
    #expect(ShareComposition.problem(nil, serverName: "Studio").message == "Open OpenCode once to send from here")
  }

  @Test func handoffsCarryTheirDeliveryAndOnlyATriedID() {
    let continued = ShareComposition.handoff(
      targets: targets, destination: .newSession(work), text: "More to say", imageIDs: [UUID(1)], files: [],
      delivery: .openInComposer
    )
    #expect(continued.target == .newSession(projectID: "proj"))
    #expect(continued.resolvedDelivery == .openInComposer)
    #expect(continued.images.map(\.fileName) == ["image-0.jpg"])
    let later = ShareComposition.handoff(
      targets: targets, destination: .session(pinned), text: "", imageIDs: [], files: [], delivery: .send, messageID: "msg_tried"
    )
    #expect(later.target == .session(id: pinned.id, projectID: "proj"))
    #expect(later.messageID == "msg_tried")
    #expect(later.newSessionID == nil)
    let laterNew = ShareComposition.handoff(
      targets: targets, destination: .newSession(work), text: "", imageIDs: [], files: [], delivery: .send,
      messageID: "msg_tried", newSessionID: "ses_tried"
    )
    #expect(laterNew.newSessionID == "ses_tried")
  }

  @MainActor @Test func sharesJoiningOneComposerSendOnlyWhenAllAskTo() {
    func draft(_ text: String, send: SharedComposerDraft.Send? = nil) -> SharedComposerDraft {
      var draft = SharedComposerDraft(text: text)
      draft.send = send
      return draft
    }
    var two = draft("a", send: .init(messageID: "msg_1", sessionID: nil))
    two.append(draft("b", send: .init(messageID: "msg_2", sessionID: nil)))
    #expect(two.text == "a\n\nb")
    #expect(two.send == .init(messageID: nil, sessionID: nil), "One message now: neither tried ID")
    var mixed = draft("typed")
    mixed.append(draft("shared", send: .init(messageID: "msg_3", sessionID: nil)))
    #expect(mixed.send == nil)
    #expect(mixed.focusesComposer, "A Send Later that stays a draft gets the keyboard")
    var lone = SharedComposerDraft()
    lone.append(draft("alone", send: .init(messageID: "msg_4", sessionID: "ses_4")))
    #expect(lone.send == .init(messageID: "msg_4", sessionID: "ses_4"))
  }

  @Test func notificationBodiesSummarizeTheMessage() {
    #expect(ShareComposition.notificationBody(text: "Why does this fail?\n\nhttps://x.dev", images: 1, files: 0) == "Why does this fail? · 1 image")
    #expect(ShareComposition.notificationBody(text: "", images: 3, files: 2) == "3 images · 2 files")
  }

  @Test func conversationsAndNotificationsNameServerAndSession() {
    let id = ShareConversation.identifier(serverKey: key, sessionID: "ses_1")
    #expect(ShareConversation.parse(id)?.serverKey == key)
    #expect(ShareConversation.parse(id)?.sessionID == "ses_1")
    #expect(ShareConversation.parse("ses_bare")?.serverKey == nil)
    #expect(ShareConversation.parse("nonsense") == nil)
    #expect(SessionDirectory.serverKey(for: server.persistenceID) == key)
    let userInfo: [AnyHashable: Any] = [ShareConversation.notificationKey: ShareConversation.notificationPayload(serverKey: key, sessionID: "ses_1")]
    #expect(ShareConversation.destination(in: userInfo)?.serverKey == key)
    #expect(ShareConversation.destination(in: userInfo)?.sessionID == "ses_1")
    #expect(ShareConversation.destination(in: ["opencode-share": ["server": key, "session": "../etc"]]) == nil)
    // Continue's link opens the app and routes nowhere: the share does.
    #expect(SystemAction(url: ShareConversation.continueURL) == nil)
  }

  @Test func suggestionsAreOutgoingMessagesToTheSession() {
    let intent = ShareSuggestion.intent(serverKey: key, sessionID: "ses_1", title: "Fix flaky upload test")
    #expect(intent.conversationIdentifier == "\(key):ses_1")
    #expect(intent.speakableGroupName?.spokenPhrase == "Fix flaky upload test")
    #expect(intent.outgoingMessageType == .outgoingMessageText)
  }
}

// MARK: The app taking a share over

@MainActor
struct ShareComposerAppTests {
  private let project = OpenCodeProject(id: "proj", name: "Work", directory: "/work")
  private let current = OpenCodeSession(
    id: "ses_current", title: "Current", projectID: "proj", directory: "/work", updatedAt: Date(timeIntervalSince1970: 30)
  )
  private let target = OpenCodeSession(
    id: "ses_target", title: "Target", projectID: "proj", directory: "/work", updatedAt: Date(timeIntervalSince1970: 20)
  )

  private func share(_ delivery: ShareHandoff.Delivery, to sessionID: String, text: String, messageID: String? = nil) -> ReceivedShare {
    ReceivedShare(handoff: .init(
      id: UUID(), createdAt: Date(timeIntervalSince1970: 100), serverID: server.persistenceID,
      target: .session(id: sessionID, projectID: "proj"), text: text, delivery: delivery, messageID: messageID
    ), images: [])
  }

  private func home(typed: String = "") -> HomeFeature.State {
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [project], sessions: [current, target], activeSessionIDs: []))
    state.transcriptCache = [current.id: [], target.id: []]
    state.sessionDetail = state.makeDetail(for: current, cachedItems: [])
    state.sessionDetail?.draft = typed
    return state
  }

  @Test func sendLaterSendsWhenItsComposerHasItUnderTheTriedID() async {
    let sent = LockIsolated<[(String, String, String)]>([])
    let store = TestStore(initialState: home()) { HomeFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, sessionID, text, _, _, messageID, _ in
        sent.withValue { $0.append((sessionID, text, messageID)) }
      }
      $0.openCodeClient.waitForIdle = { _, _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sharesReceived([share(.send, to: target.id, text: "Ship it", messageID: "msg_tried")]))
    await store.receive(\.sessionTapped)
    await store.receive(\.sessionDetail.presented.sharedSendRequested)
    await store.receive(\.sessionDetail.presented.promptAdmitted)
    #expect(sent.value.map(\.0) == [target.id])
    #expect(sent.value.map(\.1) == ["Ship it"])
    #expect(sent.value.map(\.2) == ["msg_tried"])
    #expect(store.state.sessionDetail?.draft == "")
    #expect(store.state.sessionDetail?.sharedMessageID == nil)
    await store.skipInFlightEffects()
  }

  @Test func sendLaterIntoAComposerWithWordsStaysADraft() async {
    let store = TestStore(initialState: home(typed: "Half a thought")) { HomeFeature() } withDependencies: {
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sharesReceived([share(.send, to: current.id, text: "the share")]))
    #expect(store.state.sessionDetail?.draft == "Half a thought\n\nthe share")
    #expect(store.state.sessionDetail?.sharedSend == nil)
    #expect(store.state.sessionDetail?.composerFocusRequest == 1)
    await store.skipInFlightEffects()
  }

  @Test func continueOpensTheSessionWithTheDraftAndTheKeyboard() async {
    let store = TestStore(initialState: home()) { HomeFeature() } withDependencies: {
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sharesReceived([share(.openInComposer, to: target.id, text: "More to say")]))
    await store.receive(\.sessionTapped)
    #expect(store.state.sessionDetail?.session?.id == target.id)
    #expect(store.state.sessionDetail?.draft == "More to say")
    #expect(store.state.sessionDetail?.composerFocusRequest == 1)
    #expect(store.state.sessionDetail?.sharedSend == nil)
    await store.skipInFlightEffects()
  }

  @Test func leavingTheAppSharesTheServersCredentials() async {
    let published = LockIsolated<[ShareCredentials]>([])
    let store = TestStore(initialState: home()) { HomeFeature() } withDependencies: {
      $0.shareInbox.publishCredentials = { credentials, keeps in
        #expect(keeps, "Leaving the app never clears the callback")
        published.withValue { $0.append(credentials) }
      }
      $0.transcriptCachePersistence.flush = {}
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.transcriptCacheFlushRequested)
    #expect(published.value == [ShareCredentials(server: server)])
    await store.skipInFlightEffects()
  }

  @Test func sendLaterToANewSessionCreatesTheOneTheSheetTried() async {
    let created = LockIsolated<[String]>([])
    let handoff = ReceivedShare(handoff: .init(
      id: UUID(), createdAt: Date(timeIntervalSince1970: 100), serverID: server.persistenceID,
      target: .newSession(projectID: "proj"), text: "Start here", delivery: .send,
      messageID: "msg_tried", newSessionID: "ses_tried"
    ), images: [])
    let haptics = LockIsolated<[String]>([])
    let store = TestStore(initialState: home()) { HomeFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.haptics = .recording(haptics)
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in }
      $0.openCodeClient.createSession = { _, directory, id in
        created.withValue { $0.append(id ?? "none") }
        return OpenCodeSession(id: id ?? "ses_x", title: "New session", projectID: "proj", directory: directory, updatedAt: Date())
      }
      $0.openCodeClient.getSession = { _, id in
        OpenCodeSession(id: id, title: "New session", projectID: "proj", directory: "/work", updatedAt: Date())
      }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = { _, _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
      }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sharesReceived([handoff]))
    await store.receive(\.sessionDetail.presented.sharedSendRequested)
    try? await Task.sleep(for: .milliseconds(300))
    #expect(created.value == ["ses_tried"])
    #expect(!haptics.value.contains { $0.contains("tap") }, "No finger asked for it: no tap")
    await store.skipInFlightEffects()
  }

  @Test func sharesForTheComposerOnScreenWaitWhileAnotherSessionOpens() async {
    let store = TestStore(initialState: home()) { HomeFeature() } withDependencies: {
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sharesReceived([
      share(.draft, to: current.id, text: "for the open one"),
      share(.openInComposer, to: target.id, text: "newest"),
    ]))
    // Not absorbed into the composer about to be replaced.
    #expect(store.state.sharedDrafts[.session(current.id)]?.text == "for the open one")
    await store.receive(\.sessionTapped)
    #expect(store.state.sessionDetail?.session?.id == target.id)
    #expect(store.state.sessionDetail?.draft == "newest")
    #expect(store.state.shareNavigationTarget == nil)
    await store.send(.sessionTapped(current.id))
    #expect(store.state.sessionDetail?.draft == "for the open one")
    await store.skipInFlightEffects()
  }

  @Test func openingASessionOffersItInTheShareSheet() async {
    let donated = LockIsolated<[String]>([])
    let store = TestStore(initialState: home()) { HomeFeature() } withDependencies: {
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in }
      $0.shareInbox.donateSuggestion = { _, sessionID, title in donated.withValue { $0.append("\(sessionID) \(title)") } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionTapped(target.id))
    #expect(donated.value == ["\(target.id) Target"])
    await store.skipInFlightEffects()
  }
}

// MARK: Send motion

struct ShareSendMotionTests {
  @Test func aFastSendHoldsTheSpinnerForABeat() {
    #expect(ShareComposition.SendMotion.remainingSending(after: .milliseconds(30)) == .milliseconds(150))
    #expect(ShareComposition.SendMotion.remainingSending(after: .milliseconds(180)) == .zero)
    #expect(ShareComposition.SendMotion.remainingSending(after: .seconds(2)) == .zero)
  }

  /// The extension can't compile `Motion`, so it keeps a copy of the roles'
  /// defaults; a role retuned without it fails here.
  @Test func theSheetsRolesAreTheAppsDefaults() {
    typealias Roles = ShareComposition.Roles
    func spring(_ tunable: TunableSpring) -> Roles.RoleSpring {
      Roles.RoleSpring(duration: tunable.duration.defaultValue, bounce: tunable.bounce.defaultValue)
    }
    #expect(Roles.pressDuration == Motion.pressDuration.defaultValue)
    #expect(Roles.pressScale == Motion.pressScale.defaultValue)
    #expect(Roles.pressReducedOpacity == MotionPress.reducedOpacity)
    #expect(Roles.microIn == spring(Motion.microInSpring))
    #expect(Roles.microOut == spring(Motion.microOutSpring))
    #expect(Roles.layout == spring(Motion.layoutSpring))
    #expect(Roles.swapInDuration == Motion.swapInDuration.defaultValue)
    #expect(Roles.swapOutDuration == Motion.swapOutDuration.defaultValue)
    #expect(Roles.swapScale == Motion.swapScale.defaultValue)
    #expect(Roles.blurSubtle == Motion.blurSubtle.defaultValue)
    #expect(Roles.reducedDuration == Motion.reducedDuration.defaultValue)
    #expect(Roles.sweepPeriod == Motion.sweepPeriod.defaultValue)
    // The roles' curves are still the shapes the copy builds.
    #expect(MotionRole.press.curve() == .easeOut(duration: Motion.pressDuration.defaultValue))
    #expect(MotionRole.swap.curve() == .easeOut(duration: Motion.swapInDuration.defaultValue))
    #expect(MotionRole.swap.curve(.exit) == .easeOut(duration: Motion.swapOutDuration.defaultValue))
    #expect(MotionRole.reduced.curve() == .easeInOut(duration: Motion.reducedDuration.defaultValue))
  }
}
