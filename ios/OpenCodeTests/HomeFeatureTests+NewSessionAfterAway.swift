import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Under Open at Launch's New Session, coming back after
/// `HomeFeature.newSessionAfterAway` opens a new session; a shorter absence
/// returns to the session that was open. (Last Session, the default, never
/// switches: HomeFeatureTests+OpenAtLaunch.)
extension HomeFeatureTests {
  private var leftAt: Date { Date(timeIntervalSince1970: 10_000) }
  private var longAbsence: TimeInterval { HomeFeature.newSessionAfterAway }

  private func homeShowingSession() -> (HomeFeature.State, OpenCodeSession) {
    let server = OpenCodeServer(url: "https://saved.example", username: "", password: "")
    let session = OpenCodeSession(id: "ses_open", title: "Open", projectID: "p", directory: "/p", updatedAt: .now)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.$openAtLaunchChoices.withLock { $0[server.persistenceID] = .newSession }
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = session.id }
    state.restoreInitialSession()
    return (state, session)
  }

  @Test func comingBackAfterALongAbsenceOpensANewSession() {
    var (state, session) = homeShowingSession()
    defer { state.forgetAppLeft() }
    #expect(state.sessionDetail?.session == session)

    state.appLeft(at: leftAt)
    state.returnedToApp(now: leftAt.addingTimeInterval(longAbsence - 1))
    #expect(state.sessionDetail?.session == session)
    #expect(state.appLeftAt == nil)

    state.appLeft(at: leftAt)
    state.returnedToApp(now: leftAt.addingTimeInterval(longAbsence))
    #expect(state.sessionDetail?.isDraft == true)
    #expect(state.appLeftAt == nil)
    #expect(state.lastViewedSessionIDs[state.server.persistenceID] == session.id, "Last Viewed still names it")
  }

  @Test func whatOpensOnTheWayBackWinsOverTheNewSession() {
    var (state, session) = homeShowingSession()
    defer { state.forgetAppLeft() }
    state.appLeft(at: leftAt)
    // A notification tapped to come back opens its session first.
    state.sessionDetail = state.makeDetail(for: session, cachedItems: [], reason: "a notification")
    state.returnedToApp(now: leftAt.addingTimeInterval(longAbsence * 2))
    #expect(state.sessionDetail?.session == session)
  }

  @Test func launchingAfterALongAbsenceOpensANewSession() {
    var (state, session) = homeShowingSession()
    defer { state.forgetAppLeft() }
    state.$appLeftAt.withLock { $0 = leftAt }

    withDependencies {
      $0.appAwayDate = .constant(leftAt.addingTimeInterval(longAbsence - 1))
    } operation: {
      state.restoreInitialSession()
    }
    #expect(state.sessionDetail?.session == session)

    withDependencies {
      $0.appAwayDate = .constant(leftAt.addingTimeInterval(longAbsence))
    } operation: {
      state.restoreInitialSession()
    }
    #expect(state.sessionDetail?.isDraft == true)
  }
}
