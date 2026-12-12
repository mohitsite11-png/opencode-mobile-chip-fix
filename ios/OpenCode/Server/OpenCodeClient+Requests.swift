import Foundation

nonisolated extension OpenCodeClient {
  static func requestFamilyPendingRequests(
    _ server: OpenCodeServer,
    sessionIDs: [String],
    directory: String
  ) async throws(OpenCodeClientError) -> OpenCodePendingRequests {
    let requests = try await requestLocationPendingRequests(server, directory: directory)
    let family = Set(sessionIDs)
    return OpenCodePendingRequests(
      permissions: requests.permissions.filter { family.contains($0.sessionID) },
      forms: requests.forms.filter { $0.sessionID == "global" || family.contains($0.sessionID) }
    )
  }

  static let locationBootTimeout: TimeInterval = 60

  private static func requestLocationPendingRequests(
    _ server: OpenCodeServer,
    directory: String
  ) async throws(OpenCodeClientError) -> OpenCodePendingRequests {
    let query = locationQuery(directory)
    // A location-scoped read makes the server boot that location's service
    // graph (including MCP processes) on first touch, which routinely exceeds
    // the default 10 s. Treat that as slow, not unreachable.
    let timeout = Self.locationBootTimeout
    async let permissions = capturedRequest(DataPayload<[OpenCodePermissionRequest]>.self, path: "/api/permission/request", query: query, timeout: timeout, server: server)
    async let forms = capturedRequest(DataPayload<[OpenCodeFormRequest]>.self, path: "/api/form", query: query, timeout: timeout, server: server)
    switch await (permissions, forms) {
    case let (.success(permissions), .success(forms)):
      return OpenCodePendingRequests(permissions: permissions.data, forms: forms.data)
    case let (.failure(error), _), let (_, .failure(error)):
      throw error
    }
  }

  /// Directories asked at once by one attention read. Each is two requests,
  /// well under the pool's `RotatingPools.connectionsPerHost`.
  static let concurrentAttentionDirectories = 4

  /// Every directory's pending requests, a few directories at a time, so one
  /// directory booting its service graph (up to `locationBootTimeout`)
  /// doesn't hold up the rest. Fails if any directory does, as asking them
  /// in turn did.
  private static func requestLocationPendingRequests(
    _ server: OpenCodeServer,
    directories: [String]
  ) async throws(OpenCodeClientError) -> [OpenCodePendingRequests] {
    typealias Outcome = Result<OpenCodePendingRequests, OpenCodeClientError>
    let outcomes = await withTaskGroup(of: Outcome.self) { group -> [Outcome] in
      var remaining = directories[...]
      func next() {
        guard let directory = remaining.popFirst() else { return }
        group.addTask {
          do throws(OpenCodeClientError) { return .success(try await requestLocationPendingRequests(server, directory: directory)) }
          catch { return .failure(error) }
        }
      }
      for _ in 0..<concurrentAttentionDirectories { next() }
      var outcomes: [Outcome] = []
      for await outcome in group {
        if case .failure = outcome {
          group.cancelAll()
          return [outcome]
        }
        outcomes.append(outcome)
        next()
      }
      return outcomes
    }
    return try outcomes.map { outcome throws(OpenCodeClientError) in try outcome.get() }
  }

  @concurrent
  static func requestHomeAttention(
    _ server: OpenCodeServer,
    roots: [OpenCodeSession],
    directories: [String]
  ) async throws(OpenCodeClientError) -> Set<String> {
    var pendingSessionIDs: Set<String> = []
    for requests in try await requestLocationPendingRequests(server, directories: directories) {
      pendingSessionIDs.formUnion(requests.permissions.map(\.sessionID))
      pendingSessionIDs.formUnion(requests.forms.map(\.sessionID).filter { $0 != "global" })
    }
    var attentionRoots: Set<String> = []
    var knownRoots = Dictionary(uniqueKeysWithValues: roots.map { ($0.id, $0.id) })
    for sessionID in pendingSessionIDs {
      attentionRoots.insert(try await requestRootSessionID(server, sessionID: sessionID, knownRoots: &knownRoots))
    }
    return attentionRoots
  }

  private static func requestRootSessionID(
    _ server: OpenCodeServer,
    sessionID: String,
    knownRoots: inout [String: String]
  ) async throws(OpenCodeClientError) -> String {
    var currentID = sessionID
    var visited: Set<String> = []
    var lineage: [String] = []
    while visited.insert(currentID).inserted {
      if let rootID = knownRoots[currentID] {
        for id in lineage { knownRoots[id] = rootID }
        return rootID
      }
      lineage.append(currentID)
      let payload: DataPayload<SessionPayload> = try await request(path: "/api/session/\(currentID)", server: server)
      guard let parentID = payload.data.parentID else {
        for id in lineage { knownRoots[id] = payload.data.id }
        return payload.data.id
      }
      currentID = parentID
    }
    return sessionID
  }

  static func requestReplyPermission(
    _ server: OpenCodeServer,
    sessionID: String,
    requestID: String,
    reply: OpenCodePermissionReply,
    message: String?
  ) async throws(OpenCodeClientError) {
    struct Body: Encodable {
      var decision: OpenCodePermissionReply
      var message: String?
    }
    _ = try await perform(
      path: "/api/session/\(sessionID)/permission/\(requestID)/reply",
      method: "POST",
      body: encodedBody(Body(decision: reply, message: message?.nonEmpty), describing: "permission response"),
      server: server
    )
  }

  static func requestReplyForm(
    _ server: OpenCodeServer,
    sessionID: String,
    formID: String,
    answer: [String: OpenCodeFormValue]
  ) async throws(OpenCodeClientError) {
    struct Body: Encodable { var answer: [String: OpenCodeFormValue] }
    let body = try encodedBody(Body(answer: answer), describing: "form response")
    let query = sessionID == "global" ? locationQuery(FormLocationDirectory.current) : []
    try await settleForm(server, sessionID: sessionID, formID: formID, as: .answered(answer)) { () throws(OpenCodeClientError) in
      _ = try await perform(
        path: "/api/session/\(sessionID)/form/\(formID)/reply",
        query: query,
        method: "POST",
        body: body,
        server: server
      )
    }
  }

  static func requestCancelForm(
    _ server: OpenCodeServer,
    sessionID: String,
    formID: String,
    message: String?
  ) async throws(OpenCodeClientError) {
    var query = sessionID == "global" ? locationQuery(FormLocationDirectory.current) : []
    let reason = message?.nonEmpty
    if let reason {
      query.append(URLQueryItem(name: "message", value: reason))
    }
    try await settleForm(server, sessionID: sessionID, formID: formID, as: .cancelled(reason)) { () throws(OpenCodeClientError) in
      _ = try await perform(
        path: "/api/session/\(sessionID)/form/\(formID)",
        query: query,
        method: "DELETE",
        server: server
      )
    }
  }

  enum FormStatus: String, Decodable, Sendable {
    case pending, answered, cancelled
  }

  /// A form's state on the server: what settled it, if anything did.
  struct FormState: Decodable, Equatable, Sendable {
    var status: FormStatus
    var answer: [String: OpenCodeFormValue]? = nil
    var message: String? = nil
  }

  /// How a reply or dismissal asks a form to settle.
  enum FormSettlement: Equatable, Sendable {
    case answered([String: OpenCodeFormValue])
    case cancelled(String?)

    /// The form settled this way: the same answer, or the same reason.
    func matches(_ state: FormState) -> Bool {
      switch (self, state.status) {
      case let (.answered(answer), .answered): state.answer == answer
      case let (.cancelled(message), .cancelled): state.message?.nonEmpty == message
      default: false
      }
    }

    /// Why a form settled otherwise can't take this one.
    func conflict(with state: FormState) -> String {
      switch (self, state.status) {
      case (.answered, .answered): "Already answered elsewhere"
      case (.answered, _): "Already dismissed"
      case (.cancelled, .answered): "Already answered"
      case (.cancelled, _): "Already dismissed elsewhere"
      }
    }

    var logName: String {
      switch self {
      case .answered: "reply"
      case .cancelled: "dismissal"
      }
    }
  }

  /// Where a form stands on the server now.
  static func requestFormState(
    _ server: OpenCodeServer,
    sessionID: String,
    formID: String
  ) async throws(OpenCodeClientError) -> FormState {
    struct Detail: Decodable, Sendable { var state: FormState }
    let payload: DataPayload<Detail> = try await request(
      path: "/api/session/\(sessionID)/form/\(formID)",
      query: sessionID == "global" ? locationQuery(FormLocationDirectory.current) : [],
      server: server
    )
    return payload.data.state
  }

  /// Replies to and dismissals of a form aren't repeatable: one that landed
  /// answers a repeat with 409. When the connection broke after sending (a
  /// pooled connection the phone's sleep left dead fails the first POST
  /// while the event stream stays up), or the server says it's settled, the
  /// form's state says whether it took: settled with this answer (or
  /// reason) is success, still pending sends once more, settled otherwise
  /// or gone is final (`requestSettled`), and anything else stays the failure.
  private static func settleForm(
    _ server: OpenCodeServer,
    sessionID: String,
    formID: String,
    as wanted: FormSettlement,
    send: () async throws(OpenCodeClientError) -> Void
  ) async throws(OpenCodeClientError) {
    var resent = false
    while true {
      do throws(OpenCodeClientError) {
        return try await send()
      } catch {
        if isGone(error) { throw settled(error, "No longer waiting") }
        guard error.mayHaveReachedServer || error.statusCode == 409 else { throw error }
        let state: FormState
        do throws(OpenCodeClientError) {
          state = try await requestFormState(server, sessionID: sessionID, formID: formID)
        } catch let read {
          throw isGone(read) ? settled(error, "No longer waiting") : error
        }
        if wanted.matches(state) { return }
        guard state.status == .pending else { throw settled(error, wanted.conflict(with: state)) }
        guard error.statusCode != 409, !resent else { throw error }
        AppLog.send.notice("form \(wanted.logName) still pending after \(error.logSummary): resending")
        resent = true
      }
    }
  }

  /// The form, or its session, no longer exists on the server.
  private static func isGone(_ error: OpenCodeClientError) -> Bool {
    error.statusCode == 404 && !error.isLocationMissing
  }

  private static func settled(_ error: OpenCodeClientError, _ message: String) -> OpenCodeClientError {
    var final = error
    final.message = message
    final.requestSettled = true
    return final
  }
}
