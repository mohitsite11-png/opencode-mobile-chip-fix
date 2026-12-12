import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The drawer's Call button (`drawerCallTapped`), the app's one call
/// button: a call on the screen behind the drawer through its own
/// `voiceTapped`, else Start Voice Call's Last Viewed path; during a call it
/// shows the call and brings it forward.
nonisolated private let server = OpenCodeServer(url: "https://saved.example", username: "kit", password: "test")
nonisolated private let project = OpenCodeProject(id: "prj_app", name: "app", directory: "/work/app")
nonisolated private let older = OpenCodeSession(id: "ses_older", title: "Older work", projectID: "prj_app", directory: "/work/app", updatedAt: Date(timeIntervalSince1970: 100))
nonisolated private let newer = OpenCodeSession(id: "ses_newer", title: "Fix login", projectID: "prj_app", directory: "/work/app", updatedAt: Date(timeIntervalSince1970: 300))

@MainActor
@Suite(.serialized)
struct DrawerCallTests {

  private func home(projects: [OpenCodeProject]? = nil, lastViewed: String? = nil) -> HomeFeature.State {
    var state = HomeFeature.State(server: server, snapshot: .init(projects: projects ?? [project], sessions: [older, newer], activeSessionIDs: []))
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = lastViewed }
    state.isDrawerOpen = true
    return state
  }

  /// Voice settings are shared app-wide: on for a test, then back off.
  private func voiceSetUp(_ on: Bool) {
    let probe = SessionFeature.State(server: server, session: newer, cachedItems: [])
    probe.$voiceModeEnabled.withLock { $0 = on }
    probe.$openAIAPIKey.withLock { $0 = on ? "sk-test" : nil }
  }

  private func store(_ state: HomeFeature.State, haptics log: LockIsolated<[String]>) -> TestStoreOf<HomeFeature> {
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.haptics = .recording(log)
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.continuousClock = TestClock()
      $0.uuid = .incrementing
      $0.openCodeClient.getSession = { _, id in id == "ses_older" ? older : newer }
      $0.openCodeClient.transcript = { _, _, _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.createSession = { _, directory, id in
        OpenCodeSession(id: id ?? "", title: "", projectID: "prj_app", directory: directory, updatedAt: .distantPast)
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  @Test func itCallsTheSessionBehindTheDrawerAndLeavesTheDrawerOpen() async {
    voiceSetUp(true)
    defer { voiceSetUp(false) }
    var state = home(lastViewed: "ses_older")
    state.sessionDetail = SessionFeature.State(server: server, session: newer, cachedItems: [])
    let log = LockIsolated<[String]>([])
    let store = store(state, haptics: log)
    await store.send(.drawerCallTapped)
    await store.receive(.sessionDetail(.presented(.voiceTapped)))
    #expect(store.state.sessionDetail?.session?.id == "ses_newer", "Not the last viewed session: the one behind the drawer")
    #expect(store.state.sessionDetail?.voice?.target.sessionID == "ses_newer")
    #expect(store.state.isDrawerOpen)
    #expect(log.value.isEmpty, "No haptic of its own: the call's start plays it")
    await store.skipInFlightEffects(strict: false)
  }

  @Test func aDraftBehindTheDrawerCallsInItsProject() async {
    voiceSetUp(true)
    defer { voiceSetUp(false) }
    var state = home(lastViewed: "ses_older")
    state.sessionDetail = state.makeDraft()
    #expect(state.sessionDetail?.draftProject == project)
    let store = store(state, haptics: LockIsolated([]))
    await store.send(.drawerCallTapped)
    await store.receive(.sessionDetail(.presented(.voiceTapped)))
    #expect(store.state.sessionDetail?.voice?.target.directory == "/work/app")
    #expect(store.state.isDrawerOpen)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func aDraftWithNoProjectFallsBackToTheLastViewedSession() async {
    voiceSetUp(true)
    defer { voiceSetUp(false) }
    var state = home(projects: [], lastViewed: "ses_older")
    state.sessionDetail = state.makeDraft()
    #expect(state.sessionDetail?.draftProject == nil)
    let store = store(state, haptics: LockIsolated([]))
    await store.send(.drawerCallTapped)
    #expect(store.state.sessionDetail?.session?.id == "ses_older")
    await store.receive(.sessionDetail(.presented(.voiceTapped)))
    #expect(store.state.sessionDetail?.voice?.target.sessionID == "ses_older")
    await store.skipInFlightEffects(strict: false)
  }

  /// A draft with no project and no session to fall back on would open
  /// the project picker behind the drawer: the drawer offers no call.
  @Test func aDraftWithNoProjectAndNoSessionsOffersNoCall() async {
    voiceSetUp(true)
    defer { voiceSetUp(false) }
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    state.isDrawerOpen = true
    state.sessionDetail = state.makeDraft()
    #expect(state.sessionDetail?.draftProject == nil)
    #expect(!state.drawerShowsCallButton)
    let store = store(state, haptics: LockIsolated([]))
    await store.send(.drawerCallTapped)
    #expect(store.state.sessionDetail?.voice == nil)
    #expect(store.state.sessionDetail?.activePicker == nil)
  }

  /// A pushed subagent's own call button: it asks the root for the call,
  /// aimed at the subagent on top.
  @Test func aPushedSubagentCallsThroughItsOwnCallButton() async {
    voiceSetUp(true)
    defer { voiceSetUp(false) }
    let child = OpenCodeSession(id: "ses_child", title: "Explore", projectID: "prj_app", directory: "/work/app", updatedAt: Date(timeIntervalSince1970: 400), parentID: "ses_newer")
    var state = home()
    state.sessionDetail = SessionFeature.State(server: server, session: newer, cachedItems: [])
    state.pushSubagent(child)
    let top = state.subagentStack.ids.last!
    let store = store(state, haptics: LockIsolated([]))
    await store.send(.drawerCallTapped)
    await store.receive(.subagentStack(.element(id: top, action: .voiceTapped)))
    await store.receive(.subagentStack(.element(id: top, action: .delegate(.callRequested))))
    #expect(store.state.sessionDetail?.voice?.target.sessionID == "ses_child")
    #expect(store.state.isDrawerOpen)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func nothingBehindTheDrawerFallsBackToTheNewestSession() async {
    voiceSetUp(true)
    defer { voiceSetUp(false) }
    var state = home()
    state.sessionDetail = nil
    let store = store(state, haptics: LockIsolated([]))
    await store.send(.drawerCallTapped)
    #expect(store.state.sessionDetail?.session?.id == "ses_newer")
    await store.receive(.sessionDetail(.presented(.voiceTapped)))
    #expect(store.state.sessionDetail?.voice?.target.sessionID == "ses_newer")
    await store.skipInFlightEffects(strict: false)
  }

  /// During a call the button stays and shows it: a tap grows the orb into
  /// the call's card (never a second call, never an End), with the orb's own
  /// tap haptic. Once the call ends it offers a call again.
  @Test func theButtonShowsTheLiveCallAndATapBringsItForward() async {
    voiceSetUp(true)
    defer { voiceSetUp(false) }
    var state = home()
    state.sessionDetail = SessionFeature.State(server: server, session: newer, cachedItems: [])
    #expect(state.drawerShowsCallButton)
    #expect(!state.drawerCallIsLive)
    var voice = VoiceFeature.State(server: server, session: newer)
    voice.phase = .live
    state.sessionDetail?.voice = voice
    #expect(state.drawerShowsCallButton)
    #expect(state.drawerCallIsLive)

    let log = LockIsolated<[String]>([])
    let store = store(state, haptics: log)
    await store.send(.drawerCallTapped)
    await store.receive(.sessionDetail(.presented(.voice(.presented(.floatingStage(.orbTapped))))))
    #expect(store.state.sessionDetail?.voice?.phase == .live, "Still the same call")
    #expect(store.state.sessionDetail?.voice?.floatingStage.stage == .card, "The orb grew into its card")
    #expect(log.value == ["tap"], "The orb's own tap, nothing of the drawer's")

    // Ended, it shows the call until the call lets go of the screen.
    state.sessionDetail?.voice?.phase = .ended
    #expect(state.drawerCallIsLive)
    state.sessionDetail?.voice = nil
    #expect(state.drawerShowsCallButton)
    #expect(!state.drawerCallIsLive)
  }

  /// A live call shows even with Voice since turned off: the button is how
  /// to find it.
  @Test func aLiveCallShowsWithVoiceOff() {
    voiceSetUp(false)
    var state = home()
    state.sessionDetail = SessionFeature.State(server: server, session: newer, cachedItems: [])
    #expect(!state.drawerShowsCallButton)
    var voice = VoiceFeature.State(server: server, session: newer)
    voice.phase = .live
    state.sessionDetail?.voice = voice
    #expect(state.drawerShowsCallButton)
  }

  @Test func theButtonOnlyShowsWithVoiceSetUp() async {
    voiceSetUp(false)
    var state = home()
    state.sessionDetail = SessionFeature.State(server: server, session: newer, cachedItems: [])
    #expect(!state.drawerShowsCallButton)
    voiceSetUp(true)
    defer { voiceSetUp(false) }
    #expect(state.drawerShowsCallButton)
  }

  @Test func itDoesNothingWhileDisconnected() async {
    voiceSetUp(true)
    defer { voiceSetUp(false) }
    var state = home()
    state.sessionDetail = SessionFeature.State(server: server, session: newer, cachedItems: [])
    state.connectionStatus = .disconnected
    let log = LockIsolated<[String]>([])
    let store = store(state, haptics: log)
    await store.send(.drawerCallTapped)
    #expect(store.state.sessionDetail?.voice == nil)
    #expect(log.value.isEmpty)
  }
}
