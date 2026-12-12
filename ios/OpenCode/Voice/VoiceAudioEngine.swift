import AVFoundation
import Dependencies
import Foundation
import Sharing
import Synchronization

/// Output route policy for voice calls.
///
/// The session uses a stable `.playAndRecord` + `.voiceChat` category with
/// `[.allowBluetoothHFP, .mixWithOthers]` (no `.defaultToSpeaker`). Built-in speaker vs.
/// receiver is selected explicitly via `overrideOutputAudioPort(_:)`:
/// - `.none` routes to the built-in receiver when no external output is active,
///   or follows the connected external output (headphones, Bluetooth, CarPlay,
///   AirPlay, USB).
/// - `.speaker` routes to the built-in speaker when away from the ear with no
///   external output connected.
nonisolated enum VoiceAudioRoute {
  static let externalOutputPorts: Set<AVAudioSession.Port> = [
    .headphones,
    .bluetoothHFP,
    .bluetoothA2DP,
    .bluetoothLE,
    .carAudio,
    .airPlay,
    .usbAudio,
    .lineOut,
    .HDMI,
  ]

  static func isExternalOutput(_ port: AVAudioSession.Port) -> Bool {
    externalOutputPorts.contains(port)
  }

  static func hasExternalOutput(_ outputs: [AVAudioSession.Port]) -> Bool {
    outputs.contains(where: isExternalOutput)
  }

  static func desiredOverride(
    atEar: Bool,
    hasExternalOutput: Bool,
    demo: Bool = false
  ) -> AVAudioSession.PortOverride {
    guard !demo else { return .none }
    if hasExternalOutput { return .none }
    return atEar ? .none : .speaker
  }
}

/// Abstracts `AVAudioSession` and playback lifecycle so `VoiceAudioEngine`'s
/// routing and gain-ramp state machine can be unit-tested deterministically
/// without hardware audio I/O.
nonisolated protocol VoiceAudioSessionControlling: Sendable {
  var category: AVAudioSession.Category { get }
  var mode: AVAudioSession.Mode { get }
  var categoryOptions: AVAudioSession.CategoryOptions { get }
  var outputPorts: [AVAudioSession.Port] { get }
  var isInputAvailable: Bool { get }
  var outputLatency: TimeInterval { get }
  var ioBufferDuration: TimeInterval { get }
  var routeDescription: String { get }

  func requestRecordPermission() async -> Bool
  func setPreferredInputNil() throws
  func setCategory(
    _ category: AVAudioSession.Category,
    mode: AVAudioSession.Mode,
    options: AVAudioSession.CategoryOptions
  ) throws
  func setPrefersNoInterruptionsFromSystemAlerts(_ value: Bool) throws
  func setAllowHapticsAndSystemSoundsDuringRecording(_ value: Bool) throws
  func setActive(_ active: Bool) throws
  /// `setActive(false, options: .notifyOthersOnDeactivation)`.
  func deactivate() throws
  func overrideOutputAudioPort(_ portOverride: AVAudioSession.PortOverride) throws
  func notePlaybackStarted()
  func notePlaybackEnqueued(bytes: Int)
  func notePlaybackVolume(_ volume: Float)
  func noteStopped()
}

nonisolated extension VoiceAudioSessionControlling {
  func notePlaybackStarted() {}
  func notePlaybackEnqueued(bytes: Int) {}
  func notePlaybackVolume(_ volume: Float) {}
  func noteStopped() {}
}

nonisolated struct LiveVoiceAudioSession: VoiceAudioSessionControlling {
  private var session: AVAudioSession { .sharedInstance() }

  var category: AVAudioSession.Category { session.category }
  var mode: AVAudioSession.Mode { session.mode }
  var categoryOptions: AVAudioSession.CategoryOptions { session.categoryOptions }
  var outputPorts: [AVAudioSession.Port] { session.currentRoute.outputs.map(\.portType) }
  var isInputAvailable: Bool { session.isInputAvailable }
  var outputLatency: TimeInterval { session.outputLatency }
  var ioBufferDuration: TimeInterval { session.ioBufferDuration }
  var routeDescription: String { VoiceAudioQuality.route() }

  func requestRecordPermission() async -> Bool {
    await AVAudioApplication.requestRecordPermission()
  }

  func setPreferredInputNil() throws {
    try session.setPreferredInput(nil)
  }

  func setCategory(
    _ category: AVAudioSession.Category,
    mode: AVAudioSession.Mode,
    options: AVAudioSession.CategoryOptions
  ) throws {
    try session.setCategory(category, mode: mode, options: options)
  }

  func setPrefersNoInterruptionsFromSystemAlerts(_ value: Bool) throws {
    try session.setPrefersNoInterruptionsFromSystemAlerts(value)
  }

  func setAllowHapticsAndSystemSoundsDuringRecording(_ value: Bool) throws {
    try session.setAllowHapticsAndSystemSoundsDuringRecording(value)
  }

  func setActive(_ active: Bool) throws {
    try session.setActive(active)
  }

  func deactivate() throws {
    try session.setActive(false, options: .notifyOthersOnDeactivation)
  }

  func overrideOutputAudioPort(_ portOverride: AVAudioSession.PortOverride) throws {
    try session.overrideOutputAudioPort(portOverride)
  }
}

actor VoiceAudioEngine {
  /// Stable category options for voice calls: `.defaultToSpeaker` is omitted so
  /// a raise-started call begins on the receiver from the first sample, and
  /// built-in speaker vs. receiver is controlled via `overrideOutputAudioPort`.
  /// `.mixWithOthers` keeps the call going alongside music or video from other
  /// apps, like a phone call: a non-mixable session is interrupted the moment
  /// another app starts playing, and that interruption never ends while the
  /// media plays, so the microphone went quiet for the rest of the call.
  nonisolated static let categoryOptions: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .mixWithOthers]
  /// Other apps' audio during a call: dip it only while someone is speaking,
  /// and only a little, instead of voice processing's default deep duck for
  /// the whole call.
  nonisolated static let otherAudioDucking = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
    enableAdvancedDucking: true,
    duckingLevel: .min
  )
  /// Duration of the playback gain ramp when moving receiver → speaker.
  nonisolated static let speakerRampDuration: Duration = .milliseconds(280)
  /// Initial playback gain at the start of a receiver → speaker transition.
  nonisolated static let speakerRampStartVolume: Float = 0.15
  nonisolated static let speakerRampSteps = 7

  /// Raise to Talk: the phone is at the user's ear. Stored even before
  /// `running` so a pre-start `setAtEar(true)` is applied at engine start.
  private(set) var atEar: Bool
  private var appliedAtEar: Bool?
  /// Demo Mode (Settings → Diagnostics), read once per call: the voice plays
  /// as media rather than as a phone call, because iOS keeps call audio on
  /// the phone and only sends media to a Mac recording it over USB (OBS,
  /// QuickTime). That means no voice-chat mode and no voice processing, so
  /// no echo cancellation either; over USB the phone's speaker is silent.
  private let demo: Bool
  private var mode: AVAudioSession.Mode { demo ? .default : .voiceChat }
  private var sessionCategoryOptions: AVAudioSession.CategoryOptions {
    demo ? [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers] : Self.categoryOptions
  }

  private let id = UUID()
  private nonisolated let audioHolder: AudioSessionOwner.Holder
  private var generation = 0
  private let clock: any Clock<Duration>
  private let customSession: (any VoiceAudioSessionControlling)?
  private let session: any VoiceAudioSessionControlling
  private let note: @Sendable (VoiceCallLog.Note.Kind, String) -> Void
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  /// Cues alternate between two players (as Wisp's do), so one never waits
  /// for or cuts off another.
  private let cuePlayers = [AVAudioPlayerNode(), AVAudioPlayerNode()]
  private var nextCuePlayer = 0
  /// The connecting loop's own player, so letting it go never cuts a cue.
  private let loopPlayer = AVAudioPlayerNode()
  private let cueMixer = AVAudioMixerNode()
  /// The connecting loop while it should play, to resume after an interruption.
  private var loopSamples: [Float]?
  private var cueCommands: AsyncStream<CueCommand>.Continuation?
  private var cueTask: Task<Void, Never>?

  private enum CueCommand: Sendable {
    case play([Float])
    /// Dropped while the agent speaks.
    case tool([Float])
    /// Starts the loop, or with nil lets it go.
    case loop([Float]?)
  }
  private var captureContinuation: AsyncStream<Data>.Continuation?
  private var eventContinuation: AsyncStream<VoiceAudioEvent>.Continuation?
  private var observers: [any NSObjectProtocol] = []
  private var playback = PlayedAudioTracker()
  private var playbackGeneration = 0
  private var outstandingBuffers = 0
  private(set) var running = false
  private var stopped = false
  private var didConnect = false
  private var mediaReset = false
  private var interruptionInProgress = false
  private var recoveryPending = false
  private var hasCueTap = false
  /// Shut until the call first connects: the engine runs from the tap for
  /// the connecting cues, and nothing said before then is kept or sent.
  private let captureGate = CaptureGate()
  private var endTailPlayer: AVAudioPlayer?
  private let quality = VoiceAudioQuality()
  private var scheduler = PlaybackScheduler(preroll: VoiceAudioEngine.initialPreroll)
  /// Buffers scheduled and runs that starved mid-speech, for the lab.
  private var scheduledBuffers = 0
  private var underruns = 0
#if DEBUG
  /// The lab's rendered-gap meter, fed from the player's tap.
  private let renderedGaps = RenderedGapMeter()
#endif
  /// Durations of buffers scheduled and not yet played, oldest first.
  private var queuedMilliseconds: [Double] = []
  private var qualityTask: Task<Void, Never>?
  private var labInputTask: Task<Void, Never>?
  private var rampTask: Task<Void, Never>?
  private(set) var rampGeneration = 0
  private(set) var playbackVolume: Float = 1.0
  /// Bumps `AudioSessionGeneration`; injected so tests needn't share it.
  private let claimSession: @Sendable () -> Int

  init(
    atEar: Bool = false,
    demo: Bool = VoiceAudioDemoMode.isEnabled,
    clock: any Clock<Duration> = ContinuousClock(),
    session: (any VoiceAudioSessionControlling)? = nil,
    owner: AudioSessionOwner? = nil,
    claimSession: @escaping @Sendable () -> Int = AudioSessionGeneration.bump,
    note: (@Sendable (VoiceCallLog.Note.Kind, String) -> Void)? = nil
  ) {
    self.atEar = atEar
    self.claimSession = claimSession
    @Dependency(\.audioSessionOwner) var shared
    let audioSession = session ?? LiveVoiceAudioSession()
    // The owner logs a refusal and retries it.
    self.audioHolder = (owner ?? shared).holder { try audioSession.deactivate() }
    self.demo = demo
    self.clock = clock
    self.customSession = session
    self.session = audioSession
    if let note {
      self.note = note
    } else {
      @Dependency(\.voiceCallLog) var voiceCallLog
      self.note = { voiceCallLog.noteCurrent($0, $1) }
    }
  }

  /// A hang-up only withdraws the holder; the session deactivates here, on
  /// the actor, once the engine call in flight has returned. Deactivating
  /// from the hang-up's thread (the main thread, inside a reducer) while
  /// the actor enabled voice processing deadlocked audiomxd.
  func start() async throws -> VoiceAudioSession {
    try await withTaskCancellationHandler {
      let session: VoiceAudioSession
      do { session = try await startUncancelled() } catch {
        audioHolder.release()
        throw error
      }
      // Hung up after the last check: `stop` releases after its teardown.
      guard !Task.isCancelled else {
        stop()
        throw CancellationError()
      }
      return session
    } onCancel: {
      audioHolder.withdraw()
    }
  }

  private func startUncancelled() async throws -> VoiceAudioSession {
    try Task.checkCancellation()
    // The call claims the session: an earlier call's hang-up tail stops, and
    // a dictation hold or press sees it's no longer the owner.
    generation = claimSession()
    let (capture, events, cueLatency) = try await VoiceCallSounds.shared.pendingStart {
      guard await session.requestRecordPermission() else {
        throw VoiceAudioError.microphoneDenied
      }
      // Hung up during the microphone prompt.
      try Task.checkCancellation()

      try audioHolder.activate {
        try? session.setPreferredInputNil()
        try session.setCategory(.playAndRecord, mode: mode, options: sessionCategoryOptions)
        try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try session.setActive(true)
      }
      // From here every failure or cancellation releases the session too, so
      // a start that never ran doesn't leave Bluetooth in call mode.
      do {
        return try await startActivated()
      } catch {
        tearDownFailedGraph()
        audioHolder.release()
        throw error
      }
    }
    if customSession == nil {
      let note = note
      // One ordered queue, so the loop has let go before the connect cue plays.
      let (commands, cues) = AsyncStream.makeStream(of: CueCommand.self)
      cueCommands?.finish()
      cueCommands = cues
      cueTask?.cancel()
      cueTask = Task { [weak self] in
        for await command in commands { await self?.perform(command) }
      }
      VoiceCallSounds.shared.startCallClock(id: id, latency: cueLatency, reportFirstCue: { first in
        AppLog.voice.notice(first.logLine)
        note(.audio, first.logLine)
      }, loop: { cues.yield(.loop($0)) }, playTool: { cues.yield(.tool($0)) }) { cues.yield(.play($0)) }
    }

    // The session owns the engine; the coordinator drops the session on finish.
    return VoiceAudioSession(
      capture: capture,
      events: events,
      enqueue: { pcm, itemID in await self.enqueue(pcm, itemID: itemID) },
      flush: { await self.flush() },
      setMuted: { muted in await self.setMuted(muted) },
      setAtEar: { atEar in await self.setAtEar(atEar) },
      noteConnected: { await self.noteConnected() },
      stop: { [audioHolder] in
        // `stop()` releases once the tail and haptics are done. Even a
        // wedged stop cannot retain shared activation past this deadline.
        if self.customSession == nil {
          Task {
            try? await Task.sleep(for: CallAudioTeardown.deadline)
            audioHolder.release()
          }
        } else {
          audioHolder.release()
        }
        await self.stop()
      },
      cancel: { [audioHolder] in audioHolder.release() },
      quality: quality
    )
  }

  private func startActivated() async throws -> (AsyncStream<Data>, AsyncStream<VoiceAudioEvent>, Double) {
    applyInitialRoute()
    // Hung up while the session activated.
    try Task.checkCancellation()

    let (capture, captureContinuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(50))
    let (events, eventContinuation) = AsyncStream<VoiceAudioEvent>.makeStream()
    self.captureContinuation = captureContinuation
    self.eventContinuation = eventContinuation
    VoiceAudioLevels.shared.reset()

    try await buildGraph()
    // Hung up while the hardware settled or the graph started.
    try Task.checkCancellation()
    installObservers()
    running = true
    if atEar != appliedAtEar {
      applyRouteForAtEarChange()
    }
    // A cue scheduled now starts at the next render cycle, then crosses the output.
    return (capture, events, session.outputLatency + session.ioBufferDuration)
  }

  /// Every 5 s: the route once, then each window that had any audio.
  private func startQualityReports() {
    let route = session.routeDescription
    if atEar, !demo, !VoiceAudioRoute.hasExternalOutput(session.outputPorts) {
      note(.audio, "At the ear: earpiece · " + route)
    } else {
      note(.audio, route)
    }
    quality.setPreroll(milliseconds: Self.milliseconds(scheduler.preroll))
    guard customSession == nil else { return }
    let quality = quality
    let note = note
    qualityTask = Task {
      while !Task.isCancelled {
        try? await Task.sleep(for: VoiceAudioQuality.window)
        guard !Task.isCancelled else { return }
        if let window = quality.takeWindow() {
          note(.audio, (window.problem ? "⚠︎ " : "") + window.text)
        }
        if let echo = VoiceAudioLevels.shared.takeEchoWindow() { note(.audio, echo) }
        if let music = CallAudioPlayer.takeLeakWindow() { note(.audio, music) }
      }
    }
  }

  private static var initialPreroll: Int64 {
#if DEBUG
    VoiceLabDemo.playbackPreroll ?? PlaybackScheduler.initialPreroll
#else
    PlaybackScheduler.initialPreroll
#endif
  }

  /// The playback graph is attached before voice processing is enabled
  /// (VPIO's echo cancellation needs it, docs/plans/ios-voice-v1.md). AVFAudio
  /// calls that can raise go through `AudioEngineGuard`, so a rejected state
  /// fails the call instead of aborting the app (#34).
  private func buildGraph() async throws {
    if customSession != nil {
      startQualityReports()
      try startPlayback()
      return
    }
    engine.attach(player)
    for cuePlayer in cuePlayers { engine.attach(cuePlayer) }
    engine.attach(loopPlayer)
    engine.attach(cueMixer)
    try AudioEngineGuard.perform("Connecting playback") {
      engine.connect(player, to: engine.mainMixerNode, format: PCM.playbackFormat)
      for cuePlayer in cuePlayers { engine.connect(cuePlayer, to: cueMixer, format: PCM.playbackFormat) }
      engine.connect(loopPlayer, to: cueMixer, format: PCM.playbackFormat)
      engine.connect(cueMixer, to: engine.mainMixerNode, format: PCM.playbackFormat)
    }
    try CallAudioPlayer.attach(to: engine)
    _ = engine.outputNode
    try await waitForUsableHardware()
    if demo {
      note(.audio, "Demo Mode: voice plays as media, without echo cancellation")
    } else {
      try AudioEngineGuard.perform("Enabling voice processing") {
        try engine.inputNode.setVoiceProcessingEnabled(true)
      }
      engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration = Self.otherAudioDucking
    }

    let hardwareFormat = engine.inputNode.outputFormat(forBus: 0)
    guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
      note(.audio, "⚠︎ Capture format unusable: \(VoiceAudioHardware.Format(hardwareFormat).text)")
      throw VoiceAudioError.formatUnavailable
    }
    try installTap(format: hardwareFormat)
    startQualityReports()
    // ~43 ms windows at 24 kHz: the tap runs as audio renders, so the meter
    // follows playback instead of network arrival.
#if DEBUG
    let renderedGaps = renderedGaps
    if VoiceCallSounds.shared.isTelemetryEnabled { renderedGaps.enable() }
#endif
    try AudioEngineGuard.perform("Tapping playback") {
      player.installTap(onBus: 0, bufferSize: 1024, format: PCM.playbackFormat) { buffer, _ in
        VoiceAudioLevels.shared.updateAssistant(playing: buffer)
#if DEBUG
        renderedGaps.add(buffer)
#endif
      }
    }
#if DEBUG
    if VoiceCallSounds.shared.isTelemetryEnabled {
      hasCueTap = true
      cueMixer.installTap(onBus: 0, bufferSize: 1024, format: PCM.playbackFormat) { buffer, _ in
        VoiceCallSounds.shared.recordMixerBuffer(buffer)
      }
    }
    if ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] != nil {
      engine.mainMixerNode.outputVolume = 0
    }
#endif
    try startPlayback()
  }

  private func startPlayback() throws {
    try audioHolder.withActive {
      if let customSession {
        customSession.notePlaybackStarted()
      } else {
        try AudioEngineGuard.perform("Starting call audio") {
          engine.prepare()
          try engine.start()
          player.play()
          for cuePlayer in cuePlayers { cuePlayer.play() }
          CallAudioPlayer.engineStarted(for: engine)
        }
      }
    }
  }

  /// Starting right after another audio session let go (TestFlight 203: a
  /// file opened from the transcript) can catch the route mid-change, with
  /// no input or a 0 Hz / 0-channel I/O format. Give it one short settle,
  /// then fail the call cleanly rather than hand VPIO a format it rejects.
  private func waitForUsableHardware() async throws {
    guard let problem = hardwareProblem() else { return }
    note(.audio, "⚠︎ Audio hardware not ready (\(problem)); retrying · " + session.routeDescription)
    try await Task.sleep(for: .milliseconds(300))
    if let problem = hardwareProblem() {
      note(.audio, "⚠︎ Audio hardware unavailable (\(problem)) · " + session.routeDescription)
      throw VoiceAudioError.formatUnavailable
    }
  }

  private func hardwareProblem() -> String? {
    VoiceAudioHardware.problem(
      inputAvailable: session.isInputAvailable,
      input: VoiceAudioHardware.Format(engine.inputNode.inputFormat(forBus: 0)),
      output: VoiceAudioHardware.Format(engine.outputNode.outputFormat(forBus: 0))
    )
  }

  private func finishStreams() {
    captureContinuation?.finish()
    eventContinuation?.finish()
    captureContinuation = nil
    eventContinuation = nil
  }

  private func resetPlaybackQueue() {
    playbackGeneration += 1
    scheduler.stop()
    playback.reset()
    outstandingBuffers = 0
    queuedMilliseconds = []
    quality.assistantFlushed()
  }

  /// A start that failed partway: release the engine, its taps, and voice
  /// processing, so the microphone goes and the next call starts clean.
  private func tearDownFailedGraph() {
    cancelSpeakerRamp()
    qualityTask?.cancel()
    qualityTask = nil
    finishStreams()
    guard customSession == nil else { return }
    CallAudioPlayer.detach(from: engine)
    engine.stop()
    _ = OCCatchException {
      engine.inputNode.removeTap(onBus: 0)
      player.removeTap(onBus: 0)
    }
    if hasCueTap {
      cueMixer.removeTap(onBus: 0)
      hasCueTap = false
    }
    if !demo, engine.inputNode.isVoiceProcessingEnabled {
      try? AudioEngineGuard.perform("Disabling voice processing") {
        try engine.inputNode.setVoiceProcessingEnabled(false)
      }
    }
  }

  private func noteConnected() {
    guard running, !didConnect else { return }
    didConnect = true
    captureGate.open()
    VoiceCallSounds.shared.noteConnected(id: id)
#if DEBUG
    if VoiceLabInput.isEnabled { startLabInput() }
#endif
  }

#if DEBUG
  /// The lab's recording stands in for the microphone (`VoiceLabInput`).
  private func startLabInput() {
    let samples = VoiceLabInput.samples()
    let delay = VoiceLabInput.delay
    let continuation = captureContinuation
    let quality = quality
    labInputTask = Task.detached(priority: .userInitiated) {
      let clock = ContinuousClock()
      let start = clock.now
      let chunkBytes = PCM.chunkFrames * 2
      let chunkSeconds = Double(PCM.chunkFrames) / PCM.sampleRate
      var offset = 0
      var n = 0
      while !Task.isCancelled {
        n += 1
        try? await clock.sleep(until: start + .seconds(chunkSeconds * Double(n)))
        var chunk = Data(count: chunkBytes)
        if Double(n) * chunkSeconds > delay, offset < samples.count {
          let end = min(samples.count, offset + chunkBytes)
          chunk.replaceSubrange(0..<(end - offset), with: samples[(samples.startIndex + offset)..<(samples.startIndex + end)])
          offset = end
        }
        guard !VoiceAudioLevels.shared.isMuted else { continue }
        VoiceAudioLevels.shared.updateUser(pcm16: chunk)
        if case .dropped = continuation?.yield(chunk) { quality.captured(dropped: true) } else { quality.captured(dropped: false) }
      }
    }
  }
#endif

  private func playCue(_ raw: [Float]) {
    guard running, engine.isRunning, let buffer = VoiceCallSoundBank.buffer(from: raw) else { return }
    let cuePlayer = cuePlayers[nextCuePlayer]
    nextCuePlayer = (nextCuePlayer + 1) % cuePlayers.count
    if !cuePlayer.isPlaying { cuePlayer.play() }
    cuePlayer.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
  }

  /// A tool cue never plays over the agent's speech: while any is queued it's dropped.
  private func playToolCue(_ raw: [Float]) {
    guard queuedMilliseconds.isEmpty, !VoiceAudioLevels.shared.isMuted else { return }
    playCue(raw)
  }

  private func perform(_ command: CueCommand) async {
    switch command {
    case let .play(raw): playCue(raw)
    case let .tool(raw): playToolCue(raw)
    case let .loop(raw?): startLoop(raw)
    case .loop(nil): await releaseLoop()
    }
  }

  /// Loops `raw` seamlessly: it's exactly one period, zero at both ends.
  private func startLoop(_ raw: [Float]) {
    loopSamples = raw
    loopPlayer.stop()
    loopPlayer.volume = 1
    guard running, engine.isRunning, let buffer = VoiceCallSoundBank.buffer(from: raw) else { return }
    loopPlayer.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
    loopPlayer.play()
  }

  /// Lets the loop go over `VoiceCallSounds.loopRelease` (Wisp's 30 ms) so it
  /// doesn't click, before the next cue plays.
  private func releaseLoop() async {
    loopSamples = nil
    guard loopPlayer.isPlaying else { return }
    let steps = 6
    for step in 1...steps {
      try? await Task.sleep(for: .seconds(VoiceCallSounds.loopRelease / Double(steps)))
      guard loopSamples == nil else { return }
      loopPlayer.volume = 1 - Float(step) / Float(steps)
    }
    loopPlayer.stop()
    loopPlayer.volume = 1
  }

  private func stopCues() {
    cueCommands?.finish()
    cueCommands = nil
    cueTask?.cancel()
    cueTask = nil
    loopSamples = nil
    loopPlayer.stop()
    loopPlayer.volume = 1
  }

  private func enqueue(_ pcm: Data, itemID: String?) {
    if let customSession {
      guard running else { return }
      customSession.notePlaybackEnqueued(bytes: pcm.count)
      return
    }
    // Paused by an interruption: nothing can play, and starting the player
    // on a stopped engine raises.
    guard running, engine.isRunning, let buffer = PCM.playbackBuffer(from: pcm) else { return }
#if DEBUG
    // `OPENCODE_LAB_VOICE_OUTPUT_DUMP=<path>`: the agent's audio as played,
    // raw PCM16 24 kHz mono, to check how it sounds after a bad network.
    if let path = ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_OUTPUT_DUMP"] {
      if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
      if let handle = FileHandle(forWritingAtPath: path) {
        handle.seekToEndOfFile()
        handle.write(pcm)
        try? handle.close()
      }
    }
#endif
    if !player.isPlaying { player.play() }
    let milliseconds = Double(buffer.frameLength) / buffer.format.sampleRate * 1_000
    quality.assistantArrived(milliseconds: milliseconds, queuedBefore: queuedMilliseconds.reduce(0, +))
    queuedMilliseconds.append(milliseconds)
    let now = currentPlayerSampleTime
    let frames = Int64(buffer.frameLength)
    let decision = scheduler.schedule(frames: frames, itemID: itemID, hasSpeech: PCM.hasSpeechEnergy(pcm), now: now)
    scheduledBuffers += 1
    if let gap = decision.underrunFrames {
      underruns += 1
      quality.assistantStarved(
        silentMilliseconds: Self.milliseconds(gap),
        prerollMilliseconds: Self.milliseconds(scheduler.preroll)
      )
    }
    let when: AVAudioTime?
    switch decision.placement {
    case .queued:
      when = nil
      playback.enqueue(itemID: itemID, frames: frames, playerSampleTime: now)
    case let .start(frame):
      when = AVAudioTime(sampleTime: frame, atRate: PCM.sampleRate)
      playback.enqueue(itemID: itemID, frames: frames, playerSampleTime: frame)
    }
    outstandingBuffers += 1
    let generation = playbackGeneration
    player.scheduleBuffer(buffer, at: when, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
      Task { await self?.bufferPlayed(generation: generation) }
    }
  }

  private static func milliseconds(_ frames: Int64) -> Double {
    Double(frames) / PCM.sampleRate * 1_000
  }

  private func bufferPlayed(generation: Int) {
    guard generation == playbackGeneration else { return }
    outstandingBuffers = max(0, outstandingBuffers - 1)
    if !queuedMilliseconds.isEmpty { queuedMilliseconds.removeFirst() }
    if outstandingBuffers == 0 {
      queuedMilliseconds = []
      playback.reset()
      VoiceAudioLevels.shared.clearAssistant()
      eventContinuation?.yield(.playbackDrained)
    }
  }

  private func flush() -> Int {
    let played = playedMilliseconds()
    resetPlaybackQueue()
    if customSession == nil {
      player.stop()
      if engine.isRunning { player.play() }
    }
    VoiceAudioLevels.shared.clearAssistant()
    return played
  }

  private func playedMilliseconds() -> Int {
    guard let playerTime = currentPlayerTime else { return 0 }
    return playback.playedMilliseconds(
      playerSampleTime: playerTime.sampleTime,
      sampleRate: playerTime.sampleRate,
      outputLatency: session.outputLatency
    )
  }

  private var currentPlayerTime: AVAudioTime? {
    guard let nodeTime = player.lastRenderTime else { return nil }
    return player.playerTime(forNodeTime: nodeTime)
  }

  private var currentPlayerSampleTime: Int64 { currentPlayerTime?.sampleTime ?? 0 }

  private func setMuted(_ muted: Bool) {
    VoiceAudioLevels.shared.isMuted = muted
  }

  func setAtEar(_ value: Bool) {
    guard value != atEar else { return }
    atEar = value
    guard running else { return }
    applyRouteForAtEarChange()
  }

  private func applyInitialRoute() {
    cancelSpeakerRamp()
    let external = VoiceAudioRoute.hasExternalOutput(session.outputPorts)
    let override = VoiceAudioRoute.desiredOverride(atEar: atEar, hasExternalOutput: external, demo: demo)
    try? session.overrideOutputAudioPort(override)
    appliedAtEar = atEar
  }

  private func applyRouteForAtEarChange() {
    appliedAtEar = atEar
    guard !demo else { return }
    // While headphones, Bluetooth, CarPlay, AirPlay, or USB are the output,
    // ignore the ear and lowering for routing: never override to the speaker,
    // and keep `atEar` only for a later `oldDeviceUnavailable` fallback.
    guard !VoiceAudioRoute.hasExternalOutput(session.outputPorts) else { return }
    applyBuiltInOutputPort()
  }

  private func applyBuiltInOutputPort() {
    if atEar {
      cancelSpeakerRamp()
      try? session.overrideOutputAudioPort(.none)
      note(.audio, "At the ear: earpiece · " + session.routeDescription)
    } else {
      beginSpeakerRamp()
      try? session.overrideOutputAudioPort(.speaker)
      note(.audio, "Away from the ear: speaker · " + session.routeDescription)
    }
  }

  private func beginSpeakerRamp() {
    rampTask?.cancel()
    rampGeneration += 1
    let generation = rampGeneration
    let startVolume = Self.speakerRampStartVolume
    setPlaybackVolume(startVolume)
    let ms = Int((Self.speakerRampDuration.seconds * 1_000).rounded())
    note(.audio, "Ramping speaker gain (\(ms) ms)")
    let steps = Self.speakerRampSteps
    let stepDuration = Self.speakerRampDuration / steps
    let clock = clock
    rampTask = Task { [weak self] in
      for step in 1...steps {
        try? await clock.sleep(for: stepDuration)
        guard !Task.isCancelled else { return }
        let progress = Float(step) / Float(steps)
        let volume = step == steps ? 1.0 : startVolume + (1.0 - startVolume) * progress
        await self?.stepSpeakerRamp(generation: generation, volume: volume, finished: step == steps)
      }
    }
  }

  func stepSpeakerRamp(generation: Int, volume: Float, finished: Bool) {
    guard running, generation == rampGeneration else { return }
    setPlaybackVolume(volume)
    if finished { rampTask = nil }
  }

  func cancelSpeakerRamp() {
    rampGeneration += 1
    rampTask?.cancel()
    rampTask = nil
    setPlaybackVolume(1.0)
  }

  private func setPlaybackVolume(_ volume: Float) {
    guard playbackVolume != volume else { return }
    playbackVolume = volume
    player.volume = volume
    cueMixer.outputVolume = volume
    customSession?.notePlaybackVolume(volume)
  }

  func stop() {
    cancelSpeakerRamp()
    labInputTask?.cancel()
    labInputTask = nil
    guard running else { return }
    running = false
    qualityTask?.cancel()
    if let window = quality.takeWindow() {
      note(.audio, (window.problem ? "⚠︎ " : "") + window.text)
    }
    if let customSession {
      finishStop()
      audioHolder.release()
      finishStreams()
      customSession.noteStopped()
      return
    }
#if DEBUG
    if let gaps = renderedGaps.counter {
      VoiceCallSounds.shared.recordPlayback(.init(
        buffers: scheduledBuffers,
        underruns: underruns,
        renderedGaps: gaps.gaps,
        renderedGapMilliseconds: Int(Self.milliseconds(Int64(gaps.gapSamples)).rounded())
      ))
    }
#endif
    // A newer press silences this tail, but shared activation is independent.
    let generation = generation
    let superseded = AudioSessionGeneration.value != generation
    if !superseded { VoiceAudioLevels.shared.reset() }
    let shouldPlayEnd = !superseded && didConnect && !mediaReset
    let endSamples = VoiceCallSounds.shared.endCallClock(id: id, playEndCue: shouldPlayEnd)
    // Stop capture and disable VPIO immediately so the microphone and capture
    // engine are released at once.
    engine.inputNode.removeTap(onBus: 0)
    player.removeTap(onBus: 0)
    if hasCueTap {
      cueMixer.removeTap(onBus: 0)
      hasCueTap = false
    }
    player.stop()
    CallAudioPlayer.detach(from: engine)
    for cuePlayer in cuePlayers { cuePlayer.stop() }
    stopCues()
    try? AudioEngineGuard.perform("Disabling voice processing") {
      try engine.inputNode.setVoiceProcessingEnabled(false)
    }
    engine.stop()
    finishStreams()

    guard let endSamples,
          AudioSessionGeneration.value == generation,
          let tailPlayer = try? AVAudioPlayer(data: VoiceCallSoundBank.wavData(from: endSamples))
    else {
      finishStop()
      Task { await teardown.run(tail: nil) }
      return
    }

#if DEBUG
    if ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] != nil {
      tailPlayer.volume = 0
    }
    if VoiceCallSounds.shared.isTelemetryEnabled,
       let buffer = VoiceCallSoundBank.buffer(from: endSamples) {
      VoiceCallSounds.shared.recordMixerBuffer(buffer)
    }
#endif
    tailPlayer.prepareToPlay()
    tailPlayer.play()
    endTailPlayer = tailPlayer
    VoiceCallSounds.shared.noteEndTailStarted(latency: session.outputLatency + session.ioBufferDuration)

    AudioSessionGeneration.onNext(after: generation) { [weak self] in
      Task { await self?.finishStop() }
    }
    let tail = Duration.seconds(VoiceCallSoundBank.endTailWait(for: endSamples))
    Task { await teardown.run(tail: tail) }
  }

  /// The live hang-up's order: tail, haptic engine, then the session.
  private var teardown: CallAudioTeardown {
    CallAudioTeardown(
      sleep: { try? await Task.sleep(for: $0) },
      finishTail: { [weak self] in await self?.finishStop() },
      finishHaptics: { await LiveHaptics.shared.finishVoice() },
      release: { [audioHolder] in audioHolder.release() }
    )
  }

  private func finishStop() {
    guard !stopped else { return }
    stopped = true
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers.removeAll()
    endTailPlayer?.stop()
    endTailPlayer = nil
    if customSession == nil {
      VoiceCallSounds.shared.flushDebugLogAsync()
    }
  }

  private func installObservers() {
    guard customSession == nil else { return }
    let center = NotificationCenter.default
    observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] notification in
      let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
      let type = raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
      Task { await self?.handleInterruption(type) }
    })
    observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
      Task { await self?.handleConfigurationChange() }
    })
    observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
      Task { await self?.handleMediaReset() }
    })
    observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] notification in
      let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
      let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
      Task { await self?.handleRouteChange(reason) }
    })
  }

  func handleRouteChange(_ reason: AVAudioSession.RouteChangeReason?) {
    guard running, !interruptionInProgress else { return }
    if recoveryPending {
      recoverFromInterruption()
      return
    }
    switch reason {
    case .categoryChange:
      restoreCallCategory()
    case .oldDeviceUnavailable:
      handleOldDeviceUnavailable()
    case .newDeviceAvailable:
      handleNewDeviceAvailable()
    default:
      break
    }
  }

  /// Headphones unplugged or AirPods removed during a call: fall back to the
  /// receiver when at the ear, or to the speaker (with the gain ramp) otherwise.
  private func handleOldDeviceUnavailable() {
    guard !demo else { return }
    guard !VoiceAudioRoute.hasExternalOutput(session.outputPorts) else {
      cancelSpeakerRamp()
      try? session.overrideOutputAudioPort(.none)
      note(.audio, "Route changed · " + session.routeDescription)
      return
    }
    applyBuiltInOutputPort()
  }

  /// Headphones or Bluetooth connected during a call: clear any speaker
  /// override and follow the new device.
  private func handleNewDeviceAvailable() {
    guard !demo else { return }
    cancelSpeakerRamp()
    try? session.overrideOutputAudioPort(.none)
    if !VoiceAudioRoute.hasExternalOutput(session.outputPorts), !atEar {
      try? session.overrideOutputAudioPort(.speaker)
    }
    note(.audio, "Route changed · " + session.routeDescription)
  }

  /// Something else in the app replaced the call's category (a media viewer,
  /// or dictation's setup as in TestFlight 177): put it back and restore the
  /// current port override.
  private func restoreCallCategory() {
    guard running else { return }
    let external = VoiceAudioRoute.hasExternalOutput(session.outputPorts)
    let wantedOverride = VoiceAudioRoute.desiredOverride(atEar: atEar, hasExternalOutput: external, demo: demo)
    let categoryChanged = session.category != .playAndRecord
      || session.mode != mode
      || session.categoryOptions != sessionCategoryOptions
    let lostSpeakerOverride = wantedOverride == .speaker && !session.outputPorts.contains(.builtInSpeaker)
    guard categoryChanged || lostSpeakerOverride else { return }
    if categoryChanged {
      try? session.setCategory(.playAndRecord, mode: mode, options: sessionCategoryOptions)
      try? session.setPreferredInputNil()
    }
    try? session.overrideOutputAudioPort(wantedOverride)
    note(.audio, "⚠︎ Call audio session restored · " + session.routeDescription)
  }

  func handleInterruption(_ type: AVAudioSession.InterruptionType?) {
    switch type {
    case .began:
      guard running else {
        finishStop()
        return
      }
      interruptionInProgress = true
      recoveryPending = true
      audioHolder.invalidateActivation()
      cancelSpeakerRamp()
      if customSession == nil {
        engine.pause()
      }
      // What was queued won't play: drop it, so nothing waits on a drain.
      resetPlaybackQueue()
      if customSession == nil {
        player.stop()
        for cuePlayer in cuePlayers { cuePlayer.stop() }
        loopPlayer.stop()
      }
      note(.audio, "⚠︎ Audio interrupted (another app or call took it)")
      VoiceAudioLevels.shared.reset()
      eventContinuation?.yield(.interrupted)
    case .ended:
      guard running else { return }
      interruptionInProgress = false
      recoveryPending = true
      recoverFromInterruption()
    default:
      break
    }
  }

  private func recoverFromInterruption() {
    do {
      try audioHolder.activate {
        if session.category != .playAndRecord || session.mode != mode || session.categoryOptions != sessionCategoryOptions {
          try session.setCategory(.playAndRecord, mode: mode, options: sessionCategoryOptions)
          try? session.setPreferredInputNil()
        }
        try session.setActive(true)
      }
      let external = VoiceAudioRoute.hasExternalOutput(session.outputPorts)
      try? session.overrideOutputAudioPort(
        VoiceAudioRoute.desiredOverride(atEar: atEar, hasExternalOutput: external, demo: demo)
      )
      cancelSpeakerRamp()
      // The route may have changed while interrupted (AirPods during a phone
      // call): rebuild the tap for the format the engine has now.
      if customSession == nil {
        let hardwareFormat = engine.inputNode.outputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else { return }
        engine.inputNode.removeTap(onBus: 0)
        try installTap(format: hardwareFormat)
      }
      try startPlayback()
      if customSession == nil, let loopSamples { startLoop(loopSamples) }
      recoveryPending = false
      eventContinuation?.yield(.resumed)
    } catch {
      AppLog.voice.error("Couldn’t resume call audio (\((error as NSError).code))")
    }
  }

  /// 50ms buffers converted to the transport format; muting, and the gate
  /// before the call connects, drop them at the tap so nothing reaches the socket.
  private func installTap(format hardwareFormat: AVAudioFormat) throws {
    let forwarder = CaptureForwarder(format: hardwareFormat, gate: captureGate, continuation: captureContinuation, quality: quality)
    try AudioEngineGuard.perform("Tapping the microphone") {
      engine.inputNode.installTap(onBus: 0, bufferSize: AVAudioFrameCount(hardwareFormat.sampleRate / 20), format: hardwareFormat) { buffer, _ in
#if DEBUG
        if VoiceLabInput.isEnabled { return }
#endif
        forwarder.receive(buffer)
      }
    }
  }

  /// A route change (AirPods on/off) can swap the hardware rate; the tap and
  /// converter must be rebuilt for the new format, and any cleared speaker
  /// override re-asserted.
  func handleConfigurationChange() {
    guard running, !interruptionInProgress else { return }
    if recoveryPending {
      recoverFromInterruption()
      return
    }
    let external = VoiceAudioRoute.hasExternalOutput(session.outputPorts)
    let wantedOverride = VoiceAudioRoute.desiredOverride(atEar: atEar, hasExternalOutput: external, demo: demo)
    if wantedOverride == .speaker, !session.outputPorts.contains(.builtInSpeaker) {
      try? session.overrideOutputAudioPort(.speaker)
    }
    if customSession != nil {
      note(.audio, "Route changed · " + session.routeDescription)
      do { try startPlayback() } catch { return }
      eventContinuation?.yield(.routeChanged)
      return
    }
    // Keep the old tap until there's a usable format to replace it with.
    let hardwareFormat = engine.inputNode.outputFormat(forBus: 0)
    guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else { return }
    engine.inputNode.removeTap(onBus: 0)
    try? installTap(format: hardwareFormat)
    note(.audio, "Route changed · " + session.routeDescription)
    if !engine.isRunning {
      scheduler.stop()
      do { try startPlayback() } catch { return }
    }
    eventContinuation?.yield(.routeChanged)
  }

  func handleMediaReset() {
    mediaReset = true
    audioHolder.release()
    guard running else {
      finishStop()
      return
    }
    eventContinuation?.yield(.mediaServicesReset)
    stop()
  }
}

/// A hang-up's teardown, in order: the end tail plays out, the haptic engine
/// stops, and only then is the shared session released. iOS refuses to
/// deactivate a session a player or the haptic engine still runs on, and
/// a refused deactivation used to leave it in play-and-record, muting the
/// app's haptics and slowing dictation until a reboot.
nonisolated struct CallAudioTeardown: Sendable {
  /// The stop closure's backstop for a wedged `stop()`: past the longest
  /// tail (about 0.9 s) plus the haptic engine's finish (under 1 s).
  static let deadline: Duration = .seconds(3)

  var sleep: @Sendable (Duration) async -> Void
  var finishTail: @Sendable () async -> Void
  var finishHaptics: @Sendable () async -> Void
  var release: @Sendable () -> Void

  /// `tail` is how long the end cue plays; `nil` when none played.
  func run(tail: Duration?) async {
    if let tail { await sleep(tail) }
    await finishTail()
    await sleep(tail == nil ? .milliseconds(500) : .milliseconds(250))
    await finishHaptics()
    release()
  }
}

nonisolated enum VoiceAudioDemoMode {
  static var isEnabled: Bool {
    @Shared(.voiceDemoMode) var enabled
    return DeveloperMode.isEnabled && enabled
  }
}
