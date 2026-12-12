import AVFoundation
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

@MainActor
extension VoiceFeatureTests {
  func makeStore(
    apiKey: String? = "sk-test",
    configure: (inout DependencyValues) -> Void = { _ in }
  ) -> TestStoreOf<VoiceFeature> {
    // Each test starts from no saved conversation, even when repeated.
    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord]
    $transcripts.withLock { $0["\(server.id):\(session.id)"] = nil }
    let store = TestStore(
      initialState: VoiceFeature.State(server: server, session: session)
    ) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.completeFunction = { _, _ in }
      configure(&$0)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.state.$apiKey.withLock { $0 = apiKey }
    // These cover calls on this iPhone's key; Automatic would try the server first.
    store.state.$voiceServer.withLock { $0 = .phone }
    return store
  }

  func startLiveCall(
    configure: (inout DependencyValues) -> Void = { _ in }
  ) async -> (
    store: TestStoreOf<VoiceFeature>,
    continuation: AsyncThrowingStream<VoiceCallEvent, any Error>.Continuation
  ) {
    let (events, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    let store = makeStore {
      $0.voiceCall.start = { _, _ in events }
      configure(&$0)
    }
    await store.send(.start)
    continuation.yield(.connected)
    await store.receive(\.callEvent) { $0.phase = .live }
    return (store, continuation)
  }

  func delegateEvent(id: String = "call_1", _ text: String? = nil) -> VoiceCallEvent {
    .functionCall(
      callID: id,
      name: "delegate",
      arguments: .object(text.map { ["text": .string($0)] } ?? [:])
    )
  }

  @Test func delegationSteersAndSpeaksTheReply() async {
    let (events, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    let submitted = LockIsolated<[String]>([])
    let completed = LockIsolated<[(String, String)]>([])
    let store = makeStore {
      $0.voiceCall.start = { _, config in
        #expect(config.instructions.contains("\"Voice lab\""))
        #expect(config.instructions.contains("user: earlier context"))
        return events
      }
      $0.voiceCall.completeFunction = { callID, output in completed.withValue { $0.append((callID, output)) } }
      $0.voiceWork.recentMessages = { _, _, _ in ["user: earlier context"] }
      $0.voiceWork.submit = { _, text in
        submitted.withValue { $0.append(text) }
        return VoiceWorkAdmission(promptID: "msg_voice_1")
      }
      $0.voiceWork.awaitReply = { _, _, _ in "Fixed the failing test by tightening the fixture.\n\n```swift\nlet x = 1\n```" }
    }

    await store.send(.start)
    continuation.yield(.connected)
    await store.receive(\.callEvent) { $0.phase = .live }

    continuation.yield(.userTranscript(itemID: "item_1", text: "fix the failing test", final: true))
    await store.receive(\.callEvent)
    continuation.yield(.assistantDone(itemID: "item_2", text: "On it."))
    await store.receive(\.callEvent)
    continuation.yield(delegateEvent(id: "call_1", "Fix the failing test."))
    await store.receive(\.callEvent)
    #expect(store.state.pendingWork.count == 1)

    await store.receive(\.workAdmitted)
    await store.receive(\.workReplied) { $0.pendingWork = [] }

    // The user's own words are the request; Realtime's `delegate` text is the voice agent's framing.
    let text = submitted.value[0]
    let first = handoffBody(text)
    #expect(first?["instruction"] == .string("fix the failing test"))
    #expect(first?["voice"] == .string("Fix the failing test."))
    #expect(first?["transcript_delta"] == .array([.string("user: fix the failing test"), .string("assistant: On it.")]))
    #expect(completed.value.map(\.0) == ["call_1"])
    #expect(completed.value[0].1.hasPrefix("[COMPLETE] Fixed the failing test"))

    // Accepted lines are not re-sent by a later delegation.
    continuation.yield(delegateEvent(id: "call_2", "Run the suite."))
    await store.receive(\.callEvent)
    await store.receive(\.workAdmitted)
    await store.receive(\.workReplied)
    #expect(handoffBody(submitted.value[1])?["transcript_delta"] == .array([]))
    // Nothing new was said: the framing is the request, and isn't repeated as a label.
    #expect(handoffBody(submitted.value[1])?["instruction"] == .string("Run the suite."))
    #expect(handoffBody(submitted.value[1])?["voice"] == nil)

    continuation.finish()
    await store.receive(\.callEnded) { $0.phase = .ended }
    await store.receive(\.delegate.ended)
    #expect(store.state.transcripts["\(server.id):ses_voice"]?.tail == ["user: fix the failing test"])
    await store.finish()
  }

  @Test func failedAdmissionReleasesTranscriptAndReportsFailure() async {
    let completed = LockIsolated<[String]>([])
    let (store, continuation) = await startLiveCall {
      $0.voiceCall.completeFunction = { _, output in completed.withValue { $0.append(output) } }
      $0.voiceWork.submit = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "HTTP 503") }
    }
    continuation.yield(.userTranscript(itemID: "item_1", text: "ship it", final: true))
    await store.receive(\.callEvent)
    continuation.yield(delegateEvent("Ship it."))
    await store.receive(\.callEvent)
    await store.receive(\.workFailed) { $0.pendingWork = [] }
    #expect(completed.value == [VoiceHandoff.failure("HTTP 503")])
    // The line is available again for the retry.
    var tail = store.state.tail
    #expect(tail.capture().lines == ["user: ship it"])

    await store.send(.endTapped) { $0.phase = .ended }
    await store.receive(\.delegate.ended)
    await store.finish()
  }

  @Test func transientWaitFailureRetriesAndSpeaksTheReply() async {
    let attempts = LockIsolated(0)
    let completed = LockIsolated<[String]>([])
    let store = makeStore {
      $0.continuousClock = ImmediateClock()
      $0.voiceCall.completeFunction = { _, output in completed.withValue { $0.append(output) } }
      $0.voiceWork.submit = { _, _ in VoiceWorkAdmission(promptID: "msg_voice_retry") }
      $0.voiceWork.awaitReply = { _, _, _ throws(OpenCodeClientError) in
        let attempt = attempts.withValue { value in
          value += 1
          return value
        }
        if attempt == 1 {
          throw OpenCodeClientError(message: "The server returned HTTP 502.", statusCode: 502)
        }
        return "All delegated work completed successfully."
      }
    }

    await store.send(.callEvent(.userTranscript(itemID: "item_1", text: "finish the delegated work", final: true)))
    await store.send(.callEvent(delegateEvent(id: "call_retry", "Finish the delegated work.")))
    await store.receive(\.workAdmitted)
    await store.receive(\.workReplied) { $0.pendingWork = [] }

    #expect(attempts.value == 2)
    #expect(completed.value == [VoiceHandoff.completion("All delegated work completed successfully.")])
    await store.finish()
  }

  @Test func longRunningWaitKeepsRewaitingWhileSessionIsRunning() async {
    let attempts = LockIsolated(0)
    let completed = LockIsolated<[String]>([])
    let store = makeStore {
      $0.continuousClock = ImmediateClock()
      $0.voiceCall.completeFunction = { _, output in completed.withValue { $0.append(output) } }
      $0.voiceWork.submit = { _, _ in VoiceWorkAdmission(promptID: "msg_long_run") }
      $0.voiceWork.checkSessionActive = { _, _ in true }
      $0.voiceWork.awaitReply = { _, _, _ throws(OpenCodeClientError) in
        let attempt = attempts.withValue { value in
          value += 1
          return value
        }
        if attempt <= 6 {
          throw OpenCodeClientError(message: "Couldn’t reach the OpenCode server")
        }
        return "Finished the 50-minute migration."
      }
    }

    await store.send(.callEvent(.userTranscript(itemID: "item_1", text: "run the full migration", final: true)))
    await store.send(.callEvent(delegateEvent(id: "call_long", "Run the full migration.")))
    await store.receive(\.workAdmitted)
    await store.receive(\.workReplied) { $0.pendingWork = [] }

    #expect(attempts.value == 7)
    #expect(completed.value == [VoiceHandoff.completion("Finished the 50-minute migration.")])
    await store.finish()
  }

  @Test func wedgedActiveWaitTerminatesWithFailureAnd4xxDoesNotRetry() async {
    let clock = TestClock()
    let attempts = LockIsolated(0)
    let completed = LockIsolated<[String]>([])
    let store = makeStore {
      $0.continuousClock = clock
      $0.voiceCall.completeFunction = { _, output in completed.withValue { $0.append(output) } }
      $0.voiceWork.submit = { _, _ in VoiceWorkAdmission(promptID: "msg_wedged") }
      $0.voiceWork.checkSessionActive = { _, _ in true }
      $0.voiceWork.awaitReply = { _, _, promptID throws(OpenCodeClientError) in
        let attempt = attempts.withValue { $0 += 1; return $0 }
        if promptID == "msg_404" {
          throw OpenCodeClientError(message: "The server returned HTTP 404.", statusCode: 404)
        }
        throw OpenCodeClientError(message: "The server returned HTTP 502 (attempt \(attempt)).", statusCode: 502)
      }
    }

    await store.send(.callEvent(delegateEvent(id: "call_wedged", "Run the migration.")))
    await store.receive(\.workAdmitted)
    for step in 1..<30 {
      let backoff = min(16, 1 << min(step - 1, 4))
      while attempts.value <= step {
        await Task.yield()
        await clock.advance(by: .seconds(backoff))
      }
    }
    await store.receive(\.workFailed) { $0.pendingWork = [] }
    #expect(attempts.value == 30)
    #expect(completed.value.last?.contains("HTTP 502 (attempt 30)") == true)

    // 4xx does not retry even when `checkSessionActive` is true.
    attempts.setValue(0)
    store.dependencies.voiceWork.submit = { _, _ in VoiceWorkAdmission(promptID: "msg_404") }
    await store.send(.callEvent(delegateEvent(id: "call_404", "Run on missing session.")))
    await store.receive(\.workAdmitted)
    await store.receive(\.workFailed) { $0.pendingWork = [] }
    #expect(attempts.value == 1)
    #expect(completed.value.last == VoiceHandoff.failure("The server returned HTTP 404."))
    await store.finish()
  }

  @Test func concurrentDelegationsFinishingTogetherSpeakOnlyTheFinalReplyOnce() async {
    let completed = LockIsolated<[(String, String)]>([])
    let abandoned = LockIsolated<[String]>([])
    let nextPrompt = LockIsolated(0)
    let (gateStream, gate) = AsyncStream<Void>.makeStream()
    let store = makeStore {
      $0.continuousClock = ImmediateClock()
      $0.voiceCall.completeFunction = { callID, output in completed.withValue { $0.append((callID, output)) } }
      $0.voiceCall.closeDelegation = { callID, _ in abandoned.withValue { $0.append(callID) } }
      $0.voiceWork.submit = { _, _ in
        let index = nextPrompt.withValue { $0 += 1; return $0 }
        return VoiceWorkAdmission(promptID: "msg_\(index)")
      }
      $0.voiceWork.awaitReply = { _, _, promptID in
        for await _ in gateStream { break }
        // `msg_1` had no assistant text before `msg_2` steered the run; `msg_2` has the final answer.
        return promptID == "msg_1" ? nil : "The migration finished with zero errors."
      }
    }

    await store.send(.callEvent(delegateEvent(id: "call_1", "Start the migration.")))
    await store.receive(\.workAdmitted)
    await store.send(.callEvent(delegateEvent(id: "call_2", "Also verify the schema.")))
    await store.receive(\.workAdmitted)

    gate.yield()
    gate.finish()
    await store.receive(\.workReplied)
    await store.receive(\.workReplied) { $0.pendingWork = [] }

    #expect(completed.value.count == 1)
    #expect(completed.value.first?.0 == "call_2")
    #expect(completed.value.first?.1 == "[COMPLETE] The migration finished with zero errors.")
    #expect(abandoned.value == ["call_1"])
    await store.finish()
  }

  @Test func failedNewerDelegationDoesNotSilenceEarlierToolOnlyDelegation() async {
    let completed = LockIsolated<[(String, String)]>([])
    let abandoned = LockIsolated<[String]>([])
    let (gateStream, gate) = AsyncStream<Void>.makeStream()
    let store = makeStore {
      $0.continuousClock = ImmediateClock()
      $0.voiceCall.completeFunction = { callID, output in completed.withValue { $0.append((callID, output)) } }
      $0.voiceCall.closeDelegation = { callID, _ in abandoned.withValue { $0.append(callID) } }
      $0.voiceWork.submit = { _, text throws(OpenCodeClientError) in
        if text.contains("Second failing request") {
          throw OpenCodeClientError(message: "HTTP 503", statusCode: 503)
        }
        return VoiceWorkAdmission(promptID: "msg_1")
      }
      $0.voiceWork.awaitReply = { _, _, _ in
        for await _ in gateStream { break }
        return nil
      }
    }

    await store.send(.callEvent(delegateEvent(id: "call_1", "First tool-only request.")))
    await store.receive(\.workAdmitted)

    await store.send(.callEvent(delegateEvent(id: "call_2", "Second failing request.")))
    await store.receive(\.workFailed)

    gate.yield()
    gate.finish()
    await store.receive(\.workReplied) { $0.pendingWork = [] }

    #expect(abandoned.value.isEmpty)
    #expect(completed.value.map(\.0) == ["call_2", "call_1"])
    #expect(completed.value.last?.1 == "[COMPLETE] OpenCode finished without a text reply.")
    await store.finish()
  }

  @Test func endingDuringAdmissionAbandonsTheLatePrompt() async {
    let (entered, enter) = AsyncStream<Void>.makeStream()
    let (admission, admit) = AsyncStream<Void>.makeStream()
    let submitReturned = LockIsolated(false)
    let store = makeStore {
      $0.voiceWork.submit = { _, _ in
        enter.yield()
        // Held until the hang-up cancels it; the server still admits the
        // prompt, so the POST reports success after the call is over.
        for await _ in admission {}
        submitReturned.setValue(true)
        return VoiceWorkAdmission(promptID: "msg_late")
      }
      $0.voiceWork.awaitReply = { _, _, _ in
        Issue.record("an ended call must not wait on work it abandoned")
        return nil
      }
    }

    await store.send(.callEvent(delegateEvent(id: "call_late", "Ship it.")))
    for await _ in entered { break }
    #expect(store.state.admittedPromptIDs.isEmpty)
    await store.send(.endTapped) {
      $0.phase = .ended
      $0.pendingWork = []
    }
    await store.receive(\.delegate.ended)
    admit.finish()
    await store.finish()
    #expect(submitReturned.value)
  }

  @Test func delegateWithoutTextFallsBackToLatestSpokenRequest() async {
    let submitted = LockIsolated<[String]>([])
    let store = makeStore {
      $0.voiceWork.submit = { _, text in
        submitted.withValue { $0.append(text) }
        return VoiceWorkAdmission(promptID: "msg_spoken_fallback")
      }
      $0.voiceWork.awaitReply = { _, _, _ in "Done." }
    }

    await store.send(.callEvent(.userTranscript(itemID: "item_1", text: "Retry the release build", final: true)))
    await store.send(.callEvent(delegateEvent(id: "call_fallback")))
    await store.receive(\.workAdmitted)
    await store.receive(\.workReplied) { $0.pendingWork = [] }

    #expect(handoffBody(submitted.value[0])?["instruction"] == .string("Retry the release build"))
    await store.finish()
  }

  @Test func delegateWithoutTextOrSpeechAsksModelToRetryTheTool() async {
    let completed = LockIsolated<[String]>([])
    let store = makeStore {
      $0.voiceCall.completeFunction = { _, output in completed.withValue { $0.append(output) } }
      $0.voiceWork.submit = { _, _ in
        Issue.record("an empty delegation must not be submitted")
        return VoiceWorkAdmission(promptID: "unexpected")
      }
    }

    await store.send(.callEvent(delegateEvent(id: "call_empty")))
    #expect(completed.value == [VoiceHandoff.failure(
      "No spoken request was available. Call delegate again with the exact request text."
    )])
    await store.finish()
  }

  /// A long call keeps only the captions a session's log keeps at hang-up,
  /// and hands the caption column a bounded window, however long it runs.
  @Test func aLongCallKeepsItsNewestCaptions() async {
    let (store, continuation) = await startLiveCall { $0.voiceCall.end = {} }
    let limit = VoiceTranscriptRecord.maxLogLines
    for index in 0..<(limit + 50) {
      await store.send(.callEvent(.userTranscript(itemID: "u\(index)", text: "line \(index)", final: true)))
    }
    #expect(store.state.captions.count == limit)
    #expect(store.state.captions.first?.id == "user-u50")
    #expect(store.state.captionTargets.count == 2 * CaptionReveal.maxLines)
    #expect(store.state.captionTargets.last?.text == "line \(limit + 49)")

    continuation.finish()
    await store.receive(\.callEnded)
    let log = store.state.transcripts["\(server.id):ses_voice"]?.log
    #expect(log?.count == limit, "The session's log is what it was with every caption kept")
    #expect(log?.first == "user: line 50")
    await store.finish()
  }

  /// Saving a call's transcript never encodes or writes on the main actor,
  /// and keeps only the sessions called most recently.
  @Test func transcriptsSaveOffTheMainActorAndKeepTheNewestSessions() async {
    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord]
    let older = (0..<70).map { "\(server.id):ses_old_\($0)" }
    $transcripts.withLock { records in
      for (index, key) in older.enumerated() {
        records[key] = VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: Double(index) - 1_000), tail: [], log: ["user: old"])
      }
    }
    defer { $transcripts.withLock { records in for key in older { records[key] = nil } } }
    let writes = BackgroundFileWrites.liveValue
    let mainBefore = writes.counts().onMain
    let (store, continuation) = await startLiveCall { $0.voiceCall.end = {} }
    continuation.yield(.userTranscript(itemID: "item_1", text: "hello there", final: true))
    await store.receive(\.callEvent)
    continuation.finish()
    await store.receive(\.callEnded)
    await store.finish()

    let kept = store.state.transcripts
    #expect(kept.count <= VoiceTranscriptRecord.maxSessions)
    #expect(kept["\(server.id):ses_voice"]?.tail == ["user: hello there"])
    #expect(kept[older[0]] == nil, "The session called longest ago went")
    #expect(kept[older[69]] != nil)
    await writes.flush()
    #expect(writes.counts().onMain == mainBefore, "No transcript write ran on the main thread")
  }

  @Test func failedCallPersistsOnceAndEndsWithoutASecondWrite() async {
    let (store, continuation) = await startLiveCall {
      $0.voiceCall.end = {}
    }
    continuation.yield(.userTranscript(itemID: "item_1", text: "hello there", final: true))
    await store.receive(\.callEvent)
    continuation.finish(throwing: RealtimeClientError.closed("socket dropped"))
    await store.receive(\.callEnded) { $0.phase = .failed("socket dropped") }
    let key = "\(server.id):ses_voice"
    #expect(store.state.transcripts[key]?.tail == ["user: hello there"])
    let logged = store.state.transcripts[key]?.log.count

    await store.send(.endTapped)
    await store.receive(\.delegate.ended)
    #expect(store.state.phase == .failed("socket dropped"), "A dismissed failure keeps its phase: there's no bar to sweep out")
    #expect(store.state.transcripts[key]?.log.count == logged, "Dismissing a failed call must not append the transcript again")
    await store.finish()
  }

  @Test func retryAfterFailureStartsUnmuted() async {
    let calls = LockIsolated<[AsyncThrowingStream<VoiceCallEvent, any Error>.Continuation]>([])
    let store = makeStore {
      $0.voiceCall.start = { _, _ in
        let (events, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
        calls.withValue { $0.append(continuation) }
        return events
      }
    }

    await store.send(.start)
    calls.value[0].yield(.connected)
    await store.receive(\.callEvent) { $0.phase = .live }
    await store.send(.muteTapped) { $0.isMuted = true }
    calls.value[0].yield(.audioInterrupted)
    await store.receive(\.callEvent) { $0.isAudioInterrupted = true }
    calls.value[0].finish(throwing: RealtimeClientError.closed("socket dropped"))
    await store.receive(\.callEnded) { $0.phase = .failed("socket dropped") }

    // A new call opens a new, unmuted microphone; the bar must say so.
    await store.send(.start) {
      $0.phase = .connecting
      $0.isMuted = false
      $0.isAudioInterrupted = false
    }
    await store.skipInFlightEffects()
  }

  @Test func endingACallLandsTheHangUpHapticOnce() async {
    let haptics = LockIsolated<[VoiceCallHaptic]>([])
    let (store, _) = await startLiveCall {
      $0.haptics.voice = { event in haptics.withValue { $0.append(event) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.endTapped)
    #expect(haptics.value == [.callStarted, .ended])
    // Already sweeping out.
    await store.send(.endTapped)
    #expect(haptics.value == [.callStarted, .ended])
    await store.send(.endPressed)
    #expect(haptics.value == [.callStarted, .ended])
  }

  @Test func pressingEndAnswersTheFingerThenLandsTheCallsCue() async {
    let log = LockIsolated<[String]>([])
    let (store, _) = await startLiveCall { $0.haptics = .recording(log) }
    log.setValue([])
    await store.send(.endPressed)
    await store.receive(\.endTapped)
    #expect(log.value == ["cancel", "voice.ended"])
    // Already sweeping out: nothing more.
    await store.send(.endPressed)
    #expect(log.value == ["cancel", "voice.ended"])
  }

  @Test func cancellingAConnectingCallAnswersTheFinger() async {
    let log = LockIsolated<[String]>([])
    let (events, _) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    let store = makeStore {
      $0.voiceCall.start = { _, _ in events }
      $0.haptics = .recording(log)
    }
    await store.send(.start) { $0.phase = .connecting }
    await store.send(.endPressed)
    await store.receive(\.endTapped) { $0.phase = .ended }
    #expect(log.value == ["voice.callStarted", "cancel", "voice.ended"])
  }

  @Test func closingAFailedCallsCardBacksOut() async {
    let log = LockIsolated<[String]>([])
    let store = makeStore(apiKey: nil) { $0.haptics = .recording(log) }
    await store.send(.start) {
      $0.phase = .failed("Add your OpenAI API key in Settings to use Voice.")
    }
    await store.send(.endPressed)
    await store.receive(\.endTapped)
    await store.receive(\.delegate.ended)
    #expect(log.value == ["cancel"])
  }

  /// The agent's goodbye and the Live Activity end the call without a finger
  /// on the bar: only the call's own cue plays.
  @Test func anEndWithoutAPressPlaysOnlyTheCallsCue() async {
    let log = LockIsolated<[String]>([])
    let (store, _) = await startLiveCall { $0.haptics = .recording(log) }
    log.setValue([])
    await store.send(.endTapped)
    #expect(log.value == ["voice.ended"])
  }

  @Test func callStartAndMuteTogglesTriggerDistinctVoiceHaptics() async {
    let haptics = LockIsolated<[VoiceCallHaptic]>([])
    let (store, continuation) = await startLiveCall {
      $0.haptics.voice = { event in haptics.withValue { $0.append(event) } }
    }
    #expect(haptics.value == [.callStarted])
    await store.send(.muteTapped) { $0.isMuted = true }
    #expect(haptics.value == [.callStarted, .muted])
    await store.send(.muteTapped) { $0.isMuted = false }
    #expect(haptics.value == [.callStarted, .muted, .unmuted])

    continuation.finish()
    await store.receive(\.callEnded) { $0.phase = .ended }
    await store.receive(\.delegate.ended)
    await store.finish()
  }

  @Test func missingKeyFailsBeforeAnyConnection() async {
    let store = makeStore(apiKey: nil) {
      $0.voiceCall.start = { _, _ in
        Issue.record("must not connect without a key")
        return .finished()
      }
    }
    await store.send(.start) {
      $0.phase = .failed("Add your OpenAI API key in Settings to use Voice.")
    }
  }

  /// The call bar's view appearing again (Settings closing, the drawer
  /// swapping sessions) never restarts a live call.
  @Test func appearingAgainNeverRestartsALiveCall() async {
    let starts = LockIsolated(0)
    let (events, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    let store = makeStore {
      $0.voiceCall.start = { _, _ in
        starts.withValue { $0 += 1 }
        return events
      }
    }
    await store.send(.startIfNeeded)
    await store.receive(\.start)
    continuation.yield(.connected)
    await store.receive(\.callEvent) { $0.phase = .live }
    await store.send(.startIfNeeded)
    #expect(starts.value == 1)
    #expect(store.state.phase == .live)
    continuation.finish()
    await store.receive(\.callEnded) { $0.phase = .ended }
    await store.receive(\.delegate.ended)
    await store.finish()
  }

  /// Check API Key, then Back: the failed call waits for Try Again.
  @Test func aFailedCallStartsAgainOnlyOnTryAgain() async {
    let store = makeStore(apiKey: nil) {
      $0.voiceCall.start = { _, _ in
        Issue.record("must not connect without a key")
        return .finished()
      }
    }
    await store.send(.startIfNeeded)
    await store.receive(\.start) {
      $0.phase = .failed("Add your OpenAI API key in Settings to use Voice.")
    }
    #expect(!store.state.awaitsFirstStart)
    // Exhaustive from here: a second `.start` would go unreceived and fail.
    store.exhaustivity = .on
    await store.send(.startIfNeeded)
    await store.finish()
  }

  @Test func rejectedKeyFailsBeforeOpeningTheCall() async {
    let store = makeStore(apiKey: "sk-rejected") {
      $0.realtimePreflight.verify = { _, _ in throw RealtimePreflightError.rejectedAPIKey }
      $0.voiceCall.start = { _, _ in
        Issue.record("must not open a call after a failed preflight")
        return .finished()
      }
    }

    await store.send(.start)
    await store.receive(\.callEnded) {
      $0.phase = .failed("OpenAI rejected the API key.")
    }
    await store.finish()
  }

  @Test func callAudioStartsAtTheTapBeforeThePreflightAndIsReleasedAfter() async {
    let steps = LockIsolated<[String]>([])
    let store = makeStore(apiKey: "sk-new") {
      $0.voiceAudio.prepare = { atEar in
        steps.withValue { $0.append("prepare \(atEar)") }
        return 7
      }
      $0.voiceAudio.discardPrepared = { token in steps.withValue { $0.append("discard \(token)") } }
      $0.realtimePreflight.verify = { _, _ in steps.withValue { $0.append("preflight") } }
      $0.voiceCall.start = { _, _ in
        steps.withValue { $0.append("call") }
        return .finished()
      }
    }

    await store.send(.start)
    await store.receive(\.callEnded)
    await store.finish()
    #expect(steps.value == ["prepare false", "preflight", "call", "discard 7"])
  }

  @Test func callAudioStartedAtTheTapIsReleasedWhenTheStartFails() async {
    let discarded = LockIsolated<[Int]>([])
    let store = makeStore(apiKey: "sk-rejected") {
      $0.voiceAudio.prepare = { _ in 3 }
      $0.voiceAudio.discardPrepared = { token in discarded.withValue { $0.append(token) } }
      $0.realtimePreflight.verify = { _, _ in throw RealtimePreflightError.rejectedAPIKey }
    }

    await store.send(.start)
    await store.receive(\.callEnded)
    await store.finish()
    #expect(discarded.value == [3])
  }

  @Test func aFailedPreflightEndsThePendingStart() async {
    let cancelled = LockIsolated(0)
    let store = makeStore(apiKey: "sk-rejected") {
      $0.realtimePreflight.verify = { _, _ in throw RealtimePreflightError.rejectedAPIKey }
      $0.haptics.cancelPendingVoiceStart = { cancelled.withValue { $0 += 1 } }
    }

    await store.send(.start)
    await store.receive(\.callEnded)
    #expect(cancelled.value == 1, "The scanner's timeline from the tap ends with the start")
    await store.finish()
  }

  @Test func realtimeServiceErrorEndsWithTheServerMessage() async {
    let (store, continuation) = await startLiveCall()
    continuation.yield(.serviceError("The selected model is not available to this project."))
    await store.receive(\.callEvent) {
      $0.phase = .failed("The selected model is not available to this project.")
    }
    await store.finish()
  }

  @Test func microphoneDenialIsExplicit() async {
    let store = makeStore {
      $0.voiceCall.start = { _, _ in throw VoiceAudioError.microphoneDenied }
    }

    await store.send(.start)
    await store.receive(\.callEnded) {
      $0.phase = .failed("Allow microphone access in Settings to talk to your session.")
    }
    await store.finish()
  }

  @Test func rejectedCallAudioFailsTheCall() async {
    let store = makeStore {
      $0.voiceCall.start = { _, _ in
        throw VoiceAudioError.engineRejected(operation: "Enabling voice processing", reason: "required condition is false")
      }
    }

    await store.send(.start)
    await store.receive(\.callEnded) {
      $0.phase = .failed("Couldn’t start call audio. Try again in a moment.")
    }
    await store.finish()
  }

  @Test func hangUpRequestEndsAfterGoodbyePlays() async {
    let ended = LockIsolated(0)
    let (store, continuation) = await startLiveCall {
      $0.voiceCall.end = { ended.withValue { $0 += 1 } }
      $0.continuousClock = TestClock()
    }
    continuation.yield(.functionCall(callID: "call_end", name: "end_voice_session", arguments: .object([:])))
    await store.receive(\.callEvent) { $0.phase = .endingAfterGoodbye(spoken: false) }
    // The response that carried the hang-up draining is not the goodbye.
    continuation.yield(.assistantPlaybackFinished)
    await store.receive(\.callEvent)
    #expect(store.state.phase == .endingAfterGoodbye(spoken: false))
    continuation.yield(.assistantDone(itemID: "item_bye", text: "Bye for now."))
    await store.receive(\.callEvent) { $0.phase = .endingAfterGoodbye(spoken: true) }
    continuation.yield(.assistantPlaybackFinished)
    await store.receive(\.callEvent)
    await store.receive(\.endTapped) { $0.phase = .ended }
    await store.receive(\.delegate.ended)
    #expect(ended.value == 1)
    await store.finish()
  }
}
