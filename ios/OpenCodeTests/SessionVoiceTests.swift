import AVFoundation
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

/// A voice call hosted by its session, both driven by their real reducers.
/// Every server read is stubbed and delegated work resolves only on cue.
@MainActor
struct SessionVoiceTests {
  private let server = OpenCodeServer(url: "http://voice.invalid", username: "", password: "")
  private let root = OpenCodeSession(id: "ses_root", title: "Root", projectID: "p", directory: "/project", updatedAt: .distantPast)
  private let child = OpenCodeSession(id: "ses_child", title: "Child", projectID: "p", directory: "/project", updatedAt: .distantPast, parentID: "ses_root")

  nonisolated private final class Harness: Sendable {
    let admissions: Cue<String>
    let replies: Cue<String?>
    let typedIdle = Cue<Void>(["typed"])
    let submissions = LockIsolated<[String: String?]>([:])
    let completed = LockIsolated<[String: String]>([:])
    let callEnds = LockIsolated(0)

    init(_ keys: String...) {
      admissions = Cue<String>(keys)
      replies = Cue<String?>(keys.map { "msg_\($0)" })
    }
  }

  private func makeStore(_ state: SessionFeature.State, _ harness: Harness) -> TestStoreOf<SessionFeature> {
    let root = root, child = child
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.submit = { target, text throws(OpenCodeClientError) in
        let key = Self.instruction(in: text)
        harness.submissions.withValue { $0[key] = target.sessionID }
        return VoiceWorkAdmission(promptID: try await harness.admissions.wait(key))
      }
      $0.voiceWork.awaitReply = { _, _, promptID throws(OpenCodeClientError) in
        try await harness.replies.wait(promptID)
      }
      $0.voiceCall.completeFunction = { callID, output in harness.completed.withValue { $0[callID] = output } }
      $0.voiceCall.end = { harness.callEnds.withValue { $0 += 1 } }
      $0.openCodeClient.getSession = { _, id in id == child.id ? child : root }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, _ throws(OpenCodeClientError) in try await Self.never() }
      $0.openCodeClient.runningShells = { _, _ throws(OpenCodeClientError) in try await Self.never() }
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in try await Self.never() }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = { _, _ throws(OpenCodeClientError) in try await harness.typedIdle.wait("typed") }
      $0.openCodeClient.interrupt = { _, _ in Issue.record("Voice must never interrupt the session's run"); return false }
      // Request and inbox polls are not under test; hold them silently open.
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in try await Self.never() }
      $0.openCodeClient.pendingInputs = { _, _ throws(OpenCodeClientError) in try await Self.never() }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  private func hosting(_ session: OpenCodeSession) -> SessionFeature.State {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.voice = VoiceFeature.State(server: server, session: session)
    state.voice?.phase = .live
    return state
  }

  private func delegate(_ key: String, in store: TestStoreOf<SessionFeature>) async {
    await store.send(.voice(.presented(.callEvent(.functionCall(
      callID: "call_\(key)",
      name: "delegate",
      arguments: .object(["text": .string(key)])
    )))))
  }

  private func admit(_ key: String, in store: TestStoreOf<SessionFeature>, _ harness: Harness) async {
    await delegate(key, in: store)
    harness.admissions.resolve(key, "msg_\(key)")
    await store.receive(\.voice.presented.workAdmitted)
    await store.receive(\.refreshResponse)
  }

  nonisolated private static func instruction(in text: String) -> String {
    handoffBody(text)?["instruction"]?.stringValue ?? ""
  }

  nonisolated private static func never<T>() async throws(OpenCodeClientError) -> T {
    try? await Task.sleep(for: .seconds(3_600))
    throw OpenCodeClientError(message: "cancelled")
  }

  /// Host reactions to a voice action are delivered synchronously with it,
  /// so once they are applied, a missing refresh or mirror is truly absent.
  private func applyReactions(_ store: TestStoreOf<SessionFeature>) async {
    await store.skipReceivedActions(strict: false)
  }

  @Test func admittedVoiceWorkRunsTheSessionUntilItsReply() async {
    let harness = Harness("alpha")
    let store = makeStore(hosting(root), harness)

    await delegate("alpha", in: store)
    #expect(store.state.voice?.pendingWork.count == 1)
    #expect(!store.state.isRunning, "A delegation the server has not admitted is not a run")

    harness.admissions.resolve("alpha", "msg_alpha")
    await store.receive(\.voice.presented.workAdmitted) {
      $0.voice?.pendingWork[0].promptID = "msg_alpha"
    }
    #expect(store.state.isRunning)
    #expect(!store.state.isAwaitingReply, "Voice work must not borrow the typed send's flag")
    await store.receive(.refreshRequested(.runState))
    await store.receive(\.refreshResponse)

    harness.replies.resolve("msg_alpha", "Fixed the test.")
    await store.receive(\.voice.presented.workReplied) {
      $0.voice?.pendingWork = []
    }
    #expect(!store.state.isRunning)
    await store.receive(.refreshRequested(.runState))
    await store.receive(\.refreshResponse)
    #expect(harness.completed.value == ["call_alpha": VoiceHandoff.completion("Fixed the test.")])
    #expect(harness.submissions.value == ["alpha": root.id])
    await store.finish()
  }

  @Test func failedVoiceWorkReleasesOnlyTheRunItAdmitted() async {
    let harness = Harness("alpha", "beta")
    let store = makeStore(hosting(root), harness)

    await delegate("alpha", in: store)
    harness.admissions.fail("alpha", "HTTP 503")
    await store.receive(\.voice.presented.workFailed) {
      $0.voice?.pendingWork = []
    }
    await applyReactions(store)
    #expect(!store.state.isRunning)
    #expect(store.state.nextRefreshID == 0, "Nothing was admitted, so nothing needs re-reading")
    #expect(harness.completed.value["call_alpha"] == VoiceHandoff.failure("HTTP 503"))

    await admit("beta", in: store, harness)
    #expect(store.state.isRunning)

    harness.replies.fail("msg_beta", "Run failed: the tool crashed")
    await store.receive(\.voice.presented.workFailed) {
      $0.voice?.pendingWork = []
    }
    #expect(!store.state.isRunning)
    await store.receive(.refreshRequested(.runState))
    await store.receive(\.refreshResponse)
    #expect(harness.completed.value["call_beta"] == VoiceHandoff.failure("Run failed: the tool crashed"))
    #expect(store.state.voice?.phase == .live)
    await store.finish()
  }

  @Test func voiceRepliesKeepTheirOwnershipAndServerIdleSettlesTheTypedSend() async {
    let harness = Harness("alpha", "beta")
    var state = hosting(root)
    state.draft = "Also update the docs"
    let store = makeStore(state, harness)

    // A typed send owns the run first.
    await store.send(.sendTapped) {
      $0.isAwaitingReply = true
    }
    await store.receive(\.promptAdmitted)

    await store.send(.externalRunStateChanged(isRunning: true))
    await store.receive(\.refreshResponse)

    await admit("alpha", in: store, harness)
    await admit("beta", in: store, harness)
    #expect(store.state.voice?.admittedPromptIDs == ["msg_alpha", "msg_beta"])
    #expect(store.state.queuedInputs.map(\.id) == ["msg_alpha", "msg_beta"])
    #expect(!store.state.hasPendingLocalPrompt, "Visible voice admissions must not take ownership of the typed send")

    harness.replies.resolve("msg_alpha", "Alpha done.")
    await store.receive(\.voice.presented.workReplied)
    #expect(store.state.voice?.admittedPromptIDs == ["msg_beta"])
    #expect(store.state.isRunning)
    await store.receive(\.refreshResponse)

    harness.replies.resolve("msg_beta", "Beta done.")
    await store.receive(\.voice.presented.workReplied)
    #expect(store.state.voice?.admittedPromptIDs == [])
    #expect(store.state.isAwaitingReply, "Voice finishing must not settle the typed send")
    #expect(store.state.isExternallyActive, "Voice finishing must not settle the server's run")
    #expect(store.state.isRunning)
    await store.receive(\.refreshResponse)
    await applyReactions(store)

    await store.send(.externalRunStateChanged(isRunning: false))
    #expect(!store.state.isRunning, "Server idle settles an admitted typed send even while its wait request is outstanding")
    #expect(store.state.queuedInputs.map(\.id) == ["msg_alpha", "msg_beta"], "Settling the run must not discard rows still waiting for their transcript echoes")
    await store.receive(\.refreshResponse)

    let refreshes = store.state.nextRefreshID
    harness.typedIdle.resolve("typed", ())
    await store.receive(\.replyCompleted)
    #expect(store.state.nextRefreshID == refreshes)
    #expect(!store.state.isRunning)
    #expect(harness.completed.value.keys.sorted() == ["call_alpha", "call_beta"])
    await store.finish()
  }

  @Test func hangingUpAbandonsVoiceWorkButNotTheServersRun() async {
    let harness = Harness("alpha")
    let store = makeStore(hosting(root), harness)

    await admit("alpha", in: store, harness)
    await store.send(.externalRunStateChanged(isRunning: true))
    await store.receive(\.refreshResponse)

    await store.send(.voiceTapped)
    await store.receive(\.voice.presented.endTapped) {
      $0.voice?.phase = .ended
      $0.voice?.pendingWork = []
    }
    await store.receive(\.voice.presented.delegate.ended)
    #expect(store.state.isRunning, "The server still owns the run the call handed off")
    #expect(!store.state.isAwaitingReply)
    await store.receive(.refreshRequested(.runState))
    await store.receive(\.refreshResponse)
    // The bar stays while the scope sweeps out, then the composer returns.
    await store.receive(\.voiceExitFinished) {
      $0.voice = nil
    }

    // The abandoned wait was cancelled, so a late answer is never spoken.
    harness.replies.resolve("msg_alpha", "Too late.")
    await store.send(.externalRunStateChanged(isRunning: false)) {
      $0.isExternallyActive = false
    }
    #expect(!store.state.isRunning)
    await store.finish()
    #expect(harness.completed.value.isEmpty)
    #expect(harness.callEnds.value == 1)
  }

  @Test func anEndedCallSweepsOutBeforeTheComposerReturns() async {
    let clock = TestClock()
    var state = hosting(root)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.end = {}
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.voice(.presented(.endTapped)))
    await store.receive(\.voice.presented.delegate.ended)
    #expect(store.state.voice?.phase == .ended, "The bar stays while the scope sweeps out")

    // Taps during the sweep change nothing and don't restart it.
    await store.send(.voice(.presented(.endTapped)))

    await clock.advance(by: .seconds(DotScopeSimulation.exitDuration - 0.1))
    #expect(store.state.voice != nil)
    await clock.advance(by: .seconds(0.1))
    await store.receive(\.voiceExitFinished)
    #expect(store.state.voice == nil)
    await store.finish()
  }

  @Test func failedCallKeepsItsBarButReleasesTheRun() async {
    let harness = Harness("alpha")
    let store = makeStore(hosting(root), harness)

    await admit("alpha", in: store, harness)
    #expect(store.state.isRunning)

    await store.send(.voice(.presented(.callEnded(errorMessage: "socket dropped")))) {
      $0.voice?.phase = .failed("socket dropped")
      $0.voice?.pendingWork = []
    }
    #expect(store.state.voice != nil, "A failed call stays up until dismissed")
    #expect(!store.state.isRunning)
    await store.receive(.refreshRequested(.runState))
    await store.receive(\.refreshResponse)

    await store.send(.voice(.presented(.endTapped)))
    // A failure has no bar to sweep out: it goes at once.
    await store.receive(\.voice.presented.delegate.ended) {
      $0.voice = nil
    }
    await store.finish()
    #expect(harness.completed.value.isEmpty)
    #expect(harness.callEnds.value == 0, "A failed call has no live connection left to end")
  }

  @Test func voicePinnedToRootNeverLeaksIntoASelectedChild() async {
    let harness = Harness("alpha", "beta")
    var state = hosting(root)
    state.familySessions = [root, child]
    state.activeFamilySessionIDs = [child.id]
    state.familyTranscriptCache[child.id] = [.userText(id: "child", text: "Child")]
    let store = makeStore(state, harness)

    await admit("alpha", in: store, harness)
    #expect(store.state.isRunning)

    await store.send(.familyPicked(child.id)) {
      $0.session = child
      $0.isExternallyActive = true
    }
    await store.receive(\.refreshResponse)
    #expect(store.state.voice?.target.sessionID == root.id)

    // The child going idle says nothing about the call's root.
    await store.send(.familyRunStateChanged(sessionID: child.id, isRunning: false))
    await store.receive(\.externalRunStateChanged) {
      $0.isExternallyActive = false
    }
    #expect(!store.state.isRunning)
    await store.receive(\.refreshResponse)
    await applyReactions(store)

    let refreshes = store.state.nextRefreshID
    await delegate("beta", in: store)
    harness.admissions.resolve("beta", "msg_beta")
    await store.receive(\.voice.presented.workAdmitted)
    await applyReactions(store)
    #expect(harness.submissions.value["beta"] == root.id)
    #expect(!store.state.isRunning, "The root's voice work is not the child's run")

    harness.replies.resolve("msg_alpha", "Alpha done.")
    await store.receive(\.voice.presented.workReplied)
    await applyReactions(store)
    #expect(!store.state.isRunning)
    #expect(store.state.nextRefreshID == refreshes, "Root voice work must not refresh the selected child")

    await store.send(.familyPicked(root.id)) {
      $0.session = root
    }
    #expect(store.state.isRunning, "Back on the root, its outstanding voice work runs it")
    await store.receive(\.refreshResponse)

    harness.replies.resolve("msg_beta", "Beta done.")
    await store.receive(\.voice.presented.workReplied)
    #expect(!store.state.isRunning)
    await store.receive(.refreshRequested(.runState))
    await store.receive(\.refreshResponse)
    await store.skipInFlightEffects()
  }
}
