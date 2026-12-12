import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

// What a run's activity costs the directory, Siri, Spotlight, the controls
// and the share sheet's targets: nothing, unless it moves a session up.

nonisolated private let server = OpenCodeServer(url: "https://churn.example", username: "kit", password: "test")
nonisolated private let app = OpenCodeProject(id: "prj_app", name: "app", directory: "/work/app")
nonisolated private let docs = OpenCodeProject(id: "prj_docs", name: "docs", directory: "/work/docs")

nonisolated private func session(_ id: String, _ projectID: String, at seconds: Double) -> OpenCodeSession {
  OpenCodeSession(id: id, title: id, projectID: projectID, directory: "/work/\(projectID)", updatedAt: Date(timeIntervalSince1970: seconds))
}

nonisolated private func entry(_ key: String, title: String = "Work") -> SessionDirectory.Server {
  .init(key: key, name: key, pinnedIDs: [], sessions: [
    .init(id: "ses_\(key)", title: title, projectID: "p", projectName: nil),
  ], projects: [])
}

@MainActor
struct SystemPublicationChurnTests {
  private func home() -> HomeFeature.State {
    var state = HomeFeature.State(server: server, snapshot: .init(
      projects: [app, docs],
      sessions: [session("ses_a", "prj_app", at: 300), session("ses_b", "prj_docs", at: 200), session("ses_c", "prj_app", at: 100)],
      activeSessionIDs: []
    ))
    state.hasConnected = true
    return state
  }

  /// A `session.updated` during a run: the session's time moves on.
  private func touched(_ state: HomeFeature.State, _ id: String, at seconds: Double) throws -> HomeFeature.State {
    var state = state
    let index = try #require(state.sessions.firstIndex { $0.id == id })
    state.sessions[index].updatedAt = Date(timeIntervalSince1970: seconds)
    return state
  }

  @Test
  func aRunOnTheNewestSessionChangesNoEntryOrShareTargets() throws {
    var state = home()
    let entry = state.systemPublication.directoryEntry
    let targets = state.shareTargetsPublication.targets()
    for tick in 1...20 {
      state = try touched(state, "ses_a", at: 300 + Double(tick))
      #expect(state.systemPublication.directoryEntry == entry)
      #expect(state.shareTargetsPublication.targets() == targets)
    }
    // Moving another session up the list changes both.
    let moved = try touched(state, "ses_c", at: 1_000)
    #expect(moved.systemPublication.directoryEntry.sessions.map(\.id) == ["ses_c", "ses_a", "ses_b"])
    #expect(moved.shareTargetsPublication.targets().recents.map(\.id) == ["ses_c", "ses_a", "ses_b"])
  }

  @Test
  func theControlsCopyIsReadFromTheKeychainOnce() {
    let backing = ControlDirectoryStore.inMemory()
    let reads = LockIsolated(0)
    let store = ControlDirectoryStore.remembering(ControlDirectoryStore(
      load: {
        reads.withValue { $0 += 1 }
        return backing.load()
      },
      save: backing.save
    ))
    for _ in 0..<5 { #expect(store.load() == nil) }
    #expect(reads.value == 1)
    var directory = SessionDirectory()
    directory.publish(entry("a"))
    store.save(directory)
    #expect(store.load() == directory)
    #expect(backing.load() == directory)
    #expect(reads.value == 1)
  }
}

@MainActor
struct SystemPublisherChurnTests {
  private func settle(_ jobs: LockIsolated<[SystemIntegrationPublisher.Job]>, count: Int) async throws {
    for _ in 0..<100 where jobs.value.count < count { try await Task.sleep(for: .milliseconds(20)) }
    // Long enough for a stray publish to land.
    try await Task.sleep(for: .milliseconds(100))
  }

  @Test
  func theEntryIsBuiltOnceABurstSettlesOffTheMainActor() async throws {
    let jobs = LockIsolated<[SystemIntegrationPublisher.Job]>([])
    let builds = LockIsolated<[Bool]>([])
    let publisher = SystemIntegrationPublisher(delay: .milliseconds(50)) { job in jobs.withValue { $0.append(job) } }
    for _ in 0..<10 {
      publisher.schedule(key: "a", voiceAvailable: false) {
        builds.withValue { $0.append(Thread.isMainThread) }
        return entry("a")
      }
    }
    try await settle(jobs, count: 1)
    #expect(builds.value == [false])
    #expect(jobs.value == [.publish(entry("a"), voiceAvailable: false)])
  }

  @Test
  func anEntryThatComesOutTheSameIsntPublishedAgain() async throws {
    let jobs = LockIsolated<[SystemIntegrationPublisher.Job]>([])
    let publisher = SystemIntegrationPublisher(delay: .milliseconds(20)) { job in jobs.withValue { $0.append(job) } }
    func publish(_ entry: SessionDirectory.Server, count: Int) async throws {
      publisher.schedule(key: entry.key, voiceAvailable: false) { entry }
      try await settle(jobs, count: count)
    }
    // A run's activity: the entry comes out the same each time.
    for _ in 0..<5 { try await publish(entry("a"), count: 1) }
    #expect(jobs.value.count == 1)

    try await publish(entry("a", title: "Renamed"), count: 2)
    // Another server, then the first again: it becomes the current one.
    try await publish(entry("b"), count: 3)
    try await publish(entry("a", title: "Renamed"), count: 4)
    #expect(jobs.value.count == 4)

    // A removed server is published afresh.
    publisher.remove("a")
    try await publish(entry("a", title: "Renamed"), count: 6)
    #expect(jobs.value.suffix(2) == [.remove("a"), .publish(entry("a", title: "Renamed"), voiceAvailable: false)])

    // Voice turning on changes the quick actions.
    publisher.schedule(key: "a", voiceAvailable: true) { entry("a", title: "Renamed") }
    try await settle(jobs, count: 7)
    #expect(jobs.value.count == 7)
  }
}
