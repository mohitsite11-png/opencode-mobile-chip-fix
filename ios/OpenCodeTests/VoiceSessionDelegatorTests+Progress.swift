import ComposableArchitecture
import Foundation
import Sharing
import Testing
@testable import OpenCode

@MainActor
extension VoiceSessionDelegatorTests {
  /// Two delegations in two sessions: each hears only its own session's tools.
  @Test func toolsInTwoSessionsReachOnlyTheirOwnDelegation() async {
    let restore = preserveSettings(); defer { restore() }
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .live
    state.usesSessionDelegator = true
    state.sessionDelegator.activeSessionID = "ses_b"
    state.sessionDelegator.turns = [
      .init(callID: "del_a", capture: state.tail.capture(), sessionID: "ses_a", title: "A", promptID: "msg_a", saidTurn: 0),
      .init(callID: "del_b", capture: state.tail.capture(), sessionID: "ses_b", title: "B", promptID: "msg_b", saidTurn: 0),
    ]
    state.delegatorWork = ["del_a", "del_b"]

    let activities = LockIsolated<[[String?]]>([])
    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.voiceCall.noteProgressActivity = { callID, activity in activities.withValue { $0.append([callID, activity]) } }
    }

    await store.send(.sessionDelegatorTools(sessionID: "ses_a", events: [.toolInputStarted(messageID: "m1", toolID: "t1", name: "shell")])) {
      $0.sessionDelegator.toolNames["t1"] = "shell"
      $0.sessionDelegator.runningTools = [.init(id: "t1", name: "shell", label: "Running shell", sessionID: "ses_a")]
    }
    await store.send(.sessionDelegatorTools(sessionID: "ses_b", events: [.toolInputStarted(messageID: "m2", toolID: "t2", name: "grep")])) {
      $0.sessionDelegator.toolNames["t2"] = "grep"
      $0.sessionDelegator.runningTools.append(.init(id: "t2", name: "grep", label: "Searching files", sessionID: "ses_b"))
    }
    await store.finish()
    #expect(activities.value == [["del_a", "running a command"], ["del_b", "searching the code"]])

    // A's tool ending leaves A with nothing named, not B's search.
    await store.send(.sessionDelegatorTools(sessionID: "ses_a", events: [.toolSucceeded(messageID: "m1", toolID: "t1", output: ["ok"], metadata: [:])])) {
      $0.sessionDelegator.toolNames.removeValue(forKey: "t1")
      $0.sessionDelegator.runningTools = [.init(id: "t2", name: "grep", label: "Searching files", sessionID: "ses_b")]
    }
    await store.finish()
    #expect(activities.value.last == ["del_a", nil])
  }

  @Test func runningToolsClearPerSessionAndASupersededTurnHearsNothing() {
    var state = VoiceSessionDelegator.State()
    state.runningTools = [
      .init(id: "t1", name: "shell", label: "Running shell", sessionID: "ses_a"),
      .init(id: "t2", name: "grep", label: "Searching files", sessionID: "ses_b"),
    ]
    state.toolNames = ["t1": "shell", "t2": "grep"]
    #expect(state.progressCaption(in: "ses_a") == "Running shell")
    #expect(state.progressCaption(in: "ses_b") == "Searching files")
    state.clearRunningTools(in: "ses_b")
    #expect(state.runningTools.map(\.id) == ["t1"])
    #expect(state.toolNames == ["t1": "shell"])

    var tail = VoiceTranscriptTail()
    state.turns = [
      .init(callID: "del_old", capture: tail.capture(), sessionID: "ses_a", promptID: "msg_old", saidTurn: 0),
      .init(callID: "del_new", capture: tail.capture(), sessionID: "ses_a", promptID: "msg_new", saidTurn: 0, superseded: true),
      .init(callID: "del_admitting", capture: tail.capture(), sessionID: "ses_a", saidTurn: 0),
    ]
    #expect(state.progressCallID(in: "ses_a") == "del_old", "Superseded and unadmitted turns never speak")
    #expect(state.progressCallID(in: "ses_b") == nil)
  }

  /// The built-in delegator's tools set the line's activity, and a tool
  /// finishing after the call ended tells it nothing.
  @Test(.timeLimit(.minutes(1)))
  func builtInDelegatorToolsNoteActivityUntilTheCallEnds() async {
    let restore = preserveSettings(); defer { restore() }
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .live
    state.usesDelegator = true

    let activities = LockIsolated<[[String?]]>([])
    let listing = LockIsolated(false)
    let listed = LockIsolated(false)
    let endedCalls = LockIsolated(0)
    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 5_000)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Unused on the call")
      }
      $0.voiceCall.delegatorRound = { _ in
        .success(VoiceDelegator.Response(id: "resp_1", calls: [
          .init(callID: "t1", name: "list_servers", arguments: "{}"),
          .init(callID: "t2", name: "list_sessions", arguments: "{}"),
        ], text: ""))
      }
      $0.voiceCall.noteProgressActivity = { callID, activity in activities.withValue { $0.append([callID, activity]) } }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        listing.setValue(true)
        await VoiceCallClient.untilCancelled()
        listed.setValue(true)
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.voiceCall.end = { endedCalls.withValue { $0 += 1 } }
    }

    await store.send(.callEvent(.serverDelegation(callID: "d1"))) {
      $0.replyWatch.noteUserActed()
      let capture = $0.tail.capture()
      $0.tail.accept(capture)
      $0.delegatorWork = ["d1"]
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "d1"))
    }
    #expect(await eventually(timeout: .seconds(5)) { listing.value })
    #expect(activities.value == [["d1", "looking through your sessions"], ["d1", nil], ["d1", "looking through your sessions"]])

    await store.send(.endTapped) {
      _ = $0.replyWatch.step(.callPhaseChanged(.ended))
      $0.delegatorWork = []
      for capture in $0.sessionDelegator.resetForCallEnd() {
        $0.tail.release(capture)
      }
      $0.persistTranscript(endedAt: Date(timeIntervalSince1970: 5_000))
      $0.phase = .ended
    }
    await store.receive(\.delegate.ended)
    #expect(await eventually(timeout: .seconds(5)) { listed.value })
    for _ in 0..<100 { await Task.yield() }
    #expect(activities.value.count == 3, "The tool that ended after the call told nothing")
    #expect(endedCalls.value == 1)
  }
}
