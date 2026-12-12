import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// From Kit's Oct 24 call: HOME waited on a cleanup form while the call
/// floated over the screen. The status read “Needs your input”, but the
/// form never showed (a call kept every request out of the composer), and
/// the voice agent's steered approvals left it unanswered.
@MainActor
struct VoiceRequestDockTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_home", title: "HOME", projectID: "p", directory: "/Users/kit/home", updatedAt: .distantPast)
  private var cleanup: OpenCodeFormRequest {
    try! JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"""
      {"id":"frm_cleanup","sessionID":"ses_home","title":"Seer cleanup","metadata":{"kind":"question"},"fields":[
        {"key":"q0","type":"string","title":"Shipped cards","options":[{"value":"done","label":"Mark them Done"},{"value":"skip","label":"Leave them"}]}]}
      """#.utf8))
  }

  private func calling() -> SessionFeature.State {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    state.voice = voice
    state.hasLoadedPendingRequests = true
    return state
  }

  @Test func aFloatingCallDocksTheRequestAndOnlyTheServerClearsIt() async {
    let initial = calling()
    let cleanup = cleanup
    let pending = LockIsolated(OpenCodePendingRequests(permissions: [], forms: [cleanup]))
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.familyPendingRequests = { _, ids, _ in
        #expect(ids == ["ses_home"])
        return pending.value
      }
    }

    await store.send(.requestsChanged)
    await store.receive(\.pendingRequestsResponse) {
      $0.requestArrivalsAreLive = true
      $0.formRequests = [cleanup]
      $0.formAnswers[cleanup.id] = cleanup.defaultAnswers
      $0.voice?.targetNeedsInput = true
      $0.beginAnswering()
    }
    #expect(store.state.callOwnsAudio)
    #expect(store.state.isAnsweringRequest, "The floating call leaves the composer, so the request docks there")

    // A steered “yes” went in as a message: the server still lists the
    // form, so the dock and “Needs your input” stay.
    await store.send(.requestsChanged)
    await store.receive(\.pendingRequestsResponse)

    // Answered (by the voice agent's answer_question or anywhere else):
    // the server's snapshot clears both.
    pending.setValue(.init(permissions: [], forms: []))
    await store.send(.requestsChanged)
    await store.receive(\.pendingRequestsResponse) {
      $0.formRequests = []
      $0.formAnswers = [:]
      $0.voice?.targetNeedsInput = false
      $0.endAnswering()
    }
    #expect(!store.state.isAnsweringRequest)
  }

  /// The delegator's answer settles the request on every screen from REST,
  /// without waiting for the server's event.
  @Test func theDelegatorsAnswerRereadsTheRequests() async {
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.$apiKey.withLock { $0 = "sk-test" }
    _ = voice.tail.record(.user, "Yes, mark them done", id: "u1")
    let answered = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        let answeredYet = input.contains { if case .toolOutput = $0 { true } else { false } }
        guard !answeredYet else { return .init(id: "r2", calls: [], text: "Marked them done.") }
        return .init(id: "r1", calls: [
          .init(callID: "t1", name: "answer_question", arguments: #"{"form_id":"frm_cleanup","answers":{"q0":"done"}}"#),
        ], text: "")
      }
      $0.openCodeClient.replyForm = { _, sessionID, formID, _ in answered.withValue { $0.append("\(sessionID):\(formID)") } }
      $0.voiceCall.completeFunction = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorSettledRequest, timeout: .seconds(5))
    await store.receive(\.delegate, .requestSettled(sessionID: "ses_home"))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    #expect(answered.value == ["ses_home:frm_cleanup"])
  }
}
