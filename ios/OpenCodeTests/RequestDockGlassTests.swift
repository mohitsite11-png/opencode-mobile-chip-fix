import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// #359: a folded question's glass is its bar's, however the fold got there.
/// The session's glass (`requestPanelHeight`) is view state written from the
/// panel's geometry, so these host the session screen and read the room it
/// keeps from the transcript's bottom inset, which rides the glass.
@MainActor
struct RequestDockGlassTests {
  private static let session = OpenCodeSession(id: "ses_glass", title: "Glass", projectID: "proj", directory: "/tmp/glass", updatedAt: .now)
  private static let other = OpenCodeSession(id: "ses_glass_other", title: "Other", projectID: "proj", directory: "/tmp/glass", updatedAt: .now)

  private static func question(_ id: String, sessionID: String) -> OpenCodeFormRequest {
    try! JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"{"id":"\#(id)","sessionID":"\#(sessionID)","title":"Questions","metadata":{"kind":"question"},"fields":[{"key":"q0","type":"string","title":"Interface","description":"How should we handle approval requests?","options":[{"value":"native","label":"Use native controls","description":"A focused sheet with clear choices and safe actions."},{"value":"dock","label":"Keep the compact dock","description":"Keep requests below the conversation."}],"custom":true},{"key":"q1","type":"string","title":"Verification","description":"What should we verify?","custom":true}]}"#.utf8))
  }

  private static func state(_ session: OpenCodeSession = session, requestID: String = "frm_glass", collapsed: Bool) -> SessionFeature.State {
    let question = question(requestID, sessionID: session.id)
    var state = SessionFeature.State(server: .init(url: "http://127.0.0.1:4105", username: "", password: ""), session: session, cachedItems: [])
    state.formRequests = [question]
    state.formAnswers[question.id] = question.defaultAnswers
    if collapsed { state.requestDock.collapsedRequestIDs = [question.id] }
    state.beginAnswering()
    return state
  }

  /// The session screen in a window, its state changed only by `apply`:
  /// what the reducer would leave after each event, with no effects.
  private final class Screen {
    let store: StoreOf<SessionFeature>
    let window: UIWindow
    let host: UIHostingController<SessionView>
    private let steps = Steps()

    /// Changes waiting for the action that applies them, on the main thread.
    private final class Steps: @unchecked Sendable {
      var pending: [String: (inout SessionFeature.State) -> Void] = [:]
    }

    init(_ initial: SessionFeature.State) throws {
      let steps = steps
      store = Store(initialState: initial) {
        Reduce<SessionFeature.State, SessionFeature.Action> { state, action in
          if case let .requestDock(.collapseChanged(key, _)) = action,
             let step = steps.pending.removeValue(forKey: key) {
            step(&state)
          }
          return .none
        }
      }
      let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
      host = UIHostingController(rootView: SessionView(store: store))
      window.rootViewController = host
      window.makeKeyAndVisible()
    }

    func close() {
      window.isHidden = true
      window.rootViewController = nil
    }

    func apply(_ change: @escaping (inout SessionFeature.State) -> Void) {
      let key = "step-\(UUID().uuidString)"
      steps.pending[key] = change
      store.send(.requestCollapseChanged(requestID: key, collapsed: true))
    }

    /// A few frames, as the run loop gives them.
    func frames(_ count: Int) async throws {
      for _ in 0..<count {
        try await Task.sleep(for: .milliseconds(16))
        host.view.layoutIfNeeded()
      }
    }

    /// The room the composer takes from the transcript, once its glass is at rest.
    func settledRoom() async throws -> CGFloat {
      var last: CGFloat = -1
      var still = 0
      for _ in 0..<80 where still < 6 {
        try await Task.sleep(for: .milliseconds(50))
        host.view.layoutIfNeeded()
        let now = try room()
        still = abs(now - last) < 0.5 ? still + 1 : 0
        last = now
      }
      return last
    }

    private func room() throws -> CGFloat {
      func transcript(in view: UIView) -> UICollectionView? {
        if let list = view as? TranscriptCollectionView { return list }
        for child in view.subviews { if let found = transcript(in: child) { return found } }
        return nil
      }
      return try #require(transcript(in: window)).contentInset.bottom
    }
  }

  /// The glass a question folded on screen keeps: the reference the others match.
  private func foldedOnScreen() async throws -> (open: CGFloat, folded: CGFloat) {
    let screen = try Screen(Self.state(collapsed: false))
    defer { screen.close() }
    let open = try await screen.settledRoom()
    screen.apply { $0.requestDock.collapsedRequestIDs = ["frm_glass"] }
    let folded = try await screen.settledRoom()
    #expect(open - folded > 100, "Folding gives the transcript back the panel's room (open \(open), folded \(folded))")
    return (open, folded)
  }

  /// Simon's state: a subagent opened from its parent, whose question it
  /// keeps folded (`pushSubagent`), mounts a new screen already folded. Its
  /// panel laid out open for a pass before its fold arrived, and that pass's
  /// height reached the glass after the fold's: the glass stayed open over
  /// the bar.
  @Test func aScreenOpeningOnAFoldedQuestionKeepsTheBarsGlass() async throws {
    let reference = try await foldedOnScreen()
    let screen = try Screen(Self.state(collapsed: true))
    defer { screen.close() }
    let room = try await screen.settledRoom()
    #expect(abs(room - reference.folded) < 1, "Folded from its first frame, the glass is the bar's (\(room), folded \(reference.folded), open \(reference.open))")
  }

  /// The screen swaps in place to another session whose question was left
  /// folded (a switch back, Catch Up), while a request stays docked
  /// throughout: the panel stays mounted and takes the new fold in the same
  /// pass as the new question.
  @Test func aSessionComingBackFoldedOverAnOpenOneKeepsTheBarsGlass() async throws {
    let reference = try await foldedOnScreen()
    let screen = try Screen(Self.state(collapsed: false))
    defer { screen.close() }
    _ = try await screen.settledRoom()
    screen.apply { $0 = Self.state(Self.other, requestID: "frm_glass_other", collapsed: true) }
    let room = try await screen.settledRoom()
    #expect(abs(room - reference.folded) < 1, "The session came back folded: the glass is the bar's (\(room), folded \(reference.folded))")
  }

  /// The composer stops answering while the question is still pending and
  /// drawn as it fades (a message's recording carried in, the dock ending
  /// for a moment); meanwhile it folds, and the panel's shrink isn't the
  /// glass's to follow. Answering again before the leave is over, the panel
  /// is the same height it shrank to, so no new height ever arrives: the
  /// glass takes the panel as laid out when the request docks again.
  @Test func aQuestionDockingAgainMidLeaveTakesTheGlassOfItsFold() async throws {
    let reference = try await foldedOnScreen()
    let screen = try Screen(Self.state(collapsed: false))
    defer { screen.close() }
    _ = try await screen.settledRoom()
    screen.apply { $0.endAnswering() }
    try await screen.frames(3)
    screen.apply { $0.requestDock.collapsedRequestIDs = ["frm_glass"] }
    try await screen.frames(3)
    screen.apply { $0.beginAnswering() }
    let room = try await screen.settledRoom()
    #expect(abs(room - reference.folded) < 1, "Docked again, folded: the glass is the bar's (\(room), folded \(reference.folded), open \(reference.open))")
  }

  /// The reducer's side of a long absence: leaving the app, the stream
  /// dropping, coming back and the requests read again leave a folded
  /// question docked, folded, on its page, with its answer, every step of
  /// the way. Nothing here ends answering or refolds it, so the glass has
  /// only the fold the view already drew (a cold launch reads the same).
  @Test func aFoldedQuestionStaysDockedAndFoldedThroughALongAbsence() async {
    var initial = Self.state(collapsed: true)
    let question = initial.formRequests[0]
    initial.formAnswers[question.id]?["q0"] = .string("native")
    initial.questionPageIndices[question.id] = 1
    initial.hasLoadedPendingRequests = true
    initial.requestArrivalsAreLive = true
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: [question]) }
    }
    let docked = { (state: SessionFeature.State) in
      #expect(state.isAnsweringRequest)
      #expect(state.dockRequestID == question.id)
      #expect(state.requestDock.collapsedRequestIDs == [question.id])
      #expect(state.questionPageIndices[question.id] == 1)
      #expect(state.formAnswers[question.id]?["q0"] == .string("native"))
    }
    await store.send(.sceneActiveChanged(false)) {
      $0.isSceneActive = false
    }
    await store.send(.sceneEnteredBackground) {
      $0.isBackgrounded = true
    }
    await store.send(.requestsConnectionChanged(false)) {
      $0.requestsConnectionIsAvailable = false
      $0.requestArrivalsAreLive = false
      $0.requestFailureAwaitingReconnect = true
    }
    docked(store.state)
    await store.send(.sceneActiveChanged(true)) {
      $0.isSceneActive = true
      $0.isBackgrounded = false
    }
    // The requests read again on the return: the same question, as the
    // server lists it.
    await store.send(.pendingRequestsResponse(sessionID: Self.session.id, .success(.init(permissions: [], forms: [question])))) {
      $0.requestFailureAwaitingReconnect = false
      $0.requestArrivalsAreLive = true
    }
    docked(store.state)
  }

  /// And the other way: a folded question opening while it isn't docked
  /// grows the glass back with it when it docks again.
  @Test func aQuestionDockingAgainMidLeaveOpenTakesTheOpenPanelsGlass() async throws {
    let reference = try await foldedOnScreen()
    let screen = try Screen(Self.state(collapsed: false))
    defer { screen.close() }
    _ = try await screen.settledRoom()
    screen.apply { $0.requestDock.collapsedRequestIDs = ["frm_glass"] }
    _ = try await screen.settledRoom()
    screen.apply { $0.endAnswering() }
    try await screen.frames(3)
    screen.apply { $0.requestDock.collapsedRequestIDs = [] }
    try await screen.frames(3)
    screen.apply { $0.beginAnswering() }
    let room = try await screen.settledRoom()
    #expect(abs(room - reference.open) < 1, "Docked again, open: the glass is the open panel's (\(room), open \(reference.open))")
  }
}
