import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
extension SessionFeatureTests {
  @Test
  func stopRetriesWithBackoffUntilTheServerTakesIt() async {
    let clock = TestClock()
    let attempts = LockIsolated(0)
    let store = TestStore(initialState: makeState(isRunning: true)) {
      SessionFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.interrupt = { (_, _) throws(OpenCodeClientError) in
        let attempt = attempts.withValue { $0 += 1; return $0 }
        if attempt < 3 { throw OpenCodeClientError(message: "The server returned HTTP 503.", statusCode: 503) }
        return true
      }
      $0.openCodeClient.isSessionActive = { _, _ in true }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped) { $0.isInterrupting = true }
    #expect(await eventually { attempts.value == 1 })
    await settleEffects()
    // The shared request policy: half to all of 1 s, then of 2 s.
    await clock.advance(by: .milliseconds(499))
    await settleEffects()
    #expect(attempts.value == 1)
    await clock.advance(by: .milliseconds(501))
    #expect(await eventually { attempts.value == 2 })
    // The second try went between 0.5 and 1 s, so the third goes between
    // 1.5 and 3 s.
    await settleEffects()
    await clock.advance(by: .milliseconds(499))
    await settleEffects()
    #expect(attempts.value == 2)
    await clock.advance(by: .milliseconds(2001))
    await store.receive(.interruptAcknowledged(sessionID: "ses_1", generation: 1, interrupted: true))
    #expect(attempts.value == 3)
    #expect(store.state.isInterrupting, "Stopping… until the run ends")
    await store.skipInFlightEffects()
  }

  @Test
  func stopThatIsntTakenAtAllComesBackAtOnce() async {
    let store = TestStore(initialState: makeState(isRunning: true)) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.interrupt = { (_, _) throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "The server returned HTTP 404.", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.interruptTapped) { $0.isInterrupting = true }
    await store.receive(.interruptFailed(sessionID: "ses_1", generation: 1)) { $0.isInterrupting = false }
    #expect(store.state.items.last == .info(id: "info-00000000-0000-0000-0000-000000000000", text: "Couldn’t stop session"))
  }

  /// The stream misses the run's end: reading the session settles it, and
  /// Working leaves in the same action as Stopping… does.
  @Test
  func stopSettlesByReadingTheSessionWhenTheStreamMissesTheEnd() async {
    let clock = TestClock()
    let reads = LockIsolated(0)
    let session = testSession()
    let store = TestStore(initialState: makeState(session: session, isRunning: true)) {
      SessionFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.interrupt = { _, _ in true }
      $0.openCodeClient.isSessionActive = { _, _ in reads.withValue { $0 += 1; return $0 } < 2 }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped) { $0.isInterrupting = true }
    await store.receive(.interruptAcknowledged(sessionID: "ses_1", generation: 1, interrupted: true))
    await settleEffects()
    await clock.advance(by: .seconds(1))
    #expect(await eventually { reads.value == 1 })
    #expect(store.state.isInterrupting, "Still running at the first read")
    await settleEffects()
    await clock.advance(by: .seconds(2))
    await store.receive(.runStateRead(sessionID: "ses_1", generation: 1, isActive: false)) {
      $0.isInterrupting = false
      $0.isExternallyActive = false
    }
    #expect(!store.state.isRunning)
    #expect(store.state.workingRun.finale == nil, "Stopped: the line leaves at once")
    await store.receive(.externalRunStateChanged(isRunning: false))
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func stopThatNeverEndsTheRunComesBackAfterItsReads() async {
    let clock = TestClock()
    let store = TestStore(initialState: makeState(isRunning: true)) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = clock
      $0.openCodeClient.interrupt = { _, _ in true }
      $0.openCodeClient.isSessionActive = { _, _ in true }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped) { $0.isInterrupting = true }
    await store.receive(.interruptAcknowledged(sessionID: "ses_1", generation: 1, interrupted: true))
    for delay in [1, 2, 4] {
      await settleEffects()
      await clock.advance(by: .seconds(delay))
    }
    await settleEffects()
    await clock.advance(by: .seconds(7))
    await settleEffects()
    #expect(store.state.isInterrupting, "Still within its reads")
    await clock.advance(by: .seconds(1))
    await store.receive(.interruptFailed(sessionID: "ses_1", generation: 1)) { $0.isInterrupting = false }
    #expect(store.state.items.last == .info(id: "info-00000000-0000-0000-0000-000000000000", text: "Couldn’t stop session"))
    #expect(store.state.isRunning)
  }

  /// Steer, then Stop: the server runs the steering message next (resume),
  /// so Working carries on into its run and the message is delivered.
  @Test
  func steerThenStopRunsTheSteerNext() async {
    let session = testSession()
    let earlier = OpenCodeTranscriptItem.userText(id: "msg_earlier", text: "Check the build")
    let steer = OpenCodeTranscriptItem.userText(id: "msg_steer", text: "Use staging")
    var state = makeState(session: session, cachedItems: [earlier], isRunning: true)
    state.isAwaitingReply = true
    state.queuedInputs = [.init(id: "msg_steer", text: "Use staging", delivery: .steer)]
    state.promptStates["msg_steer"] = .init(requestEpoch: 1, admission: .admitted)
    let transcript = LockIsolated([earlier, OpenCodeTranscriptItem.info(id: "msg_reply-error", text: OpenCodeClient.stoppedRunText)])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.openCodeClient.interrupt = { _, _ in true }
      $0.openCodeClient.isSessionActive = { _, _ in true }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in transcript.value }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped) { $0.isInterrupting = true }
    #expect(store.state.queuedInputs.map(\.id) == ["msg_steer"], "The steering message stays: it isn't stopped with the run")
    #expect(store.state.failedSends.isEmpty)
    await store.receive(.interruptAcknowledged(sessionID: "ses_1", generation: 1, interrupted: true))
    // `execution.interrupted`: the steering message keeps Working up.
    await store.send(.externalRunStateChanged(isRunning: false)) {
      $0.isExternallyActive = false
      $0.isInterrupting = false
    }
    #expect(store.state.isRunning)
    #expect(store.state.workingRun.finale == nil)
    // `execution.started` for the next run, which takes it.
    transcript.setValue([earlier, .info(id: "msg_reply-error", text: OpenCodeClient.stoppedRunText), steer])
    await store.send(.externalRunStateChanged(isRunning: true)) { $0.isExternallyActive = true }
    await store.send(.promptEchoResponse(sessionID: session.id, messageID: "msg_steer", requestEpoch: 1, items: [steer]))
    #expect(store.state.queuedInputs.isEmpty, "Delivered")
    #expect(store.state.isRunning)
    #expect(!store.state.isInterrupting)
    await store.skipInFlightEffects(strict: false)
  }

  /// A running session with a steering message from here waiting in the inbox.
  func steeringState(session: OpenCodeSession? = nil, externallyActive: Bool = true) -> SessionFeature.State {
    var state = makeState(session: session, isRunning: externallyActive)
    state.isAwaitingReply = true
    state.queuedInputs = [.init(id: "msg_steer", text: "Use staging", delivery: .steer)]
    state.promptStates["msg_steer"] = .init(requestEpoch: 1, admission: .admitted)
    return state
  }

  /// Stop's first try landed but its answer was lost, and the server already
  /// runs the steering message: the retry must not interrupt that run.
  @Test
  func aLostStopAnswerNeverInterruptsTheResumedSteer() async {
    let interrupts = LockIsolated(0)
    let store = TestStore(initialState: steeringState()) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.interrupt = { (_, _) throws(OpenCodeClientError) in
        interrupts.withValue { $0 += 1 }
        throw OpenCodeClientError.unreachable(.interrupted)
      }
      // The steering message's run: active, and it left the inbox.
      $0.openCodeClient.isSessionActive = { _, _ in true }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.getSession = { _, _ in testSession() }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped) { $0.isInterrupting = true }
    await store.receive(.interruptResumed(sessionID: "ses_1", generation: 1)) { $0.isInterrupting = false }
    #expect(interrupts.value == 1, "Never a second interrupt into the resumed run")
    #expect(store.state.isRunning)
    await store.skipInFlightEffects(strict: false)
  }

  /// The answer was lost and the inbox can't be read: Stop can't tell the
  /// resumed run from the old one, so it never sends a second interrupt.
  @Test
  func aFailedInboxReadNeverSendsASecondInterrupt() async {
    let interrupts = LockIsolated(0)
    let store = TestStore(initialState: steeringState()) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.interrupt = { (_, _) throws(OpenCodeClientError) in
        interrupts.withValue { $0 += 1 }
        throw OpenCodeClientError.unreachable(.interrupted)
      }
      $0.openCodeClient.isSessionActive = { _, _ in true }
      $0.openCodeClient.pendingInputs = { (_, _) throws(OpenCodeClientError) in throw OpenCodeClientError.unreachable(.notSent) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped) { $0.isInterrupting = true }
    await store.receive(.interruptFailed(sessionID: "ses_1", generation: 1)) { $0.isInterrupting = false }
    #expect(interrupts.value == 1, "No blind second interrupt")
    await store.skipInFlightEffects(strict: false)
  }

  /// The answer was lost but the run ended: the retry settles instead.
  @Test
  func aLostStopAnswerForARunThatEndedSettlesWithoutRetrying() async {
    let interrupts = LockIsolated(0)
    let store = TestStore(initialState: makeState(isRunning: true)) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.interrupt = { (_, _) throws(OpenCodeClientError) in
        interrupts.withValue { $0 += 1 }
        throw OpenCodeClientError.unreachable(.interrupted)
      }
      $0.openCodeClient.isSessionActive = { _, _ in false }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.getSession = { _, _ in testSession() }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped)
    await store.receive(.runStateRead(sessionID: "ses_1", generation: 1, isActive: false)) {
      $0.isInterrupting = false
      $0.isExternallyActive = false
    }
    #expect(interrupts.value == 1)
    #expect(!store.state.isRunning)
    await store.skipInFlightEffects(strict: false)
  }

  /// A run starts while Stop waits to try again: Stop is about the run
  /// before it, so it stops trying and never interrupts the new one.
  @Test
  func aRunThatStartsDuringStopsBackoffIsNeverInterrupted() async {
    let clock = TestClock()
    let interrupts = LockIsolated(0)
    var state = makeState()
    state.isAwaitingReply = true
    let session = testSession()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.interrupt = { (_, _) throws(OpenCodeClientError) in
        interrupts.withValue { $0 += 1 }
        throw OpenCodeClientError(message: "The server returned HTTP 503.", statusCode: 503)
      }
      $0.openCodeClient.isSessionActive = { _, _ in true }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped) { $0.isInterrupting = true }
    #expect(await eventually { interrupts.value == 1 })
    await settleEffects()
    // `execution.started`
    await store.send(.externalRunStateChanged(isRunning: true)) {
      $0.isExternallyActive = true
      $0.isInterrupting = false
      $0.runWorkGeneration = 2
    }
    await clock.advance(by: .seconds(30))
    await settleEffects()
    #expect(interrupts.value == 1)
    #expect(store.state.isRunning)
    await store.skipInFlightEffects(strict: false)
  }

  /// The steering message is delivered while Stop is still reading: Stop is
  /// over at once, and its later reads change nothing.
  @Test
  func aDeliveredSteerEndsStopAndItsReadsDoNothing() async {
    let clock = TestClock()
    let session = testSession()
    let store = TestStore(initialState: steeringState(session: session)) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = clock
      $0.openCodeClient.interrupt = { _, _ in true }
      $0.openCodeClient.isSessionActive = { _, _ in true }
      $0.openCodeClient.pendingInputs = { _, _ in [.init(id: "msg_steer", text: "Use staging", delivery: .steer)] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped)
    await store.receive(.interruptAcknowledged(sessionID: session.id, generation: 1, interrupted: true))
    await store.send(.promptEchoResponse(sessionID: session.id, messageID: "msg_steer", requestEpoch: 1,
                                         items: [.userText(id: "msg_steer", text: "Use staging")])) {
      $0.isInterrupting = false
      $0.runWorkGeneration = 2
    }
    await clock.advance(by: .seconds(20))
    await settleEffects()
    #expect(!store.state.items.contains { if case let .info(_, text) = $0 { text == SessionFeature.stopFailedText } else { false } },
            "No “Couldn’t stop session” for a Stop that took")
    await store.skipInFlightEffects(strict: false)
  }

  /// A send right after a run's end: the read the end scheduled is about the
  /// run before, and never lets the new send's Working go.
  @Test
  func aSendSupersedesTheRunEndCheck() async {
    let clock = TestClock()
    let reads = LockIsolated(0)
    let session = testSession()
    let state = steeringState(session: session)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = clock
      $0.sessionTimers.runEndCheck = true
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.isSessionActive = { _, _ in reads.withValue { $0 += 1 }; return false }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.externalRunStateChanged(isRunning: false))
    await settleEffects()
    await store.send(\.binding.draft, "Then check the widget")
    await store.send(.sendTapped)
    await settleEffects()
    await clock.advance(by: .seconds(3))
    await settleEffects()
    #expect(reads.value == 0, "The end's read was cancelled")
    #expect(store.state.isRunning, "The send's Working stays")
    await store.skipInFlightEffects(strict: false)
  }

  /// A send while Stop waits to try again: Stop stops trying.
  @Test
  func aSendDuringStopsBackoffCancelsTheRetry() async {
    let clock = TestClock()
    let interrupts = LockIsolated(0)
    let store = TestStore(initialState: makeState(isRunning: true)) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = clock
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.interrupt = { (_, _) throws(OpenCodeClientError) in
        interrupts.withValue { $0 += 1 }
        throw OpenCodeClientError(message: "The server returned HTTP 503.", statusCode: 503)
      }
      $0.openCodeClient.isSessionActive = { _, _ in true }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
      $0.openCodeClient.getSession = { _, _ in testSession() }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped)
    #expect(await eventually { interrupts.value == 1 })
    await settleEffects()
    await store.send(\.binding.draft, "Actually, keep going")
    await store.send(.sendTapped)
    #expect(!store.state.isInterrupting)
    await clock.advance(by: .seconds(30))
    await settleEffects()
    #expect(interrupts.value == 1, "No second interrupt into the run the send joins")
    await store.skipInFlightEffects(strict: false)
  }

  /// A stale read never settles a newer generation's state.
  @Test
  func aRunStateReadFromAnEarlierGenerationDoesNothing() async {
    var state = steeringState()
    state.runWorkGeneration = 3
    let store = TestStore(initialState: state) { SessionFeature() }
    await store.send(.runStateRead(sessionID: "ses_1", generation: 2, isActive: false))
    #expect(store.state.isRunning)
  }

  /// A running session with a queued message from here parked in the inbox.
  func parkedQueueState(session: OpenCodeSession? = nil, externallyActive: Bool = true) -> SessionFeature.State {
    var state = makeState(session: session, isRunning: externallyActive)
    state.isAwaitingReply = true
    state.queuedInputs = [.init(id: "msg_queued", text: "Then deploy", delivery: .queue)]
    state.promptStates["msg_queued"] = .init(requestEpoch: 1, admission: .admitted)
    return state
  }

  /// Nothing ran when Stop landed, and only a parked queued message made
  /// the session look busy: it settles at once, never wedged on Working.
  @Test
  func stopWithOnlyAParkedQueuedMessageSettlesAtOnce() async {
    let store = TestStore(initialState: parkedQueueState(externallyActive: false)) { SessionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.openCodeClient.interrupt = { _, _ in false }
      $0.openCodeClient.isSessionActive = { _, _ in false }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped)
    #expect(!store.state.isRunning, "A queued message never holds Working")
    await store.skipReceivedActions(strict: false)
    #expect(!store.state.isInterrupting)
    #expect(store.state.queuedInputs.map(\.id) == ["msg_queued"], "Still parked")
    await store.skipInFlightEffects(strict: false)
  }

  /// `interrupted: false` while the stream (stale) still says it runs: one
  /// read settles it idle straight away, with no wait for reads or the stream.
  @Test
  func anIdleStopAnswerSettlesWithOneReadEvenWhenTheStreamIsStale() async {
    let reads = LockIsolated(0)
    let session = testSession()
    let store = TestStore(initialState: parkedQueueState(session: session)) { SessionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.openCodeClient.interrupt = { _, _ in false }
      $0.openCodeClient.isSessionActive = { _, _ in reads.withValue { $0 += 1 }; return false }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped)
    await store.receive(.interruptAcknowledged(sessionID: session.id, generation: 1, interrupted: false))
    #expect(store.state.isInterrupting, "The stream says it runs: Stop's read decides")
    await store.receive(.runStateRead(sessionID: session.id, generation: 1, isActive: false)) {
      $0.isInterrupting = false
      $0.isExternallyActive = false
      $0.isAwaitingReply = false
    }
    #expect(reads.value == 1)
    #expect(!store.state.isRunning)
    await store.skipInFlightEffects(strict: false)
  }

  /// Stop with a parked queued message: when the run ends, the stopped
  /// state shows at once. Stopping… never turns back into Working.
  @Test
  func stopWithAParkedQueuedMessageNeverFlipsBackToWorking() async {
    let session = testSession()
    let store = TestStore(initialState: parkedQueueState(session: session)) { SessionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.openCodeClient.interrupt = { _, _ in true }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped)
    #expect(store.state.isInterrupting)
    // `execution.interrupted`
    await store.send(.externalRunStateChanged(isRunning: false)) {
      $0.isExternallyActive = false
      $0.isInterrupting = false
      $0.isAwaitingReply = false
    }
    #expect(!store.state.isRunning, "Stopped, not Working, in the same action")
    #expect(store.state.workingRun.finale == nil)
    await store.skipInFlightEffects(strict: false)
  }

  /// A store whose Stop keeps failing transiently, so it sits in backoff.
  func backoffStore(_ state: SessionFeature.State, clock: TestClock<Duration>, interrupts: LockIsolated<Int>) -> TestStoreOf<SessionFeature> {
    let session = state.session ?? testSession()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = clock
      $0.openCodeClient.interrupt = { (_, _) throws(OpenCodeClientError) in
        interrupts.withValue { $0 += 1 }
        throw OpenCodeClientError(message: "The server returned HTTP 503.", statusCode: 503)
      }
      $0.openCodeClient.isSessionActive = { _, _ in true }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  /// Switching to a subagent: Stop stays with the session it was for.
  @Test
  func switchingSessionsCancelsStop() async {
    let root = testSession(id: "ses_root", title: "Root")
    let child = testSession(id: "ses_child", title: "Child", updatedAt: .distantPast, parentID: root.id)
    var state = makeState(session: root, isRunning: true)
    state.familySessions = [root, child]
    let clock = TestClock()
    let interrupts = LockIsolated(0)
    let store = backoffStore(state, clock: clock, interrupts: interrupts)

    await store.send(.interruptTapped)
    #expect(await eventually { interrupts.value == 1 })
    await settleEffects()
    await store.send(.familyPicked(child.id))
    #expect(!store.state.isInterrupting)
    await clock.advance(by: .seconds(30))
    await settleEffects()
    #expect(interrupts.value == 1)
    await store.skipInFlightEffects(strict: false)
  }

  /// Stop, then lock the phone at once: the request is still sent, and
  /// retried, under a background task that ends once the server has it.
  /// Only the reads wait for the return, which settles the stop.
  @Test
  func stopThenBackgroundStillSendsAndRetriesTheInterrupt() async {
    let clock = TestClock()
    let interrupts = LockIsolated(0)
    let reads = LockIsolated(0)
    let tasks = LockIsolated<[String]>([])
    let session = testSession()
    let store = TestStore(initialState: makeState(session: session, isRunning: true)) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.backgroundTask.begin = { name in
        tasks.withValue { $0.append("begin \(name)") }
        return { tasks.withValue { $0.append("end") } }
      }
      $0.openCodeClient.interrupt = { (_, _) throws(OpenCodeClientError) in
        let attempt = interrupts.withValue { $0 += 1; return $0 }
        if attempt == 1 { throw OpenCodeClientError.unreachable(.interrupted) }
        return true
      }
      $0.openCodeClient.isSessionActive = { _, _ in reads.withValue { $0 += 1 }; return reads.value < 3 }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped) { $0.isInterrupting = true }
    await store.send(.sceneActiveChanged(false))
    await store.send(.sceneEnteredBackground) { $0.isBackgrounded = true }
    #expect(store.state.isInterrupting, "Leaving the app never cancels Stop")
    #expect(await eventually { interrupts.value == 1 })
    await settleEffects()
    await clock.advance(by: .seconds(1))
    await store.receive(.interruptAcknowledged(sessionID: session.id, generation: 1, interrupted: true))
    #expect(interrupts.value == 2, "Retried in the background")
    #expect(await eventually { tasks.value == ["begin Stop session", "end"] }, "Held a background task until the server had it")
    let readsInBackground = reads.value
    await settleEffects()
    await clock.advance(by: .seconds(15))
    await settleEffects()
    #expect(reads.value == readsInBackground, "No reads in the background")
    #expect(store.state.isInterrupting)

    // Back in the app: the reads resume and settle the stop.
    await store.send(.sceneActiveChanged(true)) { $0.isBackgrounded = false }
    for delay in [1, 2] {
      await settleEffects()
      await clock.advance(by: .seconds(delay))
    }
    await store.receive(.runStateRead(sessionID: session.id, generation: 1, isActive: false)) {
      $0.isInterrupting = false
      $0.isExternallyActive = false
    }
    await store.skipInFlightEffects(strict: false)
  }

  /// A new run while Stop retries in the background still ends Stop's work.
  @Test
  func aNewRunEndsStopsBackgroundRetries() async {
    let clock = TestClock()
    let interrupts = LockIsolated(0)
    let ended = LockIsolated(false)
    var state = makeState()
    state.isAwaitingReply = true
    let store = backoffStore(state, clock: clock, interrupts: interrupts)
    store.dependencies.backgroundTask.begin = { _ in { ended.setValue(true) } }

    await store.send(.interruptTapped)
    await store.send(.sceneEnteredBackground)
    #expect(await eventually { interrupts.value == 1 })
    await settleEffects()
    await store.send(.externalRunStateChanged(isRunning: true))
    await clock.advance(by: .seconds(30))
    await settleEffects()
    #expect(interrupts.value == 1)
    #expect(await eventually { ended.value }, "The background task ends with the cancelled request")
    await store.skipInFlightEffects(strict: false)
  }

  /// A detail that inherits a live call's identity starts its session's
  /// work afresh: the previous session's Stop is superseded.
  @Test
  func inheritingLiveWorkSupersedesStop() async {
    var state = makeState(isRunning: true)
    state.isInterrupting = true
    state.inheritsLiveWork = true
    let session = testSession()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.getSession = { _, _ in session }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.task) {
      $0.isInterrupting = false
      $0.runWorkGeneration = 1
    }
    await store.skipInFlightEffects(strict: false)
  }

  /// Back in the app with Working up and nothing running: the read that
  /// failed while away is asked again, so Working never stays stuck.
  @Test
  func returningToTheAppReadsTheRunStateAgain() async {
    let session = testSession()
    var state = parkedQueueState(session: session, externallyActive: false)
    state.isSceneActive = false
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.sessionTimers.runEndCheck = true
      $0.openCodeClient.isSessionActive = { _, _ in false }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sceneActiveChanged(true))
    await store.receive(.runStateRead(sessionID: session.id, generation: 0, isActive: false)) { $0.isAwaitingReply = false }
    #expect(!store.state.isRunning)
    await store.skipInFlightEffects(strict: false)
  }

  /// Send Now on a queued message parked with nothing running: it's
  /// Working at once, steering it wakes the session, and the read follows.
  @Test
  func sendNowOnAParkedQueuedMessageWhileIdleWakesTheSession() async {
    let changes = LockIsolated<[OpenCodeDelivery]>([])
    let session = testSession()
    var state = makeState(session: session)
    state.queuedInputs = [.init(id: "msg_queued", text: "Then deploy", delivery: .queue)]
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.setPendingInputDelivery = { _, _, _, delivery in changes.withValue { $0.append(delivery) } }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.isSessionActive = { _, _ in true }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.pendingInputSendNowTapped("msg_queued")) { $0.isAwaitingReply = true }
    #expect(store.state.isRunning)
    await store.receive(.runStateRead(sessionID: session.id, generation: 1, isActive: true))
    #expect(changes.value == [.steer], "Queued already: steering it is enough")
    await store.skipInFlightEffects(strict: false)
  }

  /// Send Now's wake belongs to its generation: a failure that lands after
  /// the session moved on reports itself but leaves Working alone.
  @Test
  func aStaleSendNowFailureLeavesTheNewRunAlone() async {
    var state = steeringState()
    state.runWorkGeneration = 2
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.strandedSteerSendFailed(sessionID: "ses_1", generation: 1, inputID: "msg_steer", OpenCodeClientError(message: "Offline")))
    #expect(store.state.isAwaitingReply)
    await store.skipInFlightEffects(strict: false)
  }

  /// The stream missed both ends: the read finds the next run going and the
  /// steering messages gone from the inbox, so Stop took.
  @Test
  func stopSettlesWhenTheNextRunHasTakenTheSteer() async {
    let clock = TestClock()
    var state = makeState(isRunning: true)
    state.isAwaitingReply = true
    state.queuedInputs = [.init(id: "msg_steer", text: "Use staging", delivery: .steer)]
    state.promptStates["msg_steer"] = .init(requestEpoch: 1, admission: .admitted)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.interrupt = { _, _ in true }
      $0.openCodeClient.isSessionActive = { _, _ in true }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.getSession = { _, _ in testSession() }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped)
    await store.receive(.interruptAcknowledged(sessionID: "ses_1", generation: 1, interrupted: true))
    await settleEffects()
    await clock.advance(by: .seconds(1))
    await store.receive(.interruptResumed(sessionID: "ses_1", generation: 1)) { $0.isInterrupting = false }
    #expect(store.state.isRunning)
    await store.skipInFlightEffects(strict: false)
  }
}
