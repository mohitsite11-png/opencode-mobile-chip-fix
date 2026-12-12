import ComposableArchitecture
import Foundation
import Sharing
import Testing
@testable import OpenCode

@MainActor
@Suite(.serialized)
struct VoiceSessionDelegatorTests {
  let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  let otherServer = OpenCodeServer(url: "http://other.example.ts.net:4096", username: "", password: "")
  let session = OpenCodeSession(
    id: "ses_view",
    title: "Session View",
    projectID: "proj_1",
    directory: "/Users/alex/project",
    updatedAt: Date(timeIntervalSince1970: 100)
  )

  static func mockServerID(
    session: @escaping @Sendable () -> String = { "ses_unused" },
    message: @escaping @Sendable () -> String = { "msg_unused" }
  ) -> ServerIDClient {
    ServerIDClient(
      ascending: { _ in message() },
      descending: { _ in session() }
    )
  }

  /// Saves and restores every `@Shared` setting touched by these tests so
  /// `TestIsolationGuard` stays clean regardless of execution order.
  func preserveSettings() -> () -> Void {
    let prefs = VoiceRoutePreferences()
    let enabled = prefs.enabled
    let engine = prefs.engine
    let openAI = prefs.openAIKey
    let xai = prefs.xaiKey
    let provider = prefs.provider
    let voiceServer = prefs.voiceServer
    let support = prefs.support
    let voiceModels = prefs.voiceModels

    @Shared(.experimental(.voiceSessionDelegator)) var sessionDelegatorExperiment = false
    @Shared(.savedServer) var savedServer: OpenCodeServer?
    @Shared(.savedServers) var savedServers: [OpenCodeServer]
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    @Shared(.voiceDelegatorChoice) var delegatorChoice: VoiceDelegatorChoice
    @Shared(.voiceDelegatorSessionIDs) var delegatorSessionIDs: [String: String]
    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord]
    @Shared(.pinnedSessionKeys) var pinnedSessionKeys: [String]

    let oldExperiment = sessionDelegatorExperiment
    let oldSavedServer = savedServer
    let oldSavedServers = savedServers
    let oldVerified = verifiedKeyFingerprint
    let oldChoice = delegatorChoice
    let oldSessionIDs = delegatorSessionIDs
    let oldTranscripts = transcripts
    let oldPinned = pinnedSessionKeys

    prefs.$enabled.withLock { $0 = true }
    prefs.$engine.withLock { $0 = .gptLive }
    prefs.$openAIKey.withLock { $0 = nil }
    prefs.$xaiKey.withLock { $0 = nil }
    prefs.$provider.withLock { $0 = .openAI }
    prefs.$voiceServer.withLock { $0 = .automatic }
    prefs.$support.withLock { $0 = [:] }
    prefs.$voiceModels.withLock { $0 = [:] }
    $sessionDelegatorExperiment.withLock { $0 = false }
    $savedServer.withLock { $0 = nil }
    $savedServers.withLock { $0 = [] }
    $verifiedKeyFingerprint.withLock { $0 = nil }
    $delegatorChoice.withLock { $0 = .builtIn }
    $delegatorSessionIDs.withLock { $0 = [:] }
    $transcripts.withLock { $0 = [:] }
    $pinnedSessionKeys.withLock { $0 = [] }

    return {
      prefs.$enabled.withLock { $0 = enabled }
      prefs.$engine.withLock { $0 = engine }
      prefs.$openAIKey.withLock { $0 = openAI }
      prefs.$xaiKey.withLock { $0 = xai }
      prefs.$provider.withLock { $0 = provider }
      prefs.$voiceServer.withLock { $0 = voiceServer }
      prefs.$support.withLock { $0 = support }
      prefs.$voiceModels.withLock { $0 = voiceModels }
      $sessionDelegatorExperiment.withLock { $0 = oldExperiment }
      $savedServer.withLock { $0 = oldSavedServer }
      $savedServers.withLock { $0 = oldSavedServers }
      $verifiedKeyFingerprint.withLock { $0 = oldVerified }
      $delegatorChoice.withLock { $0 = oldChoice }
      $delegatorSessionIDs.withLock { $0 = oldSessionIDs }
      $transcripts.withLock { $0 = oldTranscripts }
      $pinnedSessionKeys.withLock { $0 = oldPinned }
    }
  }

  // MARK: - Choice, Route Availability & Wire Helpers

  @Test func choiceRoundTripsWithoutStoringServerURLsAndReportsRouteAvailability() {
    let picked = VoiceDelegatorChoice.pickedSession(
      .init(
        session: OpenCodeSession(
          id: "ses_home",
          title: "HOME",
          projectID: "p",
          directory: "/Users/alex/code/home",
          updatedAt: .distantPast
        ),
        on: server
      )
    )
    #expect(!picked.rawValue.contains("localhost"))
    #expect(picked.picked?.serverID.hasPrefix("srv_") == true)
    #expect(VoiceDelegatorChoice(rawValue: picked.rawValue) == picked)
    #expect(VoiceDelegatorChoice(rawValue: "built-in") == .builtIn)
    #expect(VoiceDelegatorChoice(rawValue: "automatic") == .automaticSession)
    #expect(VoiceDelegatorChoice(rawValue: "viewed") == .viewedSession)
    #expect(picked.belongs(to: server))
    #expect(!picked.belongs(to: otherServer))

    let serverAvail = VoiceDelegatorRouteAvailability.resolve(
      route: .server(.openAI(.gptLive)),
      selectedEngine: .gptLive
    )
    #expect(serverAvail.isAvailable)
    #expect(serverAvail.explanation == nil)

    let geminiAvail = VoiceDelegatorRouteAvailability.resolve(
      route: .server(.geminiLive),
      selectedEngine: .gptLive
    )
    #expect(!geminiAvail.isAvailable)
    #expect(geminiAvail.explanation?.contains("Gemini Live") == true)

    let realtimeAvail = VoiceDelegatorRouteAvailability.resolve(
      route: .phoneKey(.realtime),
      selectedEngine: .realtime
    )
    #expect(!realtimeAvail.isAvailable)
    #expect(realtimeAvail.explanation?.contains("GPT-Live") == true)

    let serverRealtimeAvail = VoiceDelegatorRouteAvailability.resolve(
      route: .server(.openAI(.realtime)),
      selectedEngine: .realtime
    )
    #expect(!serverRealtimeAvail.isAvailable)
    #expect(serverRealtimeAvail.explanation?.contains("GPT-Live") == true)

    let phoneLiveAvail = VoiceDelegatorRouteAvailability.resolve(
      route: .phoneKey(.gptLive),
      selectedEngine: .gptLive
    )
    #expect(phoneLiveAvail.isAvailable)
    #expect(phoneLiveAvail.explanation == nil)

    let restore = preserveSettings(); defer { restore() }
    var settings = VoiceSettingsFeature.State(server: server, sessions: [session])
    settings.$voiceSessionDelegatorExperiment.withLock { $0 = true }
    settings.$serverVoiceSupportByServer.withLock { $0[server.persistenceID] = .supported }
    settings.$voiceDelegatorChoice.withLock { $0 = .viewedSession }
    #expect(settings.delegatorRouteAvailability == .available)
    #expect(settings.delegatorRowValue == "Viewed Session")
    settings.$serverVoiceProvider.withLock { $0 = .geminiLive }
    #expect(settings.delegatorRouteAvailability == .geminiLive)
    #expect(settings.delegatorRowValue == "Direct · Session unavailable")
  }

  @Test func startSupportsSessionDelegatorOnServerVoiceAndPhoneKeyGPTLive() async {
    let restore = preserveSettings(); defer { restore() }
    let prefs = VoiceRoutePreferences()
    let logDir = FileManager.default.temporaryDirectory.appending(path: "voice-sdel-\(UUID())")
    defer { try? FileManager.default.removeItem(at: logDir) }
    let recorder = VoiceCallLogRecorder(directory: logDir)

    @Shared(.voiceDelegatorChoice) var delegatorChoice: VoiceDelegatorChoice
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    $delegatorChoice.withLock { $0 = .automaticSession }

    // 1. Server Voice brokered GPT-Live -> uses OpenCode Session Delegator with client delegation (no phone key needed).
    prefs.$provider.withLock { $0 = .openAI }
    prefs.$support.withLock { $0[server.persistenceID] = .supported }
    prefs.$voiceModels.withLock { $0[server.persistenceID] = .listed([ServerVoiceModel(model: "gpt-live-1", provider: "openai", available: true)]) }

    var serverState = VoiceFeature.State(server: server, session: session)
    serverState.serverVoiceSupport = .supported

    let startedConfigs = LockIsolated<[RealtimeSessionConfig]>([])
    let serverStore = TestStore(initialState: serverState) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.uuid = .incrementing
      $0.experimentalFeatures = .enabling([.voiceSessionDelegator])
      $0.voiceDelegator.isEnabled = true
      $0.voiceCallLog = VoiceCallLogClient(recorder: recorder)
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.serverVoice.checkSupport = { _ in .supported }
      $0.voiceCall.start = { key, config in
        #expect(key.isEmpty)
        startedConfigs.withValue { $0.append(config) }
        return AsyncThrowingStream { $0.finish() }
      }
    }
    serverStore.exhaustivity = .off(showSkippedAssertions: false)
    await serverStore.send(.start)
    await serverStore.skipReceivedActions(strict: false)
    #expect(serverStore.state.activeRoute == .server(.openAI(.gptLive)))
    #expect(!serverStore.state.usesDelegator)
    #expect(serverStore.state.usesSessionDelegator)
    #expect(startedConfigs.value.first?.liveDelegation == .client)
    #expect(startedConfigs.value.first?.unboundSpeechUsesInstructions == true)

    // 2. Phone-key GPT-Live -> locks in OpenCode Session Delegator & unboundSpeechUsesInstructions.
    startedConfigs.setValue([])
    prefs.$voiceServer.withLock { $0 = .phone }
    prefs.$openAIKey.withLock { $0 = "sk-test" }
    $verifiedKeyFingerprint.withLock {
      $0 = VoiceKeyFingerprint.make(key: "sk-test", model: VoiceEngine.gptLive.modelID)
    }

    let phoneState = VoiceFeature.State(server: server, session: session)
    let phoneStore = TestStore(initialState: phoneState) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 110)
      $0.uuid = .incrementing
      $0.experimentalFeatures = .enabling([.voiceSessionDelegator])
      $0.voiceDelegator.isEnabled = true
      $0.voiceCallLog = VoiceCallLogClient(recorder: recorder)
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { _, config in
        startedConfigs.withValue { $0.append(config) }
        return AsyncThrowingStream { $0.finish() }
      }
    }
    phoneStore.exhaustivity = .off(showSkippedAssertions: false)
    await phoneStore.send(.start)
    await phoneStore.skipReceivedActions(strict: false)
    #expect(phoneStore.state.activeRoute == .phoneKey(.gptLive))
    #expect(!phoneStore.state.usesDelegator)
    #expect(phoneStore.state.usesSessionDelegator)
    #expect(startedConfigs.value.first?.unboundSpeechUsesInstructions == true)
  }

  @Test func sseIgnoresSupersededExecutionInterruptionsAndDecodesRunMessageToolCalls() throws {
    let decoder = JSONDecoder()
    let supersededFrame = Data(
      #"{"type":"session.execution.interrupted","data":{"sessionID":"ses_voice","reason":"superseded"}}"#.utf8
    )
    #expect(try OpenCodeClient.decodeStreamFrame(supersededFrame, decoder: decoder) == nil)

    let cancelledFrame = Data(
      #"{"type":"session.execution.interrupted","data":{"sessionID":"ses_voice","reason":"cancelled"}}"#.utf8
    )
    #expect(
      try OpenCodeClient.decodeStreamFrame(cancelledFrame, decoder: decoder)
        == .executionEnded(sessionID: "ses_voice")
    )

    let missingReasonFrame = Data(
      #"{"type":"session.execution.interrupted","data":{"sessionID":"ses_voice"}}"#.utf8
    )
    #expect(
      try OpenCodeClient.decodeStreamFrame(missingReasonFrame, decoder: decoder)
        == .executionEnded(sessionID: "ses_voice")
    )

    let pageData = Data(
      #"""
      {
        "data": [
          {
            "id": "msg_asst_1",
            "type": "assistant",
            "content": [
              {
                "id": "call_open_1",
                "type": "tool",
                "name": "ios_voice_open_session",
                "state": { "input": { "session_id": "ses_target" } }
              },
              {
                "type": "text",
                "text": "Opened the target session."
              }
            ]
          },
          {
            "id": "msg_user_1",
            "type": "user",
            "text": "Open target"
          }
        ]
      }
      """#.utf8
    )
    let page = try OpenCodeClient.decodeRunMessages(pageData)
    #expect(page.messages.map(\.id) == ["msg_user_1", "msg_asst_1"])
    #expect(
      page.messages[1].toolCalls == [
        OpenCodeRunMessage.ToolCall(
          id: "call_open_1",
          name: "ios_voice_open_session",
          input: .object(["session_id": .string("ses_target")])
        )
      ]
    )
  }

  @Test func spokenReplyCollapsesCodeBlocksAndStripsMarkdownWhilePreservingIdentifiers() {
    let markdown = """
      ## Build Summary

      - Fixed **crash** in [VoiceFeature](https://example.com/file) using `ios_voice_say`.
      - Kept _plain emphasis_ and `snake_case_id` intact.

      ```swift
      let x = 42
      print(x)
      ```
      """
    let cleaned = VoiceSessionDelegator.spokenReply(from: markdown)
    #expect(!cleaned.contains("##"))
    #expect(!cleaned.contains("**"))
    #expect(!cleaned.contains("https://example.com"))
    #expect(!cleaned.contains("let x = 42"))
    #expect(cleaned.contains("Build Summary"))
    #expect(cleaned.contains("Fixed crash in VoiceFeature using ios_voice_say."))
    #expect(cleaned.contains("Kept plain emphasis and snake_case_id intact."))

    let codeOnly = VoiceSessionDelegator.spokenReply(from: "```swift\nlet x = 42\n```")
    #expect(codeOnly == "The session returned a code block in the transcript.")
  }

  // MARK: - Point 1 & 2: Automatic Session, Watermarked Deltas, Context Deduplication & ReplyWatch

  @Test func automaticSessionCreatesVoiceSessionOnceAndSendsWatermarkedDeltasWithDeduplicatedContext() async {
    let restore = preserveSettings(); defer { restore() }
    let defaultModel = OpenCodeModelRef(id: "claude-sonnet-5-5", providerID: "opencode")
    var state = VoiceFeature.State(server: server, session: session)
    state.pendingModel = defaultModel
    state.phase = .live
    state.usesSessionDelegator = true
    state.$voiceDelegatorChoice.withLock { $0 = .automaticSession }
    _ = state.tail.record(.user, "Check the failing tests.", id: "u1")
    _ = state.tail.record(.assistant, "Checking now.", id: "a1")

    let sentPrompts = LockIsolated<[(sessionID: String, text: String, delivery: OpenCodeDelivery?, messageID: String?)]>([])
    let createdDirs = LockIsolated<[String]>([])
    let renamed = LockIsolated<[(String, String)]>([])
    let modelSwitches = LockIsolated<[(String, OpenCodeModelRef)]>([])
    let completed = LockIsolated<[(String, String)]>([])
    let announced = LockIsolated<[String]>([])
    let nextID = LockIsolated(0)

    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.promptOutbox = PromptOutbox()
      $0.serverID = Self.mockServerID(
        session: {
          let n = nextID.withValue { $0 += 1; return $0 }
          return "ses_auto_\(n)"
        },
        message: {
          let n = nextID.withValue { $0 += 1; return $0 }
          return "msg_voice_\(n)"
        }
      )
      $0.openCodeClient.searchSessions = { _, _, _ in [] }
      $0.openCodeClient.listDirectory = { _, path in
        #expect(path == nil)
        return OpenCodeDirectoryListing(directory: "/Users/alex/workspace", folders: [])
      }
      $0.openCodeClient.createSession = { _, directory, sessionID in
        createdDirs.withValue { $0.append(directory) }
        return OpenCodeSession(
          id: sessionID ?? "ses_fallback",
          title: "Untitled",
          projectID: "proj_ws",
          directory: directory,
          updatedAt: Date(timeIntervalSince1970: 1_000)
        )
      }
      $0.openCodeClient.renameSession = { _, id, title in
        renamed.withValue { $0.append((id, title)) }
      }
      $0.openCodeClient.switchModel = { _, id, model in
        modelSwitches.withValue { $0.append((id, model)) }
      }
      $0.openCodeClient.moveToBackground = { _, _ in }
      $0.openCodeClient.sendDeliveredPrompt = { _, sessionID, text, delivery in
        let mid = PromptMessageID.current
        sentPrompts.withValue { $0.append((sessionID, text, delivery, mid)) }
        return mid ?? "msg_generated"
      }
      $0.voiceWork.awaitReply = { _, sessionID, promptID in
        #expect(sessionID == "ses_auto_1")
        return promptID == "msg_voice_2"
          ? "**Two** unit tests failed in `VoiceTests.swift`."
          : "Re-ran them; both pass now."
      }
      $0.voiceCall.completeFunction = { callID, output in
        completed.withValue { $0.append((callID, output)) }
      }
      $0.voiceCall.announce = { _, _, text in
        announced.withValue { $0.append(text) }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Turn 1: creates "Voice" session once, sets initial model once, sends active-call header + context + delta.
    await store.send(
      .callEvent(.functionCall(callID: "del_1", name: "delegate", arguments: .object(["text": .string("Checking now.")])))
    )
    await store.receive(\.delegate.delegatorSessionCreated)
    await store.skipReceivedActions(strict: false)

    let serverKey = VoiceDelegatorWorkspace.serverID(server)
    #expect(store.state.voiceDelegatorSessionIDs[serverKey] == "ses_auto_1")
    #expect(createdDirs.value == ["/Users/alex/workspace"])
    #expect(renamed.value.map(\.0) == ["ses_auto_1"])
    #expect(renamed.value.map(\.1) == ["Voice"])
    #expect(modelSwitches.value.count == 1)
    #expect(modelSwitches.value.first?.0 == "ses_auto_1")
    #expect(modelSwitches.value.first?.1 == defaultModel)

    #expect(sentPrompts.value.count == 1)
    let firstPrompt = sentPrompts.value[0]
    #expect(firstPrompt.sessionID == "ses_auto_1")
    #expect(firstPrompt.delivery == .steer)
    #expect(firstPrompt.messageID == "msg_voice_2")
    #expect(firstPrompt.text.contains("[Voice call active]"))
    #expect(firstPrompt.text.contains(#"[iPhone context] Call on session "Session View" (ses_view) · Assume the user isn't looking at the screen"#))
    #expect(firstPrompt.text.contains("[Voice delta]\nUser: Check the failing tests.\nVoice: Checking now."))
    #expect(completed.value.count == 1)
    #expect(completed.value[0].0 == "del_1")
    #expect(completed.value[0].1 == "[COMPLETE] Two unit tests failed in VoiceTests.swift.")
    #expect(announced.value.isEmpty, "Delegator's own reply must not also fire a duplicate [Session update] notice")

    // Turn 2 on the same screen: reuses cached "Voice" session, does NOT switch model again,
    // omits [Voice call active] and unchanged [iPhone context], and sends ONLY new delta lines.
    await store.send(.callEvent(.userTranscript(itemID: "u2", text: "Fix them and re-run.", final: true)))
    await store.send(
      .callEvent(.functionCall(callID: "del_2", name: "delegate", arguments: .object([:])))
    )
    await store.skipReceivedActions(strict: false)

    #expect(createdDirs.value.count == 1)
    #expect(modelSwitches.value.count == 1, "Model is only set when creating the Voice session")
    #expect(sentPrompts.value.count == 2)
    let secondPrompt = sentPrompts.value[1]
    #expect(secondPrompt.sessionID == "ses_auto_1")
    #expect(!secondPrompt.text.contains("[Voice call active]"))
    #expect(!secondPrompt.text.contains("[iPhone context]"))
    #expect(!secondPrompt.text.contains("Check the failing tests."))
    #expect(secondPrompt.text == "[Voice delta]\nUser: Fix them and re-run.")
    #expect(completed.value.count == 2)
    #expect(completed.value[1].1 == "[COMPLETE] Re-ran them; both pass now.")

    // Turn 3 after targetNeedsInput changes: includes updated [iPhone context], still omits [Voice call active].
    var movedState = store.state
    movedState.targetNeedsInput = true
    let movedStore = TestStore(initialState: movedState) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 1_010)
      $0.promptOutbox = PromptOutbox()
      $0.serverID = Self.mockServerID(session: { "ses_unused" }, message: { "msg_voice_9" })
      $0.openCodeClient.moveToBackground = { _, _ in }
      $0.openCodeClient.sendDeliveredPrompt = { _, sessionID, text, delivery in
        let mid = PromptMessageID.current
        sentPrompts.withValue { $0.append((sessionID, text, delivery, mid)) }
        return mid ?? "msg_voice_9"
      }
      $0.voiceWork.awaitReply = { _, _, _ in "Approved." }
      $0.voiceCall.completeFunction = { callID, output in completed.withValue { $0.append((callID, output)) } }
    }
    movedStore.exhaustivity = .off(showSkippedAssertions: false)
    await movedStore.send(.callEvent(.userTranscript(itemID: "u3", text: "What needs my input?", final: true)))
    await movedStore.send(.callEvent(.functionCall(callID: "del_3", name: "delegate", arguments: .object([:]))))
    await movedStore.skipReceivedActions(strict: false)

    let thirdPrompt = sentPrompts.value[2]
    #expect(!thirdPrompt.text.contains("[Voice call active]"))
    #expect(thirdPrompt.text.contains(#"[iPhone context] Call on session "Session View" (ses_view) · needs input · Assume the user isn't looking at the screen"#))
    #expect(thirdPrompt.text.contains("User: What needs my input?"))
  }

  // MARK: - Point 2 & 6: Superseded Steer Exhaustive State Machine

  @Test func newerSteerSupersedesEarlierDelegationAndSpeaksOnlyCombinedFinalReply() async {
    let restore = preserveSettings(); defer { restore() }
    let picked = VoiceDelegatorChoice.PickedSession(
      serverID: VoiceDelegatorWorkspace.serverID(server),
      sessionID: "ses_home",
      title: "HOME",
      projectName: "home"
    )
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .live
    state.usesSessionDelegator = true
    state.$voiceDelegatorChoice.withLock { $0 = .pickedSession(picked) }
    _ = state.tail.record(.user, "Run the smoke tests.", id: "u1")

    let waitGate1 = AsyncStream<String>.makeStream()
    let waitGate2 = AsyncStream<String>.makeStream()
    let abandoned = LockIsolated<[String]>([])
    let completed = LockIsolated<[(String, String)]>([])
    let activities = LockIsolated<[[String?]]>([])
    let msgCounter = LockIsolated(0)

    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 2_000)
      $0.promptOutbox = PromptOutbox()
      $0.serverID = Self.mockServerID(
        session: { "ses_unused" },
        message: {
          let n = msgCounter.withValue { $0 += 1; return $0 }
          return "msg_\(n)"
        }
      )
      $0.openCodeClient.moveToBackground = { _, _ in }
      $0.openCodeClient.sendDeliveredPrompt = { _, _, _, _ in
        PromptMessageID.current ?? "msg_fallback"
      }
      $0.voiceWork.awaitReply = { _, _, promptID in
        let stream = promptID == "msg_1" ? waitGate1.stream : waitGate2.stream
        for await reply in stream { return reply }
        return nil
      }
      $0.voiceCall.closeDelegation = { id, _ in abandoned.withValue { $0.append(id) } }
      $0.voiceCall.completeFunction = { id, out in completed.withValue { $0.append((id, out)) } }
      $0.voiceCall.noteProgressActivity = { id, activity in activities.withValue { $0.append([id, activity]) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.callEvent(.functionCall(callID: "del_1", name: "delegate", arguments: .object([:]))))
    await store.receive(\.sessionDelegatorAdmitted)
    await store.send(.sessionDelegatorTools(sessionID: "ses_home", events: [.toolInputStarted(messageID: "m1", toolID: "t_shell", name: "shell")]))
    #expect(await eventually { activities.value.count == 1 })
    #expect(activities.value == [["del_1", "running a command"]])

    // User steers again mid-turn before del_1 finishes.
    await store.send(.callEvent(.userTranscript(itemID: "u2", text: "Actually only run VoiceTests.", final: true)))
    await store.send(.callEvent(.functionCall(callID: "del_2", name: "delegate", arguments: .object([:]))))
    await store.receive(\.sessionDelegatorAdmitted)

    #expect(abandoned.value == ["del_1"], "Earlier delegation is abandoned as soon as the newer steer is admitted")
    // The follow-up says what the run it joined is doing; the superseded
    // turn hears nothing more.
    #expect(await eventually { activities.value.count == 2 })
    await store.send(.sessionDelegatorTools(sessionID: "ses_home", events: [.toolInputStarted(messageID: "m2", toolID: "t_grep", name: "grep")]))
    #expect(await eventually { activities.value.count == 3 })
    #expect(activities.value == [["del_1", "running a command"], ["del_2", "running a command"], ["del_2", "searching the code"]])
    #expect(store.state.sessionDelegator.turns.first(where: { $0.callID == "del_1" })?.superseded == true)
    #expect(store.state.sessionDelegator.turns.first(where: { $0.callID == "del_2" })?.superseded == false)

    // Even if a late completion arrives for msg_1, it was cancelled/superseded and must not speak or close early.
    waitGate1.continuation.finish()
    await store.send(.replyWatch(.waitSucceeded(promptID: "msg_1", reply: "Stale partial reply that must not be spoken.")))
    #expect(completed.value.isEmpty, "Superseded delegation must not complete or close the active turn early")

    waitGate2.continuation.yield("Ran VoiceTests only; all 14 passed.")
    waitGate2.continuation.finish()
    await store.receive(\.replyWatch)
    await store.skipReceivedActions(strict: false)

    #expect(completed.value.count == 1)
    #expect(completed.value[0].0 == "del_2")
    #expect(completed.value[0].1 == "[COMPLETE] Ran VoiceTests only; all 14 passed.")
    #expect(store.state.sessionDelegator.turns.isEmpty)
    #expect(!store.state.isWorking)
  }

  // MARK: - Point 4 & 5: Live Tool Captions and All Five ios_voice_* Tools

  @Test func liveToolCaptionsUpdateStatusAndTargetsWithoutSendingMidTurnThinkingAppends() async {
    let restore = preserveSettings(); defer { restore() }
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .live
    state.usesSessionDelegator = true
    state.sessionDelegator.activeSessionID = session.id
    state.sessionDelegator.turns = [
      .init(
        callID: "del_1",
        capture: state.tail.capture(),
        sessionID: session.id,
        title: session.title,
        promptID: "msg_1",
        saidTurn: 0
      )
    ]
    state.delegatorWork = ["del_1"]

    let activities = LockIsolated<[[String?]]>([])
    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.voiceCall.noteProgressActivity = { callID, activity in activities.withValue { $0.append([callID, activity]) } }
    }

    await store.send(
      .sessionDelegatorTools(
        sessionID: session.id,
        events: [
          .toolInputStarted(messageID: "m1", toolID: "t1", name: "read"),
          .toolCalled(messageID: "m1", toolID: "t1", input: .object(["path": .string("/Users/alex/project/VoiceFeature.swift")])),
        ]
      )
    ) {
      $0.sessionDelegator.toolNames["t1"] = "read"
      $0.sessionDelegator.runningTools = [
        .init(id: "t1", name: "read", label: "Reading VoiceFeature.swift", sessionID: session.id)
      ]
    }
    #expect(store.state.statusText == "Reading VoiceFeature.swift")
    #expect(store.state.captionTargets.last?.text == "Reading VoiceFeature.swift")
    await store.finish()
    // The spoken "still working" line, if one comes due, says what's running.
    #expect(activities.value == [["del_1", "reading files"]])

    await store.send(
      .sessionDelegatorTools(
        sessionID: session.id,
        events: [.toolSucceeded(messageID: "m1", toolID: "t1", output: ["ok"], metadata: [:])]
      )
    ) {
      $0.sessionDelegator.toolNames.removeValue(forKey: "t1")
      $0.sessionDelegator.runningTools = []
    }
    #expect(store.state.statusText == "Working")
    await store.finish()
    #expect(activities.value == [["del_1", "reading files"], ["del_1", nil]])
  }

  @Test func phoneSideToolEffectsApplyOpenPinWatchSayAndEndCallFromToolInput() async throws {
    let restore = preserveSettings(); defer { restore() }
    let targetSession = OpenCodeSession(
      id: "ses_target",
      title: "Target Bug",
      projectID: "proj_1",
      directory: "/Users/alex/target",
      updatedAt: Date(timeIntervalSince1970: 200)
    )
    let bgSession = OpenCodeSession(
      id: "ses_bg",
      title: "CI Runner",
      projectID: "proj_1",
      directory: "/Users/alex/ci",
      updatedAt: Date(timeIntervalSince1970: 210)
    )

    var home = HomeFeature.State(
      server: server,
      snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session, targetSession, bgSession], activeSessionIDs: [])
    )
    home.transcriptCache[session.id] = []
    home.transcriptCache[targetSession.id] = []
    home.sessionDetail = home.makeDetail(for: session, cachedItems: [])

    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesSessionDelegator = true
    voice.sessionDelegator.activeSessionID = "ses_voice"
    voice.sessionDelegator.turns = [
      VoiceSessionDelegator.State.Turn(
        callID: "del_1",
        capture: voice.tail.capture(),
        sessionID: "ses_voice",
        title: "Voice",
        promptID: "msg_1",
        saidTurn: 0
      )
    ]
    voice.delegatorWork = ["del_1"]
    _ = voice.replyWatch.step(.callPhaseChanged(.live))
    _ = voice.replyWatch.step(.delegatorStarted(requestID: "del_1"))
    _ = voice.replyWatch.step(.delegatorWaiting(sessionID: "ses_voice", requestID: "del_1", isWaiting: true))
    _ = voice.replyWatch.step(.sent([ReplyWatch.Prompt(promptID: "msg_1", sessionID: "ses_voice", title: "Voice")]))
    home.sessionDetail?.voice = voice

    let announced = LockIsolated<[String]>([])
    let completed = LockIsolated<[(String, String)]>([])
    let stopped = LockIsolated<[String]>([])
    let bgGate = AsyncStream<Void>.makeStream()

    let store = TestStore(initialState: home) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 3_000)
      $0.openCodeClient.getSession = { _, id in
        switch id {
        case targetSession.id: return targetSession
        case bgSession.id: return bgSession
        default: return session
        }
      }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.voiceWork.awaitIdle = { _, sessionID in
        #expect(sessionID == bgSession.id)
        for await _ in bgGate.stream { break }
      }
      $0.voiceWork.backgroundReply = { _, sessionID in
        #expect(sessionID == bgSession.id)
        return "CI passed on all shards."
      }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
      $0.voiceCall.stopProgressLine = { id in stopped.withValue { $0.append(id) } }
      $0.voiceCall.completeFunction = { id, out in completed.withValue { $0.append((id, out)) } }
      $0.voiceCall.retarget = {}
      $0.voiceCall.updateInstructions = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Stream contentBatch for "ses_voice" (off-screen delegator session!) with open, pin, watch, and say tools.
    let toolEvents: [OpenCodeLiveContentEvent] = [
      .toolInputStarted(messageID: "m1", toolID: "t_say", name: "ios_voice_say"),
      .toolCalled(messageID: "m1", toolID: "t_say", input: .object(["text": .string("**Opening** Target Bug and watching CI.")])),
      // Duplicate toolCalled for same toolID is ignored idempotently.
      .toolCalled(messageID: "m1", toolID: "t_say", input: .object(["text": .string("**Opening** Target Bug and watching CI.")])),
      .toolInputStarted(messageID: "m1", toolID: "t_pin", name: "ios_voice_pin_session"),
      .toolCalled(messageID: "m1", toolID: "t_pin", input: .object(["session_id": .string(targetSession.id), "pinned": .bool(true)])),
      .toolInputStarted(messageID: "m1", toolID: "t_open", name: "ios_voice_open_session"),
      .toolCalled(messageID: "m1", toolID: "t_open", input: .object(["session_id": .string(targetSession.id)])),
      .toolInputStarted(messageID: "m1", toolID: "t_watch", name: "ios_voice_watch_session"),
      .toolCalled(messageID: "m1", toolID: "t_watch", input: .object(["session_id": .string(bgSession.id), "note": .string("Run CI")])),
    ]
    await store.send(.serverEvent(.contentBatch(sessionID: "ses_voice", events: toolEvents)))
    await store.skipReceivedActions(strict: false)

    // 1. ios_voice_say announced once, stripped of Markdown.
    #expect(announced.value == [
      "Say this brief status update aloud to the user now while the session keeps working: Opening Target Bug and watching CI."
    ])
    // Its own status replaces the "still working" line.
    #expect(stopped.value == ["del_1"])
    // 2. ios_voice_pin_session pinned targetSession.
    #expect(store.state.pinnedSessionKeys.contains(store.state.sessionKey(targetSession.id)))
    // 3. App now arbitrates SSE with MCP; Home alone never does its lookup.
    #expect(store.state.sessionDetail?.session?.id == session.id)
    #expect(store.state.sessionDetail?.voice?.target.sessionID == session.id)
    #expect(store.state.sessionDetail?.voice?.sessionDelegator.hasActiveTurns == true)
    // 4. ios_voice_watch_session registered bgSession in ReplyWatch; finish delegator turn first, then bgSession!
    await store.send(
      .sessionDetail(.presented(.voice(.presented(.replyWatch(.waitSucceeded(promptID: "msg_1", reply: "Opened Target Bug and watching CI."))))))
    )
    await store.skipReceivedActions(strict: false)
    #expect(completed.value.count == 1)
    #expect(completed.value[0].1 == "[COMPLETE] Opened Target Bug and watching CI.")

    bgGate.continuation.yield(())
    bgGate.continuation.finish()
    await store.skipReceivedActions(strict: false)
    #expect(announced.value.count == 2)
    #expect(announced.value[1].contains("CI Runner"))
    #expect(announced.value[1].contains("CI passed on all shards."))

    // 5. ios_voice_end_call during a goodbye turn waits for the delegation to settle, then ends the call.
    await store.send(
      .sessionDetail(.presented(.voice(.presented(.callEvent(.userTranscript(itemID: "u_bye", text: "Thanks, bye!", final: true))))))
    )
    var goodbyeVoice = try #require(store.state.sessionDetail?.voice)
    goodbyeVoice.sessionDelegator.activeSessionID = "ses_voice"
    goodbyeVoice.sessionDelegator.turns = [
      VoiceSessionDelegator.State.Turn(
        callID: "del_bye",
        capture: goodbyeVoice.tail.capture(),
        sessionID: "ses_voice",
        title: "Voice",
        promptID: "msg_bye",
        saidTurn: goodbyeVoice.replyWatch.userTurns
      )
    ]
    goodbyeVoice.delegatorWork = ["del_bye"]
    _ = goodbyeVoice.replyWatch.step(.delegatorStarted(requestID: "del_bye"))
    _ = goodbyeVoice.replyWatch.step(.delegatorWaiting(sessionID: "ses_voice", requestID: "del_bye", isWaiting: true))
    _ = goodbyeVoice.replyWatch.step(.sent([ReplyWatch.Prompt(promptID: "msg_bye", sessionID: "ses_voice", title: "Voice")]))

    let endedCalls = LockIsolated(0)
    let goodbyeClock = TestClock()
    let goodbyeStore = TestStore(initialState: goodbyeVoice) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = goodbyeClock
      $0.date.now = Date(timeIntervalSince1970: 3_100)
      $0.voiceCall.completeFunction = { id, out in completed.withValue { $0.append((id, out)) } }
      $0.voiceCall.end = { endedCalls.withValue { $0 += 1 } }
    }
    goodbyeStore.exhaustivity = .off(showSkippedAssertions: false)
    let endCallEvents: [OpenCodeLiveContentEvent] = [
      .toolInputStarted(messageID: "m_bye", toolID: "t_end", name: "ios_voice_end_call"),
      .toolCalled(messageID: "m_bye", toolID: "t_end", input: .object([:])),
    ]
    await goodbyeStore.send(.sessionDelegatorTools(sessionID: "ses_voice", events: endCallEvents))
    #expect(goodbyeStore.state.endsAfterDelegation)
    #expect(goodbyeStore.state.phase == .live, "Call stays live until the delegator's spoken goodbye reply settles")

    await goodbyeStore.send(.replyWatch(.waitSucceeded(promptID: "msg_bye", reply: "Talk soon!")))
    await goodbyeStore.skipReceivedActions(strict: false)
    #expect(goodbyeStore.state.phase == .endingAfterGoodbye(spoken: false))

    await goodbyeClock.advance(by: .seconds(8))
    await goodbyeStore.receive(\.endTapped)
    await goodbyeStore.skipReceivedActions(strict: false)
    #expect(goodbyeStore.state.phase == .ended)
    #expect(endedCalls.value == 1)

    await store.skipInFlightEffects()
  }

  // MARK: - Point 6: Cancellation, Reconnect Reconciliation, Deleted Session & Cross-Server Pick

  @Test func endingCallMidAdmissionCancelsEffectsAndReleasesTailCaptureExhaustively() async {
    let restore = preserveSettings(); defer { restore() }
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .live
    state.usesSessionDelegator = true
    state.$voiceDelegatorChoice.withLock { $0 = .viewedSession }
    _ = state.tail.record(.user, "Deploy staging.", id: "u1")

    let admissionGate = AsyncStream<Void>.makeStream()
    let endedCalls = LockIsolated(0)

    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 4_000)
      $0.serverID = Self.mockServerID(session: { "ses_auto" }, message: { "msg_1" })
      $0.voiceSessionDelegator.submit = { _ throws(OpenCodeClientError) in
        for await _ in admissionGate.stream { break }
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.voiceCall.end = { endedCalls.withValue { $0 += 1 } }
    }

    await store.send(.callEvent(.functionCall(callID: "del_cancel", name: "delegate", arguments: .object([:])))) {
      $0.replyWatch.noteUserActed()
      let capture = $0.tail.capture()
      $0.sessionDelegator.activeSessionID = "ses_view"
      $0.sessionDelegator.turns = [
        VoiceSessionDelegator.State.Turn(
          callID: "del_cancel",
          capture: capture,
          sessionID: "ses_view",
          admitting: true,
          saidTurn: 1
        )
      ]
      $0.delegatorWork = ["del_cancel"]
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "del_cancel"))
    }

    // Hang up while admission is still in flight: cancels workAdmission cleanly and releases tail capture.
    await store.send(.endTapped) {
      _ = $0.replyWatch.step(.callPhaseChanged(.ended))
      $0.delegatorWork = []
      for capture in $0.sessionDelegator.resetForCallEnd() {
        $0.tail.release(capture)
      }
      $0.persistTranscript(endedAt: Date(timeIntervalSince1970: 4_000))
      $0.phase = .ended
    }
    await store.receive(\.delegate.ended)

    // Verify the unadmitted capture was released back into tail so a retry or next call still has it!
    var probeTail = store.state.tail
    #expect(probeTail.capture().userText == "Deploy staging.")
    #expect(endedCalls.value == 1)
    admissionGate.continuation.finish()
  }

  @Test func sseReconnectMidTurnReconcilesMissedPhoneToolEffectsFromRESTWithoutDuplicates() async {
    let restore = preserveSettings(); defer { restore() }
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .live
    state.usesSessionDelegator = true
    state.sessionDelegator.activeSessionID = "ses_voice"
    state.sessionDelegator.appliedToolCallIDs = ["t_already_applied"]
    state.sessionDelegator.turns = [
      VoiceSessionDelegator.State.Turn(
        callID: "del_1",
        capture: state.tail.capture(),
        sessionID: "ses_voice",
        title: "Voice",
        promptID: "msg_anchor",
        saidTurn: 0
      )
    ]
    state.delegatorWork = ["del_1"]

    let target = OpenCodeSession(
      id: "ses_missed",
      title: "Missed Open",
      projectID: "p",
      directory: "/Users/alex/missed",
      updatedAt: .distantPast
    )
    let announced = LockIsolated<[String]>([])

    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.openCodeClient.runMessages = { _, sessionID, _ in
        #expect(sessionID == "ses_voice")
        return OpenCodeRunMessagesPage(
          messages: [
            OpenCodeRunMessage(id: "msg_older", type: "assistant", text: "Old", toolCalls: [
              .init(id: "t_before_anchor", name: "ios_voice_say", input: .object(["text": .string("Old turn")]))
            ]),
            OpenCodeRunMessage(id: "msg_anchor", type: "user", text: "Prompt"),
            OpenCodeRunMessage(id: "msg_reply", type: "assistant", text: "", toolCalls: [
              .init(id: "t_already_applied", name: "ios_voice_say", input: .object(["text": .string("Already spoken")])),
              .init(id: "t_missed_open", name: "ios_voice_open_session", input: .object(["session_id": .string(target.id)])),
            ]),
          ],
          next: nil
        )
      }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
      $0.openCodeClient.getSession = { _, _ in target }
    }

    let expectedCalls: [OpenCodeRunMessage.ToolCall] = [
      .init(id: "t_already_applied", name: "ios_voice_say", input: .object(["text": .string("Already spoken")])),
      .init(id: "t_missed_open", name: "ios_voice_open_session", input: .object(["session_id": .string(target.id)])),
    ]
    await store.send(.sessionDelegatorStreamReconnected) {
      $0.sessionDelegator.turns[0].reconnectedMidTurn = true
    }
    await store.receive(.sessionDelegatorReconciledTools(expectedCalls)) {
      $0.sessionDelegator.appliedToolCallIDs.insert("t_missed_open")
    }
    await store.receive(.delegate(.openSessionRequested(toolID: "t_missed_open", targetID: target.id)))
    await store.finish()
    #expect(announced.value.isEmpty, "Pre-anchor and already-applied tool IDs must not re-fire on reconnect")
  }

  @Test func crossServerPickedSessionDeletedSessionAndStaleAutomaticCacheRecoverCleanly() async {
    let restore = preserveSettings(); defer { restore() }
    // 1. Picked session on another server fails immediately with clear guidance and releases capture.
    let wrongServerPick = VoiceDelegatorChoice.pickedSession(
      .init(
        session: OpenCodeSession(
          id: "ses_remote",
          title: "Remote HOME",
          projectID: "p",
          directory: "/remote",
          updatedAt: .distantPast
        ),
        on: otherServer
      )
    )
    var crossState = VoiceFeature.State(server: server, session: session)
    crossState.phase = .live
    crossState.usesSessionDelegator = true
    crossState.$voiceDelegatorChoice.withLock { $0 = wrongServerPick }
    _ = crossState.tail.record(.user, "Check status.", id: "u1")

    let completed = LockIsolated<[(String, String)]>([])
    let crossStore = TestStore(initialState: crossState) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 5_000)
      $0.serverID = Self.mockServerID(session: { "ses_x" }, message: { "msg_x" })
      $0.voiceCall.completeFunction = { id, out in completed.withValue { $0.append((id, out)) } }
    }
    crossStore.exhaustivity = .off(showSkippedAssertions: false)
    await crossStore.send(.callEvent(.functionCall(callID: "del_cross", name: "delegate", arguments: .object([:]))))
    await crossStore.skipReceivedActions(strict: false)
    #expect(completed.value.count == 1)
    #expect(completed.value[0].1.contains("belongs to another server"))
    var crossTail = crossStore.state.tail
    #expect(crossTail.capture().userText == "Check status.", "Failed cross-server delegation releases its tail capture")

    // 2. Stale cached Automatic session returning 404 clears cache, creates fresh "Voice" session, and succeeds.
    completed.setValue([])
    let serverKey = VoiceDelegatorWorkspace.serverID(server)
    var staleState = VoiceFeature.State(server: server, session: session)
    staleState.phase = .live
    staleState.usesSessionDelegator = true
    staleState.$voiceDelegatorChoice.withLock { $0 = .automaticSession }
    staleState.$voiceDelegatorSessionIDs.withLock { $0 = [serverKey: "ses_deleted_voice"] }
    _ = staleState.tail.record(.user, "Start fresh.", id: "u2")

    let staleStore = TestStore(initialState: staleState) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 5_100)
      $0.promptOutbox = PromptOutbox()
      $0.serverID = Self.mockServerID(
        session: { "ses_fresh_voice" },
        message: { "msg_fresh" }
      )
      $0.openCodeClient.moveToBackground = { _, _ in }
      $0.openCodeClient.sendDeliveredPrompt = { _, sessionID, _, _ throws(OpenCodeClientError) in
        if sessionID == "ses_deleted_voice" {
          throw OpenCodeClientError(message: "Not found", statusCode: 404)
        }
        return PromptMessageID.current ?? "msg_fresh"
      }
      $0.openCodeClient.searchSessions = { _, _, _ in [] }
      $0.openCodeClient.listDirectory = { _, _ in
        OpenCodeDirectoryListing(directory: "/Users/alex/workspace", folders: [])
      }
      $0.openCodeClient.createSession = { _, dir, id in
        OpenCodeSession(id: id ?? "ses_fresh_voice", title: "Untitled", projectID: "p", directory: dir, updatedAt: .distantPast)
      }
      $0.openCodeClient.renameSession = { _, _, _ in }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.voiceWork.awaitReply = { _, sessionID, _ in
        #expect(sessionID == "ses_fresh_voice")
        return "Recovered onto a new Voice session."
      }
      $0.voiceCall.completeFunction = { id, out in completed.withValue { $0.append((id, out)) } }
    }
    staleStore.exhaustivity = .off(showSkippedAssertions: false)
    await staleStore.send(.callEvent(.functionCall(callID: "del_recover", name: "delegate", arguments: .object([:]))))
    await staleStore.skipReceivedActions(strict: false)
    #expect(staleStore.state.voiceDelegatorSessionIDs[serverKey] == "ses_fresh_voice")
    #expect(completed.value.first?.1 == "[COMPLETE] Recovered onto a new Voice session.")

    // 3. Active delegator session deleted mid-turn via SSE cancels the wait and reports deletion.
    completed.setValue([])
    let waitStream = AsyncStream<String>.makeStream()
    var midDeleteState = VoiceFeature.State(server: server, session: session)
    midDeleteState.phase = .live
    midDeleteState.usesSessionDelegator = true
    midDeleteState.$voiceDelegatorChoice.withLock { $0 = .automaticSession }
    midDeleteState.$voiceDelegatorSessionIDs.withLock { $0 = [serverKey: "ses_live_voice"] }
    _ = midDeleteState.tail.record(.user, "Long job.", id: "u3")

    let deleteStore = TestStore(initialState: midDeleteState) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 5_200)
      $0.promptOutbox = PromptOutbox()
      $0.serverID = Self.mockServerID(session: { "ses_unused" }, message: { "msg_live" })
      $0.openCodeClient.moveToBackground = { _, _ in }
      $0.openCodeClient.sendDeliveredPrompt = { _, _, _, _ in PromptMessageID.current ?? "msg_live" }
      $0.voiceWork.awaitReply = { _, _, _ in
        for await reply in waitStream.stream { return reply }
        return nil
      }
      $0.voiceCall.completeFunction = { id, out in completed.withValue { $0.append((id, out)) } }
    }
    deleteStore.exhaustivity = .off(showSkippedAssertions: false)
    await deleteStore.send(.callEvent(.functionCall(callID: "del_mid", name: "delegate", arguments: .object([:]))))
    await deleteStore.receive(\.sessionDelegatorAdmitted)

    await deleteStore.send(.sessionDelegatorSessionDeleted("ses_live_voice"))
    await deleteStore.skipReceivedActions(strict: false)
    #expect(deleteStore.state.voiceDelegatorSessionIDs[serverKey] == nil)
    #expect(deleteStore.state.sessionDelegator.turns.isEmpty)
    #expect(completed.value.count == 1)
    #expect(completed.value[0].1.contains("The delegator session was deleted."))

    waitStream.continuation.finish()
  }
}

// MARK: - Point 3: GPT-Live Wire Framing & 900 ms Action-Claim Backstop

extension LiveCallCoordinatorTests {
  @Test(.timeLimit(.minutes(1)))
  func sessionDelegatorAnswersBoundDelegationWithCommentaryAndUnboundSpeechAndClaimBackstopWithInstructions() async throws {
    let time = VoiceTestClock()
    let harness = Harness(
      timing: VoiceCallTiming(
        rotateAfter: 3_000,
        forceRotateAfter: 3_500,
        retryDelays: [0.01],
        liveDelegationSettle: .zero,
        liveTranscriptSettle: .seconds(5),
        liveAcknowledgementWait: .zero,
        liveUnbackedClaimWait: VoiceCallTiming.sessionDelegatorUnbackedClaimWait,
        liveAppendQuiet: .zero
      ),
      clock: time.clock
    )
    let events = try await harness.start(unboundSpeechUsesInstructions: true)
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!
    socket.server.yield(.sessionStarted(id: "live_sdel", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    // 1. Open delegation.created -> answered via session.commentary.append carrying delegation_id.
    socket.server.yield(.inputTranscriptDelta(delta: "What broke?", startMilliseconds: 0, endMilliseconds: 400))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "What broke?", final: true))
    socket.server.yield(.delegationCreated(id: "del_bound", target: "client", offsetMilliseconds: 400))
    #expect(try await iterator.next() == .functionCall(callID: "del_bound", name: "delegate", arguments: .object([:])))
    await harness.coordinator.completeFunction(callID: "del_bound", output: "[COMPLETE] The parser test broke.")
    #expect(socket.commands.value.contains {
      if case let .appendCommentary(_, delegationID, content) = $0 {
        return delegationID == "del_bound" && content.contains("The parser test broke.")
      }
      return false
    })

    // 2. Unbound interim speech (ios_voice_say / async [Session update]) -> session.instructions.append with delegation_id: nil.
    await harness.coordinator.announce("Say this brief status update aloud: Checking the parser.")
    #expect(socket.commands.value.contains {
      if case let .appendInstructions(_, delegationID, content) = $0 {
        return delegationID == nil && content.contains("Checking the parser.")
      }
      return false
    })
    #expect(!socket.commands.value.contains {
      if case let .appendCommentary(_, delegationID, _) = $0 {
        return delegationID == nil
      }
      return false
    }, "gpt-live-1 rejects commentary without an active delegation_id; unbound speech must use instructions")

    // 3. Unbacked action claim ("Let me check the logs for you.") fires at 900 ms and answers via session.instructions.append.
    await time.advance(by: .seconds(2))
    socket.server.yield(.inputTranscriptDelta(delta: "Check the server logs", startMilliseconds: 1_000, endMilliseconds: 1_500))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-2", text: "Check the server logs", final: true))
    socket.server.yield(.outputTranscriptDelta(delta: "Let me check the logs for you.", startMilliseconds: 1_600, endMilliseconds: 2_000))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "Let me check the logs for you."))
    harness.audioEvents.yield(.interrupted)
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-1", text: "Let me check the logs for you."))
    #expect(try await iterator.next() == .audioInterrupted)
    harness.audioEvents.yield(.resumed)
    #expect(try await iterator.next() == .audioResumed)

    await time.advance(by: .milliseconds(899))
    await time.advance(by: .milliseconds(1))
    #expect(try await iterator.next() == .functionCall(
      callID: "client_claim_1",
      name: "delegate",
      arguments: .object(["text": .string("Let me check the logs for you.")])
    ))

    await harness.coordinator.completeFunction(callID: "client_claim_1", output: "[COMPLETE] The server logs are clean.")
    #expect(socket.commands.value.contains {
      if case let .appendInstructions(_, delegationID, content) = $0 {
        return delegationID == nil && content.contains("The server logs are clean.")
      }
      return false
    })
    #expect(!socket.commands.value.contains {
      if case let .appendCommentary(_, delegationID, _) = $0 {
        return delegationID == nil
      }
      return false
    })
    await harness.coordinator.end()
  }
}
