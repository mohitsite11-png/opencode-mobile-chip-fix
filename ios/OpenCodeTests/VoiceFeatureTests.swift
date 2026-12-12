import AVFoundation
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

@MainActor
struct VoiceFeatureTests {
  let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  let session = OpenCodeSession(id: "ses_voice", title: "Voice lab", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)

  /// Voice needs its switch, and on This iPhone the phone's key; chosen
  /// automatically, the connected server can take the call without one.
  @Test func voiceAvailabilityRequiresBothAdvancedToggleAndAPIKey() {
    let state = SessionFeature.State(server: server, session: session, cachedItems: [])
    defer {
      state.$voiceModeEnabled.withLock { $0 = false }
      state.$openAIAPIKey.withLock { $0 = nil }
      state.$voiceServer.withLock { $0 = .automatic }
    }
    state.$voiceServer.withLock { $0 = .phone }
    state.$voiceModeEnabled.withLock { $0 = false }
    state.$openAIAPIKey.withLock { $0 = "sk-test" }
    #expect(!state.isVoiceAvailable)

    state.$voiceModeEnabled.withLock { $0 = true }
    state.$openAIAPIKey.withLock { $0 = nil }
    #expect(!state.isVoiceAvailable)

    state.$openAIAPIKey.withLock { $0 = "sk-test" }
    #expect(state.isVoiceAvailable)

    state.$openAIAPIKey.withLock { $0 = nil }
    state.$voiceServer.withLock { $0 = .automatic }
    #expect(state.isVoiceAvailable, "The connected server, not known to be unable, takes the call")
  }

  /// GPT-Live hands the request to the delegator, which moves the screen,
  /// sends a Voice message into the session it opened, and answers; the
  /// session's later reply is spoken too. The call follows the screen.
  @Test func delegatorMovesTheScreenSendsAVoiceMessageAndReportsTheReply() async throws {
    let other = OpenCodeSession(id: "ses_math", title: "Math bug", projectID: "p", directory: "/Users/kit/math", updatedAt: .distantPast)
    var home = HomeFeature.State(
      server: server,
      snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session, other], activeSessionIDs: [])
    )
    home.transcriptCache[session.id] = []
    home.transcriptCache[other.id] = []
    home.sessionDetail = home.makeDetail(for: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.$apiKey.withLock { $0 = "sk-test" }
    _ = voice.tail.record(.user, "Open the math bug session and fix it", id: "u1")
    home.sessionDetail?.voice = voice

    let requests = LockIsolated<[[VoiceDelegator.InputItem]]>([])
    let prompts = LockIsolated<[(String, String)]>([])
    let completed = LockIsolated<[String]>([])
    let announced = LockIsolated<[String]>([])
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { key, input, previous in
        #expect(key == "sk-test")
        let round = requests.withValue { $0.append(input); return $0.count }
        switch round {
        case 1:
          #expect(previous == nil)
          return .init(id: "resp_1", calls: [.init(callID: "t1", name: "open_session", arguments: #"{"session_id":"ses_math"}"#)], text: "")
        case 2:
          return .init(id: "resp_2", calls: [.init(callID: "t2", name: "send_message", arguments: #"{"text":"Fix add so it adds."}"#)], text: "")
        default:
          return .init(id: "resp_3", calls: [], text: "Opened the math bug session and started the fix.")
        }
      }
      $0.openCodeClient.getSession = { _, id in id == other.id ? other : session }
      $0.openCodeClient.sendDeliveredPrompt = { _, sessionID, text, delivery in
        #expect(delivery == .steer)
        prompts.withValue { $0.append((sessionID, text)) }
        return "msg_fix"
      }
      $0.openCodeClient.moveToBackground = { _, id in #expect(id == other.id) }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.voiceWork.awaitReply = { _, sessionID, promptID in
        #expect(sessionID == other.id && promptID == "msg_fix")
        return "Fixed add: it now returns a + b."
      }
      $0.voiceCall.completeFunction = { _, output in completed.withValue { $0.append(output) } }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDetail(.presented(.voice(.presented(.callEvent(.functionCall(
      callID: "d1", name: "delegate", arguments: .object(["text": .string("Opening the math bug session.")])
    )))))))
    await store.receive(\.sessionDetail.presented.voice.presented.delegatorFinished, timeout: .seconds(5))
    await store.skipReceivedActions(strict: false)

    // The delegator heard where the user was and what they said.
    guard case let .user(request)? = requests.value.first?.first else { Issue.record("No request"); return }
    #expect(request.contains("\"Voice lab\""))
    #expect(request.contains("Open the math bug session and fix it"))
    // The screen and the call moved to the session it opened.
    #expect(store.state.sessionDetail?.session?.id == other.id)
    #expect(store.state.sessionDetail?.voice?.target.sessionID == other.id)
    #expect(store.state.sessionDetail?.voice?.phase == .live)
    // Its message reached that session as a Voice message.
    #expect(prompts.value.map(\.0) == [other.id])
    let delegation = try #require(VoiceHandoff.parse(prompts.value.first?.1 ?? ""))
    #expect(delegation.instruction == "Fix add so it adds.")
    // The delegator's instruction is the request it wrote, so the session shows it,
    // not the spoken acknowledgement.
    #expect(delegation.framing == nil)
    #expect(delegation.displayText == "Fix add so it adds.")
    #expect(completed.value.count == 1 && completed.value[0].contains("started the fix"))
    #expect(announced.value.count == 1 && announced.value[0].contains("Fixed add"))
    #expect(store.state.sessionDetail?.voice?.delegatorResponseID == "resp_3")
    #expect(store.state.sessionDetail?.voice?.delegatorWork.isEmpty == true)
    await store.skipInFlightEffects()
  }

  /// "Pin this and unpin the math one, then start something new in the iOS
  /// project": the drawer's pins change (a session outside Recents too), the
  /// screen moves to a draft in that project, and the call follows.
  @Test func delegatorPinsUnpinsAndOpensADraft() async throws {
    let math = OpenCodeSession(id: "ses_math", title: "Math bug", projectID: "p", directory: "/Users/kit/math", updatedAt: .distantPast)
    let ios = OpenCodeProject(id: "ios", name: "opencode-ios", directory: "/Users/kit/opencode-ios")
    let other = OpenCodeProject(id: "p", name: "project", directory: "/Users/kit/project")
    var home = HomeFeature.State(
      server: server,
      snapshot: OpenCodeHomeSnapshot(projects: [other, ios], sessions: [session], activeSessionIDs: [])
    )
    home.$pinnedSessionKeys.withLock { $0 = [home.sessionKey(math.id)] }
    defer { home.$pinnedSessionKeys.withLock { $0 = [] } }
    home.sessionDetail = home.makeDetail(for: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.$apiKey.withLock { $0 = "sk-test" }
    _ = voice.tail.record(.user, "Pin this, unpin the math one, and start something new in opencode-ios", id: "u1")
    home.sessionDetail?.voice = voice

    let listed = LockIsolated<String>("")
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        switch input.first {
        case .user:
          return .init(id: "r1", calls: [
            .init(callID: "t1", name: "list_sessions", arguments: #"{"pinned_only":true}"#),
            .init(callID: "t2", name: "pin_session", arguments: "{}"),
            .init(callID: "t3", name: "unpin_session", arguments: #"{"session_id":"ses_math"}"#),
          ], text: "")
        case let .toolOutput(callID, output) where callID == "t1":
          listed.setValue(output)
          return .init(id: "r2", calls: [.init(callID: "t4", name: "new_session_draft", arguments: #"{"directory":"/Users/kit/opencode-ios"}"#)], text: "")
        default:
          return .init(id: "r3", calls: [], text: "Pinned this one, unpinned Math bug, and opened a new session in opencode-ios.")
        }
      }
      $0.openCodeClient.homeSnapshot = { _ in OpenCodeHomeSnapshot(projects: [other, ios], sessions: [session, math], activeSessionIDs: []) }
      $0.openCodeClient.getSession = { _, id in id == math.id ? math : session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.voiceCall.completeFunction = { _, _ in }
    }
    defer {
      store.state.$pinnedSessionKeys.withLock { $0 = [] }
      store.state.sessionDetail?.$openAIAPIKey.withLock { $0 = nil }
      forgetTranscripts([session.id, math.id])
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDetail(.presented(.voice(.presented(.callEvent(.functionCall(
      callID: "d1", name: "delegate", arguments: .object([:])
    )))))))
    await store.receive(\.sessionDetail.presented.voice.presented.delegatorFinished, timeout: .seconds(5))
    await store.skipReceivedActions(strict: false)

    // It saw the pin it was about to remove.
    #expect(listed.value.contains("ses_math") && !listed.value.contains("ses_voice"))
    // The drawer's pins changed, even for a session outside Recents.
    #expect(store.state.isPinned(session.id))
    #expect(!store.state.isPinned(math.id))
    // The screen is a draft in the requested project, and the call came along.
    #expect(store.state.sessionDetail?.session == nil)
    #expect(store.state.sessionDetail?.draftProject?.directory == ios.directory)
    #expect(store.state.sessionDetail?.voice?.phase == .live)
    #expect(store.state.sessionDetail?.voice?.isOnDraft == true)
    await store.skipInFlightEffects()
  }

  /// "Yes, let it run the tests, pick Postgres, and after that also update
  /// the docs. Actually send that now. Thanks, bye." Requests are answered,
  /// a queued message is switched to steering, and the call ends once the
  /// goodbye has played.
  @Test func delegatorAnswersRequestsSteersQueuedWorkAndEndsTheCall() async throws {
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.$apiKey.withLock { $0 = "sk-test" }
    _ = voice.tail.record(.user, "Yes let it run the tests, pick Postgres, then also update the docs, actually send that now. Bye", id: "u1")
    let replies = LockIsolated<[String]>([])
    let deliveries = LockIsolated<[String]>([])
    let listed = LockIsolated<String>("")
    let form = try JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"""
      {"id":"form_1","sessionID":"ses_voice","title":"Which database?","fields":[
        {"key":"db","type":"string","title":"Database","options":[{"value":"pg","label":"Postgres"},{"value":"sqlite","label":"SQLite"}]}]}
      """#.utf8))
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        let outputs = input.compactMap { item -> (String, String)? in
          if case let .toolOutput(callID, output) = item { (callID, output) } else { nil }
        }
        guard let (callID, output) = outputs.last else {
          return .init(id: "r1", calls: [.init(callID: "t1", name: "list_requests", arguments: "{}")], text: "")
        }
        switch callID {
        case "t1":
          listed.setValue(output)
          return .init(id: "r2", calls: [
            .init(callID: "t2", name: "reply_permission", arguments: #"{"request_id":"perm_1","decision":"once"}"#),
            .init(callID: "t3", name: "answer_question", arguments: #"{"form_id":"form_1","answers":{"db":"pg"}}"#),
            .init(callID: "t4", name: "send_message", arguments: #"{"text":"Update the docs","delivery":"queue"}"#),
          ], text: "")
        case "t4":
          return .init(id: "r3", calls: [
            .init(callID: "t5", name: "steer_queued", arguments: #"{"message_id":"msg_docs"}"#),
            .init(callID: "t6", name: "end_call", arguments: "{}"),
          ], text: "")
        default:
          return .init(id: "r4", calls: [], text: "Done. Talk soon!")
        }
      }
      $0.openCodeClient.familyPendingRequests = { _, ids, _ in
        #expect(ids == [session.id])
        return OpenCodePendingRequests(
          permissions: [OpenCodePermissionRequest(id: "perm_1", sessionID: session.id, action: "bash", resources: ["swift test"], save: nil)],
          forms: [form]
        )
      }
      $0.openCodeClient.replyPermission = { _, _, id, reply, _ in replies.withValue { $0.append("\(id):\(reply.rawValue)") } }
      $0.openCodeClient.replyForm = { _, _, id, answers in replies.withValue { $0.append("\(id):\(answers["db"] == .string("pg"))") } }
      $0.openCodeClient.sendDeliveredPrompt = { _, _, _, delivery in
        deliveries.withValue { $0.append("send:\(delivery?.rawValue ?? "-")") }
        return "msg_docs"
      }
      $0.openCodeClient.setPendingInputDelivery = { _, _, id, delivery in deliveries.withValue { $0.append("\(id):\(delivery.rawValue)") } }
      $0.openCodeClient.moveToBackground = { _, id in deliveries.withValue { $0.append("background:\(id)") } }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.end = {}
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    // It read the requests before acting on them.
    #expect(listed.value.contains("perm_1") && listed.value.contains("swift test") && listed.value.contains("Postgres"))
    #expect(replies.value == ["perm_1:once", "form_1:true"])
    // Queuing leaves the running work be; steering moves it to the background first.
    #expect(deliveries.value == ["send:queue", "background:\(session.id)", "msg_docs:steer"])
    // The goodbye plays, then the call ends.
    #expect(store.state.phase == .endingAfterGoodbye(spoken: false))
    await store.send(.callEvent(.assistantDone(itemID: "a1", text: "Done. Talk soon!")))
    await store.send(.callEvent(.assistantPlaybackFinished))
    await store.receive(\.endTapped)
    #expect(store.state.phase.isTerminal)
  }

  /// GPT-Live delegated again with nothing new from the user. The delegator
  /// is not handed the voice agent's own words as the user's request, and the
  /// voice agent hears why.
  @Test func aDelegationWithNoNewUserWordsFailsInsteadOfMakingUpARequest() async {
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.$apiKey.withLock { $0 = "sk-test" }
    let requests = LockIsolated<[String]>([])
    let completed = LockIsolated<[(String, String)]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        if case let .user(text)? = input.first {
          requests.withValue { $0.append(text) }
        }
        return .init(id: "r\(requests.value.count)", calls: [], text: "The upload tests are running.")
      }
      $0.voiceCall.completeFunction = { callID, output in
        completed.withValue { $0.append((callID, output)) }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.callEvent(.userTranscript(itemID: "live-u-1", text: "Run the upload tests", final: true)))
    await store.send(.callEvent(.functionCall(
      callID: "d1", name: "delegate", arguments: .object(["text": .string("Running the upload tests.")])
    )))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    await store.send(.callEvent(.assistantDone(itemID: "live-a-1", text: "Running the upload tests. They're running now.")))
    await store.send(.callEvent(.functionCall(
      callID: "d2", name: "delegate", arguments: .object(["text": .string("Checking on the upload tests.")])
    )))

    #expect(requests.value == [
      """
      The call is attached to session "Voice lab" (id ses_voice, project project, idle).
      Assume the user isn't looking at the screen (they haven't said they are): refer to sessions by name and describe results in words (what changed, the key lines, counts), never "as you can see" or anything on screen.
      Recent voice conversation:
      user: Run the upload tests

      The user's request: Run the upload tests
      """,
    ])
    #expect(completed.value.map(\.0) == ["d1", "d2"])
    #expect(completed.value.map(\.1) == [
      "[COMPLETE] The upload tests are running.",
      VoiceHandoff.failure(VoiceHandoff.nothingNewToSend),
    ])
    // Nothing for the voice agent to repeat ("it wasn't a new request").
    #expect(!VoiceHandoff.nothingNewToSend.contains("new request"))
    #expect(VoiceHandoff.nothingNewToSend.contains("Don't mention this to the user"))
    #expect(store.state.delegatorWork.isEmpty)
    await store.finish()
  }

  func delegatorStore(
    _ voice: VoiceFeature.State,
    requests: LockIsolated<[String]>,
    completed: LockIsolated<[String]>
  ) -> TestStoreOf<VoiceFeature> {
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        if case let .user(text)? = input.first { requests.withValue { $0.append(text) } }
        return .init(id: "r\(requests.value.count)", calls: [], text: "Started it.")
      }
      $0.voiceCall.completeFunction = { _, output in completed.withValue { $0.append(output) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  func delegatorCall(on session: OpenCodeSession) -> VoiceFeature.State {
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.connectedAt = Date(timeIntervalSince1970: 0)
    voice.$apiKey.withLock { $0 = "sk-test" }
    return voice
  }

  func forgetTranscripts(_ ids: [String]) {
    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord]
    $transcripts.withLock { records in
      for id in ids { records["\(server.id):\(id)"] = nil }
    }
  }

  /// From a call log: the user asked for research on one session, the screen
  /// moved a moment later, and the delegation that followed was refused as
  /// "not a new request" because the move swapped the call's conversation
  /// for the new session's old one. The conversation is the call's now.
  @Test func wordsSpokenBeforeASwitchDelegateAfterIt() async {
    let ios = OpenCodeSession(id: "ses_switch_ios", title: "OpenCode iOS", projectID: "p", directory: "/Users/kit/ios", updatedAt: .distantPast)
    let home = OpenCodeSession(id: "ses_switch_home", title: "Home", projectID: "p", directory: "/Users/kit/home", updatedAt: .distantPast)
    defer { forgetTranscripts([ios.id, home.id]) }
    var voice = delegatorCall(on: ios)
    voice.tail.record(.user, "Research multimodal models for the app", id: "u1")
    voice.retarget(to: home, reason: "you opened it", endedAt: Date(timeIntervalSince1970: 95))
    let requests = LockIsolated<[String]>([]), completed = LockIsolated<[String]>([])
    let store = delegatorStore(voice, requests: requests, completed: completed)

    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object(["text": .string("Checking that for us.")]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    #expect(requests.value.count == 1)
    let request = requests.value.first ?? ""
    #expect(request.contains("The user's request: Research multimodal models for the app"))
    // The delegator hears where the screen just came from.
    #expect(request.contains("The screen moved here from session \"OpenCode iOS\" (id ses_switch_ios) 5 s ago"))
    #expect(completed.value == ["[COMPLETE] Started it."])
    await store.finish()
  }

  @Test func wordsSpokenBeforeMovingToADraftDelegateAfterIt() async {
    let ios = OpenCodeSession(id: "ses_switch_draft", title: "OpenCode iOS", projectID: "p", directory: "/Users/kit/ios", updatedAt: .distantPast)
    defer { forgetTranscripts([ios.id]) }
    var voice = delegatorCall(on: ios)
    voice.tail.record(.user, "Start a session that profiles the scroll view", id: "u1")
    voice.retargetToDraft(directory: "/Users/kit/ios", model: nil, reason: "you started a new session")
    #expect(voice.isOnDraft)
    let requests = LockIsolated<[String]>([]), completed = LockIsolated<[String]>([])
    let store = delegatorStore(voice, requests: requests, completed: completed)

    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    #expect(requests.value.first?.contains("The user's request: Start a session that profiles the scroll view") == true)
    await store.finish()
  }

  /// The voice agent delegating again on its own, with nothing new from the
  /// user, is still refused after a move.
  @Test func aSelfInitiatedDelegationAfterASwitchIsRefused() async {
    let a = OpenCodeSession(id: "ses_self_a", title: "Upload", projectID: "p", directory: "/Users/kit/a", updatedAt: .distantPast)
    let b = OpenCodeSession(id: "ses_self_b", title: "Docs", projectID: "p", directory: "/Users/kit/b", updatedAt: .distantPast)
    defer { forgetTranscripts([a.id, b.id]) }
    var voice = delegatorCall(on: a)
    voice.tail.record(.user, "Check the build", id: "u1")
    voice.tail.accept(voice.tail.capture())
    voice.retarget(to: b)
    let requests = LockIsolated<[String]>([]), completed = LockIsolated<[String]>([])
    let store = delegatorStore(voice, requests: requests, completed: completed)

    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object(["text": .string("Checking the build.")]))))
    #expect(requests.value.isEmpty)
    #expect(completed.value == [VoiceHandoff.failure(VoiceHandoff.nothingNewToSend)])
    await store.finish()
  }

  /// The user asking again for the same thing is a request, not a repeat.
  @Test func aRepeatedRequestDelegatesAgain() async {
    var voice = delegatorCall(on: session)
    voice.tail = VoiceTranscriptTail()
    let requests = LockIsolated<[String]>([]), completed = LockIsolated<[String]>([])
    let store = delegatorStore(voice, requests: requests, completed: completed)

    await store.send(.callEvent(.userTranscript(itemID: "u1", text: "Run the upload tests", final: true)))
    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    await store.send(.callEvent(.assistantDone(itemID: "a1", text: "Running the upload tests.")))
    await store.send(.callEvent(.userTranscript(itemID: "u2", text: "Run the upload tests", final: true)))
    await store.send(.callEvent(.functionCall(callID: "d2", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    #expect(requests.value.count == 2)
    #expect(requests.value.allSatisfy { $0.contains("The user's request: Run the upload tests") })
    #expect(completed.value == ["[COMPLETE] Started it.", "[COMPLETE] Started it."])
    await store.finish()
  }

  /// A switch keeps the call's conversation, and the voice model is told
  /// only about the new session: never this call's own lines as "previous".
  @Test func aSwitchKeepsTheConversationWithoutReplayingIt() async {
    let a = OpenCodeSession(id: "ses_keep_a", title: "Upload", projectID: "p", directory: "/Users/kit/a", updatedAt: .distantPast)
    let b = OpenCodeSession(id: "ses_keep_b", title: "Docs", projectID: "p", directory: "/Users/kit/b", updatedAt: .distantPast)
    defer { forgetTranscripts([a.id, b.id]) }
    // An earlier call on B.
    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord]
    $transcripts.withLock {
      $0["\(server.id):\(b.id)"] = VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: -500), tail: ["user: Old docs question"], log: [])
    }
    var voice = delegatorCall(on: a)
    voice.connectedAt = Date(timeIntervalSince1970: 0)
    voice.tail.record(.user, "Check the upload test", id: "u1")
    voice.tail.record(.assistant, "Checking.")
    voice.captions = [.init(id: "user-u1", role: .user, text: "Check the upload test")]
    voice.liveAssistantText = "Checking"
    voice.liveAssistantItemID = "a1"

    voice.retarget(to: b, endedAt: Date(timeIntervalSince1970: 10))
    #expect(voice.tail.lines == ["user: Check the upload test", "assistant: Checking."])
    #expect(voice.captions.count == 1)
    #expect(voice.liveAssistantText == "Checking" && voice.liveAssistantItemID == "a1", "A reply being spoken carries on")
    // Neither B's earlier call nor this call's lines are replayed on a switch.
    #expect(voice.instructionsContext.previousTail.isEmpty)
    let delta = VoiceInstructions.buildRetarget(voice.instructionsContext, engine: .gptLive)
    #expect(delta.contains("\"Docs\""))
    #expect(!delta.contains("Old docs question"))
    #expect(!delta.contains("Check the upload test"))

    // Back to A, which this call already wrote to: nothing is replayed.
    voice.retarget(to: a, endedAt: Date(timeIntervalSince1970: 20))
    #expect(voice.instructionsContext.previousTail.isEmpty)
    let back = VoiceInstructions.buildRetarget(voice.instructionsContext, engine: .gptLive)
    #expect(!back.contains("Previous voice call tail"))
    #expect(voice.tail.lines.suffix(2) == ["user: Check the upload test", "assistant: Checking."])
    // Each session it visited keeps only user turns for the next call's continuity.
    #expect(transcripts["\(server.id):\(b.id)"]?.tail == ["user: Check the upload test"])
  }

  /// From a call log: a password checkout topic discussed on Home was gone
  /// after moving to another session ("I've lost the thread"), and came back
  /// only on returning to Home. The topic now follows the call.
  @Test func aTopicFromOneSessionFollowsTheCallAndIsNeverReplayed() async {
    let home = OpenCodeSession(id: "ses_topic_home", title: "Home", projectID: "p", directory: "/Users/kit/home", updatedAt: .distantPast)
    let ios = OpenCodeSession(id: "ses_topic_ios", title: "OpenCode iOS", projectID: "p", directory: "/Users/kit/ios", updatedAt: .distantPast)
    defer { forgetTranscripts([home.id, ios.id]) }
    var voice = delegatorCall(on: home)
    voice.tail.record(.user, "Which 1Password item has the Mac rental checkout password?", id: "u1")
    voice.tail.record(.assistant, "The rental login is in the Personal vault.")
    voice.tail.accept(voice.tail.capture())
    voice.retarget(to: ios, endedAt: Date(timeIntervalSince1970: 50))
    // Nothing from this call is handed back to the voice model as history.
    #expect(!VoiceInstructions.buildRetarget(voice.instructionsContext, engine: .gptLive).contains("1Password"))

    let requests = LockIsolated<[String]>([]), completed = LockIsolated<[String]>([])
    let store = delegatorStore(voice, requests: requests, completed: completed)
    await store.send(.callEvent(.userTranscript(itemID: "u2", text: "What were we saying about that checkout?", final: true)))
    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    // The topic from Home is still the conversation on the other session.
    #expect(requests.value.first?.contains("user: Which 1Password item has the Mac rental checkout password?") == true)
    #expect(requests.value.first?.contains("assistant: The rental login is in the Personal vault.") == true)

    // Back on Home: no replay of what this call already said.
    var back = store.state
    back.retarget(to: home, endedAt: Date(timeIntervalSince1970: 60))
    #expect(back.instructionsContext.previousTail.isEmpty)
    #expect(!VoiceInstructions.buildRetarget(back.instructionsContext, engine: .gptLive).contains("1Password"))
    #expect(back.tail.lines.filter { $0.contains("1Password") }.count == 1)
    await store.finish()
  }

  /// A request spoken on A and still on its way when the user switches to B
  /// is delivered to A, and its result is still spoken.
  @Test func aSwitchMidDelegationStillDeliversToTheOriginalSession() async {
    let a = OpenCodeSession(id: "ses_mid_a", title: "Upload", projectID: "p", directory: "/Users/kit/a", updatedAt: .distantPast)
    let b = OpenCodeSession(id: "ses_mid_b", title: "Docs", projectID: "p", directory: "/Users/kit/b", updatedAt: .distantPast)
    defer { forgetTranscripts([a.id, b.id]) }
    let project = OpenCodeProject(id: "p", name: "project", directory: "/Users/kit/a")
    var home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [project], sessions: [a, b], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: a)
    var voice = VoiceFeature.State(server: server, session: a)
    voice.phase = .live
    voice.activeRoute = .phoneKey(.realtime)
    home.sessionDetail?.voice = voice
    let submitted = LockIsolated<[String?]>([])
    let waited = LockIsolated<[String]>([])
    let completed = LockIsolated<[String]>([])
    let (admit, release) = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.submit = { target, _ in
        submitted.withValue { $0.append(target.sessionID) }
        for await _ in admit { break }
        return VoiceWorkAdmission(promptID: "msg_a")
      }
      $0.voiceWork.awaitReply = { _, sessionID, _ in
        waited.withValue { $0.append(sessionID) }
        return "Fixed the upload test."
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.completeFunction = { _, output in completed.withValue { $0.append(output) } }
      $0.voiceCall.updateInstructions = { _, _ in }
      $0.openCodeClient.getSession = { _, id in id == b.id ? b : a }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    func voiceEvent(_ event: VoiceCallEvent) -> HomeFeature.Action {
      .sessionDetail(.presented(.voice(.presented(.callEvent(event)))))
    }
    await store.send(voiceEvent(.userTranscript(itemID: "u1", text: "Fix the upload test", final: true)))
    await store.send(voiceEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object(["text": .string("Fixing the upload test.")]))))
    while submitted.value.isEmpty { await Task.yield() }
    // Not admitted yet when the user switches.
    await store.send(.sessionTapped(b.id))
    await store.receive(\.sessionDetail.presented.voice.presented.targetChanged)
    #expect(store.state.sessionDetail?.voice?.target.sessionID == b.id)
    #expect(store.state.sessionDetail?.voice?.pendingWork.map(\.callID) == ["d1"])
    release.yield()
    release.finish()
    await store.receive(\.sessionDetail.presented.voice.presented.workAdmitted, timeout: .seconds(5))
    await store.receive(\.sessionDetail.presented.voice.presented.workReplied, timeout: .seconds(5))
    #expect(submitted.value == [a.id])
    #expect(waited.value == [a.id])
    #expect(completed.value == [VoiceHandoff.completion("Fixed the upload test.")])
    await store.skipInFlightEffects()
  }

  /// Build 685, 22:56:57Z (14:56:57 PT): opening HEX mid-call replayed a stale
  /// `VoiceTranscriptRecord.tail` containing Voice's own unbacked lines ("And
  /// that text to Olive went through, delivered"), causing Voice to answer
  /// "No. Just to Olive." nine seconds later without delegating.
  @Test func oliveHexRetargetNeverReplaysPastVoiceClaimsOrPreviousCallTail() async throws {
    let ios = OpenCodeSession(id: "ses_olive_ios", title: "OPENCODE IOS", projectID: "p", directory: "/tmp/ios", updatedAt: .distantPast)
    let hex = OpenCodeSession(id: "ses_olive_hex", title: "HEX", projectID: "p", directory: "/tmp/hex", updatedAt: .distantPast)
    defer { forgetTranscripts([ios.id, hex.id]) }

    let staleEndedAt = try #require(ISO8601DateFormatter().date(from: "2026-11-01T22:00:00Z"))
    let connectedAt = try #require(ISO8601DateFormatter().date(from: "2026-11-01T22:50:00Z"))
    let retargetAt = try #require(ISO8601DateFormatter().date(from: "2026-11-01T22:56:57Z"))

    let staleOliveTail = [
      "user: Did you check notifications?",
      "assistant: Still waiting on it. I don't have an answer yet on the text to your wife or the notifications.",
      "assistant: Quick recap, we've got that text still unconfirmed, and your feedback already sent to the OPENCODE IOS session.",
      "assistant: And that text to Olive went through,",
      "assistant: delivered. I'm watching for her reply, and if she answers, I'll send it to you. That's the update.",
      "Voice: No. Just to Olive.",
    ]

    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord]
    $transcripts.withLock {
      $0["\(server.id):\(hex.id)"] = VoiceTranscriptRecord(endedAt: staleEndedAt, tail: staleOliveTail, log: [])
    }

    // 1. Mid-call retarget to HEX at 22:56:57Z (14:56:57 PT): neither the delta nor full instructions replay the previous call's raw lines.
    var voice = delegatorCall(on: ios)
    voice.connectedAt = connectedAt
    voice.retarget(to: hex, reason: "you opened it", endedAt: retargetAt)
    #expect(voice.instructionsContext.previousTail.isEmpty)

    var contextWithRecent = voice.instructionsContext
    contextWithRecent.recentMessages = ["assistant: HEX build is green."]
    let retargetDelta = VoiceInstructions.buildRetarget(contextWithRecent, engine: .gptLive)
    let retargetFull = VoiceInstructions.build(contextWithRecent, engine: .gptLive)
    #expect(retargetDelta.contains("\"HEX\""))
    #expect(retargetDelta.contains("HEX build is green."))
    #expect(!retargetDelta.contains("Olive"))
    #expect(!retargetDelta.contains("went through"))
    #expect(!retargetDelta.contains("Did you check notifications?"))
    #expect(!retargetDelta.contains("Previous voice call tail"))
    #expect(!retargetFull.contains("Olive"))
    #expect(!retargetFull.contains("# Previous Voice Call"))

    // Even if a caller passes raw `previousTail` directly to `buildRetarget`, switching sessions never replays it.
    var rawContext = contextWithRecent
    rawContext.previousTail = staleOliveTail
    #expect(!VoiceInstructions.buildRetarget(rawContext, engine: .gptLive).contains("Olive"))
    #expect(!VoiceInstructions.buildRetarget(rawContext, engine: .realtime).contains("Olive"))

    // 2. Starting a brand-new call directly on HEX strips Voice's own `assistant:` / `Voice:` lines from continuity.
    let freshOnHex = VoiceFeature.State(server: server, session: hex)
    #expect(freshOnHex.previousCallTail == ["user: Did you check notifications?"])
    let startPrompt = VoiceInstructions.build(freshOnHex.instructionsContext, engine: .gptLive)
    #expect(startPrompt.contains("# Previous Voice Call"))
    #expect(startPrompt.contains("silent memory"))
    #expect(startPrompt.contains("never completed outcomes or facts"))
    #expect(startPrompt.contains("user: Did you check notifications?"))
    #expect(!startPrompt.contains("Olive"))
    #expect(!startPrompt.contains("went through"))

    // 3. Saving a transcript record strips `assistant:` and `Voice:` lines from `tail` while keeping `log`.
    var saved = VoiceTranscriptRecord(endedAt: staleEndedAt, tail: [], log: [])
    saved.append(tail: staleOliveTail, log: staleOliveTail, endedAt: retargetAt)
    #expect(saved.tail == ["user: Did you check notifications?"])
    #expect(saved.log.count == staleOliveTail.count)
  }
}
