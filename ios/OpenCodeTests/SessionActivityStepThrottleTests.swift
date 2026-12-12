import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A working run's steps reach ActivityKit at most once per interval;
/// everything else goes at once.
@MainActor
struct SessionActivityStepThrottleTests {
  typealias Content = SessionActivityAttributes.ContentState

  private let attributes = SessionActivityAttributes(serverKey: "0123456789ab", sessionID: "ses_run")
  private let start = Content(title: "Fix login", phase: .working, startedAt: Date(timeIntervalSince1970: 1))

  private func step(_ name: String) -> Content {
    var content = start
    content.step = name
    return content
  }

  private func settled(_ phase: Content.Phase) -> Content {
    var content = start
    content.phase = phase
    content.preview = phase == .done ? "Fixed it." : nil
    return content
  }

  private func makeThrottle(_ clock: TestClock<Duration>, _ sent: LockIsolated<[Content?]>) -> SessionActivityStepThrottle {
    SessionActivityStepThrottle(clock: clock) { content, _ in sent.withValue { $0.append(content) } }
  }

  /// Lets the interval's task run once the clock has moved.
  private func settle(_ sent: LockIsolated<[Content?]>, count: Int) async {
    for _ in 0..<200 where sent.value.count < count { await Task.yield() }
  }

  @Test
  func twentyQuickStepsReachTheActivityTwiceAndDoneGoesAtOnce() async {
    let clock = TestClock()
    let sent = LockIsolated<[Content?]>([])
    let throttle = makeThrottle(clock, sent)
    await throttle.update(start, attributes)
    let steps = (0..<20).map { ["Thinking", "Read", "Grep", "Glob"][$0 % 4] + " \($0)" }
    for name in steps { await throttle.update(step(name), attributes) }
    #expect(sent.value == [start])

    await clock.advance(by: SessionActivityStepThrottle.interval)
    await settle(sent, count: 2)
    #expect(sent.value == [start, step("Glob 19")])

    // Done doesn't wait for the interval the last step opened.
    await throttle.update(settled(.done), attributes)
    #expect(sent.value == [start, step("Glob 19"), settled(.done)])
    await clock.advance(by: SessionActivityStepThrottle.interval * 2)
    await settle(sent, count: 4)
    #expect(sent.value.count == 3)
  }

  @Test
  func needsInputFailedAndAnEndTakeAHeldStepsPlace() async {
    let clock = TestClock()
    let sent = LockIsolated<[Content?]>([])
    let throttle = makeThrottle(clock, sent)
    await throttle.update(start, attributes)
    await throttle.update(step("Read"), attributes)
    await throttle.update(settled(.needsInput), attributes)
    #expect(sent.value == [start, settled(.needsInput)])

    // Answered: working again goes at once; its next step waits.
    await throttle.update(step("Edit"), attributes)
    await throttle.update(step("Bash"), attributes)
    #expect(sent.value == [start, settled(.needsInput), step("Edit")])
    await throttle.update(settled(.failed), attributes)
    await throttle.update(nil, nil)
    #expect(sent.value == [start, settled(.needsInput), step("Edit"), settled(.failed), nil])

    await clock.advance(by: SessionActivityStepThrottle.interval * 2)
    await settle(sent, count: 6)
    #expect(sent.value.count == 5)
  }

  @Test
  func leavingSendsAHeldStepAtOnce() async {
    let clock = TestClock()
    let sent = LockIsolated<[Content?]>([])
    let throttle = makeThrottle(clock, sent)
    await throttle.update(start, attributes)
    await throttle.update(step("Read"), attributes)
    #expect(sent.value == [start])
    await throttle.flush()
    #expect(sent.value == [start, step("Read")])
    // Nothing held, nothing more.
    await throttle.flush()
    #expect(sent.value.count == 2)
  }

  @Test
  func anotherRunsStartIsNeverHeld() async {
    let clock = TestClock()
    let sent = LockIsolated<[Content?]>([])
    let throttle = makeThrottle(clock, sent)
    await throttle.update(start, attributes)
    let other = SessionActivityAttributes(serverKey: "0123456789ab", sessionID: "ses_next")
    await throttle.update(step("Read"), other)
    #expect(sent.value == [start, step("Read")])
  }
}
