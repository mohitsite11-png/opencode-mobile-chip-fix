import AVFoundation
import Dependencies
import Foundation
import Sharing
import Synchronization

/// Drives the call's sound cues (`VoiceCallCue`) and the scanner's haptics from a single
/// call-scoped clock and shares the active stage's start time with `DotScopeView` so
/// visuals and sound stay in sync across Reduce Motion, backgrounding, or view re-creation.
/// As in Wisp: the call start plays over the connecting loop; on connect the loop lets go
/// as the connect cue plays; tool cues play while live.
nonisolated final class VoiceCallSounds: Sendable {
  static let shared = VoiceCallSounds()

  struct ScheduledCue: Equatable, Sendable, Codable {
    var cue: DotScopeSimulation.Cue
    var time: Double
  }

  struct MeterSample: Equatable, Sendable, Codable {
    var time: Double
    var rms: Float
    var peak: Float
  }

  struct RecordedHaptic: Equatable, Sendable, Codable {
    var haptic: VoiceCallHaptic
    var time: Double
  }

  /// What the call's player rendered, for the lab: starved runs the
  /// scheduler saw, and silences inside speech the listener heard.
  struct PlaybackTelemetry: Equatable, Sendable, Codable {
    var buffers: Int
    var underruns: Int
    var renderedGaps: Int
    var renderedGapMilliseconds: Int
  }

  struct TelemetrySnapshot: Equatable, Sendable, Codable {
    var scheduledCues: [ScheduledCue]
    var meterSamples: [MeterSample]
    var hapticEvents: [RecordedHaptic] = []
    var playback: PlaybackTelemetry?
  }


  private struct State {
    var callID: UUID?
    var startedAt = ContinuousClock.now
    var stage: DotScopeSimulation.Stage?
    var stageStartedAt = ContinuousClock.now
    var scheduler = DotScopeSimulation.SoundScheduler()
    var playHandler: (@Sendable ([Float]) -> Void)?
    /// Starts (samples) or lets go of (nil) the connecting loop.
    var loopHandler: (@Sendable ([Float]?) -> Void)?
    /// Plays a tool cue unless speech is playing.
    var toolHandler: (@Sendable ([Float]) -> Void)?
    var toolThrottle = VoiceToolCueThrottle()
    var ringTask: Task<Void, Never>?
    var scheduledCues: [ScheduledCue] = []
    var meterSamples: [MeterSample] = []
    var hapticEvents: [RecordedHaptic] = []
    /// When the call button was tapped: the connecting scanner's timeline
    /// starts here, and the call clock adopts it once the engine is up.
    var tappedAt: ContinuousClock.Instant?
    /// How long a cue buffer scheduled now takes to be heard.
    var cueLatency: Double = 0
    /// The scope's width in points, for timing haptics to its wavefronts.
    var scopeWidth: Float = 400
    /// The connecting pass whose tick is already scheduled.
    var scheduledTickPass: Int?
    var hangUpHapticAt: ContinuousClock.Instant?
    var playback: PlaybackTelemetry?
    /// How long after the tap the call's audio was up, until its first cue
    /// is reported; nil without a tap or once reported.
    var audioReadyAfter: Double?
    var reportFirstCue: (@Sendable (FirstCue) -> Void)?
  }

  /// When the call's first sound was heard, measured from the tap.
  struct FirstCue: Equatable, Sendable {
    var cue: VoiceCallCue
    /// Tap → the cue's first sample leaving the output.
    var milliseconds: Int
    /// Tap → the call's audio engine running.
    var audioReadyMilliseconds: Int

    var logLine: String {
      "Call cue: first \(cue.rawValue) heard \(milliseconds) ms after the tap (audio up at \(audioReadyMilliseconds) ms)"
    }
  }


  /// How long a tap stays the timeline of the call it started: preflight,
  /// the microphone prompt, and the engine's startup all fall inside it.
  static let tapWindow: Duration = .seconds(30)
  /// How long the connecting loop takes to let go; the connect cue plays after it.
  static let loopRelease: Double = 0.03

  private let state = Mutex(State())
  private let ioQueue = DispatchQueue(label: "ai.opencode.voice.sound-telemetry", qos: .utility)

  var isTelemetryEnabled: Bool {
#if DEBUG
    if let path = ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_SOUND_LOG"], !path.isEmpty {
      return true
    }
#endif
    return false
  }

  func snapshot() -> TelemetrySnapshot {
    state.withLock {
      TelemetrySnapshot(
        scheduledCues: $0.scheduledCues,
        meterSamples: $0.meterSamples,
        hapticEvents: $0.hapticEvents,
        playback: $0.playback
      )
    }
  }

  func recordPlayback(_ playback: PlaybackTelemetry) {
    state.withLock { $0.playback = playback }
  }

  func recordHaptic(_ haptic: VoiceCallHaptic) {
    let now = ContinuousClock.now
    state.withLock {
      switch haptic {
      case .callStarted:
        $0.tappedAt = now
        // Before the engine is up, connecting runs from the tap; the last
        // call's ending no longer shows.
        if $0.callID == nil {
          $0.stage = .connecting
          $0.stageStartedAt = now
          $0.hangUpHapticAt = nil
        }
      case .ended:
        $0.hangUpHapticAt = now
        $0.tappedAt = nil
        // Hung up before the engine: the sweep out runs from now.
        if $0.callID == nil {
          $0.stage = .ending
          $0.stageStartedAt = now
        }
      default:
        break
      }
      let elapsed = max(0, (now - $0.startedAt).seconds)
      $0.hapticEvents.append(RecordedHaptic(haptic: haptic, time: elapsed))
    }
    flushDebugLogAsync()
  }

  /// Time since the call's clock began: its tap, once the engine is up.
  var sinceCallStart: Duration { state.withLock { .now - $0.startedAt } }

  /// Whether connecting ticks may still play: the call is connecting and hasn't been hung up.
  var ticksAreDue: Bool {
    state.withLock { $0.callID != nil && $0.stage == .connecting && $0.hangUpHapticAt == nil }
  }

  /// The bar's scope reports its width so wavefront haptics land where the picture does.
  func noteScopeWidth(_ width: Float) {
    guard width > 0 else { return }
    state.withLock { $0.scopeWidth = width }
  }

  /// What a hang-up now sweeps out: the braid, or the connecting beam from where it is.
  func endingShape() -> (drawn: Bool, origin: Float, overshoot: Float, width: Float) {
    let width = state.withLock { $0.scopeWidth }
    guard let elapsed = stageElapsed(for: .connecting) else { return (true, 0, 0, width) }
    let beam = DotScopeSimulation.Scan.connectingBeam(elapsed: Float(elapsed))
    return (false, beam.progress, beam.overshoot, width)
  }

  /// Elapsed seconds in `requestedStage` according to the call's shared clock,
  /// or `nil` when the call clock is in another stage (such as a silent
  /// mid-call reconnect where the UI shows `.connecting` while the call stays
  /// `.live`). Before the engine is up, connecting runs from the tap.
  func stageElapsed(for requestedStage: DotScopeSimulation.Stage) -> Double? {
    let now = ContinuousClock.now
    return state.withLock {
      if $0.stage == requestedStage {
        return max(0, (now - $0.stageStartedAt).seconds)
      }
      // Tapped while the last call's clock was still winding down.
      if requestedStage == .connecting, $0.callID == nil, let tapped = Self.recentTap($0, now: now) {
        return max(0, (now - tapped).seconds)
      }
      return nil
    }
  }

  /// The start a tap asked for failed or was cancelled before its clock
  /// started: the tap no longer runs the scanner, and no later call adopts
  /// it. A tap after `began` belongs to a newer call and stays, as does a
  /// hang-up's sweep.
  func cancelPendingStart(began: ContinuousClock.Instant = .now) {
    state.withLock {
      guard $0.callID == nil else { return }
      if let tapped = $0.tappedAt, tapped > began { return }
      $0.tappedAt = nil
      if $0.stage == .connecting { $0.stage = nil }
    }
  }

  /// Runs a call's startup up to its clock: if it throws (a denied
  /// microphone, a cancelled start), the pending start is cancelled.
  func pendingStart<T>(
    isolation: isolated (any Actor)? = #isolation,
    _ body: () async throws -> T
  ) async throws -> T {
    let began = ContinuousClock.now
    do {
      return try await body()
    } catch {
      cancelPendingStart(began: began)
      throw error
    }
  }

  /// Reports the call's first cue once, off the lock.
  private static func takeFirstCue(_ state: inout State, cue: VoiceCallCue, elapsed: Double) {
    guard let ready = state.audioReadyAfter, let report = state.reportFirstCue else { return }
    state.audioReadyAfter = nil
    state.reportFirstCue = nil
    let first = FirstCue(
      cue: cue,
      milliseconds: Int(((elapsed + state.cueLatency) * 1_000).rounded()),
      audioReadyMilliseconds: Int((ready * 1_000).rounded())
    )
    DispatchQueue.global(qos: .utility).async { report(first) }
  }

  private static func recentTap(_ state: State, now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
    guard let tapped = state.tappedAt, now - tapped < tapWindow else { return nil }
    return tapped
  }

  /// Starts the call-scoped connecting clock once the audio engine is ready,
  /// on the timeline the scanner has run since the tap, and plays the call
  /// start over the connecting loop. The scanner's turnarounds tick (haptics
  /// only) from the next one the beam reaches. `latency` is how long a cue
  /// buffer scheduled now takes to be heard.
  func startCallClock(
    id: UUID,
    latency: Double = 0,
    reportFirstCue: (@Sendable (FirstCue) -> Void)? = nil,
    loop: (@Sendable ([Float]?) -> Void)? = nil,
    playTool: (@Sendable ([Float]) -> Void)? = nil,
    play: @escaping @Sendable ([Float]) -> Void
  ) {
    let now = ContinuousClock.now
    let previousTask: Task<Void, Never>? = state.withLock {
      let old = $0.ringTask
      let tapped = Self.recentTap($0, now: now)
      let origin = tapped ?? now
      $0.callID = id
      $0.startedAt = origin
      $0.stage = .connecting
      $0.stageStartedAt = origin
      $0.scheduler = DotScopeSimulation.SoundScheduler()
      $0.scheduler.setStage(.connecting, elapsed: (now - origin).seconds)
      $0.playHandler = play
      $0.loopHandler = loop
      $0.toolHandler = playTool
      $0.toolThrottle = VoiceToolCueThrottle()
      $0.cueLatency = latency
      $0.scheduledTickPass = nil
      $0.hangUpHapticAt = nil
      $0.scheduledCues.removeAll()
      $0.meterSamples.removeAll()
      $0.hapticEvents.removeAll()
      if tapped != nil {
        $0.hapticEvents.append(RecordedHaptic(haptic: .callStarted, time: 0))
      }
      $0.audioReadyAfter = tapped.map { (now - $0).seconds }
      $0.reportFirstCue = reportFirstCue
      Self.takeFirstCue(&$0, cue: .callStart, elapsed: (now - origin).seconds)
      $0.tappedAt = nil
      $0.ringTask = Task.detached { [weak self] in
        await self?.runConnectingLoop(id: id)
      }
      return old
    }
    previousTask?.cancel()
    let start = VoiceCallSoundBank.samples(.callStart)
    if !start.isEmpty { play(start) }
    let bed = VoiceCallSoundBank.samples(.connectingLoop)
    if !bed.isEmpty { loop?(bed) }
    Task { @MainActor in LiveHaptics.shared.prepareVoice() }
  }

  /// The agent called a tool: its cue (`VoiceCallCue.tool`) plays while the
  /// call is live, spaced as Wisp spaces them.
  func toolCalled(name: String, code: String?) {
    guard let cue = VoiceCallCue.tool(named: name, code: code) else { return }
    let now = ContinuousClock.now
    let play: (@Sendable ([Float]) -> Void)? = state.withLock {
      guard $0.callID != nil, $0.stage == .live, let handler = $0.toolHandler,
            $0.toolThrottle.admit(cue, at: (now - $0.startedAt).seconds)
      else { return nil }
      return handler
    }
    guard let play else { return }
    let raw = VoiceCallSoundBank.samples(cue)
    if !raw.isEmpty { play(raw) }
  }

  /// The app captured its own screen. While a call owns the audio (tapped,
  /// connecting or live) the shutter never goes to the system: it plays as a
  /// tool cue on the call's engine once live (echo-cancelled, never over
  /// the agent's speech) and not before. Returns whether a call owns it.
  func shutter() -> Bool {
    let now = ContinuousClock.now
    let (owned, play): (Bool, (@Sendable ([Float]) -> Void)?) = state.withLock {
      let owned = $0.callID != nil || Self.recentTap($0, now: now) != nil
      guard $0.callID != nil, $0.stage == .live else { return (owned, nil) }
      return (owned, $0.toolHandler)
    }
    if let play {
      let raw = VoiceShutterSound.samples()
      if !raw.isEmpty { play(raw) }
    }
    return owned
  }

  /// Transitions the call clock to `.live` on first connect: lets go of the
  /// connecting loop and plays the connect cue once. Subsequent reconnects are a no-op.
  func noteConnected(id: UUID) {
    let now = ContinuousClock.now
    let (task, cues, play, loop, bloom): (Task<Void, Never>?, [DotScopeSimulation.Cue], (@Sendable ([Float]) -> Void)?, (@Sendable ([Float]?) -> Void)?, (origin: Float, overshoot: Float, width: Float, latency: Double)) = state.withLock {
      guard $0.callID == id else { return (nil, [], nil, nil, (0, 0, 0, 0)) }
      let t = $0.ringTask
      $0.ringTask = nil
      // The bloom unfolds from wherever the connecting beam is now.
      let connecting = $0.stage == .connecting ? Float((now - $0.stageStartedAt).seconds) : 0
      let beam = DotScopeSimulation.Scan.connectingBeam(elapsed: connecting)
      let bloom = (beam.progress, beam.overshoot, $0.scopeWidth, $0.cueLatency + ($0.loopHandler == nil ? 0 : Self.loopRelease))
      if $0.stage != .live {
        $0.stage = .live
        $0.stageStartedAt = now
      }
      $0.scheduler.setStage(.live)
      let scheduled = $0.scheduler.poll()
      let elapsed = (now - $0.startedAt).seconds
      for cue in scheduled {
        $0.scheduledCues.append(ScheduledCue(cue: cue, time: elapsed))
        $0.hapticEvents.append(RecordedHaptic(haptic: .forCue(cue), time: elapsed))
      }
      return (t, scheduled, $0.playHandler, $0.loopHandler, bloom)
    }
    task?.cancel()
    loop?(nil)
    for cue in cues {
      let raw = VoiceCallSoundBank.samples(for: cue)
      if !raw.isEmpty { play?(raw) }
    }
    let chord = cues.contains(.connected)
    Task { @MainActor in
      if chord {
        LiveHaptics.shared.voiceConnected(at: now, audioDelay: bloom.latency, origin: bloom.origin, overshoot: bloom.overshoot, width: bloom.width)
      } else {
        LiveHaptics.shared.cancelVoiceTicks()
      }
    }
    if !cues.isEmpty { flushDebugLogAsync() }
  }

  /// Ends the call clock and returns the hang-up glide samples when
  /// `playEndCue` is true and the call had connected.
  func endCallClock(id: UUID, playEndCue: Bool) -> [Float]? {
    let now = ContinuousClock.now
    let (ended, task, cues, landing, loop): (Bool, Task<Void, Never>?, [DotScopeSimulation.Cue], Float?, (@Sendable ([Float]?) -> Void)?) = state.withLock {
      guard $0.callID == id else { return (false, nil, [], nil, nil) }
      let t = $0.ringTask
      let loop = $0.loopHandler
      $0.ringTask = nil
      $0.callID = nil
      $0.playHandler = nil
      $0.loopHandler = nil
      $0.toolHandler = nil
      $0.reportFirstCue = nil
      $0.stage = .ending
      $0.stageStartedAt = now
      $0.scheduler.setStage(.ending)
      let polled = playEndCue ? $0.scheduler.poll() : []
      let elapsed = (now - $0.startedAt).seconds
      for cue in polled {
        $0.scheduledCues.append(ScheduledCue(cue: cue, time: elapsed))
      }
      // End already landed its haptic when tapped; a call that ended itself lands one now.
      var landing: Float?
      if polled.contains(.ended), $0.hangUpHapticAt.map({ now - $0 > .seconds(2) }) ?? true {
        $0.hangUpHapticAt = now
        $0.hapticEvents.append(RecordedHaptic(haptic: .ended, time: elapsed))
        landing = $0.scopeWidth
      }
      return (true, t, polled, landing, loop)
    }
    // Another call's clock (this one stopped late): its haptics aren't ours.
    guard ended else { return nil }
    task?.cancel()
    loop?(nil)
    Task { @MainActor in
      // The landing plays on the call's engine before the call lets it go.
      if let landing {
        LiveHaptics.shared.voiceHangUp(drawn: true, origin: 0, width: landing, at: now)
      }
      LiveHaptics.shared.endVoiceCall()
    }
    flushDebugLogAsync()
    guard playEndCue, cues.contains(.ended) else { return nil }
    let hangUp = VoiceCallSoundBank.samples(for: .ended)
    return hangUp.isEmpty ? nil : hangUp
  }

  /// The hang-up glide started playing now and is heard `latency` later.
  func noteEndTailStarted(latency: Double) {
    let now = ContinuousClock.now
    Task { @MainActor in LiveHaptics.shared.voiceGlide(at: now, audioDelay: latency) }
  }

  /// Bumps the audio-session generation so any in-flight hang-up tail yields
  /// immediately before a new call or dictation starts.
  func cancelActiveTail() {
    _ = AudioSessionGeneration.bump()
  }

  private func runConnectingLoop(id: UUID) async {
    while !Task.isCancelled {
      let plan: (wait: Double, tick: (cue: DotScopeSimulation.Cue, at: ContinuousClock.Instant, latency: Double)?)? = state.withLock {
        guard $0.callID == id, $0.stage == .connecting, let wait = $0.scheduler.nextRingDelay else { return nil }
        // The next ping's tick is scheduled a pass ahead, on the clock its
        // sound will play by, so a busy main thread can't make it late.
        guard let ring = $0.scheduler.nextRing, $0.scheduledTickPass != ring.pass else { return (wait, nil) }
        $0.scheduledTickPass = ring.pass
        return (wait, (ring.cue, $0.stageStartedAt + .seconds(ring.elapsed), $0.cueLatency))
      }
      guard let plan else { return }
      let waitSeconds = plan.wait
      if let tick = plan.tick {
        Task { @MainActor in LiveHaptics.shared.voiceTick(tick.cue, at: tick.at, audioDelay: tick.latency) }
      }
      if waitSeconds > 0 {
        try? await Task.sleep(for: .milliseconds(max(1, Int((waitSeconds * 1_000).rounded(.up)))))
      }
      guard !Task.isCancelled else { return }
      let now = ContinuousClock.now
      let (cues, play, active): ([DotScopeSimulation.Cue], (@Sendable ([Float]) -> Void)?, Bool) = state.withLock {
        guard $0.callID == id, $0.stage == .connecting else { return ([], nil, false) }
        let totalElapsed = max(0, (now - $0.stageStartedAt).seconds)
        let delta = max(0, totalElapsed - $0.scheduler.elapsed)
        $0.scheduler.advance(by: delta)
        let polled = $0.scheduler.poll()
        let elapsed = (now - $0.startedAt).seconds
        for cue in polled {
          $0.scheduledCues.append(ScheduledCue(cue: cue, time: elapsed))
          $0.hapticEvents.append(RecordedHaptic(haptic: .forCue(cue), time: elapsed))
        }
        return (polled, $0.playHandler, true)
      }
      guard active else { return }
      for cue in cues {
        let raw = VoiceCallSoundBank.samples(for: cue)
        if !raw.isEmpty { play?(raw) }
      }
      if !cues.isEmpty { flushDebugLogAsync() }
    }
  }

  /// Called from the DEBUG `cueMixer` tap: records RMS/peak in memory only,
  /// never performing file I/O on the audio render thread.
  func recordMixerBuffer(_ buffer: AVAudioPCMBuffer) {
    guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
    let frames = Int(buffer.frameLength)
    var sum: Float = 0, peak: Float = 0
    for i in 0..<frames {
      let v = abs(channel[i])
      sum += v * v
      if v > peak { peak = v }
    }
    let rms = sqrt(sum / Float(frames))
    guard rms > 5e-4 else { return }
    let now = ContinuousClock.now
    state.withLock {
      let elapsed = (now - $0.startedAt).seconds
      $0.meterSamples.append(MeterSample(time: elapsed, rms: rms, peak: peak))
      if $0.meterSamples.count > 512 { $0.meterSamples.removeFirst($0.meterSamples.count - 512) }
    }
  }

  func flushDebugLogAsync() {
#if DEBUG
    guard let path = ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_SOUND_LOG"], !path.isEmpty else { return }
    let snap = snapshot()
    ioQueue.async {
      if let data = try? JSONEncoder().encode(snap) {
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
      }
    }
#endif
  }
}

nonisolated extension Duration {
  var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
