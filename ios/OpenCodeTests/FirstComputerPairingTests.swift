import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The install's first pairing (t485): its Home opens a new session in the
/// computer's latest project, never the home folder, with starter prompts;
/// every pairing that lands plays `.success` and names the computer for
/// VoiceOver. A fresh install also starts with What’s New read. Both read
/// `InstallHistory`, which removing computers never resets.
@MainActor
struct FirstComputerPairingTests {
  private let link = "http://10.0.10.26:4196/auth/connect/abc"
  private let paired = OpenCodeServer(url: "http://10.0.10.26:4196", username: "opencode", password: "1790000000.sig")
  private var unredeemed: OpenCodeServer { OpenCodeServer(url: paired.url, username: "opencode", password: "") }

  private func session(_ id: String, directory: String, updated: TimeInterval) -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: id, projectID: directory, directory: directory,
      updatedAt: Date(timeIntervalSince1970: updated), idleMilliseconds: 1_000, viewedMilliseconds: 1_000
    )
  }

  private func project(_ directory: String, name: String? = nil) -> OpenCodeProject {
    OpenCodeProject(id: directory, name: name ?? directory, directory: directory)
  }

  /// Kit's own computer: the home folder holds the newest session.
  private var snapshot: OpenCodeHomeSnapshot {
    OpenCodeHomeSnapshot(
      projects: [project("/Users/kit"), project("/Users/kit/code/api", name: "api"), project("/Users/kit/code/web", name: "web")],
      sessions: [
        session("home", directory: "/Users/kit", updated: 30),
        session("web", directory: "/Users/kit/code/web", updated: 20),
        session("api", directory: "/Users/kit/code/api", updated: 10),
      ],
      activeSessionIDs: []
    )
  }

  /// Each read waits for the test, so shared writes (saved servers, the
  /// cached list) land on the step that makes them.
  private struct Gates {
    let health = AsyncStream<Void>.makeStream()
    let list = AsyncStream<Void>.makeStream()
  }

  private func pairingStore(
    _ state: AppFeature.State = AppFeature.State(),
    snapshot: OpenCodeHomeSnapshot,
    gates: Gates,
    haptics: LockIsolated<[String]> = LockIsolated([]),
    announcements: LockIsolated<[String]> = LockIsolated([])
  ) -> TestStoreOf<AppFeature> {
    TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.redeemPairing = { [paired] _ throws(OpenCodeClientError) in paired }
      let health = gates.health.stream, list = gates.list.stream
      $0.openCodeClient.health = { _ in for await _ in health { break } }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        for await _ in list { break }
        return snapshot
      }
      $0.date = .constant(Date(timeIntervalSince1970: 100))
      // A prefetch fails quietly, so it sends nothing.
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Not prefetched") }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.uuid = .incrementing
      $0.haptics = .recording(haptics)
      $0.accessibilityAnnouncer = AccessibilityAnnouncer { text, _ in announcements.withValue { $0.append(text) } }
    }
  }

  /// Scan, redeem, probe and the list read, landing on today's Home.
  private func pairAndLand(
    _ store: TestStoreOf<AppFeature>, _ gates: Gates, snapshot: OpenCodeHomeSnapshot,
    arrival: AppFeature.PairingArrival, saved: [OpenCodeServer] = []
  ) async {
    await store.send(.pairingCodeScanned(link)) {
      $0.connection = .pairing
      $0.connectionGeneration = 1
      $0.connectionAttempt = .init(id: 1, server: self.unredeemed)
    }
    await store.receive(\.pairingRedeemed) {
      $0.load(self.paired)
      $0.connection = .connecting
      $0.connectionGeneration = 2
      $0.connectionAttempt = .init(id: 2, server: self.paired, pairing: arrival)
    }
    gates.health.continuation.yield()
    await store.receive(\.healthResponse) {
      $0.connection = .loadingHome(self.paired)
      $0.$savedServer.withLock { $0 = self.paired }
      $0.$savedServers.withLock { $0 = [self.paired] + saved }
    }
    gates.list.continuation.yield()
    await store.receive(\.homeResponse) {
      $0.home = HomeFeature.State(server: self.paired, snapshot: snapshot)
      $0.home?.persistSnapshot(at: Date(timeIntervalSince1970: 0))
      $0.connection = .connected
      $0.connectionAttempt = nil
    }
  }

  @Test
  func theFirstComputerOpensAReadySessionInItsLatestProject() async {
    let haptics = LockIsolated<[String]>([])
    let announcements = LockIsolated<[String]>([])
    let snapshot = snapshot
    let gates = Gates()
    let store = pairingStore(snapshot: snapshot, gates: gates, haptics: haptics, announcements: announcements)
    await pairAndLand(store, gates, snapshot: snapshot, arrival: .firstComputer)
    await store.receive(\.home.firstComputerPaired) {
      let draft = $0.home?.makeDraft(directory: "/Users/kit/code/web", reason: "you paired your first computer")
      $0.home?.sessionDetail = draft
      $0.home?.sessionDetail?.starterPrompts = SessionFeature.State.firstSessionStarters
    }
    #expect(store.state.home?.sessionDetail?.draftProject?.name == "web", "The home folder is never the project")
    #expect(store.state.home?.sessionDetail?.isDraft == true)
    #expect(store.state.home?.drawerOpenRequest == nil)
    // The scan answers the finger; the pairing landing is the handshake.
    #expect(haptics.value == ["tap", "success"])
    #expect(announcements.value == ["Connected to \(paired.friendlyName)"])
    @Shared(.installHistory) var history
    #expect(history == .paired, "Saving the computer records that this install has paired")
  }

  @Test
  func pairingAgainAfterRemovingEveryComputerOpensTheDrawer() async {
    @Shared(.installHistory) var history
    $history.withLock { $0 = .paired }
    let snapshot = snapshot
    let gates = Gates()
    let store = pairingStore(snapshot: snapshot, gates: gates)
    await pairAndLand(store, gates, snapshot: snapshot, arrival: .newComputer)
    await store.receive(\.home.pairedComputerOpened) {
      let generation = $0.home!.detailGeneration
      $0.home?.drawerOpenRequest = generation
    }
    #expect(store.state.home?.sessionDetail?.starterPrompts == [])
  }

  @Test
  func aFirstComputerWithOnlyItsHomeFolderOpensTheDrawer() async {
    let snapshot = OpenCodeHomeSnapshot(
      projects: [project("/Users/kit")],
      sessions: [session("home", directory: "/Users/kit", updated: 30)],
      activeSessionIDs: []
    )
    let gates = Gates()
    let store = pairingStore(snapshot: snapshot, gates: gates)
    await pairAndLand(store, gates, snapshot: snapshot, arrival: .firstComputer)
    await store.receive(\.home.firstComputerPaired) {
      let generation = $0.home!.detailGeneration
      $0.home?.drawerOpenRequest = generation
    }
    #expect(store.state.home?.sessionDetail?.starterPrompts == [])
  }

  @Test
  func aSecondComputerOpensTheDrawerAndStillShakesHands() async {
    let haptics = LockIsolated<[String]>([])
    let elsewhere = OpenCodeServer(url: "http://10.0.0.9:4096", username: "opencode", password: "c")
    var state = AppFeature.State()
    state.$savedServers.withLock { $0 = [elsewhere] }
    let snapshot = snapshot
    let gates = Gates()
    let store = pairingStore(state, snapshot: snapshot, gates: gates, haptics: haptics)
    await pairAndLand(store, gates, snapshot: snapshot, arrival: .newComputer, saved: [elsewhere])
    await store.receive(\.home.pairedComputerOpened) {
      let generation = $0.home!.detailGeneration
      $0.home?.drawerOpenRequest = generation
    }
    #expect(store.state.home?.sessionDetail?.starterPrompts == [])
    #expect(haptics.value == ["tap", "success"])
  }

  @Test
  func homeFoldersAreNotProjects() {
    for directory in ["/", "/Users/kit", "/home/kit", "/root", "/var/root", "C:\\Users\\kit", "/Users/kit/"] {
      #expect(project(directory).isHomeFolder, "\(directory)")
    }
    for directory in ["/Users/kit/code", "/srv/web", "/home/kit/app", "/Volumes/SSD", "/tmp"] {
      #expect(!project(directory).isHomeFolder, "\(directory)")
    }
  }

  // MARK: Starter prompts

  @Test
  func aStarterPromptIsTypedInForThePersonToSend() async {
    var state = SessionFeature.State(server: paired, draftProject: project("/web"), projects: [project("/web")])
    state.starterPrompts = SessionFeature.State.firstSessionStarters
    let prompt = SessionFeature.State.firstSessionStarters[0]
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in Issue.record("A starter prompt must not send") }
    }
    await store.send(.starterPromptTapped(prompt)) {
      $0.draft = prompt
      $0.composerFocusRequest = 1
      $0.starterPrompts = []
    }
    // Retired: a second tap finds nothing listed.
    await store.send(.starterPromptTapped(SessionFeature.State.firstSessionStarters[1]))
  }

  @Test
  func typingRetiresTheStarterPromptsForGood() async {
    var state = SessionFeature.State(server: paired, draftProject: project("/web"), projects: [project("/web")])
    state.starterPrompts = SessionFeature.State.firstSessionStarters
    let store = TestStore(initialState: state) { SessionFeature() }
    await store.send(.binding(BindingAction<SessionFeature.State>.allCasePaths.draft.embed("Hi"))) {
      $0.draft = "Hi"
      $0.starterPrompts = []
    }
    // Erasing it doesn't bring them back.
    await store.send(.binding(BindingAction<SessionFeature.State>.allCasePaths.draft.embed(""))) {
      $0.draft = ""
    }
  }

  // MARK: What’s New

  @Test
  func aFreshInstallStartsWithWhatsNewRead() async {
    @Shared(.whatsNewSeenIDs) var seenIDs
    @Shared(.installHistory) var history
    $seenIDs.withLock { $0 = [] }
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.keychainStorage = .inMemory()
    }
    await store.send(.task)
    #expect(seenIDs == Set(WhatsNewEntry.all.map(\.id)))
    #expect(history == .fresh)
  }

  @Test
  func anUpgradeKeepsWhatItHasntRead() async {
    @Shared(.whatsNewSeenIDs) var seenIDs
    @Shared(.installHistory) var history
    $seenIDs.withLock { $0 = ["voice-gpt-live"] }
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.keychainStorage = .inMemory()
    }
    await store.send(.task)
    #expect(seenIDs == ["voice-gpt-live"], "Something seen: not a fresh install")
    #expect(history == .paired)

    $seenIDs.withLock { $0 = [] }
    $history.withLock { $0 = .unrecorded }
    var saved = AppFeature.State()
    saved.$savedServers.withLock { $0 = [paired] }
    let upgraded = TestStore(initialState: saved) { AppFeature() } withDependencies: {
      $0.keychainStorage = .inMemory()
    }
    await upgraded.send(.task)
    #expect(seenIDs.isEmpty, "A saved server: not a fresh install")
    #expect(history == .paired)
  }

  @Test
  func anUpgradeWithEveryComputerRemovedKeepsWhatItHasntRead() async {
    @Shared(.whatsNewSeenIDs) var seenIDs
    @Shared(.installHistory) var history
    @Dependency(\.defaultAppStorage) var defaults
    $seenIDs.withLock { $0 = [] }
    // An earlier build's one-time migration ran; no server or seen entry is left.
    defaults.set(true, forKey: "console-sign-in-removed")
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.keychainStorage = .inMemory()
    }
    await store.send(.task)
    #expect(seenIDs.isEmpty)
    #expect(history == .paired)
  }

  @Test
  func removingEveryComputerLaterKeepsWhatsNewUnread() async {
    @Shared(.whatsNewSeenIDs) var seenIDs
    @Shared(.installHistory) var history
    $seenIDs.withLock { $0 = [] }
    $history.withLock { $0 = .paired }
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.keychainStorage = .inMemory()
    }
    await store.send(.task)
    #expect(seenIDs.isEmpty, "Recorded once: an empty server list isn't a fresh install")
  }
}
