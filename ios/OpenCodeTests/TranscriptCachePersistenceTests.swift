import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct TranscriptCachePersistenceTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")

  @Test func coldLaunchRestoresRowsAndBaselinesBeforeTheFirstRefreshCanPersist() async throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let sessions = [makeSession("open", updatedAt: now.timeIntervalSince1970),
                    makeSession("other", updatedAt: now.timeIntervalSince1970)]
    let items: [OpenCodeTranscriptItem] = [.userText(id: "cached", text: "Saved")]
    let snapshot = CachedTranscriptSnapshots(entries: [
      .init(serverID: server.persistenceID, sessionID: "open", updatedAt: now, items: items),
      .init(serverID: server.persistenceID, sessionID: "other", updatedAt: now, items: items),
      .init(serverID: "another-server", sessionID: "remote", updatedAt: now, items: items),
    ])
    let storage = ProtectedFileStorage.inMemory()
    storage.set(try #require(snapshot.encodedForPersistence()))
    let persistence = TranscriptCachePersistence.make(storage: storage)
    let loads = LockIsolated(0)
    try await withDependencies {
      $0.transcriptCachePersistence = persistence
      $0.transcriptCachePersistence.load = {
        loads.withValue { $0 += 1 }
        return persistence.load()
      }
      $0.homeSnapshotDate = .constant(now)
    } operation: {
      @Shared(.lastViewedSessionIDs) var remembered
      let previous = remembered
      defer { $remembered.withLock { $0 = previous } }
      $remembered.withLock { $0[server.persistenceID] = "open" }
      let state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: []))
      #expect(loads.value == 1, "Full disk restoration must precede any refresh effect")
      #expect(state.sessionDetail?.items == items, "The first render receives cached rows, never an empty state")
      #expect(state.sessionDetail?.isLoading == false)
      #expect(state.sessionDetail?.newMessagesBaseline == ["cached"])
      let store = TestStore(initialState: state) { HomeFeature() }
      let fresh: [OpenCodeTranscriptItem] = [.userText(id: "fresh", text: "Refreshed")]
      await store.send(.sessionDetail(.presented(.acceptedTranscriptUpdated(sessionID: "open", items: fresh)))) {
        $0.publishTranscript(sessionID: "open", items: fresh)
        $0.persistTranscriptCache(including: "open")
        $0.setSeenWatermark(SessionSeenWatermark(itemID: "cached", viewedMilliseconds: nil), for: "open")
      }
      await store.finish()
      await persistence.flush()
      let saved = try #require(persistence.load())
      #expect(saved.entries.count == 3)
      #expect(saved.entries.first { $0.sessionID == "open" }?.items == fresh)
      #expect(saved.entries.first { $0.sessionID == "other" }?.items == items)
      #expect(saved.entries.first { $0.serverID == "another-server" }?.items == items)
    }
  }

  /// While the phone was locked every write failed (NSCocoaErrorDomain 513)
  /// and dropped its snapshot, re-encoding the whole ~4 MB cache each time.
  @Test func aWriteRefusedWhileLockedKeepsTheSnapshotAndWritesOnceUnlocked() async throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func snapshot(_ text: String) -> CachedTranscriptSnapshots {
      CachedTranscriptSnapshots(entries: [
        .init(serverID: server.persistenceID, sessionID: "open", updatedAt: now, items: [.userText(id: "m", text: text)]),
      ])
    }
    let memory = ProtectedFileStorage.Memory()
    memory.refusesWrites = true
    let center = NotificationCenter()
    let persistence = TranscriptCachePersistence.make(storage: .inMemory(memory), notifications: center)
    persistence.schedule(snapshot("first"))
    await persistence.flush()
    #expect(memory.writeAttempts == 1)
    persistence.schedule(snapshot("second"))
    persistence.schedule(snapshot("third"))
    await persistence.flush()
    #expect(memory.writeAttempts == 1, "Nothing encodes or writes again while locked")

    memory.refusesWrites = false
    center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
    await persistence.flush()
    #expect(memory.writeAttempts == 2)
    #expect(persistence.load()?.entries.first?.items == [.userText(id: "m", text: "third")])
  }

  /// The phone unlocking between a refused write and the writer blocking
  /// used to lose that notification, leaving writes blocked until the next.
  @Test func anUnlockWhileAWriteIsRefusedStillWritesIt() async throws {
    let snapshot = CachedTranscriptSnapshots(entries: [
      .init(serverID: server.persistenceID, sessionID: "open", updatedAt: Date(timeIntervalSince1970: 1_800_000_000), items: [.userText(id: "m", text: "first")]),
    ])
    let memory = ProtectedFileStorage.Memory()
    let center = NotificationCenter()
    memory.refusesWrites = true
    memory.onRefusal = {
      memory.refusesWrites = false
      center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
    }
    let persistence = TranscriptCachePersistence.make(storage: .inMemory(memory), notifications: center)
    persistence.schedule(snapshot)
    await persistence.flush()
    #expect(memory.writeAttempts == 1)
    await persistence.flush()
    #expect(memory.writeAttempts == 2, "No further unlock is needed")
    #expect(persistence.load()?.entries.first?.items == [.userText(id: "m", text: "first")])
  }

  /// `OpenCodeApp.init` prefetches the file; the store's first read takes it.
  @Test func aPrefetchedReadMatchesADirectOneAndIsTakenOnce() throws {
    func snapshot(_ text: String) -> CachedTranscriptSnapshots {
      CachedTranscriptSnapshots(entries: [
        .init(serverID: server.persistenceID, sessionID: "open", updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
              items: [.userText(id: "m", text: text)]),
      ])
    }
    let memory = ProtectedFileStorage.Memory()
    memory.value = try #require(snapshot("first").encodedForPersistence())
    let persistence = TranscriptCachePersistence.make(storage: .inMemory(memory))
    persistence.prefetch()
    #expect(persistence.load() == snapshot("first"))
    memory.value = try #require(snapshot("second").encodedForPersistence())
    #expect(persistence.load() == snapshot("second"), "Later loads read the file again")
    persistence.prefetch()
    #expect(persistence.load() == snapshot("second"), "Only the first load is prefetched")
  }

  /// A write or removal after the prefetch began wins over what it read, and a
  /// prefetch that found nothing (missing or still protected) is read again.
  @Test func aPrefetchNeverHandsBackAnOlderOrEmptierCache() async throws {
    func snapshot(_ text: String) -> CachedTranscriptSnapshots {
      CachedTranscriptSnapshots(entries: [
        .init(serverID: server.persistenceID, sessionID: "open", updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
              items: [.userText(id: "m", text: text)]),
      ])
    }
    let written = ProtectedFileStorage.Memory()
    written.value = try #require(snapshot("old").encodedForPersistence())
    let rewritten = TranscriptCachePersistence.make(storage: .inMemory(written))
    rewritten.prefetch()
    rewritten.schedule(snapshot("new"))
    await rewritten.flush()
    #expect(rewritten.load() == snapshot("new"))

    let removed = ProtectedFileStorage.Memory()
    removed.value = try #require(snapshot("old").encodedForPersistence())
    let cleared = TranscriptCachePersistence.make(storage: .inMemory(removed))
    cleared.prefetch()
    cleared.remove()
    #expect(cleared.load() == nil)

    let late = ProtectedFileStorage.Memory()
    let unlocked = TranscriptCachePersistence.make(storage: .inMemory(late))
    unlocked.prefetch()
    late.value = try #require(snapshot("readable").encodedForPersistence())
    #expect(unlocked.load() == snapshot("readable"))
  }

  private func makeSession(
    _ id: String,
    updatedAt: TimeInterval,
    idle: Int64? = nil,
    viewed: Int64? = nil
  ) -> OpenCodeSession {
    OpenCodeSession(
      id: id,
      title: id,
      projectID: "p",
      directory: "/project",
      updatedAt: Date(timeIntervalSince1970: updatedAt),
      idleMilliseconds: idle,
      viewedMilliseconds: viewed
    )
  }

  @Test func splicedEnvelopeMatchesASingleFullEncode() throws {
    let entries = (0..<3).map { index in
      CachedTranscriptSnapshots.Entry(
        serverID: "server", sessionID: "ses_\(index)", updatedAt: Date(timeIntervalSince1970: Double(index)),
        items: [
          .userText(id: "u_\(index)", text: "Hello \"\(index)\""),
          .assistantMarkdown(id: "a_\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "**Hi**\n\n```swift\nlet n = \(index)\n```")),
          .compaction(id: "c_\(index)", info: .init(status: .completed, summary: OpenCodeMarkdownBlock.blocks(from: "## Kept"))),
        ]
      )
    }
    for snapshot in [CachedTranscriptSnapshots(), CachedTranscriptSnapshots(entries: entries)] {
      let data = try #require(snapshot.encodedForPersistence())
      let full = try JSONEncoder().encode(snapshot)
      #expect(data.count == full.count)
      #expect(try JSONDecoder().decode(CachedTranscriptSnapshots.self, from: data)
        == JSONDecoder().decode(CachedTranscriptSnapshots.self, from: full))
    }
  }

  @Test func weightedLRUEvictionOrdersNeedsInputWorkingPinnedUnreadAndRecency() async {
    let baseTime: TimeInterval = 1_700_000_000
    let now = Date(timeIntervalSince1970: baseTime + 1_000)

    // Older timestamps on higher-priority sessions prove priority beats raw recency.
    let needsInput = makeSession("ses_input", updatedAt: baseTime + 10)
    let working = makeSession("ses_working", updatedAt: baseTime + 20)
    let pinned = makeSession("ses_pinned", updatedAt: baseTime + 30, idle: 100, viewed: 100)
    let unread = makeSession("ses_unread", updatedAt: baseTime + 40, idle: 200, viewed: 100)
    let regularSessions = (1...14).map { index in
      makeSession(String(format: "ses_reg_%02d", index), updatedAt: baseTime + 100 + Double(index), idle: 100, viewed: 100)
    }
    let allSessions = [needsInput, working, pinned, unread] + regularSessions

    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: allSessions, activeSessionIDs: [working.id])
    )
    state.connectionStatus = .connected
    state.sessionDetail = nil
    state.attentionSessionIDs = [needsInput.id]
    state.$pinnedSessionKeys.withLock { $0 = [state.sessionKey(pinned.id)] }
    defer { state.$pinnedSessionKeys.withLock { $0 = [] } }

    let store = TestStore(initialState: state) {
      HomeFeature()
    } withDependencies: {
      $0.homeSnapshotDate = .constant(now)
    }

    // Incrementally prefetch all 18 sessions; RAM caps at 8, persisted cache caps at 16.
    for session in allSessions {
      let items: [OpenCodeTranscriptItem] = [.userText(id: "m_\(session.id)", text: session.id)]
      await store.send(.transcriptPrefetched(sessionID: session.id, items: items)) {
        $0.publishTranscript(sessionID: session.id, items: items)
        $0.persistTranscriptCache(including: session.id)
      }
    }

    let keptIDs = store.state.cachedTranscriptSnapshots.entries.map(\.sessionID)
    #expect(keptIDs.count == CachedTranscriptSnapshots.maximumEntries)
    #expect(Array(keptIDs.prefix(4)) == [needsInput.id, working.id, pinned.id, unread.id])
    // The two oldest regular sessions (ses_reg_01, ses_reg_02) were evicted first.
    #expect(!keptIDs.contains("ses_reg_01"))
    #expect(!keptIDs.contains("ses_reg_02"))
    #expect(keptIDs.contains("ses_reg_03"))
    #expect(keptIDs.contains("ses_reg_14"))
  }

  @Test func fourteenDayTTLEvictsExpiredEntriesAndSkipsThemOnRestoreAndFallback() async {
    let baseTime: TimeInterval = 1_700_000_000
    let expiredSession = makeSession("ses_expired", updatedAt: baseTime, idle: 100, viewed: 100)
    let touchedOldSession = makeSession("ses_touched", updatedAt: baseTime, idle: 100, viewed: 100)
    let freshSession = makeSession("ses_fresh", updatedAt: baseTime + 10 * 86_400, idle: 100, viewed: 100)
    let now = Date(timeIntervalSince1970: baseTime + 15 * 86_400)

    var seeded = CachedTranscriptSnapshots()
    seeded.entries = [
      .init(
        serverID: server.persistenceID,
        sessionID: expiredSession.id,
        updatedAt: expiredSession.updatedAt,
        items: [.userText(id: "m_exp", text: "Expired")]
      ),
      .init(
        serverID: server.persistenceID,
        sessionID: touchedOldSession.id,
        updatedAt: touchedOldSession.updatedAt,
        items: [.userText(id: "m_touched", text: "Touched recently")],
        lastAccessedAt: now.addingTimeInterval(-2 * 86_400)
      ),
    ]

    let initialState = withDependencies {
      $0.homeSnapshotDate = .constant(now)
    } operation: {
      @Shared(.cachedTranscriptSnapshots) var cache
      $cache.withLock { $0 = seeded }
      return HomeFeature.State(
        server: server,
        snapshot: .init(projects: [], sessions: [expiredSession, touchedOldSession, freshSession], activeSessionIDs: [])
      )
    }

    // Restore skipped the 15-day-old entry but kept the entry accessed 2 days ago.
    #expect(initialState.transcriptCache[expiredSession.id] == nil)
    #expect(initialState.transcriptCache[touchedOldSession.id] == [.userText(id: "m_touched", text: "Touched recently")])

    let store = TestStore(initialState: initialState) {
      HomeFeature()
    } withDependencies: {
      $0.homeSnapshotDate = .constant(now)
    }

    let freshItems: [OpenCodeTranscriptItem] = [.userText(id: "m_fresh", text: "Fresh")]
    await store.send(.transcriptPrefetched(sessionID: freshSession.id, items: freshItems)) {
      $0.publishTranscript(sessionID: freshSession.id, items: freshItems)
      $0.persistTranscriptCache(including: freshSession.id)
    }

    // Persisting at `now` prunes the expired entry and orders `ses_touched` (accessed 2d ago) ahead of `ses_fresh` (updated 5d ago).
    #expect(store.state.cachedTranscriptSnapshots.entries.map(\.sessionID) == [touchedOldSession.id, freshSession.id])
  }

  @Test func sessionTappedFallsBackToPersistedSnapshotWhenAgedOutOfRAM() async {
    let baseTime: TimeInterval = 1_700_000_000
    let now = Date(timeIntervalSince1970: baseTime + 500)
    let sessions = (1...10).map { index in
      makeSession(String(format: "ses_%02d", index), updatedAt: baseTime + Double(index), idle: 100, viewed: 100)
    }

    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: [])
    )
    state.connectionStatus = .connected
    state.sessionDetail = nil

    let store = TestStore(initialState: state) {
      HomeFeature()
    } withDependencies: {
      $0.homeSnapshotDate = .constant(now)
      $0.openCodeClient.viewSession = { _, _, _ in }
    }

    // Prefetch 10 sessions; RAM holds only 8 (`ses_03`...`ses_10`), while disk holds all 10.
    for session in sessions {
      let items: [OpenCodeTranscriptItem] = [.userText(id: "m_\(session.id)", text: "Cached \(session.id)")]
      await store.send(.transcriptPrefetched(sessionID: session.id, items: items)) {
        $0.publishTranscript(sessionID: session.id, items: items)
        $0.persistTranscriptCache(including: session.id)
      }
    }

    let agedOut = sessions[0]
    let agedOutItems: [OpenCodeTranscriptItem] = [.userText(id: "m_\(agedOut.id)", text: "Cached \(agedOut.id)")]
    #expect(store.state.transcriptCache.count == HomeFeature.transcriptMemoryLimit)
    #expect(store.state.transcriptCache[agedOut.id] == nil)
    #expect(store.state.cachedTranscriptSnapshots.entries.contains { $0.sessionID == agedOut.id })

    // Tapping `ses_01` opens immediately from the persisted snapshot without `selectedTranscriptFetch`.
    await store.send(.sessionTapped(agedOut.id)) {
      $0.$lastViewedSessionIDs.withLock { $0[self.server.persistenceID] = agedOut.id }
      $0.markReadLocally(agedOut)
      $0.sessionDetail = $0.makeDetail(for: agedOut, cachedItems: agedOutItems)
    }
    await store.receive(.viewAcknowledged(sessionID: agedOut.id, idle: 100))
    #expect(store.state.selectedTranscriptFetch == nil)
    #expect(store.state.sessionDetail?.items == agedOutItems)
    // Touching `ses_01` promoted it to the most-recently-accessed entry in the persisted cache.
    #expect(store.state.cachedTranscriptSnapshots.entries.first?.sessionID == agedOut.id)
    #expect(store.state.cachedTranscriptSnapshots.entries.first?.lastAccessedAt == now)
  }

  @Test func deletingSessionOrForgettingServerRemovesPersistedEntriesAndExcludesBackup() async throws {
    let otherServer = OpenCodeServer(url: "http://10.0.0.2:4096", username: "opencode", password: "")
    let s1 = makeSession("ses_1", updatedAt: 100, idle: 100, viewed: 100)
    let s2 = makeSession("ses_2", updatedAt: 200, idle: 100, viewed: 100)

    var homeState = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [s1, s2], activeSessionIDs: [])
    )
    homeState.connectionStatus = .connected
    homeState.sessionDetail = nil
    homeState.$cachedTranscriptSnapshots.withLock {
      $0.entries = [
        .init(serverID: server.persistenceID, sessionID: s1.id, updatedAt: s1.updatedAt, items: [.userText(id: "1", text: "1")]),
        .init(serverID: server.persistenceID, sessionID: s2.id, updatedAt: s2.updatedAt, items: [.userText(id: "2", text: "2")]),
        .init(serverID: otherServer.persistenceID, sessionID: "other_ses", updatedAt: s1.updatedAt, items: [.userText(id: "3", text: "3")]),
      ]
    }

    let homeStore = TestStore(initialState: homeState) { HomeFeature() }
    await homeStore.send(.serverEvent(.sessionDeleted(sessionID: s1.id))) {
      $0.purgeSession(s1.id)
      $0.recentlyDeletedIDs.remove(s1.id)
      $0.persistSnapshot(at: Date(timeIntervalSince1970: 0))
    }
    #expect(homeStore.state.cachedTranscriptSnapshots.entries.map(\.sessionID) == [s2.id, "other_ses"])

    // Forgetting the server in AppFeature removes all remaining entries for that server.
    var appState = AppFeature.State()
    appState.$savedServers.withLock { $0 = [server, otherServer] }
    appState.$savedServer.withLock { $0 = otherServer }
    appState.connection = .picking

    let appStore = TestStore(initialState: appState) {
      AppFeature()
    } withDependencies: {
      $0.appIconBadge = .init(publish: { _, _ in }, forget: { _ in })
      $0.sessionNotifications.forget = { _ in }
      $0.systemIntegration.removeServer = { _ in }
    }

    await appStore.send(.serverDeleted(server)) {
      $0.$cachedHomeSnapshots.withLock { $0[self.server.persistenceID] = nil }
      $0.$savedServers.withLock { $0.removeAll { $0.persistenceID == self.server.persistenceID } }
      $0.$cachedTranscriptSnapshots.withLock { $0.removeEntries(forServer: self.server.persistenceID) }
    }
    #expect(appStore.state.cachedTranscriptSnapshots.entries.map(\.sessionID) == ["other_ses"])

    // On-disk storage writes atomically and excludes the file and directory from backup.
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("TranscriptCacheTest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("transcript-cache.json")
    let persistence = TranscriptCachePersistence.make(storage: .live(fileURL))
    persistence.schedule(CachedTranscriptSnapshots())
    await persistence.flush()
    let fileValues = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
    let dirValues = try tempDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
    #expect(fileValues.isExcludedFromBackup == true)
    #expect(dirValues.isExcludedFromBackup == true)
  }

  @Test func catchUpPrefetchWarmsFullLookaheadPastOpenAndCachedQueueCards() async {
    let baseTime: TimeInterval = 1_700_000_000
    let sessions = (1...5).map { index in
      makeSession("ses_\(index)", updatedAt: baseTime + Double(6 - index), idle: 200, viewed: 100)
    }
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: [])
    )
    state.connectionStatus = .connected
    state.transcriptCache["ses_1"] = [.userText(id: "m_1", text: "Card 1")]
    state.transcriptCache["ses_2"] = [.userText(id: "m_2", text: "Card 2")]
    state.catchUp = HomeFeature.CatchUp(
      queue: sessions.map(\.id),
      returnSessionID: nil,
      returnComposer: .init()
    )
    _ = state.openCatchUpCard()

    let prefetched = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, sessionID, _ in
        prefetched.withValue { $0.append(sessionID) }
        return [.userText(id: "m_\(sessionID)", text: "Prefetched \(sessionID)")]
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // When the open card ("ses_1") settles its transcript, Catch Up prefetch skips both
    // the open card ("ses_1") and the already-cached card ("ses_2") and warms the next
    // three uncached cards in the queue ("ses_3", "ses_4", "ses_5").
    await store.send(.sessionDetail(.presented(.acceptedTranscriptUpdated(
      sessionID: "ses_1",
      items: [.userText(id: "m_1", text: "Card 1")]
    ))))
    await store.receive(\.transcriptPrefetched)
    await store.receive(\.transcriptPrefetched)
    await store.receive(\.transcriptPrefetched)
    await store.finish()

    #expect(prefetched.value == ["ses_3", "ses_4", "ses_5"])
    #expect(store.state.transcriptCache["ses_3"] != nil)
    #expect(store.state.transcriptCache["ses_4"] != nil)
    #expect(store.state.transcriptCache["ses_5"] != nil)
  }

  @Test func bumpedSessionSurvivesOnDiskWhenAnotherSessionPersistsAndPaintsNotFreshOnNextLaunch() async {
    let sessionA = makeSession("ses_a", updatedAt: 300, idle: 100, viewed: 100)
    let sessionB = makeSession("ses_b", updatedAt: 400, idle: 200, viewed: 100)
    let sessionStaleRAM = makeSession("ses_stale_ram", updatedAt: 500, idle: 100, viewed: 100)
    let aItems: [OpenCodeTranscriptItem] = [.userText(id: "m_a", text: "Accepted A")]
    let bDiskItems: [OpenCodeTranscriptItem] = [.userText(id: "m_b", text: "Cached B from t=100")]

    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [sessionA, sessionB, sessionStaleRAM], activeSessionIDs: [])
    )
    state.connectionStatus = .connected
    // Pre-populate A with `aItems` in RAM so `publishTranscript` sees no item change,
    // proving `.acceptedTranscriptUpdated` still persists A to disk.
    state.transcriptCache[sessionA.id] = aItems
    state.transcriptCache[sessionB.id] = bDiskItems
    state.transcriptCache[sessionStaleRAM.id] = [.userText(id: "stale_ram", text: "Unaccepted RAM")]
    state.$cachedTranscriptSnapshots.withLock {
      $0.entries = [
        // B's disk entry was written at t=100 before the session list bumped B's updatedAt to 400.
        .init(
          serverID: server.persistenceID,
          sessionID: sessionB.id,
          updatedAt: Date(timeIntervalSince1970: 100),
          items: bDiskItems
        ),
        // Removed session must still be pruned.
        .init(
          serverID: server.persistenceID,
          sessionID: "ses_removed",
          updatedAt: Date(timeIntervalSince1970: 150),
          items: [.userText(id: "removed_disk", text: "Removed")]
        ),
      ]
    }

    let store = TestStore(initialState: state) {
      HomeFeature()
    } withDependencies: {
      $0.homeSnapshotDate = .constant(Date(timeIntervalSince1970: 500))
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDetail(.presented(.acceptedTranscriptUpdated(
      sessionID: sessionA.id,
      items: aItems
    ))))

    let persisted = store.state.cachedTranscriptSnapshots.entries
    #expect(Set(persisted.map(\.sessionID)) == [sessionA.id, sessionB.id])
    #expect(persisted.first(where: { $0.sessionID == sessionB.id })?.updatedAt == Date(timeIntervalSince1970: 100))
    #expect(!persisted.contains(where: { $0.sessionID == sessionStaleRAM.id }))
    #expect(!persisted.contains(where: { $0.sessionID == "ses_removed" }))

    // On the next launch with B remembered, B survives restore and paints frame 1 as not fresh.
    let nextLaunch = withDependencies {
      $0.homeSnapshotDate = .constant(Date(timeIntervalSince1970: 500))
    } operation: {
      @Shared(.cachedTranscriptSnapshots) var cache
      @Shared(.lastViewedSessionIDs) var lastViewed
      $cache.withLock { $0 = store.state.cachedTranscriptSnapshots }
      $lastViewed.withLock { $0[server.persistenceID] = sessionB.id }
      return HomeFeature.State(
        server: server,
        snapshot: .init(projects: [], sessions: [sessionA, sessionB], activeSessionIDs: [])
      )
    }

    #expect(nextLaunch.transcriptCache[sessionB.id] == bDiskItems)
    #expect(nextLaunch.sessionDetail?.session?.id == sessionB.id)
    #expect(nextLaunch.sessionDetail?.items == bDiskItems)
    #expect(nextLaunch.sessionDetail?.isLoading == false)
    #expect(nextLaunch.sessionDetail?.initialTranscriptIsFresh == false)
  }
}
