import ComposableArchitecture
import Dependencies
import Foundation
import Synchronization

@DependencyClient
nonisolated struct ComposerPersistence: Sendable {
  var identity: String = ""
  var loadDraft: @Sendable (_ serverID: String, _ sessionID: String?) -> RestoredComposerDraft? = { _, _ in nil }
  var scheduleDraft: @Sendable (
    _ serverID: String,
    _ sessionID: String?,
    _ project: OpenCodeProject?,
    _ draft: SessionFeature.State.DraftState
  ) -> Void
  var clearDraft: @Sendable (_ serverID: String, _ sessionID: String?, _ discardFiles: Bool) -> Void
  var draftSessionIDs: @Sendable (_ serverID: String) -> [String] = { _ in [] }
  var sharedDrafts: @Sendable (_ serverID: String) -> [SharedDraftTarget: SharedComposerDraft] = { _ in [:] }
  var sharedDraft: @Sendable (_ serverID: String, _ sessionID: String?) -> SharedComposerDraft? = { _, _ in nil }
  var sharedDraftForAppend: @Sendable (
    _ serverID: String,
    _ sessionID: String?,
    _ isLiveOnScreen: Bool
  ) -> SharedComposerDraft = { _, _, _ in SharedComposerDraft() }
  var setSharedDraft: @Sendable (
    _ serverID: String,
    _ sessionID: String?,
    _ project: OpenCodeProject?,
    _ shared: SharedComposerDraft?
  ) -> Void
  var takeSharedDraft: @Sendable (_ serverID: String, _ sessionID: String?) -> SharedComposerDraft? = { _, _ in nil }
  var parkDraft: @Sendable (
    _ serverID: String,
    _ sessionID: String?,
    _ project: OpenCodeProject?,
    _ composer: SessionFeature.State.DraftState
  ) -> Void
  var loadOutbox: @Sendable (_ serverID: String, _ sessionID: String?) -> [RestoredOutboxEntry] = { _, _ in [] }
  var recordOutbox: @Sendable (
    _ serverID: String,
    _ sessionID: String?,
    _ draftID: String?,
    _ directory: String?,
    _ newSessionID: String,
    _ createdSession: OpenCodeSession?,
    _ pending: SessionFeature.PendingPrompt,
    _ isHeld: Bool,
    _ backgroundKey: String?
  ) -> Void
  var updateOutboxDelivery: @Sendable (
    _ messageID: String,
    _ delivery: OpenCodeDelivery,
    _ backgroundKey: String?
  ) -> Void
  var noteDraftSessionCreated: @Sendable (
    _ serverID: String,
    _ draftID: String?,
    _ session: OpenCodeSession
  ) -> Void
  var promoteDraftOutboxToSession: @Sendable (
    _ serverID: String,
    _ draftID: String?,
    _ sessionID: String
  ) -> Void
  var loadUndelivered: @Sendable (_ serverID: String, _ sessionID: String?) -> [UndeliveredPrompts.Entry] = { _, _ in [] }
  var markUndelivered: @Sendable (
    _ pending: SessionFeature.PendingPrompt,
    _ reason: String,
    _ serverID: String,
    _ sessionID: String?
  ) -> Void
  var settlePrompts: @Sendable (_ messageIDs: Set<String>) -> Void
  var loadSessionState: @Sendable (_ serverID: String, _ sessionID: String) -> PersistedSessionState? = { _, _ in nil }
  var scheduleSessionState: @Sendable (_ serverID: String, _ sessionID: String, _ update: PersistedSessionState.Update) -> Void
  var removeSession: @Sendable (_ serverID: String, _ sessionID: String?) -> Void
  var removeServer: @Sendable (_ serverID: String) -> Void
  var flush: @Sendable () async -> Void
  var removeAll: @Sendable () -> Void
  /// Attachment bytes held in memory: those drafts, outbox and failed sends refer to.
  var retainedAttachmentBytes: @Sendable () -> Int = { 0 }
}

nonisolated extension ComposerPersistence: DependencyKey, TestDependencyKey {
  static let defaultDirectory: URL = URL.applicationSupportDirectory
    .appending(component: "OpenCode", directoryHint: .isDirectory)

  static var liveValue: Self {
#if DEBUG || PERF
    let env = ProcessInfo.processInfo.environment
    if env["OPENCODE_LAB_SERVER_URL"] != nil, env["OPENCODE_LAB_PERSIST_COMPOSER"] != "1" { return inMemory() }
    if env["OPENCODE_LAB_RESET_COMPOSER_PERSISTENCE"] == "1" {
      try? FileManager.default.removeItem(at: defaultDirectory.appending(component: "composer-state.json"))
      try? FileManager.default.removeItem(at: defaultDirectory.appending(component: "ComposerAttachments"))
    }
#endif
    return make(storage: .live(defaultDirectory))
  }

  static var testValue: Self {
#if DEBUG || PERF
    let env = ProcessInfo.processInfo.environment
    if env["OPENCODE_LAB_PERSIST_COMPOSER"] == "1" { return liveValue }
#endif
    return inMemory()
  }

  static func inMemory(
    debounce: Duration = .milliseconds(500),
    now: @escaping @Sendable () -> Date = { Date() }
  ) -> Self {
    make(storage: .inMemory(), debounce: debounce, now: now)
  }

  static func make(
    storage: ComposerPersistenceStorage,
    debounce: Duration = .milliseconds(500),
    now: @escaping @Sendable () -> Date = { Date() }
  ) -> Self {
    let writer = ComposerPersistenceWriter(storage: storage, debounce: debounce, now: now)
    return Self(
      identity: storage.identity,
      loadDraft: { serverID, sessionID in
        writer.loadDraft(serverID: serverID, sessionID: sessionID)
      },
      scheduleDraft: { serverID, sessionID, project, draft in
        writer.scheduleDraft(serverID: serverID, sessionID: sessionID, project: project, draft: draft)
      },
      clearDraft: { serverID, sessionID, _ in
        writer.clearDraft(serverID: serverID, sessionID: sessionID)
      },
      draftSessionIDs: { serverID in
        writer.draftSessionIDs(serverID: serverID)
      },
      sharedDrafts: { serverID in
        writer.sharedDrafts(serverID: serverID)
      },
      sharedDraft: { serverID, sessionID in
        writer.sharedDraft(serverID: serverID, sessionID: sessionID)
      },
      sharedDraftForAppend: { serverID, sessionID, isLiveOnScreen in
        writer.sharedDraftForAppend(serverID: serverID, sessionID: sessionID, isLiveOnScreen: isLiveOnScreen)
      },
      setSharedDraft: { serverID, sessionID, project, shared in
        writer.setSharedDraft(serverID: serverID, sessionID: sessionID, project: project, shared: shared)
      },
      takeSharedDraft: { serverID, sessionID in
        writer.takeSharedDraft(serverID: serverID, sessionID: sessionID)
      },
      parkDraft: { serverID, sessionID, project, composer in
        writer.parkDraft(serverID: serverID, sessionID: sessionID, project: project, composer: composer)
      },
      loadOutbox: { serverID, sessionID in
        writer.loadOutbox(serverID: serverID, sessionID: sessionID)
      },
      recordOutbox: { serverID, sessionID, draftID, directory, newSessionID, createdSession, pending, isHeld, backgroundKey in
        writer.recordOutbox(
          serverID: serverID,
          sessionID: sessionID,
          draftID: draftID,
          directory: directory,
          newSessionID: newSessionID,
          createdSession: createdSession,
          pending: pending,
          isHeld: isHeld,
          backgroundKey: backgroundKey
        )
      },
      updateOutboxDelivery: { messageID, delivery, backgroundKey in
        writer.updateOutboxDelivery(messageID: messageID, delivery: delivery, backgroundKey: backgroundKey)
      },
      noteDraftSessionCreated: { serverID, draftID, session in
        writer.noteDraftSessionCreated(serverID: serverID, draftID: draftID, session: session)
      },
      promoteDraftOutboxToSession: { serverID, draftID, sessionID in
        writer.promoteDraftOutboxToSession(serverID: serverID, draftID: draftID, sessionID: sessionID)
      },
      loadUndelivered: { serverID, sessionID in
        writer.loadUndelivered(serverID: serverID, sessionID: sessionID)
      },
      markUndelivered: { pending, reason, serverID, sessionID in
        writer.markUndelivered(pending: pending, reason: reason, serverID: serverID, sessionID: sessionID)
      },
      settlePrompts: { messageIDs in
        writer.settlePrompts(messageIDs: messageIDs)
      },
      loadSessionState: { serverID, sessionID in
        writer.loadSessionState(serverID: serverID, sessionID: sessionID)
      },
      scheduleSessionState: { serverID, sessionID, update in
        writer.scheduleSessionState(serverID: serverID, sessionID: sessionID, update: update)
      },
      removeSession: { serverID, sessionID in
        writer.removeSession(serverID: serverID, sessionID: sessionID)
      },
      removeServer: { serverID in
        writer.removeServer(serverID: serverID)
      },
      flush: {
        await writer.flush()
      },
      removeAll: {
        writer.removeAll()
      },
      retainedAttachmentBytes: {
        writer.retainedAttachmentBytes()
      }
    )
  }
}

nonisolated extension DependencyValues {
  var composerPersistence: ComposerPersistence {
    get { self[ComposerPersistence.self] }
    set { self[ComposerPersistence.self] = newValue }
  }
}

// MARK: - Debounced Writer

private nonisolated final class ComposerPersistenceWriter: Sendable {
  private struct DraftKey: Hashable, Sendable {
    var serverID: String
    var sessionID: String?
  }

  private struct WriterState {
    var loaded: PersistedComposerState?
    var dirty = false
    var generation = 0
    var pendingTask: Task<Void, Never>?
    /// Bytes of the attachments drafts, outbox and failed sends refer to;
    /// the rest go at the next manifest commit.
    var attachmentCache: [UUID: Data] = [:]
    var pendingAttachmentWrites: [UUID: Data] = [:]
    /// Blobs known to be on disk. An attachment's bytes never change for its
    /// ID, so each is written once.
    var storedAttachmentIDs: Set<UUID> = []
    /// Blobs the flush under way is writing; they count as stored only once it lands.
    var writingAttachmentIDs: Set<UUID> = []
    /// The references the blob directory was last cleaned to; nil until the
    /// first clean after launch, which also learns what's on disk.
    var cleanedAttachmentIDs: Set<UUID>?
    var inMemoryFiles: [DraftKey: [ComposerFileAttachment]] = [:]
    var waitingShares: [DraftKey: SharedComposerDraft] = [:]
    /// Bumped by `removeAll`, so a write already under way can't vouch for
    /// blobs it removed.
    var epoch = 0
  }

  /// One flush's work, taken under `state` and written outside it.
  private struct Snapshot {
    var diskState: PersistedComposerState
    var writes: [UUID: Data]
    /// The references to clean the blob directory to, when they've changed.
    var clean: Set<UUID>?
    var epoch: Int
  }

  private struct Written {
    var blobs: Set<UUID>
    /// The manifest landed; until it does, the one before it stands.
    var committed = false
    var onDisk: Set<UUID>?
  }

  private let storage: ComposerPersistenceStorage
  private let debounce: Duration
  private let now: @Sendable () -> Date
  private let state = Mutex(WriterState())
  /// One flush writes at a time, so a clean can't delete a blob a later
  /// flush just wrote.
  private let flushing = Mutex(())

  init(
    storage: ComposerPersistenceStorage,
    debounce: Duration,
    now: @escaping @Sendable () -> Date
  ) {
    self.storage = storage
    self.debounce = debounce
    self.now = now
  }

  func loadDraft(serverID: String, sessionID: String?) -> RestoredComposerDraft? {
    state.withLock { state in
      loadDraftLocked(&state, serverID: serverID, sessionID: sessionID)
    }
  }

  func draftSessionIDs(serverID: String) -> [String] {
    state.withLock { state in
      let current = ensureLoaded(&state) ?? PersistedComposerState()
      var ids = Set<String>()
      for record in current.drafts where record.serverID == serverID {
        if let sessionID = record.sessionID { ids.insert(sessionID) }
      }
      for key in state.inMemoryFiles.keys where key.serverID == serverID {
        if let sessionID = key.sessionID { ids.insert(sessionID) }
      }
      return Array(ids)
    }
  }

  func sharedDrafts(serverID: String) -> [SharedDraftTarget: SharedComposerDraft] {
    state.withLock { state in
      _ = ensureLoaded(&state)
      var result: [SharedDraftTarget: SharedComposerDraft] = [:]
      for (key, shared) in state.waitingShares where key.serverID == serverID {
        result[SharedDraftTarget(sessionID: key.sessionID)] = shared
      }
      return result
    }
  }

  func sharedDraft(serverID: String, sessionID: String?) -> SharedComposerDraft? {
    state.withLock { state in
      _ = ensureLoaded(&state)
      return state.waitingShares[DraftKey(serverID: serverID, sessionID: sessionID)]
    }
  }

  func sharedDraftForAppend(serverID: String, sessionID: String?, isLiveOnScreen: Bool) -> SharedComposerDraft {
    state.withLock { state in
      let key = DraftKey(serverID: serverID, sessionID: sessionID)
      if let waiting = state.waitingShares[key] {
        return waiting
      }
      if !isLiveOnScreen, let restored = loadDraftLocked(&state, serverID: serverID, sessionID: sessionID) {
        return SharedComposerDraft(restored: restored)
      }
      return SharedComposerDraft()
    }
  }

  func setSharedDraft(
    serverID: String,
    sessionID: String?,
    project: OpenCodeProject?,
    shared: SharedComposerDraft?
  ) {
    let generation = state.withLock { state -> Int? in
      let key = DraftKey(serverID: serverID, sessionID: sessionID)
      guard let shared, !shared.isEmpty else {
        state.waitingShares[key] = nil
        return nil
      }
      let draft = shared.draftState
      let generation = draft.isEmpty
        ? nil
        : upsertDraftLocked(&state, serverID: serverID, sessionID: sessionID, project: project, draft: draft)
      state.waitingShares[key] = shared
      return generation
    }
    if let generation {
      scheduleWrite(generation: generation)
    }
  }

  func takeSharedDraft(serverID: String, sessionID: String?) -> SharedComposerDraft? {
    state.withLock { state in
      _ = ensureLoaded(&state)
      return state.waitingShares.removeValue(forKey: DraftKey(serverID: serverID, sessionID: sessionID))
    }
  }

  func parkDraft(
    serverID: String,
    sessionID: String?,
    project: OpenCodeProject?,
    composer: SessionFeature.State.DraftState
  ) {
    let generation = state.withLock { state -> Int? in
      _ = ensureLoaded(&state)
      let key = DraftKey(serverID: serverID, sessionID: sessionID)
      let waiting = state.waitingShares.removeValue(forKey: key)
      if composer.isEmpty {
        if let waiting, !waiting.isEmpty {
          let draft = waiting.draftState
          let generation = draft.isEmpty
            ? nil
            : upsertDraftLocked(&state, serverID: serverID, sessionID: sessionID, project: project, draft: draft)
          state.waitingShares[key] = waiting
          return generation
        }
        return clearDraftLocked(&state, serverID: serverID, sessionID: sessionID)
      }
      var merged = SharedComposerDraft(composer: composer, projectID: project?.id)
      if let waiting {
        merged.append(waiting)
      }
      var mergedDraft = merged.draftState
      if let snapshot = composer.undoSnapshot, mergedDraft.text == snapshot.restoredDraft {
        mergedDraft.undoSnapshot = snapshot
      }
      let generation = upsertDraftLocked(&state, serverID: serverID, sessionID: sessionID, project: project, draft: mergedDraft)
      if waiting != nil {
        state.waitingShares[key] = merged
      }
      return generation
    }
    if let generation {
      scheduleWrite(generation: generation)
    }
  }

  func scheduleDraft(
    serverID: String,
    sessionID: String?,
    project: OpenCodeProject?,
    draft: SessionFeature.State.DraftState
  ) {
    if draft.isEmpty {
      clearDraft(serverID: serverID, sessionID: sessionID)
      return
    }
    let generation = state.withLock { state -> Int? in
      upsertDraftLocked(&state, serverID: serverID, sessionID: sessionID, project: project, draft: draft)
    }
    if let generation {
      scheduleWrite(generation: generation)
    }
  }

  func clearDraft(serverID: String, sessionID: String?) {
    let generation = state.withLock { state -> Int? in
      clearDraftLocked(&state, serverID: serverID, sessionID: sessionID)
    }
    if let generation {
      scheduleWrite(generation: generation)
    }
  }

  func loadOutbox(serverID: String, sessionID: String?) -> [RestoredOutboxEntry] {
    state.withLock { state in
      let current = ensureLoaded(&state) ?? PersistedComposerState()
      return current.outbox.compactMap { record in
        guard record.serverID == serverID else { return nil }
        if let sessionID {
          guard record.sessionID == sessionID || record.createdSession?.id == sessionID else { return nil }
        } else {
          guard record.sessionID == nil || record.draftID != nil else { return nil }
        }
        return makeRestoredOutboxEntry(record, state: &state)
      }
    }
  }

  func recordOutbox(
    serverID: String,
    sessionID: String?,
    draftID: String?,
    directory: String?,
    newSessionID: String,
    createdSession: OpenCodeSession?,
    pending: SessionFeature.PendingPrompt,
    isHeld: Bool,
    backgroundKey: String?
  ) {
    let timestamp = now()
    let pendingRecord = makePendingPromptRecord(pending)
    let outboxRecord = PersistedComposerState.OutboxRecord(
      serverID: serverID,
      sessionID: sessionID,
      draftID: sessionID == nil ? draftID : nil,
      directory: directory,
      newSessionID: newSessionID,
      createdSession: createdSession,
      pending: pendingRecord,
      isHeld: isHeld,
      backgroundKey: backgroundKey,
      updatedAt: timestamp
    )
    let generation = state.withLock { state -> Int? in
      guard var current = ensureLoaded(&state) else { return nil }
      cacheAttachments(pending.attachments, in: &state)
      if let index = current.outbox.firstIndex(where: { $0.pending.messageID == pending.messageID }) {
        var merged = outboxRecord
        if merged.directory == nil { merged.directory = current.outbox[index].directory }
        if merged.createdSession == nil { merged.createdSession = current.outbox[index].createdSession }
        if merged.sessionID == nil { merged.sessionID = current.outbox[index].sessionID }
        if merged.sessionID != nil {
          merged.draftID = nil
        } else if merged.draftID == nil {
          merged.draftID = current.outbox[index].draftID
        }
        if current.outbox[index] == merged { return nil }
        current.outbox[index] = merged
      } else {
        current.outbox.append(outboxRecord)
      }
      state.loaded = current
      state.dirty = true
      state.generation += 1
      return state.generation
    }
    if let generation {
      scheduleWrite(generation: generation)
    }
  }

  func updateOutboxDelivery(messageID: String, delivery: OpenCodeDelivery, backgroundKey: String?) {
    let timestamp = now()
    let generation = state.withLock { state -> Int? in
      guard var current = ensureLoaded(&state) else { return nil }
      guard let index = current.outbox.firstIndex(where: { $0.pending.messageID == messageID }) else {
        return nil
      }
      guard current.outbox[index].pending.delivery != delivery
        || current.outbox[index].backgroundKey != backgroundKey else {
        return nil
      }
      current.outbox[index].pending.delivery = delivery
      current.outbox[index].backgroundKey = backgroundKey
      current.outbox[index].updatedAt = timestamp
      state.loaded = current
      state.dirty = true
      state.generation += 1
      return state.generation
    }
    if let generation {
      scheduleWrite(generation: generation)
    }
  }

  func noteDraftSessionCreated(serverID: String, draftID: String?, session: OpenCodeSession) {
    let timestamp = now()
    let generation = state.withLock { state -> Int? in
      guard var current = ensureLoaded(&state) else { return nil }
      var changed = false
      for index in current.outbox.indices {
        guard current.outbox[index].serverID == serverID else { continue }
        if let draftID {
          guard current.outbox[index].draftID == draftID || current.outbox[index].pending.messageID == draftID else {
            continue
          }
        } else {
          guard current.outbox[index].sessionID == nil else { continue }
        }
        current.outbox[index].createdSession = session
        current.outbox[index].sessionID = session.id
        current.outbox[index].updatedAt = timestamp
        changed = true
      }
      let draftMessageIDs = Set(
        current.outbox
          .filter { $0.serverID == serverID && $0.sessionID == session.id }
          .map(\.pending.messageID)
      )
      for index in current.undelivered.indices {
        guard current.undelivered[index].serverID == serverID,
              current.undelivered[index].sessionID == nil,
              draftMessageIDs.contains(current.undelivered[index].pending.messageID) else {
          continue
        }
        current.undelivered[index].sessionID = session.id
        current.undelivered[index].updatedAt = timestamp
        changed = true
      }
      guard changed else { return nil }
      state.loaded = current
      state.dirty = true
      state.generation += 1
      return state.generation
    }
    if let generation {
      scheduleWrite(generation: generation)
    }
  }

  func promoteDraftOutboxToSession(serverID: String, draftID: String?, sessionID: String) {
    let generation = state.withLock { state -> Int? in
      guard var current = ensureLoaded(&state) else { return nil }
      var changed = false
      for index in current.outbox.indices {
        guard current.outbox[index].serverID == serverID,
              current.outbox[index].sessionID == sessionID
                || current.outbox[index].createdSession?.id == sessionID
                || (draftID != nil && (current.outbox[index].draftID == draftID || current.outbox[index].pending.messageID == draftID)) else {
          continue
        }
        if let draftID, current.outbox[index].draftID != nil, current.outbox[index].draftID != draftID { continue }
        if current.outbox[index].draftID != nil || current.outbox[index].sessionID != sessionID {
          current.outbox[index].draftID = nil
          current.outbox[index].sessionID = sessionID
          changed = true
        }
      }
      guard changed else { return nil }
      state.loaded = current
      state.dirty = true
      state.generation += 1
      return state.generation
    }
    if let generation {
      scheduleWrite(generation: generation)
    }
  }

  func loadUndelivered(serverID: String, sessionID: String?) -> [UndeliveredPrompts.Entry] {
    state.withLock { state in
      let current = ensureLoaded(&state) ?? PersistedComposerState()
      return current.undelivered.compactMap { record in
        guard record.serverID == serverID, record.sessionID == sessionID else { return nil }
        return UndeliveredPrompts.Entry(
          pending: restorePendingPrompt(record.pending, state: &state),
          reason: record.reason
        )
      }
    }
  }

  func markUndelivered(
    pending: SessionFeature.PendingPrompt,
    reason: String,
    serverID: String,
    sessionID: String?
  ) {
    let timestamp = now()
    let pendingRecord = makePendingPromptRecord(pending)
    let record = PersistedComposerState.UndeliveredRecord(
      serverID: serverID,
      sessionID: sessionID,
      pending: pendingRecord,
      reason: reason,
      updatedAt: timestamp
    )
    let generation = state.withLock { state -> Int? in
      guard var current = ensureLoaded(&state) else { return nil }
      cacheAttachments(pending.attachments, in: &state)
      current.undelivered.removeAll { $0.pending.messageID == pending.messageID }
      current.undelivered.append(record)
      if let outboxIndex = current.outbox.firstIndex(where: { $0.pending.messageID == pending.messageID }) {
        current.outbox[outboxIndex].isHeld = true
        if let sessionID { current.outbox[outboxIndex].sessionID = sessionID }
        current.outbox[outboxIndex].updatedAt = timestamp
      }
      state.loaded = current
      state.dirty = true
      state.generation += 1
      return state.generation
    }
    if let generation {
      scheduleWrite(generation: generation)
    }
  }

  func settlePrompts(messageIDs: Set<String>) {
    guard !messageIDs.isEmpty else { return }
    let generation = state.withLock { state -> Int? in
      guard var current = ensureLoaded(&state) else { return nil }
      let beforeOutbox = current.outbox.count
      let beforeUndelivered = current.undelivered.count
      current.outbox.removeAll { messageIDs.contains($0.pending.messageID) }
      current.undelivered.removeAll { messageIDs.contains($0.pending.messageID) }
      guard current.outbox.count != beforeOutbox || current.undelivered.count != beforeUndelivered else {
        return nil
      }
      state.loaded = current
      state.dirty = true
      state.generation += 1
      return state.generation
    }
    if let generation {
      scheduleWrite(generation: generation)
    }
  }

  func loadSessionState(serverID: String, sessionID: String) -> PersistedSessionState? {
    state.withLock { state in
      ensureLoaded(&state)?.sessionStates?.first { $0.serverID == serverID && $0.sessionID == sessionID }?.state
    }
  }

  func scheduleSessionState(serverID: String, sessionID: String, update: PersistedSessionState.Update) {
    let timestamp = now()
    let generation = state.withLock { state -> Int? in
      guard var current = ensureLoaded(&state) else { return nil }
      guard current.applySessionState(update, serverID: serverID, sessionID: sessionID, at: timestamp) else { return nil }
      state.loaded = current
      state.dirty = true
      state.generation += 1
      return state.generation
    }
    if let generation {
      scheduleWrite(generation: generation)
    }
  }

  func removeSession(serverID: String, sessionID: String?) {
    let generation = state.withLock { state -> Int? in
      guard var current = ensureLoaded(&state) else { return nil }
      let key = DraftKey(serverID: serverID, sessionID: sessionID)
      state.inMemoryFiles[key] = nil
      state.waitingShares[key] = nil
      let beforeDrafts = current.drafts.count
      let beforeOutbox = current.outbox.count
      let beforeUndelivered = current.undelivered.count
      current.drafts.removeAll { $0.serverID == serverID && $0.sessionID == sessionID }
      current.outbox.removeAll {
        $0.serverID == serverID && ($0.sessionID == sessionID || ($0.createdSession?.id != nil && $0.createdSession?.id == sessionID))
      }
      current.undelivered.removeAll { $0.serverID == serverID && $0.sessionID == sessionID }
      let removedState = current.removeSessionStates { $0.serverID == serverID && $0.sessionID == sessionID }
      guard current.drafts.count != beforeDrafts
        || current.outbox.count != beforeOutbox
        || current.undelivered.count != beforeUndelivered || removedState else {
        return nil
      }
      state.loaded = current
      state.dirty = true
      state.generation += 1
      return state.generation
    }
    if let generation {
      scheduleWrite(generation: generation)
    }
  }

  func removeServer(serverID: String) {
    let generation = state.withLock { state -> Int? in
      guard var current = ensureLoaded(&state) else { return nil }
      state.inMemoryFiles = state.inMemoryFiles.filter { $0.key.serverID != serverID }
      state.waitingShares = state.waitingShares.filter { $0.key.serverID != serverID }
      let beforeDrafts = current.drafts.count
      let beforeOutbox = current.outbox.count
      let beforeUndelivered = current.undelivered.count
      current.drafts.removeAll { $0.serverID == serverID }
      current.outbox.removeAll { $0.serverID == serverID }
      current.undelivered.removeAll { $0.serverID == serverID }
      let removedStates = current.removeSessionStates { $0.serverID == serverID }
      guard current.drafts.count != beforeDrafts
        || current.outbox.count != beforeOutbox
        || current.undelivered.count != beforeUndelivered || removedStates else {
        return nil
      }
      state.loaded = current
      state.dirty = true
      state.generation += 1
      return state.generation
    }
    if let generation {
      scheduleWrite(generation: generation)
    }
  }

  func flush() async {
    let task = state.withLock { state -> Task<Void, Never>? in
      let task = state.pendingTask
      state.pendingTask = nil
      return task
    }
    task?.cancel()
    flushLocked()
  }

  func removeAll() {
    let task = state.withLock { state -> Task<Void, Never>? in
      let task = state.pendingTask
      state = WriterState(loaded: PersistedComposerState(), epoch: state.epoch + 1)
      return task
    }
    task?.cancel()
    storage.removeAll()
  }

  func retainedAttachmentBytes() -> Int {
    // Every queued write is also in the cache.
    state.withLock { $0.attachmentCache.values.reduce(0) { $0 + $1.count } }
  }

  // MARK: - Private Helpers

  /// The state, read from disk the first time. Nil while the file can't be
  /// read (before first unlock): nothing is changed or written on top of a
  /// state that wasn't read, and the next call reads again.
  private func ensureLoaded(_ state: inout WriterState) -> PersistedComposerState? {
    if let loaded = state.loaded {
      return loaded
    }
    let data: Data?
    do {
      data = try storage.readStateData()
    } catch {
      AppLog.app.error("Couldn’t read composer state: \((error as NSError).code)")
      return nil
    }
    var decoded: PersistedComposerState
    if let data, let stateOnDisk = try? JSONDecoder().decode(PersistedComposerState.self, from: data) {
      decoded = stateOnDisk
    } else {
      decoded = PersistedComposerState()
    }
    let pruned = decoded.pruneStale(at: now())
    state.loaded = decoded
    if pruned {
      // Nothing can be flushing before the state is loaded, so this writes in place.
      let snapshot = takeSnapshot(&state, diskState: decoded)
      commit(persist(snapshot), of: snapshot, in: &state)
    }
    return decoded
  }

  private func loadDraftLocked(_ state: inout WriterState, serverID: String, sessionID: String?) -> RestoredComposerDraft? {
    let current = ensureLoaded(&state) ?? PersistedComposerState()
    let key = DraftKey(serverID: serverID, sessionID: sessionID)
    let inMemoryFiles = state.inMemoryFiles[key]
    if let record = current.drafts.first(where: { $0.serverID == serverID && $0.sessionID == sessionID }) {
      let attachments = record.attachments.compactMap { restoreAttachment($0, state: &state) }
      let files = inMemoryFiles ?? record.files.map(restoreUploadedFile)
      let draft = SessionFeature.State.DraftState(
        text: record.text,
        attachments: attachments,
        files: files,
        location: record.location,
        chips: record.chips,
        undoSnapshot: record.undoSnapshot
      )
      guard !draft.isEmpty else { return nil }
      return RestoredComposerDraft(
        project: record.project,
        draft: draft,
        updatedAt: record.updatedAt
      )
    }
    guard let files = inMemoryFiles, !files.isEmpty else { return nil }
    return RestoredComposerDraft(
      project: nil,
      draft: SessionFeature.State.DraftState(files: files),
      updatedAt: now()
    )
  }

  private func upsertDraftLocked(
    _ state: inout WriterState,
    serverID: String,
    sessionID: String?,
    project: OpenCodeProject?,
    draft: SessionFeature.State.DraftState
  ) -> Int? {
    guard var current = ensureLoaded(&state) else { return nil }
    let key = DraftKey(serverID: serverID, sessionID: sessionID)
    state.waitingShares[key] = nil
    state.inMemoryFiles[key] = draft.files.isEmpty ? nil : draft.files
    let timestamp = now()
    let attachmentRecords = draft.attachments.map(PersistedComposerState.AttachmentRecord.init)
    let fileRecords = draft.files.compactMap(PersistedComposerState.UploadedFileRecord.init)
    let record = PersistedComposerState.DraftRecord(
      serverID: serverID,
      sessionID: sessionID,
      project: sessionID == nil ? project : nil,
      text: draft.text,
      attachments: attachmentRecords,
      files: fileRecords,
      location: draft.location,
      chips: draft.chips,
      undoSnapshot: draft.undoSnapshot,
      updatedAt: timestamp
    )
    if let index = current.drafts.firstIndex(where: { $0.serverID == serverID && $0.sessionID == sessionID }) {
      let existing = current.drafts[index]
      let effectiveRecord = PersistedComposerState.DraftRecord(
        serverID: serverID,
        sessionID: sessionID,
        project: sessionID == nil ? (project ?? existing.project) : nil,
        text: draft.text,
        attachments: attachmentRecords,
        files: fileRecords,
        location: draft.location,
        chips: draft.chips,
        undoSnapshot: draft.undoSnapshot,
        updatedAt: timestamp
      )
      if existing.project == effectiveRecord.project,
         existing.text == effectiveRecord.text,
         existing.attachments == effectiveRecord.attachments,
         existing.files == effectiveRecord.files,
         existing.location == effectiveRecord.location,
         existing.chips == effectiveRecord.chips,
         existing.undoSnapshot == effectiveRecord.undoSnapshot {
        return nil
      }
      current.drafts[index] = effectiveRecord
    } else {
      guard record.hasPersistedContent else {
        state.loaded = current
        return nil
      }
      current.drafts.append(record)
    }
    cacheAttachments(draft.attachments, in: &state)
    state.loaded = current
    state.dirty = true
    state.generation += 1
    return state.generation
  }

  private func clearDraftLocked(_ state: inout WriterState, serverID: String, sessionID: String?) -> Int? {
    guard var current = ensureLoaded(&state) else { return nil }
    let key = DraftKey(serverID: serverID, sessionID: sessionID)
    state.inMemoryFiles[key] = nil
    state.waitingShares[key] = nil
    guard let index = current.drafts.firstIndex(where: { $0.serverID == serverID && $0.sessionID == sessionID }) else {
      return nil
    }
    let removed = current.drafts.remove(at: index)
    state.loaded = current
    guard removed.hasPersistedContent else { return nil }
    state.dirty = true
    state.generation += 1
    return state.generation
  }

  private func cacheAttachments(_ attachments: [OpenCodeOutgoingAttachment], in state: inout WriterState) {
    for attachment in attachments where !attachment.data.isEmpty {
      state.attachmentCache[attachment.id] = attachment.data
      if !state.storedAttachmentIDs.contains(attachment.id), !state.writingAttachmentIDs.contains(attachment.id) {
        state.pendingAttachmentWrites[attachment.id] = attachment.data
      }
    }
  }

  private func scheduleWrite(generation: Int) {
    let debounce = debounce
    state.withLock { state in
      // A later change already scheduled its own flush, which covers this one.
      guard state.generation == generation else { return }
      state.pendingTask?.cancel()
      state.pendingTask = Task { [weak self] in
        try? await Task.sleep(for: debounce)
        guard !Task.isCancelled else { return }
        self?.flushIfGenerationMatches(generation)
      }
    }
  }

  private func flushIfGenerationMatches(_ generation: Int) {
    flushing.withLock { _ in
      let snapshot = state.withLock { state -> Snapshot? in
        guard state.dirty, state.generation == generation, let current = state.loaded else {
          return nil
        }
        state.pendingTask = nil
        return takeSnapshot(&state, diskState: current)
      }
      guard let snapshot else { return }
      let written = persist(snapshot)
      state.withLock { commit(written, of: snapshot, in: &$0) }
    }
  }

  private func flushLocked() {
    flushing.withLock { _ in
      let snapshot = state.withLock { state -> Snapshot? in
        guard state.dirty, let current = state.loaded else {
          return nil
        }
        return takeSnapshot(&state, diskState: current)
      }
      guard let snapshot else { return }
      let written = persist(snapshot)
      state.withLock { commit(written, of: snapshot, in: &$0) }
    }
  }

  private func takeSnapshot(_ state: inout WriterState, diskState current: PersistedComposerState) -> Snapshot {
    state.dirty = false
    var diskState = current
    diskState.drafts.removeAll { !$0.hasPersistedContent }
    let referenced = diskState.referencedAttachmentIDs
    let writes = state.pendingAttachmentWrites.filter { referenced.contains($0.key) }
    state.pendingAttachmentWrites = [:]
    state.writingAttachmentIDs = Set(writes.keys)
    return Snapshot(
      diskState: diskState,
      writes: writes,
      clean: state.cleanedAttachmentIDs == referenced ? nil : referenced,
      epoch: state.epoch
    )
  }

  /// New blobs, then the manifest naming them, then the blobs it no longer
  /// names: a manifest only goes out once every blob it names is on disk,
  /// and a blob only goes once a manifest without it has landed.
  private func persist(_ snapshot: Snapshot) -> Written {
    var written = Written(blobs: [])
    for (id, data) in snapshot.writes where storage.writeAttachment(id, data) {
      written.blobs.insert(id)
    }
    guard written.blobs.count == snapshot.writes.count else { return written }
    if snapshot.diskState.isEmpty {
      written.committed = storage.writeStateData(nil)
    } else if let encoded = try? JSONEncoder().encode(snapshot.diskState) {
      written.committed = storage.writeStateData(encoded)
    }
    guard written.committed else { return written }
    written.onDisk = snapshot.clean.map { storage.removeAttachments($0) }
    return written
  }

  /// Records what reached disk, lets go of bytes nothing refers to any more,
  /// and queues again any referenced blob that isn't on disk (a failed write,
  /// or one cleaned away while it was being added back). A flush that didn't
  /// land keeps its bytes and stays dirty, so the next flush tries again.
  private func commit(_ written: Written, of snapshot: Snapshot, in state: inout WriterState) {
    guard snapshot.epoch == state.epoch else { return }
    state.writingAttachmentIDs = []
    state.storedAttachmentIDs.formUnion(written.blobs)
    if !written.committed {
      state.dirty = true
      for (id, data) in snapshot.writes where !written.blobs.contains(id) && state.pendingAttachmentWrites[id] == nil {
        state.pendingAttachmentWrites[id] = data
        state.attachmentCache[id] = data
      }
    }
    if let onDisk = written.onDisk {
      state.cleanedAttachmentIDs = snapshot.clean
      state.storedAttachmentIDs = onDisk
    }
    let referenced = state.loaded?.referencedAttachmentIDs ?? []
    let queued = state.pendingAttachmentWrites
    state.attachmentCache = state.attachmentCache.filter { referenced.contains($0.key) || queued[$0.key] != nil }
    for id in referenced where !state.storedAttachmentIDs.contains(id) && state.pendingAttachmentWrites[id] == nil {
      guard let data = state.attachmentCache[id] else { continue }
      state.pendingAttachmentWrites[id] = data
      state.dirty = true
    }
  }

  private func makePendingPromptRecord(_ pending: SessionFeature.PendingPrompt) -> PersistedComposerState.PendingPromptRecord {
    PersistedComposerState.PendingPromptRecord(
      messageID: pending.messageID,
      text: pending.text,
      attachments: pending.attachments.map(PersistedComposerState.AttachmentRecord.init),
      files: pending.files.compactMap(PersistedComposerState.UploadedFileRecord.init),
      wasRunning: pending.wasRunning,
      delivery: pending.delivery,
      requestEpoch: pending.requestEpoch,
      model: pending.model,
      page: pending.page,
      mentions: pending.mentions,
      chips: pending.chips
    )
  }

  private func makeRestoredOutboxEntry(
    _ record: PersistedComposerState.OutboxRecord,
    state: inout WriterState
  ) -> RestoredOutboxEntry {
    RestoredOutboxEntry(
      serverID: record.serverID,
      sessionID: record.sessionID,
      draftID: record.draftID,
      directory: record.directory,
      newSessionID: record.newSessionID,
      createdSession: record.createdSession,
      pending: restorePendingPrompt(record.pending, state: &state),
      isHeld: record.isHeld,
      backgroundKey: record.backgroundKey,
      updatedAt: record.updatedAt
    )
  }

  private func restorePendingPrompt(
    _ record: PersistedComposerState.PendingPromptRecord,
    state: inout WriterState
  ) -> SessionFeature.PendingPrompt {
    let attachments = record.attachments.compactMap { restoreAttachment($0, state: &state) }
    let files = record.files.map(restoreUploadedFile)
    return SessionFeature.PendingPrompt(
      messageID: record.messageID,
      text: record.text,
      attachments: attachments,
      files: files,
      wasRunning: record.wasRunning,
      delivery: record.delivery,
      requestEpoch: record.requestEpoch,
      model: record.model,
      page: record.page,
      mentions: record.mentions,
      chips: record.chips
    )
  }

  private func restoreAttachment(
    _ record: PersistedComposerState.AttachmentRecord,
    state: inout WriterState
  ) -> OpenCodeOutgoingAttachment? {
    let data: Data
    if let cached = state.attachmentCache[record.id] {
      data = cached
    } else if let onDisk = storage.readAttachment(record.id) {
      state.attachmentCache[record.id] = onDisk
      state.storedAttachmentIDs.insert(record.id)
      data = onDisk
    } else if record.mediaHash != nil {
      data = Data()
    } else {
      return nil
    }
    let pastedText = record.hasPastedText && !data.isEmpty ? String(data: data, encoding: .utf8) : nil
    return OpenCodeOutgoingAttachment(
      id: record.id, data: data, mime: record.mime, name: record.name,
      mediaHash: record.mediaHash, byteCount: record.byteCount,
      pastedText: pastedText, pasted: record.pasted, videoDuration: record.videoDuration,
      localVideoAssetIdentifier: record.localVideoAssetIdentifier
    )
  }

  private func restoreUploadedFile(
    _ record: PersistedComposerState.UploadedFileRecord
  ) -> ComposerFileAttachment {
    ComposerFileAttachment(
      ComposerStagedFile(
        id: record.id,
        name: record.name,
        mime: record.mime,
        size: record.size,
        url: FileManager.default.temporaryDirectory.appending(component: record.name)
      ),
      status: .uploaded(path: record.uploadedPath)
    )
  }
}
