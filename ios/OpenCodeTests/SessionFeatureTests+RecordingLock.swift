import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
extension SessionFeatureTests {
  /// Let go to send, then pressed again before the last words landed: the
  /// first message still goes out whole, and the second records meanwhile.
  @Test
  func aPressWhileTheLastMessageFinalizesRecordsTheNext() async {
    let (firstWords, first) = AsyncThrowingStream<String, Error>.makeStream()
    let (secondWords, second) = AsyncThrowingStream<String, Error>.makeStream()
    let streams = LockIsolated([firstWords, secondWords])
    let sent = LockIsolated<[String]>([])
    let store = TestStore(initialState: makeState(draft: "Hey")) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.dictation.start = { _ in streams.withValue { $0.removeFirst() } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in testSession() }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    first.yield("first message")
    await store.receive(.dictationUpdated("first message"))
    await store.send(.micPressReleased) { $0.dictationPhase = .finishing(send: .steer) }

    await store.send(.micPressBegan) {
      $0.dictationPhase = .preparing
      $0.dictationHold = .init(text: "")
      $0.dictationRecording = 1
      $0.draftState = .init()
    }
    #expect(store.state.sendingDictation?.draft.text == "Hey first message")
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }

    // The first recording's last words land, and it goes out on its own.
    first.yield("first message, all of it")
    await store.receive(.dictationUpdated("first message, all of it", recording: 0))
    first.finish()
    await store.receive(.dictationStopped(errorMessage: nil, recording: 0))
    for _ in 0..<100 where sent.value.isEmpty { await Task.yield() }
    #expect(sent.value == ["Hey first message, all of it"])
    #expect(store.state.sendingDictation == nil)
    #expect(store.state.dictationPhase == .recording, "the second recording keeps going")
    #expect(store.state.draft == "")

    second.yield("second")
    await store.receive(.dictationUpdated("second", recording: 1)) { $0.dictationHold?.text = "second" }
    await store.skipInFlightEffects()
  }

  @Test
  func slidingLeftCancelsAHeldMicWithoutSending() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let calls = LockIsolated<[String]>([])
    let store = TestStore(initialState: makeState(draft: "Typed")) { SessionFeature() } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        calls.withValue { $0.append("stop") }
        feed.finish()
      }
      // Discarding: the audio and the model's work are thrown away at once.
      $0.dictation.cancel = { _ in
        calls.withValue { $0.append("cancel") }
        feed.finish()
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("A cancelled recording must not send")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan) {
      $0.dictationPhase = .preparing
      $0.dictationHold = .init(text: "Typed")
    }
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    feed.yield("never mind")
    await store.receive(.dictationUpdated("never mind")) {
      $0.dictationHold?.text = "Typed never mind"
    }
    await store.send(.micPressCancelled) {
      $0.dictationPhase = .idle
      $0.dictationHold = nil
    }
    #expect(store.state.draft == "Typed")
    await store.finish()
    #expect(store.state.items.isEmpty)
    #expect(calls.value == ["cancel"], "A cancel discards rather than finalizing")
  }

  @Test
  func lockedRecordingIgnoresReleaseAndInsertsIntoDraftOnStop() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: makeState(draft: "Check")) {
      SessionFeature()
    } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        feed.yield("the failing test suite")
        feed.finish()
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("Stopping a locked recording must leave the transcription in the draft, not send it")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan) {
      $0.dictationPhase = .preparing
      $0.dictationHold = .init(text: "Check")
    }
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    await store.send(.micPressLocked) {
      $0.dictationHold?.isLocked = true
    }
    // The finger lifting after the tap/lock must not end or send the recording.
    await store.send(.micPressReleased)
    #expect(store.state.isDictating)
    feed.yield("the failing test")
    await store.receive(.dictationUpdated("the failing test")) {
      $0.dictationHold?.text = "Check the failing test"
    }
    #expect(store.state.draft == "Check")
    await store.send(.dictationInsertTapped) {
      $0.dictationPhase = .finishing(send: nil)
    }
    await store.receive(.dictationUpdated("the failing test suite")) {
      $0.dictationHold?.text = "Check the failing test suite"
    }
    await store.receive(.dictationStopped(errorMessage: nil)) {
      $0.dictationPhase = .idle
      $0.dictationHold = nil
      $0.draft = "Check the failing test suite"
    }
    #expect(store.state.items.isEmpty)
    await store.finish()
  }

  struct SentPrompt: Equatable {
    var text: String
    var attachments: Int
    var delivery: OpenCodeDelivery
  }

  /// A locked recording (tapped, or slid up and released) whose engine says
  /// `words` so far and `final` when stopped. Every send is recorded.
  func lockedRecording(
    _ state: SessionFeature.State,
    words: String?,
    final: String?,
    finishesOnStop: Bool = true
  ) async -> (TestStoreOf<SessionFeature>, LockIsolated<[SentPrompt]>, AsyncThrowingStream<String, Error>.Continuation) {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let sent = LockIsolated<[SentPrompt]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        guard finishesOnStop else { return }
        if let final { feed.yield(final) }
        feed.finish()
      }
      $0.openCodeClient.sendPrompt = { _, _, text, attachments, _, _, delivery in
        sent.withValue { $0.append(SentPrompt(text: text, attachments: attachments.count, delivery: delivery)) }
      }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in testSession() }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    await store.send(.micPressLocked) { $0.dictationHold?.isLocked = true }
    if let words {
      feed.yield(words)
      await store.receive(\.dictationUpdated)
    }
    return (store, sent, feed)
  }

  @Test
  func lockedBarSendSendsTheWordsWithTheDraftAndAttachments() async {
    var state = makeState(draft: "Check")
    state.pendingAttachments = [.init(data: Data([1, 2, 3]), mime: "image/png")]
    let (store, sent, _) = await lockedRecording(state, words: "the failing", final: "the failing test suite")
    #expect(store.state.draft == "Check", "Recording keeps its words off the draft")
    await store.send(.dictationSendTapped) {
      $0.dictationPhase = .finishing(send: .steer)
    }
    await store.receive(\.dictationStopped)
    await store.receive(.deferredSendReady(.steer))
    await store.finish()
    #expect(sent.value == [SentPrompt(text: "Check the failing test suite", attachments: 1, delivery: .steer)])
    #expect(store.state.draft == "")
    #expect(store.state.pendingAttachments.isEmpty)
    #expect(store.state.dictationHold == nil)
  }

  @Test
  func lockedBarSendDuringARunSteersAndItsMenuQueues() async {
    for (action, delivery) in [(SessionFeature.Action.dictationSendTapped, OpenCodeDelivery.steer), (.dictationQueueTapped, .queue)] {
      let (store, sent, _) = await lockedRecording(makeState(isRunning: true), words: "Also check", final: "Also check the docs")
      await store.send(action) {
        $0.dictationPhase = .finishing(send: delivery)
      }
      await store.receive(\.dictationStopped)
      await store.finish()
      #expect(sent.value == [SentPrompt(text: "Also check the docs", attachments: 0, delivery: delivery)])
    }
  }

  @Test
  func lockedBarSendBeforeAnyWordsSendsOnlyAnExistingDraft() async {
    let (empty, sentNothing, _) = await lockedRecording(makeState(), words: nil, final: nil)
    await empty.send(.dictationSendTapped)
    await empty.receive(\.dictationStopped)
    await empty.finish()
    #expect(sentNothing.value.isEmpty, "Nothing to send: Send does nothing")
    #expect(empty.state.dictationPhase == .idle)
    #expect(empty.state.items.isEmpty)

    let (typed, sentDraft, _) = await lockedRecording(makeState(draft: "Typed first"), words: nil, final: nil)
    await typed.send(.dictationSendTapped)
    await typed.receive(\.dictationStopped)
    await typed.finish()
    #expect(sentDraft.value == [SentPrompt(text: "Typed first", attachments: 0, delivery: .steer)])
  }

  /// Stop, then Send before the engine has finished: the words go with the message.
  @Test
  func sendWhileFinishingAfterStopSendsTheWords() async {
    let (store, sent, feed) = await lockedRecording(makeState(), words: "Rename", final: nil, finishesOnStop: false)
    await store.send(.dictationInsertTapped) {
      $0.dictationPhase = .finishing(send: nil)
    }
    await store.send(.dictationSendTapped) {
      $0.dictationPhase = .finishing(send: .steer)
    }
    feed.yield("Rename the tab")
    feed.finish()
    await store.receive(\.dictationStopped)
    await store.finish()
    #expect(sent.value == [SentPrompt(text: "Rename the tab", attachments: 0, delivery: .steer)])
  }

  /// Sliding only arms; letting go commits what is armed.
  @Test
  func slidingArmsAndReleasingCommits() async {
    for arm in [SessionFeature.State.DictationHold.Arm.lock, .cancel, nil] {
      let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
      let sent = LockIsolated<[String]>([])
      let store = TestStore(initialState: makeState(draft: "Typed")) { SessionFeature() } withDependencies: {
        $0.uuid = .incrementing
        $0.dictation.start = { _ in transcripts }
        $0.dictation.stop = { _ in feed.finish() }
        $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
        $0.openCodeClient.waitForIdle = { _, _ in }
        $0.openCodeClient.getSession = { _, _ in testSession() }
        $0.openCodeClient.transcript = { _, _, _ in [] }
        $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
        $0.openCodeClient.pendingInputs = { _, _ in [] }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(.micPressBegan)
      await store.receive(.dictationReady) { $0.dictationPhase = .recording }
      feed.yield("and more")
      await store.receive(\.dictationUpdated)
      // Slide past both thresholds and back: arming alone commits nothing.
      await store.send(.micPressArmed(.lock)) { $0.dictationHold?.armed = .lock }
      await store.send(.micPressArmed(.cancel)) { $0.dictationHold?.armed = .cancel }
      await store.send(.micPressArmed(nil)) { $0.dictationHold?.armed = nil }
      #expect(store.state.isDictating)
      #expect(store.state.dictationHold?.isLocked == false)
      if let arm { await store.send(.micPressArmed(arm)) { $0.dictationHold?.armed = arm } }

      await store.send(.micPressReleased)
      switch arm {
      case .lock:
        #expect(store.state.dictationHold == .init(text: "Typed and more", isLocked: true, armed: .lock))
        #expect(store.state.isDictating)
        feed.finish()
        await store.finish()
        #expect(sent.value.isEmpty)
      case .cancel:
        await store.receive(.micPressCancelled)
        await store.finish()
        #expect(store.state.dictationHold == nil)
        #expect(store.state.draft == "Typed")
        #expect(sent.value.isEmpty)
      case nil:
        await store.finish()
        #expect(sent.value == ["Typed and more"])
      }
    }
  }

  /// A held mic whose touch the system takes (Control Center, a call
  /// banner, another finger, the app leaving) carries on locked: the user
  /// chooses Stop or Send, whether nothing, lock, or cancel was armed.
  @Test
  func aStolenTouchLocksTheRecordingInsteadOfSending() async {
    for arm in [SessionFeature.State.DictationHold.Arm?.none, .lock, .cancel] {
      let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
      let store = TestStore(initialState: makeState(draft: "Check")) { SessionFeature() } withDependencies: {
        $0.dictation.start = { _ in transcripts }
        $0.dictation.stop = { _ in
          feed.yield("the failing test suite")
          feed.finish()
        }
        $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
          Issue.record("A stolen touch must not send")
        }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(.micPressBegan)
      await store.receive(.dictationReady) { $0.dictationPhase = .recording }
      feed.yield("the failing")
      await store.receive(\.dictationUpdated)
      if let arm { await store.send(.micPressArmed(arm)) }
      await store.send(.micPressInterrupted) {
        $0.dictationHold?.isLocked = true
        $0.dictationHold?.armed = nil
      }
      #expect(store.state.dictationPhase == .recording)
      await store.send(.dictationInsertTapped)
      await store.receive(\.dictationStopped)
      await store.finish()
      #expect(store.state.dictationHold == nil)
      #expect(store.state.draft == "Check the failing test suite", "armed: \(String(describing: arm))")
      #expect(store.state.items.isEmpty)
    }
  }

  /// The permission prompt takes the touch while setup waits on Allow:
  /// recording carries on locked, as when the finger lifts then.
  @Test
  func aStolenTouchWhilePreparingLocks() async {
    let (allow, allowed) = AsyncStream<Void>.makeStream()
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let stops = LockIsolated(0)
    let store = TestStore(initialState: makeState()) { SessionFeature() } withDependencies: {
      $0.dictation.start = { _ in
        for await _ in allow { break }
        return transcripts
      }
      $0.dictation.stop = { _ in stops.withValue { $0 += 1 } }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("A stolen touch must not send")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.micPressBegan)
    await store.send(.micPressInterrupted) {
      $0.dictationHold?.isLocked = true
    }
    #expect(store.state.dictationPhase == .preparing)
    #expect(stops.value == 0)
    allowed.yield()
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    feed.finish()
    await store.finish()
    #expect(store.state.items.isEmpty)
  }

  /// UIKit cancels the touch while the scene is merely inactive, before it
  /// reaches the background. If that ever ends as a release, the send still
  /// waits on the engine, and leaving downgrades it to Stop.
  @Test
  func backgroundingMidHoldNeverSends() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: makeState(draft: "Check")) { SessionFeature() } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in}
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("Leaving the app must not send a dictation")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    feed.yield("the failing")
    await store.receive(\.dictationUpdated)
    await store.send(.micPressReleased) {
      $0.dictationPhase = .finishing(send: .steer)
    }
    await store.send(.sceneEnteredBackground) {
      $0.dictationPhase = .finishing(send: nil)
    }
    feed.yield("the failing test suite")
    feed.finish()
    await store.receive(\.dictationStopped)
    await store.finish()
    #expect(store.state.draft == "Check the failing test suite")
    #expect(store.state.items.isEmpty)
  }

  @Test
  func tappedRecordingCancelDiscardsWordsAndKeepsTypedDraft() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: makeState(draft: "Keep this")) {
      SessionFeature()
    } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in feed.finish() }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("Cancelling a locked recording must not send")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan) {
      $0.dictationPhase = .preparing
      $0.dictationHold = .init(text: "Keep this")
    }
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    await store.send(.micPressLocked) {
      $0.dictationHold?.isLocked = true
    }
    feed.yield("discard me")
    await store.receive(.dictationUpdated("discard me")) {
      $0.dictationHold?.text = "Keep this discard me"
    }
    await store.send(.micPressCancelled) {
      $0.dictationPhase = .idle
      $0.dictationHold = nil
    }
    #expect(store.state.draft == "Keep this")
    #expect(store.state.items.isEmpty)
    await store.finish()
  }

  @Test
  func dictationFailureSurfacesTheReason() async {
    let store = TestStore(initialState: makeState()) {
      SessionFeature()
    } withDependencies: {
      $0.dictation.start = { _ in throw DictationError.microphoneDenied }
      $0.dictation.stop = { _ in}
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micTapped) {
      $0.dictationPhase = .preparing
    }
    await store.receive(.dictationStopped(errorMessage: DictationError.microphoneDenied.localizedDescription)) {
      $0.dictationPhase = .idle
      $0.dictationError = DictationError.microphoneDenied.localizedDescription
    }
  }

  @Test
  func failedDictationFinalizationDoesNotSendAnEmptyTranscript() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: makeState()) {
      SessionFeature()
    } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        feed.finish(throwing: DictationError.microphoneDenied)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micTapped) { $0.dictationPhase = .preparing }
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    await store.send(.dictationSendTapped) {
      $0.dictationPhase = .finishing(send: .steer)
    }
    await store.receive(.dictationStopped(errorMessage: DictationError.microphoneDenied.localizedDescription)) {
      $0.dictationPhase = .idle
      $0.dictationError = DictationError.microphoneDenied.localizedDescription
    }
    #expect(store.state.items.isEmpty)
    await store.finish()
  }

  @Test
  func returnKeyOnEmptyDraftJustClearsTheNewline() async {
    @Shared(.returnKeySends) var returnKeySends = false
    $returnKeySends.withLock { $0 = true }
    defer { $returnKeySends.withLock { $0 = false } }
    let store = TestStore(initialState: makeState(draft: "\n")) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.returnKeyTapped) {
      $0.draft = ""
    }
  }

  @Test
  func shorterWindowSplicesInsteadOfFreezingTheTranscript() {
    let expanded: [OpenCodeTranscriptItem] = [
      .userText(id: "m1", text: "one"),
      .tool(id: "m2", call: .test(name: "read")),
      .tool(id: "m3", call: .test(name: "edit")),
      .userText(id: "m4", text: "two"),
    ]
    // A poll returns only the newest messages — fewer items than we hold.
    let window: [OpenCodeTranscriptItem] = [
      .userText(id: "m4", text: "two"),
      .userText(id: "m5", text: "three"),
    ]

    #expect(
      SessionFeature.mergeTranscript(fetched: window, into: expanded) == [
        .userText(id: "m1", text: "one"),
        .tool(id: "m2", call: .test(name: "read")),
        .tool(id: "m3", call: .test(name: "edit")),
        .userText(id: "m4", text: "two"),
        .userText(id: "m5", text: "three"),
      ]
    )
  }
}
