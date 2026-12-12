import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Open at Launch (Settings › Sessions, and the ⋯ menu's toggle): per server,
/// what a launch or a long absence opens. New Session, Last Session (the
/// default), or one chosen session; anything opened on the way in wins.
nonisolated private let leftAt = Date(timeIntervalSince1970: 80_000)

extension HomeFeatureTests {
  private static let launchServer = OpenCodeServer(url: "https://launch.example", username: "", password: "")
  private static let openSession = OpenCodeSession(id: "ses_open", title: "Open", projectID: "p", directory: "/p", updatedAt: .now)
  private static let homeSession = OpenCodeSession(id: "ses_home", title: "Home", projectID: "p", directory: "/p", updatedAt: .now)
  private static let otherSession = OpenCodeSession(id: "ses_other", title: "Other", projectID: "p", directory: "/p", updatedAt: .now)
  private static let launchSnapshot = OpenCodeHomeSnapshot(
    projects: [], sessions: [openSession, homeSession, otherSession], activeSessionIDs: []
  )

  private func setChoice(_ choice: OpenAtLaunch?, server: OpenCodeServer = launchServer) {
    @Shared(.openAtLaunchChoices) var choices
    $choices.withLock { $0[server.persistenceID] = choice }
  }

  /// On `ses_open`, with Home and Other cached so opening them is immediate.
  private func launchHome(server: OpenCodeServer = launchServer) -> HomeFeature.State {
    var state = HomeFeature.State(server: server, snapshot: Self.launchSnapshot)
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = Self.openSession.id }
    state.restoreInitialSession()
    state.transcriptCache[Self.homeSession.id] = [.userText(id: "m_home", text: "Home")]
    state.transcriptCache[Self.otherSession.id] = [.userText(id: "m_other", text: "Other")]
    return state
  }

  /// A cold launch `away` after leaving, Last Viewed naming `ses_open`
  /// unless `remembered` is false.
  private func coldLaunch(away: TimeInterval, remembered: Bool = true) -> HomeFeature.State {
    @Shared(.lastViewedSessionIDs) var lastViewed
    @Shared(.appLeftAt) var appLeft
    $lastViewed.withLock { $0[Self.launchServer.persistenceID] = remembered ? Self.openSession.id : nil }
    $appLeft.withLock { $0 = leftAt }
    return withDependencies {
      $0.appAwayDate = .constant(leftAt.addingTimeInterval(away))
    } operation: {
      HomeFeature.State(server: Self.launchServer, snapshot: Self.launchSnapshot)
    }
  }

  private func launchStore(_ state: HomeFeature.State, clock now: LockIsolated<Date>) -> TestStoreOf<HomeFeature> {
    TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.appAwayDate = DateGenerator { now.value }
      $0.serverLink.streamSilence = { _ in nil }
      $0.continuousClock = TestClock()
      $0.openCodeClient.events = { _ in AsyncThrowingStream { $0.finish() } }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "offline") }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
  }

  /// Leaves on `ses_open` and comes back `away` later, on the way in.
  private func leaveAndReturn(
    _ store: TestStoreOf<HomeFeature>, clock now: LockIsolated<Date>, away: TimeInterval,
    _ change: @escaping (inout HomeFeature.State) -> Void
  ) async {
    await store.send(.sceneEnteredBackground) {
      $0.connection.isInBackground = true
      $0.appLeft(at: leftAt)
    }
    now.setValue(leftAt.addingTimeInterval(away))
    await store.send(.sceneWillEnterForeground) {
      $0.forgetAppLeft()
      change(&$0)
    }
  }

  // MARK: The default

  /// Nobody chose: Last Session, the one constant to flip back.
  @Test func openAtLaunchDefaultsToLastSession() {
    #expect(OpenAtLaunch.defaultBase == .lastSession)
    #expect(OpenAtLaunch.stored(serverID: Self.launchServer.persistenceID) == .lastSession)
    #expect(launchHome().openAtLaunch == .lastSession)
  }

  // MARK: Each choice on a cold launch

  @Test func coldLaunchUnderNewSession() {
    setChoice(.newSession)
    #expect(coldLaunch(away: 60).sessionDetail?.session?.id == Self.openSession.id, "Within the hour, Last Viewed")
    #expect(coldLaunch(away: HomeFeature.newSessionAfterAway).sessionDetail?.isDraft == true, "After the hour, a new session")
    #expect(coldLaunch(away: 60, remembered: false).sessionDetail?.isDraft == true, "Nothing remembered")
  }

  @Test func coldLaunchUnderLastSession() {
    setChoice(.lastSession)
    #expect(coldLaunch(away: 60).sessionDetail?.session?.id == Self.openSession.id)
    #expect(coldLaunch(away: 10 * HomeFeature.newSessionAfterAway).sessionDetail?.session?.id == Self.openSession.id,
            "However long it was away")
    #expect(coldLaunch(away: 60, remembered: false).sessionDetail?.isDraft == true, "Nothing to restore")
  }

  @Test func coldLaunchUnderAChosenSession() {
    setChoice(.session(Self.homeSession.id, unchecked: .newSession))
    #expect(coldLaunch(away: 60).sessionDetail?.session?.id == Self.openSession.id, "Within the hour, Last Viewed")
    let later = coldLaunch(away: HomeFeature.newSessionAfterAway)
    #expect(later.sessionDetail?.session?.id == Self.homeSession.id, "After the hour")
    #expect(later.lastViewedSessionIDs[Self.launchServer.persistenceID] == Self.homeSession.id)
    #expect(coldLaunch(away: 60, remembered: false).sessionDetail?.session?.id == Self.homeSession.id, "Nothing remembered")
  }

  // MARK: Each choice coming back after the hour

  @Test func aLongAbsenceUnderNewSessionOpensANewSession() async {
    setChoice(.newSession)
    let now = LockIsolated(leftAt)
    let store = launchStore(launchHome(), clock: now)
    await leaveAndReturn(store, clock: now, away: HomeFeature.newSessionAfterAway) {
      $0.sessionDetail = $0.makeDraft(reason: "you came back after a while")
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.skipInFlightEffects()
  }

  @Test func aLongAbsenceUnderLastSessionStaysPut() async {
    setChoice(.lastSession)
    let now = LockIsolated(leftAt)
    let store = launchStore(launchHome(), clock: now)
    await leaveAndReturn(store, clock: now, away: 10 * HomeFeature.newSessionAfterAway) { _ in }
    await store.send(.sceneBecameActive) {
      $0.connection.isInBackground = false
    }
    #expect(store.state.sessionDetail?.session?.id == Self.openSession.id)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.skipInFlightEffects()
  }

  /// The chosen session opens on the way in and becomes Last Viewed;
  /// becoming active doesn't switch again.
  @Test func aLongAbsenceOpensTheChosenSession() async {
    setChoice(.session(Self.homeSession.id, unchecked: .lastSession))
    let serverID = Self.launchServer.persistenceID
    let now = LockIsolated(leftAt)
    let store = launchStore(launchHome(), clock: now)
    await leaveAndReturn(store, clock: now, away: HomeFeature.newSessionAfterAway) {
      $0.$lastViewedSessionIDs.withLock { $0[serverID] = Self.homeSession.id }
      $0.markReadLocally(Self.homeSession)
      $0.sessionDetail = $0.makeDetail(
        for: Self.homeSession,
        cachedItems: $0.cachedTranscriptItems(for: Self.homeSession),
        reason: "you came back after a while"
      )
    }
    let opened = store.state.sessionDetail
    await store.send(.sceneBecameActive) {
      $0.connection.isInBackground = false
    }
    #expect(store.state.sessionDetail == opened)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.skipInFlightEffects()
  }

  /// A short absence keeps the session on screen under every choice.
  @Test func aShortAbsenceKeepsTheSessionUnderEveryChoice() async {
    for choice: OpenAtLaunch in [.newSession, .lastSession, .session(Self.homeSession.id, unchecked: .newSession)] {
      setChoice(choice)
      let now = LockIsolated(leftAt)
      let store = launchStore(launchHome(), clock: now)
      await leaveAndReturn(store, clock: now, away: HomeFeature.newSessionAfterAway - 1) { _ in }
      #expect(store.state.sessionDetail?.session?.id == Self.openSession.id, "\(choice)")
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.skipInFlightEffects()
    }
  }

  // MARK: Migration from #381

  /// #381 saved a bare session ID: it reads as that session (unchecking
  /// returns to the default) and opens after the hour; the next write moves
  /// it to the new key.
  @Test func aSessionSavedBy381MigratesToAChosenSession() async {
    let serverID = Self.launchServer.persistenceID
    @Shared(.openAtLaunchSessionIDs) var legacy
    $legacy.withLock { $0 = [serverID: Self.homeSession.id] }
    #expect(OpenAtLaunch.stored(serverID: serverID) == .session(Self.homeSession.id, unchecked: OpenAtLaunch.defaultBase))
    #expect(coldLaunch(away: HomeFeature.newSessionAfterAway).sessionDetail?.session?.id == Self.homeSession.id)

    let store = launchStore(launchHome(), clock: LockIsolated(leftAt))
    #expect(store.state.isOpenAtLaunch(Self.homeSession.id))
    await store.send(.toggleOpenAtLaunch(Self.homeSession.id)) {
      $0.$openAtLaunchSessionIDs.withLock { $0 = [:] }
      $0.$openAtLaunchChoices.withLock { $0[serverID] = OpenAtLaunch.defaultBase.choice }
    }
  }

  // MARK: The ⋯ menu's toggle with the setting

  /// Checking chooses the session over Last Session; moving keeps what it
  /// replaced; unchecking goes back to it.
  @Test func theMenuToggleReturnsToTheChoiceItReplaced() async {
    for base: OpenAtLaunch.Base in [.lastSession, .newSession] {
      setChoice(base.choice)
      let serverID = Self.launchServer.persistenceID
      let store = launchStore(launchHome(), clock: LockIsolated(leftAt))
      await store.send(.toggleOpenAtLaunch(Self.homeSession.id)) {
        $0.$openAtLaunchChoices.withLock { $0[serverID] = .session(Self.homeSession.id, unchecked: base) }
      }
      #expect(store.state.openAtLaunchTitle == "Home")
      await store.send(.toggleOpenAtLaunch(Self.otherSession.id)) {
        $0.$openAtLaunchChoices.withLock { $0[serverID] = .session(Self.otherSession.id, unchecked: base) }
      }
      #expect(!store.state.isOpenAtLaunch(Self.homeSession.id))
      await store.send(.toggleOpenAtLaunch(Self.otherSession.id)) {
        $0.$openAtLaunchChoices.withLock { $0[serverID] = base.choice }
      }
      #expect(store.state.openAtLaunchTitle == nil)
      // A session the list doesn't hold can't be chosen.
      await store.send(.toggleOpenAtLaunch("ses_missing"))
    }
  }

  /// The header's ⋯ menu reaches Home through the session's delegate.
  @Test func theSessionMenuChoosesTheSession() async {
    let store = launchStore(launchHome(), clock: LockIsolated(leftAt))
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.sessionMenu(.openAtLaunchTapped))))
    await store.receive(\.sessionDetail.presented.delegate.toggleOpenAtLaunch, Self.openSession.id)
    await store.receive(\.toggleOpenAtLaunch, Self.openSession.id)
    #expect(store.state.openAtLaunch == .session(Self.openSession.id, unchecked: .lastSession))
    await store.skipInFlightEffects()
  }

  /// Settings › Sessions: New Session or Last Session replaces a chosen
  /// session; picking the chosen one again changes nothing. This server only.
  @Test func settingsChoosesForThisServerOnly() async {
    let server = Self.launchServer
    let other = OpenCodeServer(url: "https://other.example", username: "", password: "")
    setChoice(.session("ses_home", unchecked: .lastSession))
    setChoice(.session("ses_far", unchecked: .newSession), server: other)
    @Shared(.openAtLaunchChoices) var choices
    let store = TestStore(initialState: HomeSettingsFeature.State(server: server)) { HomeSettingsFeature() }
    await store.send(.openAtLaunchChanged(.session("ses_home", unchecked: .lastSession)))
    #expect(choices[server.persistenceID] == .session("ses_home", unchecked: .lastSession))
    await store.send(.openAtLaunchChanged(.newSession))
    #expect(choices[server.persistenceID] == .newSession)
    await store.send(.openAtLaunchChanged(.lastSession))
    #expect(choices == [server.persistenceID: .lastSession, other.persistenceID: .session("ses_far", unchecked: .newSession)])
  }

  // MARK: What wins, and what's gone

  /// A session opened on the way in (a notification, a deep link) wins over
  /// the chosen session, before or after the way in. Links, notifications
  /// and intents all arrive as `sessionTapped` (`AppFeature`).
  @Test func aDeepLinkStillWinsOverTheChosenSession() async {
    for linkFirst in [true, false] {
      setChoice(.session(Self.homeSession.id, unchecked: .newSession))
      let now = LockIsolated(leftAt)
      let store = launchStore(launchHome(), clock: now)
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(.sceneEnteredBackground)
      now.setValue(leftAt.addingTimeInterval(2 * HomeFeature.newSessionAfterAway))
      if linkFirst {
        await store.send(.sessionTapped(Self.otherSession.id))
        await store.send(.sceneWillEnterForeground)
      } else {
        await store.send(.sceneWillEnterForeground)
        #expect(store.state.sessionDetail?.session?.id == Self.homeSession.id)
        await store.send(.sessionTapped(Self.otherSession.id))
      }
      await store.send(.sceneBecameActive)
      #expect(store.state.sessionDetail?.session?.id == Self.otherSession.id, "link first: \(linkFirst)")
      #expect(store.state.isOpenAtLaunch(Self.homeSession.id))
      await store.skipInFlightEffects()
    }
  }

  /// A deleted chosen session falls back to the choice it replaced (New
  /// Session here) and is cleared quietly.
  @Test func aDeletedChosenSessionFallsBackAndClears() async {
    setChoice(.session("ses_deleted", unchecked: .newSession))
    let serverID = Self.launchServer.persistenceID
    let now = LockIsolated(leftAt)
    let store = launchStore(launchHome(), clock: now)
    await leaveAndReturn(store, clock: now, away: HomeFeature.newSessionAfterAway) {
      $0.$openAtLaunchChoices.withLock { $0[serverID] = .newSession }
      $0.sessionDetail = $0.makeDraft(reason: "you came back after a while")
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.skipInFlightEffects()
  }

  /// An archived one clears too (to Last Session it replaced, which restores
  /// Last Viewed); a list not loaded yet can't say it's gone, so it stays.
  @Test func anArchivedChosenSessionClearsButAnUnloadedListKeepsIt() {
    var archived = Self.homeSession
    archived.archivedMilliseconds = 1
    let serverID = Self.launchServer.persistenceID
    setChoice(.session(archived.id, unchecked: .lastSession))
    @Shared(.lastViewedSessionIDs) var lastViewed
    $lastViewed.withLock { $0[serverID] = Self.openSession.id }
    let relaunched = withDependencies {
      $0.appAwayDate = .constant(leftAt.addingTimeInterval(HomeFeature.newSessionAfterAway))
    } operation: {
      var state = HomeFeature.State(
        server: Self.launchServer,
        snapshot: .init(projects: [], sessions: [Self.openSession, archived], activeSessionIDs: [])
      )
      state.appLeft(at: leftAt)
      state.restoreInitialSession()
      return state
    }
    #expect(relaunched.sessionDetail?.session?.id == Self.openSession.id)
    #expect(relaunched.openAtLaunch == .lastSession)

    setChoice(.session("ses_not_listed_yet", unchecked: .newSession))
    let unloaded = HomeFeature.State(server: Self.launchServer, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []), loaded: false)
    #expect(unloaded.sessionDetail?.isDraft == true)
    #expect(unloaded.openAtLaunch == .session("ses_not_listed_yet", unchecked: .newSession))
  }

  /// Deleting the chosen session returns to the choice it replaced.
  @Test func deletingTheChosenSessionReturnsToTheChoiceItReplaced() {
    setChoice(.session(Self.homeSession.id, unchecked: .newSession))
    var state = launchHome()
    state.purgeSession(Self.homeSession.id)
    #expect(state.openAtLaunch == .newSession)
  }

  // MARK: Per server

  /// Each server keeps its own: one server's choice never applies on
  /// another, and choosing on one leaves the other's alone.
  @Test func openAtLaunchIsPerServer() async {
    let other = OpenCodeServer(url: "https://other.example", username: "", password: "")
    setChoice(.session(Self.homeSession.id, unchecked: .lastSession))
    setChoice(.newSession, server: other)
    var state = launchHome(server: other)
    #expect(state.openAtLaunch == .newSession)
    state.appLeft(at: leftAt)
    let now = LockIsolated(leftAt.addingTimeInterval(HomeFeature.newSessionAfterAway))
    let store = launchStore(state, clock: now)
    await store.send(.sceneWillEnterForeground) {
      $0.forgetAppLeft()
      $0.sessionDetail = $0.makeDraft(reason: "you came back after a while")
    }
    await store.send(.toggleOpenAtLaunch(Self.otherSession.id)) {
      $0.$openAtLaunchChoices.withLock { $0[other.persistenceID] = .session(Self.otherSession.id, unchecked: .newSession) }
    }
    #expect(OpenAtLaunch.stored(serverID: Self.launchServer.persistenceID) == .session(Self.homeSession.id, unchecked: .lastSession))
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.skipInFlightEffects()
  }
}
