import Foundation
import Testing
import XCTest
@testable import OpenCode

struct OpenCodeClientFamilyTests {
  @Test
  func overlapsActiveStatusAndBoundsThirtyChildRequests() async throws {
    let children = (1...30).map { "child-\($0)" }
    let fixture = FamilyHTTPFixture(
      children: ["root": children],
      active: ["child-2", "unrelated"],
      held: Set(["root", "active"] + children)
    )
    defer { fixture.close() }
    let load = Task { try await OpenCodeClient.liveValue.sessionFamily(fixture.server, fixture.root) }
    defer { load.cancel() }

    // Neither request is allowed to finish until both have started. This is
    // the regression gate: the old serial traversal cannot get past it.
    try await fixture.waitForStarts(["root", "active"])
    fixture.release(["root"])
    for start in stride(from: 0, to: 30, by: 6) {
      let batch = Array(children[start..<(start + 6)])
      try await fixture.waitForStarts(batch)
      fixture.release(batch)
    }
    fixture.release(["active"])

    let family = try await load.value
    #expect(family.sessions.map(\.id) == ["root"] + children)
    #expect(family.activeSessionIDs == ["child-2", "unrelated"])
    #expect(fixture.requests.count == 33) // root + 30 leaves + active status + unrelated's parent
    #expect(fixture.peakChildRequests == 6)
    #expect(fixture.peakRequests == 7) // six child lookups plus active status
    #expect(fixture.outstandingRequests == 0)
  }

  @Test
  func discoversAllDepthsInStableBreadthFirstOrderDespiteCyclesAndDuplicateIDs() async throws {
    let fixture = FamilyHTTPFixture(children: [
      "root": ["a", "b", "a"],
      "a": ["root", "shared", "a-leaf"],
      "b": ["shared", "b-leaf"],
      "shared": ["a"],
      "b-leaf": ["deep"],
    ], held: ["a", "b"])
    defer { fixture.close() }
    let load = Task { try await OpenCodeClient.liveValue.sessionFamily(fixture.server, fixture.root) }
    defer { load.cancel() }

    try await fixture.waitForStarts(["a", "b"])
    fixture.release(["b"])
    fixture.release(["a"])
    let family = try await load.value

    #expect(family.sessions.map(\.id) == ["root", "a", "b", "shared", "a-leaf", "b-leaf", "deep"])
    #expect(family.sessions.first == fixture.root)
    let shared = try #require(family.sessions.first { $0.id == "shared" })
    #expect(shared.title == "a/shared") // first parent in traversal order wins
    #expect(shared.parentID == "a")
    #expect(shared.model == OpenCodeModelRef(id: "model", providerID: "provider"))
    #expect(shared.agent == "explore")
    #expect(shared.updatedAt == Date(timeIntervalSince1970: 1))
    let requests = fixture.requests
    #expect(requests.count == 8)
    #expect(Set(requests.map(FamilyHTTPFixture.key)) == ["root", "a", "b", "shared", "a-leaf", "b-leaf", "deep", "active"])
    for request in requests where FamilyHTTPFixture.key(request) != "active" {
      let url = try #require(request.url)
      let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
      #expect(request.httpMethod == "GET")
      #expect(query.contains(URLQueryItem(name: "order", value: "desc")))
      #expect(query.contains(URLQueryItem(name: "limit", value: "100")))
    }
  }

  @Test
  func emptyFamilyRetainsRoot() async throws {
    let fixture = FamilyHTTPFixture(children: [:])
    defer { fixture.close() }
    let family = try await OpenCodeClient.liveValue.sessionFamily(fixture.server, fixture.root)
    #expect(family.sessions == [fixture.root])
    #expect(family.activeSessionIDs.isEmpty)
    #expect(fixture.requests.count == 2)
  }

  @Test
  func retainsWholeResponseAtTraversalCapWithoutRequestingMoreChildren() async throws {
    let children = (1...100).map { "child-\($0)" }
    let fixture = FamilyHTTPFixture(children: ["root": children])
    defer { fixture.close() }
    let family = try await OpenCodeClient.liveValue.sessionFamily(fixture.server, fixture.root)
    #expect(family.sessions.map(\.id) == ["root"] + children)
    #expect(fixture.requests.count == 2)
  }

  @Test
  func capStopsAtTheSameParentAndCancelsSpeculativeRequests() async throws {
    let children = (1...98).map { "child-\($0)" }
    let fixture = FamilyHTTPFixture(
      children: ["root": children, "child-1": ["grandchild-1", "grandchild-2"]],
      held: Set(children.prefix(6)),
      overrides: ["child-2": .init(status: 503, body: Data())]
    )
    defer { fixture.close() }
    let load = Task { try await OpenCodeClient.liveValue.sessionFamily(fixture.server, fixture.root) }
    defer { load.cancel() }

    try await fixture.waitForStarts(Array(children.prefix(6)))
    // This error arrives first but belongs beyond the serial traversal's cap.
    fixture.release(["child-2"])
    fixture.release(["child-1"])
    let family = try await load.value

    #expect(family.sessions.map(\.id) == ["root"] + children + ["grandchild-1", "grandchild-2"])
    #expect(fixture.requests.count == 8) // root + active + bounded speculation
    try await fixture.waitForIdle()
    #expect(fixture.outstandingRequests == 0) // four held lookups were cancelled
  }

  /// A root past 100 subagents, or a running grandchild under a parent the
  /// walk never listed: the TUI counts them, so the family must include them.
  @Test
  func runningSessionsPastTheWalkJoinThroughTheirParents() async throws {
    let children = (1...100).map { "child-\($0)" }
    let fixture = FamilyHTTPFixture(
      children: ["root": children],
      active: ["root", "late", "grandchild", "deep", "elsewhere"],
      overrides: [
        "/api/session/late": .session("late", parent: "root"),
        "/api/session/grandchild": .session("grandchild", parent: "child-7"),
        "/api/session/deep": .session("deep", parent: "mid"),
        "/api/session/mid": .session("mid", parent: "root"),
        "/api/session/elsewhere": .session("elsewhere", parent: "other-root"),
        "/api/session/other-root": .session("other-root", parent: nil),
      ]
    )
    defer { fixture.close() }
    let family = try await OpenCodeClient.liveValue.sessionFamily(fixture.server, fixture.root)

    // Ancestors before descendants, so every member's parent is known.
    #expect(family.sessions.map(\.id) == ["root"] + children + ["grandchild", "late", "mid", "deep"])
    #expect(family.sessions.suffix(4).map(\.parentID) == ["child-7", "root", "root", "mid"])
    #expect(family.activeSessionIDs == ["root", "late", "grandchild", "deep", "elsewhere"])
    let lookups = { fixture.requests.map(FamilyHTTPFixture.key).filter { $0.hasPrefix("/api/session/") } }
    #expect(lookups().sorted() == ["deep", "elsewhere", "grandchild", "late", "mid", "other-root"].map { "/api/session/\($0)" })

    // Parents are remembered: another family's session costs nothing next time.
    let again = try await OpenCodeClient.liveValue.sessionFamily(fixture.server, fixture.root)
    #expect(Set(again.sessions.map(\.id)) == Set(family.sessions.map(\.id)))
    #expect(lookups().dropFirst(6).sorted() == ["deep", "grandchild", "late", "mid"].map { "/api/session/\($0)" })
  }

  @Test
  func aFailedAncestryLookupKeepsTheWalksFamily() async throws {
    let fixture = FamilyHTTPFixture(
      children: ["root": ["a"]],
      active: ["late"],
      overrides: ["/api/session/late": .init(status: 503, body: Data())]
    )
    defer { fixture.close() }
    let family = try await OpenCodeClient.liveValue.sessionFamily(fixture.server, fixture.root)
    #expect(family.sessions.map(\.id) == ["root", "a"])
    #expect(family.activeSessionIDs == ["late"])
  }

  @Test(arguments: ["root", "a", "active"])
  func propagatesHTTPFailuresFromEveryRequiredEndpoint(_ endpoint: String) async {
    let fixture = FamilyHTTPFixture(
      children: ["root": ["a"]],
      overrides: [endpoint: .init(status: 503, body: Data())]
    )
    defer { fixture.close() }
    await expectFailure("The server returned HTTP 503.") {
      try await OpenCodeClient.liveValue.sessionFamily(fixture.server, fixture.root)
    }
  }

  @Test
  func malformedChildResponseFailsInsteadOfReturningAPartialFamily() async {
    let fixture = FamilyHTTPFixture(
      children: ["root": ["a"]],
      overrides: ["a": .init(body: Data(#"{"data":[{"id":"broken"}]}"#.utf8))]
    )
    defer { fixture.close() }
    await expectFailure("The server response does not match the current OpenCode V2 contract.") {
      try await OpenCodeClient.liveValue.sessionFamily(fixture.server, fixture.root)
    }
  }

  @Test
  func requiredFailureCancelsUnfinishedSiblingAndActiveRequests() async throws {
    let fixture = FamilyHTTPFixture(
      children: ["root": ["a", "b"]],
      held: ["a", "b", "active"],
      overrides: ["a": .init(status: 503, body: Data())]
    )
    defer { fixture.close() }
    let load = Task { try await OpenCodeClient.liveValue.sessionFamily(fixture.server, fixture.root) }
    defer { load.cancel() }
    try await fixture.waitForStarts(["a", "b", "active"])
    fixture.release(["a"])
    await expectFailure("The server returned HTTP 503.") {
      try await load.value
    }
    try await fixture.waitForIdle()
    #expect(fixture.outstandingRequests == 0)
  }

  @Test
  func callerCancellationCancelsHeldHTTPRequests() async throws {
    let fixture = FamilyHTTPFixture(children: [:], held: ["root", "active"])
    defer { fixture.close() }
    let load = Task { try await OpenCodeClient.liveValue.sessionFamily(fixture.server, fixture.root) }
    defer { load.cancel() }
    try await fixture.waitForStarts(["root", "active"])
    load.cancel()
    await #expect(throws: OpenCodeClientError.self) { try await load.value }
    try await fixture.waitForIdle()
    #expect(fixture.outstandingRequests == 0)
  }

  private func expectFailure(_ message: String, operation: () async throws -> OpenCodeSessionFamily) async {
    do {
      _ = try await operation()
      Issue.record("Expected the client to fail: \(message)")
    } catch let error as OpenCodeClientError {
      #expect(error.message == message)
    } catch {
      Issue.record("Expected OpenCodeClientError, received \(type(of: error))")
    }
  }
}

/// Exercises the live client, including request construction and decoding.
/// Every test has its own host; this protocol never intercepts other traffic.
/// Held responses and request-start expectations provide ordering, not sleeps.
nonisolated private final class FamilyHTTPFixture: @unchecked Sendable {
  struct Response: Sendable {
    var status = 200
    var body: Data

    /// `GET /api/session/{id}`.
    static func session(_ id: String, parent: String?) -> Response {
      var session: [String: Any] = [
        "id": id, "title": id, "projectID": "project",
        "location": ["directory": "/fixture"], "time": ["updated": 1_000],
      ]
      session["parentID"] = parent
      return Response(body: try! JSONSerialization.data(withJSONObject: ["data": session]))
    }
  }

  let host = "family-\(UUID().uuidString.lowercased()).invalid"
  var server: OpenCodeServer { OpenCodeServer(url: "https://\(host)", username: "", password: "") }
  let root = OpenCodeSession(
    id: "root", title: "Root", projectID: "project", directory: "/fixture", updatedAt: .distantPast
  )

  private let responses: [String: Response]
  private let lock = NSLock()
  private var held: Set<String>
  private var started: [URLRequest] = []
  private var running: [ObjectIdentifier: FamilyURLProtocol] = [:]
  private var waiters: [String: [XCTestExpectation]] = [:]
  private var idleWaiters: [XCTestExpectation] = []
  private var peakChildren = 0
  private var peakAll = 0

  init(children: [String: [String]], active: [String] = [], held: Set<String> = [], overrides: [String: Response] = [:]) {
    self.held = held
    var responses: [String: Response] = [:]
    for id in Set(["root"] + Array(children.keys) + children.values.flatMap { $0 }) {
      let sessions = (children[id] ?? []).map { child -> [String: Any] in
        [
          "id": child, "title": "\(id)/\(child)", "projectID": "project", "parentID": id,
          "location": ["directory": "/fixture"], "time": ["updated": 1_000],
          "model": ["id": "model", "providerID": "provider"], "agent": "explore",
        ]
      }
      responses[id] = Response(body: try! JSONSerialization.data(withJSONObject: ["data": sessions]))
    }
    responses["active"] = Response(body: try! JSONSerialization.data(withJSONObject: [
      "data": Dictionary(uniqueKeysWithValues: active.map { ($0, ["type": "running"]) }),
    ]))
    responses.merge(overrides) { _, override in override }
    self.responses = responses
    FamilyURLProtocol.register(self)
  }

  var requests: [URLRequest] { lock.withLock { started } }
  var peakChildRequests: Int { lock.withLock { peakChildren } }
  var peakRequests: Int { lock.withLock { peakAll } }
  var outstandingRequests: Int { lock.withLock { running.count } }

  static func key(_ request: URLRequest) -> String {
    guard let url = request.url else { return "invalid" }
    if url.path == "/api/session/active" { return "active" }
    guard url.path == "/api/session" else { return url.path }
    return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
      .first(where: { $0.name == "parentID" })?.value ?? "missing-parent"
  }

  func start(_ connection: FamilyURLProtocol) {
    let key = Self.key(connection.request)
    let (waiters, respond) = lock.withLock {
      started.append(connection.request)
      running[ObjectIdentifier(connection)] = connection
      peakAll = max(peakAll, running.count)
      peakChildren = max(peakChildren, running.values.filter { Self.key($0.request) != "active" }.count)
      return (self.waiters.removeValue(forKey: key) ?? [], !held.contains(key))
    }
    for waiter in waiters { waiter.fulfill() }
    if respond { finish(connection) }
  }

  func stop(_ connection: FamilyURLProtocol) {
    _ = remove(connection)
  }

  private func finish(_ connection: FamilyURLProtocol) {
    guard remove(connection) else { return }
    let response = responses[Self.key(connection.request)] ?? Response(status: 404, body: Data())
    connection.respond(response)
  }

  private func remove(_ connection: FamilyURLProtocol) -> Bool {
    let (removed, waiters) = lock.withLock {
      let removed = running.removeValue(forKey: ObjectIdentifier(connection)) != nil
      let waiters = running.isEmpty ? idleWaiters : []
      if running.isEmpty { idleWaiters.removeAll() }
      return (removed, waiters)
    }
    for waiter in waiters { waiter.fulfill() }
    return removed
  }

  func release(_ keys: [String]) {
    let connections = lock.withLock {
      held.subtract(keys)
      return running.values.filter { keys.contains(Self.key($0.request)) }
    }
    for connection in connections { finish(connection) }
  }

  func waitForStarts(_ keys: [String]) async throws {
    let expectations = lock.withLock {
      keys.compactMap { key -> XCTestExpectation? in
        guard !started.contains(where: { Self.key($0) == key }) else { return nil }
        let expectation = XCTestExpectation(description: "Started \(key)")
        waiters[key, default: []].append(expectation)
        return expectation
      }
    }
    guard !expectations.isEmpty else { return }
    // Timeout is a deadlock guard, not a performance assertion.
    let result = await XCTWaiter.fulfillment(of: expectations, timeout: 5)
    try #require(result == .completed)
  }

  func waitForIdle() async throws {
    let expectation = lock.withLock { () -> XCTestExpectation? in
      guard !running.isEmpty else { return nil }
      let expectation = XCTestExpectation(description: "All HTTP requests completed or cancelled")
      idleWaiters.append(expectation)
      return expectation
    }
    guard let expectation else { return }
    let result = await XCTWaiter.fulfillment(of: [expectation], timeout: 5)
    try #require(result == .completed)
  }

  func close() {
    let connections = lock.withLock {
      let connections = Array(running.values)
      running.removeAll()
      return connections
    }
    for connection in connections { connection.fail() }
    FamilyURLProtocol.unregister(host)
  }
}

nonisolated private final class FamilyURLProtocol: URLProtocol, @unchecked Sendable {
  private static let registryLock = NSLock()
  nonisolated(unsafe) private static var fixtures: [String: FamilyHTTPFixture] = [:]
  private static let registered = URLProtocol.registerClass(FamilyURLProtocol.self)
  private let completionLock = NSRecursiveLock()
  private var finished = false

  static func register(_ fixture: FamilyHTTPFixture) {
    _ = registered
    TestNetworkBlock.registerMockHost(fixture.host)
    registryLock.withLock { fixtures[fixture.host] = fixture }
  }

  static func unregister(_ host: String) {
    TestNetworkBlock.unregisterMockHost(host)
    _ = registryLock.withLock { fixtures.removeValue(forKey: host) }
  }

  private static func fixture(for request: URLRequest) -> FamilyHTTPFixture? {
    registryLock.withLock { fixtures[request.url?.host ?? ""] }
  }

  override class func canInit(with request: URLRequest) -> Bool { fixture(for: request) != nil }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() { Self.fixture(for: request)?.start(self) }
  override func stopLoading() {
    completionLock.withLock { finished = true }
    Self.fixture(for: request)?.stop(self)
  }

  func respond(_ response: FamilyHTTPFixture.Response) {
    completionLock.withLock {
      guard !finished, let url = request.url else { return }
      finished = true
      let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
      client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: response.body)
      client?.urlProtocolDidFinishLoading(self)
    }
  }

  func fail() {
    completionLock.withLock {
      guard !finished else { return }
      finished = true
      client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
    }
  }
}
