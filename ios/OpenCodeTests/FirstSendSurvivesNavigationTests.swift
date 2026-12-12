import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

/// Regression: a new session from the phone lost its first prompt when the
/// screen changed while the session was still being created (the create can
/// take seconds while a new folder's location boots). The effect was
/// cancelled between create and send, leaving an empty session and no error.
@Suite(.serialized)
struct FirstSendSurvivesNavigationTests {
  private func makeStore(
    projectID: String,
    createSession: @escaping @Sendable (OpenCodeServer, String, String?) async throws(OpenCodeClientError) -> OpenCodeSession,
    sendPrompt: @escaping @Sendable (OpenCodeServer, String, String, [OpenCodeOutgoingAttachment], [OpenCodeFileReference], String, OpenCodeDelivery) async throws(OpenCodeClientError) -> Void = { _, _, _, _, _, _, _ in }
  ) -> TestStoreOf<HomeFeature> {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let project = OpenCodeProject(id: projectID, name: "experiments", directory: "/tmp/experiments")
    let store = TestStore(initialState: HomeFeature.State(
      server: server,
      snapshot: OpenCodeHomeSnapshot(projects: [project], sessions: [], activeSessionIDs: [])
    )) {
      HomeFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.openCodeClient.createSession = createSession
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = sendPrompt
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
      $0.openCodeClient.getSession = { _, id in
        OpenCodeSession(id: id, title: "", projectID: projectID, directory: "/tmp/experiments", updatedAt: .distantPast)
      }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in OpenCodePendingRequests(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  @Test func firstPromptIsDeliveredEvenWhenTheReaderLeavesMidCreate() async throws {
    let created = OpenCodeSession(id: "ses_new", title: "", projectID: "proj_x", directory: "/tmp/experiments", updatedAt: .distantPast)
    let createStarted = AsyncStream<Void>.makeStream()
    let createGate = AsyncStream<Void>.makeStream()
    let delivered = AsyncStream<(String, String)>.makeStream()
    let store = makeStore(
      projectID: "proj_x",
      createSession: { _, _, _ in
        createStarted.continuation.yield()
        createStarted.continuation.finish()
        for await _ in createGate.stream { break }
        return created
      },
      sendPrompt: { _, sessionID, text, _, _, _, _ in
        delivered.continuation.yield((sessionID, text))
        delivered.continuation.finish()
      }
    )

    await store.send(.newSessionTapped)
    await store.send(.sessionDetail(.presented(.binding(BindingAction<SessionFeature.State>.allCasePaths.draft.embed("Why did the Slack bot fail?")))))
    await store.send(.sessionDetail(.presented(.sendTapped)))
    for await _ in createStarted.stream { break }
    // The reader opens something else before the create returns.
    await store.send(.newSessionTapped)
    createGate.continuation.yield()
    createGate.continuation.finish()

    var sent: (String, String)?
    for await value in delivered.stream { sent = value; break }
    #expect(sent?.0 == "ses_new")
    #expect(sent?.1 == "Why did the Slack bot fail?")
    await store.skipInFlightEffects()
  }

  @Test func aSendThatFailsAfterItsScreenLeftComesBackAsAFailedMessage() async throws {
    let createStarted = AsyncStream<Void>.makeStream()
    let createGate = AsyncStream<Void>.makeStream()
    let store = makeStore(
      projectID: "proj_y",
      createSession: { _, _, _ throws(OpenCodeClientError) in
        createStarted.continuation.yield()
        createStarted.continuation.finish()
        for await _ in createGate.stream { break }
        throw OpenCodeClientError(message: "The server returned HTTP 400.", statusCode: 400)
      }
    )

    await store.send(.newSessionTapped)
    await store.send(.sessionDetail(.presented(.binding(BindingAction<SessionFeature.State>.allCasePaths.draft.embed("Keep this draft")))))
    await store.send(.sessionDetail(.presented(.sendTapped)))
    for await _ in createStarted.stream { break }
    // Leaving to another screen tears the first one down mid-create.
    await store.send(.newSessionTapped)
    createGate.continuation.yield()
    createGate.continuation.finish()
    // The next new-session screen shows the message as failed, ready to
    // retry, whenever the failed create lands.
    for _ in 0..<40 where store.state.sessionDetail?.failedSends.isEmpty != false {
      await Task.yield()
      await store.send(.sessionDetail(.presented(.task)))
    }
    #expect(store.state.sessionDetail?.failedSends.map(\.pending.text) == ["Keep this draft"])
    #expect(store.state.sessionDetail?.items.contains { if case .userText(_, "Keep this draft", _) = $0 { true } else { false } } == true)
    await store.skipInFlightEffects()
  }
}
