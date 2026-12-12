import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

nonisolated private let server = OpenCodeServer(url: "https://saved.example", username: "kit", password: "test")
nonisolated private let otherServer = OpenCodeServer(url: "https://other.example", username: "kit", password: "test")
nonisolated private let serverKey = SessionDirectory.serverKey(for: server.persistenceID)
nonisolated private let project = OpenCodeProject(id: "prj_app", name: "app", directory: "/work/app")
nonisolated private let docs = OpenCodeProject(id: "prj_docs", name: "docs", directory: "/work/docs")
nonisolated private let older = OpenCodeSession(id: "ses_older", title: "Older work", projectID: "prj_docs", directory: "/work/docs", updatedAt: Date(timeIntervalSince1970: 100))
nonisolated private let newer = OpenCodeSession(id: "ses_newer", title: "Fix login", projectID: "prj_app", directory: "/work/app", updatedAt: Date(timeIntervalSince1970: 300))
nonisolated private let loose = OpenCodeSession(id: "ses_loose", title: "Scratch", projectID: "global", directory: "/", updatedAt: Date(timeIntervalSince1970: 200))

nonisolated private func directoryServer(lastViewed: String? = "ses_older", pinned: [String] = []) -> SessionDirectory.Server {
  SessionDirectory.Server(
    key: serverKey,
    name: "saved.example",
    lastViewedSessionID: lastViewed,
    pinnedIDs: pinned,
    sessions: [
      .init(id: "ses_newer", title: "Fix login", projectID: "prj_app", projectName: "app"),
      .init(id: "ses_loose", title: "Scratch", projectID: "global", projectName: nil),
      .init(id: "ses_older", title: "Older work", projectID: "prj_docs", projectName: "docs"),
    ],
    projects: [.init(id: "prj_app", name: "app", directory: "/work/app"), .init(id: "prj_docs", name: "docs", directory: "/work/docs")]
  )
}

nonisolated private func directory(_ entry: SessionDirectory.Server = directoryServer()) -> SessionDirectory {
  var directory = SessionDirectory()
  directory.publish(entry)
  return directory
}

nonisolated private func hangingTranscript(
  _: OpenCodeServer,
  _: String,
  _: Int?
) async throws(OpenCodeClientError) -> [OpenCodeTranscriptItem] {
  let (stream, _) = AsyncStream<Void>.makeStream()
  for await _ in stream {}
  return []
}

@MainActor
struct SessionDirectoryTests {
  @Test
  func serverKeysAreShortStableAndHideTheAddress() {
    #expect(serverKey == SessionDirectory.serverKey(for: server.persistenceID))
    #expect(serverKey.count == 12)
    #expect(!serverKey.contains("saved"))
    #expect(serverKey != SessionDirectory.serverKey(for: otherServer.persistenceID))
  }

  @Test
  func scopedIDsRoundTrip() {
    let scoped = ScopedID(serverKey: serverKey, id: "ses_newer")
    #expect(ScopedID(scoped.rawValue) == scoped)
    #expect(ScopedID("no-colon") == nil)
    #expect(ScopedID(":ses_x") == nil)
  }

  @Test
  func writesAndLoadsFromTheAppGroupFile() throws {
    let url = FileManager.default.temporaryDirectory.appending(component: "system-sessions-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let written = directory()
    written.write(to: url)
    #expect(SessionDirectory.load(from: url) == written)
  }

  @Test
  func removingTheCurrentServerClearsIt() {
    var directory = directory()
    #expect(directory.removeServer(serverKey) != nil)
    #expect(directory.current == nil)
    #expect(directory.servers.isEmpty)
  }

  @Test
  func homeBuildsItsEntryFromTheListPinsAndLastViewed() {
    let child = OpenCodeSession(id: "ses_child", title: "Subagent", projectID: "prj_app", directory: "/work/app", updatedAt: .init(timeIntervalSince1970: 400), parentID: "ses_newer")
    let state = HomeFeature.State(server: server, snapshot: .init(projects: [project, docs], sessions: [older, newer, loose, child], activeSessionIDs: []))
    state.$pinnedSessionKeys.withLock { $0 = [state.sessionKey("ses_older"), "elsewhere|ses_newer"] }
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = "ses_loose" }
    defer {
      state.$pinnedSessionKeys.withLock { $0 = [] }
      state.$lastViewedSessionIDs.withLock { $0 = [:] }
    }

    let entry = state.systemPublication.directoryEntry
    #expect(entry.key == serverKey)
    // The server's name, as the drawer shows it: never an address.
    #expect(entry.name == "Saved")
    var unnamed = HomeFeature.State(server: OpenCodeServer(url: "http://192.168.1.20:4096", username: "kit", password: "test"), snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    unnamed.server.name = nil
    #expect(unnamed.systemPublication.directoryEntry.name == "Server 20")
    #expect(entry.sessions.map(\.id) == ["ses_newer", "ses_loose", "ses_older"])
    #expect(entry.sessions.map(\.projectName) == ["app", nil, "docs"])
    #expect(entry.pinnedIDs == ["ses_older"])
    #expect(entry.lastViewedSessionID == "ses_loose")
    #expect(entry.projects.map(\.id) == ["prj_app", "prj_docs"])
  }

  @Test
  func entryNeverCarriesMessageText() throws {
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [project], sessions: [newer], activeSessionIDs: []))
    state.transcriptCache[newer.id] = []
    let encoded = try JSONEncoder().encode(state.systemPublication.directoryEntry)
    let json = try #require(String(data: encoded, encoding: .utf8))
    #expect(!json.contains(server.password))
    #expect(!json.contains(server.url))
    let keys = Set(try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any]).keys)
    #expect(keys.isSubset(of: ["key", "name", "lastViewedSessionID", "pinnedIDs", "sessions", "projects"]))
  }
}

@MainActor
struct SystemEntityQueryTests {
  @Test
  func suggestionsOfferTheChoicesThenPinnedThenRecents() {
    let suggested = directory(directoryServer(pinned: ["ses_older"])).suggestedSessionEntities()
    #expect(suggested.map(\.id) == [
      SessionEntity.lastViewedID, SessionEntity.newSessionID,
      "\(serverKey):ses_older", "\(serverKey):ses_newer", "\(serverKey):ses_loose",
    ])
    #expect(suggested[0].title == "Last Viewed Session")
    #expect(suggested[0].detail == "Older work")
    #expect(suggested[1].detail == "app")
    #expect(suggested[2].detail == "docs")
  }

  @Test
  func lastViewedFallsBackToTheNewestSession() {
    #expect(SessionEntity.lastViewed(in: directoryServer(lastViewed: nil)).detail == "Fix login")
    #expect(SessionEntity.lastViewed(in: nil).detail == nil)
  }

  @Test
  func resolvesStoredIDsFromAnyServer() {
    var directory = directory()
    let otherKey = SessionDirectory.serverKey(for: otherServer.persistenceID)
    directory.publish(.init(key: otherKey, name: "other", pinnedIDs: [], sessions: [
      .init(id: "ses_remote", title: "Remote", projectID: "p", projectName: nil),
    ], projects: []))
    let resolved = directory.sessionEntities(for: ["\(serverKey):ses_newer", "\(otherKey):ses_remote", "\(serverKey):ses_gone", SessionEntity.newSessionID])
    #expect(resolved.map(\.title) == ["Fix login", "Remote", "New Session"])
  }

  @Test
  func searchMatchesTitlesAndProjectsOnTheCurrentServer() {
    let directory = directory()
    #expect(directory.sessionEntities(matching: "login").map(\.title) == ["Fix login"])
    #expect(directory.sessionEntities(matching: "docs").map(\.title) == ["Older work"])
    #expect(directory.sessionEntities(matching: "nothing").isEmpty)
    #expect(SessionDirectory().sessionEntities(matching: "login").isEmpty)
  }

  @Test
  func projectsResolveAndSearch() {
    let directory = directory()
    #expect(directory.projectEntities(matching: "").map(\.name) == ["app", "docs"])
    #expect(directory.projectEntities(matching: "do").map(\.name) == ["docs"])
    #expect(directory.projectEntities(for: ["\(serverKey):prj_docs"]).map(\.name) == ["docs"])
  }

  @Test
  func entitiesNameTheirActions() {
    #expect(SessionEntity.lastViewed(in: nil).action(startsCall: true) == SystemAction(destination: .lastViewed, startsCall: true))
    #expect(SessionEntity.newSession(in: nil).action() == SystemAction(destination: .draft(projectID: nil)))
    let session = SessionEntity(directoryServer().sessions[0], serverKey: serverKey)
    #expect(session.action() == SystemAction(serverKey: serverKey, destination: .session("ses_newer")))
    #expect(SessionEntity(id: "garbage", title: "", detail: nil).action() == nil)
  }

  @Test
  func spotlightIndexesOnlyTitlesAndProjects() {
    let attributes = SessionEntity(directoryServer().sessions[0], serverKey: serverKey).attributeSet
    #expect(attributes.title == "Fix login")
    #expect(attributes.contentDescription == "app")
    #expect(attributes.textContent == nil)
  }
}

@MainActor
struct SessionControlTests {
  @Test
  func aControlsChoiceBecomesItsAction() {
    #expect(SystemAction(controlTarget: nil, startsCall: true) == SystemAction(destination: .lastViewed, startsCall: true))
    #expect(SystemAction(controlTarget: SessionEntity.lastViewedID, startsCall: true) == SystemAction(destination: .lastViewed, startsCall: true))
    #expect(SystemAction(controlTarget: SessionEntity.newSessionID, startsCall: true) == SystemAction(destination: .draft(projectID: nil), startsCall: true))
    #expect(SystemAction(controlTarget: "\(serverKey):ses_older", startsCall: false) == SystemAction(serverKey: serverKey, destination: .session("ses_older")))
    // An ID that isn't a choice or a scoped session is Last Viewed Session.
    #expect(SystemAction(controlTarget: "garbage", startsCall: false) == SystemAction(destination: .lastViewed))
  }

  @Test
  func theControlsCopyKeepsPinsRecentsAndLastViewedButNoFolders() throws {
    let extra = (0..<60).map { index in
      SessionDirectory.Session(id: "ses_\(index)", title: "Work \(index)", projectID: "prj_app", projectName: "app")
    }
    var entry = directoryServer(lastViewed: "ses_older", pinned: ["ses_loose"])
    entry.sessions = extra + entry.sessions
    let copy = directory(entry).forControls
    let server = try #require(copy.current)
    #expect(server.sessions.count == SessionDirectory.maximumControlSessions + 2)
    #expect(server.pinned.map(\.id) == ["ses_loose"])
    #expect(server.lastViewed?.id == "ses_older")
    #expect(server.sessions.prefix(3).map(\.id) == ["ses_0", "ses_1", "ses_2"])
    #expect(server.projects.map(\.name) == ["app", "docs"])
    #expect(server.projects.allSatisfy { $0.directory.isEmpty })
    #expect(server.name.isEmpty)
    // The configuration's suggestions and stored choices still resolve.
    #expect(copy.suggestedSessionEntities().prefix(3).map(\.title) == ["Last Viewed Session", "New Session", "Scratch"])
    #expect(copy.sessionEntities(for: ["\(serverKey):ses_older"]).map(\.title) == ["Older work"])
    #expect(SessionEntity.newSession(in: server).detail == "app")
  }

  @Test
  func theControlsCopyRoundTripsThroughItsStore() {
    let store = ControlDirectoryStore.inMemory()
    #expect(store.load() == nil)
    store.save(directory().forControls)
    #expect(store.load() == directory().forControls)
  }

  @Test
  func aControlNamesItsChoiceAsItReadsNow() {
    let renamed = SessionEntity(id: "\(serverKey):ses_older", title: "Old title", detail: "docs")
    let value = SessionControlValue(renamed, in: directory())
    #expect(value.targetID == "\(serverKey):ses_older")
    #expect(value.title == "Older work")
    #expect(value.detail == "docs")

    // A session the directory no longer lists keeps the name it was chosen with.
    let gone = SessionEntity(id: "\(serverKey):ses_gone", title: "Deleted work", detail: nil)
    #expect(SessionControlValue(gone, in: directory()).title == "Deleted work")

    #expect(SessionControlValue(nil, in: directory()).title == "Last Viewed Session")
    #expect(SessionControlValue(nil, in: directory()).targetID == nil)
    #expect(SessionControlValue(.lastViewed(in: nil), in: SessionDirectory()).title == "Last Viewed Session")
    let new = SessionControlValue(.newSession(in: nil), in: SessionDirectory())
    #expect(new.title == "New Session")
    #expect(new.isNewSession)
  }

  @Test
  func controlIntentsPostTheirChoice() async throws {
    // `perform` posts to the shared inbox; read back what it posted.
    var actions = SystemActionInbox.shared.actions().makeAsyncIterator()
    _ = try await StartCallControlIntent(target: "\(serverKey):ses_newer").perform()
    #expect(await actions.next() == SystemAction(serverKey: serverKey, destination: .session("ses_newer"), startsCall: true, origin: .control))
    _ = try await StartCallControlIntent(target: nil).perform()
    #expect(await actions.next() == SystemAction(destination: .lastViewed, startsCall: true, origin: .control))
    _ = try await OpenSessionControlIntent(target: SessionEntity.newSessionID).perform()
    #expect(await actions.next() == SystemAction(destination: .draft(projectID: nil)))
    _ = try await NewSessionControlIntent().perform()
    #expect(await actions.next() == SystemAction(destination: .draft(projectID: nil)))
  }
}

@MainActor
struct SystemActionTests {
  @Test
  func linksOpenSessionsAndDrafts() throws {
    let url = try #require(URL(string: "opencode://session/ses_newer?server=\(serverKey)"))
    #expect(SystemAction(url: url) == SystemAction(serverKey: serverKey, destination: .session("ses_newer")))
    #expect(SystemAction(url: try #require(URL(string: "opencode://new-session?project=prj_app"))) == SystemAction(destination: .draft(projectID: "prj_app")))
    #expect(SystemAction(url: try #require(URL(string: "opencode://last-session"))) == SystemAction(destination: .lastViewed))
  }

  @Test
  func linksNeverStartCalls() throws {
    #expect(SystemAction(url: try #require(URL(string: "opencode://call"))) == nil)
    #expect(SystemAction(url: try #require(URL(string: "https://session/ses_x"))) == nil)
    #expect(SystemAction(url: try #require(URL(string: "opencode://session"))) == nil)
  }

  @Test
  func spotlightIdentifiersAreScopedSessions() {
    #expect(SystemAction(spotlightIdentifier: "\(serverKey):ses_newer") == SystemAction(serverKey: serverKey, destination: .session("ses_newer")))
    #expect(SystemAction(spotlightIdentifier: "ses_newer") == nil)
  }

  @Test
  func theInboxHoldsActionsUntilSomeoneListens() async {
    let inbox = SystemActionInbox()
    inbox.post(SystemAction(destination: .lastViewed, startsCall: true))
    var iterator = inbox.actions().makeAsyncIterator()
    #expect(await iterator.next() == SystemAction(destination: .lastViewed, startsCall: true))
    inbox.post(SystemAction(destination: .draft(projectID: nil)))
    #expect(await iterator.next() == SystemAction(destination: .draft(projectID: nil)))
  }

  @Test
  func aNewListenerReplacesTheOld() async {
    let inbox = SystemActionInbox()
    var first = inbox.actions().makeAsyncIterator()
    var second = inbox.actions().makeAsyncIterator()
    inbox.post(SystemAction(destination: .lastViewed))
    #expect(await first.next() == nil)
    #expect(await second.next() == SystemAction(destination: .lastViewed))
  }
}

@MainActor
struct QuickActionTests {
  @Test
  func recentSessionsFillTheFourSlots() {
    let items = SystemQuickAction.items(for: directoryServer(), voiceAvailable: false)
    #expect(items.map(\.kind) == [.openSession, .openSession, .openSession])
    #expect(items.map(\.title) == ["Fix login", "Scratch", "Older work"])
    #expect(items.map(\.subtitle) == ["app", nil, "docs"])
    #expect(items.count + SystemQuickAction.staticCount == SystemQuickAction.limit)
  }

  @Test
  func startCallTakesASlotWhenVoiceIsSetUp() {
    let items = SystemQuickAction.items(for: directoryServer(), voiceAvailable: true)
    #expect(items.map(\.kind) == [.startCall, .openSession, .openSession])
    #expect(items[0].title == "Start Call")
    #expect(items[0].subtitle == "Older work")
  }

  @Test
  func noServerNoDynamicItems() {
    #expect(SystemQuickAction.items(for: nil, voiceAvailable: true).isEmpty)
  }

  @Test
  func tappedItemsBecomeActions() {
    for item in SystemQuickAction.items(for: directoryServer(), voiceAvailable: true) {
      #expect(SystemQuickAction.action(type: item.kind.rawValue, userInfo: item.userInfo) == item.action)
    }
    #expect(SystemQuickAction.action(type: "ai.opencode.mobilecode.start-call", userInfo: ["server": serverKey])
      == SystemAction(serverKey: serverKey, destination: .lastViewed, startsCall: true, origin: .quickAction))
    // The static New Session item carries no user info.
    #expect(SystemQuickAction.action(type: "ai.opencode.mobilecode.new-session", userInfo: nil) == SystemAction(destination: .draft(projectID: nil)))
    #expect(SystemQuickAction.action(type: "ai.opencode.mobilecode.open-session", userInfo: nil) == nil)
    #expect(SystemQuickAction.action(type: "com.example.other", userInfo: nil) == nil)
  }
}

@MainActor
struct SystemPromptSenderTests {
  nonisolated private final class Sent: @unchecked Sendable {
    var prompts: [(sessionID: String, text: String, delivery: OpenCodeDelivery?)] = []
    var created: [String] = []
  }

  private func client(_ sent: Sent) -> OpenCodeClient {
    var client = OpenCodeClient.testValue
    client.sendDeliveredPrompt = { requested, sessionID, text, delivery in
      #expect(requested == server)
      sent.prompts.append((sessionID, text, delivery))
      return "msg_1"
    }
    client.createSession = { requested, directory, _ in
      #expect(requested == server)
      sent.created.append(directory)
      return OpenCodeSession(id: "ses_created", title: "New session", projectID: "prj_app", directory: directory, updatedAt: .now)
    }
    return client
  }

  @Test
  func sendsToAChosenSessionWithItsDelivery() async throws {
    let sent = Sent()
    let result = try await SystemPromptSender.send(" Ship it ", to: "\(serverKey):ses_newer", delivery: .queue, directory: directory(), servers: [otherServer, server], client: client(sent))
    #expect(sent.prompts.map(\.sessionID) == ["ses_newer"])
    #expect(sent.prompts.map(\.text) == ["Ship it"])
    #expect(sent.prompts.map(\.delivery) == [.queue])
    #expect(result.confirmation == "Queued for “Fix login”")
  }

  @Test
  func defaultsToTheLastViewedSession() async throws {
    let sent = Sent()
    let result = try await SystemPromptSender.send("Hi", to: nil, delivery: .steer, directory: directory(), servers: [server], client: client(sent))
    #expect(sent.prompts.map(\.sessionID) == ["ses_older"])
    #expect(result.confirmation == "Sent to “Older work”")
  }

  @Test
  func newSessionStartsInTheMostRecentProject() async throws {
    let sent = Sent()
    let result = try await SystemPromptSender.send("Hi", to: SessionEntity.newSessionID, delivery: .steer, directory: directory(), servers: [server], client: client(sent))
    #expect(sent.created == ["/work/app"])
    #expect(sent.prompts.map(\.sessionID) == ["ses_created"])
    #expect(result.confirmation == "Started a new session in app")
  }

  @Test
  func explainsWhatsMissing() async {
    let sent = Sent()
    await #expect(throws: SystemPromptSender.Failure.noServer) {
      try await SystemPromptSender.send("Hi", to: nil, delivery: .steer, directory: directory(), servers: [otherServer], client: client(sent))
    }
    await #expect(throws: SystemPromptSender.Failure.emptyMessage) {
      try await SystemPromptSender.send("  ", to: nil, delivery: .steer, directory: directory(), servers: [server], client: client(sent))
    }
    #expect(sent.prompts.isEmpty)
  }
}

@MainActor
struct SystemRoutingTests {
  private func home(lastViewed: String? = nil, voiceConfigured: Bool = false) -> HomeFeature.State {
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [project, docs], sessions: [older, newer], activeSessionIDs: []))
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = lastViewed }
    state.sessionDetail = state.makeDraft()
    if voiceConfigured {
      state.sessionDetail?.$voiceModeEnabled.withLock { $0 = true }
      state.sessionDetail?.$openAIAPIKey.withLock { $0 = "sk-test" }
    }
    return state
  }

  private func resetVoice(_ state: HomeFeature.State) {
    state.sessionDetail?.$voiceModeEnabled.withLock { $0 = false }
    state.sessionDetail?.$openAIAPIKey.withLock { $0 = nil }
  }

  @Test
  func openingASessionTapsItLikeTheDrawer() async {
    let store = TestStore(initialState: home()) { HomeFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in older }
      $0.openCodeClient.transcript = hangingTranscript
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.systemActionOpened(.session("ses_older"), startsCall: false))
    await store.receive(.sessionTapped("ses_older"))
    await store.receive(.sessionNavigationReady("ses_older"))
    #expect(store.state.sessionDetail?.session?.id == "ses_older")
    await store.skipInFlightEffects()
  }

  @Test
  func lastViewedOpensTheRememberedSessionElseTheNewest() async {
    let remembered = TestStore(initialState: home(lastViewed: "ses_older")) { HomeFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in older }
      $0.openCodeClient.transcript = hangingTranscript
    }
    remembered.exhaustivity = .off(showSkippedAssertions: false)
    await remembered.send(.systemActionOpened(.lastViewed, startsCall: false))
    await remembered.receive(.sessionTapped("ses_older"))
    await remembered.skipInFlightEffects()

    let fresh = TestStore(initialState: home()) { HomeFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in newer }
      $0.openCodeClient.transcript = hangingTranscript
    }
    fresh.exhaustivity = .off(showSkippedAssertions: false)
    await fresh.send(.systemActionOpened(.lastViewed, startsCall: false))
    await fresh.receive(.sessionTapped("ses_newer"))
    await fresh.skipInFlightEffects()
  }

  @Test
  func aDraftStartsInTheNamedProject() async {
    var state = home()
    state.sessionDetail = SessionFeature.State(server: server, session: newer, cachedItems: [])
    state.isSettingsShown = true
    let store = TestStore(initialState: state) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.systemActionOpened(.draft(projectID: "prj_docs"), startsCall: false))
    #expect(store.state.sessionDetail?.isDraft == true)
    #expect(store.state.sessionDetail?.draftProject == docs)
    #expect(store.state.isSettingsShown == false)
  }

  @Test
  func anOpenDraftKeepsItsText() async {
    var state = home()
    state.sessionDetail?.draft = "Half typed"
    let store = TestStore(initialState: state) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.systemActionOpened(.draft(projectID: nil), startsCall: false))
    #expect(store.state.sessionDetail?.draft == "Half typed")
  }

  @Test
  func aCallOpensTheSessionAndPressesTheCallButton() async {
    let state = home(lastViewed: "ses_older", voiceConfigured: true)
    defer { resetVoice(state) }
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.continuousClock = TestClock()
      $0.openCodeClient.getSession = { _, _ in older }
      $0.openCodeClient.transcript = hangingTranscript
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.systemActionOpened(.lastViewed, startsCall: true))
    #expect(store.state.sessionDetail?.session?.id == "ses_older")
    await store.receive(.sessionDetail(.presented(.voiceTapped)))
    #expect(store.state.sessionDetail?.voice?.target.sessionID == "ses_older")
    #expect(store.state.lastViewedSessionIDs[server.persistenceID] == "ses_older")
    await store.skipInFlightEffects()
  }

  @Test
  func aBackgroundCallStartsWithoutItsViewAppearing() async {
    let state = home(lastViewed: "ses_older", voiceConfigured: true)
    defer { resetVoice(state) }
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.continuousClock = TestClock()
      $0.openCodeClient.getSession = { _, _ in older }
      $0.openCodeClient.transcript = hangingTranscript
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.systemActionOpened(.lastViewed, startsCall: true, inBackground: true))
    await store.receive(.sessionDetail(.presented(.voiceTapped)))
    await store.receive(.sessionDetail(.presented(.voice(.presented(.startIfNeeded)))))
    #expect(store.state.sessionDetail?.voice?.target.sessionID == "ses_older")
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aCallInANewSessionCreatesAnEmptySessionForIt() async {
    let state = home(voiceConfigured: true)
    defer { resetVoice(state) }
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.continuousClock = TestClock()
      $0.uuid = .incrementing
      $0.openCodeClient.createSession = { _, directory, id in
        OpenCodeSession(id: id ?? "", title: "", projectID: "p", directory: directory, updatedAt: .distantPast)
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.systemActionOpened(.draft(projectID: nil), startsCall: true))
    await store.receive(.sessionDetail(.presented(.voiceTapped)))
    #expect(store.state.sessionDetail?.voice != nil)
    await store.receive(\.sessionDetail.presented.sessionCreated)
    await store.receive(\.sessionDetail.presented.voice.presented.draftSessionCreated)
    let sessionID = store.state.sessionDetail?.session?.id
    #expect(sessionID?.hasPrefix("ses_") == true)
    #expect(store.state.sessionDetail?.voice?.target.sessionID == sessionID)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aCallWithoutVoiceSetUpOpensSettings() async {
    let state = home()
    state.sessionDetail?.$voiceModeEnabled.withLock { $0 = false }
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in newer }
      $0.openCodeClient.transcript = hangingTranscript
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.systemActionOpened(.session("ses_newer"), startsCall: true))
    #expect(store.state.sessionDetail?.session?.id == "ses_newer")
    #expect(store.state.sessionDetail?.voice == nil)
    #expect(store.state.isSettingsShown)
    await store.skipInFlightEffects()
  }

  @Test
  func anUnlistedSessionIsIgnoredByHome() async {
    let store = TestStore(initialState: home()) { HomeFeature() }
    await store.send(.systemActionOpened(.session("ses_unknown"), startsCall: false))
  }

  // MARK: AppFeature

  @Test
  func theOpenServersHomeHandlesIt() async {
    var state = AppFeature.State()
    state.$savedServers.withLock { $0 = [server] }
    defer { state.$savedServers.withLock { $0 = [] } }
    state.home = home()
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in older }
      $0.openCodeClient.transcript = hangingTranscript
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let action = SystemAction(serverKey: serverKey, destination: .session("ses_older"))
    await store.send(.systemActionReceived(action))
    await store.receive(.home(.systemActionOpened(.session("ses_older"), startsCall: false)))
    await store.receive(.home(.sessionTapped("ses_older")))
    #expect(store.state.pendingSystemAction == nil)
    await store.skipInFlightEffects()
  }

  @Test
  func actionsWithoutAServerMeanTheOpenOne() async {
    var state = AppFeature.State()
    state.home = home()
    let store = TestStore(initialState: state) { AppFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.systemActionReceived(SystemAction(destination: .draft(projectID: nil))))
    await store.receive(.home(.systemActionOpened(.draft(projectID: nil), startsCall: false)))
  }

  @Test
  func anotherSavedServerConnectsFirst() async {
    var state = AppFeature.State()
    state.$savedServers.withLock { $0 = [server, otherServer] }
    defer {
      state.$savedServers.withLock { $0 = [] }
      state.$savedServer.withLock { $0 = nil }
      state.$cachedHomeSnapshots.withLock { $0 = [:] }
    }
    state.home = home()
    let otherKey = SessionDirectory.serverKey(for: otherServer.persistenceID)
    let remote = OpenCodeSession(id: "ses_remote", title: "Remote", projectID: "p", directory: "/r", updatedAt: .now)
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { requested in
        #expect(requested.persistenceID == otherServer.persistenceID)
        return .init(projects: [], sessions: [remote], activeSessionIDs: [])
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.events = { _ in AsyncThrowingStream { $0.finish() } }
      $0.openCodeClient.getSession = { _, _ in remote }
      $0.openCodeClient.transcript = hangingTranscript
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let action = SystemAction(serverKey: otherKey, destination: .session("ses_remote"), startsCall: false)
    await store.send(.systemActionReceived(action))
    #expect(store.state.pendingSystemAction == action)
    #expect(store.state.home == nil)
    await store.receive(\.healthResponse)
    await store.receive(\.homeResponse)
    await store.receive(.home(.systemActionOpened(.session("ses_remote"), startsCall: false)))
    await store.receive(.home(.sessionTapped("ses_remote")))
    #expect(store.state.home?.server.persistenceID == otherServer.persistenceID)
    #expect(store.state.pendingSystemAction == nil)
    await store.skipInFlightEffects()
  }

  @Test
  func aForgottenServerExplainsItself() async {
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() }
    await store.send(.systemActionReceived(SystemAction(serverKey: "0123456789ab", destination: .lastViewed))) {
      $0.systemActionError = "This server is no longer saved on this iPhone. Connect to it again to open the session."
    }
  }

  @Test
  func aSessionOutsideTheListIsFetchedFirst() async {
    var state = AppFeature.State()
    state.$savedServers.withLock { $0 = [server] }
    defer { state.$savedServers.withLock { $0 = [] } }
    state.home = home()
    let archived = OpenCodeSession(id: "ses_archived", title: "Archived", projectID: "prj_app", directory: "/work/app", updatedAt: .init(timeIntervalSince1970: 10))
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, sessionID in
        #expect(sessionID == archived.id)
        return archived
      }
      $0.openCodeClient.transcript = hangingTranscript
      $0.continuousClock = TestClock()
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let action = SystemAction(serverKey: serverKey, destination: .session(archived.id), startsCall: false)
    await store.send(.systemActionReceived(action))
    await store.receive(\.systemSessionLoaded)
    await store.receive(.home(.systemActionOpened(.session(archived.id), startsCall: false)))
    await store.receive(.home(.sessionTapped(archived.id)))
    #expect(store.state.home?.sessions.contains(archived) == true)
    await store.skipInFlightEffects()
  }

  @Test
  func aControlsDeletedSessionSaysSo() async {
    var state = AppFeature.State()
    state.$savedServers.withLock { $0 = [server] }
    defer { state.$savedServers.withLock { $0 = [] } }
    state.home = home()
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ throws(OpenCodeClientError) in throw .unreachable(.timedOut) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.systemActionReceived(SystemAction(controlTarget: "\(serverKey):ses_gone", startsCall: true)))
    await store.receive(\.systemSessionLoaded)
    #expect(store.state.systemActionError == "It may have been deleted, or the server may be unavailable.")
    #expect(store.state.home?.sessionDetail?.voice == nil)
  }

  @Test
  func listensForTheWholeRun() async {
    let actions = AsyncStream<SystemAction>.makeStream()
    var state = AppFeature.State()
    state.home = home()
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.systemIntegration.actions = { actions.stream }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let task = await store.send(.systemActionsTask)
    actions.continuation.yield(SystemAction(destination: .draft(projectID: nil)))
    await store.receive(.systemActionReceived(SystemAction(destination: .draft(projectID: nil))))
    await task.cancel()
  }
}

@MainActor
struct SystemPublisherTests {
  nonisolated private func entry(_ key: String, title: String = "Work") -> SessionDirectory.Server {
    .init(key: key, name: key, pinnedIDs: [], sessions: [
      .init(id: "ses_\(key)", title: title, projectID: "p", projectName: nil),
    ], projects: [])
  }

  private func settle(_ jobs: LockIsolated<[SystemIntegrationPublisher.Job]>, count: Int) async throws {
    for _ in 0..<100 where jobs.value.count < count { try await Task.sleep(for: .milliseconds(20)) }
    // Long enough for a stray publish to land.
    try await Task.sleep(for: .milliseconds(150))
  }

  @Test
  func removingAServerCancelsItsPendingPublish() async throws {
    let jobs = LockIsolated<[SystemIntegrationPublisher.Job]>([])
    let publisher = SystemIntegrationPublisher(delay: .milliseconds(50)) { job in jobs.withValue { $0.append(job) } }
    publisher.schedule(key: "a", voiceAvailable: false) { entry("a") }
    publisher.remove("a")
    try await settle(jobs, count: 1)
    #expect(jobs.value == [.remove("a")])
  }

  @Test
  func eachServerDebouncesOnItsOwn() async throws {
    let jobs = LockIsolated<[SystemIntegrationPublisher.Job]>([])
    let publisher = SystemIntegrationPublisher(delay: .milliseconds(50)) { job in jobs.withValue { $0.append(job) } }
    publisher.schedule(key: "a", voiceAvailable: false) { entry("a", title: "First") }
    publisher.schedule(key: "b", voiceAvailable: false) { entry("b") }
    publisher.schedule(key: "a", voiceAvailable: true) { entry("a", title: "Second") }
    try await settle(jobs, count: 2)
    #expect(jobs.value.count == 2)
    #expect(jobs.value.contains(.publish(entry("b"), voiceAvailable: false)))
    #expect(jobs.value.contains(.publish(entry("a", title: "Second"), voiceAvailable: true)))
  }

  @Test
  func aRemovalAfterAPublishRunsAfterIt() async throws {
    let jobs = LockIsolated<[SystemIntegrationPublisher.Job]>([])
    let publisher = SystemIntegrationPublisher(delay: .milliseconds(20)) { job in jobs.withValue { $0.append(job) } }
    publisher.schedule(key: "a", voiceAvailable: false) { entry("a") }
    try await settle(jobs, count: 1)
    publisher.remove("a")
    try await settle(jobs, count: 2)
    #expect(jobs.value == [.publish(entry("a"), voiceAvailable: false), .remove("a")])
  }
}

@MainActor
struct SystemColdLaunchTests {
  private let snapshot = OpenCodeHomeSnapshot(projects: [project, docs], sessions: [older, newer], activeSessionIDs: [])

  private func unloadedHome() -> HomeFeature.State {
    HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []), loaded: false)
  }

  @Test
  func nothingIsPublishedUntilTheFirstSnapshot() async {
    let published = LockIsolated<[SessionDirectory.Server]>([])
    let store = TestStore(initialState: unloadedHome()) { HomeFeature() } withDependencies: {
      $0.systemIntegration.publish = { publication in published.withValue { $0.append(publication.directoryEntry) } }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.continuousClock = TestClock()
    }
    defer { store.state.$cachedHomeSnapshots.withLock { $0 = [:] } }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.systemPublishRequested(voiceAvailable: true))
    #expect(published.value.isEmpty)
    await store.send(.snapshotRefreshed(snapshot))
    #expect(published.value.last?.sessions.map(\.id) == ["ses_newer", "ses_older"])
    await store.skipInFlightEffects()
  }

  @Test
  func anUnloadedListKeepsTheRememberedSession() {
    var state = unloadedHome()
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = "ses_older" }
    defer { state.$lastViewedSessionIDs.withLock { $0 = [:] } }
    state.restoreInitialSession()
    #expect(state.lastViewedSessionIDs[server.persistenceID] == "ses_older")
    #expect(state.sessionDetail?.isDraft == true)
  }

  @Test
  func actionsWaitForTheFirstSnapshotThenOpenTheRememberedSession() async {
    var state = AppFeature.State()
    state.$savedServers.withLock { $0 = [server] }
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = "ses_older" }
    defer {
      state.$savedServers.withLock { $0 = [] }
      state.$lastViewedSessionIDs.withLock { $0 = [:] }
      state.$cachedHomeSnapshots.withLock { $0 = [:] }
    }
    state.home = unloadedHome()
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.getSession = { _, _ in older }
      $0.openCodeClient.transcript = hangingTranscript
      $0.continuousClock = TestClock()
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.systemActionReceived(SystemAction(destination: .lastViewed)))
    #expect(store.state.pendingSystemAction == SystemAction(serverKey: serverKey, destination: .lastViewed))
    #expect(store.state.home?.sessionDetail?.isDraft == true)

    await store.send(.home(.snapshotRefreshed(snapshot)))
    await store.receive(.home(.systemActionOpened(.lastViewed, startsCall: false)))
    await store.receive(.home(.sessionTapped("ses_older")))
    #expect(store.state.pendingSystemAction == nil)
    await store.skipInFlightEffects()
  }

  @Test
  func aRememberedSessionOutsideTheListIsFetched() async {
    let remembered = OpenCodeSession(id: "ses_remembered", title: "Remembered", projectID: "prj_app", directory: "/work/app", updatedAt: .init(timeIntervalSince1970: 5))
    var state = AppFeature.State()
    state.$savedServers.withLock { $0 = [server] }
    state.home = HomeFeature.State(server: server, snapshot: snapshot)
    // Remembered after Home opened, so its launch doesn't forget it.
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = remembered.id }
    defer {
      state.$savedServers.withLock { $0 = [] }
      state.$lastViewedSessionIDs.withLock { $0 = [:] }
    }
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in remembered }
      $0.openCodeClient.transcript = hangingTranscript
      $0.continuousClock = TestClock()
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.systemActionReceived(SystemAction(destination: .lastViewed)))
    await store.receive(\.systemSessionLoaded)
    await store.receive(.home(.systemActionOpened(.session(remembered.id), startsCall: false)))
    await store.receive(.home(.sessionTapped(remembered.id)))
    await store.skipInFlightEffects()
  }

  @Test
  func aRememberedSessionThatsGoneFallsBackToTheNewest() async {
    var state = AppFeature.State()
    state.$savedServers.withLock { $0 = [server] }
    state.home = HomeFeature.State(server: server, snapshot: snapshot)
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = "ses_deleted" }
    defer {
      state.$savedServers.withLock { $0 = [] }
      state.$lastViewedSessionIDs.withLock { $0 = [:] }
    }
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, id throws(OpenCodeClientError) in
        if id == "ses_deleted" {
          throw OpenCodeClientError(message: "Not found", statusCode: 404)
        }
        return newer
      }
      $0.openCodeClient.transcript = hangingTranscript
      $0.continuousClock = TestClock()
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.systemActionReceived(SystemAction(destination: .lastViewed)))
    await store.receive(\.systemSessionLoaded)
    await store.receive(.home(.systemActionOpened(.lastViewed, startsCall: false)))
    await store.receive(.home(.sessionTapped("ses_newer")))
    #expect(store.state.systemActionError == nil)
    await store.skipInFlightEffects()
  }

  @Test
  func aDraftForAMissingProjectAsksForOne() async {
    var state = HomeFeature.State(server: server, snapshot: snapshot)
    state.sessionDetail = SessionFeature.State(server: server, session: newer, cachedItems: [])
    let store = TestStore(initialState: state) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.systemActionOpened(.draft(projectID: "prj_gone"), startsCall: false))
    #expect(store.state.sessionDetail?.isDraft == true)
    #expect(store.state.sessionDetail?.draftProject == nil)
  }
}

@MainActor
struct SystemVoiceAvailabilityTests {
  @Test
  func settingUpVoiceRepublishesTheQuickActions() async {
    let published = LockIsolated<[Bool]>([])
    let state = HomeFeature.State(server: server, snapshot: .init(projects: [project], sessions: [newer], activeSessionIDs: []))
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.systemIntegration.publish = { publication in published.withValue { $0.append(publication.voiceAvailable) } }
    }
    // The view's first appearance, then Settings turning Voice on.
    await store.send(.systemPublishRequested(voiceAvailable: false))
    await store.send(.systemPublishRequested(voiceAvailable: true)) {
      $0.systemVoiceAvailable = true
    }
    #expect(published.value == [false, true])
  }

  @Test
  func renamingTheServerInPlaceRepublishesItsName() async {
    // AppFeature persists the name; Home names its own server so the
    // directory's watcher sees the change. Kept to Home, so the test
    // doesn't write the saved servers other tests read.
    let published = LockIsolated<[String]>([])
    let state = HomeFeature.State(server: server, snapshot: .init(projects: [project], sessions: [newer], activeSessionIDs: []))
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.systemIntegration.publish = { publication in published.withValue { $0.append(publication.directoryEntry.name) } }
    }
    var renamed = server
    renamed.name = "Work Mac"
    await store.send(.serverRenamed(server, "  Work Mac ")) {
      $0.server = renamed
    }
    #expect(published.value == ["Work Mac"])
    await store.send(.serverRenamed(renamed, "")) {
      $0.server = server
    }
    #expect(published.value == ["Work Mac", server.friendlyName])
  }
}

@MainActor
struct SystemCallTests {
  private func store(_ state: HomeFeature.State) -> TestStoreOf<HomeFeature> {
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.continuousClock = TestClock()
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  private func home(viewing detail: SessionFeature.State) -> HomeFeature.State {
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [project, docs], sessions: [older, newer], activeSessionIDs: []))
    state.sessionDetail = detail
    state.sessionDetail?.$voiceModeEnabled.withLock { $0 = true }
    state.sessionDetail?.$openAIAPIKey.withLock { $0 = "sk-test" }
    return state
  }

  @Test
  func anEndedCallOnTheTargetIsClearedSoTheNewOneStarts() async {
    var detail = SessionFeature.State(server: server, session: newer, cachedItems: [])
    var ended = VoiceFeature.State(server: server, session: newer)
    ended.phase = .ended
    detail.voice = ended
    let store = store(home(viewing: detail))
    defer {
      store.state.sessionDetail?.$voiceModeEnabled.withLock { $0 = false }
      store.state.sessionDetail?.$openAIAPIKey.withLock { $0 = nil }
    }
    await store.send(.systemActionOpened(.session("ses_newer"), startsCall: true))
    await store.receive(.sessionDetail(.presented(.voiceTapped)))
    #expect(store.state.sessionDetail?.voice?.phase.isTerminal == false)
    await store.skipInFlightEffects()
  }

  @Test
  func aSubagentOnScreenGivesWayToItsSession() async {
    let child = OpenCodeSession(id: "ses_child", title: "Subagent", projectID: "prj_app", directory: "/work/app", updatedAt: .now, parentID: "ses_newer")
    var detail = SessionFeature.State(server: server, session: newer, cachedItems: [])
    detail.session = child
    #expect(detail.familyRootID == "ses_newer")
    let store = store(home(viewing: detail))
    defer {
      store.state.sessionDetail?.$voiceModeEnabled.withLock { $0 = false }
      store.state.sessionDetail?.$openAIAPIKey.withLock { $0 = nil }
    }
    await store.send(.systemActionOpened(.session("ses_newer"), startsCall: true))
    #expect(store.state.sessionDetail?.session?.id == "ses_newer")
    await store.receive(.sessionDetail(.presented(.voiceTapped)))
    #expect(store.state.sessionDetail?.voice?.target.sessionID == "ses_newer")
    await store.skipInFlightEffects()
  }

  /// Runs `body`, returning the call triggers it logged.
  private func triggers(_ body: () async -> Void) async -> [CallTrigger] {
    let seen = LockIsolated<[CallTrigger]>([])
    await CallTrigger.$observer.withValue({ trigger in seen.withValue { $0.append(trigger) } }) {
      await body()
    }
    return seen.value
  }

  @Test
  func aSystemCallLogsItsTriggerOnlyOnceItStarts() async {
    let detail = SessionFeature.State(server: server, session: newer, cachedItems: [])
    let store = store(home(viewing: detail))
    defer {
      store.state.sessionDetail?.$voiceModeEnabled.withLock { $0 = false }
      store.state.sessionDetail?.$openAIAPIKey.withLock { $0 = nil }
    }
    let started = await triggers {
      await store.send(.systemActionOpened(.session("ses_newer"), startsCall: true, origin: .quickAction))
      await store.receive(.sessionDetail(.presented(.voiceTapped)))
    }
    #expect(started == [.system(.quickAction)])
    #expect(store.state.sessionDetail?.voice != nil)

    // A second request while that call is live starts nothing, so logs nothing.
    let again = await triggers {
      await store.send(.systemActionOpened(.session("ses_newer"), startsCall: true, origin: .control))
    }
    #expect(again.isEmpty)
    await store.skipInFlightEffects()
  }

  @Test
  func aSystemCallThatOpensSettingsInsteadLogsNothing() async {
    let detail = SessionFeature.State(server: server, session: newer, cachedItems: [])
    var state = home(viewing: detail)
    state.sessionDetail?.$voiceModeEnabled.withLock { $0 = false }
    let store = store(state)
    defer { store.state.sessionDetail?.$openAIAPIKey.withLock { $0 = nil } }
    let logged = await triggers {
      await store.send(.systemActionOpened(.session("ses_newer"), startsCall: true, origin: .shortcut))
    }
    #expect(store.state.isSettingsShown)
    #expect(logged.isEmpty)
    let unresolved = await triggers {
      await store.send(.systemActionOpened(.session("ses_missing"), startsCall: true, origin: .shortcut))
    }
    #expect(unresolved.isEmpty)
    await store.skipInFlightEffects()
  }
}
