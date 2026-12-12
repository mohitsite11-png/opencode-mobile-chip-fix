import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

struct DictationLiveActivityTests {
  typealias Content = DictationActivityAttributes.ContentState

  private let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
  private let first = OpenCodeSession(id: "ses_first", title: "First", projectID: "p", directory: "/work", updatedAt: Date(timeIntervalSince1970: 2_000))
  private let second = OpenCodeSession(id: "ses_second", title: "Second", projectID: "p", directory: "/work", updatedAt: Date(timeIntervalSince1970: 1_000))
  private let t0 = Date(timeIntervalSince1970: 3_000)

  private func home() -> HomeFeature.State {
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [first, second], activeSessionIDs: []))
    state.transcriptCache[first.id] = []
    state.transcriptCache[second.id] = []
    state.sessionDetail = state.makeDetail(for: first, cachedItems: [])
    return state
  }

  /// A held mic shows nothing; locked, the recording gets its activity,
  /// which follows it to another session and ends the moment Stop is
  /// tapped on it. Stop leaves the words in the draft, unsent.
  @Test
  func aHandsFreeRecordingShowsItsActivityUntilStop() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: home()) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("Stop on the activity must not send")
      }
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        feed.yield("the words")
        feed.finish()
      }
      $0.dictationLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDetail(.presented(.micPressBegan)))
    await store.receive(.sessionDetail(.presented(.dictationReady)))
    for _ in 0..<20 { await Task.yield() }
    #expect(pushes.value.isEmpty, "a held mic goes out with its press")

    await store.send(.sessionDetail(.presented(.micPressLocked)))
    await store.send(.sessionTapped(second.id))
    feed.yield("the")
    await store.receive(\.sessionDetail.presented.dictationUpdated)

    await store.send(.dictationCommand(.stop))
    await store.receive(.sessionDetail(.presented(.dictationStopRequested)))
    await store.receive(\.sessionDetail.presented.dictationStopped)
    for _ in 0..<100 where pushes.value.count < 3 { await Task.yield() }

    #expect(pushes.value == [
      Content(title: "First", startedAt: t0),
      Content(title: "Second", startedAt: t0),
      nil,
    ])
    #expect(store.state.dictationActivity == nil)
    #expect(store.state.sessionDetail?.session == second)
    #expect(store.state.sessionDetail?.draft == "the words")
    #expect(store.state.sessionDetail?.items.isEmpty == true)
    await store.skipInFlightEffects()
  }

  /// A Stop that no recording receives (the app relaunched) ends the activity.
  @Test
  func aStopWithNoRecordingEndsTheActivity() async {
    var state = home()
    state.dictationActivity = Content(title: "First", startedAt: t0)
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = t0
      $0.dictationLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.dictationCommand(.stop))
    await store.finish()
    #expect(pushes.value == [nil])
    #expect(store.state.dictationActivity == nil)
  }

  /// Only a live recording that's hands-free shows: not while the mic is
  /// still preparing, and not during a call, but a call card left after one
  /// failed or dropped doesn't count as a call.
  @Test
  func onlyALiveHandsFreeRecordingOutsideACallShows() {
    var detail = SessionFeature.State(server: server, session: first)
    detail.dictationPhase = .preparing
    #expect(DictationLiveActivity.recording(in: detail) == nil)
    detail.dictationPhase = .recording
    #expect(DictationLiveActivity.recording(in: detail) == .init(title: "First", serverID: server.id))
    detail.dictationHold = .init(text: "")
    #expect(DictationLiveActivity.recording(in: detail) == nil)
    detail.dictationHold?.isLocked = true
    #expect(DictationLiveActivity.recording(in: detail) != nil)
    var call = VoiceFeature.State(server: server, session: first)
    call.phase = .live
    detail.voice = call
    #expect(DictationLiveActivity.recording(in: detail) == nil)
    detail.voice?.phase = .dropped
    #expect(DictationLiveActivity.recording(in: detail) != nil)
  }

  /// A message from the first session still finalizing when the screen moves
  /// on is never sent into the next one: its words wait in the first
  /// session's composer, and the recording that followed carries on.
  @Test
  func aFinalizingMessageStaysWithItsSessionAcrossASwitch() async {
    let (firstWords, firstFeed) = AsyncThrowingStream<String, Error>.makeStream()
    let (secondWords, _) = AsyncThrowingStream<String, Error>.makeStream()
    let streams = LockIsolated([firstWords, secondWords])
    let store = TestStore(initialState: home()) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("A message from another session must not send here")
      }
      $0.dictation.start = { _ in streams.withValue { $0.removeFirst() } }
      $0.dictation.stop = { _ in}
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDetail(.presented(.micPressBegan)))
    await store.receive(.sessionDetail(.presented(.dictationReady)))
    firstFeed.yield("first message")
    await store.receive(.sessionDetail(.presented(.dictationUpdated("first message"))))
    await store.send(.sessionDetail(.presented(.micPressReleased)))
    await store.send(.sessionDetail(.presented(.micPressBegan)))
    await store.receive(.sessionDetail(.presented(.dictationReady)))

    await store.send(.sessionTapped(second.id))
    #expect(store.state.sessionDetail?.session == second)
    firstFeed.yield("first message, all of it")
    firstFeed.finish()
    await store.receive(.sessionDetail(.presented(.dictationStopped(errorMessage: nil, recording: 0))))
    await store.receive(.sessionDetail(.presented(.delegate(.keepDraft(.session(first.id), SharedComposerDraft(text: "first message, all of it"))))))
    #expect(store.state.sharedDrafts[.session(first.id)]?.text == "first message, all of it")
    #expect(store.state.sessionDetail?.isDictating == true)

    // Back in the first session, the words are in its composer.
    await store.send(.sessionTapped(first.id))
    #expect(store.state.sessionDetail?.draft == "first message, all of it")
    #expect(store.state.sessionDetail?.isDictating == true)
    await store.skipInFlightEffects()
  }

  @Test
  func theStopIntentSendsItsCommand() async throws {
    var commands = DictationCommands.shared.stream().makeAsyncIterator()
    _ = try await StopDictationIntent().perform()
    #expect(await commands.next() == .stop)
  }

  @Test
  func dictationFeatureReducesHoldArmingLockingAndFinishExhaustively() async {
    let stoppedPress = LockIsolated<Int?>(nil)
    var initial = DictationFeature.State(phase: .preparing, press: 7)
    initial.hold = .init(text: "hello")
    let store = TestStore(initialState: initial) {
      DictationFeature()
    } withDependencies: {
      $0.dictation.stop = { press in stoppedPress.setValue(press) }
    }

    await store.send(.ready) {
      $0.phase = .recording
    }
    await store.send(.micPressArmed(.lock)) {
      $0.hold?.armed = .lock
    }
    await store.send(.micPressLocked) {
      $0.hold?.isLocked = true
      $0.hold?.armed = nil
    }
    await store.send(.sendTapped) {
      $0.phase = .finishing(send: .steer)
    }
    #expect(stoppedPress.value == 7)
  }
}
