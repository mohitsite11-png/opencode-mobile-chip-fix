import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Catch Up closing itself after its last card, and the drawer row's
/// All Caught Up moment (`CatchUpFinish.swift`).
@MainActor
struct CatchUpFinishTests {
  func store(
    _ state: CatchUpFeature.State,
    clock: TestClock<Duration>,
    log: LockIsolated<[String]>
  ) -> TestStoreOf<CatchUpFeature> {
    TestStore(initialState: state) { CatchUpFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.haptics = .recording(log)
    }
  }

  @Test
  func finishingShowsTheRowAllCaughtUpThenRests() async {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let stack = CatchUpFeature.Stack(queue: [], returnSessionID: "read")
    let store = store(.init(stack: stack), clock: clock, log: log)
    let timeline = CatchUpFinishTimeline.current(reducedMotion: false)

    await store.send(.finished(reducedMotion: false)) {
      $0.stack = nil
      $0.exitingStack = stack
      $0.justFinished = true
      $0.finishes = 1
    }
    await clock.advance(by: .seconds(timeline.checkTime / 2))
    #expect(log.value.isEmpty, "the check hasn't started yet")
    await clock.advance(by: .seconds(timeline.checkTime))
    await store.receive(\.finishChecked)
    #expect(log.value == ["success"], "one success as the 0 becomes a check")
    await clock.advance(by: .seconds(timeline.restEnd))
    await store.receive(\.finishRested) {
      $0.justFinished = false
    }
    #expect(log.value == ["success"])
  }

  @Test
  func reduceMotionChecksSoonerWithTheCalmFallback() async {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let stack = CatchUpFeature.Stack(queue: [])
    let store = store(.init(stack: stack), clock: clock, log: log)
    let calm = CatchUpFinishTimeline.current(reducedMotion: true)
    let full = CatchUpFinishTimeline.current(reducedMotion: false)
    #expect(calm.checkTime < full.checkTime)

    await store.send(.finished(reducedMotion: true)) {
      $0.stack = nil
      $0.exitingStack = stack
      $0.justFinished = true
      $0.finishes = 1
    }
    await clock.advance(by: .seconds(calm.checkTime))
    await store.receive(\.finishChecked)
    #expect(log.value == ["success"])
    await clock.advance(by: .seconds(calm.restEnd - calm.checkTime))
    await store.receive(\.finishRested) {
      $0.justFinished = false
    }

    // Fades only: no travel, blur, or sweep at any moment.
    for u in stride(from: -0.5, through: calm.settlesAt, by: 0.05) {
      let frame = calm.frame(at: u)
      #expect(frame.oldTitleOffset == 0 && frame.newTitleOffset == 0)
      #expect(frame.oldTitleBlur == 0 && frame.newTitleBlur == 0 && frame.countBlur == 0)
      #expect(frame.sweepOpacity == 0 && frame.tint == 0)
    }
    let settled = calm.frame(at: calm.settlesAt)
    #expect(settled.countOpacity == 0 && settled.checkOpacity == 1 && settled.newTitleOpacity == 1)
  }

  @Test
  func leavingEarlyNeverFinishes() async {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let stack = CatchUpFeature.Stack(queue: ["a", "b"])
    let store = store(.init(stack: stack), clock: clock, log: log)

    // A card arrived before the close: Catch Up stays open on it.
    await store.send(.finished(reducedMotion: false))
    // Back with cards left.
    await store.send(.exitTapped) {
      $0.stack = nil
      $0.exitingStack = stack
    }
    await clock.run()
    #expect(log.value.isEmpty)
  }

  @Test
  func catchingUpAgainEndsTheMomentAtOnce() async {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let stack = CatchUpFeature.Stack(queue: [])
    let store = store(.init(stack: stack), clock: clock, log: log)

    await store.send(.finished(reducedMotion: false)) {
      $0.stack = nil
      $0.exitingStack = stack
      $0.justFinished = true
      $0.finishes = 1
    }
    await store.send(.tapped) {
      $0.justFinished = false
    }
    await clock.run()
    #expect(log.value.isEmpty)
  }

  @Test
  func workArrivingMidSuccessEndsItWithoutTheHaptic() async {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let stack = CatchUpFeature.Stack(queue: [])
    let store = store(.init(stack: stack), clock: clock, log: log)
    let timeline = CatchUpFinishTimeline.current(reducedMotion: false)

    await store.send(.finished(reducedMotion: false)) {
      $0.stack = nil
      $0.exitingStack = stack
      $0.justFinished = true
      $0.finishes = 1
    }
    await clock.advance(by: .seconds(timeline.checkTime / 2))
    await store.send(.workArrived) {
      $0.justFinished = false
    }
    // Cancelled: no check, no rest, and a second arrival is a no-op.
    await clock.advance(by: .seconds(timeline.restEnd * 2))
    await store.send(.workArrived)
    #expect(log.value.isEmpty)
  }

  @Test
  func workArrivingAfterTheCheckStillCancelsTheRest() async {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let stack = CatchUpFeature.Stack(queue: [])
    let store = store(.init(stack: stack), clock: clock, log: log)
    let timeline = CatchUpFinishTimeline.current(reducedMotion: false)

    await store.send(.finished(reducedMotion: false)) {
      $0.stack = nil
      $0.exitingStack = stack
      $0.justFinished = true
      $0.finishes = 1
    }
    await clock.advance(by: .seconds(timeline.checkTime))
    await store.receive(\.finishChecked)
    #expect(log.value == ["success"])
    await store.send(.workArrived) {
      $0.justFinished = false
    }
    await clock.advance(by: .seconds(timeline.restEnd * 2))
    #expect(log.value == ["success"])
  }

  @Test
  func theFrameRollsTheCountThenDrawsTheCheckAndSweepsOnce() {
    let timeline = CatchUpFinishTimeline.current(reducedMotion: false)
    let before = timeline.frame(at: -0.01)
    #expect(!before.showsZero && before.oldTitleOpacity == 1 && before.newTitleOpacity == 0 && before.checkTrim == 0)
    let landed = timeline.frame(at: 0)
    #expect(landed.showsZero && landed.countOpacity == 1, "the count rolls to 0 as the row lands")
    let settled = timeline.frame(at: timeline.settlesAt)
    #expect(settled.countOpacity == 0)
    #expect(settled.checkTrim > 0.99 && settled.newTitleOpacity == 1 && settled.oldTitleOpacity == 0)
    #expect(settled.sweepOpacity < 0.001)
    let peak = timeline.frame(at: timeline.checkDelay + timeline.glowDelay + timeline.glowDuration / 2)
    #expect(abs(peak.sweepOpacity - timeline.glowOpacity) < 0.001)
    #expect(timeline.restEnd > timeline.settlesAt)
  }

  /// Never wait for the exit: the check lands, and the glow starts, while
  /// Catch Up is still closing (`returnToDrawer`'s 0.45 s), so it reads as
  /// one motion; only the slower shimmer runs on past it.
  @Test
  func theCheckAndGlowPlayWhileCatchUpCloses() {
    let closing = 0.45
    let full = CatchUpFinishTimeline.current(reducedMotion: false)
    let calm = CatchUpFinishTimeline.current(reducedMotion: true)
    #expect(full.checkTime + full.glowDelay < closing)
    #expect(calm.checkTime < closing)
    #expect(full.settlesAt < 1.8)
  }
}

/// The same moment through `HomeFeature`: only a finished stack with
/// nothing left to catch up on celebrates, and either way Catch Up hands
/// back to the drawer.
@MainActor
struct CatchUpFinishHomeTests {
  let fixtures = CatchUpTests()

  /// The finish the drawer list hands its Catch Up row.
  func finish(_ state: HomeFeature.State) -> Int? {
    let inputs = DrawerListInputs(
      selectedSessionID: nil, reducedMotion: false, increasedContrast: false,
      isDrawerVisible: true, customBottom: false, hardBottomEdge: false, topGap: 0, bottomGap: 0,
      style: DrawerListStyle()
    )
    return DrawerListModel.build(
      state: state, inputs: inputs, liftedID: nil, catchUpMounted: true, whatsNewMounted: false
    ).shortcuts.catchUpFinish
  }

  func finishedStore(
    lastDisposition: HomeFeature.CatchUpDisposition,
    log: LockIsolated<[String]>,
    clock: TestClock<Duration>
  ) async -> TestStoreOf<HomeFeature> {
    var state = fixtures.home()
    state.attentionSessionIDs = []
    let store = fixtures.store(state)
    store.dependencies.openCodeClient.homeAttention = { _, _, _ in [] }
    store.dependencies.haptics = .recording(log)
    await store.send(.catchUpTapped)
    await store.send(.catchUpCardDismissed(sessionID: "newer", .markRead))
    await store.send(.catchUpCardDismissed(sessionID: "older", lastDisposition))
    await store.finish()
    store.dependencies.continuousClock = clock
    #expect(store.state.catchUp?.queue == [])
    return store
  }

  @Test
  func theLastCardReadClosesCatchUpAllCaughtUp() async {
    let log = LockIsolated<[String]>([])
    let clock = TestClock()
    let store = await finishedStore(lastDisposition: .markRead, log: log, clock: clock)

    let timeline = CatchUpFinishTimeline.current(reducedMotion: false)
    await store.send(.catchUpFinished(reducedMotion: false))
    #expect(store.state.catchUp == nil)
    #expect(store.state.isDrawerOpen, "back to the drawer it was opened from")
    #expect(store.state.sessionDetail?.session?.id == "read")
    #expect(store.state.catchUpState.justFinished)
    await clock.advance(by: .seconds(timeline.checkTime))
    await store.receive(\.catchUp.finishChecked)
    #expect(log.value == ["success"])
    await clock.advance(by: .seconds(timeline.restEnd))
    await store.receive(\.catchUp.finishRested)
    #expect(!store.state.catchUpState.justFinished)
  }

  @Test
  func theLastCardKeptUnreadClosesCatchUpWithoutCelebrating() async {
    let log = LockIsolated<[String]>([])
    let clock = TestClock()
    let store = await finishedStore(lastDisposition: .keepUnread, log: log, clock: clock)

    let timeline = CatchUpFinishTimeline.current(reducedMotion: false)
    await store.send(.catchUpFinished(reducedMotion: false))
    #expect(store.state.catchUp == nil)
    #expect(store.state.isDrawerOpen)
    #expect(!store.state.catchUpState.justFinished)
    await clock.advance(by: .seconds(timeline.checkTime))
    await store.receive(\.catchUp.finishChecked)
    await clock.advance(by: .seconds(timeline.restEnd))
    await store.receive(\.catchUp.finishRested)
    #expect(log.value.isEmpty)
  }

  @Test
  func unreadArrivingMidSuccessEndsItAndClearingItNeverReplays() async {
    let log = LockIsolated<[String]>([])
    let clock = TestClock()
    let store = await finishedStore(lastDisposition: .markRead, log: log, clock: clock)
    let timeline = CatchUpFinishTimeline.current(reducedMotion: false)

    await store.send(.catchUpFinished(reducedMotion: false))
    #expect(store.state.catchUpState.justFinished)
    #expect(finish(store.state) == 1)
    await clock.advance(by: .seconds(timeline.checkTime / 2))

    // Waiting work lands on "older" before the check.
    await store.send(.attentionRefreshed(["older"]))
    await store.receive(\.catchUp.workArrived)
    #expect(!store.state.catchUpState.justFinished)
    #expect(finish(store.state) == nil)

    // Answered elsewhere: nothing to catch up on, but no second finish.
    await store.send(.attentionRefreshed([]))
    #expect(store.state.catchUpSessions.isEmpty)
    #expect(!store.state.catchUpState.justFinished)
    #expect(store.state.catchUpState.finishes == 1)
    #expect(finish(store.state) == nil)
    await clock.advance(by: .seconds(timeline.restEnd * 2))
    await store.finish()
    #expect(log.value.isEmpty, "no .success once the finish ended")
  }

  @Test
  func aFailedMarkAllReceiptDuringTheFinishEndsItWithoutSuccess() async {
    let log = LockIsolated<[String]>([])
    let clock = TestClock()
    let timeline = CatchUpFinishTimeline.current(reducedMotion: false)
    // Everything read, "older" by a Mark All whose receipt is still in flight,
    // and Catch Up's last card just gone.
    var state = fixtures.home()
    state.attentionSessionIDs = []
    for index in state.sessions.indices where ["older", "newer"].contains(state.sessions[index].id) {
      state.sessions[index].viewedMilliseconds = 2_000
    }
    let backup = HomeFeature.ReadBackup(
      idle: 2_000, viewedMilliseconds: 1_000, locallyViewedMilliseconds: nil, readDate: nil, wasManuallyUnread: false
    )
    state.catchUpState.markAllReceipts = ["older": backup]
    state.catchUp = CatchUpFeature.Stack(queue: [], returnSessionID: "read")
    let store = fixtures.store(state)
    store.dependencies.haptics = .recording(log)
    store.dependencies.continuousClock = clock
    #expect(store.state.catchUpSessions.isEmpty)

    await store.send(.catchUpFinished(reducedMotion: false))
    #expect(store.state.catchUpState.justFinished)
    #expect(store.state.catchUpState.finishes == 1)
    await clock.advance(by: .seconds(timeline.checkTime / 2))

    // The receipt fails: "older" is unread again, which ends the finish.
    store.exhaustivity = .on
    await store.send(.catchUp(.markAllReceiptResponse(sessionID: "older", idle: 2_000, succeeded: false))) {
      $0.catchUpState.markAllReceipts = [:]
      $0.sessions[$0.sessions.firstIndex { $0.id == "older" }!].viewedMilliseconds = 1_000
    }
    await store.receive(\.catchUp.workArrived) {
      $0.catchUpState.justFinished = false
    }
    #expect(store.state.catchUpSessions.map(\.id) == ["older"])
    #expect(finish(store.state) == nil)

    // The timer was cancelled: no check, no rest, no `.success`.
    await clock.advance(by: .seconds(timeline.restEnd * 2))
    await store.finish()
    #expect(log.value.isEmpty)
  }

  @Test
  func backAfterTheLastCardDoesNotCelebrate() async {
    let log = LockIsolated<[String]>([])
    let clock = TestClock()
    let store = await finishedStore(lastDisposition: .markRead, log: log, clock: clock)

    await store.send(.catchUpExitTapped)
    #expect(store.state.catchUp == nil)
    #expect(!store.state.catchUpState.justFinished)
    await store.send(.catchUpFinished(reducedMotion: false))
    #expect(!store.state.catchUpState.justFinished, "a close already handled is ignored")
    await clock.run()
    await store.finish()
    #expect(log.value.isEmpty)
  }
}
