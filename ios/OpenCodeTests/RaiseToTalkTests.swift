import AVFoundation
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

@MainActor
struct RaiseToTalkTests {
  let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  let session = OpenCodeSession(id: "ses_ear", title: "Ear", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)

  @Test func raisingStartsACallAtTheEarAndNeverEndsOne() async {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.$voiceModeEnabled.withLock { $0 = true }
    state.$openAIAPIKey.withLock { $0 = "sk-test" }
    defer {
      state.$voiceModeEnabled.withLock { $0 = false }
      state.$openAIAPIKey.withLock { $0 = nil }
    }
    let routes = LockIsolated<[Bool]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.voiceCall.setAtEar = { atEar in routes.withValue { $0.append(atEar) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.raisedToEar)
    await store.receive(\.voiceTapped)
    await store.receive(\.atEarChanged)
    await store.receive(\.voice)
    #expect(store.state.voice != nil)
    #expect(store.state.voice?.isAtEar == true)

    // Raised again mid-call: still the same call.
    await store.send(.raisedToEar)
    #expect(store.state.voice != nil)

    // Lowered: the call stays and moves to the speaker.
    await store.send(.atEarChanged(false))
    await store.receive(\.voice)
    #expect(store.state.voice?.isAtEar == false)
    await store.skipInFlightEffects()
    #expect(routes.value.last == false)
  }

  /// Lifting the phone toward the face while dictating (held, locked, or
  /// finalizing to send) starts no call, and the recording carries on.
  @Test func raisingWhileDictatingDoesNothingAndTheRecordingCarriesOn() async {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.$voiceModeEnabled.withLock { $0 = true }
    state.$openAIAPIKey.withLock { $0 = "sk-test" }
    defer {
      state.$voiceModeEnabled.withLock { $0 = false }
      state.$openAIAPIKey.withLock { $0 = nil }
    }
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let cancels = LockIsolated(0)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.dictation.start = { _ in transcripts }
      // Its last words never land, so it stays finalizing.
      $0.dictation.stop = { _ in }
      $0.dictation.cancel = { _ in cancels.withValue { $0 += 1 } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    await store.receive(\.dictationReady)
    await store.send(.raisedToEar)
    await store.send(.atEarChanged(true))
    #expect(store.state.voice == nil)
    #expect(store.state.dictationPhase == .recording)

    feed.yield("hello")
    await store.receive(\.dictationUpdated)
    #expect(store.state.dictationHold?.text == "hello")

    // Locked, hands-free: still nothing.
    await store.send(.micPressLocked)
    await store.send(.raisedToEar)
    #expect(store.state.voice == nil)
    #expect(store.state.dictationPhase == .recording)

    // Let go to send, last words still finalizing: still nothing.
    await store.send(.dictationSendTapped) {
      $0.dictationPhase = .finishing(send: .steer)
    }
    await store.send(.raisedToEar)
    #expect(store.state.voice == nil)
    #expect(store.state.isFinishingDictation)

    await store.skipInFlightEffects()
    #expect(cancels.value == 0, "The raise never cancelled the recording")
  }

  /// Every live phase blocks a raise (preparing too, before any words), as
  /// does an earlier recording still finalizing to send; then the grace.
  @Test func dictationBlocksARaiseInEveryLivePhaseAndForTheGrace() {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    let ended = Date(timeIntervalSince1970: 1_000)
    #expect(!state.dictationBlocksRaise(at: ended))
    let phases: [SessionFeature.State.DictationPhase] = [.preparing, .recording, .finishing(send: nil), .finishing(send: .steer)]
    for phase in phases {
      state.dictationPhase = phase
      #expect(state.dictationBlocksRaise(at: ended), "\(phase)")
    }
    state.dictationPhase = .idle
    state.sendingDictation = .init(recording: 0, draft: .init(), delivery: .steer, sessionID: session.id)
    #expect(state.dictationBlocksRaise(at: ended))
    state.sendingDictation = nil
    state.dictationEndedAt = ended
    #expect(state.dictationBlocksRaise(at: ended.addingTimeInterval(SessionFeature.State.raiseToTalkGrace - 0.1)))
    #expect(!state.dictationBlocksRaise(at: ended.addingTimeInterval(SessionFeature.State.raiseToTalkGrace)))
  }

  /// Once a recording ends, a raise within the grace (lifting the phone to
  /// read the words) still starts nothing; after it, the gesture works.
  @Test func raisingAfterDictationEndsStartsACallOnceTheGracePasses() async {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.$voiceModeEnabled.withLock { $0 = true }
    state.$openAIAPIKey.withLock { $0 = "sk-test" }
    defer {
      state.$voiceModeEnabled.withLock { $0 = false }
      state.$openAIAPIKey.withLock { $0 = nil }
    }
    let now = LockIsolated(Date(timeIntervalSince1970: 1_000))
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.date = DateGenerator { now.value }
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        feed.yield("read this back")
        feed.finish()
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Tapped dictation, stopped into the draft.
    await store.send(.micTapped)
    await store.receive(\.dictationReady)
    await store.send(.micTapped)
    await store.receive(\.dictationUpdated)
    await store.receive(\.dictationStopped)
    #expect(store.state.dictationPhase == .idle)
    #expect(store.state.draft == "read this back")
    #expect(store.state.dictationEndedAt == now.value)

    now.withValue { $0.addTimeInterval(SessionFeature.State.raiseToTalkGrace - 0.5) }
    await store.send(.raisedToEar)
    #expect(store.state.voice == nil)

    now.withValue { $0.addTimeInterval(0.5) }
    await store.send(.raisedToEar)
    await store.receive(\.voiceTapped)
    await store.receive(\.atEarChanged)
    await store.receive(\.voice)
    #expect(store.state.voice?.isAtEar == true)
    #expect(store.state.draft == "read this back")
    await store.skipInFlightEffects()
  }

  @Test func withoutVoiceARaiseDoesNothing() async {
    let state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.$voiceModeEnabled.withLock { $0 = false }
    let store = TestStore(initialState: state) { SessionFeature() }
    await store.send(.raisedToEar)
    #expect(store.state.voice == nil)
  }

  /// A call started mid-run (the drawer's Call button sends `voiceTapped`)
  /// leaves the run going.
  @Test func aCallMidRunDoesNotStopTheRun() async {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.isExternallyActive = true
    state.$voiceModeEnabled.withLock { $0 = true }
    state.$openAIAPIKey.withLock { $0 = "sk-test" }
    defer {
      state.$voiceModeEnabled.withLock { $0 = false }
      state.$openAIAPIKey.withLock { $0 = nil }
    }
    let interrupts = LockIsolated(0)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.interrupt = { _, _ in interrupts.withValue { $0 += 1 }; return true }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.voiceTapped)
    #expect(store.state.voice?.target.sessionID == "ses_ear")
    #expect(store.state.voice?.replyWatch.activeSessionIDs.contains("ses_ear") == true, "The call knows the session is working")
    #expect(store.state.isRunning)
    #expect(!store.state.isInterrupting)
    await store.skipInFlightEffects()
    #expect(interrupts.value == 0)
  }

  @Test func tappingStopStillStops() async {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.isExternallyActive = true
    state.$voiceModeEnabled.withLock { $0 = true }
    state.$openAIAPIKey.withLock { $0 = "sk-test" }
    defer {
      state.$voiceModeEnabled.withLock { $0 = false }
      state.$openAIAPIKey.withLock { $0 = nil }
    }
    let interrupts = LockIsolated(0)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.interrupt = { _, _ in interrupts.withValue { $0 += 1 }; return true }
      $0.continuousClock = TestClock()
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped) { $0.isInterrupting = true }
    await store.receive(\.interruptAcknowledged)
    #expect(interrupts.value == 1)
    #expect(store.state.voice == nil)
    await store.skipInFlightEffects()
  }

  @Test func onlyAHeldUpPhoneCountsAsRaised() {
    // At the ear: upright, tilted ~60°, or held to the ear while lying on your side.
    #expect(RaiseToEarDetector.isHeldUp(gravity: (x: -0.2, y: -0.9, z: -0.3)))
    #expect(RaiseToEarDetector.isHeldUp(gravity: (x: -0.75, y: -0.5, z: -0.3)))
    #expect(RaiseToEarDetector.isHeldUp(gravity: (x: -0.8, y: -0.4, z: -0.3)))
    #expect(RaiseToEarDetector.isHeldUp(gravity: (x: -0.85, y: -0.25, z: -0.2)))
    // Flat on a table, face up or face down.
    #expect(!RaiseToEarDetector.isHeldUp(gravity: (x: 0.05, y: -0.1, z: -0.99)))
    #expect(!RaiseToEarDetector.isHeldUp(gravity: (x: 0.0, y: 0.1, z: 0.98)))
    // Upside down in a hand or tilted into a pocket with top pointing down.
    #expect(!RaiseToEarDetector.isHeldUp(gravity: (x: 0.1, y: 0.9, z: -0.2)))
    #expect(!RaiseToEarDetector.isHeldUp(gravity: (x: 0.65, y: 0.65, z: -0.2)))
    #expect(!RaiseToEarDetector.isHeldUp(gravity: (x: -0.8, y: 0.1, z: -0.3)))
  }

  @Test func aHandOverTheSensorWhileReadingIsNoRaise() {
    // Reading, screen tipped back 45–60°: held up, but not at an ear.
    let reading = [(x: 0.0, y: -0.7, z: -0.7), (x: 0.1, y: -0.6, z: -0.78), (x: 0.0, y: -0.75, z: -0.6)]
    for gravity in reading {
      #expect(!RaiseToEarDetector.isAtEarPosture(gravity: gravity))
    }
    #expect(RaiseToEarDetector.isHeldUp(gravity: (x: 0.0, y: -0.75, z: -0.6)), "Still held up, so a call at the ear stays there")
    // At the ear, every posture the raise accepted before still counts.
    let ear = [(x: -0.2, y: -0.9, z: -0.3), (x: -0.75, y: -0.5, z: -0.3), (x: -0.8, y: -0.4, z: -0.3), (x: -0.85, y: -0.25, z: -0.2)]
    for gravity in ear {
      #expect(RaiseToEarDetector.isAtEarPosture(gravity: gravity))
    }
  }

  @Test func readingTiltStartsNoCallButALiveCallStillMovesToTheReceiver() async {
    let reading: RaiseToEarDetector.Gravity = (x: 0, y: -0.7, z: -0.7)
    for live in [false, true] {
      let clock = TestClock()
      let events = LockIsolated<[EarRoute]>([])
      let detector = RaiseToEarDetector(clock: clock, gravity: { reading }, onNote: { _ in })
      detector.start(
        onRaise: { events.withValue { $0.append(.raise) }; return live },
        onNear: { near in events.withValue { $0.append(.near(near)) } },
        callIsLive: { live }
      )
      detector.proximityChanged(near: true)
      await clock.advance(by: RaiseToEarDetector.dwell)
      #expect(events.value == (live ? [.near(true), .raise] : []), live ? "A live call goes to the receiver" : "No call starts")
      detector.stop()
    }
  }

  @Test func aBriefCoverIsNoRaise() async {
    // A finger crossing the sensor for 400 ms (over the old 350 ms dwell).
    let (detector, events, clock) = listen(heldUp: true)
    detector.proximityChanged(near: true)
    await clock.advance(by: .milliseconds(400))
    detector.proximityChanged(near: false)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(events.value.isEmpty)
    #expect(RaiseToEarDetector.dwell >= .milliseconds(600))
    detector.stop()
  }

  @Test func pocketingPhoneDoesNotTriggerRaise() async {
    let gravity = LockIsolated((x: 0.65, y: 0.65, z: -0.2))
    let (detector, events, _, clock) = listenWithNotes(
      isHeldUp: { RaiseToEarDetector.isHeldUp(gravity: gravity.value) }
    )
    // Covered while upside-down/tilted in a pocket, then jostled upright before dwell ends.
    detector.proximityChanged(near: true)
    await clock.advance(by: .milliseconds(150))
    gravity.setValue((x: -0.2, y: -0.9, z: -0.3))
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(events.value.isEmpty)

    // Covered while upright in hand, then inverted into a pocket before dwell ends.
    detector.proximityChanged(near: false)
    gravity.setValue((x: -0.2, y: -0.9, z: -0.3))
    detector.proximityChanged(near: true)
    await clock.advance(by: .milliseconds(150))
    gravity.setValue((x: 0.65, y: 0.65, z: -0.2))
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(events.value.isEmpty)
    detector.stop()
  }

  @Test func midCallHeadTiltDoesNotDropEarRouting() async {
    let gravity = LockIsolated((x: -0.2, y: -0.9, z: -0.3))
    let (detector, events, notes, clock) = listenWithNotes(
      isHeldUp: { RaiseToEarDetector.isHeldUp(gravity: gravity.value) }
    )
    detector.proximityChanged(near: true)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(events.value == [.near(true), .raise])

    // Head tilts ~60° (gravity.y ≈ -0.5) and side-lying (gravity.y ≈ -0.25) while proximity flickers clear.
    gravity.setValue((x: -0.75, y: -0.5, z: -0.3))
    detector.proximityChanged(near: false)
    await clock.advance(by: RaiseToEarDetector.lowerDwell + .milliseconds(200))
    #expect(events.value == [.near(true), .raise])
    gravity.setValue((x: -0.85, y: -0.25, z: -0.2))
    await clock.advance(by: .milliseconds(200))
    #expect(events.value == [.near(true), .raise])
    #expect(notes.value.isEmpty)

    // Lowering the phone flat drops ear routing on the next motion poll.
    gravity.setValue((x: 0.05, y: -0.1, z: -0.99))
    await clock.advance(by: RaiseToEarDetector.motionPoll)
    #expect(events.value == [.near(true), .raise, .near(false)])
    detector.stop()
  }

  @Test func coveredAndHeldUpReportsAtEarThenRaises() async {
    let (detector, events, clock) = listen(heldUp: true)
    detector.proximityChanged(near: true)
    #expect(events.value.isEmpty)
    await clock.advance(by: RaiseToEarDetector.dwell - .milliseconds(1))
    #expect(events.value.isEmpty)
    await clock.advance(by: .milliseconds(1))
    #expect(events.value == [.near(true), .raise])
    detector.stop()
  }

  @Test func coveredAndFlatReportsNothing() async {
    let (detector, events, clock) = listen(heldUp: false)
    detector.proximityChanged(near: true)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(events.value.isEmpty)
    detector.stop()
  }

  @Test func uncoveringBeforeTheDwellReportsNothing() async {
    let (detector, events, clock) = listen(heldUp: true)
    detector.proximityChanged(near: true)
    await clock.advance(by: .milliseconds(200))
    detector.proximityChanged(near: false)
    #expect(events.value.isEmpty)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(events.value.isEmpty)
    detector.stop()
  }

  @Test func quickUncoverAndRecoverAtTheEarKeepsTheEar() async {
    let heldUp = LockIsolated(true)
    let (detector, events, notes, clock) = listenWithNotes( isHeldUp: { heldUp.value })
    detector.proximityChanged(near: true)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(events.value == [.near(true), .raise])

    // A brief proximity flicker at the ear (< 0.8 s) even while lowering does not switch to speaker.
    heldUp.setValue(false)
    detector.proximityChanged(near: false)
    await clock.advance(by: RaiseToEarDetector.lowerDwell - .milliseconds(100))
    #expect(events.value == [.near(true), .raise])

    // Re-covering within the window cancels the lower and logs it.
    heldUp.setValue(true)
    detector.proximityChanged(near: true)
    #expect(events.value == [.near(true), .raise])
    #expect(notes.value == ["Cancelled lower (proximity re-covered at ear)"])

    await clock.advance(by: RaiseToEarDetector.lowerDwell)
    #expect(events.value == [.near(true), .raise])
    detector.stop()
  }

  @Test func sustainedUncoverWhileHeldUpStaysAtTheEarUntilLowered() async {
    let heldUp = LockIsolated(true)
    let (detector, events, notes, clock) = listenWithNotes(isHeldUp: { heldUp.value })
    detector.proximityChanged(near: true)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(events.value == [.near(true), .raise])

    // Proximity clears for over 0.8 s, but the phone is still held up at the ear.
    detector.proximityChanged(near: false)
    await clock.advance(by: RaiseToEarDetector.lowerDwell + .milliseconds(400))
    #expect(events.value == [.near(true), .raise])
    #expect(notes.value.isEmpty)

    // Once the phone is no longer held up, it reports lowered.
    heldUp.setValue(false)
    await clock.advance(by: RaiseToEarDetector.motionPoll)
    #expect(events.value == [.near(true), .raise, .near(false)])
    #expect(notes.value == ["Debounced lower (800 ms clear, phone lowered)"])
    detector.stop()
  }

  @Test func sustainedUncoverAndNotHeldUpLowersAfterLowerDwell() async {
    let heldUp = LockIsolated(true)
    let (detector, events, notes, clock) = listenWithNotes(isHeldUp: { heldUp.value })
    detector.proximityChanged(near: true)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(events.value == [.near(true), .raise])

    heldUp.setValue(false)
    detector.proximityChanged(near: false)
    await clock.advance(by: RaiseToEarDetector.lowerDwell - .milliseconds(1))
    #expect(events.value == [.near(true), .raise])
    await clock.advance(by: .milliseconds(1))
    #expect(events.value == [.near(true), .raise, .near(false)])
    #expect(notes.value == ["Debounced lower (800 ms clear, phone lowered)"])
    detector.stop()
  }

  @Test func noMotionDataLowersAfterLowerDwell() async {
    let clock = TestClock()
    let events = LockIsolated<[EarRoute]>([])
    let notes = LockIsolated<[String]>([])
    // `isHeldUp: nil` and no CMMotionManager samples: raising trusts proximity,
    // and lowering uses proximity alone (`lowerDwell` only) without spinning.
    let detector = RaiseToEarDetector(
      clock: clock,
      isHeldUp: nil,
      onNote: { note in notes.withValue { $0.append(note) } }
    )
    detector.start(
      onRaise: {
        events.withValue { $0.append(.raise) }
        return true
      },
      onNear: { near in events.withValue { $0.append(.near(near)) } }
    )

    detector.proximityChanged(near: true)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(events.value == [.near(true), .raise])

    detector.proximityChanged(near: false)
    await clock.advance(by: RaiseToEarDetector.lowerDwell - .milliseconds(1))
    #expect(events.value == [.near(true), .raise])
    await clock.advance(by: .milliseconds(1))
    #expect(events.value == [.near(true), .raise, .near(false)])
    #expect(notes.value == ["Debounced lower (800 ms clear, phone lowered)"])
    detector.stop()
  }

  /// A raise no call took (refused while dictating) leaves the phone off the
  /// ear: lowering reports nothing, and raising again counts at once rather
  /// than waiting out the lower dwell.
  @Test func aRefusedRaiseDoesNotLeaveThePhoneAtTheEar() async {
    let takes = LockIsolated(false)
    let (detector, events, _, clock) = listenWithNotes(isHeldUp: { true }, takesRaise: { takes.value })
    detector.proximityChanged(near: true)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(events.value == [.near(true), .raise])
    #expect(!detector.isAtEar)

    detector.proximityChanged(near: false)
    await clock.advance(by: .milliseconds(100))
    takes.setValue(true)
    detector.proximityChanged(near: true)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(events.value == [.near(true), .raise, .near(true), .raise])
    #expect(detector.isAtEar)
    detector.stop()
  }

  @Test func heldUpForeverLowersByTheCap() async {
    let (detector, events, notes, clock) = listenWithNotes(isHeldUp: { true })
    detector.proximityChanged(near: true)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(events.value == [.near(true), .raise])

    // Uncovered while held up forever: lowers once `lowerCap` (2.5 s) is reached.
    detector.proximityChanged(near: false)
    await clock.advance(by: RaiseToEarDetector.lowerCap - RaiseToEarDetector.motionPoll)
    #expect(events.value == [.near(true), .raise])
    await clock.advance(by: RaiseToEarDetector.motionPoll)
    #expect(events.value == [.near(true), .raise, .near(false)])
    #expect(notes.value == ["Debounced lower (2500 ms clear cap reached)"])
    detector.stop()
  }

  @Test func releasingDetectorWithoutStopDoesNotLeak() async {
    let clock = TestClock()
    weak var weakDetector: RaiseToEarDetector?
    do {
      let detector = RaiseToEarDetector(clock: clock, isHeldUp: { true })
      weakDetector = detector
      detector.proximityChanged(near: true)
      await clock.advance(by: RaiseToEarDetector.dwell)
      detector.proximityChanged(near: false)
      await clock.advance(by: RaiseToEarDetector.lowerDwell + RaiseToEarDetector.motionPoll)
    }
    #expect(weakDetector == nil)
  }

  @Test func stoppingAtTheEarLeavesTheEarpiece() async {
    let (detector, events, clock) = listen(heldUp: true)
    detector.proximityChanged(near: true)
    await clock.advance(by: RaiseToEarDetector.dwell)
    detector.stop()
    #expect(events.value == [.near(true), .raise, .near(false)])
  }

  @Test func stoppingBeforeTheDwellReportsNothing() async {
    let (detector, events, clock) = listen(heldUp: true)
    detector.proximityChanged(near: true)
    await clock.advance(by: .milliseconds(200))
    detector.stop()
    #expect(events.value.isEmpty)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(events.value.isEmpty)
  }

  @Test func raiseStartedCallConfiguresReceiverBeforeAnyPlayback() async throws {
    let fake = FakeVoiceAudioSession(outputPorts: [.builtInReceiver])
    let notes = LockIsolated<[String]>([])
    let clock = TestClock()
    let engine = VoiceAudioEngine(
      atEar: true,
      demo: false,
      clock: clock,
      session: fake,
      note: { _, text in notes.withValue { $0.append(text) } }
    )
    let audio = try await engine.start()
    await audio.enqueue(Data([1, 2, 3, 4]), "item-1")

    #expect(fake.events == [
      .setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .mixWithOthers]),
      .setActive(true),
      .overrideOutputAudioPort(.none),
      .playbackStarted,
      .playbackEnqueued(bytes: 4),
    ])
    #expect(!fake.events.contains(.overrideOutputAudioPort(.speaker)))
    #expect(notes.value.first?.hasPrefix("At the ear: earpiece · ") == true)
    await audio.stop()

    // Manual start (call button): same stable category, explicit speaker override before playback.
    let manualFake = FakeVoiceAudioSession(outputPorts: [.builtInReceiver])
    let manualEngine = VoiceAudioEngine(atEar: false, demo: false, clock: clock, session: manualFake)
    let manualAudio = try await manualEngine.start()
    #expect(manualFake.events == [
      .setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .mixWithOthers]),
      .setActive(true),
      .overrideOutputAudioPort(.speaker),
      .playbackStarted,
    ])
    await manualAudio.stop()
  }

}
