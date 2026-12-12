import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A session whose folder is gone moves to its project's folder (Move to, or
/// the server's `session.moved`): every screen knows the project to offer,
/// and every copy Home holds follows the move.
extension HomeFeatureTests {
  private static let repo = OpenCodeProject(id: "proj_1", name: "repo", directory: "/work/repo")

  private func worktreeSession(id: String = "ses_1", parentID: String? = nil) -> OpenCodeSession {
    var session = testSession(id: id, directory: "/work/linked")
    session.parentID = parentID
    return session
  }

  private func quietDependencies(_ dependencies: inout DependencyValues) {
    dependencies.continuousClock = ImmediateClock()
    dependencies.openCodeClient.transcript = { _, _, _ in try? await Task.sleep(for: .seconds(3600)); return [] }
    dependencies.openCodeClient.getSession = { _, _ throws(OpenCodeClientError) in
      try? await Task.sleep(for: .seconds(3600))
      throw OpenCodeClientError(message: "Offline")
    }
    dependencies.openCodeClient.familyPendingRequests = { _, _, _ in OpenCodePendingRequests(permissions: []) }
    dependencies.openCodeClient.pendingInputs = { _, _ in [] }
    dependencies.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
    dependencies.openCodeClient.runningShells = { _, _ in [] }
    dependencies.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
    dependencies.openCodeClient.homeAttention = { _, _, _ in [] }
  }

  /// Opened from the drawer or pushed as a subagent, a session in a removed
  /// worktree offers its project's folder and follows later project updates.
  @Test
  func projectsReachEveryOpenScreen() async {
    let session = worktreeSession()
    let child = worktreeSession(id: "ses_child", parentID: session.id)
    let store = TestStore(
      initialState: HomeFeature.State(
        server: testServer,
        snapshot: OpenCodeHomeSnapshot(projects: [Self.repo], sessions: [session], activeSessionIDs: [])
      )
    ) {
      HomeFeature()
    } withDependencies: {
      quietDependencies(&$0)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionTapped(session.id))
    await store.receive(.sessionNavigationReady(session.id))
    await store.send(.sessionDetail(.presented(.delegate(.openSubagent(child)))))
    #expect(store.state.sessionDetail?.missingFolderMoveTarget == Self.repo)
    #expect(store.state.subagentStack.last?.missingFolderMoveTarget == Self.repo)

    let other = OpenCodeProject(id: "proj_2", name: "other", directory: "/work/other")
    await store.send(.serverEvent(.projectUpdated(other)))
    #expect(store.state.sessionDetail?.projects == [other, Self.repo])
    #expect(store.state.subagentStack.last?.projects == [other, Self.repo])

    await store.send(.snapshotRefreshed(.init(projects: [other], sessions: [session], activeSessionIDs: [])))
    #expect(store.state.sessionDetail?.projects == [other])
    #expect(store.state.subagentStack.last?.projects == [other])
    #expect(store.state.sessionDetail?.missingFolderMoveTarget == nil)
    await store.skipInFlightEffects()
  }

  /// The server moved a session: Home's list, its saved screens, and the
  /// open screen all follow, and the open screen reads its messages again.
  @Test
  func aMovedSessionFollowsEverywhereHomeHoldsIt() async {
    let session = worktreeSession()
    let other = worktreeSession(id: "ses_2")
    var state = HomeFeature.State(
      server: testServer,
      snapshot: OpenCodeHomeSnapshot(projects: [Self.repo], sessions: [session, other], activeSessionIDs: [])
    )
    state.sessionSnapshots[other.id] = .init(SessionFeature.State(server: testServer, session: other, cachedItems: []))
    state.sessionDetail = state.makeDetail(for: session, cachedItems: [])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      quietDependencies(&$0)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Another session: only Home's copies change.
    await store.send(.serverEvent(.sessionMoved(sessionID: other.id, directory: "/work/repo")))
    #expect(store.state.sessions.map(\.directory) == ["/work/linked", "/work/repo"])
    #expect(store.state.sessionSnapshots[other.id]?.session.directory == "/work/repo")
    #expect(store.state.sessionSnapshots[other.id]?.family.map(\.directory) == ["/work/repo"])
    #expect(store.state.sessionDetail?.session?.directory == "/work/linked")

    // The open session: its screen follows and reads again.
    await store.send(.serverEvent(.sessionMoved(sessionID: session.id, directory: "/work/repo")))
    await store.receive(.sessionDetail(.presented(.sessionMoved(sessionID: session.id, directory: "/work/repo"))))
    await store.receive(.sessionDetail(.presented(.messageInvalidated(sessionID: session.id))))
    #expect(store.state.sessions.map(\.directory) == ["/work/repo", "/work/repo"])
    #expect(store.state.sessionDetail?.session?.directory == "/work/repo")
    #expect(store.state.sessionDetail?.familySessions.map(\.directory) == ["/work/repo"])
    #expect(store.state.sessionDetail?.missingFolderMoveTarget == nil)
    await store.skipInFlightEffects()
  }

  /// A call on a session that moves folders stays on it: no retarget, so the
  /// voice model hears no “session changed” and the log no “Moved to”.
  /// Switching to another session still moves the call.
  @Test
  func aCallStaysOnItsSessionWhenTheSessionMoves() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "voice-logs-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = VoiceCallLogRecorder(directory: directory)
    let logID = UUID()
    recorder.begin(logID, title: "Fix login bug", engine: "test")
    let session = worktreeSession()
    let other = OpenCodeSession(id: "ses_2", title: "Docs", projectID: "proj_1", directory: "/work/repo", updatedAt: .distantPast)
    var state = HomeFeature.State(
      server: testServer,
      snapshot: OpenCodeHomeSnapshot(projects: [Self.repo], sessions: [session, other], activeSessionIDs: [])
    )
    state.transcriptCache[session.id] = []
    state.transcriptCache[other.id] = []
    state.sessionDetail = state.makeDetail(for: session, cachedItems: [])
    var voice = VoiceFeature.State(server: testServer, session: session)
    voice.phase = .live
    voice.activeRoute = .phoneKey(.realtime)
    voice.callLogID = logID
    state.sessionDetail?.voice = voice
    let retargets = LockIsolated(0)
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      quietDependencies(&$0)
      $0.voiceCallLog = VoiceCallLogClient(recorder: recorder)
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.retarget = { retargets.withValue { $0 += 1 } }
      $0.voiceCall.updateInstructions = { _, _ in }
      $0.voiceCall.updateDelegatorInstructions = { _ in }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    func moves() -> [String] {
      (recorder.snapshot(logID)?.notes ?? []).map(\.text).filter { $0.hasPrefix("Moved to") }
    }

    // The server revived it in its project's folder.
    await store.send(.serverEvent(.sessionMoved(sessionID: session.id, directory: "/work/repo")))
    await store.receive(.sessionDetail(.presented(.sessionMoved(sessionID: session.id, directory: "/work/repo"))))
    #expect(store.state.sessionDetail?.voice?.target.sessionID == session.id)
    #expect(store.state.sessionDetail?.voice?.target.directory == "/work/repo")
    #expect(store.state.sessionDetail?.voice?.directoryName == "repo")
    #expect(moves().isEmpty)

    // Another session is a move.
    await store.send(.sessionTapped(other.id))
    await store.receive(\.sessionDetail.presented.voice.presented.targetChanged)
    #expect(store.state.sessionDetail?.voice?.target.sessionID == other.id)
    #expect(moves().count == 1 && moves().first?.hasPrefix("Moved to “Docs”") == true)
    while retargets.value == 0 { await Task.yield() }
    #expect(retargets.value == 1)
    await store.skipInFlightEffects()
  }
}
