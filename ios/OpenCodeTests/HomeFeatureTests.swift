import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct HomeFeatureTests {

  /// Notifications need a server plugin most people won't have yet, so a send
  /// never interrupts with an offer: they're turned on in Settings.
  @Test
  func sendingNeverOffersNotificationSetup() async {
    await withDependencies {
      $0.defaultAppStorage = .inMemory
    } operation: {
      let server = OpenCodeServer(url: "https://saved.example", username: "kit", password: "test")
      let session = OpenCodeSession(id: "ses_first", title: "First", projectID: "p", directory: "/work", updatedAt: .now)
      var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
      state.notificationPermission = .notDetermined
      state.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
      let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
        $0.openCodeClient.pendingInputs = { _, _ in [] }
        $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
          throw OpenCodeClientError(message: "Missing", statusCode: 404)
        }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)

      await store.send(.sessionDetail(.presented(.promptAdmitted(sessionID: session.id, messageID: "msg_test", requestEpoch: 1))))
      #expect(store.state.notificationPermission == .notDetermined)
      await store.skipInFlightEffects(strict: false)
    }
  }

  @Test(arguments: [
    (OpenCodeNotifyPluginStatus?.some(.active), HomeFeature.State.NotifyPluginCheck.checked(.active)),
    (.some(.missing), .checked(.missing)),
    (.some(.inactive), .checked(.inactive)),
    (nil, .failed),
  ])
  func notifyPluginCheckReportsTheServersPlugin(status: OpenCodeNotifyPluginStatus?, expected: HomeFeature.State.NotifyPluginCheck) async {
    let server = OpenCodeServer(url: "https://saved.example", username: "kit", password: "test")
    let state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.notifyPluginStatus = { requested throws(OpenCodeClientError) in
        #expect(requested == server)
        guard let status else { throw OpenCodeClientError(message: "offline") }
        return status
      }
    }
    await store.send(.notifyPluginCheckRequested) { $0.notifyPlugin = .checking }
    await store.receive(.notifyPluginChecked(status)) { $0.notifyPlugin = expected }
  }

  /// The drawer's Settings pushes Settings over the drawer rather than
  /// presenting a sheet, and Back (the binding) returns to it.
  @Test
  func settingsPushesOverTheDrawerAndBackReturnsToIt() async {
    let server = OpenCodeServer(url: "https://saved.example", username: "kit", password: "test")
    let state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    let store = TestStore(initialState: state) { HomeFeature() }
    await store.send(.settingsTapped) {
      $0.isSettingsShown = true
      $0.syncTranscriptCover()
    }
    await store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.isSettingsShown.embed(false))) {
      $0.isSettingsShown = false
      $0.syncTranscriptCover()
    }
  }

  @Test
  func notifyPluginSetUpOpensADraftAskingOpenCodeToInstallIt() async {
    let server = OpenCodeServer(url: "https://saved.example", username: "kit", password: "test")
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    state.isSettingsShown = true
    state.notifyPlugin = .checked(.missing)
    let store = TestStore(initialState: state) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.notifyPluginSetUpTapped)
    #expect(store.state.isSettingsShown == false)
    let draft = try? #require(store.state.sessionDetail)
    #expect(draft?.session == nil)
    #expect(draft?.draft.contains(OpenCodeNotifyPluginStatus.packageEntry) == true)
    #expect(draft?.draft.contains(OpenCodeNotifyPluginStatus.pluginID) == true)
  }

  @Test
  func buildsWithoutARelayNeverOfferNotifications() async {
    await withDependencies {
      $0.defaultAppStorage = .inMemory
    } operation: {
      let server = OpenCodeServer(url: "https://saved.example", username: "kit", password: "test")
      let session = OpenCodeSession(id: "ses_first", title: "First", projectID: "p", directory: "/work", updatedAt: .now)
      var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
      state.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
      let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
        $0.sessionNotifications.isAvailable = false
        $0.notificationPermission.status = {
          Issue.record("Without a relay the app must not read or ask for permission")
          return .notDetermined
        }
        $0.openCodeClient.pendingInputs = { _, _ in [] }
        $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
          throw OpenCodeClientError(message: "Missing", statusCode: 404)
        }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(.notificationSettingsRequested)
      await store.send(.sessionDetail(.presented(.promptAdmitted(sessionID: session.id, messageID: "msg_test", requestEpoch: 1))))
      #expect(store.state.notificationPermission == nil)
      await store.skipInFlightEffects(strict: false)
    }
  }

  @Test(arguments: [NotificationPermission.enabled, .disabled, .notDetermined])
  func notificationSetupHandlesPermissionDecision(permission: NotificationPermission) async {
    let server = OpenCodeServer(url: "https://saved.example", username: "kit", password: "test")
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    state.notificationPermission = .notDetermined
    let prepared = LockIsolated<[OpenCodeServer]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.notificationPermission.request = { permission }
      $0.sessionNotifications.prepare = { server in prepared.withValue { $0.append(server) } }
    }
    await store.send(.enableNotificationsTapped) { $0.isRequestingNotifications = true }
    await store.receive(.notificationPermissionRequested(permission)) {
      $0.isRequestingNotifications = false
      if permission == .notDetermined { $0.notificationSetupError = "Couldn’t request permission. Try again." }
    }
    if permission == .notDetermined {
      await store.receive(.notificationPermissionLoaded(permission))
    } else {
      await store.receive(.notificationPermissionLoaded(permission)) {
        $0.notificationPermission = permission
      }
    }
    await store.finish()
    // Granting permission mints the callback ahead of the next send.
    #expect(prepared.value == (permission == .enabled ? [server] : []))
  }

  @Test
  func deniedNotificationsOpenSettingsAndRefreshOnReturn() async {
    let server = OpenCodeServer(url: "https://saved.example", username: "kit", password: "test")
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    state.notificationPermission = .disabled
    let opened = LockIsolated(false)
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.notificationPermission.openSettings = { opened.setValue(true); return true }
      $0.notificationPermission.request = { Issue.record("Denied permission must use Settings, not ask again"); return .disabled }
      $0.notificationPermission.status = { .enabled }
    }
    await store.send(.enableNotificationsTapped) { $0.isRequestingNotifications = true }
    await store.receive(.notificationSettingsOpened(true)) { $0.isRequestingNotifications = false }
    #expect(opened.value)
    await store.send(.notificationSettingsRequested)
    await store.receive(.notificationPermissionLoaded(.enabled)) {
      $0.notificationPermission = .enabled
    }
    await store.finish()
  }
  let testServer = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")

  func testSession(
    id: String = "ses_1",
    title: String = "Fix login bug",
    projectID: String = "proj_1",
    directory: String = "/tmp/demo",
    updatedAt: Date = Date(timeIntervalSince1970: 1_000)
  ) -> OpenCodeSession {
    OpenCodeSession(id: id, title: title, projectID: projectID, directory: directory, updatedAt: updatedAt)
  }

  @Test func drawerArrivalNeverRepeatsTheReleaseHaptic() async {
    let drawerHaptics = LockIsolated(0)
    let store = TestStore(initialState: HomeFeature.State(server: testServer, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))) {
      HomeFeature()
    } withDependencies: {
      $0.haptics.play = { haptic in if haptic == .snap { drawerHaptics.withValue { $0 += 1 } } }
    }
    await store.send(.sessionDrawerArrived(isOpen: true)) {
      $0.isDrawerOpen = true
    }
    #expect(drawerHaptics.value == 0)
    await store.send(.sessionDrawerArrived(isOpen: false)) {
      $0.isDrawerOpen = false
    }
    #expect(drawerHaptics.value == 0)
  }

  @Test func unopenedParentsStayBusyUntilTheirLastDescendantFinishes() async {
    let root = OpenCodeSession(id: "root", title: "Main", projectID: "p", directory: "/p", updatedAt: .distantPast)
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let parents = ["child": "root", "nested": "child", "sibling": "root"]
    var state = HomeFeature.State(server: server, snapshot: .init(
      projects: [], sessions: [root], activeSessionIDs: ["nested", "sibling"], activeSessionParents: parents
    ))
    state.sessionDetail = nil
    #expect(state.indicator(for: root) == .running)
    #expect(state.catchUpSessions.isEmpty)
    #expect(HomeFeature.attentionDirectories(state) == ["/p"])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [root], activeSessionIDs: ["sibling"], activeSessionParents: parents)))
    #expect(store.state.indicator(for: root) == .running)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [root], activeSessionIDs: [])))
    #expect(store.state.indicator(for: root) != .running)
    await store.finish()
    #expect(SessionActivity.ancestors(of: ["a"], parents: ["a": "b", "b": "a"]) == ["a", "b"])
  }

  @Test func prioritySortUsesCurrentActivityAndAttentionBeforeRecency() {
    let sessions = (0..<5).map {
      testSession(id: "root-\($0)", updatedAt: Date(timeIntervalSince1970: Double($0)))
    }
    var state = HomeFeature.State(server: testServer, snapshot: .init(
      projects: [], sessions: sessions,
      activeSessionIDs: ["nested"], activeSessionParents: ["nested": "child", "child": "root-0"]
    ))
    state.attentionSessionIDs = ["root-1"]
    #expect(state.sessionsByPriority().map(\.id) == ["root-1", "root-0", "root-4", "root-3", "root-2"])
    state.activeSessionIDs = []
    #expect(state.sessionsByPriority().map(\.id) == ["root-1", "root-4", "root-3", "root-2", "root-0"])
    state.attentionSessionIDs = []
    #expect(state.sessionsByPriority().map(\.id) == ["root-4", "root-3", "root-2", "root-1", "root-0"])
  }

  @Test func restoresRememberedSessionFromPersistedTranscriptOrStartsDraft() {
    let server = OpenCodeServer(url: "https://saved.example", username: "", password: "")
    let session = OpenCodeSession(id: "remembered", title: "Remembered", projectID: "p", directory: "/p", updatedAt: .now)
    let items: [OpenCodeTranscriptItem] = [.userText(id: "m1", text: "ready offline")]
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = session.id }
    state.transcriptCache[session.id] = items
    state.restoreInitialSession()
    #expect(state.sessionDetail?.session == session)
    #expect(state.sessionDetail?.items == items)
    #expect(state.sessionDetail?.isLoading == false)

    state.sessions = []
    state.restoreInitialSession()
    #expect(state.sessionDetail?.isDraft == true)
    #expect(state.lastViewedSessionIDs[server.persistenceID] == nil)
  }

  @Test func transcriptSnapshotRoundTripsAndInvalidatesWhenSessionChanges() throws {
    let server = OpenCodeServer(url: "https://saved.example", username: "", password: "")
    let updatedAt = Date(timeIntervalSince1970: 1_000)
    let session = OpenCodeSession(
      id: "ses_cached", title: "Cached", projectID: "p", directory: "/p", updatedAt: updatedAt
    )
    let items: [OpenCodeTranscriptItem] = [
      .userText(id: "m1", text: "hello"),
      .assistantMarkdown(id: "m2", blocks: OpenCodeMarkdownBlock.blocks(from: "**Hi**\n\n```swift\nlet n = 1\n```")),
      .compaction(id: "m3"),
    ]
    var cache = CachedTranscriptSnapshots()
    cache.replaceEntries(for: server.persistenceID, with: [
      .init(serverID: server.persistenceID, sessionID: session.id, updatedAt: updatedAt, items: items),
    ])

    let restored = try JSONDecoder().decode(
      CachedTranscriptSnapshots.self,
      from: JSONEncoder().encode(cache)
    )
    let restoredItems = try #require(restored.validItems(serverID: server.persistenceID, sessions: [session])[session.id])
    #expect(restoredItems.map(\.id) == items.map(\.id))
    #expect(restoredItems.compactMap { item -> String? in
      guard case let .userText(_, text, _) = item else { return nil }
      return text
    } == ["hello"])

    var changed = session
    changed.updatedAt = updatedAt.addingTimeInterval(1)
    #expect(restored.validItems(serverID: server.persistenceID, sessions: [changed])[session.id]?.map(\.id) == items.map(\.id))
    #expect(restored.validItems(serverID: server.persistenceID, sessions: []).isEmpty)
    #expect(restored.validItems(serverID: "another-server", sessions: [session]).isEmpty)
  }

  @Test func viewOnlyRefreshPublishesBoundedTranscriptForNextRestore() async throws {
    let server = OpenCodeServer(url: "https://saved.example", username: "", password: "")
    let session = OpenCodeSession(
      id: "ses_cached", title: "Cached", projectID: "p", directory: "/p",
      updatedAt: Date(timeIntervalSince1970: 1_000)
    )
    let stale: [OpenCodeTranscriptItem] = [.userText(id: "old", text: "Old")]
    let fresh = (0..<45).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Fresh \($0)") }
    var state = HomeFeature.State(
      server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: [])
    )
    state.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: stale)
    state.sessionDetail?.isVisible = true
    state.sessionDetail?.refresh = .init(id: 1, reason: .open)
    let store = TestStore(initialState: state) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDetail(.presented(.refreshResponse(
      sessionID: session.id, requestID: 1,
      .success(.init(observed: session, items: fresh, scope: .page))
    ))))
    await store.receive(\.sessionDetail.acceptedTranscriptUpdated)

    let cached = try #require(store.state.transcriptCache[session.id])
    #expect(cached == Array(fresh.suffix(SessionFeature.initialFetchLimit)))
    let persisted = try #require(store.state.cachedTranscriptSnapshots.validItems(
      serverID: server.persistenceID,
      sessions: [session]
    )[session.id])
    #expect(persisted == cached)

    var restored = HomeFeature.State(
      server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: [])
    )
    restored.$cachedTranscriptSnapshots.withLock { $0 = store.state.cachedTranscriptSnapshots }
    restored.restoreTranscriptCache()
    #expect(restored.transcriptCache[session.id] == cached)
  }

  @Test func transcriptPersistenceCoalescesAndKeepsProtectedFormat() async throws {
    let storage = ProtectedFileStorage.inMemory()
    let persistence = TranscriptCachePersistence.make(storage: storage)
    let first = CachedTranscriptSnapshots(entries: [
      .init(serverID: "server", sessionID: "first", updatedAt: .distantPast, items: []),
    ])
    let second = CachedTranscriptSnapshots(entries: [
      .init(serverID: "server", sessionID: "second", updatedAt: .now, items: []),
    ])

    persistence.schedule(first)
    persistence.schedule(second)
    await persistence.flush()

    #expect(persistence.load() == second)
    #expect(try JSONDecoder().decode(CachedTranscriptSnapshots.self, from: #require(storage.data())) == second)
  }

  @Test func transcriptPersistenceBoundsLargeSnapshotsBeforeItsSingleFinalEncode() throws {
    let payload = String(repeating: "x", count: 600_000)
    let entries = (0..<CachedTranscriptSnapshots.maximumEntries).map { index in
      CachedTranscriptSnapshots.Entry(
        serverID: "server", sessionID: "ses_\(index)", updatedAt: Date(timeIntervalSince1970: Double(index)),
        items: [.userText(id: "m_\(index)", text: payload)]
      )
    }
    let snapshot = CachedTranscriptSnapshots(entries: entries)
    let data = try #require(snapshot.encodedForPersistence())
    let decoded = try JSONDecoder().decode(CachedTranscriptSnapshots.self, from: data)

    #expect(data.count <= CachedTranscriptSnapshots.maximumBytes)
    #expect(decoded.entries.count < entries.count)
    #expect(decoded.entries.first?.sessionID == entries.first?.sessionID)
  }

  @Test func inMemoryTranscriptCacheRetainsTheOpenSessionAndPrioritySessions() {
    let server = OpenCodeServer(url: "https://saved.example", username: "", password: "")
    let sessions = (0..<24).map { index in
      OpenCodeSession(
        id: "ses_\(index)", title: "Session \(index)", projectID: "p", directory: "/p",
        updatedAt: Date(timeIntervalSince1970: Double(index))
      )
    }
    var state = HomeFeature.State(
      server: server, snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: ["ses_0"])
    )
    state.sessionDetail = SessionFeature.State(server: server, session: sessions[0])
    state.sessionSnapshotOrder = ["ses_1"]
    for session in sessions {
      state.transcriptCache[session.id] = [.userText(id: session.id, text: session.title)]
    }
    state.trimTranscriptCache()

    #expect(state.transcriptCache.count == HomeFeature.transcriptMemoryLimit)
    #expect(state.transcriptCache["ses_0"] != nil)
    #expect(state.transcriptCache["ses_1"] != nil)
    #expect(state.transcriptCache["ses_23"] != nil)
  }

  @Test func runStartedWhileSnapshotInFlightSurvivesTheSnapshot() async {
    let server = OpenCodeServer(url: "https://saved.example", username: "", password: "")
    let session = OpenCodeSession(id: "ses_1", title: "Work", projectID: "p", directory: "/p", updatedAt: .distantPast)
    let stale = OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: [])
    let gate = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: HomeFeature.State(server: server, snapshot: stale)) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeSnapshot = { _ in
        for await _ in gate.stream { break }
        return stale
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.sessionCreated(sessionID: "ses_other", parentID: nil)))
    // The server started a run after the snapshot's active read left.
    await store.send(.serverEvent(.executionStarted(sessionID: "ses_1"))) {
      $0.activeSessionIDs = ["ses_1"]
      $0.runChangesDuringRefresh = ["ses_1": true]
    }
    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(\.snapshotRefreshed) {
      $0.runChangesDuringRefresh = [:]
      $0.activeSessionIDs = ["ses_1"]
    }
    #expect(store.state.indicator(for: session) == .running)
    await store.finish()
  }

  @Test func snapshotPrefetchesHotAndRecentTranscriptsWithoutRegressingCache() async {
    let server = OpenCodeServer(url: "https://saved.example", username: "", password: "")
    func session(_ id: String, _ seconds: TimeInterval) -> OpenCodeSession {
      OpenCodeSession(id: id, title: id, projectID: "p", directory: "/p", updatedAt: Date(timeIntervalSince1970: seconds))
    }
    let sessions = [session("old", 1), session("newest", 5), session("running", 2), session("cached", 4), session("mid", 3)]
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: sessions, activeSessionIDs: ["running"])
    var state = HomeFeature.State(server: server, snapshot: snapshot)
    let longer: [OpenCodeTranscriptItem] = [.userText(id: "a", text: "a"), .userText(id: "b", text: "b")]
    state.transcriptCache["cached"] = longer
    let requested = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeSnapshot = { _ in snapshot }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, id, _ in
        requested.withValue { $0.append(id) }
        return [.userText(id: "\(id)-1", text: id)]
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(snapshot))
    await store.receive(\.transcriptPrefetched)
    await store.receive(\.transcriptPrefetched)
    await store.finish()
    #expect(requested.value == ["running", "newest"], "running first, then recency; only the top three rows are candidates")
    #expect(store.state.transcriptCache["running"]?.count == 1)
    #expect(store.state.transcriptCache["cached"] == longer)
    #expect(store.state.transcriptCache["mid"] == nil)

    await store.send(.transcriptPrefetched(sessionID: "cached", items: [.userText(id: "x", text: "x")]))
    #expect(store.state.transcriptCache["cached"] == longer, "A prefetch never overwrites an existing entry")
  }

  /// Every location-scoped read boots that directory's service graph on the
  /// server. Home must only ask about directories that can hold a pending
  /// request, never the whole history.
  @Test func attentionRefreshQueriesOnlyHotDirectoriesWithinAStrictBound() async {
    let server = OpenCodeServer(url: "https://saved.example", username: "", password: "")
    let roots = (0..<150).map { index in
      OpenCodeSession(
        id: "ses_\(index)", title: "Work \(index)", projectID: "p\(index)", directory: "/projects/dir\(index)",
        updatedAt: Date(timeIntervalSince1970: TimeInterval(index))
      )
    }
    var state = HomeFeature.State(
      server: server, snapshot: .init(projects: [], sessions: roots, activeSessionIDs: ["ses_3", "ses_40"])
    )
    state.attentionSessionIDs = ["ses_7"]
    state.sessionDetail = SessionFeature.State(server: server, session: roots[120], cachedItems: [])
    let queried = LockIsolated<[[String]]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, directories in
        queried.withValue { $0.append(directories) }
        return ["ses_7"]
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.attentionChanged(askedSessionID: nil)))
    await store.receive(.attentionRefreshed(["ses_7"]))
    #expect(queried.value == [["/projects/dir120", "/projects/dir40", "/projects/dir7", "/projects/dir3"]],
            "open session, then running and flagged roots by recency; 146 idle directories are never touched")

    // Even a swarm of running roots stays under the cap.
    var swarm = state
    swarm.activeSessionIDs = Set(roots.map(\.id))
    #expect(HomeFeature.attentionDirectories(swarm).count == HomeFeature.attentionDirectoryLimit)
    #expect(HomeFeature.attentionDirectories(HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: roots, activeSessionIDs: []))).isEmpty)
  }

  @Test func deletingSessionHidesTheRowThenPurgesLocalStateOnceConfirmed() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(id: "chat", title: "Chat", projectID: "p", directory: "/project", updatedAt: .now)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: [session.id]))
    let key = state.sessionKey(session.id)
    let items: [OpenCodeTranscriptItem] = [.userText(id: "message", text: "Cached")]
    state.$pinnedSessionKeys.withLock { $0 = [key] }
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = session.id }
    state.$sessionReadDates.withLock { $0[key] = session.updatedAt }
    state.$manuallyUnreadSessionKeys.withLock { _ = $0.insert(key) }
    state.transcriptCache[session.id] = items
    state.$cachedTranscriptSnapshots.withLock {
      $0.entries = [.init(serverID: server.persistenceID, sessionID: session.id, updatedAt: session.updatedAt, items: items)]
    }
    let gate = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.deleteSession = { _, _ in for await _ in gate.stream { break } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.deleteSessionTapped(session.id)) { $0.pendingDeletion = session }
    // Only the row goes; phone-local records wait for the server.
    await store.send(.deleteSessionConfirmed) {
      $0.pendingDeletion = nil
      $0.sessions = []
      $0.activeSessionIDs = []
      $0.recentlyDeletedIDs = [session.id]
    }
    #expect(store.state.pinnedSessionKeys == [key])
    #expect(store.state.pinnedSessions.isEmpty)
    #expect(store.state.lastViewedSessionIDs[server.persistenceID] == session.id)
    #expect(store.state.transcriptCache[session.id] == items)
    #expect(store.state.cachedTranscriptSnapshots.entries.count == 1)

    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(\.deleteSessionResponse) {
      $0.transcriptCache = [:]
      $0.$pinnedSessionKeys.withLock { $0 = [] }
      $0.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = nil }
      $0.$sessionReadDates.withLock { $0[key] = nil }
      $0.$manuallyUnreadSessionKeys.withLock { _ = $0.remove(key) }
      $0.$cachedTranscriptSnapshots.withLock { $0.entries = [] }
    }
    await store.finish()
  }

  @Test func failedSessionDeletionRestoresTheRowAndBookkeeping() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(id: "ses_restore", title: "Restore me", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 20))
    let other = OpenCodeSession(id: "ses_other", title: "Other", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10))
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session, other], activeSessionIDs: [session.id]))
    let key = state.sessionKey(session.id)
    let openItems: [OpenCodeTranscriptItem] = [.userText(id: "m1", text: "Open")]
    state.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: openItems)
    state.$pinnedSessionKeys.withLock { $0 = [key] }
    defer { state.$pinnedSessionKeys.withLock { $0 = [] } }
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = session.id }
    state.$sessionReadDates.withLock { $0[key] = session.updatedAt }
    state.attentionSessionIDs = [session.id]
    let clock = TestClock()
    let gate = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.deleteSession = { _, _ throws(OpenCodeClientError) in
        for await _ in gate.stream { break }
        throw OpenCodeClientError(message: "Offline")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.deleteSessionTapped(session.id))
    await store.send(.deleteSessionConfirmed)
    #expect(store.state.sessions == [other])
    #expect(store.state.sessionDetail?.isDraft == true)
    #expect(store.state.pinnedSessionKeys == [key])
    #expect(store.state.lastViewedSessionIDs[server.persistenceID] == session.id)

    // Disk writes made while the request is in flight must survive a failure.
    let otherItems: [OpenCodeTranscriptItem] = [.userText(id: "m2", text: "Other")]
    await store.send(.transcriptPrefetched(sessionID: other.id, items: otherItems))
    #expect(store.state.cachedTranscriptSnapshots.entries.map(\.sessionID) == [other.id])

    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(\.deleteSessionResponse) {
      $0.sessions = [session, other]
      $0.activeSessionIDs = [session.id]
      $0.attentionSessionIDs = [session.id]
      $0.recentlyDeletedIDs = []
      $0.deletionError = "Couldn’t delete “Restore me”. Offline"
    }
    #expect(store.state.sessionDetail?.session == session)
    #expect(store.state.sessionDetail?.items == openItems)
    #expect(store.state.cachedTranscriptSnapshots.entries.map(\.sessionID) == [other.id])
    #expect(store.state.pinnedSessionKeys == [key])
    #expect(store.state.lastViewedSessionIDs[server.persistenceID] == session.id)
    #expect(store.state.sessionReadDates[key] == session.updatedAt)
    await clock.advance(by: .seconds(3))
    await store.receive(.clearDeletionError) { $0.deletionError = nil }
    await store.finish()
  }

  @Test func aSessionThatFinishesWhileOpenAfterTheDrawerSwappedItInStaysRead() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let first = OpenCodeSession(id: "ses_first", title: "First", projectID: "p", directory: "/project",
                                updatedAt: Date(timeIntervalSince1970: 20), idleMilliseconds: 1_000, viewedMilliseconds: 1_000)
    var second = OpenCodeSession(id: "ses_second", title: "Second", projectID: "p", directory: "/project",
                                 updatedAt: Date(timeIntervalSince1970: 10), idleMilliseconds: 1_000, viewedMilliseconds: 1_000)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [first, second], activeSessionIDs: [second.id]))
    state.sessionDetail = state.makeDetail(for: first, cachedItems: [])
    // The session screen appeared once, for the first session.
    state.sessionDetail?.isVisible = true
    state.transcriptCache[second.id] = [.userText(id: "m2", text: "Second")]
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.getSession = { [second] _, id in id == first.id ? first : second }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.viewSession = { _, _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionTapped(second.id))
    #expect(store.state.sessionDetail?.session?.id == second.id)
    #expect(store.state.sessionDetail?.isVisible == true, "the same screen is still showing")

    // Its run finishes while the reader watches.
    second.updatedAt = Date(timeIntervalSince1970: 30)
    second.idleMilliseconds = 3_000
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [first, second], activeSessionIDs: [])))
    #expect(!store.state.isUnread(store.state.sessions.first { $0.id == second.id }!))
    await store.skipInFlightEffects()
  }

  @Test func failedDeletionLeavesAReaderWhoMovedOnWhereTheyAre() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(id: "ses_restore", title: "Restore me", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 20))
    let other = OpenCodeSession(id: "ses_other", title: "Other", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10))
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session, other], activeSessionIDs: []))
    state.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = session.id }
    state.transcriptCache[other.id] = [.userText(id: "m2", text: "Other")]
    let gate = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.deleteSession = { _, _ throws(OpenCodeClientError) in
        for await _ in gate.stream { break }
        throw OpenCodeClientError(message: "Offline")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.deleteSessionTapped(session.id))
    await store.send(.deleteSessionConfirmed)
    await store.send(.sessionTapped(other.id))
    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(\.deleteSessionResponse)
    #expect(store.state.sessions == [session, other])
    #expect(store.state.sessionDetail?.session == other)
    #expect(store.state.lastViewedSessionIDs[server.persistenceID] == other.id)
    await store.receive(.clearDeletionError)
    await store.finish()
  }

  @Test func openAndPinnedSessionsSurviveFallingOffTheSnapshotPage() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let open = OpenCodeSession(id: "ses_open", title: "Open", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10))
    let pinned = OpenCodeSession(id: "ses_pinned", title: "Pinned", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 20))
    let forgotten = OpenCodeSession(id: "ses_old", title: "Old", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 30))
    let newest = OpenCodeSession(id: "ses_new", title: "New", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 40))
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [open, pinned, forgotten], activeSessionIDs: []))
    state.sessionDetail = SessionFeature.State(server: server, session: open, cachedItems: [])
    state.$pinnedSessionKeys.withLock { $0 = [state.sessionKey(pinned.id)] }
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // The newest-50 page now starts with sessions created since; the three
    // we knew have all fallen off it.
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [newest], activeSessionIDs: [])))
    #expect(store.state.sessionDetail?.session == open)
    #expect(store.state.sessions.map(\.id) == [newest.id, open.id, pinned.id])
    #expect(store.state.pinnedSessions == [pinned])
    #expect(store.state.recentSessions.map(\.id) == [newest.id, open.id])

    // A real deletion still lands through its event.
    await store.send(.serverEvent(.sessionDeleted(sessionID: pinned.id)))
    #expect(store.state.pinnedSessions.isEmpty)
    await store.send(.serverEvent(.sessionDeleted(sessionID: open.id)))
    #expect(store.state.sessionDetail?.isDraft == true)
    await store.skipInFlightEffects()
  }

  @Test func deletingOpenSessionReturnsToDraftAndStaleSnapshotCannotResurrectIt() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(id: "ses_open", title: "Open", projectID: "p", directory: "/project", updatedAt: .now)
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: [])
    var state = HomeFeature.State(server: server, snapshot: snapshot)
    state.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = session.id }
    let gate = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.deleteSession = { _, _ in for await _ in gate.stream { break } }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.deleteSessionTapped(session.id))
    await store.send(.deleteSessionConfirmed)
    #expect(store.state.sessionDetail?.isDraft == true)
    await store.send(.snapshotRefreshed(snapshot))
    #expect(store.state.sessions.isEmpty)
    #expect(store.state.recentlyDeletedIDs == [session.id])
    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(\.deleteSessionResponse)
    #expect(store.state.lastViewedSessionIDs[server.persistenceID] == nil)
    await store.finish()
  }

  @Test
  func idleSnapshotRevalidatesOpenTranscriptEvenWhenAlreadyViewed() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(id: "ses_resume", title: "Resume", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10), idleMilliseconds: 2000, viewedMilliseconds: 2000)
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: [])
    let old: [OpenCodeTranscriptItem] = [.userText(id: "m1", text: "Hello")]
    let latest = old + [.assistantMarkdown(id: "m2", blocks: OpenCodeMarkdownBlock.blocks(from: "Finished while away"))]
    var state = HomeFeature.State(server: server, snapshot: snapshot)
    state.sessionDetail = SessionFeature.State(server: server, session: session)
    state.sessionDetail?.items = old
    state.sessionDetail?.isLoading = false
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in latest }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.snapshotRefreshed(snapshot))
    await store.receive(\.sessionDetail.refreshResponse)
    #expect(store.state.sessionDetail?.items == latest)
    await store.finish()
  }

  @Test
  func serverViewedWatermarkWinsOverLegacyReadDatesAndDoesNotCoverNewerIdle() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(id: "ses_view", title: "Viewed", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10), idleMilliseconds: 2000, viewedMilliseconds: 1000)
    let state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    let store = TestStore(initialState: state) { HomeFeature() }
    defer { store.state.$manuallyUnreadSessionKeys.withLock { $0 = [] } }
    #expect(store.state.isUnread(session))
    await store.send(.viewAcknowledged(sessionID: session.id, idle: 1500)) {
      $0.sessions[0].viewedMilliseconds = 1500
    }
    #expect(store.state.isUnread(store.state.sessions[0]))
    await store.send(.viewAcknowledged(sessionID: session.id, idle: 2000)) {
      $0.sessions[0].viewedMilliseconds = 2000
    }
    #expect(!store.state.isUnread(store.state.sessions[0]))
    await store.send(.markUnread(session.id)) {
      $0.$sessionReadDates.withLock { $0[state.sessionKey(session.id)] = session.updatedAt.addingTimeInterval(-1) }
      $0.$manuallyUnreadSessionKeys.withLock { _ = $0.insert(state.sessionKey(session.id)) }
    }
    #expect(store.state.isUnread(store.state.sessions[0]))
  }

  @Test
  func staleSnapshotAndFailedReceiptDoNotResurrectOpenedUnreadSession() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(
      id: "ses_stale", title: "Stale", projectID: "p", directory: "/project",
      updatedAt: Date(timeIntervalSince1970: 10), idleMilliseconds: 2_000, viewedMilliseconds: 1_000
    )
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: [])
    var state = HomeFeature.State(server: server, snapshot: snapshot)
    state.transcriptCache[session.id] = []
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionTapped(session.id))
    #expect(store.state.sessions[0].viewedMilliseconds == 2_000)
    await store.send(.snapshotRefreshed(snapshot))
    #expect(store.state.sessions[0].viewedMilliseconds == 2_000)
    #expect(store.state.indicator(for: store.state.sessions[0]) == .none)
    await store.skipInFlightEffects()
  }

  @Test
  func visibleRunningSessionStaysReadWhenItsIdleWatermarkArrives() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let running = OpenCodeSession(
      id: "ses_running", title: "Running", projectID: "p", directory: "/project",
      updatedAt: Date(timeIntervalSince1970: 10)
    )
    let idle = OpenCodeSession(
      id: running.id, title: running.title, projectID: running.projectID, directory: running.directory,
      updatedAt: Date(timeIntervalSince1970: 20), idleMilliseconds: 3_000
    )
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [running], activeSessionIDs: [running.id])
    )
    state.transcriptCache[running.id] = []
    state.sessionDetail = SessionFeature.State(server: server, session: running, cachedItems: [], isRunning: true)
    state.sessionDetail?.isVisible = true
    state.sessionDetail?.hasRenderedFirstContentFrame = true
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in idle }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.viewSession = { _, _, watermark in #expect(watermark == 3_000) }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [idle], activeSessionIDs: [])))
    #expect(store.state.sessions[0].viewedMilliseconds == 3_000)
    #expect(store.state.indicator(for: store.state.sessions[0]) == .none)
    await store.receive(\.sessionDetail.viewAcknowledged)
    #expect(store.state.sessions[0].viewedMilliseconds == 3_000)
    await store.skipInFlightEffects()
  }

  @Test
  func tappingSessionOpensDetailAndLoadsTranscript() async {
    let server = testServer
    let session = testSession()
    let items: [OpenCodeTranscriptItem] = [
      .userText(id: "m1", text: "hello"),
      .assistantMarkdown(id: "m2-0", blocks: OpenCodeMarkdownBlock.blocks(from: "hi")),
    ]
    let gate = AsyncStream<Void>.makeStream()
    let requests = LockIsolated(0)
    let store = TestStore(
      initialState: HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: [])
      )
    ) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, _, _ in
        requests.withValue { $0 += 1 }
        for await _ in gate.stream { break }
        return items
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in OpenCodePendingRequests(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionTapped("ses_1"))
    await store.receive(.sessionNavigationReady("ses_1")) {
      $0.sessionDetail = SessionFeature.State(
        server: server,
        session: session,
        initialTranscriptRequestIsExternal: true,
        navigationID: 2
      )
      $0.detailGeneration = 2
    }
    await store.send(.sessionDetail(.presented(.task)))
    #expect(requests.value == 1)
    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(.selectedTranscriptResponse(sessionID: "ses_1", .success(items))) {
      $0.transcriptCache["ses_1"] = items
    }
    await store.receive(.sessionDetail(.presented(.transcriptResponse(sessionID: "ses_1", .success(items))))) {
      $0.sessionDetail?.initialTranscriptRequestIsExternal = false
      $0.sessionDetail?.initialTranscriptIsFresh = true
      $0.sessionDetail?.isLoading = false
      $0.sessionDetail?.items = items
    }
    #expect(requests.value == 1, "Session task must join the tap-time load instead of issuing a duplicate")
  }

  @Test
  func draftOpenedBeforeTheFirstSnapshotLearnsItsProjects() async {
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let recent = OpenCodeProject(id: "proj_recent", name: "recent", directory: "/tmp/recent")
    let other = OpenCodeProject(id: "proj_other", name: "other", directory: "/tmp/other")
    let session = OpenCodeSession(id: "ses_1", title: "Latest work", projectID: "proj_recent", directory: "/tmp/recent", updatedAt: Date(timeIntervalSince1970: 1_000))
    // Cold launch with nothing cached: Home starts empty and opens a draft.
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    state.connectionStatus = .reconnecting
    #expect(state.sessionDetail?.isDraft == true)
    #expect(state.sessionDetail?.projects.isEmpty == true)
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(.init(projects: [other, recent], sessions: [session], activeSessionIDs: [])))
    #expect(store.state.sessionDetail?.isDraft == true)
    #expect(store.state.sessionDetail?.projects == [recent, other])
    #expect(store.state.sessionDetail?.draftProject == recent)
    await store.skipInFlightEffects()
  }

  /// A recording follows the screen. Switching sessions mid-hold keeps it
  /// running, locked (so the finger lifting later sends nothing), with the
  /// same words; Send sends it into the session now on screen. What was
  /// typed beside it stays in the first session's composer.
  @Test
  func switchingSessionsCarriesTheRecordingAndSendsItThere() async {
    struct Sent: Equatable { var sessionID: String; var text: String }
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let first = OpenCodeSession(id: "ses_first", title: "First", projectID: "p", directory: "/work", updatedAt: Date(timeIntervalSince1970: 2_000))
    let second = OpenCodeSession(id: "ses_second", title: "Second", projectID: "p", directory: "/work", updatedAt: Date(timeIntervalSince1970: 1_000))
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [first, second], activeSessionIDs: []))
    state.transcriptCache[first.id] = []
    state.transcriptCache[second.id] = []
    state.sessionDetail = state.makeDetail(for: first, cachedItems: [])
    state.sessionDetail?.draft = "Typed in first"
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let sent = LockIsolated<[Sent]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 3_000)
      $0.uuid = .incrementing
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, sessionID, text, _, _, _, _ in
        sent.withValue { $0.append(Sent(sessionID: sessionID, text: text)) }
      }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, id in id == first.id ? first : second }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        feed.yield("first words and more, sent")
        feed.finish()
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDetail(.presented(.micPressBegan)))
    await store.receive(.sessionDetail(.presented(.dictationReady)))
    feed.yield("first words")
    await store.receive(.sessionDetail(.presented(.dictationUpdated("first words"))))
    #expect(store.state.sessionDetail?.dictationHold?.text == "Typed in first first words")
    let navigationID = store.state.sessionDetail?.navigationID

    // Still holding: the drawer, Catch Up, or the voice agent moves the screen.
    await store.send(.sessionTapped(second.id))
    #expect(store.state.sessionDetail?.session == second)
    #expect(store.state.sessionDetail?.navigationID == navigationID, "the recording's effect lives on")
    #expect(store.state.sessionDetail?.isDictating == true)
    #expect(store.state.sessionDetail?.dictationHold?.isLocked == true)
    #expect(store.state.sessionDetail?.dictationHold?.text == "first words")
    #expect(store.state.sharedDrafts[.session(first.id)]?.text == "Typed in first")

    feed.yield("first words and more")
    await store.receive(.sessionDetail(.presented(.dictationUpdated("first words and more"))))
    #expect(store.state.sessionDetail?.dictationHold?.text == "first words and more")
    await store.send(.sessionDetail(.presented(.micPressReleased)))
    #expect(sent.value.isEmpty, "the finger lifting after the switch sends nothing")

    await store.send(.sessionDetail(.presented(.dictationSendTapped)))
    for _ in 0..<200 where sent.value.isEmpty { await Task.yield() }
    #expect(sent.value == [Sent(sessionID: second.id, text: "first words and more, sent")])

    // The first session's typed text is waiting in its composer.
    await store.send(.sessionTapped(first.id))
    #expect(store.state.sessionDetail?.draft == "Typed in first")
    await store.skipInFlightEffects()
  }

  @Test
  func newSessionOpensDraftWithMostRecentProject() async {
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let recent = OpenCodeProject(id: "proj_recent", name: "recent", directory: "/tmp/recent")
    let other = OpenCodeProject(id: "proj_other", name: "other", directory: "/tmp/other")
    let session = OpenCodeSession(
      id: "ses_1",
      title: "Latest work",
      projectID: "proj_recent",
      directory: "/tmp/recent",
      updatedAt: Date(timeIntervalSince1970: 1_000)
    )
    let created = OpenCodeSession(
      id: "ses_new",
      title: "Untitled session",
      projectID: "proj_recent",
      directory: "/tmp/recent",
      updatedAt: Date(timeIntervalSince1970: 2_000)
    )
    let store = TestStore(
      initialState: HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(projects: [other, recent], sessions: [session], activeSessionIDs: [])
      )
    ) {
      HomeFeature()
    } withDependencies: {
      $0.openCodeClient.familyPendingRequests = { _, _, _ in OpenCodePendingRequests(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    #expect(store.state.projectsByRecency == [recent, other])

    await store.send(.newSessionTapped) {
      $0.sessionDetail = SessionFeature.State(
        server: server,
        draftProject: recent,
        projects: [recent, other],
        navigationID: 2
      )
      $0.detailGeneration = 2
    }
    await store.send(.sessionDetail(.presented(.sessionCreated(created)))) {
      $0.sessions = [created, session]
      $0.sessionDetail?.session = created
      $0.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = created.id }
    }
    #expect(store.state.cachedHomeSnapshot == CachedHomeSnapshot(
      serverID: server.persistenceID, snapshot: .init(projects: [other, recent], sessions: [created, session], activeSessionIDs: []),
      capturedAt: Date(timeIntervalSince1970: 0)
    ))
  }

  @Test
  func reopeningSessionStartsFromCachedTranscript() async {
    let server = testServer
    let session = testSession()
    let items: [OpenCodeTranscriptItem] = [.userText(id: "m1", text: "hello")]
    var initialState = HomeFeature.State(
      server: server,
      snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: [])
    )
    initialState.transcriptCache["ses_1"] = items

    let store = TestStore(initialState: initialState) {
      HomeFeature()
    }

    await store.send(.sessionTapped("ses_1")) {
      let key = $0.sessionKey("ses_1")
      $0.$sessionReadDates.withLock { $0[key] = session.updatedAt }
      $0.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = session.id }
      $0.detailGeneration = 2
      $0.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: items, navigationID: 2)
      $0.sessionDetail?.newMessagesBaseline = ["m1"]
    }
    #expect(store.state.sessionDetail?.isLoading == false)
    #expect(store.state.sessionDetail?.items == items)
  }

  @Test
  func serverEventsDriveActivityTitlesAndDeletes() async {
    let server = testServer
    let session = testSession()
    let refreshed = OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: [])
    let capturedAt = Date(timeIntervalSince1970: 0)
    var state = HomeFeature.State(
      server: server,
      snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: [])
    )
    // Already cached, so the snapshot schedules no prefetch (covered elsewhere).
    state.transcriptCache[session.id] = [.userText(id: "m1", text: "cached")]
    let store = TestStore(initialState: state) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeSnapshot = { _ in refreshed }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }

    // A run's start and end are persisted, so a quick relaunch shows them.
    await store.send(.serverEvent(.executionStarted(sessionID: "ses_1"))) {
      $0.activeSessionIDs = ["ses_1"]
      $0.runChangesDuringRefresh = ["ses_1": true]
      $0.$cachedHomeSnapshots.withLock {
        $0[server.persistenceID] = .init(
          serverID: server.persistenceID, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: ["ses_1"]),
          capturedAt: capturedAt
        )
      }
    }
    var renamed = session
    renamed.title = "Login fixed"
    let renamedCache = CachedHomeSnapshot(
      serverID: server.persistenceID, snapshot: .init(projects: [], sessions: [renamed], activeSessionIDs: [session.id]),
      capturedAt: capturedAt
    )
    await store.send(.serverEvent(.sessionRenamed(sessionID: "ses_1", title: "Login fixed"))) {
      $0.sessions[0].title = "Login fixed"
      $0.$cachedHomeSnapshots.withLock { $0[server.persistenceID] = renamedCache }
    }
    #expect(store.state.cachedHomeSnapshot == renamedCache)
    await store.send(.serverEvent(.executionEnded(sessionID: "ses_1"))) {
      $0.activeSessionIDs = []
      // Re-applied over the snapshot the end requests.
      $0.runChangesDuringRefresh = ["ses_1": false]
      $0.$cachedHomeSnapshots.withLock {
        $0[server.persistenceID] = .init(
          serverID: server.persistenceID, snapshot: .init(projects: [], sessions: [renamed], activeSessionIDs: []),
          capturedAt: capturedAt
        )
      }
    }
    await store.receive(\.snapshotRefreshed) {
      let key = $0.sessionKey(session.id)
      $0.noticeReadiness = .listed
      $0.sessions = refreshed.sessions
      $0.activeSessionIDs = refreshed.activeSessionIDs
      $0.runChangesDuringRefresh = [:]
      $0.$sessionReadDates.withLock { $0[key] = session.updatedAt }
      $0.$initializedInboxServerIDs.withLock { $0 = [server.persistenceID] }
      $0.$cachedHomeSnapshots.withLock {
        $0[server.persistenceID] = .init(serverID: server.persistenceID, snapshot: refreshed, capturedAt: capturedAt)
      }
    }
    @Shared(.savedServer) var savedServer
    @Shared(.savedServers) var savedServers
    // A snapshot never rewrites the saved server: only pairing, adding,
    // editing or switching does.
    #expect(savedServer == nil)
    #expect(savedServers.isEmpty)
    await store.receive(.attentionRefreshed([])) {
      $0.noticeReadiness = .settled
    }
    let deletedCache = CachedHomeSnapshot(
      serverID: server.persistenceID, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []),
      capturedAt: capturedAt
    )
    await store.send(.serverEvent(.sessionDeleted(sessionID: "ses_1"))) {
      let key = $0.sessionKey(session.id)
      $0.sessions = []
      $0.activeSessionIDs = []
      $0.transcriptCache = [:]
      $0.$sessionReadDates.withLock { $0[key] = nil }
      $0.$cachedHomeSnapshots.withLock { $0[server.persistenceID] = deletedCache }
    }
    #expect(store.state.cachedHomeSnapshot == deletedCache)
  }

  @Test func alternateAddressPropagatesIntoSelectedSession() async {
    let primary = OpenCodeServer(url: "http://primary.test", username: "opencode", password: "pw", alternateURLs: ["http://alternate.test"])
    let alternate = primary.at(url: "http://alternate.test")
    let session = OpenCodeSession(id: "ses_1", title: "Selected", projectID: "p", directory: "/project", updatedAt: .now)
    var state = HomeFeature.State(server: primary, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.sessionDetail = SessionFeature.State(server: primary, session: session, cachedItems: [])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverConnected(alternate))
    await store.receive(.sessionDetail(.presented(.eventStreamConnected(alternate))))
    #expect(store.state.server == alternate)
    #expect(store.state.sessionDetail?.server == alternate)
    await store.skipInFlightEffects()
  }

  @Test func unauthorizedEventStreamPausesWithCredentialError() async {
    let server = OpenCodeServer(url: "http://server.test", username: "opencode", password: "wrong")
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    state.connectionStatus = .reconnecting
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.homeSnapshot = { _ in .init(projects: [], sessions: [], activeSessionIDs: []) }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let error = OpenCodeClientError(message: "The server rejected these credentials.", statusCode: 401)

    await store.send(.eventStreamFailed(error)) {
      $0.connectionStatus = .disconnected
      $0.connectionErrorMessage = error.message
      $0.credentialsRejected = true
    }
    await store.send(.retryConnectionTapped)
    await store.skipInFlightEffects()
  }

  @Test(arguments: [false, true])
  func offlineHomeOpensCachedSessionsAndOnlyAnOutageBlocksNewSessions(isReconnecting: Bool) async {
    let server = OpenCodeServer(url: "https://saved.example", username: "kit", password: "secret")
    let session = OpenCodeSession(
      id: "ses_cached", title: "Cached work", projectID: "proj_cached", directory: "/work",
      updatedAt: Date(timeIntervalSince1970: 1_000)
    )
    // Other tests remember this session for this server; start from a draft.
    @Shared(.lastViewedSessionIDs) var lastViewed: [String: String]
    $lastViewed.withLock { $0[server.persistenceID] = nil }
    var state = HomeFeature.State(
      server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: [session.id])
    )
    state.connectionStatus = isReconnecting ? .reconnecting : .disconnected
    let items: [OpenCodeTranscriptItem] = [.userText(id: "m_cached", text: "Cached message")]
    state.transcriptCache[session.id] = items
    let store = TestStore(initialState: state) { HomeFeature() }

    await store.send(.sessionTapped(session.id)) {
      let key = $0.sessionKey(session.id)
      $0.detailGeneration = 2
      $0.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: items, isRunning: true, navigationID: 2)
      $0.sessionDetail?.newMessagesBaseline = ["m_cached"]; $0.sessionDetail?.requestsConnectionIsAvailable = false
      $0.$sessionReadDates.withLock { $0[key] = session.updatedAt }
      $0.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = session.id }
    }
    #expect(store.state.sessionDetail?.items == items)
    #expect(store.state.sessionDetail?.isLoading == false)
    // A retrying connection still allows a draft (first send reports any
    // failure); a confirmed outage keeps the cached detail in place.
    if isReconnecting {
      await store.send(.newSessionTapped) {
        $0.rememberSession()
        $0.detailGeneration = 3
        $0.sessionDetail = SessionFeature.State(server: server, draftProject: nil, projects: [], navigationID: 3); $0.sessionDetail?.requestsConnectionIsAvailable = false
      }
    } else {
      await store.send(.newSessionTapped)
    }
    #expect(store.state.sessionDetail?.isDraft == isReconnecting)
    #expect(store.state.sessions == [session])
    #expect(store.state.indicator(for: session) == .none, "A cached launch has no live stream to trust")
    await store.finish()
  }

  @Test
  func pinningAndReadStateAreLocalReversibleChoices() async {
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let first = OpenCodeSession(id: "ses_1", title: "First", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    let second = OpenCodeSession(id: "ses_2", title: "Second", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    let state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [first, second], activeSessionIDs: [])
    )
    state.$sessionReadDates.withLock {
      $0[state.sessionKey(first.id)] = first.updatedAt
      $0[state.sessionKey(second.id)] = second.updatedAt
    }
    let store = TestStore(initialState: state) { HomeFeature() }

    await store.send(.togglePin(second.id)) {
      let key = $0.sessionKey(second.id)
      $0.$pinnedSessionKeys.withLock { $0 = [key] }
    }
    #expect(store.state.pinnedSessions == [second])
    await store.send(.togglePin(second.id)) { $0.$pinnedSessionKeys.withLock { $0 = [] } }
    #expect(Set(store.state.visibleSessions.map(\.id)) == [first.id, second.id])
    await store.send(.markUnread(first.id)) {
      let key = $0.sessionKey(first.id)
      $0.$sessionReadDates.withLock { $0[key] = first.updatedAt.addingTimeInterval(-1) }
    }
    #expect(unreadIDs(store.state) == [first.id])
    await store.send(.markRead(first.id)) {
      let key = $0.sessionKey(first.id)
      $0.$sessionReadDates.withLock { $0[key] = first.updatedAt }
    }
  }

  @Test
  func indicatorsPrioritizeAttentionThenRunningThenUnread() {
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let session = OpenCodeSession(
      id: "ses_1",
      title: "Work",
      projectID: "proj_1",
      directory: "/tmp/demo",
      updatedAt: Date(timeIntervalSince1970: 2_000)
    )
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [session], activeSessionIDs: [])
    )
    state.$sessionReadDates.withLock { $0[state.sessionKey(session.id)] = Date(timeIntervalSince1970: 1_000) }
    #expect(state.indicator(for: session) == .unread)
    state.activeSessionIDs = [session.id]
    #expect(state.indicator(for: session) == .running)
    state.attentionSessionIDs = [session.id]
    #expect(state.indicator(for: session) == .attention)
  }

  @Test
  func runningAndUnreadSessionsRemainInRecents() {
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let running = OpenCodeSession(id: "ses_running", title: "Running", projectID: "proj", directory: "/tmp/demo", updatedAt: .now)
    let recent = OpenCodeSession(id: "ses_recent", title: "Recent", projectID: "proj", directory: "/tmp/demo", updatedAt: .now)
    let state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [running, recent], activeSessionIDs: [running.id])
    )
    state.$sessionReadDates.withLock {
      $0[state.sessionKey(running.id)] = running.updatedAt
      $0[state.sessionKey(recent.id)] = recent.updatedAt
    }

    #expect(Set(state.recentSessions.map(\.id)) == [running.id, recent.id])
    state.$manuallyUnreadSessionKeys.withLock { _ = $0.insert(state.sessionKey(recent.id)) }
    defer { state.$manuallyUnreadSessionKeys.withLock { $0 = [] } }
    #expect(Set(state.recentSessions.map(\.id)) == [running.id, recent.id])
  }

  @Test
  func pinnedChatStaysPinnedWhileItNeedsInput() async {
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let session = OpenCodeSession(id: "chat", title: "Chat", projectID: "p", directory: "/project", updatedAt: .now)
    let state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [session], activeSessionIDs: [])
    )
    let store = TestStore(initialState: state) { HomeFeature() }
    defer { store.state.$pinnedSessionKeys.withLock { $0 = [] } }
    await store.send(.togglePin(session.id)) {
      $0.$pinnedSessionKeys.withLock { $0 = [state.sessionKey(session.id)] }
    }
    await store.send(.attentionRefreshed([session.id])) { $0.attentionSessionIDs = [session.id] }
    #expect(store.state.pinnedSessions == [session])
    #expect(store.state.recentSessions.isEmpty)
    #expect(store.state.isPinned(session.id))
    await store.send(.attentionRefreshed([])) { $0.attentionSessionIDs = [] }
    #expect(store.state.pinnedSessions == [session])
    #expect(store.state.recentSessions.isEmpty)
  }

  @Test
  func attentionEventsReconcileFromAuthoritativePendingRequests() async {
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let session = OpenCodeSession(id: "ses_1", title: "Work", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    let store = TestStore(initialState: HomeFeature.State(
      server: server,
      snapshot: .init(projects: [.init(id: "proj_1", name: "demo", directory: "/tmp/demo")], sessions: [session], activeSessionIDs: [])
    )) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [session.id] }
    }

    await store.send(.serverEvent(.attentionChanged(askedSessionID: session.id))) {
      $0.attentionSessionIDs = [session.id]
    }
    await store.receive(.attentionRefreshed([session.id]))
    // Unknown (child) owners and settlements wait for the authoritative refetch.
    await store.send(.serverEvent(.attentionChanged(askedSessionID: "ses_child_unknown")))
    await store.receive(.attentionRefreshed([session.id]))
    await store.send(.serverEvent(.attentionChanged(askedSessionID: nil)))
    await store.receive(.attentionRefreshed([session.id]))
  }

  @Test
  func requestSettledElsewhereRefreshesTheOpenSessionWithoutWaitingForItsPoll() async {
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let session = OpenCodeSession(id: "ses_1", title: "Work", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    let fetches = LockIsolated(0)
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in
        fetches.withValue { $0 += 1 }
        return .init(permissions: [])
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.attentionChanged(askedSessionID: nil)))
    await store.receive(.sessionDetail(.presented(.requestsChanged)))
    await store.receive(\.sessionDetail.pendingRequestsResponse)
    #expect(fetches.value == 1)
  }

  @Test func persistSnapshotSkipsUnchangedWriteAndSettingsActionsUpdateSharedState() async {
    let server = testServer
    let session = testSession()
    let capturedAt = Date(timeIntervalSince1970: 0)
    var state = HomeFeature.State(
      server: server,
      snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: [])
    )
    state.persistSnapshot(at: capturedAt)

    let developerChanges = LockIsolated<[Bool]>([])
    let enabledChanges = LockIsolated<[Bool]>([])
    var diagnosticsClient = DiagnosticsClient.testValue
    diagnosticsClient.isEnabled = { enabledChanges.value.last ?? false }
    diagnosticsClient.setEnabled = { enabled in enabledChanges.withValue { $0.append(enabled) } }
    diagnosticsClient.developerModeChanged = { on in developerChanges.withValue { $0.append(on) } }
    let touchProbeChanges = LockIsolated<[Bool]>([])
    diagnosticsClient.setTouchProbeEnabled = { on in touchProbeChanges.withValue { $0.append(on) } }

    let store = TestStore(initialState: state) {
      HomeFeature()
    } withDependencies: {
      $0.homeSnapshotDate = .constant(capturedAt)
      $0.diagnostics = diagnosticsClient
    }

    // Persisting when the cached snapshot already matches produces no @Shared write.
    await store.send(.serverEvent(.sessionRenamed(sessionID: session.id, title: session.title)))

    @Shared(.sidebarShown) var sidebarShown = true
    @Shared(.inAppNoticeMode) var noticeMode: InAppNoticeMode
    @Shared(.voiceModeEnabled) var voiceModeEnabled = false
    @Shared(.raiseToTalk) var raiseToTalk = false
    @Shared(.voiceEngine) var voiceEngine = .gptLive
    @Shared(.callVoice) var callVoice = .default
    @Shared(.openAIAPIKey) var openAIAPIKey: String?
    @Shared(.xaiAPIKey) var xaiAPIKey: String?
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedFingerprint: String?
    @Shared(.developerMode) var developerMode = false
    @Shared(.voiceDemoMode) var demoMode = false
    @Shared(.touchProbe) var touchProbe = false
    defer {
      $sidebarShown.withLock { $0 = true }
      $noticeMode.withLock { $0 = .off }
      $voiceModeEnabled.withLock { $0 = false }
      $raiseToTalk.withLock { $0 = false }
      $voiceEngine.withLock { $0 = .gptLive }
      $callVoice.withLock { $0 = .default }
      $openAIAPIKey.withLock { $0 = nil }
      $xaiAPIKey.withLock { $0 = nil }
      $verifiedFingerprint.withLock { $0 = nil }
      $developerMode.withLock { $0 = false }
      $demoMode.withLock { $0 = false }
      $touchProbe.withLock { $0 = false }
    }

    await store.send(.settings(.sidebarToggled)) { $0.$isSidebarShown.withLock { $0 = false } }
    #expect(!sidebarShown)
    await store.send(.settings(.inAppNoticeModeChanged(.all)))
    #expect(noticeMode == .all)
    await store.send(.settings(.voiceModeEnabledChanged(true))) { $0.voicePreferences.$enabled.withLock { $0 = true } }
    #expect(voiceModeEnabled)
    await store.send(.settings(.raiseToTalkChanged(true)))
    #expect(raiseToTalk)
    await store.send(.settings(.voiceEngineChanged(.realtime))) { $0.voicePreferences.$engine.withLock { $0 = .realtime } }
    #expect(voiceEngine == .realtime)
    await store.send(.settings(.callVoiceChanged(.cedar)))
    #expect(callVoice == .cedar)
    await store.send(.settings(.openAIAPIKeyChanged("sk-test"))) { $0.voicePreferences.$openAIKey.withLock { $0 = "sk-test" } }
    #expect(openAIAPIKey == "sk-test")
    await store.send(.settings(.xaiAPIKeyChanged("xai-test"))) { $0.voicePreferences.$xaiKey.withLock { $0 = "xai-test" } }
    #expect(xaiAPIKey == "xai-test")
    #expect(openAIAPIKey == "sk-test", "Each provider keeps its own key")
    await store.send(.settings(.verifiedVoiceKeyFingerprintChanged("fp-1")))
    #expect(verifiedFingerprint == "fp-1")
    await store.send(.settings(.developerModeChanged(true)))
    #expect(developerMode)
    #expect(developerChanges.value == [true])
    #expect(enabledChanges.value == [true])
    await store.send(.settings(.voiceDemoModeChanged(true)))
    #expect(demoMode)
    await store.send(.settings(.touchProbeChanged(true)))
    #expect(touchProbe)
    await store.send(.settings(.touchProbeChanged(false)))
    #expect(!touchProbe)
    #expect(touchProbeChanges.value == [true, false])
  }
}

private func unreadIDs(_ state: HomeFeature.State) -> Set<String> {
  Set(state.sessions.filter(state.isUnread).map(\.id))
}
