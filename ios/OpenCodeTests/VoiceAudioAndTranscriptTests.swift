import AVFoundation
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

struct VoiceAudioEngineGuardTests {
  @Test func raisedExceptionBecomesAnError() {
    #expect(throws: VoiceAudioError.self) {
      try AudioEngineGuard.perform("Raising") {
        NSException(name: .internalInconsistencyException, reason: "required condition is false: IsFormatSampleRateAndChannelCountValid(format)").raise()
      }
    }
    do {
      try AudioEngineGuard.perform("Raising") {
        NSException(name: .invalidArgumentException, reason: "0 Hz").raise()
      }
    } catch let VoiceAudioError.engineRejected(operation, reason) {
      #expect(operation == "Raising")
      #expect(reason == "0 Hz")
    } catch {
      Issue.record("Unexpected error \(error)")
    }
  }

  @Test func valuesAndSwiftErrorsPassThrough() throws {
    #expect(try AudioEngineGuard.perform("Adding") { 2 + 2 } == 4)
    #expect(throws: CancellationError.self) {
      try AudioEngineGuard.perform("Throwing") { throw CancellationError() }
    }
  }

  @Test func hardwareProblemNamesEachFailedCondition() {
    let good = VoiceAudioHardware.Format(sampleRate: 48_000, channels: 1)
    #expect(VoiceAudioHardware.problem(inputAvailable: true, input: good, output: good) == nil)
    #expect(VoiceAudioHardware.problem(
      inputAvailable: false,
      input: .init(sampleRate: 0, channels: 0),
      output: .init(sampleRate: 48_000, channels: 0)
    ) == "no audio input available · input 0 Hz × 0 ch · output 48000 Hz × 0 ch")
  }
}

/// Call audio started at the tap and adopted once the call is set up.
struct VoiceAudioPrestartTests {
  nonisolated private final class Fake: Sendable {
    let begins = LockIsolated<[Bool]>([])
    let stops = LockIsolated(0)
    let atEar = LockIsolated<[Bool]>([])

    func session() -> VoiceAudioSession {
      VoiceAudioSession(
        capture: .finished, events: .finished,
        enqueue: { _, _ in }, flush: { 0 }, setMuted: { _ in },
        setAtEar: { [atEar] value in atEar.withValue { $0.append(value) } },
        stop: { [stops] in stops.withValue { $0 += 1 } }
      )
    }

    func prestart(gate: AsyncStream<Void>? = nil) -> VoiceAudioPrestart {
      VoiceAudioPrestart { [self] atEar in
        begins.withValue { $0.append(atEar) }
        if let gate { for await _ in gate { break } }
        return session()
      }
    }
  }

  @Test func theCallAdoptsTheAudioStartedAtTheTap() async throws {
    let fake = Fake()
    let prestart = fake.prestart()
    let token = prestart.prepare(atEar: false)
    // Raised to the ear before the call was set up.
    _ = try await prestart.start(atEar: true)
    prestart.discard(token: token)
    try await Task.sleep(for: .milliseconds(50))
    #expect(fake.begins.value == [false], "One engine, started at the tap")
    #expect(fake.atEar.value == [true])
    #expect(fake.stops.value == 0, "Adopted audio is the call's to stop")
  }

  @Test func withoutATapTheCallStartsItsOwnAudio() async throws {
    let fake = Fake()
    let prestart = fake.prestart()
    _ = try await prestart.start(atEar: true)
    #expect(fake.begins.value == [true])
    #expect(fake.atEar.value.isEmpty)
  }

  @Test func audioNoCallAdoptedIsStoppedAndANewerTapKeepsItsOwn() async throws {
    let fake = Fake()
    let prestart = fake.prestart()
    let first = prestart.prepare(atEar: false)
    try await Task.sleep(for: .milliseconds(20))
    // A newer tap replaced it before the first call's failure discarded it.
    let second = prestart.prepare(atEar: false)
    prestart.discard(token: first)
    try await Task.sleep(for: .milliseconds(50))
    #expect(fake.stops.value == 1, "The replaced start is stopped")
    _ = try await prestart.start(atEar: false)
    #expect(fake.begins.value.count == 2, "The second call adopts the newer start")
    prestart.discard(token: second)
    try await Task.sleep(for: .milliseconds(50))
    for _ in 0..<100 where fake.stops.value == 0 { await Task.yield() }
    #expect(fake.stops.value == 1)

    let failed = prestart.prepare(atEar: false)
    try await Task.sleep(for: .milliseconds(20))
    prestart.discard(token: failed)
    try await Task.sleep(for: .milliseconds(50))
    #expect(fake.stops.value == 2, "A start no call adopted is stopped")

    // Discarded before it began: no engine starts at all.
    let begins = fake.begins.value.count
    prestart.discard(token: prestart.prepare(atEar: false))
    try await Task.sleep(for: .milliseconds(50))
    #expect(fake.begins.value.count == begins)
    #expect(fake.stops.value == 2)
  }

  @Test func aCallCancelledWhileTheAudioStartsStopsIt() async throws {
    let fake = Fake()
    let gate = AsyncStream.makeStream(of: Void.self)
    let prestart = fake.prestart(gate: gate.stream)
    _ = prestart.prepare(atEar: false)
    let call = Task { try await prestart.start(atEar: false) }
    try await Task.sleep(for: .milliseconds(20))
    call.cancel()
    gate.continuation.yield(())
    await #expect(throws: CancellationError.self) { try await call.value }
    #expect(fake.stops.value == 1)
  }
}

/// A start never waits for an earlier engine's stop, and keeps nothing
/// waiting on it: a stop that never returns costs the next call nothing.
struct VoiceAudioStuckStopTests {
  nonisolated private final class Payload: Sendable {}

  /// The discarded task used to retain its entire successful result forever
  /// while awaiting stop. Assert the session payload and activation both go,
  /// not merely that the prestart container can be deallocated.
  @Test func discardedSessionReleasesItsPayloadAndHolderWhileStopIsStuck() async throws {
    let owner = AudioSessionOwner()
    let deactivated = LockIsolated(0)
    let weakPayload = LockIsolated<WeakPayload?>(nil)
    let ready = AsyncStream<Void>.makeStream()
    let stopping = AsyncStream<Void>.makeStream()
    let finished = AsyncStream<Void>.makeStream()
    let unblock = AsyncStream<Void>.makeStream()
    let prestart = VoiceAudioPrestart { _ in
      let payload = Payload()
      weakPayload.setValue(WeakPayload(payload))
      let holder = owner.holder { deactivated.withValue { $0 += 1 } }
      try holder.activate {}
      ready.continuation.yield(())
      return VoiceAudioSession(
        capture: .finished, events: .finished,
        enqueue: { [payload] _, _ in _ = payload }, flush: { 0 }, setMuted: { _ in },
        stop: {
          stopping.continuation.yield(())
          for await _ in unblock.stream {}
          finished.continuation.yield(())
        },
        cancel: { holder.release() }
      )
    }
    let token = prestart.prepare(atEar: false)
    for await _ in ready.stream { break }
    prestart.discard(token: token)
    for await _ in stopping.stream { break }
    for _ in 0..<100 where weakPayload.value?.value != nil { await Task.yield() }
    #expect(weakPayload.value?.value == nil, "The completed start task and its session must be gone")
    #expect(owner.activeCount == 0)
    #expect(deactivated.value == 1)
    unblock.continuation.finish()
    for await _ in finished.stream { break }
  }

  nonisolated private final class WeakPayload: @unchecked Sendable {
    weak var value: Payload?
    init(_ value: Payload) { self.value = value }
  }

  nonisolated private final class Ledger: Sendable {
    let starts = LockIsolated(0)
    let never = AsyncStream<Void>.makeStream()

    func session() -> VoiceAudioSession {
      let n = starts.withValue { $0 += 1; return $0 }
      let never = never.stream
      return VoiceAudioSession(
        capture: .finished, events: .finished,
        enqueue: { _, _ in }, flush: { 0 }, setMuted: { _ in },
        // The first call's stop never returns.
        stop: { if n == 1 { for await _ in never {} } }
      )
    }
  }

  @Test func theNextCallsStartAtOnceAndNothingWaitsOnTheStuckStop() async throws {
    let ledger = Ledger()
    defer { ledger.never.continuation.finish() }
    var prestart: VoiceAudioPrestart? = VoiceAudioPrestart { [ledger] _ in ledger.session() }
    weak var released = prestart
    let first = try await prestart!.start(atEar: false)
    let hung = Task { await first.stop() }
    try await Task.sleep(for: .milliseconds(10))

    let clock = ContinuousClock()
    for _ in 0..<5 {
      let began = clock.now
      // A tap, replaced by another, then a call that adopts the second.
      let token = prestart!.prepare(atEar: false)
      prestart!.discard(token: token)
      _ = prestart!.prepare(atEar: false)
      _ = try await prestart!.start(atEar: false)
      #expect(clock.now - began < .milliseconds(200), "No wait for the stuck stop")
    }
    try await Task.sleep(for: .milliseconds(50))
    prestart = nil
    #expect(released == nil, "No task inside the prestart is left waiting on the stuck stop")
    hung.cancel()
  }

  @Test func aNewEngineTakesTheSessionWithoutWaitingAndTheStuckOnesTeardownCantTouchIt() async throws {
    let owner = AudioSessionOwner()
    let old = VoiceAudioEngine(atEar: false, demo: false, session: FakeVoiceAudioSession(outputPorts: [.bluetoothHFP]), owner: owner, note: { _, _ in })
    _ = try await old.start()
    // The old call's stop is stuck; the next call starts anyway.
    let fresh = FakeVoiceAudioSession(outputPorts: [.bluetoothHFP])
    let new = VoiceAudioEngine(atEar: false, demo: false, session: fresh, owner: owner, note: { _, _ in })
    let session = try await new.start()
    #expect(fresh.events.contains(.setActive(true)))
    #expect(owner.activeCount == 2)

    // The stuck engine's teardown lands now.
    await old.stop()
    #expect(owner.activeCount == 1)
    #expect(!fresh.events.contains(.deactivated))
    await session.stop()
    await old.stop()
  }
}

/// Shared holders serialize activation and last-release deactivation.
struct AudioSessionOwnerTests {
  /// The shared session, as the owner's bodies leave it.
  nonisolated private final class Session: Sendable {
    let active = LockIsolated(false)
    let log = LockIsolated<[String]>([])

    func activate(_ who: String) { active.setValue(true); log.withValue { $0.append("activate \(who)") } }
    func deactivate(_ who: String) { active.setValue(false); log.withValue { $0.append("deactivate \(who)") } }
  }

  private func background(_ body: @escaping @Sendable () -> Void) {
    DispatchQueue.global().async(execute: body)
  }

  @Test func oldTeardownBeforeTheNewCallClaims() throws {
    let owner = AudioSessionOwner(), session = Session()
    let old = owner.holder { session.deactivate("old") }
    try old.activate { session.activate("old") }
    old.release()
    let new = owner.holder { session.deactivate("new") }
    try new.activate { session.activate("new") }
    #expect(session.active.value)
  }

  @Test func oldTeardownAfterTheNewCallClaimsBeforeItActivates() throws {
    let owner = AudioSessionOwner(), session = Session()
    let old = owner.holder { session.deactivate("old") }
    try old.activate { session.activate("old") }
    let new = owner.holder { session.deactivate("new") }
    old.release()
    try new.activate { session.activate("new") }
    #expect(session.active.value)
    #expect(session.log.value == ["activate old", "deactivate old", "activate new"])
  }

  @Test func oldTeardownAfterTheNewCallActivated() throws {
    let owner = AudioSessionOwner(), session = Session()
    let old = owner.holder { session.deactivate("old") }
    try old.activate { session.activate("old") }
    let new = owner.holder { session.deactivate("new") }
    try new.activate { session.activate("new") }
    old.release()
    #expect(session.active.value)
  }

  /// The new call claims and activates while the old deactivation is
  /// already running inside the owner: the activation waits for it.
  @Test func theNewCallActivatesWhileTheOldDeactivationIsRunning() throws {
    let owner = AudioSessionOwner(), session = Session()
    let inside = DispatchSemaphore(value: 0), proceed = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
    let old = owner.holder {
      inside.signal()
      proceed.wait()
      session.deactivate("old")
    }
    let new = owner.holder { session.deactivate("new") }
    try old.activate { session.activate("old") }
    background { old.release() }
    inside.wait()
    background {
      try? new.activate { session.activate("new") }
      done.signal()
    }
    Thread.sleep(forTimeInterval: 0.03)
    #expect(session.log.value == ["activate old"], "The activation waits for the deactivation running in the owner")
    proceed.signal()
    done.wait()
    #expect(session.log.value == ["activate old", "deactivate old", "activate new"])
    #expect(session.active.value)
  }

  /// The old teardown arrives while the new call's activation is running
  /// inside the owner: it waits, then releases only its own reference.
  @Test func theOldTeardownArrivesWhileTheNewActivationIsRunning() throws {
    let owner = AudioSessionOwner(), session = Session()
    let old = owner.holder { session.deactivate("old") }
    try old.activate { session.activate("old") }
    let new = owner.holder { session.deactivate("new") }
    let inside = DispatchSemaphore(value: 0), proceed = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
    background {
      try? new.activate {
        inside.signal()
        proceed.wait()
        session.activate("new")
      }
    }
    inside.wait()
    background {
      old.release()
      done.signal()
    }
    Thread.sleep(forTimeInterval: 0.03)
    proceed.signal()
    done.wait()
    #expect(owner.activeCount == 1)
    #expect(session.log.value == ["activate old", "activate new"])
    #expect(session.active.value)
  }

  @Test func videoKeepsActivationThroughADelayedCallRelease() throws {
    let owner = AudioSessionOwner(), session = Session()
    let call = owner.holder { session.deactivate("call") }
    let video = owner.holder { session.deactivate("video") }
    try call.activate { session.activate("call") }
    try video.activate { session.activate("video") }
    call.release()
    call.release()
    #expect(session.active.value)
    #expect(owner.activeCount == 1)
    video.release()
    #expect(!session.active.value)
    #expect(session.log.value == ["activate call", "activate video", "deactivate video"])
  }

  @Test func aCancelledHolderNeverActivatesAndATailStillYieldsToANewPress() throws {
    let owner = AudioSessionOwner()
    let old = owner.holder {}
    old.release()
    let cancelled = LockIsolated(0)
    let generation = AudioSessionGeneration.bump()
    AudioSessionGeneration.onNext(after: generation) { cancelled.withValue { $0 += 1 } }
    _ = AudioSessionGeneration.bump()
    #expect(cancelled.value == 1)
    #expect(throws: CancellationError.self) { try old.activate {} }
    AudioSessionGeneration.onNext(after: generation) { cancelled.withValue { $0 += 1 } }
    #expect(cancelled.value == 2, "Already taken: cancelled at once")
  }

  @Test func failedActivationBlocksStartsButKeepsTheHolderRetryable() throws {
    let owner = AudioSessionOwner(), session = Session()
    let holder = owner.holder { session.deactivate("call") }
    try holder.activate { session.activate("call") }
    #expect(throws: VoiceAudioError.self) {
      try holder.activate { throw VoiceAudioError.formatUnavailable }
    }
    #expect(throws: CancellationError.self) {
      try holder.withActive { Issue.record("Failed activation must block engine start") }
    }
    #expect(session.log.value == ["activate call"])
    try holder.activate { session.activate("call") }
    try holder.withActive {}
    #expect(holder.release())
    #expect(!holder.release())
    #expect(throws: CancellationError.self) { try holder.activate {} }
    #expect(throws: CancellationError.self) { try holder.withActive {} }
    #expect(session.log.value == ["activate call", "activate call", "deactivate call"])
  }

  /// Retries a test schedules, run when the test says.
  nonisolated private final class Scheduled: Sendable {
    let delays = LockIsolated<[Duration]>([])
    let pending = LockIsolated<[@Sendable () -> Void]>([])

    func schedule(_ delay: Duration, _ work: @escaping @Sendable () -> Void) {
      delays.withValue { $0.append(delay) }
      pending.withValue { $0.append(work) }
    }

    func runNext() {
      let work = pending.withValue { $0.isEmpty ? nil : $0.removeFirst() }
      work?()
    }
  }

  /// iOS refuses a deactivation while a player or the haptic engine still
  /// runs. Swallowing it left the phone in play-and-record until a reboot.
  @Test func aRefusedDeactivationRetriesUntilItLands() throws {
    let scheduled = Scheduled()
    let owner = AudioSessionOwner(schedule: scheduled.schedule)
    let session = Session(), refusals = LockIsolated(2)
    let holder = owner.holder {
      if refusals.withValue({ $0 -= 1; return $0 >= 0 }) { throw NSError(domain: NSOSStatusErrorDomain, code: 560_030_580) }
      session.deactivate("call")
    }
    try holder.activate { session.activate("call") }
    #expect(!holder.release(), "A refused deactivation reports it")
    #expect(session.active.value)
    scheduled.runNext()
    #expect(session.active.value)
    scheduled.runNext()
    #expect(!session.active.value)
    #expect(scheduled.delays.value == Array(AudioSessionOwner.retryDelays.prefix(2)))
    #expect(scheduled.pending.value.isEmpty)
  }

  @Test func aRetryStandsDownOnceAnythingActivatesAgain() throws {
    let scheduled = Scheduled()
    let owner = AudioSessionOwner(schedule: scheduled.schedule)
    let session = Session(), refuse = LockIsolated(true)
    let call = owner.holder {
      if refuse.value { throw NSError(domain: NSOSStatusErrorDomain, code: 560_030_580) }
      session.deactivate("call")
    }
    try call.activate { session.activate("call") }
    call.release()
    refuse.setValue(false)
    // Dictation claims the session and lets it go before the retry fires.
    let press = owner.holder { session.deactivate("press") }
    try press.activate { session.activate("press") }
    press.release()
    scheduled.runNext()
    #expect(session.log.value == ["activate call", "activate press", "deactivate press"])
  }

  @Test func aRefusalGivesUpAfterTheLastRetry() throws {
    let scheduled = Scheduled()
    let owner = AudioSessionOwner(schedule: scheduled.schedule)
    let attempts = LockIsolated(0)
    let holder = owner.holder {
      attempts.withValue { $0 += 1 }
      throw NSError(domain: NSOSStatusErrorDomain, code: 560_030_580)
    }
    try holder.activate {}
    holder.release()
    for _ in 0..<10 { scheduled.runNext() }
    #expect(attempts.value == AudioSessionOwner.retryDelays.count + 1)
  }
}

/// A hang-up releases the shared session only after its end tail and the
/// haptic engine are done: iOS refuses to deactivate under either.
struct CallAudioTeardownTests {
  private func teardown(_ log: LockIsolated<[String]>) -> CallAudioTeardown {
    CallAudioTeardown(
      sleep: { delay in log.withValue { $0.append("sleep \(delay)") } },
      finishTail: { log.withValue { $0.append("tail") } },
      finishHaptics: { log.withValue { $0.append("haptics") } },
      release: { log.withValue { $0.append("release") } }
    )
  }

  @Test func theSessionGoesLastAfterAnEndTail() async {
    let log = LockIsolated<[String]>([])
    await teardown(log).run(tail: .milliseconds(900))
    #expect(log.value == [
      "sleep \(Duration.milliseconds(900))", "tail", "sleep \(Duration.milliseconds(250))", "haptics", "release",
    ])
  }

  @Test func theSessionGoesLastWithoutATail() async {
    let log = LockIsolated<[String]>([])
    await teardown(log).run(tail: nil)
    #expect(log.value == ["tail", "sleep \(Duration.milliseconds(500))", "haptics", "release"])
  }

  @Test func theBackstopOutlastsTheLongestTeardown() {
    #expect(CallAudioTeardown.deadline > .milliseconds(900 + 250 + 1000))
  }
}

/// A call claims the session from any dictation hold or earlier hang-up tail.
struct VoiceAudioGenerationTests {
  @Test func aCallStartEndsTheHoldsBeforeIt() async throws {
    let claims = LockIsolated(0)
    let fake = FakeVoiceAudioSession(outputPorts: [.bluetoothHFP])
    let engine = VoiceAudioEngine(
      atEar: false, demo: false, session: fake, owner: AudioSessionOwner(),
      claimSession: { claims.withValue { $0 += 1; return $0 } }, note: { _, _ in }
    )
    let session = try await engine.start()
    #expect(claims.value == 1)
    await session.stop()
  }
}

struct LiveRTCSetupTests {
  /// A start cancelled mid-setup used to store its peer connection and path
  /// monitor after shutdown had run, so nothing ever closed them.
  @Test func aSessionShutDownMidSetupStoresNothingMore() {
    struct State { var peer: NSObject?; var finished = false }
    let state = LiveRTCLocked(State())
    #expect(state.store(NSObject(), at: \.peer, unless: \.finished))
    state.withLock { $0.peer = nil; $0.finished = true }
    #expect(!state.store(NSObject(), at: \.peer, unless: \.finished), "The caller closes it")
    #expect(state.withLock { $0.peer } == nil)
  }
}

struct VoiceAudioRecoveryTests {
  @Test(arguments: [false, true])
  func failedReactivationCanResumeAndDeactivate(retryOnRouteChange: Bool) async throws {
    let owner = AudioSessionOwner()
    let fake = FakeVoiceAudioSession(outputPorts: [.bluetoothHFP])
    let engine = VoiceAudioEngine(demo: false, session: fake, owner: owner, note: { _, _ in })
    let call = try await engine.start()
    await engine.handleInterruption(.began)
    fake.clearEvents()
    fake.onActivate.setValue { throw VoiceAudioError.formatUnavailable }
    await engine.handleInterruption(.ended)
    #expect(fake.events == [.setActive(true)])
    #expect(owner.activeCount == 1)

    fake.onActivate.setValue(nil)
    if retryOnRouteChange {
      await engine.handleRouteChange(.newDeviceAvailable)
    } else {
      await engine.handleInterruption(.ended)
    }
    #expect(fake.events.filter { $0 == .playbackStarted }.count == 1)
    #expect(!fake.events.contains(.deactivated))
    await call.stop()
    #expect(fake.events.filter { $0 == .deactivated }.count == 1)
    #expect(owner.activeCount == 0)
    var events: [VoiceAudioEvent] = []
    for await event in call.events { events.append(event) }
    #expect(events == [.interrupted, .resumed])
  }

  @Test(arguments: [false, true])
  func configurationChangeAfterFailedReactivationRequiresSuccessfulActivation(retrySucceeds: Bool) async throws {
    let owner = AudioSessionOwner()
    let fake = FakeVoiceAudioSession(outputPorts: [.bluetoothHFP])
    let engine = VoiceAudioEngine(demo: false, session: fake, owner: owner, note: { _, _ in })
    let call = try await engine.start()
    await engine.handleInterruption(.began)
    fake.clearEvents()
    // A configuration notification during the interruption cannot restart it.
    await engine.handleConfigurationChange()
    #expect(fake.events.isEmpty)
    fake.onActivate.setValue { throw VoiceAudioError.formatUnavailable }
    await engine.handleInterruption(.ended)
    if retrySucceeds { fake.onActivate.setValue(nil) }
    await engine.handleConfigurationChange()
    #expect(fake.events.filter { $0 == .setActive(true) }.count == 2)
    #expect(fake.events.filter { $0 == .playbackStarted }.count == (retrySucceeds ? 1 : 0))
    #expect(!fake.events.contains(.deactivated))
    #expect(owner.activeCount == 1)
    await call.stop()
    #expect(fake.events.filter { $0 == .deactivated }.count == 1)
    #expect(owner.activeCount == 0)
    var events: [VoiceAudioEvent] = []
    for await event in call.events { events.append(event) }
    #expect(events == (retrySucceeds ? [.interrupted, .resumed] : [.interrupted]))
  }

  @Test func configurationChangeAfterCancellationCannotRestartAnUnheldSession() async throws {
    let owner = AudioSessionOwner()
    let fake = FakeVoiceAudioSession(outputPorts: [.bluetoothHFP])
    let engine = VoiceAudioEngine(demo: false, session: fake, owner: owner, note: { _, _ in })
    let call = try await engine.start()
    call.cancel()
    fake.clearEvents()
    await engine.handleConfigurationChange()
    await engine.handleInterruption(.ended)
    #expect(fake.events.isEmpty)
    #expect(owner.activeCount == 0)
    await call.stop()
    var events: [VoiceAudioEvent] = []
    for await event in call.events { events.append(event) }
    #expect(events.isEmpty)
  }
}

/// The engine runs from the tap for the connecting cues; the microphone
/// reaches the call only once it connects.
struct VoiceCaptureGateTests {
  private func buffer(_ value: Float, frames: Int = PCM.chunkFrames) throws -> AVAudioPCMBuffer {
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: PCM.playbackFormat, frameCapacity: AVAudioFrameCount(frames)))
    buffer.frameLength = AVAudioFrameCount(frames)
    let channel = try #require(buffer.floatChannelData?[0])
    for i in 0..<frames { channel[i] = value }
    return buffer
  }

  @Test func framesCapturedBeforeTheCallConnectsAreNeverSent() async throws {
    let gate = CaptureGate()
    let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(50))
    let forwarder = CaptureForwarder(
      format: PCM.playbackFormat, gate: gate, continuation: continuation,
      quality: VoiceAudioQuality(), levels: VoiceAudioLevels()
    )
    // Said while the call was starting, including half a chunk that must not
    // be completed by audio after the connect.
    for _ in 0..<3 { forwarder.receive(try buffer(0.5)) }
    forwarder.receive(try buffer(0.5, frames: PCM.chunkFrames / 2))
    gate.open()
    for _ in 0..<2 { forwarder.receive(try buffer(0.25)) }
    continuation.finish()

    var chunks: [Data] = []
    for await chunk in stream { chunks.append(chunk) }
    #expect(chunks.count == 2)
    let samples = chunks.flatMap { chunk in
      chunk.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    }
    let early = Int16(0.5 * Float(Int16.max))
    #expect(!samples.contains { abs(Int($0) - Int(early)) < 200 }, "Nothing from before the connect")
    #expect(samples.allSatisfy { abs(Int($0) - Int(Int16(0.25 * Float(Int16.max)))) < 200 })
  }

  @Test func mutedFramesAreDroppedToo() async throws {
    let gate = CaptureGate()
    gate.open()
    let muted = VoiceAudioLevels()
    muted.isMuted = true
    let (stream, continuation) = AsyncStream<Data>.makeStream()
    let forwarder = CaptureForwarder(
      format: PCM.playbackFormat, gate: gate, continuation: continuation,
      quality: VoiceAudioQuality(), levels: muted
    )
    forwarder.receive(try buffer(0.5))
    continuation.finish()
    var count = 0
    for await _ in stream { count += 1 }
    #expect(count == 0)
  }
}

/// A start that fails or is cancelled after the session activated releases
/// it, so Bluetooth doesn't stay in call mode, unless a newer claim has it.
struct VoiceAudioFailedStartTests {
  @Test func anActivationFailureReleasesItsReferenceExactlyOnce() async {
    let owner = AudioSessionOwner()
    let fake = FakeVoiceAudioSession(outputPorts: [.bluetoothHFP])
    fake.onActivate.setValue { throw VoiceAudioError.formatUnavailable }
    let engine = VoiceAudioEngine(session: fake, owner: owner, note: { _, _ in })
    await #expect(throws: VoiceAudioError.self) { _ = try await engine.start() }
    #expect(owner.activeCount == 0)
    #expect(fake.events.filter { $0 == .deactivated }.count == 1)
    await engine.stop()
    #expect(fake.events.filter { $0 == .deactivated }.count == 1)
  }

  @Test func aStartCancelledAfterActivationDeactivatesTheSession() async throws {
    let fake = FakeVoiceAudioSession(outputPorts: [.bluetoothHFP])
    fake.onActivate.setValue { withUnsafeCurrentTask { $0?.cancel() } }
    let engine = VoiceAudioEngine(atEar: false, demo: false, session: fake, owner: AudioSessionOwner(), note: { _, _ in })
    let start = Task { try await engine.start() }
    await #expect(throws: CancellationError.self) { _ = try await start.value }
    let events = fake.events
    let activated = try #require(events.firstIndex(of: .setActive(true)))
    #expect(events.dropFirst(activated).contains(.deactivated), "\(events)")
    #expect(await !engine.running)
  }

  /// Kit's phone: ending a call while it connected deactivated the session
  /// from the main thread as the engine enabled voice processing, which
  /// deadlocked audiomxd and took the app down with it.
  @Test func aHangUpMidSetupLeavesDeactivationToTheStart() async throws {
    let fake = FakeVoiceAudioSession(outputPorts: [.bluetoothHFP])
    let owner = AudioSessionOwner()
    let atHangUp = LockIsolated<[FakeVoiceAudioSession.Event]?>(nil)
    fake.onRoute.setValue {
      guard atHangUp.value == nil else { return }
      withUnsafeCurrentTask { $0?.cancel() }
      atHangUp.setValue(fake.events)
    }
    let engine = VoiceAudioEngine(atEar: false, demo: false, session: fake, owner: owner, note: { _, _ in })
    let start = Task { try await engine.start() }
    await #expect(throws: CancellationError.self) { _ = try await start.value }
    let hangUp = try #require(atHangUp.value)
    #expect(hangUp.contains(.setActive(true)))
    #expect(!hangUp.contains(.deactivated), "The hang-up itself touched the session: \(hangUp)")
    #expect(fake.events.filter { $0 == .deactivated }.count == 1, "\(fake.events)")
    #expect(!fake.events.contains(.playbackStarted))
    #expect(owner.activeCount == 0)
  }

  @Test func aWithdrawnHolderCannotActivateButStillReleases() throws {
    let owner = AudioSessionOwner()
    let deactivated = LockIsolated(0)
    let holder = owner.holder { deactivated.withValue { $0 += 1 } }
    try holder.activate {}
    holder.withdraw()
    #expect(deactivated.value == 0)
    #expect(throws: CancellationError.self) { try holder.withActive {} }
    #expect(throws: CancellationError.self) { try holder.activate {} }
    #expect(holder.release())
    #expect(!holder.release())
    #expect(deactivated.value == 1)
    #expect(owner.activeCount == 0)
  }

  @Test func aStartThatFailsAfterANewerClaimLeavesTheSessionAlone() async throws {
    let fake = FakeVoiceAudioSession(outputPorts: [.bluetoothHFP])
    let owner = AudioSessionOwner()
    let newer = owner.holder {}
    // A newer call or dictation claims the session as this one activates.
    fake.onActivate.setValue {
      try? newer.activate {}
      withUnsafeCurrentTask { $0?.cancel() }
    }
    let engine = VoiceAudioEngine(atEar: false, demo: false, session: fake, owner: owner, note: { _, _ in })
    let start = Task { try await engine.start() }
    await #expect(throws: CancellationError.self) { _ = try await start.value }
    #expect(!fake.events.contains(.deactivated), "\(fake.events)")
  }

  @Test func aCancelledStartScheduledAfterItsReplacementNeverActivates() async throws {
    let fake = FakeVoiceAudioSession(outputPorts: [.bluetoothHFP])
    let owner = AudioSessionOwner()
    let engine = VoiceAudioEngine(atEar: false, demo: false, session: fake, owner: owner, note: { _, _ in })
    let fresh = FakeVoiceAudioSession(outputPorts: [.bluetoothHFP])
    let replacement = try await VoiceAudioEngine(session: fresh, owner: owner, note: { _, _ in }).start()
    let delayed = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await engine.start()
    }
    await #expect(throws: CancellationError.self) { _ = try await delayed.value }
    #expect(!fake.events.contains(.setActive(true)))
    #expect(!fake.events.contains(.deactivated))
    #expect(!fresh.events.contains(.deactivated))
    #expect(owner.activeCount == 1)
    await replacement.stop()
  }

  @Test func aStartThatRunsDoesNotDeactivate() async throws {
    let fake = FakeVoiceAudioSession(outputPorts: [.bluetoothHFP])
    let engine = VoiceAudioEngine(atEar: false, demo: false, session: fake, owner: AudioSessionOwner(), note: { _, _ in })
    let session = try await engine.start()
    #expect(!fake.events.contains(.deactivated))
    await session.stop()
  }
}

struct VoiceTranscriptTests {
  @Test func revisionsUpdateLinesInsteadOfAppending() {
    var tail = VoiceTranscriptTail()
    #expect(tail.record(.user, "can you look at, uh, the failing test", id: "item_1") == .added)
    #expect(tail.record(.assistant, "On it - checking the failure.") == .added)
    #expect(tail.record(.user, "can you look at the failing test in the calculus session", id: "item_1") == .updated)
    #expect(tail.record(.user, "can you look at the failing test in the calculus session", id: "item_1") == .duplicate)
    #expect(tail.record(.user, "   ", id: "item_2") == .empty)
    #expect(tail.lines == [
      "user: can you look at the failing test in the calculus session",
      "assistant: On it - checking the failure.",
    ])
  }

  @Test func captureDeliversOnlyNewOrRevisedLinesAndMarksUpdates() {
    var tail = VoiceTranscriptTail()
    tail.record(.user, "first request", id: "a")
    let first = tail.capture()
    #expect(first.lines == ["user: first request"])
    tail.accept(first)

    #expect(tail.capture().lines.isEmpty)
    tail.record(.user, "first request, but only the tests", id: "a")
    tail.record(.assistant, "Sure.")
    let second = tail.capture()
    #expect(second.lines == ["user (updated utterance): first request, but only the tests", "assistant: Sure."])

    // A failed admission releases the reservation so the next capture retries it.
    tail.release(second)
    #expect(tail.capture().lines == second.lines)
  }

  @Test func evictionKeepsDeliveredContextBoundedAndRefusesEvictedIDs() {
    var tail = VoiceTranscriptTail()
    for index in 0..<20 {
      tail.record(.user, "line \(index)", id: "id_\(index)")
      tail.accept(tail.capture())
    }
    #expect(tail.lines.count == VoiceTranscriptTail.maxLines)
    #expect(tail.lines.first == "user: line 8")
    #expect(tail.record(.user, "late revision", id: "id_0") == .outsideTail)
    var long = VoiceTranscriptTail()
    long.record(.user, String(repeating: "a", count: 1_500), id: "x")
    long.accept(long.capture())
    long.record(.user, String(repeating: "b", count: 1_500), id: "y")
    #expect(long.lines.count == 1)
    #expect(long.lines.first?.hasPrefix("user: bbb") == true)
    #expect(long.record(.user, "late revision", id: "x") == .outsideTail)
  }

  /// The bounds cap only delivered context and the continuity tail: what was
  /// said since the previous delegation is its request, and arrives whole.
  @Test func undeliveredWordsAreNeverTruncated() {
    var tail = VoiceTranscriptTail()
    let utterances = (0..<20).map { "sentence \($0) " + String(repeating: "word ", count: 60) }
    for (index, utterance) in utterances.enumerated() {
      tail.record(.user, utterance, id: "u\(index)")
      tail.record(.assistant, "Mm-hm.")
    }
    let capture = tail.capture()
    #expect(capture.userText.count > VoiceTranscriptTail.maxCharacters)
    #expect(capture.userWords == utterances.map { $0.trimmingCharacters(in: .whitespaces) })
    #expect(capture.lines.count == 40)
    // The continuity tail stays bounded.
    #expect(tail.lines.count <= VoiceTranscriptTail.maxLines)
    #expect(tail.lines.joined(separator: "\n").count <= VoiceTranscriptTail.maxCharacters)

    // Once delivered, it's only context and is bounded again.
    tail.accept(capture)
    tail.record(.user, "and run the tests", id: "next")
    #expect(tail.capture().userText == "and run the tests")
    #expect(tail.record(.user, "late revision", id: "u0") == .outsideTail)

    // One utterance longer than the bound arrives whole.
    var single = VoiceTranscriptTail()
    let dictated = String(repeating: "dictated message ", count: 300).trimmingCharacters(in: .whitespaces)
    #expect(single.record(.user, dictated, id: "long") == .added)
    #expect(single.capture().userText == dictated)
  }

  @Test func anUtteranceLongerThanTheBoundStaysAndKeepsGrowing() {
    var tail = VoiceTranscriptTail()
    tail.record(.user, "earlier ask", id: "a")
    let long = (0..<400).map { "word\($0)" }.joined(separator: " ")
    #expect(long.count > VoiceTranscriptTail.maxCharacters)
    tail.record(.user, long, id: "u")
    let first = tail.capture()
    #expect(first.userText == "earlier ask " + long)
    tail.accept(first)

    // The continuity tail keeps the newest line, its start elided.
    let lines = tail.lines
    #expect(lines.count == 1)
    #expect(lines[0].hasPrefix("user: …"))
    #expect(lines[0].hasSuffix("word399"))
    #expect(lines[0].count == VoiceTranscriptTail.maxCharacters)

    // Delivered and over the bound, it still takes its revisions.
    #expect(tail.record(.user, long + " and more words", id: "u") == .updated)
    #expect(tail.capture().userText == "and more words")
  }

  @Test func undeliveredSpeechIsBoundedAndSaysWhatItDropped() {
    var tail = VoiceTranscriptTail()
    for index in 0..<70 {
      tail.record(.user, "turn \(index)", id: "t\(index)")
    }
    let capture = tail.capture()
    #expect(capture.lines.count == VoiceTranscriptTail.maxUndeliveredEntries + 1)
    #expect(capture.lines.first == VoiceTranscriptTail.omittedNote)
    #expect(capture.userWords.first == VoiceTranscriptTail.omittedNote)
    #expect(capture.userWords.dropFirst().first == "turn 10")
    #expect(capture.userWords.last == "turn 69")
    // A failed admission brings the note back with the lines.
    tail.release(capture)
    #expect(tail.capture().lines.first == VoiceTranscriptTail.omittedNote)

    var long = VoiceTranscriptTail()
    for index in 0..<3 {
      long.record(.user, String(repeating: "\(index)", count: 9_000), id: "l\(index)")
    }
    let kept = long.capture()
    #expect(kept.lines.first == VoiceTranscriptTail.omittedNote)
    #expect(kept.userWords.dropFirst().map(\.first) == ["1", "2"])
    long.accept(kept)
    long.record(.user, "next", id: "n")
    #expect(long.capture().lines == ["user: next"], "The note travels once")
  }

  /// A backchannel after a very long request never pushes the request out:
  /// what's sent is the user's words, and the continuity tail keeps them.
  @Test func aBackchannelNeverDisplacesALongRequest() {
    let request = (0..<3_000).map { "word\($0)" }.joined(separator: " ")
    #expect(request.count > VoiceTranscriptTail.maxUndeliveredCharacters)
    var tail = VoiceTranscriptTail()
    tail.record(.user, request, id: "u")
    tail.record(.assistant, "Mm-hm.")
    let capture = tail.capture()
    #expect(capture.userText == request)
    #expect(capture.lines == ["user: \(request)", "assistant: Mm-hm."])

    let lines = tail.lines
    #expect(lines.count == 2)
    #expect(lines[0].hasPrefix("user: …") && lines[0].hasSuffix("word2999"))
    #expect(lines[1] == "assistant: Mm-hm.")
    #expect(lines.joined(separator: "\n").count <= VoiceTranscriptTail.maxCharacters)

    // An earlier turn over the bound goes, and the request says so but keeps its words.
    var earlier = VoiceTranscriptTail()
    earlier.record(.user, "first ask", id: "a")
    earlier.record(.user, request, id: "u")
    earlier.record(.assistant, "Mm-hm.")
    let kept = earlier.capture()
    #expect(kept.userWords == [VoiceTranscriptTail.omittedNote, request])
    #expect(kept.lines.first == VoiceTranscriptTail.omittedNote)
    #expect(kept.lines.dropFirst().first == "user: \(request)")
  }

  @Test func evictionDuringAdmissionAcceptsOnlyCapturedLines() {
    var tail = VoiceTranscriptTail()
    for index in 0..<VoiceTranscriptTail.maxLines {
      tail.record(.user, "line \(index)", id: "id_\(index)")
    }
    let admitted = tail.capture()
    // New speech evicts the oldest line while the admission is in flight.
    tail.record(.assistant, "Looking now.")
    tail.accept(admitted)
    #expect(tail.capture().lines == ["assistant: Looking now."])
  }

  @Test func releasingAfterEvictionKeepsOverlappingReservations() {
    var tail = VoiceTranscriptTail()
    for index in 0..<VoiceTranscriptTail.maxLines {
      tail.record(.user, "line \(index)", id: "id_\(index)")
    }
    let first = tail.capture()
    tail.record(.user, "line 1, revised", id: "id_1")
    tail.record(.user, "line 12", id: "id_12")
    let second = tail.capture()
    #expect(second.lines == ["user: line 1, revised", "user: line 12"])

    tail.release(first)
    // The first capture's lines return, none lost to the bound; the second
    // still holds its own.
    #expect(tail.capture().lines == ([0] + Array(2..<VoiceTranscriptTail.maxLines)).map { "user: line \($0)" })
    tail.accept(second)
    #expect(tail.capture().lines.isEmpty)
    tail.record(.user, "line 12, revised", id: "id_12")
    #expect(tail.capture().lines == ["user (updated utterance): line 12, revised"])
  }

  @Test func revisionsRespectTheCharacterBound() {
    var tail = VoiceTranscriptTail()
    tail.record(.user, "short", id: "x")
    tail.record(.user, "brief", id: "y")
    tail.accept(tail.capture())
    #expect(tail.record(.user, String(repeating: "y", count: 1_990), id: "y") == .updated)
    #expect(tail.lines.count == 1)
    #expect(tail.lines.first?.hasPrefix("user: yyy") == true)
    #expect(tail.lines.joined(separator: "\n").count <= VoiceTranscriptTail.maxCharacters)
    #expect(tail.record(.user, "late revision", id: "x") == .outsideTail)
  }

  @Test func handoffMatchesPluginShapeAndBoundsReplies() throws {
    let text = VoiceHandoff.format(instruction: "Inspect the failing test.", transcriptDelta: ["user: look at the failing test"])
    #expect(text.hasPrefix(VoiceHandoff.header + "\n{"))
    let decoded = try #require(handoffBody(text))
    #expect(decoded["instruction"] == .string("Inspect the failing test."))
    #expect(decoded["transcript_delta"] == .array([.string("user: look at the failing test")]))

    #expect(VoiceHandoff.completion("  ") == "[COMPLETE] OpenCode finished without a text reply.")
    #expect(VoiceHandoff.completion(String(repeating: "x", count: VoiceHandoff.replyLimit + 400)).count == "[COMPLETE] ".count + VoiceHandoff.replyLimit)

    let codeBlock = "```swift\n" + String(repeating: "let value = 42\n", count: 120) + "```"
    let replyWithCode = "Updated the parser.\n\n\(codeBlock)\n\nAll 42 tests in the suite now pass."
    let completion = VoiceHandoff.completion(replyWithCode)
    #expect(completion.contains("Updated the parser."))
    #expect(completion.contains("All 42 tests in the suite now pass."))
    #expect(!completion.contains("let value = 42"))
    #expect(LiveContentChunker.commentaryChunks(from: completion).first?.contains("All 42 tests in the suite now pass.") == true)
    #expect(VoiceHandoff.completion(codeBlock) == "[COMPLETE] The session returned a code block in the transcript.")
  }

  /// A watched session's long reply, a walkthrough the user asked for, reaches
  /// the voice agent whole (it was cut at 1,600 characters until Nov 7).
  @Test func aWatchedSessionsLongReplyIsNotCut() {
    let reply = (1...150).map { "Part \($0) of the explanation." }.joined(separator: " ")
    #expect(reply.count > 4_000)
    #expect(ReplyWatch.Outcome.replied(reply).notice(for: "HOME").hasSuffix("Its reply: \(reply)"))
  }

  @Test func userWordsAreWhatWasSaidSinceThePreviousDelegation() {
    var tail = VoiceTranscriptTail()
    tail.record(.user, "check why the upload test", id: "u1")
    let first = tail.capture()
    #expect(first.userText == "check why the upload test")
    tail.accept(first)

    // The same utterance kept going after it was delegated: only its new words
    // are new, though the line travels whole as context.
    tail.record(.user, "check why the upload test fails on staging", id: "u1")
    tail.record(.assistant, "Checking the upload test.")
    tail.record(.user, "actually only the last run", id: "u2")
    let second = tail.capture()
    #expect(second.userText == "fails on staging actually only the last run")
    #expect(second.lines.first == "user (updated utterance): check why the upload test fails on staging")

    // While that capture is in flight, a later capture starts from what it took.
    tail.record(.user, "actually only the last run on CI", id: "u2")
    let third = tail.capture()
    #expect(third.userText == "on CI")
    tail.accept(second)
    tail.accept(third)

    // A revision that rewrote the utterance travels whole.
    tail.record(.user, "actually just the latest run", id: "u2")
    #expect(tail.capture().userText == "actually just the latest run")
  }

  @Test func previousTailRestoresAsAlreadySentContext() {
    var tail = VoiceTranscriptTail(lines: ["user: earlier ask", "assistant: earlier answer"])
    #expect(tail.capture().lines.isEmpty)
    tail.record(.user, "new ask", id: "n")
    #expect(tail.capture().lines == ["user: new ask"])
  }
}
