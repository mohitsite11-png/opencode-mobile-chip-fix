import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct VoiceScreenRequestTests {
  private let connection = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
  private var call: ClientToolCall {
    ClientToolCall(connection: connection, id: .number(1), tool: .voiceRequestScreen, sessionID: "ses_voice", reason: "To check the layout.")
  }
  private let capture = VoiceScreenshotClient.Capture(
    jpeg: Data([0xFF, 0xD8]),
    screen: "Session",
    appearance: .init(style: "dark", dynamicType: "L")
  )

  private func makeStore(
    _ clock: TestClock<Duration>,
    replies: LockIsolated<[ClientToolResult]>,
    haptics: LockIsolated<[String]>,
    delivers: Bool = true,
    capture: @escaping @Sendable () async -> Result<VoiceScreenshotClient.Capture, VoiceScreenshotClient.Failure> = { .failure(.noWindow) }
  ) -> TestStoreOf<VoiceScreenRequestFeature> {
    TestStore(initialState: VoiceScreenRequestFeature.State()) { VoiceScreenRequestFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.haptics = .recording(haptics)
      $0.clientTools.reply = { _, result in
        replies.withValue { $0.append(result) }
        return delivers
      }
      $0.voiceScreenshot.captureShared = capture
    }
  }

  @Test func shareCapturesAfterTheCardLeavesAndReturnsTheImage() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let captures = LockIsolated(0)
    let shot = capture
    let store = makeStore(clock, replies: replies, haptics: haptics) {
      captures.withValue { $0 += 1 }
      return .success(shot)
    }

    await store.send(.requested(call)) { $0.pending = call }
    await store.send(.shareTapped) {
      $0.pending = nil
      $0.capturing = call
    }
    #expect(haptics.value == ["confirm"])
    // The card is gone before the picture is taken.
    await clock.advance(by: .milliseconds(349))
    #expect(captures.value == 0)
    await clock.advance(by: .milliseconds(1))
    await store.receive(.captured(call, .success(shot))) { $0.capturing = nil }
    // The minute's timer went with the card.
    await clock.advance(by: .seconds(60))
    await store.finish()

    #expect(captures.value == 1)
    #expect(replies.value == [ClientToolResult(content: [
      .text("The user shared the OpenCode iOS app's screen; screen: Session; dark mode."),
      .jpeg(Data([0xFF, 0xD8])),
    ])])
  }

  @Test func notNowRefusesWithoutCapturing() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let store = makeStore(clock, replies: replies, haptics: haptics) {
      Issue.record("Not Now must never capture")
      return .failure(.noWindow)
    }

    await store.send(.requested(call)) { $0.pending = call }
    await store.send(.notNowTapped) { $0.pending = nil }
    await clock.advance(by: .seconds(60))
    await store.finish()

    #expect(haptics.value == ["cancel"])
    #expect(replies.value == [.failure(VoiceScreenRequestFeature.Refusal.declined)])
  }

  @Test func noAnswerWithinAMinuteTimesOut() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let store = makeStore(clock, replies: replies, haptics: haptics)

    await store.send(.requested(call)) { $0.pending = call }
    await clock.advance(by: .seconds(59))
    #expect(replies.value.isEmpty)
    await clock.advance(by: .seconds(1))
    await store.receive(.timedOut) { $0.pending = nil }
    // A late tap on a card that's gone does nothing.
    await store.send(.shareTapped)
    await store.finish()

    #expect(haptics.value.isEmpty)
    #expect(replies.value == [.failure(VoiceScreenRequestFeature.Refusal.timedOut)])
  }

  @Test func theCallEndingCancelsTheRequest() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let store = makeStore(clock, replies: replies, haptics: haptics)

    await store.send(.requested(call)) { $0.pending = call }
    await store.send(.callEnded) { $0.pending = nil }
    await clock.advance(by: .seconds(60))
    await store.finish()

    #expect(replies.value == [.failure(VoiceScreenRequestFeature.Refusal.callEnded)])
  }

  @Test func aSecondRequestWhileOneIsUpIsRefused() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let store = makeStore(clock, replies: replies, haptics: haptics)
    var second = call
    second.id = .number(2)

    await store.send(.requested(call)) { $0.pending = call }
    await store.send(.requested(second))
    #expect(replies.value == [.failure(VoiceScreenRequestFeature.Refusal.busy)])
    await store.send(.callEnded) { $0.pending = nil }
    await store.finish()
  }

  @Test func aRefusedCaptureSaysWhyWithoutAnImage() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let store = makeStore(clock, replies: replies, haptics: haptics) { .failure(.credentials) }

    await store.send(.requested(call)) { $0.pending = call }
    await store.send(.shareTapped) {
      $0.pending = nil
      $0.capturing = call
    }
    await clock.advance(by: VoiceScreenRequestFeature.settle)
    await store.receive(.captured(call, .failure(.credentials))) { $0.capturing = nil }
    await store.finish()

    #expect(replies.value == [.failure(VoiceScreenRequestFeature.Refusal.failed(.credentials))])
  }
}

extension VoiceScreenRequestTests {
  @Test func theSocketClosingTakesTheCardWithoutAReply() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let store = makeStore(clock, replies: replies, haptics: haptics)

    await store.send(.requested(call)) { $0.pending = call }
    // Another socket's going leaves it.
    await store.send(.connectionClosed(UUID()))
    await store.send(.connectionClosed(connection)) { $0.pending = nil }
    await clock.advance(by: .seconds(60))
    await store.finish()

    // The client refused it as the socket closed.
    #expect(replies.value.isEmpty)
  }

  @Test func theSocketClosingDuringTheSettleNeverCaptures() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let store = makeStore(clock, replies: replies, haptics: haptics) {
      Issue.record("A dropped request must never capture")
      return .failure(.noWindow)
    }

    await store.send(.requested(call)) { $0.pending = call }
    await store.send(.shareTapped) {
      $0.pending = nil
      $0.capturing = call
    }
    await store.send(.connectionClosed(connection)) { $0.capturing = nil }
    await clock.advance(by: .seconds(1))
    await store.finish()

    // Its one answer, which the closed socket's client finds already refused.
    #expect(replies.value == [.failure(VoiceScreenRequestFeature.Refusal.callEnded)])
  }

  @Test func aCaptureWhoseReplyFoundNoSocketIsNotNoted() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let haptics = LockIsolated<[String]>([])
    let shot = capture
    let store = makeStore(clock, replies: replies, haptics: haptics, delivers: false) { .success(shot) }

    await store.send(.requested(call)) { $0.pending = call }
    await store.send(.shareTapped) {
      $0.pending = nil
      $0.capturing = call
    }
    await clock.advance(by: VoiceScreenRequestFeature.settle)
    await store.receive(.captured(call, .success(shot))) { $0.capturing = nil }
    await store.finish()
    #expect(replies.value.count == 1)
  }

  @Test func tearingTheCallDownDuringTheSettleStillAnswers() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let store = TestStore(initialState: ScreenRequestHost.State(request: .init())) { ScreenRequestHost() } withDependencies: {
      $0.continuousClock = clock
      $0.haptics = .recording(LockIsolated([]))
      $0.clientTools.reply = { _, result in
        replies.withValue { $0.append(result) }
        return true
      }
      $0.voiceScreenshot.captureShared = {
        Issue.record("A torn-down call must never capture")
        return .failure(.noWindow)
      }
    }

    await store.send(.request(.presented(.requested(call)))) { $0.request?.pending = self.call }
    await store.send(.request(.presented(.shareTapped))) {
      $0.request?.pending = nil
      $0.request?.capturing = self.call
    }
    await store.send(.request(.dismiss)) { $0.request = nil }
    await clock.advance(by: .seconds(1))
    await store.finish()
    #expect(replies.value == [.failure(VoiceScreenRequestFeature.Refusal.callEnded)])
  }
}

/// The call's place in the session: presented, so dismissing it cancels its
/// effects as the session's `voice` does.
@Reducer
struct ScreenRequestHost {
  @ObservableState
  struct State: Equatable {
    @Presents var request: VoiceScreenRequestFeature.State?
  }

  enum Action: Equatable {
    case request(PresentationAction<VoiceScreenRequestFeature.Action>)
  }

  var body: some Reducer<State, Action> {
    Reduce { _, _ in .none }
      .ifLet(\.$request, action: \.request) { VoiceScreenRequestFeature() }
  }
}

extension VoiceFeatureTests {
  private var screenCall: ClientToolCall {
    ClientToolCall(connection: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!, id: .number(1), tool: .voiceRequestScreen, sessionID: "ses_voice")
  }

  /// A live call asserted exhaustively from here on.
  func startExhaustiveCall(
    configure: @escaping (inout DependencyValues) -> Void
  ) async -> (store: TestStoreOf<VoiceFeature>, continuation: AsyncThrowingStream<VoiceCallEvent, any Error>.Continuation) {
    let (store, continuation) = await startLiveCall(configure: configure)
    await store.skipReceivedActions(strict: false)
    store.exhaustivity = .on
    return (store, continuation)
  }

  /// Hanging up saves the (empty) transcript as well.
  func hangUp(_ store: TestStoreOf<VoiceFeature>, _ more: @escaping (inout VoiceFeature.State) -> Void = { _ in }) async {
    let key = "\(server.id):\(session.id)"
    await store.send(.endTapped) {
      $0.phase = .ended
      $0.$transcripts.withLock { $0[key] = VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: 0), tail: [], log: []) }
      more(&$0)
    }
  }

  @Test func endingTheCallRefusesItsScreenRequest() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let (store, _) = await startExhaustiveCall {
      $0.continuousClock = clock
      $0.clientTools.reply = { _, result in
        replies.withValue { $0.append(result) }
        return true
      }
    }
    await store.send(.floatingStage(.requested(.card))) { $0.floatingStage.stage = .card }

    await store.send(.screenRequest(.requested(screenCall))) {
      $0.screenRequest.pending = self.screenCall
      // The floating call's card would cover the request, and stays an orb.
      $0.floatingStage.stage = .orb
      $0.floatingStage.isHeld = true
    }
    await store.send(.floatingStage(.orbTapped))
    await store.send(.floatingStage(.requested(.full)))

    // Hung up from the background or the Live Activity: settled in the
    // same pass, so the reply leaves before the app's socket can close.
    await hangUp(store) {
      $0.screenRequest.pending = nil
      $0.floatingStage.isHeld = false
    }
    await store.receive(\.delegate.ended)
    await store.finish()
    #expect(replies.value == [.failure(VoiceScreenRequestFeature.Refusal.callEnded)])
  }

  @Test func theCallsSocketClosingClearsTheCard() async {
    let clock = TestClock()
    let (store, _) = await startExhaustiveCall {
      $0.continuousClock = clock
      $0.haptics = .recording(LockIsolated([]))
      $0.clientTools.reply = { _, _ in
        Issue.record("The client refuses a closed socket's calls")
        return false
      }
    }
    await store.send(.screenRequest(.requested(screenCall))) {
      $0.screenRequest.pending = self.screenCall
      $0.floatingStage.isHeld = true
    }
    await store.send(.screenRequest(.connectionClosed(screenCall.connection))) {
      $0.screenRequest.pending = nil
      $0.floatingStage.isHeld = false
    }
    await hangUp(store)
    await store.receive(\.delegate.ended)
    await store.finish()
  }

  @Test func sharingSendsThePictureOnlyToTheAgent() async {
    let clock = TestClock()
    let replies = LockIsolated<[ClientToolResult]>([])
    let shot = VoiceScreenshotClient.Capture(jpeg: Data([0xFF]), screen: nil, appearance: nil)
    let (store, _) = await startExhaustiveCall {
      $0.continuousClock = clock
      $0.clientTools.reply = { _, result in
        replies.withValue { $0.append(result) }
        return true
      }
      $0.voiceScreenshot.captureShared = { .success(shot) }
    }

    await store.send(.screenRequest(.requested(screenCall))) {
      $0.screenRequest.pending = self.screenCall
      $0.floatingStage.isHeld = true
    }
    await store.send(.screenRequest(.shareTapped)) {
      $0.screenRequest.pending = nil
      $0.screenRequest.capturing = self.screenCall
      $0.floatingStage.isHeld = false
    }
    await clock.advance(by: VoiceScreenRequestFeature.settle)
    await store.receive(\.screenRequest.captured) { $0.screenRequest.capturing = nil }
    #expect(replies.value.count == 1)
    #expect(replies.value.first?.content.contains(.jpeg(Data([0xFF]))) == true)
    await hangUp(store)
    await store.receive(\.delegate.ended)
    await store.finish()
  }
}
