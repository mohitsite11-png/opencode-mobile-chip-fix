import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
extension LiveDelegationFeatureTests {
  @Test(.timeLimit(.minutes(1)))
  func aDelegationKeepsRunningAcrossASessionSwitchAndAReconnect() async throws {
    let other = OpenCodeSession(id: "ses_other", title: "Other session", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)
    let project = OpenCodeProject(id: "p", name: "project", directory: "/Users/kit/project")
    var home = HomeFeature.State(
      server: server,
      snapshot: OpenCodeHomeSnapshot(projects: [project], sessions: [session, other], activeSessionIDs: [])
    )
    home.sessionDetail = home.makeDetail(for: session)
    let voice = VoiceFeature.State(server: server, session: session)
    voice.$apiKey.withLock { $0 = "sk-test" }
    voice.$voiceEngine.withLock { $0 = .gptLive }
    home.sessionDetail?.voice = voice

    let harness = LiveCallCoordinatorTests.Harness()
    let (replyStream, _) = AsyncStream<String>.makeStream()

    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.continuousClock = TestClock()
      $0.haptics.voice = { _ in }
      $0.realtimePreflight.verify = { _, _ in }
      $0.voiceCall = VoiceCallClient(
        start: { _, config in try await harness.start(instructions: config.instructions) },
        completeFunction: { callID, output in await harness.coordinator.completeFunction(callID: callID, output: output) },
        closeDelegation: { callID, reason in await harness.coordinator.closeDelegation(callID: callID, reason: reason) },
        setMuted: { muted in await harness.coordinator.setMuted(muted) },
        updateInstructions: { full, delta in await harness.coordinator.updateInstructions(full: full, delta: delta) },
        end: { await harness.coordinator.end() }
      )
      $0.voiceWork.submit = { _, _ in VoiceWorkAdmission(promptID: "msg_abandoned") }
      // Admission now shows the prompt before its transcript echo. An empty
      // inbox triggers a bounded lookup by ID to reconcile that visible row.
      $0.openCodeClient.message = { _, sessionID, messageID in
        #expect(sessionID == session.id && messageID == "msg_abandoned")
        return []
      }
      $0.voiceWork.awaitReply = { _, _, _ in
        for await value in replyStream { return value }
        return nil
      }
      $0.openCodeClient.getSession = { _, id in id == other.id ? other : self.session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDetail(.presented(.voice(.presented(.start)))))

    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!
    first.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    await store.receive(\.sessionDetail.presented.voice.presented.callEvent)

    first.server.yield(.inputTranscriptDelta(delta: "Run the full migration.", startMilliseconds: 100, endMilliseconds: 500))
    await store.receive(\.sessionDetail.presented.voice.presented.callEvent)
    first.server.yield(.delegationCreated(id: "item_del_abandoned", target: "client", offsetMilliseconds: 500))
    await store.receive(\.sessionDetail.presented.voice.presented.callEvent)
    await store.receive(\.sessionDetail.presented.voice.presented.workAdmitted)

    // Switch sessions in the drawer while `item_del_abandoned` is still running.
    await store.send(.sessionTapped(other.id))
    await store.receive(\.sessionDetail.presented.voice.presented.targetChanged)
    try? await Task.sleep(for: .milliseconds(40))
    #expect(!first.commands.value.contains {
      if case let .appendThinking(_, _, content) = $0 { return content.contains("The call moved to another session") }
      return false
    })
    #expect(store.state.sessionDetail?.voice?.pendingWork.map(\.callID) == ["item_del_abandoned"])

    // Now drop the socket so the coordinator opens a seeded replacement.
    first.server.finish(throwing: URLError(.networkConnectionLost))
    let second = await opened.next()!
    let developerSeed = second.config.input.first(where: { $0.role == .developer })?.text ?? ""
    #expect(developerSeed.contains("still running"), "The request is still running after the switch: \(developerSeed)")

    await harness.coordinator.end()
    await store.skipInFlightEffects()
  }
}
