import AVFoundation
import ComposableArchitecture
import Foundation
import Speech
import Testing
@testable import OpenCode

@MainActor
extension SessionFeatureTests {
  @Test
  func dictationSendWaitsForFinalTranscript() async {
    let session = testSession(directory: "/tmp/demo")
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: makeState(session: session)) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        feed.yield("Send all final words")
        feed.finish()
      }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in
        #expect(text == "Send all final words")
      }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micTapped) { $0.dictationPhase = .preparing }
    await store.send(.dictationSendTapped) {
      $0.dictationPhase = .finishing(send: .steer)
    }
    await store.receive(.dictationUpdated("Send all final words")) {
      $0.draft = "Send all final words"
    }
    await store.receive(.dictationStopped(errorMessage: nil)) {
      $0.dictationPhase = .idle
    }
    await store.receive(.deferredSendReady(.steer)) {
      $0.optimisticPromptIDs = ["msg_00000000000100000000000000"]
      $0.draft = ""
      $0.items = [.userText(id: "msg_00000000000100000000000000", text: "Send all final words")]
    }
  }

  @Test
  func heldMicKeepsWordsOffTheDraftAndSendsOnRelease() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: makeState()) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        feed.yield("Rename the tab bar")
        feed.finish()
      }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in
        #expect(text == "Rename the tab bar")
      }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in testSession() }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan) {
      $0.dictationPhase = .preparing
      $0.dictationHold = .init(text: "")
    }
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    feed.yield("Rename the")
    // Recording: words wait off the draft, as Telegram shows only the timer.
    await store.receive(.dictationUpdated("Rename the")) {
      $0.dictationHold?.text = "Rename the"
    }
    #expect(store.state.draft == "")
    await store.send(.micPressReleased) {
      $0.dictationPhase = .finishing(send: .steer)
    }
    await store.receive(.dictationUpdated("Rename the tab bar")) {
      $0.dictationHold?.text = "Rename the tab bar"
    }
    await store.receive(.dictationStopped(errorMessage: nil)) {
      $0.dictationPhase = .idle
      $0.dictationHold = nil
      $0.draft = "Rename the tab bar"
    }
    await store.receive(.deferredSendReady(.steer)) {
      $0.optimisticPromptIDs = ["msg_00000000000100000000000000"]
      $0.draft = ""
      $0.items = [.userText(id: "msg_00000000000100000000000000", text: "Rename the tab bar")]
    }
  }

  /// A microphone and a speech model that load on cue: the mic hears from
  /// the moment capture starts; the model gets whatever it heard on connect.
  nonisolated final class PressMic: Sendable {
    var format: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)! }
    var analyzerFormat: AVAudioFormat {
      AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    }
    let input = LockIsolated<DictationInput?>(nil)
    let claims = LockIsolated(0)
    let captures = LockIsolated(0)
    let micsStopped = LockIsolated(0)
    let modelsStarted = LockIsolated(0)
    /// What reached the model, one value per buffer.
    let heard = LockIsolated<[Int16]>([])
    let modelLoaded = LiveDictationTests.Gate()
    let permitted: LiveDictationTests.Gate

    init(permits: Bool = true) {
      permitted = LiveDictationTests.Gate(open: permits)
    }

    var micIsOn: Bool { captures.value > micsStopped.value }

    var client: DictationClient {
      let owner = LockIsolated(0)
      let live = LiveDictation(engine: DictationEngine(
        requestPermission: {
          await self.permitted.wait()
          return true
        },
        claimSession: {
          self.claims.withValue { $0 += 1 }
          return owner.withValue { $0 += 1; return $0 }
        },
        sessionOwner: { owner.value },
        startCapture: { input, _ in
          self.captures.withValue { $0 += 1 }
          self.input.setValue(input)
          return DictationCapture(format: self.format) { self.micsStopped.withValue { $0 += 1 } }
        },
        releaseSession: { _, _ in },
        loadModel: {
          await self.modelLoaded.wait()
          return DictationModel(
            start: { input, format in
              self.modelsStarted.withValue { $0 += 1 }
              let (audio, builder) = AsyncStream<AnalyzerInput>.makeStream()
              input.connect(converter: BufferConverter(from: format, to: self.analyzerFormat), builder: builder)
              let (results, continuation) = AsyncThrowingStream<DictationResult, Error>.makeStream()
              Task {
                for await item in audio {
                  let buffer = item.buffer
                  guard buffer.frameLength > 0 else { continue }
                  let value = withExtendedLifetime(buffer) {
                    buffer.int16ChannelData?[0][Int(buffer.frameLength) - 1]
                  }
                  if let value { self.heard.withValue { $0.append(value) } }
                }
                continuation.finish()
              }
              return results
            },
            finish: {},
            cancel: {}
          )
        }
      ))
      return DictationClient(
        prepare: { await live.prepare() },
        begin: { live.begin() },
        start: { try await live.start($0) },
        stop: { await live.stop($0) },
        cancel: { await live.cancel($0) }
      )
    }

    /// The mic hears a buffer whose samples all convert to `value`.
    func hear(_ value: Int16) {
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160)!
      buffer.frameLength = 160
      let sample = Float(value) / Float(Int16.max)
      for index in 0..<160 { buffer.floatChannelData![0][index] = sample }
      input.value?.append(buffer)
    }

    func until(_ condition: () -> Bool) async {
      for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(2)) }
    }
  }

  /// A hold records from touch-down: the press alone starts capture, before
  /// any lift could tell a hold from a tap, and the model is not awaited.
  @Test
  func aHeldMicStartsCaptureOnTouchDown() async {
    let mic = PressMic()
    let store = TestStore(initialState: makeState()) { SessionFeature() } withDependencies: {
      $0.dictation = mic.client
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan) {
      $0.dictationPhase = .preparing
      $0.dictationHold = .init(text: "")
    }
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    #expect(mic.input.value != nil, "Capture started with the finger still down")
    #expect(mic.modelsStarted.value == 0, "Capture never waits on the model")
    #expect(store.state.dictationHold?.isLocked == false, "Still a hold")

    await store.send(.micPressCancelled)
    await mic.until { mic.micsStopped.value == 1 }
  }

  /// Words spoken while the model loads are kept and reach it first, in
  /// order, once it's ready; letting go then finalizes them.
  @Test
  func audioHeardBeforeTheModelIsReadyReachesIt() async {
    let mic = PressMic()
    let store = TestStore(initialState: makeState()) { SessionFeature() } withDependencies: {
      $0.dictation = mic.client
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    mic.hear(1)
    mic.hear(2)
    #expect(mic.modelsStarted.value == 0)
    await mic.modelLoaded.open()
    await mic.until { mic.heard.value.count == 2 }
    mic.hear(3)
    await mic.until { mic.heard.value.count == 3 }
    #expect(mic.heard.value == [1, 2, 3])

    await store.send(.micPressReleased) { $0.dictationPhase = .finishing(send: .steer) }
    await store.receive(\.dictationStopped)
    #expect(store.state.dictationPhase == .idle)
    #expect(mic.micsStopped.value == 1)
  }

  /// Cancelling the press throws away what the mic heard before the model
  /// was ready: nothing reaches it, and the mic stops at once.
  @Test
  func aCancelledPressDiscardsItsBufferedAudio() async {
    let mic = PressMic()
    let store = TestStore(initialState: makeState(draft: "Check")) { SessionFeature() } withDependencies: {
      $0.dictation = mic.client
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("A cancelled press must not send")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    await store.receive(.dictationReady)
    mic.hear(1)
    mic.hear(2)
    await store.send(.micPressCancelled) {
      $0.dictationPhase = .idle
      $0.dictationHold = nil
    }
    await mic.until { mic.micsStopped.value == 1 }
    #expect(mic.input.value?.isDiscarded == true)
    await mic.modelLoaded.open()
    try? await Task.sleep(for: .milliseconds(50))
    #expect(mic.modelsStarted.value == 0, "A discarded press never feeds the model")
    #expect(mic.heard.value.isEmpty)
    #expect(store.state.draft == "Check")
  }

  /// A press cancelled, or stopped, before its recording reached the mic
  /// (here held at the permission prompt) never turns it on afterwards.
  @Test
  func aPressEndedBeforeItRecordsNeverStartsTheMic() async {
    for end in [SessionFeature.Action.micPressCancelled, .dictationInsertTapped] {
      let mic = PressMic(permits: false)
      let store = TestStore(initialState: makeState()) { SessionFeature() } withDependencies: {
        $0.dictation = mic.client
      }
      store.exhaustivity = .off(showSkippedAssertions: false)

      await store.send(.micPressBegan) { $0.dictationPhase = .preparing }
      await store.send(end)
      await mic.permitted.open()
      try? await Task.sleep(for: .milliseconds(80))
      await store.skipReceivedActions(strict: false)
      #expect(mic.claims.value == 0, "\(end) left the session claimed")
      #expect(mic.captures.value == 0, "\(end) turned the mic on afterwards")
      #expect(store.state.dictationPhase == .idle, "\(end) left the bar waiting")
    }
  }

  /// The previous press's cancel lands after the next press began: only
  /// its own press ends, and the new one records.
  @Test
  func anEarlierPressesLateCancelLeavesTheNextPressRecording() async {
    let mic = PressMic(permits: false)
    let store = TestStore(initialState: makeState()) { SessionFeature() } withDependencies: {
      $0.dictation = mic.client
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    let first = store.state.dictationPress
    await store.send(.micPressCancelled)
    await store.send(.micPressBegan)
    #expect(store.state.dictationPress != first)
    await mic.permitted.open()
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    await mic.until { mic.captures.value == 1 }
    try? await Task.sleep(for: .milliseconds(50))
    #expect(mic.captures.value == 1, "Only the second press records")
    #expect(mic.micIsOn, "The first press's cancel stopped the second's mic")
    #expect(store.state.isDictating)

    await store.send(.micPressCancelled)
    await mic.until { !mic.micIsOn }
    #expect(!mic.micIsOn)
  }

  /// A call owns the audio session while it lasts: the mic takes no press.
  @Test
  func aPressDuringACallNeverTakesTheMic() async {
    let mic = PressMic()
    var state = makeState()
    var call = VoiceFeature.State(server: state.server, session: state.session!)
    call.phase = .live
    state.voice = call
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.dictation = mic.client
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    await store.send(.micTapped)
    try? await Task.sleep(for: .milliseconds(50))
    #expect(store.state.dictationPhase == .idle)
    #expect(store.state.dictationHold == nil)
    #expect(mic.claims.value == 0)
  }

  /// The microphone permission prompt takes the touch, so the finger lifts
  /// while setup is still waiting on Allow. Recording must carry on locked.
  @Test
  func releasingWhilePreparingLocksTheRecordingInsteadOfStopping() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let (allow, allowed) = AsyncStream<Void>.makeStream()
    let stops = LockIsolated(0)
    let store = TestStore(initialState: makeState()) {
      SessionFeature()
    } withDependencies: {
      $0.dictation.start = { _ in
        for await _ in allow { break }
        return transcripts
      }
      $0.dictation.stop = { _ in stops.withValue { $0 += 1 } }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("Letting go before the mic was ready must not send")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan) {
      $0.dictationPhase = .preparing
      $0.dictationHold = .init(text: "")
    }
    await store.send(.micPressReleased) {
      $0.dictationHold?.isLocked = true
    }
    #expect(store.state.dictationPhase == .preparing)
    #expect(stops.value == 0, "Setup must not be stopped")

    allowed.yield()
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    #expect(store.state.dictationHold?.isLocked == true)
    feed.yield("Rename the tab bar")
    await store.receive(.dictationUpdated("Rename the tab bar")) {
      $0.dictationHold?.text = "Rename the tab bar"
    }
    #expect(store.state.draft == "")
    #expect(store.state.items.isEmpty)
    #expect(stops.value == 0)
    feed.finish()
    await store.receive(.dictationStopped(errorMessage: nil))
    #expect(store.state.draft == "Rename the tab bar")
    #expect(store.state.items.isEmpty)
  }

  /// Background audio keeps the mic on when the app leaves, and so does the
  /// recording: nothing stops, nothing is sent, and the words keep coming.
  /// A held mic's touch that UIKit ends as the scene goes inactive, as a lift
  /// or a cancel, locks the recording instead of sending it.
  @Test
  func leavingTheAppKeepsRecordingAndNeverSends() async {
    for touchEnd in ["tap", "lift", "cancel"] {
      let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
      let stops = LockIsolated(0)
      // Not yet polling, so the return has no pending work to restart.
      let store = TestStore(initialState: makeState(draft: "Check", hasRenderedFirstContentFrame: false)) { SessionFeature() } withDependencies: {
        $0.dictation.start = { _ in transcripts }
        $0.dictation.stop = { _ in
          stops.withValue { $0 += 1 }
          feed.yield("the failing test suite")
          feed.finish()
        }
        $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
          Issue.record("Leaving the app must not send a dictation")
        }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)

      await store.send(touchEnd == "tap" ? .micTapped : .micPressBegan)
      await store.receive(.dictationReady) { $0.dictationPhase = .recording }
      feed.yield("the failing")
      await store.receive(.dictationUpdated("the failing"))
      await store.send(.sceneActiveChanged(false)) { $0.isSceneActive = false }
      if touchEnd == "lift" { await store.send(.micPressReleased) }
      if touchEnd == "cancel" { await store.send(.micPressInterrupted) }
      if touchEnd != "tap" { #expect(store.state.dictationHold?.isLocked == true, "\(touchEnd)") }
      await store.send(.sceneEnteredBackground)
      #expect(store.state.dictationPhase == .recording, "\(touchEnd)")
      #expect(stops.value == 0, "\(touchEnd)")
      // Still listening in the background.
      feed.yield("the failing test")
      await store.receive(.dictationUpdated("the failing test"))
      await store.send(.sceneActiveChanged(true)) { $0.isSceneActive = true }
      #expect(store.state.isDictating, "\(touchEnd)")
      let shown = store.state.dictationHold?.text ?? store.state.draft
      #expect(shown == "Check the failing test", "\(touchEnd)")
      await store.send(.dictationInsertTapped)
      await store.receive(\.dictationStopped)
      await store.finish()
      #expect(store.state.dictationPhase == .idle)
      #expect(store.state.draft == "Check the failing test suite", "\(touchEnd)")
      #expect(store.state.items.isEmpty, "\(touchEnd)")
    }
  }

  /// A phone call, Siri, or a call taking the audio session ends the
  /// recording from the client: the stream finishes while recording. The
  /// words wait in the draft, unsent.
  @Test
  func anInterruptionKeepsTheWordsAsADraft() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: makeState(draft: "Check")) { SessionFeature() } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("An interrupted recording must not send")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    await store.send(.micPressLocked) { $0.dictationHold?.isLocked = true }
    feed.yield("the failing test")
    await store.receive(.dictationUpdated("the failing test"))
    feed.finish()
    await store.receive(.dictationStopped(errorMessage: nil)) {
      $0.dictationPhase = .idle
      $0.dictationHold = nil
      $0.draft = "Check the failing test"
    }
    await store.finish()
    #expect(store.state.items.isEmpty)
  }

  /// The speech model can still be loading (or downloading) when a press
  /// lands: the mic starts on the press anyway, the bar records, and the
  /// words heard meanwhile arrive once the model catches up.
  @Test
  func aPressRecordsWhileTheModelIsStillPreparing() async {
    let project = OpenCodeProject(id: "p", name: "project", directory: "/project")
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let (modelReady, readyModel) = AsyncStream<Void>.makeStream()
    let preparing = LockIsolated(false)
    let store = TestStore(initialState: SessionFeature.State(server: testServer, draftProject: project, projects: [project])) {
      SessionFeature()
    } withDependencies: {
      $0.dictation.prepare = {
        preparing.setValue(true)
        for await _ in modelReady { break }
        preparing.setValue(false)
      }
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in feed.finish() }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.task)
    for _ in 0..<100 where !preparing.value { await Task.yield() }
    #expect(preparing.value)
    await store.send(.micPressBegan) {
      $0.dictationPhase = .preparing
      $0.dictationHold = .init(text: "")
    }
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    #expect(preparing.value, "The mic doesn't wait for the model")
    readyModel.yield()
    // The first words, heard before the model was ready, come with its first result.
    feed.yield("first words")
    await store.receive(.dictationUpdated("first words")) { $0.dictationHold?.text = "first words" }
    await store.send(.dictationInsertTapped) { $0.dictationPhase = .finishing(send: nil) }
    await store.receive(.dictationStopped(errorMessage: nil))
    #expect(store.state.draft == "first words")
  }

  /// A switch to a subagent or back to the main session carries a running
  /// recording like Home's switches do: a held mic goes on locked (lifting
  /// sends nothing), a send waiting on its last words lands as a draft
  /// there, and what was typed stays with the session it was typed in.
  @Test(arguments: [false, true])
  func aFamilySwitchCarriesTheRecordingWithoutSending(released: Bool) async {
    let root = testSession(id: "ses_root", title: "Root")
    let child = testSession(id: "ses_child", title: "Child", updatedAt: .distantPast, parentID: root.id)
    var state = makeState(session: root, draft: "Root typed")
    state.familySessions = [root, child]
    state.familyDrafts[child.id] = .init(text: "Child typed")
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in}
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("A recording carried across a family switch must not send")
      }
      $0.openCodeClient.getSession = { _, id in id == child.id ? child : root }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    feed.yield("the failing")
    await store.receive(.dictationUpdated("the failing"))
    if released {
      await store.send(.micPressReleased) { $0.dictationPhase = .finishing(send: .steer) }
    }
    await store.send(.familyPicked(child.id))
    #expect(store.state.session == child)
    #expect(store.state.familyDrafts[root.id]?.text == "Root typed")
    #expect(store.state.dictationHold?.isLocked == true)
    #expect(store.state.dictationHold?.text == "Child typed the failing")
    if released {
      #expect(store.state.dictationPhase == .finishing(send: nil))
    } else {
      await store.send(.micPressReleased)
      #expect(store.state.dictationPhase == .recording, "lifting after the switch sends nothing")
      await store.send(.dictationInsertTapped)
    }
    feed.yield("the failing test")
    feed.finish()
    await store.receive(\.dictationStopped)
    #expect(store.state.dictationPhase == .idle)
    #expect(store.state.draft == "Child typed the failing test")
    await store.skipInFlightEffects()
  }

  /// A message let go to send whose last words are still landing while the
  /// next recording runs goes out only while the user is here to see it, in
  /// the session it was sent in. Leaving the app, Stop on the Live Activity,
  /// or a switch to a subagent leaves its words as a draft instead.
  @Test(arguments: ["background", "activityStop", "familySwitch"])
  func aFinalizingMessageNeverSendsUnseen(path: String) async {
    let root = testSession(id: "ses_root", title: "Root")
    let child = testSession(id: "ses_child", title: "Child", updatedAt: .distantPast, parentID: root.id)
    var state = makeState(session: root)
    state.familySessions = [root, child]
    let (firstWords, first) = AsyncThrowingStream<String, Error>.makeStream()
    let (secondWords, _) = AsyncThrowingStream<String, Error>.makeStream()
    let streams = LockIsolated([firstWords, secondWords])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.dictation.start = { _ in streams.withValue { $0.removeFirst() } }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("A finalizing message must not send unseen (\(path))")
      }
      $0.openCodeClient.getSession = { _, id in id == child.id ? child : root }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    first.yield("first message")
    await store.receive(.dictationUpdated("first message"))
    await store.send(.micPressReleased) { $0.dictationPhase = .finishing(send: .steer) }
    await store.send(.micPressBegan)
    await store.receive(.dictationReady)
    #expect(store.state.sendingDictation?.sessionID == root.id)

    switch path {
    case "background":
      await store.send(.sceneActiveChanged(false))
      await store.send(.sceneEnteredBackground)
    case "activityStop":
      await store.send(.dictationStopRequested)
    default:
      await store.send(.familyPicked(child.id))
    }
    first.yield("first message, all of it")
    first.finish()
    await store.receive(.dictationStopped(errorMessage: nil, recording: 0))
    #expect(store.state.sendingDictation == nil)
    if path == "familySwitch" {
      #expect(store.state.familyDrafts[root.id]?.text == "first message, all of it")
      #expect(store.state.draft == "")
    } else {
      #expect(store.state.draft == "first message, all of it")
    }
    await store.skipInFlightEffects()
  }

  /// A live call or recording carries the screen's identity to another
  /// session, so the previous session's loops stop when this one's task
  /// starts, and its family response, still in flight, is ignored.
  @Test
  func aCarriedScreenStopsThePreviousSessionsWork() async {
    let previous = testSession(id: "ses_previous", title: "Previous")
    let current = testSession(id: "ses_current", title: "Current")
    var state = makeState(session: current)
    state.initialTranscriptRequestIsExternal = true
    state.inheritsLiveWork = true
    let familyCancelled = LockIsolated(false)
    let (gate, open) = AsyncStream<Void>.makeStream()
    defer { open.finish() }
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.sessionFamily = { _, _ throws(OpenCodeClientError) in
        await withTaskCancellationHandler {
          for await _ in gate {}
        } onCancel: {
          familyCancelled.setValue(true)
        }
        throw OpenCodeClientError(message: "cancelled")
      }
      $0.openCodeClient.runningShells = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Stands in for the previous session's refresh, still running under this identity.
    await store.send(.familyRefreshRequested)
    await store.send(.task) { $0.inheritsLiveWork = false }
    for _ in 0..<100 where !familyCancelled.value { await Task.yield() }
    #expect(familyCancelled.value)

    await store.send(.familyResponse(.success(.init(sessions: [previous], activeSessionIDs: [previous.id]))))
    #expect(store.state.familySessions == [current])
    #expect(store.state.activeFamilySessionIDs.isEmpty)
    // Nothing of the previous session's is left running.
    await store.finish()
  }

  /// Try Again on a failed call takes the mic: the words heard so far wait
  /// in the draft instead of being discarded.
  @Test
  func tryAgainOnACallCardKeepsTheWords() async {
    @Shared(.voiceServerChoice) var voiceServer
    $voiceServer.withLock { $0 = .phone }
    defer { $voiceServer.withLock { $0 = .automatic } }
    var state = makeState(draft: "Check")
    var voice = VoiceFeature.State(server: testServer, session: testSession())
    voice.phase = .failed("Couldn’t connect")
    state.voice = voice
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("Starting a call must not send a recording")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.micPressBegan)
    await store.receive(.dictationReady)
    feed.yield("the failing test")
    await store.receive(.dictationUpdated("the failing test"))
    await store.send(.voice(.presented(.start)))
    #expect(store.state.dictationPhase == .idle)
    #expect(store.state.draft == "Check the failing test")
    await store.skipInFlightEffects()
  }
}
