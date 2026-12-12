import Dependencies
import Foundation
import Synchronization
import UIKit

/// Sends from this phone waiting for the server, in the order they were
/// made. Each session (or draft, until its session exists) is one lane that
/// delivers one message at a time, so the server admits them in order, while
/// the screen shows every send at once and never waits for it.
///
/// It lives for the app's lifetime, outside any screen: leaving a session,
/// switching sessions, or backgrounding the app doesn't stop a lane, and a
/// screen that opens on the session shows what's still on its way. What the
/// reader asks of a send (Delete, Move to Queue, Send Now) is kept on the
/// send itself, so it holds wherever the reader goes: a send still waiting
/// changes before it's posted, and one already being posted changes on the
/// server once it's admitted. A send that fails for good, or that Stop holds
/// back, is held: sends behind a held one wait until it's retried (in its
/// place) or deleted. Every send ends delivered or held as a failed send the
/// screen shows with Retry and Delete; none is ever left without a way on.
nonisolated final class PromptOutbox: Sendable {
  enum Lane: Hashable, Sendable {
    case session(String)
    /// A new session's draft, named by its first message. Once a send
    /// creates the session, later sends in the lane go to it.
    case draft(String)
  }

  enum Status: Sendable {
    /// Delivered or failed, with the send as it last stood.
    case settled(SessionFeature.DeliveryOutcome, SessionFeature.PendingPrompt)
    /// Deleted: never posted, or taken back from the server once admitted.
    case withdrawn
    /// Stop held it back before it was posted; the screen that stopped it
    /// shows it as a failed send.
    case stopped
    /// A change asked for while it was being posted didn't reach the server.
    case updateFailed(sessionID: String, restoring: OpenCodeDelivery?, OpenCodeClientError)
    /// Blocking foreground work was moved (or failed to move) ahead of a steer.
    case backgroundMoved(sessionID: String, key: String, OpenCodeClientError?)
    /// The send ended (or was held) without moving the work it claimed.
    case backgroundUnused(key: String)
  }

  /// What a delivery job does next, from what the reader has asked.
  enum Attempt: Sendable {
    case post(SessionFeature.PendingPrompt)
    case cancelled
    case stopped
    /// A retry replaced it; the new job takes over and this one just ends.
    case superseded
  }

  /// What the reader asked of a send while it was being posted.
  struct Intent: Equatable, Sendable {
    var cancelled = false
    /// Stop came while it was being posted: it finishes this attempt and,
    /// if that fails, isn't tried again.
    var stopped = false
    /// Set when the delivery wanted now isn't the one it was posted with.
    var changedDelivery: OpenCodeDelivery?
    var postedDelivery: OpenCodeDelivery?
  }

  /// A delivery job's view of its send.
  struct Handle: Sendable {
    /// The session an earlier send in a draft's lane created, if any.
    let createdSessionID: String?
    /// The ID a draft's lane creates its session with, the same for every
    /// attempt, so a retry after a lost response can't make a second one.
    let newSessionID: String
    /// The send as it stands now.
    let current: @Sendable () -> SessionFeature.PendingPrompt
    /// Called before each attempt: posts it as it stands now, or stops.
    let begin: @Sendable () -> Attempt
    /// Waits out `sleep` before trying again: true to try again, false when
    /// `sleep` gave up (the retry budget ran out offline) or Delete or Stop
    /// ended it early.
    let wait: @Sendable (_ sleep: @escaping @Sendable () async -> Bool) async -> Bool
    let intent: @Sendable () -> Intent
    /// A failed deferred change: the screen hears it, and the send is kept
    /// as the server has it (a failed PATCH keeps the delivery it was posted
    /// with).
    let report: @Sendable (Status) -> Void
    /// The draft's session exists: Stop from here on is a session's Stop.
    let created: @Sendable (OpenCodeSession) -> Void
    /// Claims the blocking foreground work key to background ahead of a steer, once.
    var takeBackgroundKey: @Sendable () -> String? = { nil }
    var networkOperation = NetworkRetry.ManualOperation()
  }

  /// Delivers one message and reports how it ended: `.sent`, `.failed` (a
  /// stopped send included), or `.withdrawn` when it was deleted.
  typealias Job = @Sendable (Handle) async -> SessionFeature.DeliveryOutcome

  private enum Phase: Equatable { case waiting, posting, retrying, held }

  private struct Item {
    var pending: SessionFeature.PendingPrompt
    var job: Job
    var phase: Phase
    var cancelled = false
    var stopped = false
    var postedDelivery: OpenCodeDelivery?
    var backgroundKey: String?
    var sleeper: Task<Bool, Never>?
    /// A retry replaces the item; a job still running for the one it
    /// replaced stops at its next step and its outcome is ignored.
    var generation: Int
    var networkOperation = NetworkRetry.ManualOperation()
  }

  private struct Admitted {
    var pending: SessionFeature.PendingPrompt
    var sessionID: String
    var at: Date
  }

  private struct LaneState {
    var serverKey: String
    var items: [Item] = []
    var admitted: [Admitted] = []
    var isDraft = false
    var draftID: String?
    var directory: String?
    var newSessionID: String
    var createdSession: OpenCodeSession?
    var createdSessionID: String?
    /// The created session has been reported to a screen.
    var announced = false
    var isWorking = false

    mutating func appendAdmitted(_ pending: SessionFeature.PendingPrompt, sessionID: String, at date: Date) {
      admitted.append(Admitted(pending: pending, sessionID: sessionID, at: date))
      admitted = Array(admitted.suffix(8))
    }
  }

  private struct Storage {
    var lanes: [String: LaneState] = [:]
    /// A session created by a draft's lane keeps using that lane.
    var aliases: [String: String] = [:]
    var observers: [String: [UUID: AsyncStream<Status>.Continuation]] = [:]
    var generation = 0
    /// Messages the server announced as delivered, newest last, so a send
    /// recorded after its delivery event already reads as delivered.
    var delivered: [String] = []
    var persistence: ComposerPersistence?
  }

  private struct PersistedSnapshot {
    var persistence: ComposerPersistence
    var serverID: String
    var sessionID: String?
    var draftID: String?
    var directory: String?
    var newSessionID: String
    var createdSession: OpenCodeSession?
    var pending: SessionFeature.PendingPrompt
    var isHeld: Bool
    var backgroundKey: String?

    func record() {
      persistence.recordOutbox(
        serverID, sessionID, draftID, directory, newSessionID,
        createdSession, pending, isHeld, backgroundKey
      )
    }
  }

  private static func persistedSnapshot(
    for state: LaneState?,
    in storage: Storage,
    sessionID: String?,
    draftID: String? = nil,
    directory: String? = nil,
    pending: SessionFeature.PendingPrompt,
    isHeld: Bool,
    backgroundKey: String?
  ) -> PersistedSnapshot? {
    guard let persistence = storage.persistence, let state else { return nil }
    let resolvedSessionID = sessionID ?? state.createdSessionID
    return PersistedSnapshot(
      persistence: persistence,
      serverID: state.serverKey,
      sessionID: resolvedSessionID,
      draftID: resolvedSessionID == nil && !state.announced ? (draftID ?? state.draftID) : nil,
      directory: directory ?? state.directory,
      newSessionID: state.newSessionID,
      createdSession: state.createdSession,
      pending: pending,
      isHeld: isHeld,
      backgroundKey: backgroundKey
    )
  }

  private let storage = Mutex(Storage())
  /// Keeps the app running briefly when it leaves the foreground with sends
  /// still on their way; returns the call that ends it.
  private let backgroundWork: @Sendable () async -> @Sendable () -> Void
  private let now: @Sendable () -> Date

  /// How long a delivered send is remembered for a screen opened just after.
  static let admittedMemory: TimeInterval = 120

  init(
    backgroundWork: @escaping @Sendable () async -> @Sendable () -> Void = { {} },
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.backgroundWork = backgroundWork
    self.now = now
  }

  /// Attachment bytes held for sends on their way or shown as just delivered.
  var retainedAttachmentBytes: Int {
    storage.withLock { storage in
      storage.lanes.values.reduce(0) { total, lane in
        total + (lane.items.map(\.pending) + lane.admitted.map(\.pending))
          .reduce(0) { $0 + $1.attachments.reduce(0) { $0 + $1.data.count } }
      }
    }
  }

  func bind(_ persistence: ComposerPersistence) {
    storage.withLock { $0.persistence = persistence }
  }

  func contains(_ messageID: String) -> Bool {
    storage.withLock { Self.locate(messageID, in: $0) != nil }
  }

  func directory(for messageID: String) -> String? {
    storage.withLock { storage in
      guard let (key, _) = Self.locate(messageID, in: storage) else { return nil }
      return storage.lanes[key]?.directory
    }
  }

  func seedPersisted(_ entry: RestoredOutboxEntry, job: @escaping Job) {
    storage.withLock { storage in
      let id = entry.pending.messageID
      guard Self.locate(id, in: storage) == nil else { return }
      storage.generation += 1
      let resolvedSessionID = entry.sessionID ?? entry.createdSession?.id
      let lane: Lane = if let resolvedSessionID {
        .session(resolvedSessionID)
      } else if let draftID = entry.draftID {
        .draft(draftID)
      } else {
        .draft(id)
      }
      let key = Self.resolve(lane, serverKey: entry.serverID, in: storage)
      var state = storage.lanes[key] ?? LaneState(
        serverKey: entry.serverID,
        newSessionID: entry.newSessionID
      )
      if case let .draft(draftID) = lane, resolvedSessionID == nil {
        state.isDraft = true
        state.draftID = draftID
      } else if let draftID = entry.draftID {
        storage.aliases[Self.key(.draft(draftID), serverKey: entry.serverID)] = key
      }
      if let directory = entry.directory {
        state.directory = directory
      }
      if let created = entry.createdSession {
        state.createdSession = created
        state.createdSessionID = created.id
        state.draftID = nil
        storage.aliases[Self.key(.session(created.id), serverKey: entry.serverID)] = key
      }
      if let resolvedSessionID {
        if state.createdSessionID == nil { state.createdSessionID = resolvedSessionID }
        state.draftID = nil
        storage.aliases[Self.key(.session(resolvedSessionID), serverKey: entry.serverID)] = key
      }
      state.items.append(Item(
        pending: entry.pending,
        job: job,
        phase: entry.isHeld ? .held : .waiting,
        backgroundKey: entry.backgroundKey,
        generation: storage.generation
      ))
      storage.lanes[key] = state
    }
  }

  func startIfNeeded(_ lane: Lane, serverKey: String) {
    let start = storage.withLock { storage -> String? in
      let key = Self.resolve(lane, serverKey: serverKey, in: storage)
      return Self.claimWorker(key, in: &storage)
    }
    if let start { Task { await self.run(start) } }
  }

  /// Adds a send to the end of its lane, or, for a held send being retried,
  /// puts it back in its own place. Call it in the order the sends were
  /// made. The stream reports the send until it settles.
  func enqueue(
    _ pending: SessionFeature.PendingPrompt,
    lane: Lane,
    serverKey: String,
    backgroundKey: String? = nil,
    newSessionID: String? = nil,
    directory: String? = nil,
    job: @escaping Job
  ) -> AsyncStream<Status> {
    let (stream, continuation) = AsyncStream<Status>.makeStream()
    let (start, persisted) = storage.withLock { storage -> (String?, PersistedSnapshot?) in
      let id = pending.messageID
      observe(id, with: continuation, in: &storage)
      storage.generation += 1
      let explicitSessionID: String? = if case let .session(sessionID) = lane { sessionID } else { nil }
      let explicitDraftID: String? = if case let .draft(draftID) = lane { draftID } else { nil }
      let key: String
      if let (locatedKey, index) = Self.locate(id, in: storage) {
        key = locatedKey
        if storage.lanes[key]?.items[index].phase == .held {
          let operation = storage.lanes[key]!.items[index].networkOperation
          operation.retried()
          storage.lanes[key]?.items[index] = Item(
            pending: pending, job: job, phase: .waiting,
            backgroundKey: backgroundKey, generation: storage.generation, networkOperation: operation
          )
        }
      } else {
        key = Self.resolve(lane, serverKey: serverKey, in: storage)
        if storage.lanes[key] == nil {
          // A draft lane creates its session under this ID; one the share
          // sheet may already have made (`newSessionID`) is found, not made twice.
          var state = LaneState(
            serverKey: serverKey,
            draftID: explicitSessionID == nil ? explicitDraftID : nil,
            directory: directory,
            newSessionID: newSessionID ?? ServerID.newSessionID(at: now(), entropy: id),
            createdSessionID: explicitSessionID
          )
          if case .draft = lane { state.isDraft = true }
          storage.lanes[key] = state
        }
        storage.lanes[key]?.items.append(Item(
          pending: pending, job: job, phase: .waiting,
          backgroundKey: backgroundKey, generation: storage.generation
        ))
      }
      if let explicitSessionID {
        storage.lanes[key]?.createdSessionID = explicitSessionID
        storage.lanes[key]?.draftID = nil
      } else if storage.lanes[key]?.createdSessionID != nil || storage.lanes[key]?.announced == true {
        storage.lanes[key]?.draftID = nil
      } else if let explicitDraftID, storage.lanes[key]?.draftID == nil {
        storage.lanes[key]?.draftID = explicitDraftID
      }
      if let directory, storage.lanes[key]?.directory == nil {
        storage.lanes[key]?.directory = directory
      }
      let snapshot = Self.persistedSnapshot(
        for: storage.lanes[key],
        in: storage,
        sessionID: explicitSessionID,
        draftID: explicitDraftID,
        directory: directory,
        pending: pending,
        isHeld: false,
        backgroundKey: backgroundKey
      )
      return (Self.claimWorker(key, in: &storage), snapshot)
    }
    persisted?.record()
    if let start { Task { await self.run(start) } }
    return stream
  }

  /// Reports a send already on its way, for a screen opened after it was
  /// made. Nil once it has settled or been deleted.
  func statuses(_ messageID: String) -> AsyncStream<Status>? {
    let (stream, continuation) = AsyncStream<Status>.makeStream()
    let found = storage.withLock { storage -> Bool in
      guard let (key, index) = Self.locate(messageID, in: storage),
            let item = storage.lanes[key]?.items[index], item.phase != .held, !item.cancelled else { return false }
      observe(messageID, with: continuation, in: &storage)
      return true
    }
    return found ? stream : nil
  }

  /// Waiting to try a send again. Nothing on screen shows it (a retry reads
  /// as sent); tests wait on it.
  func isRetrying(_ messageID: String) -> Bool {
    storage.withLock { storage in
      Self.locate(messageID, in: storage).flatMap { storage.lanes[$0.0]?.items[$0.1].phase } == .retrying
    }
  }

  struct Entry: Equatable, Sendable {
    var pending: SessionFeature.PendingPrompt
    /// Waits behind a send that failed or was stopped.
    var isBlocked: Bool
  }

  struct Contents: Equatable, Sendable {
    /// Still on their way, in order, without any held (`UndeliveredPrompts`
    /// keeps those as failed sends) or deleted.
    var unsent: [Entry] = []
    /// Admitted in the last couple of minutes, oldest first: a screen that
    /// opens before the transcript has them still shows them.
    var admitted: [SessionFeature.PendingPrompt] = []
  }

  func contents(serverKey: String, sessionID: String) -> Contents {
    contents(serverKey: serverKey, lane: .session(sessionID))
  }

  func contents(serverKey: String, lane: Lane) -> Contents {
    storage.withLock { storage in
      Self.expireAdmitted(in: &storage, now: now())
      let key = Self.resolve(lane, serverKey: serverKey, in: storage)
      guard let laneState = storage.lanes[key] else { return Contents() }
      var contents = Contents()
      var blocked = false
      for item in laneState.items {
        if item.phase == .held { blocked = true; continue }
        guard !item.cancelled else { continue }
        contents.unsent.append(Entry(pending: item.pending, isBlocked: blocked))
      }
      if case let .session(sessionID) = lane {
        contents.admitted = laneState.admitted.filter { $0.sessionID == sessionID }.map(\.pending)
      }
      return contents
    }
  }

  /// A send this phone made outside the outbox (the voice agent's), once the
  /// server admitted it, so a screen that opens on its session shows it like
  /// any admitted send. It reads as pending (`wasRunning`) until the server
  /// announces its delivery.
  func recordAdmitted(_ pending: SessionFeature.PendingPrompt, sessionID: String, serverKey: String) {
    storage.withLock { storage in
      let key = Self.resolve(.session(sessionID), serverKey: serverKey, in: storage)
      var lane = storage.lanes[key]
        ?? LaneState(serverKey: serverKey, newSessionID: ServerID.newSessionID(at: now(), entropy: pending.messageID))
      var pending = pending
      pending.ownsRun = false
      pending.wasRunning = !storage.delivered.contains(pending.messageID)
      lane.admitted.removeAll { $0.pending.messageID == pending.messageID }
      lane.appendAdmitted(pending, sessionID: sessionID, at: now())
      storage.lanes[key] = lane
      Self.expireAdmitted(in: &storage, now: now())
    }
  }

  /// The server delivered a message into its session's history: an admitted
  /// send no longer waits there, so a screen opening now shows it as sent.
  func markDelivered(_ messageID: String) {
    storage.withLock { storage in
      storage.delivered.removeAll { $0 == messageID }
      storage.delivered.append(messageID)
      if storage.delivered.count > 64 { storage.delivered.removeFirst(storage.delivered.count - 64) }
      for key in Array(storage.lanes.keys) {
        guard let index = storage.lanes[key]?.admitted.firstIndex(where: { $0.pending.messageID == messageID }) else { continue }
        storage.lanes[key]?.admitted[index].pending.wasRunning = false
      }
    }
  }

  /// The server dropped an admitted message from its inbox before
  /// delivering it: a screen opening on its session no longer shows it.
  func forgetAdmitted(_ messageID: String) {
    storage.withLock { storage in
      for key in Array(storage.lanes.keys) {
        storage.lanes[key]?.admitted.removeAll { $0.pending.messageID == messageID }
      }
    }
  }

  /// A send failed or was stopped in this lane, so later sends wait.
  func isHeld(_ lane: Lane, serverKey: String) -> Bool {
    storage.withLock { storage in
      let key = Self.resolve(lane, serverKey: serverKey, in: storage)
      return storage.lanes[key]?.items.contains { $0.phase == .held } == true
    }
  }

  /// Deletes a send: true if the outbox has it. Waiting or held, it goes
  /// now; being retried, its wait ends and it goes; being posted, the server
  /// is told to drop it once it's admitted. Sends behind it go on.
  @discardableResult
  func withdraw(_ messageID: String) -> Bool {
    let (found, observers, start, unused, persistence) = storage.withLock { storage -> (Bool, [AsyncStream<Status>.Continuation], String?, String?, ComposerPersistence?) in
      guard let (key, index) = Self.locate(messageID, in: storage),
            var item = storage.lanes[key]?.items[index] else { return (false, [], nil, nil, nil) }
      switch item.phase {
      case .waiting, .held:
        storage.lanes[key]?.items.remove(at: index)
        let observers = storage.observers.removeValue(forKey: messageID).map { Array($0.values) } ?? []
        let start = Self.claimWorker(key, in: &storage)
        if start == nil { Self.prune(key, in: &storage) }
        return (true, observers, start, item.backgroundKey, storage.persistence)
      case .retrying, .posting:
        item.cancelled = true
        item.sleeper?.cancel()
        storage.lanes[key]?.items[index] = item
        return (true, [], nil, nil, storage.persistence)
      }
    }
    if found {
      persistence?.settlePrompts([messageID])
    }
    for observer in observers {
      if let unused { observer.yield(.backgroundUnused(key: unused)) }
      observer.yield(.withdrawn)
      observer.finish()
    }
    if let start { Task { await self.run(start) } }
    return found
  }

  /// Changes how a send is delivered: true if the outbox has it. Not yet
  /// posted, it goes that way; being posted, the server hears once it's
  /// admitted.
  func setDelivery(_ messageID: String, to delivery: OpenCodeDelivery, backgroundKey: String? = nil) -> Bool {
    let (updated, effectiveBackgroundKey, persistence) = storage.withLock { storage -> (Bool, String?, ComposerPersistence?) in
      guard let (key, index) = Self.locate(messageID, in: storage),
            storage.lanes[key]?.items[index].cancelled == false else { return (false, nil, nil) }
      storage.lanes[key]?.items[index].pending.delivery = delivery
      let claimed = storage.lanes[key]?.items[index].backgroundKey
      let nextBackgroundKey = delivery == .steer ? claimed ?? backgroundKey : nil
      storage.lanes[key]?.items[index].backgroundKey = nextBackgroundKey
      return (true, nextBackgroundKey, storage.persistence)
    }
    if updated {
      persistence?.updateOutboxDelivery(messageID, delivery, effectiveBackgroundKey)
    }
    return updated
  }

  /// Stop: nothing in the lane is posted until the reader retries it. Sends
  /// waiting or being retried are held at once and returned, as they now
  /// stand, for the screen to show as failed sends (so Retry works at once).
  /// One already being posted finishes this attempt: admitted, it's
  /// delivered; failed, it's held as a failed send without another try.
  func stop(_ lane: Lane, serverKey: String) -> [SessionFeature.PendingPrompt] {
    let (stopped, observers) = storage.withLock { storage -> ([SessionFeature.PendingPrompt], [(AsyncStream<Status>.Continuation, String?)]) in
      let key = Self.resolve(lane, serverKey: serverKey, in: storage)
      guard var state = storage.lanes[key] else { return ([], []) }
      var stopped: [SessionFeature.PendingPrompt] = []
      var observers: [(AsyncStream<Status>.Continuation, String?)] = []
      for index in state.items.indices where !state.items[index].cancelled {
        state.items[index].stopped = true
        switch state.items[index].phase {
        case .waiting, .retrying:
          // A job waiting to retry wakes, sees it held, and stops.
          state.items[index].sleeper?.cancel()
          state.items[index].sleeper = nil
          state.items[index].phase = .held
          stopped.append(state.items[index].pending)
          let id = state.items[index].pending.messageID
          let unused = state.items[index].backgroundKey
          state.items[index].backgroundKey = nil
          observers += (storage.observers.removeValue(forKey: id).map { Array($0.values) } ?? []).map { ($0, unused) }
        case .posting, .held:
          break
        }
      }
      storage.lanes[key] = state
      return (stopped, observers)
    }
    for (observer, unused) in observers {
      if let unused { observer.yield(.backgroundUnused(key: unused)) }
      observer.yield(.stopped)
      observer.finish()
    }
    return stopped
  }

  enum DraftStop: Sendable {
    /// Its session exists (it may not have reached the screen yet): Stop is
    /// that session's Stop.
    case created(OpenCodeSession)
    /// Nothing was created: every send not yet admitted is deleted, and
    /// returned for the composer. The lane is abandoned.
    case cancelled([SessionFeature.PendingPrompt])
  }

  /// A draft's Stop, decided at once against the session's creation.
  func stopDraft(_ lane: Lane, serverKey: String) -> DraftStop {
    let decision = storage.withLock { storage -> DraftStop in
      let key = Self.resolve(lane, serverKey: serverKey, in: storage)
      guard let state = storage.lanes[key] else { return .cancelled([]) }
      if let session = state.createdSession {
        storage.lanes[key]?.announced = true
        storage.lanes[key]?.draftID = nil
        return .created(session)
      }
      return .cancelled(state.items.filter { $0.phase != .held && !$0.cancelled }.map(\.pending))
    }
    if case let .cancelled(pendings) = decision {
      for pending in pendings { withdraw(pending.messageID) }
    }
    return decision
  }

  /// Failed sends the server turns out to have after all no longer hold
  /// their lanes.
  func settle(_ messageIDs: Set<String>) {
    guard !messageIDs.isEmpty else { return }
    let (held, persistence) = storage.withLock { storage in
      Self.expireAdmitted(in: &storage, now: now())
      let held = storage.lanes.values.flatMap { lane in
        lane.items.filter { $0.phase == .held && messageIDs.contains($0.pending.messageID) }.map(\.pending.messageID)
      }
      return (held, storage.persistence)
    }
    persistence?.settlePrompts(messageIDs)
    for id in held { withdraw(id) }
  }

  // MARK: Lanes

  private func run(_ key: String) async {
    let endBackgroundWork = await backgroundWork()
    defer { endBackgroundWork() }
    while let step = next(in: key) {
      let (item, lane) = step
      let id = item.pending.messageID
      let generation = item.generation
      let handle = Handle(
        createdSessionID: lane.createdSessionID,
        newSessionID: lane.newSessionID,
        current: { [weak self] in self?.pending(id) ?? item.pending },
        begin: { [weak self] in self?.begin(id, generation: generation) ?? .cancelled },
        wait: { [weak self] sleep in await self?.wait(id, generation: generation, sleeping: sleep) ?? false },
        intent: { [weak self] in self?.intent(id) ?? Intent() },
        report: { [weak self] status in self?.report(status, to: id) },
        created: { [weak self] session in self?.created(session, in: key) },
        takeBackgroundKey: { [weak self] in self?.takeBackgroundKey(id, generation: generation) },
        networkOperation: item.networkOperation
      )
      let outcome = await item.job(handle)
      finish(id, generation: generation, in: key, with: outcome)
    }
  }

  private func finish(_ id: String, generation: Int, in key: String, with outcome: SessionFeature.DeliveryOutcome) {
    let (observers, status, unused, settledPersistence, heldSnapshot) = storage.withLock { storage -> ([AsyncStream<Status>.Continuation], Status?, String?, ComposerPersistence?, PersistedSnapshot?) in
      guard var lane = storage.lanes[key], let index = lane.items.firstIndex(where: { $0.pending.messageID == id }),
            lane.items[index].generation == generation else {
        return ([], nil, nil, nil, nil)
      }
      let item = lane.items[index]
      // A claim the job never took: a held send claims afresh on Retry.
      lane.items[index].backgroundKey = nil
      let created: OpenCodeSession? = switch outcome {
      case let .sent(_, created, _, _), let .failed(_, created, _), let .withdrawn(_, created): created
      }
      if lane.isDraft, let created, lane.createdSession == nil {
        lane.createdSession = created
        lane.createdSessionID = created.id
        storage.aliases[Self.key(.session(created.id), serverKey: lane.serverKey)] = key
      }
      // The first screen to hear of a draft's session is told it was created, once.
      var announce: OpenCodeSession?
      if lane.isDraft, !lane.announced, let session = lane.createdSession {
        lane.announced = true
        announce = session
      }
      if lane.createdSessionID != nil || lane.announced {
        lane.draftID = nil
      }
      var status: Status?
      var settledPersistence: ComposerPersistence?
      var heldSnapshot: PersistedSnapshot?
      switch outcome {
      case let .sent(sessionID, _, appliedModel, appliedAgent):
        lane.items.remove(at: index)
        var pending = item.pending
        // Its delivery can arrive over the event stream before the post's answer.
        if storage.delivered.contains(pending.messageID) { pending.wasRunning = false }
        lane.appendAdmitted(pending, sessionID: sessionID, at: now())
        status = .settled(.sent(sessionID: sessionID, created: announce, appliedModel: appliedModel, appliedAgent: appliedAgent), item.pending)
        settledPersistence = storage.persistence
      case let .failed(sessionID, _, error):
        if item.cancelled {
          lane.items.remove(at: index)
          status = .withdrawn
          settledPersistence = storage.persistence
        } else {
          lane.items[index].phase = .held
          lane.items[index].sleeper = nil
          status = .settled(.failed(sessionID: sessionID, created: announce, error), item.pending)
          heldSnapshot = Self.persistedSnapshot(
            for: lane,
            in: storage,
            sessionID: sessionID,
            pending: item.pending,
            isHeld: true,
            backgroundKey: nil
          )
        }
      case .withdrawn:
        lane.items.remove(at: index)
        status = .withdrawn
        settledPersistence = storage.persistence
      }
      storage.lanes[key] = lane
      Self.expireAdmitted(in: &storage, now: now())
      return (storage.observers.removeValue(forKey: id).map { Array($0.values) } ?? [], status, item.backgroundKey, settledPersistence, heldSnapshot)
    }
    settledPersistence?.settlePrompts([id])
    heldSnapshot?.record()
    guard let status else { return }
    for observer in observers {
      if let unused { observer.yield(.backgroundUnused(key: unused)) }
      observer.yield(status)
      observer.finish()
    }
  }

  /// A draft's session exists as soon as it's created, before its first send
  /// is admitted.
  private func created(_ session: OpenCodeSession, in key: String) {
    let createdInfo = storage.withLock { storage -> (ComposerPersistence, String, String?)? in
      guard var lane = storage.lanes[key], lane.isDraft, lane.createdSession == nil else { return nil }
      let draftID = lane.draftID
      lane.createdSession = session
      lane.createdSessionID = session.id
      lane.draftID = nil
      storage.aliases[Self.key(.session(session.id), serverKey: lane.serverKey)] = key
      storage.lanes[key] = lane
      guard let persistence = storage.persistence else { return nil }
      return (persistence, lane.serverKey, draftID)
    }
    if let (persistence, serverKey, draftID) = createdInfo {
      persistence.noteDraftSessionCreated(serverKey, draftID, session)
    }
  }

  /// The lane's first send, if it's waiting; otherwise the worker stops.
  private func next(in key: String) -> (Item, LaneState)? {
    storage.withLock { storage in
      guard let lane = storage.lanes[key], let head = lane.items.first, head.phase == .waiting else {
        storage.lanes[key]?.isWorking = false
        Self.prune(key, in: &storage)
        return nil
      }
      storage.lanes[key]?.items[0].phase = .posting
      return (head, lane)
    }
  }

  private func pending(_ messageID: String) -> SessionFeature.PendingPrompt? {
    storage.withLock { storage in
      Self.locate(messageID, in: storage).flatMap { storage.lanes[$0.0]?.items[$0.1].pending }
    }
  }

  private func begin(_ messageID: String, generation: Int) -> Attempt {
    storage.withLock { storage in
      guard let (key, index) = Self.locate(messageID, in: storage),
            var item = storage.lanes[key]?.items[index] else { return .cancelled }
      guard item.generation == generation else { return .superseded }
      if item.cancelled { return .cancelled }
      if item.stopped || item.phase == .held { return .stopped }
      item.phase = .posting
      item.postedDelivery = item.pending.delivery
      item.sleeper = nil
      storage.lanes[key]?.items[index] = item
      return .post(item.pending)
    }
  }

  private func intent(_ messageID: String) -> Intent {
    storage.withLock { storage in
      guard let (key, index) = Self.locate(messageID, in: storage),
            let item = storage.lanes[key]?.items[index] else { return Intent(cancelled: true) }
      let changed = item.postedDelivery.flatMap { $0 == item.pending.delivery ? nil : item.pending.delivery }
      return Intent(cancelled: item.cancelled, stopped: item.stopped, changedDelivery: changed, postedDelivery: item.postedDelivery)
    }
  }

  private func takeBackgroundKey(_ messageID: String, generation: Int) -> String? {
    storage.withLock { storage in
      guard let (key, index) = Self.locate(messageID, in: storage),
            var item = storage.lanes[key]?.items[index],
            item.generation == generation, !item.cancelled, !item.stopped,
            item.pending.delivery == .steer,
            let backgroundKey = item.backgroundKey else { return nil }
      item.backgroundKey = nil
      storage.lanes[key]?.items[index] = item
      return backgroundKey
    }
  }

  /// Marks the send as being retried and waits, unless Delete or Stop came
  /// first or come meanwhile.
  private func wait(_ messageID: String, generation: Int, sleeping sleep: @escaping @Sendable () async -> Bool) async -> Bool {
    let sleeper = storage.withLock { storage -> Task<Bool, Never>? in
      guard let (key, index) = Self.locate(messageID, in: storage),
            var item = storage.lanes[key]?.items[index], item.generation == generation,
            !item.cancelled, !item.stopped, item.phase != .held else { return nil }
      item.phase = .retrying
      let sleeper = Task { await sleep() }
      item.sleeper = sleeper
      storage.lanes[key]?.items[index] = item
      return sleeper
    }
    guard let sleeper else { return false }
    return await sleeper.value && !sleeper.isCancelled
  }

  private func report(_ status: Status, to messageID: String) {
    let observers = storage.withLock { storage -> [AsyncStream<Status>.Continuation] in
      // A failed PATCH: the send is kept (and remembered once admitted) as
      // the server has it, with the delivery it was posted with.
      if case let .updateFailed(_, restoring?, _) = status, let (key, index) = Self.locate(messageID, in: storage) {
        storage.lanes[key]?.items[index].pending.delivery = restoring
      }
      return storage.observers[messageID].map { Array($0.values) } ?? []
    }
    for observer in observers { observer.yield(status) }
  }

  private func observe(_ messageID: String, with continuation: AsyncStream<Status>.Continuation, in storage: inout Storage) {
    let token = UUID()
    storage.observers[messageID, default: [:]][token] = continuation
    // Called outside the lock: finishing happens after it's released.
    continuation.onTermination = { [weak self] _ in
      self?.storage.withLock { storage in
        storage.observers[messageID]?[token] = nil
        if storage.observers[messageID]?.isEmpty == true { storage.observers[messageID] = nil }
      }
    }
  }

  /// Marks the lane as worked on if its first send is ready and no worker
  /// runs; the caller then starts one.
  private static func claimWorker(_ key: String, in storage: inout Storage) -> String? {
    guard let lane = storage.lanes[key], !lane.isWorking, lane.items.first?.phase == .waiting else { return nil }
    storage.lanes[key]?.isWorking = true
    return key
  }

  /// An empty session lane goes once it has nothing recent to remember. A
  /// draft's lane stays, so a send the screen makes before it hears of its
  /// session still goes there rather than creating another.
  private static func prune(_ key: String, in storage: inout Storage) {
    guard let lane = storage.lanes[key], lane.items.isEmpty, !lane.isWorking, !lane.isDraft, lane.admitted.isEmpty else { return }
    storage.lanes[key] = nil
  }

  /// A delivered send is shown for `admittedMemory`, then let go with its
  /// attachment bytes.
  private static func expireAdmitted(in storage: inout Storage, now: Date) {
    let cutoff = now.addingTimeInterval(-admittedMemory)
    for (key, lane) in storage.lanes where lane.admitted.contains(where: { $0.at <= cutoff }) {
      storage.lanes[key]?.admitted.removeAll { $0.at <= cutoff }
    }
  }

  private static func locate(_ messageID: String, in storage: Storage) -> (String, Int)? {
    for (key, lane) in storage.lanes {
      if let index = lane.items.firstIndex(where: { $0.pending.messageID == messageID }) { return (key, index) }
    }
    return nil
  }

  private static func resolve(_ lane: Lane, serverKey: String, in storage: Storage) -> String {
    let key = key(lane, serverKey: serverKey)
    return storage.aliases[key] ?? key
  }

  private static func key(_ lane: Lane, serverKey: String) -> String {
    switch lane {
    case let .session(id): "\(serverKey)|session|\(id)"
    case let .draft(id): "\(serverKey)|draft|\(id)"
    }
  }
}

nonisolated extension PromptOutbox: DependencyKey {
  static let liveValue = PromptOutbox(backgroundWork: {
    let task = await MainActor.run { BackgroundSendTask() }
    return { Task { @MainActor in task.end() } }
  })
  static var testValue: PromptOutbox { PromptOutbox() }
}

nonisolated extension DependencyValues {
  var promptOutbox: PromptOutbox {
    get { self[PromptOutbox.self] }
    set { self[PromptOutbox.self] = newValue }
  }
}

/// Asks for time to finish sending when the app leaves the foreground.
@MainActor
private final class BackgroundSendTask {
  private var id = UIBackgroundTaskIdentifier.invalid

  init() {
    id = UIApplication.shared.beginBackgroundTask(withName: "Send messages") { [weak self] in
      MainActor.assumeIsolated { self?.end() }
    }
  }

  func end() {
    guard id != .invalid else { return }
    UIApplication.shared.endBackgroundTask(id)
    id = .invalid
  }
}
