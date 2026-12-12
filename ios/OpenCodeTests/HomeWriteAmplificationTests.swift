import Combine
import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Home's caches are written when something in them changes, not on every
/// read that finds nothing new: the transcript cache (up to 4 MB, every
/// server) on the open session's routine refreshes, and the Home snapshot
/// (projects' icons included) on an idle list's refreshes and scene changes.
@MainActor
struct HomeWriteAmplificationTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
  private let start = Date(timeIntervalSince1970: 1_800_000_000)

  private func session(_ id: String) -> OpenCodeSession {
    OpenCodeSession(id: id, title: id, projectID: "p", directory: "/project", updatedAt: start)
  }

  /// The open session's watchdog reads it every 20–36 s. Ten reads that
  /// find the same rows schedule no write; one that finds a new row
  /// schedules one and stamps the entry's access time.
  @Test func unchangedReadsOfTheOpenSessionScheduleNoTranscriptCacheWrite() async throws {
    let open = session("open")
    let items: [OpenCodeTranscriptItem] = [.userText(id: "cached", text: "Saved")]
    let base = TranscriptCachePersistence.make(storage: .inMemory())
    let schedules = LockIsolated(0)
    var counted = base
    counted.schedule = { snapshot in
      schedules.withValue { $0 += 1 }
      base.schedule(snapshot)
    }
    // A real clock moving on, unlike the test default (the epoch, which
    // stamps nothing).
    let time = LockIsolated(start)
    try await withDependencies {
      $0.transcriptCachePersistence = counted
      $0.homeSnapshotDate = DateGenerator { time.withValue { $0 = $0.addingTimeInterval(30); return $0 } }
    } operation: {
      @Shared(.cachedTranscriptSnapshots) var cache
      $cache.withLock {
        $0 = CachedTranscriptSnapshots(entries: [
          .init(serverID: server.persistenceID, sessionID: open.id, updatedAt: start, items: items, lastAccessedAt: start),
        ])
      }
      @Shared(.lastViewedSessionIDs) var remembered
      let previous = remembered
      defer { $remembered.withLock { $0 = previous } }
      $remembered.withLock { $0[server.persistenceID] = open.id }

      var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [open], activeSessionIDs: []))
      state.connectionStatus = .connected
      let opened = try #require(state.cachedTranscriptSnapshots.entries.first?.lastAccessedAt)
      #expect(opened > start, "Opening the session stamps its entry")

      let store = TestStore(initialState: state) { HomeFeature() }
      store.exhaustivity = .off(showSkippedAssertions: false)
      let before = schedules.value
      for _ in 0..<10 {
        await store.send(.sessionDetail(.presented(.acceptedTranscriptUpdated(sessionID: open.id, items: items))))
      }
      #expect(schedules.value == before, "Ten unchanged reads schedule no write")
      #expect(store.state.cachedTranscriptSnapshots.entries.first?.lastAccessedAt == opened, "They keep the stamp opening it set")

      let fresh = items + [.userText(id: "fresh", text: "New")]
      await store.send(.sessionDetail(.presented(.acceptedTranscriptUpdated(sessionID: open.id, items: fresh))))
      #expect(schedules.value == before + 1, "A read with a new row writes once")
      let entry = try #require(store.state.cachedTranscriptSnapshots.entries.first)
      #expect(entry.items == fresh)
      #expect(try #require(entry.lastAccessedAt) > opened)
      await store.skipInFlightEffects()
    }
  }

  /// An idle, unchanged list re-stamps its snapshot at most every
  /// `snapshotStampInterval`; a change, or anything running, stamps at once.
  @Test func unchangedIdleSnapshotRestampsOnlyNowAndThen() {
    withDependencies {
      $0.defaultFileStorage = .inMemory
    } operation: {
      let listed = session("s")
      var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [listed], activeSessionIDs: []))
      state.connectionStatus = .connected
      let writes = LockIsolated(0)
      let counting = state.$cachedHomeSnapshots.publisher.dropFirst().sink { _ in writes.withValue { $0 += 1 } }
      defer { counting.cancel() }

      state.persistSnapshot(at: start)
      #expect(writes.value == 1)
      #expect(state.cachedHomeSnapshot?.capturedAt == start)

      // Leaving the app, coming back, Control Center, routine refreshes.
      for second in stride(from: 5.0, to: HomeFeature.snapshotStampInterval, by: 5) {
        state.persistSnapshot(at: start.addingTimeInterval(second))
      }
      #expect(writes.value == 1, "Unchanged and idle within the interval: nothing written")
      #expect(state.cachedHomeSnapshot?.capturedAt == start)

      let later = start.addingTimeInterval(HomeFeature.snapshotStampInterval)
      state.persistSnapshot(at: later)
      #expect(writes.value == 2, "Past the interval, the stamp is renewed")
      #expect(state.cachedHomeSnapshot?.capturedAt == later)

      // A run keeps its relaunch window exact: every persist stamps.
      state.activeSessionIDs = [listed.id]
      state.persistSnapshot(at: later.addingTimeInterval(1))
      state.persistSnapshot(at: later.addingTimeInterval(2))
      #expect(writes.value == 4)
      #expect(state.cachedHomeSnapshot?.capturedAt == later.addingTimeInterval(2))

      // Offline, the last live stamp stays.
      state.activeSessionIDs = []
      state.connectionStatus = .reconnecting
      state.persistSnapshot(at: later.addingTimeInterval(100))
      #expect(writes.value == 5)
      #expect(state.cachedHomeSnapshot?.capturedAt == later.addingTimeInterval(2))
    }
  }

  /// Every run's end reads the projects again. Unchanged, Home keeps the
  /// array it has, so later comparisons stop at its identity; a real change
  /// (a new icon) still lands.
  @Test func anUnchangedProjectListKeepsItsArray() async {
    func buffer(_ projects: [OpenCodeProject]) -> UnsafeRawPointer? {
      projects.withUnsafeBufferPointer { $0.baseAddress.map(UnsafeRawPointer.init) }
    }
    let icon = "data:image/png;base64," + String(repeating: "A", count: 32_000)
    func projects() -> [OpenCodeProject] {
      (0..<10).map { .init(id: "p\($0)", name: "Project \($0)", directory: "/p\($0)", icon: .init(url: icon)) }
    }
    let listed = session("s")
    let state = withDependencies {
      $0.defaultFileStorage = .inMemory
    } operation: {
      HomeFeature.State(server: server, snapshot: .init(projects: projects(), sessions: [listed], activeSessionIDs: []))
    }
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let kept = buffer(store.state.projects)

    let refetched = projects()
    #expect(buffer(refetched) != kept)
    await store.send(.snapshotRefreshed(.init(projects: refetched, sessions: [listed], activeSessionIDs: [])))
    #expect(buffer(store.state.projects) == kept, "The same projects keep Home's array")
    #expect(store.state.cachedHomeSnapshot.map { buffer($0.snapshot.projects) } == kept, "And the saved snapshot's")

    var changed = projects()
    changed[3].icon = .init(url: "data:image/png;base64,Bw==")
    await store.send(.snapshotRefreshed(.init(projects: changed, sessions: [listed], activeSessionIDs: [])))
    #expect(store.state.projects == changed, "A new icon still lands")
    await store.skipInFlightEffects()
  }
}
