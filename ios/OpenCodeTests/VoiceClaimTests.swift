import ComposableArchitecture
import Foundation
import Sharing
import Testing
@testable import OpenCode

/// The voice agent saying it's acting without a delegation, on a test clock:
/// a loaded machine stretching the wait for GPT-Live's own delegation can't
/// make the call delegate a request twice.
@Suite(.serialized)
struct VoiceClaimTests {
  private func claimCall() async throws -> VoiceClockedCall {
    var timing = VoiceCallTiming(
      rotateAfter: 3_000,
      forceRotateAfter: 3_500,
      retryDelays: [0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .milliseconds(40),
      liveAcknowledgementWait: .zero
    )
    timing.liveUnbackedClaimWait = .milliseconds(150)
    timing.liveAnswerPressedAfter = .milliseconds(50)
    return try await VoiceClockedCall.start(timing)
  }

  /// Kit's call: GPT-Live said "Opening." to "Open code iOS" without
  /// delegating, and nothing happened. The call delegates the request itself,
  /// and its answer goes out without a delegation ID GPT-Live never made.
  @Test(.timeLimit(.minutes(1)))
  func aClaimWithoutADelegationIsDelegatedByTheCall() async throws {
    let call = try await claimCall()
    let socket = call.socket
    var iterator = call.events.makeAsyncIterator()
    socket.server.yield(.inputTranscriptDelta(delta: "Open code iOS", startMilliseconds: 1_000, endMilliseconds: 1_500))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Open code iOS", final: true))
    await call.advance(80)
    socket.server.yield(.outputTranscriptDelta(delta: "Opening.", startMilliseconds: 2_000, endMilliseconds: 2_400))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "Opening."))
    await call.advance(40)
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-1", text: "Opening."))
    #expect(try await iterator.next() == .assistantPlaybackFinished)
    await call.advance(149)
    #expect(!call.harness.callLogMarkers.value.contains { $0.contains("without delegating") }, "Its own delegation may still follow")
    await call.advance(1)
    #expect(try await iterator.next() == .functionCall(callID: "client_claim_1", name: "delegate", arguments: .object(["text": .string("Opening.")])))
    #expect(call.harness.callLogMarkers.value.contains { $0.contains("said “Opening.” without delegating") })

    await call.coordinator.completeFunction(callID: "client_claim_1", output: "[COMPLETE] Opened OPENCODE IOS.")
    await call.waitFor {
      socket.commands.value.contains { if case .appendCommentary = $0 { true } else { false } }
    }
    #expect(socket.commands.value.contains { command in
      if case let .appendCommentary(_, delegationID, content) = command {
        return delegationID == nil && content == "Result of the request you acknowledged with “Opening.”: Opened OPENCODE IOS."
      }
      return false
    })
    await call.coordinator.end()
  }

  /// A claim GPT-Live backed with its own delegation, or one with nothing
  /// asked since the last delegation, is left alone.
  @Test(.timeLimit(.minutes(1)))
  func aBackedClaimIsNotDelegatedAgain() async throws {
    let call = try await claimCall()
    let socket = call.socket
    var iterator = call.events.makeAsyncIterator()
    socket.server.yield(.inputTranscriptDelta(delta: "Open code iOS", startMilliseconds: 1_000, endMilliseconds: 1_500))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Open code iOS", final: true))
    await call.advance(80)
    socket.server.yield(.delegationCreated(id: "del_open", target: "client", offsetMilliseconds: 1_500))
    #expect(try await iterator.next() == .functionCall(callID: "del_open", name: "delegate", arguments: .object([:])))
    socket.server.yield(.outputTranscriptDelta(delta: "Opening.", startMilliseconds: 2_000, endMilliseconds: 2_400))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "Opening."))
    await call.advance(40)
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-1", text: "Opening."))
    #expect(try await iterator.next() == .assistantPlaybackFinished)
    // Said again later with nothing new asked: still nothing to delegate.
    socket.server.yield(.outputTranscriptDelta(delta: "Checking.", startMilliseconds: 5_000, endMilliseconds: 5_400))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-2", delta: "Checking."))
    await call.advance(40)
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-2", text: "Checking."))
    #expect(try await iterator.next() == .assistantPlaybackFinished)
    await call.advance(300)
    #expect(!call.harness.callLogMarkers.value.contains { $0.contains("without delegating") })
    await call.coordinator.end()
    while let event = try await iterator.next() {
      if case .functionCall = event { Issue.record("Delegated again: \(event)") }
    }
  }

  /// Kit's call (Oct 15): "Checking." acknowledged a delegation GPT-Live had
  /// made, the user kept talking over it, and the call delegated "Checking."
  /// again, so GAME ENGINE got the request twice. Either order of the
  /// acknowledgement and the delegation event.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func anAcknowledgementTheUserTalksOverIsNotDelegatedAgain(acknowledgedFirst: Bool) async throws {
    let call = try await claimCall()
    let received = LockIsolated<[VoiceCallEvent]>([])
    let consumer = Task { for try await event in call.events { received.withValue { $0.append(event) } } }
    await call.userSays("Make Dark Shroud the default", from: 1_000, to: 1_800)
    await call.advance(80)
    if !acknowledgedFirst { await call.delegates("del_shroud", at: 1_800) }
    await call.agentSpeaks("Checking.", from: 2_000, to: 2_400)
    if acknowledgedFirst {
      await call.advance(20)
      await call.delegates("del_shroud", at: 1_800)
    }
    await call.advance(100)
    await call.userSays("Maybe a little wobble too", from: 2_200, to: 3_000)
    await call.advance(80)
    await call.playbackDrains()
    await call.advance(40)
    await call.waitFor { received.value.contains(.assistantDone(itemID: "live-a-1", text: "Checking.")) }
    await call.advance(300)
    #expect(!call.harness.callLogMarkers.value.contains { $0.contains("without delegating") })
    let delegations = received.value.filter { if case .functionCall = $0 { true } else { false } }
    #expect(delegations == [.functionCall(callID: "del_shroud", name: "delegate", arguments: .object([:]))])
    await call.coordinator.end()
    consumer.cancel()
  }

  /// Words the user said before the claim, transcribed after it started,
  /// are still what it claims to act on.
  @Test(.timeLimit(.minutes(1)))
  func aClaimOnWordsTranscribedLateIsStillDelegated() async throws {
    let call = try await claimCall()
    let received = LockIsolated<[VoiceCallEvent]>([])
    let consumer = Task { for try await event in call.events { received.withValue { $0.append(event) } } }
    call.socket.server.yield(.outputTranscriptDelta(delta: "Opening.", startMilliseconds: 2_000, endMilliseconds: 2_400))
    await call.userSays("Open code iOS", from: 1_000, to: 1_500)
    await call.advance(40)
    await call.waitFor { received.value.contains(.assistantDone(itemID: "live-a-1", text: "Opening.")) }
    await call.advance(150)
    await call.waitFor { received.value.contains { if case .functionCall = $0 { true } else { false } } }
    #expect(received.value.contains(.functionCall(callID: "client_claim_1", name: "delegate", arguments: .object(["text": .string("Opening.")]))))
    await call.coordinator.end()
    consumer.cancel()
  }

  @Test(.timeLimit(.minutes(1)))
  func unboundAnswerUnderSessionDelegatorCarriesExplicitSpeakDirective() async throws {
    let time = VoiceTestClock()
    let harness = LiveCallCoordinatorTests.Harness(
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
    socket.server.yield(.sessionStarted(id: "live_speak", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    socket.server.yield(.inputTranscriptDelta(delta: "Check the tests", startMilliseconds: 0, endMilliseconds: 400))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Check the tests", final: true))
    socket.server.yield(.outputTranscriptDelta(delta: "Let me check the tests.", startMilliseconds: 500, endMilliseconds: 900))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "Let me check the tests."))
    harness.audioEvents.yield(.interrupted)
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-1", text: "Let me check the tests."))
    #expect(try await iterator.next() == .audioInterrupted)
    harness.audioEvents.yield(.resumed)
    #expect(try await iterator.next() == .audioResumed)

    await time.advance(by: .milliseconds(900))
    #expect(try await iterator.next() == .functionCall(
      callID: "client_claim_1",
      name: "delegate",
      arguments: .object(["text": .string("Let me check the tests.")])
    ))

    await harness.coordinator.completeFunction(callID: "client_claim_1", output: "[COMPLETE] All 42 tests passed.")
    await harness.coordinator.updateInstructions(full: "Base instructions", delta: "[Context] Viewing HOME")

    let instructions = socket.commands.value.compactMap { command -> String? in
      if case let .appendInstructions(_, delegationID, content) = command, delegationID == nil {
        return content
      }
      return nil
    }
    #expect(instructions.count == 2)
    #expect(instructions[0] == "\(LiveCallCoordinator.spokenDirectiveLead)All 42 tests passed.")
    #expect(!instructions[0].contains(LiveCallCoordinator.claimLeadPrefix))
    #expect(instructions[1] == "[Context] Viewing HOME")
    #expect(!instructions[1].hasPrefix(LiveCallCoordinator.spokenDirectiveLead))

    await harness.coordinator.end()
  }

  @MainActor
  @Test(.timeLimit(.minutes(1)))
  func builtInDelegatorExecutesClientClaimWhenCaptureIsEmpty() async throws {
    let restore = VoiceSessionDelegatorTests().preserveSettings()
    defer { restore() }
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "ses_ios", title: "OPENCODE IOS", projectID: "p", directory: "/tmp/ios", updatedAt: .distantPast)
    var voice = VoiceFeature.State(server: server, session: session)
    voice.apiKey = "sk-test"
    voice.phase = .live
    voice.usesDelegator = true
    voice.$voiceDelegatorChoice.withLock { $0 = .builtIn }
    _ = voice.replyWatch.step(.callPhaseChanged(.live))

    let receivedInput = LockIsolated<[VoiceDelegator.InputItem]>([])
    let completed = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ throws(OpenCodeClientError) in
        receivedInput.withValue { $0 = input }
        return .init(id: "resp_claim", calls: [], text: "The server logs are clean.")
      }
      $0.voiceCall.completeFunction = { _, output in completed.withValue { $0.append(output) } }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
    }

    await store.send(.callEvent(.functionCall(
      callID: "client_claim_1",
      name: "delegate",
      arguments: .object(["text": .string("Let me check the logs.")])
    ))) {
      $0.replyWatch.noteUserActed()
      $0.delegatorWork.append("client_claim_1")
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "client_claim_1"))
    }
    await store.receive(\.delegatorFinished) {
      $0.delegatorWork.removeAll { $0 == "client_claim_1" }
      $0.delegatorResponseID = "resp_claim"
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "client_claim_1", spoken: "The server logs are clean."))
    }
    await store.finish()

    let userTexts = receivedInput.value.compactMap { item -> String? in
      if case let .user(text) = item { return text }
      return nil
    }
    #expect(userTexts.contains { $0.contains("Voice promised: \"Let me check the logs.\"") })
    #expect(completed.value == [VoiceHandoff.completion("The server logs are clean.")])
  }

  @Test
  func outcomeClaimDetectorMatchesFirstPersonActionsAndDoneClauses() {
    #expect(VoiceActionClaim.isOutcomeClaim("I took your workout clothes out and put in your running shoes."))
    #expect(VoiceActionClaim.isOutcomeClaim("Yeah, I added the pad see ew to your cart."))
    #expect(VoiceActionClaim.isOutcomeClaim("I've sent that over, and it's done."))
    #expect(VoiceActionClaim.isOutcomeClaim("That went through."))
    #expect(VoiceActionClaim.isOutcomeClaim("We just booked the flight and ordered dinner."))
    #expect(VoiceActionClaim.isOutcomeClaim("I removed the draft, moved the note, deleted the duplicate, texted Alex, and emailed Sam."))

    #expect(!VoiceActionClaim.isOutcomeClaim("Only to Swift."))
    #expect(!VoiceActionClaim.isOutcomeClaim("Just to Settings."))
    #expect(!VoiceActionClaim.isOutcomeClaim("Just to Olive."))
    #expect(!VoiceActionClaim.isOutcomeClaim("I haven't added it yet."))
    #expect(!VoiceActionClaim.isOutcomeClaim("Nothing was sent."))
    #expect(!VoiceActionClaim.isOutcomeClaim("I checked the README and looked at the logs."))
    #expect(!VoiceActionClaim.isOutcomeClaim("I'm adding it to your cart now."))
    #expect(!VoiceActionClaim.isOutcomeClaim("If you confirm, I'll send it."))

    #expect(!VoiceActionClaim.correctsVoice("VERIFIED"))
    #expect(!VoiceActionClaim.correctsVoice("[COMPLETE] VERIFIED"))
    #expect(!VoiceActionClaim.correctsVoice("   "))
    #expect(VoiceActionClaim.correctsVoice("[COMPLETE] Confirmed, it also went to Sam."))
  }

  @Test(.timeLimit(.minutes(1)))
  func packingOutcomeClaimVerifiesOnceAndSuppressesOnlyExactVerified() async throws {
    let time = VoiceTestClock()
    let harness = LiveCallCoordinatorTests.Harness(
      timing: VoiceCallTiming(
        rotateAfter: 3_000,
        forceRotateAfter: 3_500,
        retryDelays: [0.01],
        liveDelegationSettle: .zero,
        liveTranscriptSettle: .milliseconds(40),
        liveAcknowledgementWait: .zero,
        liveUnbackedClaimWait: .milliseconds(150),
        liveAppendQuiet: .zero
      ),
      clock: time.clock
    )
    let events = try await harness.start(unboundSpeechUsesInstructions: true)
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!
    socket.server.yield(.sessionStarted(id: "live_verify", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    // Packing call: false swap claim triggers a single deduped outcome check and speaks the correction without verifyLead framing.
    socket.server.yield(.inputTranscriptDelta(delta: "Swap workout clothes for running shoes", startMilliseconds: 100, endMilliseconds: 500))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Swap workout clothes for running shoes", final: true))
    let packingClaim = "I took your workout clothes out and put in your running shoes."
    socket.server.yield(.outputTranscriptDelta(delta: packingClaim, startMilliseconds: 600, endMilliseconds: 1_100))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: packingClaim))
    await time.advance(by: .milliseconds(40))
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-1", text: packingClaim))
    #expect(try await iterator.next() == .assistantPlaybackFinished)
    await time.advance(by: .milliseconds(150))
    let expectedPackingPrompt = VoiceActionClaim.verifyPrompt(
      question: "Swap workout clothes for running shoes",
      claim: packingClaim
    )
    #expect(try await iterator.next() == .functionCall(
      callID: "client_verify_1",
      name: "delegate",
      arguments: .object(["text": .string(expectedPackingPrompt)])
    ))
    await harness.coordinator.completeFunction(
      callID: "client_verify_1",
      output: "[COMPLETE] The packing list still has workout clothes; nothing was changed yet."
    )

    // Second turn: completed-action claim whose verification returns exact VERIFIED stays silent.
    socket.server.yield(.inputTranscriptDelta(delta: "Did that go out?", startMilliseconds: 4_000, endMilliseconds: 4_400))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-2", text: "Did that go out?", final: true))
    socket.server.yield(.outputTranscriptDelta(delta: "That went through.", startMilliseconds: 4_500, endMilliseconds: 4_800))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-2", delta: "That went through."))
    await time.advance(by: .milliseconds(40))
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-2", text: "That went through."))
    #expect(try await iterator.next() == .assistantPlaybackFinished)
    await time.advance(by: .milliseconds(150))
    let expectedSecondPrompt = VoiceActionClaim.verifyPrompt(question: "Did that go out?", claim: "That went through.")
    #expect(try await iterator.next() == .functionCall(
      callID: "client_verify_2",
      name: "delegate",
      arguments: .object(["text": .string(expectedSecondPrompt)])
    ))
    await harness.coordinator.completeFunction(callID: "client_verify_2", output: "[COMPLETE] VERIFIED")

    let instructions = socket.commands.value.compactMap { command -> String? in
      if case let .appendInstructions(_, delegationID, content) = command, delegationID == nil { return content }
      return nil
    }
    #expect(instructions == [
      "\(LiveCallCoordinator.spokenDirectiveLead)The packing list still has workout clothes; nothing was changed yet.",
    ])
    #expect(!instructions[0].contains(LiveCallCoordinator.verifyLead))

    await harness.coordinator.end()
  }

  /// Olive call regression (PR 8d): "Just to Olive" came from a past-call tail line
  /// ("And that text to Olive went through, delivered" / "Voice: No. Just to Olive."),
  /// which continuity stripping and mid-call retarget drop at the source so it is never replayed.
  @MainActor
  @Test
  func oliveCallPastVoiceLinesAreNotReplayedAcrossCallsOrRetarget() throws {
    let restore = VoiceSessionDelegatorTests().preserveSettings()
    defer { restore() }

    let server = OpenCodeServer(url: "https://example.test", username: "", password: "")
    let ios = OpenCodeSession(id: "ses_olive_a", title: "OPENCODE IOS", projectID: "p", directory: "/tmp/ios", updatedAt: .distantPast)
    let hex = OpenCodeSession(id: "ses_olive_b", title: "HEX", projectID: "p", directory: "/tmp/hex", updatedAt: .distantPast)
    let key = "\(server.id):\(hex.id)"
    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord]
    defer { $transcripts.withLock { _ = $0.removeValue(forKey: key) } }

    let pastOliveTail = [
      "user: Did you check notifications?",
      "assistant: And that text to Olive went through, delivered.",
      "Voice: No. Just to Olive.",
    ]
    var record = VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: 100), tail: [], log: [])
    record.append(tail: pastOliveTail, log: pastOliveTail, endedAt: Date(timeIntervalSince1970: 200))
    #expect(record.tail == ["user: Did you check notifications?"])

    // Even if an older persisted record still held the raw past-call Voice lines, neither a new call nor a mid-call retarget replays them.
    $transcripts.withLock {
      $0[key] = VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: 200), tail: pastOliveTail, log: [])
    }
    let freshCall = VoiceFeature.State(server: server, session: hex)
    #expect(freshCall.previousCallTail == ["user: Did you check notifications?"])
    let built = VoiceInstructions.build(freshCall.instructionsContext, engine: .gptLive)
    #expect(!built.contains("Olive"))
    #expect(!built.contains("went through"))

    var activeCall = VoiceFeature.State(server: server, session: ios)
    activeCall.phase = .live
    activeCall.connectedAt = Date(timeIntervalSince1970: 300)
    activeCall.retarget(to: hex, reason: "you opened it", endedAt: Date(timeIntervalSince1970: 310))
    #expect(activeCall.previousCallTail.isEmpty)
    #expect(!VoiceInstructions.buildRetarget(activeCall.instructionsContext, engine: .gptLive).contains("Olive"))
  }

  /// Ordinary capitalised prepositional answers ("Only to Swift.", "Just to Settings.") must not trigger a verify.
  @Test(.timeLimit(.minutes(1)))
  func ordinaryCapitalisedPrepositionalAnswersDoNotTriggerVerify() async throws {
    let call = try await claimCall()
    let socket = call.socket
    var iterator = call.events.makeAsyncIterator()

    socket.server.yield(.inputTranscriptDelta(delta: "Where does this apply?", startMilliseconds: 100, endMilliseconds: 500))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Where does this apply?", final: true))
    socket.server.yield(.outputTranscriptDelta(delta: "Only to Swift.", startMilliseconds: 600, endMilliseconds: 900))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "Only to Swift."))
    await call.advance(40)
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-1", text: "Only to Swift."))
    #expect(try await iterator.next() == .assistantPlaybackFinished)
    await call.advance(300)

    socket.server.yield(.inputTranscriptDelta(delta: "Where did the toggle move?", startMilliseconds: 4_000, endMilliseconds: 4_500))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-2", text: "Where did the toggle move?", final: true))
    socket.server.yield(.outputTranscriptDelta(delta: "Just to Settings.", startMilliseconds: 4_600, endMilliseconds: 4_900))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-2", delta: "Just to Settings."))
    await call.advance(40)
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-2", text: "Just to Settings."))
    #expect(try await iterator.next() == .assistantPlaybackFinished)
    await call.advance(300)

    #expect(!call.harness.callLogMarkers.value.contains { $0.contains("verifying silently") })
    await call.coordinator.end()
    while let event = try await iterator.next() {
      if case .functionCall = event { Issue.record("Unexpected verify delegation: \(event)") }
    }
  }

  /// Sol finding 2: an open delegation (e.g. cart work still running) must not skip the outcome check.
  @Test(.timeLimit(.minutes(1)))
  func openDelegationDoesNotSkipOutcomeCheck() async throws {
    let call = try await claimCall()
    let socket = call.socket
    var iterator = call.events.makeAsyncIterator()

    socket.server.yield(.inputTranscriptDelta(delta: "Add pad see ew to my cart", startMilliseconds: 100, endMilliseconds: 500))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Add pad see ew to my cart", final: true))
    socket.server.yield(.delegationCreated(id: "del_cart", target: "client", offsetMilliseconds: 500))
    #expect(try await iterator.next() == .functionCall(callID: "del_cart", name: "delegate", arguments: .object([:])))
    socket.server.yield(.outputTranscriptDelta(delta: "On it, asking now.", startMilliseconds: 600, endMilliseconds: 900))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "On it, asking now."))
    await call.advance(40)
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-1", text: "On it, asking now."))
    #expect(try await iterator.next() == .assistantPlaybackFinished)

    // `del_cart` is still open when the user asks and Voice falsely claims it finished.
    socket.server.yield(.inputTranscriptDelta(delta: "Did you add the pad see ew?", startMilliseconds: 4_000, endMilliseconds: 4_500))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-2", text: "Did you add the pad see ew?", final: true))
    let cartClaim = "Yep, I added the pad see ew to your cart."
    socket.server.yield(.outputTranscriptDelta(delta: cartClaim, startMilliseconds: 4_600, endMilliseconds: 5_000))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-2", delta: cartClaim))
    await call.advance(40)
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-2", text: cartClaim))
    #expect(try await iterator.next() == .assistantPlaybackFinished)

    await call.advance(150)
    let expectedPrompt = VoiceActionClaim.verifyPrompt(question: "Did you add the pad see ew?", claim: cartClaim)
    #expect(try await iterator.next() == .functionCall(
      callID: "client_verify_1",
      name: "delegate",
      arguments: .object(["text": .string(expectedPrompt)])
    ))
    await call.coordinator.end()
  }

  /// Sol finding 4: newer user words during the delay cancel the verify, and `client_verify_N` never advances watermarks.
  @Test(.timeLimit(.minutes(1)))
  func outcomeVerifyCancelsOnNewerUserWordsAndPreservesWatermarks() async throws {
    let call = try await claimCall()
    let socket = call.socket
    var iterator = call.events.makeAsyncIterator()

    socket.server.yield(.inputTranscriptDelta(delta: "Did you send the note?", startMilliseconds: 100, endMilliseconds: 400))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Did you send the note?", final: true))
    socket.server.yield(.outputTranscriptDelta(delta: "I sent the note.", startMilliseconds: 500, endMilliseconds: 800))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "I sent the note."))
    await call.advance(40)
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-1", text: "I sent the note."))
    #expect(try await iterator.next() == .assistantPlaybackFinished)

    // Newer user words arrive during the 150ms wait -> cancels `client_verify_`, keeps `live-u-1` undelegated (480ms > 200ms), and subsequent unbacked action claim still delegates.
    await call.advance(80)
    socket.server.yield(.inputTranscriptDelta(delta: " Actually open settings first", startMilliseconds: 880, endMilliseconds: 1_300))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Did you send the note? Actually open settings first", final: true))
    await call.advance(200)
    socket.server.yield(.outputTranscriptDelta(delta: "Opening.", startMilliseconds: 1_400, endMilliseconds: 1_700))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-2", delta: "Opening."))
    await call.advance(40)
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-2", text: "Opening."))
    #expect(try await iterator.next() == .assistantPlaybackFinished)
    await call.advance(150)
    #expect(try await iterator.next() == .functionCall(
      callID: "client_claim_1",
      name: "delegate",
      arguments: .object(["text": .string("Opening.")])
    ))
    await call.coordinator.end()
  }

  /// Sol findings 1 & 4: session-delegator `VERIFIED` is consumed silently with no ReplyWatch `"finished: VERIFIED"` notice and leaves `state.tail` untouched.
  @MainActor
  @Test(.timeLimit(.minutes(1)))
  func sessionDelegatorVerifiedSettlesSilentlyAndPreservesTailWatermark() async {
    let restore = VoiceSessionDelegatorTests().preserveSettings()
    defer { restore() }

    let now = Date(timeIntervalSince1970: 10_000)
    let server = OpenCodeServer(url: "https://example.test", username: "", password: "")
    let serverKey = VoiceDelegatorWorkspace.serverID(server)
    let viewed = OpenCodeSession(id: "ses_view", title: "Session View", projectID: "proj_1", directory: "/Users/alex/app", updatedAt: now)

    var initial = VoiceFeature.State(server: server, session: viewed)
    initial.phase = .live
    initial.usesSessionDelegator = true
    initial.$voiceDelegatorChoice.withLock { $0 = .automaticSession }
    initial.$voiceDelegatorSessionIDs.withLock { $0[serverKey] = "ses_voice" }
    _ = initial.replyWatch.step(.callPhaseChanged(.live))
    _ = initial.tail.record(.user, "Also pack a charger", id: "u_pending")

    let verifyNote = VoiceActionClaim.verifyPrompt(question: "Did that go out?", claim: "That went through.")
    let expectedContext = #"[iPhone context] Call on session "Session View" (ses_view) · "# + VoiceScreenVisibility.notLooking.unseenNote!
    let expectedPrompt = VoiceSessionDelegator.formatPrompt(
      deltaLines: [],
      promisedClaim: verifyNote,
      contextLine: expectedContext,
      includeActiveCallHeader: true
    )
    let expectedAdmission = VoiceSessionDelegator.Admission(
      sessionID: "ses_voice",
      title: "Voice",
      promptID: "msg_verify",
      promptText: expectedPrompt,
      explained: true,
      contextLine: expectedContext,
      cachedAutomaticSessionID: "ses_voice"
    )

    let completed = LockIsolated<[(String, String)]>([])
    let announced = LockIsolated<[String]>([])
    let sentPrompts = LockIsolated<[String]>([])

    let store = TestStore(initialState: initial) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = now
      $0.promptOutbox = PromptOutbox()
      $0.serverID = VoiceSessionDelegatorTests.mockServerID(session: { "ses_unused" }, message: { "msg_verify" })
      $0.openCodeClient.renameSession = { _, _, _ in }
      $0.openCodeClient.moveToBackground = { _, _ in }
      $0.openCodeClient.sendDeliveredPrompt = { _, _, text, _ in
        sentPrompts.withValue { $0.append(text) }
        return PromptMessageID.current ?? "msg_verify"
      }
      $0.voiceWork.awaitReply = { _, sessionID, _ in
        #expect(sessionID == "ses_voice")
        return "VERIFIED"
      }
      $0.voiceCall.completeFunction = { id, out in completed.withValue { $0.append((id, out)) } }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
    }

    await store.send(.callEvent(.functionCall(
      callID: "client_verify_1",
      name: "delegate",
      arguments: .object(["text": .string(verifyNote)])
    ))) {
      // `userTurns` stays 0 (`noteUserActed()` skipped) and `tail` stays uncaptured.
      $0.sessionDelegator.activeSessionID = "ses_voice"
      $0.sessionDelegator.turns = [
        .init(
          callID: "client_verify_1",
          capture: .empty,
          promisedClaim: verifyNote,
          sessionID: "ses_voice",
          admitting: true,
          saidTurn: 0
        )
      ]
      $0.delegatorWork = ["client_verify_1"]
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "client_verify_1"))
    }
    await store.receive(.delegate(.promptAdmitted(sessionID: "ses_voice")))
    await store.receive(.sessionDelegatorAdmitted(callID: "client_verify_1", expectedAdmission)) {
      $0.sessionDelegator.lastContextBySession["ses_voice"] = expectedContext
      $0.handoffs["ses_voice"] = .init(lastDelegationAt: now, compactionID: nil)
      $0.sessionDelegator.turns[0].admitting = false
      $0.sessionDelegator.turns[0].title = "Voice"
      $0.sessionDelegator.turns[0].promptID = "msg_verify"
      _ = $0.replyWatch.step(.delegatorWaiting(sessionID: "ses_voice", requestID: "client_verify_1", isWaiting: true))
      var prompt = ReplyWatch.Prompt(promptID: "msg_verify", sessionID: "ses_voice", title: "Voice")
      prompt.saidTurn = 0
      _ = $0.replyWatch.step(.sent([prompt]))
    }
    await store.receive(.replyWatch(.waitSucceeded(promptID: "msg_verify", reply: "VERIFIED"))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: "msg_verify", reply: "VERIFIED"))
      $0.sessionDelegator.turns.removeAll()
      $0.delegatorWork.removeAll()
      $0.sessionDelegator.activeSessionID = nil
      $0.replyWatch.removeCompleted(promptIDs: ["msg_verify"])
      _ = $0.replyWatch.step(.delegatorAnswered(sessionID: "ses_voice", reply: nil, promptIDs: ["msg_verify"], requestID: "client_verify_1"))
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "client_verify_1", spoken: "VERIFIED"))
    }
    await store.finish()

    #expect(sentPrompts.value == [expectedPrompt])
    #expect(completed.value.count == 1)
    #expect(completed.value.first?.0 == "client_verify_1")
    #expect(completed.value.first?.1 == "")
    #expect(announced.value.isEmpty, "Session-delegator VERIFIED must never emit a ReplyWatch notice")
    #expect(store.state.replyWatch.completed.isEmpty)
    #expect(store.state.replyWatch.deferredNotices.isEmpty)
    var afterTail = store.state.tail
    #expect(afterTail.capture().userText == "Also pack a charger", "client_verify_N must not consume pending user words")
  }
}
