import CoreHaptics
import Dependencies
import Foundation
import Synchronization
import Testing
@testable import OpenCode

/// The call's haptics land with its sounds and its sweep.
struct VoiceHapticTests {
  private typealias Scan = DotScopeSimulation.Scan
  private let widths: [Float] = [360, 408, 440]
  private let origins: [Float] = [0, 0.2, 0.5, 0.8, 1]
  /// Where the beam is as it launches out of the call button: its progress and overshoot.
  private let launches: [(origin: Float, overshoot: Float)] = [Float(0), 0.03, 0.12, 0.3].map { elapsed in
    let beam = DotScopeSimulation.Scan.connectingBeam(elapsed: elapsed)
    return (beam.progress, beam.overshoot)
  }
  /// Output latency the patterns are offset by; any value works, the patterns must carry it through.
  private let audioDelay = 0.023

  /// When a sound first swings to half its loudest sample, read straight off the samples.
  private func halfPeakOnset(_ samples: [Float]) -> Double {
    let peak = samples.map(abs).max() ?? 0
    let index = samples.firstIndex { abs($0) >= 0.5 * peak } ?? 0
    return Double(index) / PCM.sampleRate
  }

  // MARK: Sounds

  @Test(arguments: [VoiceCallCue.connect, .hangUp])
  func envelopeFindsEachCuesAttack(_ cue: VoiceCallCue) {
    let samples = VoiceCallSoundBank.samples(cue)
    let envelope = VoiceHapticDesign.envelope(for: cue)
    // Connect strikes at once; the hang-up's air swells in over 50 ms.
    #expect(envelope.onset < 0.03, "\(cue) onset \(envelope.onset)")
    #expect(abs(envelope.onset - halfPeakOnset(samples)) < 0.005, "\(cue) onset disagrees with its samples")
    #expect(envelope.peak >= envelope.onset)
    let length = Double(samples.count) / PCM.sampleRate
    #expect(envelope.end > envelope.peak && envelope.end <= length)
    #expect(envelope.level(at: envelope.end + 0.01) < VoiceCueEnvelope.floor)
  }

  @Test func connectAndHangUpRingAsLongAsTheirSounds() {
    let connect = VoiceHapticDesign.envelope(for: .connect)
    let hangUp = VoiceHapticDesign.envelope(for: .hangUp)
    // −30 dB of each: Wisp's 0.96 s connect bell and 0.38 s hang-up.
    #expect(connect.end > 0.6 && connect.end <= 0.96)
    #expect(hangUp.end > 0.3 && hangUp.end <= 0.38)
  }

  // MARK: Connecting

  @Test func ticksLandAtEachTurnaroundAsItsHeard() {
    for cue in [DotScopeSimulation.Cue.sweepRight, .sweepLeft] {
      let pattern = VoiceHapticDesign.tick(cue, audioDelay: audioDelay)
      #expect(pattern.shaped.isEmpty)
      #expect(pattern.transients == [audioDelay])
    }
    // The left turnaround ticks crisper than the right.
    let right = VoiceHapticDesign.tick(.sweepRight, audioDelay: 0).events[0]
    let left = VoiceHapticDesign.tick(.sweepLeft, audioDelay: 0).events[0]
    #expect(left.sharpness > right.sharpness)
    #expect(right.sharpness > 0.3)
  }

  @Test func ticksAreScheduledAPassAheadForEveryPingAtTheBeamsTurnaround() {
    var scheduler = DotScopeSimulation.SoundScheduler()
    scheduler.setStage(.connecting)
    var predicted: [(cue: DotScopeSimulation.Cue, elapsed: Double)] = []
    var heard: [(cue: DotScopeSimulation.Cue, elapsed: Double)] = []
    var lastPass: Int?
    for _ in 0..<3_500 {
      if let ring = scheduler.nextRing, ring.pass != lastPass {
        lastPass = ring.pass
        predicted.append((ring.cue, ring.elapsed))
      }
      scheduler.advance(by: 0.001)
      for cue in scheduler.poll() { heard.append((cue, scheduler.elapsed)) }
    }
    #expect(heard.count >= 6)
    for (index, ping) in heard.enumerated() {
      #expect(predicted[index].cue == ping.cue)
      #expect(abs(predicted[index].elapsed - ping.elapsed) <= 0.0011)
      // Each ping is at a turnaround, from the first one after the launch
      // out of the call button: the beam at one end of its span.
      let turnaround = Double(index + 1) * Double(Scan.sweepPass)
      #expect(abs(ping.elapsed - turnaround - DotScopeSimulation.SoundScheduler.passOffset) <= 0.0011)
      let beam = Scan.connectingBeam(elapsed: Float(turnaround))
      #expect(abs(beam.progress - (index % 2 == 0 ? 0 : 1)) < 1e-3)
    }
  }

  // MARK: Connect

  @Test func bloomArrivalsMatchTheSweepPositions() {
    for width in widths {
      for (origin, overshoot) in origins.map({ ($0, Float(0)) }) + launches {
        let arrivals = Scan.bloomArrivals(origin: origin, overshoot: overshoot, width: width)
        let x0 = Scan.beamX(progress: origin, width: width) + overshoot
        let edge = DotScopeSimulation.windowInset
        let span = width + 20
        // Each front unfolds with `passPosition`: it reaches its edge when that
        // function has covered the distance to it.
        let toMute = min(1, max(0, (x0 - edge) / span))
        let toEnd = min(1, max(0, (width - edge - x0) / span))
        #expect(abs(Scan.passPosition(arrivals.mute / Scan.bloomDuration) - toMute) < 0.002, "Mute at \(width)/\(origin)/\(overshoot)")
        #expect(abs(Scan.passPosition(arrivals.end / Scan.bloomDuration) - toEnd) < 0.002, "End at \(width)/\(origin)/\(overshoot)")
      }
    }
  }

  @Test func connectStrikesWithItsCueAndTapsAsEachFrontArrives() {
    let envelope = VoiceHapticDesign.envelope(for: .connect)
    let strike = audioDelay + envelope.onset
    for width in widths {
      for origin in origins {
        let pattern = VoiceHapticDesign.connect(audioDelay: audioDelay, origin: origin, width: width)
        #expect(abs(pattern.transients[0] - strike) < 1e-9)
        #expect(abs(strike - (audioDelay + halfPeakOnset(VoiceCallSoundBank.samples(.connect)))) < 0.005)

        let arrivals = Scan.bloomArrivals(origin: origin, width: width)
        let expected = [arrivals.mute, arrivals.end]
          .map { VoiceHapticDesign.displayDelay + Double($0) }
          .filter { $0 > strike + VoiceHapticDesign.minimumGap }
          .sorted()
        let taps = Array(pattern.transients.dropFirst())
        if expected.count == 2, expected[1] - expected[0] < VoiceHapticDesign.minimumGap {
          #expect(taps.count == 1)
          #expect(abs(taps[0] - (expected[0] + expected[1]) / 2) < 1e-9)
        } else {
          #expect(taps.count == expected.count, "\(width)/\(origin): \(taps) vs \(expected)")
          for (tap, arrival) in zip(taps, expected) { #expect(abs(tap - arrival) < 1e-9) }
        }
      }
    }
    // From the left turnaround, Mute is already reached and End is a long way off.
    let fromLeft = VoiceHapticDesign.connect(audioDelay: audioDelay, origin: 0, width: 408)
    #expect(fromLeft.transients.count == 2)
    #expect(fromLeft.transients[1] > 0.25)
    // From the middle both fronts arrive together.
    #expect(VoiceHapticDesign.connect(audioDelay: audioDelay, origin: 0.5, width: 408).transients.count == 2)
  }

  @Test func connectSwellFollowsItsCuesEnvelope() {
    let envelope = VoiceHapticDesign.envelope(for: .connect)
    let pattern = VoiceHapticDesign.connect(audioDelay: audioDelay, origin: 0.4, width: 408)
    let swell = pattern.shaped[0]
    #expect(abs(swell.time - (audioDelay + envelope.onset)) < 1e-9)
    #expect(abs(swell.end - (audioDelay + envelope.end)) < 1e-9)
    #expect(pattern.intensity.count <= VoiceHapticPattern.maxCurvePoints)
    #expect(pattern.sharpness.count <= VoiceHapticPattern.maxCurvePoints)
    for point in pattern.intensity.dropLast() {
      #expect(abs(point.value - envelope.level(at: point.time - audioDelay).squareRoot()) < 1e-6)
    }
    #expect(pattern.intensity.last?.value == 0)
    // Loudest as the ninth joins the root, then decaying.
    let loudest = pattern.intensity.max { $0.value < $1.value }!
    #expect(envelope.level(at: loudest.time - audioDelay) > 0.75)
    #expect(loudest.time - audioDelay < envelope.end / 2)
    // Brightens as the fronts spread, settling as the bloom completes.
    #expect(zip(pattern.sharpness, pattern.sharpness.dropFirst()).allSatisfy { $0.value < $1.value })
    #expect(abs(pattern.sharpness.last!.time - VoiceHapticDesign.displayDelay - Double(Scan.bloomDuration)) < 1e-6)
  }

  // MARK: Hang-up

  @Test func hangUpLandsAsTheSweepReachesEnd() throws {
    let cases = [(true, Float(0), Float(0))] + origins.map { (false, $0, Float(0)) } + launches.map { (false, $0.origin, $0.overshoot) }
    for width in widths {
      for (drawn, origin, overshoot) in cases {
        let target = width - DotScopeSimulation.windowInset
        let arrival = Double(Scan.endingArrival(drawn: drawn, origin: origin, overshoot: overshoot, width: width))
        if !drawn, Scan.beamX(progress: origin, width: width) + overshoot >= target {
          #expect(arrival == 0)
          continue
        }
        let start = drawn ? Scan.endingStart : Scan.beamX(progress: origin, width: width) + overshoot
        let covered = min(1, max(0, (target - start) / (width - Scan.endingStop - start)))
        #expect(abs(Scan.passPosition(Float(arrival) / Scan.endingPass) - covered) < 0.002, "\(width)/\(drawn)/\(origin)/\(overshoot)")
        // It lands while the pulse is still lit.
        #expect(arrival < 0.5)
        let pattern = VoiceHapticDesign.hangUp(drawn: drawn, origin: origin, overshoot: overshoot, width: width)
        #expect(abs(pattern.transients[0] - (VoiceHapticDesign.displayDelay + arrival)) < 1e-9)
        let pulse = try #require(pattern.events.first { !$0.isTransient })
        #expect(pulse.time == pattern.transients[0] && pulse.decay != nil)
        #expect(pulse.intensity < 0.5 && pulse.sharpness < 0.3)
      }
    }
  }

  @Test func glideRumblesWithItsSoundAndDullsAsItFalls() {
    let envelope = VoiceHapticDesign.envelope(for: .hangUp)
    let pattern = VoiceHapticDesign.glide(audioDelay: audioDelay)
    #expect(pattern.events.isEmpty)
    #expect(abs(pattern.shaped[0].time - (audioDelay + halfPeakOnset(VoiceCallSoundBank.samples(.hangUp)))) < 0.003)
    #expect(abs(pattern.shaped[0].end - (audioDelay + envelope.end)) < 1e-9)
    #expect(pattern.intensity.count <= VoiceHapticPattern.maxCurvePoints)
    #expect(abs(pattern.sharpness.first!.value) < 0.02)
    #expect(zip(pattern.sharpness, pattern.sharpness.dropFirst()).allSatisfy { $0.value >= $1.value - 1e-6 })
    #expect(pattern.sharpness.last!.value < -0.1)
  }

  @Test func controlsAreDistinct() throws {
    let muted = try #require(VoiceHapticDesign.control(.muted)).events[0]
    let unmuted = try #require(VoiceHapticDesign.control(.unmuted)).events[0]
    #expect(muted.time == 0 && unmuted.time == 0)
    #expect(muted.sharpness < unmuted.sharpness)
    #expect(VoiceHapticDesign.control(.sweepPass) == nil)
  }

  // MARK: Playback

  @Test func aLatePatternPlaysWhatIsLeft() {
    let pattern = VoiceHapticDesign.connect(audioDelay: audioDelay, origin: 0, width: 408)
    #expect(pattern.late(by: 0) == pattern)
    let late = pattern.late(by: 0.1)
    // The strike was missed by more than a moment; the arrival tap still comes, 0.1 s sooner.
    #expect(late.transients == pattern.transients.dropFirst().map { $0 - 0.1 })
    #expect(late.shaped[0].time == 0)
    #expect(abs(late.shaped[0].end - (pattern.shaped[0].end - 0.1)) < 1e-9)
    #expect(late.intensity.first?.time == 0)
    let slightly = VoiceHapticDesign.tick(.sweepRight, audioDelay: 0).late(by: 0.02)
    #expect(slightly.transients == [0])
    #expect(VoiceHapticDesign.tick(.sweepRight, audioDelay: 0).late(by: 0.2).isEmpty)
  }

  @Test func patternsBecomeCorePatterns() throws {
    #expect(try VoiceHapticDesign.connect(audioDelay: audioDelay, origin: 0.3, width: 408).corePatterns().count == 2)
    #expect(try VoiceHapticDesign.glide(audioDelay: audioDelay).corePatterns().count == 1)
    #expect(try VoiceHapticDesign.hangUp(drawn: true, origin: 0, width: 408).corePatterns().count == 1)
    #expect(try VoiceHapticDesign.tick(.sweepLeft, audioDelay: audioDelay).corePatterns().count == 1)
  }
}

/// A call's audio teardown never cuts off whatever claimed the session after it.
@MainActor
struct VoiceCallTeardownTests {
  @Test func dictationStartedAfterACallKeepsTheSession() async {
    let owner = AudioSessionOwner()
    let deactivated = LockIsolated(false)
    let call = owner.holder { deactivated.setValue(true) }
    let dictation = owner.holder { deactivated.setValue(true) }
    try? call.activate {}
    try? dictation.activate {}
    call.release()
    #expect(!deactivated.value)
    dictation.release()
    #expect(deactivated.value)
  }

  @Test func anUnclaimedSessionIsDeactivatedOnceHapticsFinish() async {
    let owner = AudioSessionOwner()
    let order = LockIsolated<[String]>([])
    let call = owner.holder { order.withValue { $0.append("deactivate") } }
    try? call.activate {}
    order.withValue { $0.append("haptics") }
    call.release()
    #expect(order.value == ["haptics", "deactivate"])
  }

  @Test func endingACallReleasesItsHapticEngineAndANewCallKeepsIt() async {
    let engine = VoiceHapticEngine()
    engine.prepare()
    #expect(engine.isCallActive)
    engine.endCall()
    #expect(!engine.isCallActive)
    // The next call starts before the last one's teardown finishes.
    engine.prepare()
    await engine.finish()
    #expect(engine.isCallActive)
  }
}

/// A tick requested a pass ahead must not play once the call has moved on.
@MainActor
struct VoiceTickRaceTests {
  private func connecting() -> (VoiceCallSounds, UUID, LiveHaptics) {
    let sounds = VoiceCallSounds()
    let id = UUID()
    sounds.startCallClock(id: id) { _ in }
    return (sounds, id, LiveHaptics(isActive: { true }, sounds: sounds))
  }

  @Test func aTickRacingAHangUpNeverPlays() {
    let (sounds, id, haptics) = connecting()
    #expect(haptics.voiceTick(.sweepRight, at: .now + .seconds(0.5), audioDelay: 0))
    // End tapped while the next pass's tick was on its way to the main actor.
    haptics.voice(.ended)
    #expect(!sounds.ticksAreDue)
    #expect(!haptics.voiceTick(.sweepLeft, at: .now + .seconds(0.5), audioDelay: 0))
    _ = sounds.endCallClock(id: id, playEndCue: false)
  }

  @Test func aTickRacingTheConnectOrAnEndedCallNeverPlays() {
    let (sounds, id, haptics) = connecting()
    sounds.noteConnected(id: id)
    #expect(!haptics.voiceTick(.sweepLeft, at: .now + .seconds(0.5), audioDelay: 0))

    let (other, otherID, otherHaptics) = connecting()
    _ = other.endCallClock(id: otherID, playEndCue: false)
    #expect(!otherHaptics.voiceTick(.sweepLeft, at: .now + .seconds(0.5), audioDelay: 0))
    _ = sounds.endCallClock(id: id, playEndCue: false)
  }
}

/// The scanner runs from the tap; the call clock joins its timeline once the
/// audio engine is up, playing the call start then, and turnarounds passed
/// during startup don't tick.
@MainActor
struct VoiceCallStartupTests {
  private func waitUntil(_ deadline: ContinuousClock.Instant) async throws {
    try await Task.sleep(until: deadline, clock: .continuous)
  }

  @Test func connectingRunsFromTheTapBeforeTheEngineIsUp() async throws {
    let sounds = VoiceCallSounds()
    let tapped = ContinuousClock.now
    sounds.recordHaptic(.callStarted)
    let first = try #require(sounds.stageElapsed(for: .connecting))
    try await waitUntil(tapped + .milliseconds(80))
    let later = try #require(sounds.stageElapsed(for: .connecting))
    #expect(first < 0.05)
    #expect(later >= 0.08 && later < 0.5, "No hold while the engine starts: \(first) → \(later)")
    // A hang-up now sweeps the launching beam out from where it is.
    let ending = sounds.endingShape()
    #expect(!ending.drawn && ending.overshoot > 0)
  }

  @Test func noTickForATurnaroundPassedBeforeTheEngineWasReady() async throws {
    let sounds = VoiceCallSounds()
    let played = Mutex(0)
    let tapped = ContinuousClock.now
    sounds.recordHaptic(.callStarted)
    // The engine takes past the first turnaround (Mute, 0.57 s) to start.
    let ready = tapped + .seconds(DotScopeSimulation.SoundScheduler.pingTime(1) + 0.08)
    try await waitUntil(ready)
    let id = UUID()
    sounds.startCallClock(id: id) { _ in played.withLock { $0 += 1 } }
    let adopted = try #require(sounds.stageElapsed(for: .connecting))
    #expect(adopted >= 0.64, "The call clock adopts the scanner's timeline: \(adopted)")
    #expect(played.withLock { $0 } == 1, "The call start plays as the engine is up")
    try await waitUntil(ready + .milliseconds(150))
    #expect(sounds.snapshot().scheduledCues.isEmpty, "The missed turnaround doesn't tick")

    // The first tick is the next turnaround the beam reaches: End's, at 1.12 s.
    try await waitUntil(tapped + .seconds(DotScopeSimulation.SoundScheduler.pingTime(2) + 0.2))
    let snapshot = sounds.snapshot()
    _ = sounds.endCallClock(id: id, playEndCue: false)
    #expect(snapshot.scheduledCues.map(\.cue) == [.sweepLeft])
    let ping = try #require(snapshot.scheduledCues.first)
    #expect(abs(ping.time - DotScopeSimulation.SoundScheduler.pingTime(2)) < 0.1, "On the tap's timeline: \(ping.time)")
    #expect(snapshot.hapticEvents.map(\.haptic) == [.callStarted, .sweepPass])
    #expect(played.withLock { $0 } == 1, "Turnarounds make no sound over the connecting loop")
  }

  @Test func theFirstCueIsReportedOnceFromTheTap() async throws {
    let sounds = VoiceCallSounds()
    let reports = AsyncStream.makeStream(of: VoiceCallSounds.FirstCue.self)
    let tapped = ContinuousClock.now
    sounds.recordHaptic(.callStarted)
    // Audio up well before the first turnaround (Mute, 0.57 s).
    try await waitUntil(tapped + .milliseconds(200))
    let id = UUID()
    sounds.startCallClock(id: id, latency: 0.03, reportFirstCue: { reports.continuation.yield($0) }) { _ in }
    var iterator = reports.stream.makeAsyncIterator()
    let first = try #require(await iterator.next())
    #expect(first.cue == .callStart)
    #expect(abs(first.milliseconds - (first.audioReadyMilliseconds + 30)) < 10, "Tap → call start heard: \(first.milliseconds) ms")
    #expect(first.audioReadyMilliseconds >= 200 && first.audioReadyMilliseconds < 300)
    #expect(first.logLine.hasPrefix("Call cue: first call_start heard"))

    // The connect cue after it is not a first cue.
    sounds.noteConnected(id: id)
    _ = sounds.endCallClock(id: id, playEndCue: false)
    reports.continuation.finish()
    #expect(await iterator.next() == nil)
  }

  @Test func aHangUpBeforeTheEngineOnASecondCallSweepsFromTheHangUp() async throws {
    let sounds = VoiceCallSounds()
    let first = UUID()
    sounds.recordHaptic(.callStarted)
    sounds.startCallClock(id: first) { _ in }
    _ = sounds.endCallClock(id: first, playEndCue: false)
    try await Task.sleep(for: .milliseconds(300))

    // The second call is hung up during preflight.
    sounds.recordHaptic(.callStarted)
    #expect(sounds.stageElapsed(for: .ending) == nil, "The last call's ending no longer shows")
    try await Task.sleep(for: .milliseconds(60))
    sounds.recordHaptic(.ended)
    let ending = try #require(sounds.stageElapsed(for: .ending))
    #expect(ending < 0.05, "The sweep runs from this hang-up, not the last call's: \(ending)")
    #expect(sounds.stageElapsed(for: .connecting) == nil)
    // Its cancelled start leaves the sweep running.
    sounds.cancelPendingStart()
    #expect(try #require(sounds.stageElapsed(for: .ending)) < 0.1)
  }

  @Test func aFailedPreflightLeavesTheNextCallToStartFresh() async throws {
    let sounds = VoiceCallSounds()
    // Tapped while the app wasn't active: nothing plays, but the scanner's timeline starts.
    let haptics = LiveHaptics(isActive: { false }, sounds: sounds, voiceEngine: VoiceHangUpEngineTests.Engine())
    haptics.voice(.callStarted)
    #expect(sounds.stageElapsed(for: .connecting) != nil)
    try await Task.sleep(for: .milliseconds(200))

    // Preflight failed.
    sounds.cancelPendingStart()
    #expect(sounds.stageElapsed(for: .connecting) == nil, "Connecting stops with the failed start")

    // The next call's clock doesn't inherit the failed one's tap.
    let id = UUID()
    sounds.startCallClock(id: id) { _ in }
    let snapshot = sounds.snapshot()
    let elapsed = try #require(sounds.stageElapsed(for: .connecting))
    _ = sounds.endCallClock(id: id, playEndCue: false)
    #expect(elapsed < 0.05, "\(elapsed)")
    #expect(snapshot.hapticEvents.isEmpty)
  }

  @Test(arguments: [VoiceAudioError.microphoneDenied as any Error, CancellationError()])
  func aDeniedMicrophoneOrCancelledStartEndsThePendingStart(failure: any Error) async throws {
    let sounds = VoiceCallSounds()
    sounds.recordHaptic(.callStarted)
    await #expect(throws: (any Error).self) {
      try await sounds.pendingStart { () async throws -> Void in throw failure }
    }
    #expect(sounds.stageElapsed(for: .connecting) == nil)
    let id = UUID()
    sounds.startCallClock(id: id) { _ in }
    let snapshot = sounds.snapshot()
    _ = sounds.endCallClock(id: id, playEndCue: false)
    #expect(snapshot.hapticEvents.isEmpty, "The next call doesn't adopt the failed start's tap")
  }

  @Test func aStartFailingAfterANewerTapLeavesThatTapAlone() async throws {
    let sounds = VoiceCallSounds()
    sounds.recordHaptic(.callStarted)
    await #expect(throws: CancellationError.self) {
      try await sounds.pendingStart { () async throws -> Void in
        try await Task.sleep(for: .milliseconds(10))
        // A newer call was tapped while this start was still in flight.
        sounds.recordHaptic(.callStarted)
        throw CancellationError()
      }
    }
    #expect(sounds.stageElapsed(for: .connecting) != nil)
  }

  @Test func aHangUpBeforeTheEngineSweepsTheLaunchingBeamFromWhereItIs() async throws {
    let sounds = VoiceCallSounds()
    let engine = VoiceHangUpEngineTests.Engine()
    // Kept for a call so the hang-up's pattern can be read back.
    engine.isCallActive = true
    let haptics = LiveHaptics(isActive: { true }, sounds: sounds, voiceEngine: engine)
    let tapped = ContinuousClock.now
    haptics.voice(.callStarted)
    try await waitUntil(tapped + .milliseconds(100))
    haptics.voice(.ended)
    let pattern = try #require(engine.plays.last)
    let width: Float = 400
    #expect(pattern != VoiceHapticDesign.hangUp(drawn: true, origin: 0, width: width), "It sweeps the beam, not a braid")
    func arrival(_ elapsed: Float) -> Double {
      let beam = DotScopeSimulation.Scan.connectingBeam(elapsed: elapsed)
      return VoiceHapticDesign.hangUp(drawn: false, origin: beam.progress, overshoot: beam.overshoot, width: width).transients[0]
    }
    let landed = try #require(pattern.transients.first)
    #expect(landed >= arrival(0.1) - 1e-6 && landed <= arrival(0.3), "From where the beam was at the hang-up: \(landed)")
  }
}

/// The Core Haptics engine plays only for a call whose clock is running.
@MainActor
struct VoiceHangUpEngineTests {
  final class Engine: VoiceHapticPlaying {
    var isCallActive = false
    var plays: [VoiceHapticPattern] = []
    func prepare() { isCallActive = true }
    func play(_ pattern: VoiceHapticPattern, at anchor: ContinuousClock.Instant, kind: VoiceHapticEngine.Kind) -> Bool {
      plays.append(pattern)
      return true
    }
    func cancel(_ kind: VoiceHapticEngine.Kind) {}
    func endCall() { isCallActive = false }
    func finish() async {}
  }

  private func haptics(_ engine: Engine) -> LiveHaptics {
    LiveHaptics(isActive: { true }, sounds: VoiceCallSounds(), voiceEngine: engine)
  }

  /// End's press plays `.cancel` at once; the call's landing still follows
  /// as the sweep reaches End, unless it would land on top of the press.
  @Test func aPressedHangUpLandsOnlyClearOfThePress() {
    let engine = Engine()
    engine.isCallActive = true
    let haptics = haptics(engine)
    haptics.play(.cancel)
    #expect(haptics.voiceHangUp(drawn: true, origin: 0, width: 408, at: .now), "A braid's sweep lands well after the press")
    #expect(engine.plays.count == 1)
    haptics.play(.cancel)
    #expect(!haptics.voiceHangUp(drawn: false, origin: 1, overshoot: 20, width: 408, at: .now), "A beam already at End would land on the press")
    #expect(engine.plays.count == 1)
  }

  @Test func aHangUpBeforeTheCallClockFallsBackWithoutStartingTheEngine() {
    let engine = Engine()
    let haptics = haptics(engine)
    // An earlier call created and released the engine.
    haptics.prepareVoice()
    haptics.endVoiceCall()
    // The next call is hung up during preflight or the microphone prompt.
    #expect(!haptics.voiceHangUp(drawn: false, origin: 0.3, width: 408, at: .now))
    haptics.voice(.ended)
    haptics.voice(.muted)
    #expect(engine.plays.isEmpty)
  }

  @Test func aHangUpDuringACallPlaysOnTheEngine() {
    let engine = Engine()
    let haptics = haptics(engine)
    haptics.prepareVoice()
    #expect(haptics.voiceHangUp(drawn: true, origin: 0, width: 408, at: .now))
    #expect(engine.plays == [VoiceHapticDesign.hangUp(drawn: true, origin: 0, width: 408)])
    haptics.endVoiceCall()
  }
}
