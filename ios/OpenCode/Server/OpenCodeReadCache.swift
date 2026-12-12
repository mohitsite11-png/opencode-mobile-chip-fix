import Foundation

actor OpenCodeReadCache {
  static let shared = OpenCodeReadCache()
  /// Long enough for the screens that open together to share one fetch,
  /// short enough that a provider or config change shows up the next time
  /// the model picker opens.
  private static let modelCatalogLifetime: Duration = .seconds(30)
  private var modelCatalogs: [String: (catalog: OpenCodeModelCatalog, storedAt: ContinuousClock.Instant)] = [:]

  func modelCatalog(for key: String) -> OpenCodeModelCatalog? {
    guard let entry = modelCatalogs[key], entry.storedAt.duration(to: .now) < Self.modelCatalogLifetime else { return nil }
    return entry.catalog
  }
  /// An empty catalog is not kept, so "No Models … then try again" can
  /// succeed once a provider is connected instead of needing a relaunch.
  func storeModelCatalog(_ catalog: OpenCodeModelCatalog, for key: String) {
    modelCatalogs[key] = catalog.models.isEmpty ? nil : (catalog, .now)
  }

  /// The server said its models changed (`model.updated`): every folder's
  /// next read asks it again.
  func forgetModelCatalogs(serverID: String) {
    modelCatalogs = modelCatalogs.filter { !$0.key.hasPrefix("\(serverID)|") }
  }

  /// A session's parent never changes, so each server's confirmed `childID → parentID`
  /// links (nil for a root) are kept for the app's lifetime: a Home refresh
  /// asks `/api/session/{id}` only about sessions it has never seen.
  private static let sessionParentLimit = 4_096
  private static let missingSessionTTL: Duration = .seconds(5)
  private var sessionParents: [String: [String: String?]] = [:]
  private var missingSessions: [String: [String: ContinuousClock.Instant]] = [:]

  private struct InFlightSessionLookup {
    var id: UUID
    var waiters: [UUID: CheckedContinuation<Result<OpenCodeSession?, OpenCodeClientError>, Never>]
    var task: Task<Void, Never>
  }

  private struct ServerLookupPermitPool {
    var active = 0
    var queue: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
  }

  private var inFlightSessionLookups: [String: [String: InFlightSessionLookup]] = [:]
  private var lookupPermits: [String: ServerLookupPermitPool] = [:]

  func sessionParents(for server: String) -> [String: String?] {
    sessionParents[server] ?? [:]
  }

  func sessionParent(of sessionID: String, for server: String) -> String?? {
    sessionParents[server]?[sessionID]
  }

  func storeSessionParent(_ parentID: String?, of sessionID: String, for server: String) {
    missingSessions[server]?[sessionID] = nil
    if sessionParents[server, default: [:]].count >= Self.sessionParentLimit { sessionParents[server] = [:] }
    sessionParents[server, default: [:]][sessionID] = .some(parentID)
  }

  func storeMissingSession(_ sessionID: String, for server: String, now: ContinuousClock.Instant = .now) {
    guard sessionParents[server]?[sessionID] == nil else { return }
    if missingSessions[server, default: [:]].count >= Self.sessionParentLimit { missingSessions[server] = [:] }
    missingSessions[server, default: [:]][sessionID] = now.advanced(by: Self.missingSessionTTL)
  }

  func isSessionMissing(_ sessionID: String, for server: String, now: ContinuousClock.Instant = .now) -> Bool {
    guard let expiresAt = missingSessions[server]?[sessionID] else { return false }
    if now < expiresAt { return true }
    missingSessions[server]?[sessionID] = nil
    return false
  }

  func noteActiveSnapshot(for server: String) {
    missingSessions[server] = nil
  }

  func acquireLookupPermit(server: String, limit: Int) async -> Bool {
    if Task.isCancelled { return false }
    let waiterID = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if Task.isCancelled {
          continuation.resume(returning: false)
          return
        }
        var pool = lookupPermits[server, default: ServerLookupPermitPool()]
        if pool.active < limit {
          pool.active += 1
          lookupPermits[server] = pool
          continuation.resume(returning: true)
        } else {
          pool.queue.append((id: waiterID, continuation: continuation))
          lookupPermits[server] = pool
        }
      }
    } onCancel: {
      Task {
        await self.cancelLookupPermit(server: server, waiterID: waiterID)
      }
    }
  }

  private func cancelLookupPermit(server: String, waiterID: UUID) {
    guard var pool = lookupPermits[server],
          let index = pool.queue.firstIndex(where: { $0.id == waiterID })
    else { return }
    let entry = pool.queue.remove(at: index)
    lookupPermits[server] = pool
    entry.continuation.resume(returning: false)
  }

  func releaseLookupPermit(server: String) {
    guard var pool = lookupPermits[server] else { return }
    if !pool.queue.isEmpty {
      let next = pool.queue.removeFirst()
      lookupPermits[server] = pool
      next.continuation.resume(returning: true)
    } else {
      pool.active = max(0, pool.active - 1)
      lookupPermits[server] = pool
    }
  }

  func lookupSession(
    server: String,
    sessionID: String,
    operation: @escaping @Sendable () async -> Result<OpenCodeSession?, OpenCodeClientError>
  ) async -> Result<OpenCodeSession?, OpenCodeClientError> {
    if Task.isCancelled {
      return .failure(OpenCodeClientError(message: "Couldn’t load active session ancestry"))
    }
    let waiterID = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if Task.isCancelled {
          continuation.resume(returning: .failure(OpenCodeClientError(message: "Couldn’t load active session ancestry")))
          return
        }
        if var existing = inFlightSessionLookups[server]?[sessionID] {
          existing.waiters[waiterID] = continuation
          inFlightSessionLookups[server, default: [:]][sessionID] = existing
          return
        }
        let lookupID = UUID()
        let task = Task {
          let result = await operation()
          self.completeSessionLookup(
            server: server,
            sessionID: sessionID,
            lookupID: lookupID,
            result: result
          )
        }
        inFlightSessionLookups[server, default: [:]][sessionID] = InFlightSessionLookup(
          id: lookupID,
          waiters: [waiterID: continuation],
          task: task
        )
      }
    } onCancel: {
      Task {
        await self.cancelSessionLookupWaiter(server: server, sessionID: sessionID, waiterID: waiterID)
      }
    }
  }

  private func cancelSessionLookupWaiter(server: String, sessionID: String, waiterID: UUID) {
    guard var existing = inFlightSessionLookups[server]?[sessionID],
          let continuation = existing.waiters.removeValue(forKey: waiterID)
    else { return }
    if existing.waiters.isEmpty {
      existing.task.cancel()
      inFlightSessionLookups[server]?[sessionID] = nil
    } else {
      inFlightSessionLookups[server, default: [:]][sessionID] = existing
    }
    continuation.resume(returning: .failure(OpenCodeClientError(message: "Couldn’t load active session ancestry")))
  }

  private func completeSessionLookup(
    server: String,
    sessionID: String,
    lookupID: UUID,
    result: Result<OpenCodeSession?, OpenCodeClientError>
  ) {
    guard let existing = inFlightSessionLookups[server]?[sessionID], existing.id == lookupID else { return }
    inFlightSessionLookups[server]?[sessionID] = nil
    for continuation in existing.waiters.values {
      continuation.resume(returning: result)
    }
  }
}
