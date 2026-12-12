import Foundation

nonisolated extension OpenCodeClient {
  @concurrent
  static func requestHomeSnapshot(
    _ server: OpenCodeServer
  ) async throws(OpenCodeClientError) -> OpenCodeHomeSnapshot {
    async let projects: [ProjectPayload] = request(path: "/api/project", server: server)
    async let sessions: SessionsPayload = request(
      path: "/api/session",
      query: [
        URLQueryItem(name: "parentID", value: "null"),
        URLQueryItem(name: "archived", value: "false"),
        URLQueryItem(name: "order", value: "desc"),
        URLQueryItem(name: "limit", value: "50"),
      ],
      server: server
    )
    async let active: DataPayload<[String: ActiveSessionPayload]> = request(path: "/api/session/active", server: server)

    do {
      let (projectPayloads, sessionPayload, activePayload) = try await (projects, sessions, active)
      // A server that ignores `archived=false` still lists them.
      let roots = sessionPayload.data.map(Self.session(from:)).filter { !$0.isArchived }
      let activeIDs = Set(activePayload.data.keys)
      let parents = await cachedActiveSessionParents(server, activeIDs: activeIDs, roots: roots.map(\.id))
      return OpenCodeHomeSnapshot(
        projects: projectPayloads.map(Self.project(from:)),
        sessions: roots,
        activeSessionIDs: activeIDs,
        activeSessionParents: parents.isEmpty ? nil : parents,
        nextCursor: sessionPayload.data.isEmpty ? nil : sessionPayload.cursor?.next
      )
    } catch let error as OpenCodeClientError {
      throw error
    } catch {
      throw OpenCodeClientError(message: "Couldn’t load projects and sessions")
    }
  }

  /// Maximum concurrent `/api/session/{id}` metadata reads while walking
  /// unknown active ancestry, kept small so background parent discovery never
  /// floods the connection alongside foreground session loads.
  static let activeAncestryConcurrency = 2

  private static func cachedActiveSessionParents(
    _ server: OpenCodeServer, activeIDs: Set<String>, roots: [String]
  ) async -> [String: String] {
    let key = server.persistenceID
    await OpenCodeReadCache.shared.noteActiveSnapshot(for: key)
    var known = await OpenCodeReadCache.shared.sessionParents(for: key)
    for root in roots {
      // Cached when running, so a family read's ancestry pass skips it.
      if activeIDs.contains(root), known[root] == nil {
        await OpenCodeReadCache.shared.storeSessionParent(nil, of: root, for: key)
      }
      known[root] = .some(nil)
    }
    var parents: [String: String] = [:]
    for start in activeIDs {
      var id = start
      var seen: Set<String> = []
      while seen.insert(id).inserted {
        guard let entry = known[id], let parent = entry else { break }
        parents[id] = parent
        id = parent
      }
    }
    return parents
  }

  static func lookupSession(
    _ server: OpenCodeServer, id: String
  ) async throws(OpenCodeClientError) -> OpenCodeSession? {
    let key = server.persistenceID
    let policy = NetworkRetry.currentPolicy
    return try await NetworkRetry.run(
      policy,
      idempotency: .idempotent,
      label: "GET /api/session/\(id)"
    ) { _ throws(OpenCodeClientError) in
      if Task.isCancelled {
        throw OpenCodeClientError(message: "Couldn’t load active session ancestry")
      }
      if await OpenCodeReadCache.shared.isSessionMissing(id, for: key) {
        return nil
      }
      let result = await OpenCodeReadCache.shared.lookupSession(
        server: key,
        sessionID: id
      ) {
        if await OpenCodeReadCache.shared.isSessionMissing(id, for: key) {
          return .success(nil)
        }
        guard await OpenCodeReadCache.shared.acquireLookupPermit(
          server: key,
          limit: activeAncestryConcurrency
        ) else {
          return .failure(OpenCodeClientError(message: "Couldn’t load active session ancestry"))
        }
        let outcome: Result<OpenCodeSession?, OpenCodeClientError>
        do {
          let response: DataPayload<SessionPayload> = try await NetworkRetry.$policy.withValue(.once) {
            try await request(path: "/api/session/\(id)", server: server)
          }
          await OpenCodeReadCache.shared.storeSessionParent(response.data.parentID, of: id, for: key)
          outcome = .success(session(from: response.data))
        } catch let error as OpenCodeClientError where error.statusCode == 404 {
          await OpenCodeReadCache.shared.storeMissingSession(id, for: key)
          outcome = .success(nil)
        } catch {
          outcome = .failure((error as? OpenCodeClientError) ?? OpenCodeClientError(message: "Couldn’t load active session ancestry"))
        }
        await OpenCodeReadCache.shared.releaseLookupPermit(server: key)
        return outcome
      }
      if Task.isCancelled {
        throw OpenCodeClientError(message: "Couldn’t load active session ancestry")
      }
      return try result.get()
    }
  }

  /// Metadata-only lookups, bounded to active ancestry, never location-scoped
  /// reads or a crawl of historic families. Parents never change, so only
  /// sessions this server hasn't answered about before are fetched, and each
  /// answer is kept as it lands: a refresh cancelled by the next event burst
  /// doesn't lose the lookups it finished.
  @concurrent
  static func requestActiveSessionParents(
    _ server: OpenCodeServer, activeIDs: Set<String>, roots: [String]
  ) async throws(OpenCodeClientError) -> [String: String] {
    let key = server.persistenceID
    var known = await OpenCodeReadCache.shared.sessionParents(for: key)
    for root in roots {
      // Cached when running, so a family read's ancestry pass skips it.
      if activeIDs.contains(root), known[root] == nil {
        await OpenCodeReadCache.shared.storeSessionParent(nil, of: root, for: key)
      }
      known[root] = .some(nil)
    }
    var fetched: Set<String> = []
    while true {
      var parents: [String: String] = [:]
      var unknown: Set<String> = []
      for start in activeIDs {
        var id = start
        var seen: Set<String> = []
        while seen.insert(id).inserted {
          guard let entry = known[id] else {
            if !fetched.contains(id) { unknown.insert(id) }
            break
          }
          guard let parent = entry else { break }
          parents[id] = parent
          id = parent
        }
      }
      guard !unknown.isEmpty else { return parents }
      let batch = Array(unknown.sorted().prefix(6))
      fetched.formUnion(batch)
      do {
        let results = try await withThrowingTaskGroup(of: (String, String??).self) { group in
          for id in batch {
            group.addTask {
              if let cached = await OpenCodeReadCache.shared.sessionParent(of: id, for: key) {
                return (id, .some(cached))
              }
              guard let session = try await lookupSession(server, id: id) else {
                return (id, nil)
              }
              return (id, .some(session.parentID))
            }
          }
          var results: [(String, String??)] = []
          for try await result in group { results.append(result) }
          return results
        }
        for (id, parent) in results {
          // A deleted session ends its chain here.
          if let parent { known[id] = .some(parent) } else { known[id] = .some(nil) }
        }
      } catch {
        throw (error as? OpenCodeClientError) ?? OpenCodeClientError(message: "Couldn’t load active session ancestry")
      }
    }
  }

  @concurrent
  static func requestSessionFamily(
    _ server: OpenCodeServer,
    root: OpenCodeSession
  ) async throws(OpenCodeClientError) -> OpenCodeSessionFamily {
    async let active: DataPayload<[String: ActiveSessionPayload]> = request(path: "/api/session/active", server: server)
    var sessions = [root]
    var queue = [root.id]
    var queueIndex = 0
    var visited = Set(queue)
    do {
      while queue.indices.contains(queueIndex), sessions.count < 100 {
        // Bound child discovery independently of the single active-status
        // request. Commit responses in queue order, not completion order.
        let end = min(queueIndex + 6, queue.count)
        let parents = Array(queue[queueIndex..<end])
        queueIndex = end
        try await withThrowingTaskGroup(of: (Int, Result<DataPayload<[SessionPayload]>, OpenCodeClientError>).self) { group in
          for (index, parentID) in parents.enumerated() {
            group.addTask {
              let result = await capturedRequest(
                DataPayload<[SessionPayload]>.self,
                path: "/api/session",
                query: [
                  URLQueryItem(name: "parentID", value: parentID),
                  URLQueryItem(name: "order", value: "desc"),
                  URLQueryItem(name: "limit", value: "100"),
                ],
                server: server
              )
              return (index, result)
            }
          }
          var completed: [Int: Result<DataPayload<[SessionPayload]>, OpenCodeClientError>] = [:]
          var next = 0
          for try await (index, result) in group {
            completed[index] = result
            while sessions.count < 100, let result = completed.removeValue(forKey: next) {
              let payload = try result.get()
              for child in payload.data.map(Self.session(from:)) where visited.insert(child.id).inserted {
                sessions.append(child)
                queue.append(child.id)
              }
              next += 1
            }
            // Match the serial traversal: retain the whole last response,
            // even if it exceeds 100, but do not consume another parent's
            // result (or error) after the cap. Cancel speculative lookups.
            if sessions.count >= 100 {
              group.cancelAll()
              break
            }
          }
        }
      }
      let activeIDs = Set(try await active.data.keys)
      let running = await activeDescendants(server, of: sessions, activeIDs: activeIDs)
      return OpenCodeSessionFamily(sessions: sessions + running, activeSessionIDs: activeIDs)
    } catch let error as OpenCodeClientError {
      throw error
    } catch {
      throw OpenCodeClientError(message: "Couldn’t load the session family")
    }
  }

  /// Running descendants the capped walk missed: past a root's 100th
  /// subagent, or under a parent it never listed. Each running session's
  /// parents are followed until they meet the family (kept, ancestors first)
  /// or another root (skipped, often straight from cached links). Bounded by
  /// the active set and `activeAncestryLimit` lookups. A failed lookup ends
  /// the search; the walk's result still stands.
  private static let activeAncestryLimit = 24

  private static func activeDescendants(
    _ server: OpenCodeServer, of family: [OpenCodeSession], activeIDs: Set<String>
  ) async -> [OpenCodeSession] {
    let key = server.persistenceID
    var parents = await OpenCodeReadCache.shared.sessionParents(for: key)
    for member in family { parents[member.id] = .some(member.parentID) }
    var members = Set(family.map(\.id))
    var fetched: [String: OpenCodeSession] = [:]
    var attempted: Set<String> = []
    var found: [OpenCodeSession] = []
    while true {
      var unknown: Set<String> = []
      for start in activeIDs.sorted() where !members.contains(start) {
        var chain: [String] = []
        var id = start
        var reachesFamily = false
        while !chain.contains(id) {
          if members.contains(id) { reachesFamily = true; break }
          chain.append(id)
          guard let entry = parents[id] else {
            if !attempted.contains(id) { unknown.insert(id) }
            break
          }
          guard let parent = entry else { break }
          id = parent
        }
        guard reachesFamily else { continue }
        let missing = chain.filter { fetched[$0] == nil }
        guard missing.isEmpty else {
          unknown.formUnion(missing.filter { !attempted.contains($0) })
          continue
        }
        for id in chain.reversed() where members.insert(id).inserted {
          if let session = fetched[id] { found.append(session) }
        }
      }
      guard !unknown.isEmpty, attempted.count < activeAncestryLimit else { return found }
      let batch = Array(unknown.sorted().prefix(min(6, activeAncestryLimit - attempted.count)))
      attempted.formUnion(batch)
      do {
        let results = try await withThrowingTaskGroup(of: (String, OpenCodeSession?).self) { group in
          for id in batch {
            group.addTask {
              (id, try await lookupSession(server, id: id))
            }
          }
          var results: [(String, OpenCodeSession?)] = []
          for try await result in group { results.append(result) }
          return results
        }
        for (id, session) in results {
          guard let session else { parents[id] = .some(nil); continue }
          parents[id] = .some(session.parentID)
          fetched[id] = session
        }
      } catch {
        guard !Task.isCancelled else { return found }
        let summary = (error as? OpenCodeClientError)?.logSummary ?? "client error"
        AppLog.network.notice("Family active ancestry stopped after \(attempted.count) lookups: \(summary)")
        return found
      }
    }
  }

  static func session(from payload: SessionPayload) -> OpenCodeSession {
    OpenCodeSession(
      id: payload.id,
      title: payload.title?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? "Untitled session",
      projectID: payload.projectID,
      directory: payload.location.directory,
      updatedAt: Date(timeIntervalSince1970: payload.time.updated / 1_000),
      idleMilliseconds: payload.time.idle,
      viewedMilliseconds: payload.time.viewed,
      model: payload.model,
      parentID: payload.parentID,
      agent: payload.agent,
      cost: payload.cost,
      alwaysNotify: payload.metadata?.alwaysNotify == true,
      revertMessageID: payload.revert?.messageID,
      archivedMilliseconds: payload.time.archived.map { Int64($0) }
    )
  }
}
