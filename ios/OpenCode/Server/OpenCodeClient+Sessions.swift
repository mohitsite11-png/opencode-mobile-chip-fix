import Dependencies
import Foundation

nonisolated extension OpenCodeClient {
  nonisolated static let waitPollTimeout: TimeInterval = 25

  /// A long poll re-armed until the run settles. Each `/wait` and each
  /// active probe is sent once: this loop is the wait's retry layer. A poll
  /// that runs out while the session is active re-arms at once (the run is
  /// still going); a fast failure waits the shared session-wait backoff, for
  /// at most 12 fast failures. A probe that fails ends the wait. A caller
  /// that owns the retries (`NetworkRetry.policy == .once`, the voice reply
  /// watch) gets a fast failure back after its one probe instead, so
  /// retries never stack.
  @concurrent
  static func requestWaitForIdle(
    _ server: OpenCodeServer,
    sessionID: String,
    clock: any Clock<Duration>
  ) async throws(OpenCodeClientError) -> Void {
    let callerOwnsRetries = NetworkRetry.policy == .once
    let maxPasses = 12
    var passes = 0
    while !Task.isCancelled {
      let started = Date()
      do throws(OpenCodeClientError) {
        _ = try await perform(
          path: "/api/experimental/session/\(sessionID)/wait",
          method: "POST",
          timeout: waitPollTimeout,
          idempotency: .idempotent,
          retry: .once,
          longPoll: true,
          server: server
        )
        return
      } catch let waitError {
        let fast = Date().timeIntervalSince(started) < 20
        if fast { passes += 1 }
        guard passes < maxPasses, waitError.isRetryableWaitError, !Task.isCancelled else { throw waitError }
        let isStillActive: Bool
        do {
          isStillActive = try await NetworkRetry.$policy.withValue(.once) {
            try await requestIsSessionActive(server, sessionID: sessionID)
          }
        } catch {
          throw waitError
        }
        guard isStillActive else { return }
        // A long poll that ran out on a live run re-arms: that's waiting.
        guard fast else { continue }
        if callerOwnsRetries { throw waitError }
        let delay = RetryPolicy.sessionWait.delay(beforeRetry: passes, unit: NetworkRetry.environment.random())
        do { try await clock.sleep(for: delay) }
        catch { throw waitError }
      }
    }
  }

  @concurrent
  static func requestIsSessionActive(
    _ server: OpenCodeServer,
    sessionID: String
  ) async throws(OpenCodeClientError) -> Bool {
    let active: DataPayload<[String: ActiveSessionPayload]> = try await request(
      path: "/api/session/active",
      server: server
    )
    return active.data[sessionID] != nil
  }

  @concurrent
  static func requestInterrupt(
    _ server: OpenCodeServer,
    sessionID: String
  ) async throws(OpenCodeClientError) -> Bool {
    struct Payload: Decodable, Sendable { var interrupted: Bool }
    let payload: Payload = try await request(
      path: "/api/session/\(sessionID)/interrupt",
      query: [URLQueryItem(name: "resume", value: "true")],
      method: "POST",
      server: server
    )
    return payload.interrupted
  }

  @concurrent
  static func requestSearchSessions(
    _ server: OpenCodeServer,
    query: String,
    limit: Int
  ) async throws(OpenCodeClientError) -> [OpenCodeSession] {
    try await requestRootSessions(server, search: query, includeEmptySearch: true, limit: limit)
  }

  /// The drawer's search and its older pages. A cursor carries the filters
  /// of the read it came from, so a next page sends only the cursor.
  @concurrent
  static func requestSessionPage(
    _ server: OpenCodeServer,
    request pageRequest: OpenCodeSessionPageRequest,
    limit: Int
  ) async throws(OpenCodeClientError) -> OpenCodeSessionPage {
    var query = [URLQueryItem(name: "limit", value: String(limit))]
    switch pageRequest {
    case let .search(text):
      query += [
        URLQueryItem(name: "parentID", value: "null"),
        URLQueryItem(name: "archived", value: "false"),
        URLQueryItem(name: "order", value: "desc"),
        URLQueryItem(name: "search", value: text),
      ]
    case let .after(cursor):
      query.append(URLQueryItem(name: "cursor", value: cursor))
    }
    let payload: SessionsPayload = try await request(path: "/api/session", query: query, server: server)
    // A server that ignores `archived=false` still lists them.
    let sessions = payload.data.map(Self.session(from:)).filter { !$0.isArchived && $0.parentID == nil }
    // An empty page ends the list even if the server offers another cursor.
    return OpenCodeSessionPage(sessions: sessions, next: payload.data.isEmpty ? nil : payload.cursor?.next)
  }

  /// Desktop's Archived list, paged and searched on the server: archived
  /// roots, newest first. An empty search lists them all. V2 offers a cursor
  /// after any page that isn't empty, so a short page ends the list.
  @concurrent
  static func requestArchivedSessionPage(
    _ server: OpenCodeServer,
    request pageRequest: OpenCodeSessionPageRequest,
    limit: Int
  ) async throws(OpenCodeClientError) -> OpenCodeSessionPage {
    var query = [URLQueryItem(name: "limit", value: String(limit))]
    switch pageRequest {
    case let .search(text):
      query += [
        URLQueryItem(name: "parentID", value: "null"),
        URLQueryItem(name: "archived", value: "true"),
        URLQueryItem(name: "order", value: "desc"),
      ]
      if !text.isEmpty { query.append(URLQueryItem(name: "search", value: text)) }
    case let .after(cursor):
      query.append(URLQueryItem(name: "cursor", value: cursor))
    }
    let payload: SessionsPayload = try await request(path: "/api/session", query: query, server: server)
    // A server that ignores `archived=true` would list live sessions too.
    let sessions = payload.data.map(Self.session(from:)).filter { $0.isArchived && $0.parentID == nil }
    return OpenCodeSessionPage(sessions: sessions, next: payload.data.count < limit ? nil : payload.cursor?.next)
  }

  /// Desktop's mention list: root sessions that aren't archived, newest first.
  @concurrent
  static func requestMentionSessions(
    _ server: OpenCodeServer,
    search: String,
    limit: Int
  ) async throws(OpenCodeClientError) -> [OpenCodeSession] {
    try await requestRootSessions(server, search: search, includeEmptySearch: false, limit: limit)
  }

  @concurrent
  private static func requestRootSessions(
    _ server: OpenCodeServer,
    search: String,
    includeEmptySearch: Bool,
    limit: Int
  ) async throws(OpenCodeClientError) -> [OpenCodeSession] {
    var query = [
      URLQueryItem(name: "parentID", value: "null"),
      URLQueryItem(name: "archived", value: "false"),
      URLQueryItem(name: "order", value: "desc"),
      URLQueryItem(name: "limit", value: String(limit)),
    ]
    if includeEmptySearch || !search.isEmpty {
      query.append(URLQueryItem(name: "search", value: search))
    }
    let payload: DataPayload<[SessionPayload]> = try await request(path: "/api/session", query: query, server: server)
    return payload.data.map(Self.session(from:)).filter { !$0.isArchived }
  }

  @concurrent
  static func requestGetSession(
    _ server: OpenCodeServer,
    sessionID: String
  ) async throws(OpenCodeClientError) -> OpenCodeSession {
    let payload: DataPayload<SessionPayload> = try await request(path: "/api/session/\(sessionID)", server: server)
    return session(from: payload.data)
  }

  @concurrent
  static func requestRenameSession(
    _ server: OpenCodeServer,
    sessionID: String,
    title: String
  ) async throws(OpenCodeClientError) {
    struct Body: Encodable { var title: String }
    // An empty title has the server generate one before it answers: running
    // the title model again (and billing it again) isn't safe to repeat. A
    // title the user typed is just set, so a repeat changes nothing.
    _ = try await perform(
      path: "/api/session/\(sessionID)",
      method: "PATCH",
      body: encodedBody(Body(title: title)),
      timeout: title.isEmpty ? 60 : 10,
      idempotency: title.isEmpty ? .unsafe : .idempotent,
      server: server
    )
  }

  @concurrent
  static func requestMoveSession(
    _ server: OpenCodeServer,
    sessionID: String,
    directory: String
  ) async throws(OpenCodeClientError) {
    struct Body: Encodable { var directory: String }
    // A session that's already there gets another move queued, so a repeat
    // isn't harmless: it goes again only when it provably never left.
    _ = try await perform(
      path: "/api/session/\(sessionID)/move",
      method: "POST",
      body: encodedBody(Body(directory: directory)),
      timeout: 15,
      idempotency: .unsafe,
      server: server
    )
  }

  @concurrent
  static func requestArchiveSession(
    _ server: OpenCodeServer,
    sessionID: String
  ) async throws(OpenCodeClientError) {
    try await requestSetArchived(server, sessionID: sessionID, archived: true)
  }

  @concurrent
  static func requestUnarchiveSession(
    _ server: OpenCodeServer,
    sessionID: String
  ) async throws(OpenCodeClientError) {
    try await requestSetArchived(server, sessionID: sessionID, archived: false)
  }

  @concurrent
  private static func requestSetArchived(
    _ server: OpenCodeServer,
    sessionID: String,
    archived: Bool
  ) async throws(OpenCodeClientError) {
    struct Body: Encodable { var archived: Bool }
    // Setting the state a session already has changes nothing, so a repeat is safe.
    _ = try await perform(
      path: "/api/session/\(sessionID)",
      method: "PATCH",
      body: encodedBody(Body(archived: archived)),
      timeout: 10,
      idempotency: .idempotent,
      server: server
    )
  }

  @concurrent
  static func requestSetAlwaysNotify(
    _ server: OpenCodeServer,
    sessionID: String,
    callbackURL: URL?
  ) async throws(OpenCodeClientError) {
    // PATCH replaces the whole metadata object, so merge into what's there.
    let current = try await perform(path: "/api/session/\(sessionID)", server: server)
    let info = (try? JSONSerialization.jsonObject(with: current.data) as? [String: Any])?["data"] as? [String: Any]
    var metadata = info?["metadata"] as? [String: Any] ?? [:]
    if let callbackURL {
      metadata["notification"] = ["always": true, "callbackURL": callbackURL.absoluteString]
    } else {
      metadata.removeValue(forKey: "notification")
    }
    guard let body = try? JSONSerialization.data(withJSONObject: ["metadata": metadata]) else {
      throw OpenCodeClientError(message: "Couldn’t update the session")
    }
    // Sets the whole metadata object to the same value each time.
    _ = try await perform(path: "/api/session/\(sessionID)", method: "PATCH", body: body, idempotency: .idempotent, server: server)
  }

  @concurrent
  static func requestCompactSession(
    _ server: OpenCodeServer,
    sessionID: String
  ) async throws(OpenCodeClientError) {
    _ = try await perform(path: "/api/session/\(sessionID)/compact", method: "POST", body: emptyJSONObject, server: server)
  }

  @concurrent
  static func requestStageRevert(
    _ server: OpenCodeServer,
    sessionID: String,
    messageID: String
  ) async throws(OpenCodeClientError) {
    struct Body: Encodable { var messageID: String }
    // Staging the same boundary again restores the same snapshot, but a
    // repeat behind a newer one would move it: sent again only if it never left.
    _ = try await perform(
      path: "/api/session/\(sessionID)/revert/stage", method: "POST",
      body: encodedBody(Body(messageID: messageID)), server: server
    )
  }

  @concurrent
  static func requestClearRevert(
    _ server: OpenCodeServer,
    sessionID: String
  ) async throws(OpenCodeClientError) {
    // With nothing staged, clearing again changes nothing.
    _ = try await perform(path: "/api/session/\(sessionID)/revert", method: "DELETE", idempotency: .idempotent, server: server)
  }

  @concurrent
  static func requestForkSession(
    _ server: OpenCodeServer,
    sessionID: String
  ) async throws(OpenCodeClientError) -> OpenCodeSession {
    let payload: DataPayload<SessionPayload> = try await request(
      path: "/api/session/\(sessionID)/fork",
      method: "POST",
      body: emptyJSONObject,
      server: server
    )
    return session(from: payload.data)
  }

  @concurrent
  static func requestExportSession(
    _ server: OpenCodeServer,
    sessionID: String
  ) async throws(OpenCodeClientError) -> Data {
    try await perform(path: "/api/experimental/session/\(sessionID)/export", timeout: 60, server: server).data
  }

  @concurrent
  static func requestViewSession(_ server: OpenCodeServer, sessionID: String, idle: Int64) async throws(OpenCodeClientError) {
    struct Body: Encodable { var idle: Int64 }
    @Dependency(\.selfViewReceipts) var receipts
    let receiptID = receipts.begin(serverID: server.persistenceID, sessionID: sessionID, idle: idle)
    do throws(OpenCodeClientError) {
      // A read receipt: the server keeps the newest watermark, so it repeats safely.
      _ = try await perform(
        path: "/api/session/\(sessionID)/view", method: "POST", body: encodedBody(Body(idle: idle)),
        idempotency: .idempotent, server: server
      )
      receipts.answered(receiptID)
    } catch {
      // Cancelled, it may still have landed: its echo is still this client's.
      if Task.isCancelled { receipts.answered(receiptID) } else { receipts.failed(receiptID) }
      throw error
    }
  }

  @concurrent
  static func requestCreateSession(
    _ server: OpenCodeServer,
    directory: String,
    id: String?
  ) async throws(OpenCodeClientError) -> OpenCodeSession {
    struct CreateBody: Encodable {
      struct Location: Encodable { var directory: String }
      var id: String?
      var location: Location
    }
    // With a client-made ID the server returns the existing session on a
    // repeat; without one a retry could create a second.
    let payload: DataPayload<SessionPayload> = try await request(
      path: "/api/session",
      method: "POST",
      body: encodedBody(CreateBody(id: id, location: .init(directory: directory))),
      idempotency: id == nil ? .unsafe : .idempotent,
      server: server
    )
    return session(from: payload.data)
  }

  @concurrent
  static func requestDeleteSession(
    _ server: OpenCodeServer,
    sessionID: String
  ) async throws(OpenCodeClientError) -> Void {
    _ = try await perform(path: "/api/session/\(sessionID)", method: "DELETE", server: server)
  }

  @concurrent
  static func requestMoveToBackground(
    _ server: OpenCodeServer,
    sessionID: String
  ) async throws(OpenCodeClientError) {
    _ = try await perform(path: "/api/session/\(sessionID)/background", method: "POST", server: server)
  }
}
