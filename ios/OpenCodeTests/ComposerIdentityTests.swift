import ComposableArchitecture
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
@Suite(.serialized)
struct ComposerIdentityTests {
  @Test func pushingAndPoppingSubagentKeepsComposerStructuralIdentity() throws {
    let state = makeSessionState(
      id: "ses_identity",
      title: "Identity check",
      isRunning: true,
      queuedInputs: [OpenCodePendingInput(id: "msg_q", text: "Queued", delivery: .queue)]
    )

    let sessionStore = Store(initialState: state) {
      Reduce<SessionFeature.State, SessionFeature.Action> { state, action in
        if case .refreshRequestsTapped = action {
          state.isCovered.toggle()
        }
        return .none
      }
    }

    let hosted = try TestWindowHost(SessionView(store: sessionStore))
    defer { hosted.close() }

    func findTextView(in view: UIView) -> ImagePasteTextView? {
      if let textView = view as? ImagePasteTextView { return textView }
      for subview in view.subviews {
        if let found = findTextView(in: subview) { return found }
      }
      return nil
    }

    hosted.pump()
    let initialTextView = try #require(findTextView(in: hosted.host.view))
    let initialTextID = ObjectIdentifier(initialTextView)

    // Push subagent (`store.isCovered` flips false -> true).
    sessionStore.send(.refreshRequestsTapped)
    hosted.pump()
    #expect(sessionStore.isCovered == true)
    let coveredTextView = try #require(findTextView(in: hosted.host.view))
    #expect(ObjectIdentifier(coveredTextView) == initialTextID, "Pushing a subagent must not recreate the composer UITextView")
    #expect(coveredTextView.window != nil)

    // Pop subagent (`store.isCovered` flips true -> false).
    sessionStore.send(.refreshRequestsTapped)
    hosted.pump()
    #expect(sessionStore.isCovered == false)
    let poppedTextView = try #require(findTextView(in: hosted.host.view))
    #expect(ObjectIdentifier(poppedTextView) == initialTextID, "Popping a subagent must not recreate the composer UITextView")
  }

  private func makeSessionState(
    id: String,
    title: String,
    isRunning: Bool = false,
    queuedInputs: [OpenCodePendingInput] = []
  ) -> SessionFeature.State {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(
      id: id,
      title: title,
      projectID: "prj_1",
      directory: "/project",
      updatedAt: Date(timeIntervalSince1970: 100)
    )
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "u1", text: "Hello")],
      isRunning: isRunning
    )
    state.readsOnView = false
    state.queuedInputs = queuedInputs
    return state
  }
}

/// A 430 × 932 key window on the test scene hosting `rootView`.
@MainActor
struct TestWindowHost<Content: View> {
  let window: UIWindow
  let host: UIHostingController<Content>

  init(_ rootView: Content) throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
    host = UIHostingController(rootView: rootView)
    window.rootViewController = host
    window.makeKeyAndVisible()
  }

  /// Lays out, lets 20 ms of real frames run, and lays out again.
  func pump() {
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    host.view.layoutIfNeeded()
  }

  /// Renders one SwiftUI frame `seconds` of animation time after the last,
  /// without running the run loop or reading the wall clock.
  func render(seconds: Double) {
    guard let view = host.view as? _UIHostingView<Content> else {
      Issue.record("UIHostingController's view isn't a _UIHostingView")
      return
    }
    view._renderForTest(interval: seconds)
  }

  func close() {
    window.isHidden = true
  }
}
