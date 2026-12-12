import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The away rule (`HomeFeature.newSessionAfterAway`) through the scene
/// actions a phone really sends: a shorter absence, however it happens,
/// returns to the session that was open; a longer one opens the new session
/// on the way in (`sceneWillEnterForeground`), before the app is active.
/// All under Open at Launch's New Session; Last Session never switches.
nonisolated private let awayStart = Date(timeIntervalSince1970: 50_000)

extension HomeFeatureTests {
  private func homeOnSession() -> (HomeFeature.State, OpenCodeSession) {
    let server = OpenCodeServer(url: "https://saved.example", username: "", password: "")
    let session = OpenCodeSession(id: "ses_open", title: "Open", projectID: "p", directory: "/p", updatedAt: .now)
    let other = OpenCodeSession(id: "ses_other", title: "Other", projectID: "p", directory: "/p", updatedAt: .now)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session, other], activeSessionIDs: []))
    state.$openAtLaunchChoices.withLock { $0[server.persistenceID] = .newSession }
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = session.id }
    state.restoreInitialSession()
    // Cached, so a tap opens it at once.
    state.transcriptCache[other.id] = [.userText(id: "m_other", text: "Other")]
    return (state, session)
  }

  private func awayStore(_ state: HomeFeature.State, clock now: LockIsolated<Date>) -> TestStoreOf<HomeFeature> {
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

  /// Leave, come back 29 min 59 s later: the same session, nothing kept.
  @Test func aShortAbsenceThroughTheBackgroundKeepsTheSession() async {
    let (state, session) = homeOnSession()
    let now = LockIsolated(awayStart)
    let store = awayStore(state, clock: now)
    store.exhaustivity = .on
    await store.send(.sceneEnteredBackground) {
      $0.connection.isInBackground = true
      $0.appLeft(at: awayStart)
    }
    now.setValue(awayStart.addingTimeInterval(HomeFeature.newSessionAfterAway - 1))
    await store.send(.sceneBecameActive) {
      $0.connection.isInBackground = false
      $0.forgetAppLeft()
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    #expect(store.state.sessionDetail?.session?.id == session.id)
    #expect(store.state.appLeftAt == nil)
    await store.skipInFlightEffects()
  }

  /// Several short absences that add up past the threshold are each timed on
  /// their own: the second return measures from the second leave.
  @Test func shortAbsencesNeverAddUp() async {
    let (state, session) = homeOnSession()
    let now = LockIsolated(awayStart)
    let store = awayStore(state, clock: now)
    store.exhaustivity = .off(showSkippedAssertions: false)
    for round in 0..<4 {
      let leave = awayStart.addingTimeInterval(Double(round) * 20 * 60)
      now.setValue(leave)
      await store.send(.sceneEnteredBackground)
      #expect(store.state.appLeftAt == leave)
      now.setValue(leave.addingTimeInterval(15 * 60))
      await store.send(.sceneBecameActive)
      #expect(store.state.appLeftAt == nil)
      #expect(store.state.sessionDetail?.session?.id == session.id, "round \(round)")
    }
    await store.skipInFlightEffects()
  }

  /// Back after the threshold: the new session opens on the way in
  /// (background → inactive), before the app's first frame, so becoming
  /// active has nothing left to change.
  @Test func aLongAbsenceOpensTheNewSessionBeforeTheAppIsActive() async {
    let (state, session) = homeOnSession()
    let now = LockIsolated(awayStart)
    let store = awayStore(state, clock: now)
    await store.send(.sceneEnteredBackground) {
      $0.connection.isInBackground = true
      $0.appLeft(at: awayStart)
    }
    now.setValue(awayStart.addingTimeInterval(HomeFeature.newSessionAfterAway))
    await store.send(.sceneWillEnterForeground) {
      $0.forgetAppLeft()
      $0.sessionDetail = $0.makeDraft(reason: "you came back after a while")
    }
    #expect(store.state.sessionDetail?.isDraft == true)
    #expect(store.state.lastViewedSessionIDs[store.state.server.persistenceID] == session.id, "Last Viewed still names it")
    let draft = store.state.sessionDetail
    await store.send(.sceneBecameActive) {
      $0.connection.isInBackground = false
    }
    #expect(store.state.sessionDetail == draft, "Becoming active doesn't switch again")
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.skipInFlightEffects()
  }

  /// Back after 29 min 59 s: the way in keeps the session and forgets the
  /// leave, so becoming active a moment later (past the threshold) can't switch.
  @Test func aShortAbsenceKeepsTheSessionOnTheWayIn() async {
    let (state, session) = homeOnSession()
    let now = LockIsolated(awayStart)
    let store = awayStore(state, clock: now)
    await store.send(.sceneEnteredBackground) {
      $0.connection.isInBackground = true
      $0.appLeft(at: awayStart)
    }
    now.setValue(awayStart.addingTimeInterval(HomeFeature.newSessionAfterAway - 1))
    await store.send(.sceneWillEnterForeground) {
      $0.forgetAppLeft()
    }
    now.setValue(awayStart.addingTimeInterval(HomeFeature.newSessionAfterAway + 1))
    await store.send(.sceneBecameActive) {
      $0.connection.isInBackground = false
    }
    #expect(store.state.sessionDetail?.session?.id == session.id)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.skipInFlightEffects()
  }

  /// A return that never reports the way in (background straight to
  /// active) still opens the new session when it becomes active.
  @Test func becomingActiveStillDecidesWhenTheWayInWasMissed() async {
    let (state, _) = homeOnSession()
    let now = LockIsolated(awayStart)
    let store = awayStore(state, clock: now)
    await store.send(.sceneEnteredBackground) {
      $0.connection.isInBackground = true
      $0.appLeft(at: awayStart)
    }
    now.setValue(awayStart.addingTimeInterval(HomeFeature.newSessionAfterAway))
    await store.send(.sceneBecameActive) {
      $0.connection.isInBackground = false
      $0.forgetAppLeft()
      $0.sessionDetail = $0.makeDraft(reason: "you came back after a while")
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.skipInFlightEffects()
  }

  /// A session opened while away (a notification or link handled before the
  /// way in) wins: the long absence doesn't replace it.
  @Test func aSessionOpenedWhileAwayWinsOnTheWayIn() async {
    let (state, _) = homeOnSession()
    let now = LockIsolated(awayStart)
    let store = awayStore(state, clock: now)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sceneEnteredBackground)
    await store.send(.sessionTapped("ses_other"))
    #expect(store.state.sessionDetail?.session?.id == "ses_other")
    now.setValue(awayStart.addingTimeInterval(10 * HomeFeature.newSessionAfterAway))
    await store.send(.sceneWillEnterForeground)
    await store.send(.sceneBecameActive)
    #expect(store.state.sessionDetail?.session?.id == "ses_other")
    #expect(store.state.appLeftAt == nil)
    await store.skipInFlightEffects()
  }

  /// A notification or link tapped to come back, handled after the way in,
  /// still opens its session over the new one.
  @Test func aTapHandledAfterTheWayInStillWins() async {
    let (state, _) = homeOnSession()
    let now = LockIsolated(awayStart)
    let store = awayStore(state, clock: now)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sceneEnteredBackground)
    now.setValue(awayStart.addingTimeInterval(2 * HomeFeature.newSessionAfterAway))
    await store.send(.sceneWillEnterForeground)
    #expect(store.state.sessionDetail?.isDraft == true)
    await store.send(.sessionTapped("ses_other"))
    await store.send(.sceneBecameActive)
    #expect(store.state.sessionDetail?.session?.id == "ses_other")
    await store.skipInFlightEffects()
  }

  /// A live call keeps its screen however long the app was away.
  @Test func aLiveCallKeepsItsSessionOnTheWayIn() async {
    var (state, session) = homeOnSession()
    let server = state.server
    state.sessionDetail?.voice = VoiceFeature.State(server: server, session: session)
    let now = LockIsolated(awayStart)
    let store = awayStore(state, clock: now)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sceneEnteredBackground)
    now.setValue(awayStart.addingTimeInterval(2 * HomeFeature.newSessionAfterAway))
    await store.send(.sceneWillEnterForeground)
    #expect(store.state.sessionDetail?.session?.id == session.id)
    #expect(store.state.appLeftAt == nil)
    await store.skipInFlightEffects()
  }

  /// Control Center, Notification Center, a Face ID sheet or an app switcher
  /// peek make the scene inactive, never background: nothing is timed.
  @Test func anInactiveGlanceIsNotAnAbsence() async {
    var (state, session) = homeOnSession()
    state.connection.isEventStreamLive = true
    let now = LockIsolated(awayStart.addingTimeInterval(10 * HomeFeature.newSessionAfterAway))
    let store = awayStore(state, clock: now)
    await store.send(.sceneBecameActive)
    #expect(store.state.sessionDetail?.session?.id == session.id)
    await store.finish()
  }

  /// iOS ended the app in the background; launching it 10 minutes after
  /// leaving restores the session, and the launch forgets the leave so no
  /// later return or Home rebuild reads it again.
  @Test func relaunchingAfterAShortAbsenceRestoresTheSession() async {
    var (leaving, session) = homeOnSession()
    leaving.appLeft(at: awayStart)
    let relaunched = withDependencies {
      $0.appAwayDate = .constant(awayStart.addingTimeInterval(10 * 60))
    } operation: {
      homeOnSession().0
    }
    #expect(relaunched.sessionDetail?.session?.id == session.id)
    #expect(relaunched.appLeftAt == awayStart, "Until Home's task runs")

    let now = LockIsolated(awayStart.addingTimeInterval(10 * 60))
    let store = awayStore(relaunched, clock: now)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.task)
    #expect(store.state.appLeftAt == nil)
    // Hours later, a Home rebuilt from a fresh snapshot (a reconnect) still
    // restores the session: nothing stale is left to read.
    let rebuilt = withDependencies {
      $0.appAwayDate = .constant(awayStart.addingTimeInterval(10 * HomeFeature.newSessionAfterAway))
    } operation: {
      homeOnSession().0
    }
    #expect(rebuilt.sessionDetail?.session?.id == session.id)
    await store.skipInFlightEffects()
  }
}
