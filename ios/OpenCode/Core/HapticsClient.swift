import AVFoundation
import ComposableArchitecture
import os
import SwiftUI
import UIKit

/// Every haptic the app plays, named by what it means. `feedback` is the one
/// place that says how each feels; reducers play them through `HapticsClient`
/// and views through `.haptic(_:trigger:)`. A voice call's sound-synced Core
/// Haptics patterns live in `VoiceHapticDesign`, and their UIKit stand-ins in
/// `VoiceCallHaptic.fallback` below.
///
/// Haptics confirm what the finger did: a control acting, a choice changing,
/// a commit, a backing out, or a drag crossing the point where letting go
/// acts. Copies play `.tap`. Navigation (opening a sheet, a session,
/// scrolling, Jump to latest; opening the session sheet from the title is
/// the exception and taps) and closing a menu or panel stay quiet, like
/// the system's own. Requests and notices that arrive in the background, or
/// while a call has its own cues, play nothing. Haptics aren't motion, so
/// they play under Reduce Motion; the system's System Haptics switch
/// silences the generators.
nonisolated enum Haptic: String, CaseIterable, Sendable {
  /// A control acted: Send, Copy, a mic press, a menu opening.
  case tap
  /// A light control acted: the + menu and its recent photos opening, and
  /// choosing one of their rows. As light as a pick (Kit: “too powerful on
  /// those two pluses. They should be lighter”).
  case lightTap
  /// A choice changed: a toggle, a picker, pin, mute, read, a row reached by sliding.
  case selection
  /// A firm commit: starting a call, deleting a session, stopping a shell.
  case confirm
  /// Backing out of something in progress: ending a call, cancelling
  /// dictation, Stop, closing a call's failure.
  case cancel
  /// A drag crossed the point where letting go acts: Catch Up's card,
  /// arming a held mic's lock or cancel.
  case threshold
  /// A drag or tap committed the session drawer to opening or closing.
  case snap
  /// Something on screen needs the user: a pending request docked, an urgent notice.
  case attention
  case success
  case warning
  case error

  var feedback: HapticFeedback {
    switch self {
    case .tap: .impact(.light)
    case .lightTap: .selection
    case .selection: .selection
    case .confirm: .impact(.medium, intensity: 0.75)
    case .cancel: .impact(.soft, intensity: 0.85)
    case .threshold: .impact(.light)
    case .snap: .impact(.soft, intensity: 0.7)
    case .attention: .impact(.rigid, intensity: 0.7)
    case .success: .notification(.success)
    case .warning: .notification(.warning)
    case .error: .notification(.error)
    }
  }
}

nonisolated extension VoiceCallHaptic {
  /// Where Core Haptics can't play the call's own pattern (no engine yet, or
  /// a device without one). The call's start, connect and end are the
  /// vocabulary's confirm, success and cancel.
  var fallback: HapticFeedback {
    switch self {
    case .callStarted: Haptic.confirm.feedback
    case .sweepPass: .impact(.rigid, intensity: 0.5)
    case .connected: Haptic.success.feedback
    case .muted: .impact(.soft, intensity: 0.6)
    case .unmuted: .impact(.rigid, intensity: 0.65)
    case .ended: Haptic.cancel.feedback
    }
  }
}

/// One UIKit feedback: which generator, and how strongly.
nonisolated enum HapticFeedback: Hashable, Sendable {
  case selection
  case impact(UIKit.UIImpactFeedbackGenerator.FeedbackStyle, intensity: CGFloat = 1)
  case notification(UIKit.UINotificationFeedbackGenerator.FeedbackType)
}

@available(*, unavailable, message: "Use @Dependency(\\.haptics) or .haptic(_:trigger:condition:) instead of UIFeedbackGenerator (OpenCode/HapticsClient.swift).")
nonisolated struct UIFeedbackGenerator {}

@available(*, unavailable, message: "Use @Dependency(\\.haptics) or .haptic(_:trigger:condition:) instead of UIImpactFeedbackGenerator (OpenCode/HapticsClient.swift).")
nonisolated struct UIImpactFeedbackGenerator {
  typealias FeedbackStyle = UIKit.UIImpactFeedbackGenerator.FeedbackStyle
  init() {}
  init(style: FeedbackStyle) {}
}

@available(*, unavailable, message: "Use @Dependency(\\.haptics) or .haptic(_:trigger:condition:) instead of UISelectionFeedbackGenerator (OpenCode/HapticsClient.swift).")
nonisolated struct UISelectionFeedbackGenerator {
  init() {}
}

@available(*, unavailable, message: "Use @Dependency(\\.haptics) or .haptic(_:trigger:condition:) instead of UINotificationFeedbackGenerator (OpenCode/HapticsClient.swift).")
nonisolated struct UINotificationFeedbackGenerator {
  typealias FeedbackType = UIKit.UINotificationFeedbackGenerator.FeedbackType
  init() {}
}

nonisolated struct HapticsClient: Sendable {
  var play: @MainActor @Sendable (Haptic) -> Void = { _ in }
  /// A touch that may end in `haptic` began: wake its generator so it plays without delay.
  var prepare: @MainActor @Sendable (Haptic) -> Void = { _ in }
  var voice: @MainActor @Sendable (VoiceCallHaptic) -> Void = { _ in }
  /// The call the button's tap asked for failed to start: its scanner timeline ends.
  var cancelPendingVoiceStart: @MainActor @Sendable () -> Void = {}
}

nonisolated extension HapticsClient: DependencyKey {
  static let liveValue = Self(
    play: { LiveHaptics.shared.play($0) },
    prepare: { LiveHaptics.shared.prepare($0.feedback) },
    voice: { LiveHaptics.shared.voice($0) },
    cancelPendingVoiceStart: { VoiceCallSounds.shared.cancelPendingStart() }
  )

  static let testValue = Self()
}

extension View {
  /// Plays `haptic` when `trigger` changes and `condition` holds: the views'
  /// way into the vocabulary, as `HapticsClient` is the reducers'.
  func haptic<T: Equatable>(
    _ haptic: Haptic,
    trigger: T,
    condition: @escaping (_ old: T, _ new: T) -> Bool = { _, _ in true }
  ) -> some View {
    modifier(HapticTrigger(haptic: haptic, trigger: trigger, condition: condition))
  }
}

private struct HapticTrigger<Trigger: Equatable>: ViewModifier {
  let haptic: Haptic
  let trigger: Trigger
  let condition: (Trigger, Trigger) -> Bool
  @Dependency(\.haptics) private var haptics

  func body(content: Content) -> some View {
    content.onChange(of: trigger) { old, new in
      if condition(old, new) { haptics.play(haptic) }
    }
  }
}

/// The app's only feedback generators: one per kind, made on first use and
/// prepared again after each play, so the next one has no latency.
@MainActor
final class LiveHaptics {
  static let shared = LiveHaptics()
  private let isActive: @MainActor () -> Bool
  private let sounds: VoiceCallSounds
  private var selectionGenerator: UIKit.UISelectionFeedbackGenerator?
  private var notificationGenerator: UIKit.UINotificationFeedbackGenerator?
  private var impactGenerators: [UIKit.UIImpactFeedbackGenerator.FeedbackStyle: UIKit.UIImpactFeedbackGenerator] = [:]

  init(
    isActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active },
    sounds: VoiceCallSounds = .shared,
    voiceEngine: (any VoiceHapticPlaying)? = nil
  ) {
    self.isActive = isActive
    self.sounds = sounds
    self.voiceEngine = voiceEngine ?? VoiceHapticEngine()
  }

  /// Plays nothing while the app isn't active (requests and notices also
  /// arrive in the background). Returns whether the app could feel it.
  @discardableResult
  func play(_ haptic: Haptic) -> Bool {
    trace(haptic.rawValue)
    guard isActive() else { return false }
    if haptic == .cancel { lastCancel = .now }
    guard !isLabRunWithoutHardwareHaptics else { return true }
    occur(haptic.feedback)
    return true
  }

  func prepare(_ feedback: HapticFeedback) {
    guard isActive(), !isLabRunWithoutHardwareHaptics else { return }
    generator(for: feedback).prepare()
  }

  private func occur(_ feedback: HapticFeedback) {
    switch feedback {
    case .selection:
      let generator = selection()
      generator.selectionChanged()
      generator.prepare()
    case let .impact(style, intensity):
      let generator = impact(style)
      generator.impactOccurred(intensity: intensity)
      generator.prepare()
    case let .notification(type):
      let generator = notification()
      generator.notificationOccurred(type)
      generator.prepare()
    }
  }

  private func generator(for feedback: HapticFeedback) -> UIKit.UIFeedbackGenerator {
    switch feedback {
    case .selection: selection()
    case let .impact(style, _): impact(style)
    case .notification: notification()
    }
  }

  private func selection() -> UIKit.UISelectionFeedbackGenerator {
    if let selectionGenerator { return selectionGenerator }
    let generator = UIKit.UISelectionFeedbackGenerator()
    selectionGenerator = generator
    return generator
  }

  private func notification() -> UIKit.UINotificationFeedbackGenerator {
    if let notificationGenerator { return notificationGenerator }
    let generator = UIKit.UINotificationFeedbackGenerator()
    notificationGenerator = generator
    return generator
  }

  private func impact(_ style: UIKit.UIImpactFeedbackGenerator.FeedbackStyle) -> UIKit.UIImpactFeedbackGenerator {
    if let generator = impactGenerators[style] { return generator }
    let generator = UIKit.UIImpactFeedbackGenerator(style: style)
    impactGenerators[style] = generator
    return generator
  }

  private var isLabRunWithoutHardwareHaptics: Bool {
#if DEBUG
    let env = ProcessInfo.processInfo.environment
    if env["OPENCODE_LAB_VOICE_HAPTICS"] != nil { return false }
    return VoiceLabDemo.isEnabled || VoiceLabDemo.hasStandInServer || env["OPENCODE_LAB_SERVER_URL"] != nil
#else
    return false
#endif
  }

  /// Records what a haptic request met, for Developer Mode traces. The
  /// audio session is read off the main thread.
  private func trace(_ kind: String) {
#if DEBUG
    HapticLabCaption.show(kind)
    // One event per haptic in a Motion X-ray, to count them per interaction.
    if MotionXRay.shared.isRecording { MotionXRay.shared.noteEvent(kind: "haptic", name: kind) }
#endif
    guard DiagnosticsRecorder.shared.isEnabled || LabMarks.isEnabled else { return }
    let active = isActive()
    let call = voiceEngine.isCallActive
    Task.detached {
      let audio = AudioSessionHaptics.AudioState.current()
      let every = LabMarks.isEnabled || DeveloperMode.isEnabled
      let met = AudioSessionHaptics.Met(appActive: active, callActive: call, audio: audio)
      guard AudioSessionHaptics.traced.withLock({ $0.admits(met, every: every) }) else { return }
      LabMarks.mark(AudioSessionHaptics.traceLine(kind: kind, appActive: active, callActive: call, audio: audio))
    }
  }

  // MARK: Voice call

  /// Core Haptics for the call's cues where the device has haptics; the
  /// UIKit generators everywhere else.
  private let voiceEngine: any VoiceHapticPlaying
  private var fallbackTicks: [Task<Void, Never>] = []
  private var fallbackHangUp: Task<Void, Never>?
  /// When End's press last played `.cancel`, so the call's landing doesn't repeat it.
  private var lastCancel: ContinuousClock.Instant?

  private var canPlayVoice: Bool {
    isActive() && !isLabRunWithoutHardwareHaptics
  }

  /// Once the call's audio session is active.
  func prepareVoice() {
    guard canPlayVoice else { return }
    prepareVoiceFallbacks()
    voiceEngine.prepare()
  }

  /// The call's controls: start, mute, unmute, and hanging up.
  func voice(_ haptic: VoiceCallHaptic) {
    trace("voice.\(haptic.rawValue)")
    // Where the beam is, before recording the hang-up moves the clock to ending.
    let ending = haptic == .ended ? sounds.endingShape() : nil
    guard isActive() else {
      // The tap starts the scanner's timeline whether or not anything plays.
      if haptic == .callStarted { sounds.recordHaptic(haptic) }
      return
    }
    sounds.recordHaptic(haptic)
    // A new call: an earlier hang-up's late stand-in would land in it.
    if haptic == .callStarted { fallbackHangUp?.cancel() }
    guard !isLabRunWithoutHardwareHaptics else { return }
    switch haptic {
    case .ended:
      guard let ending else { return }
      voiceHangUp(drawn: ending.drawn, origin: ending.origin, overshoot: ending.overshoot, width: ending.width, at: .now)
    case .muted, .unmuted:
      if voiceEngine.isCallActive, let pattern = VoiceHapticDesign.control(haptic), voiceEngine.play(pattern, at: .now) { return }
      fallback(haptic)
    case .callStarted, .sweepPass, .connected:
      // A call starts before its audio session (and the Core Haptics engine) exists.
      fallback(haptic)
    }
  }

  /// Schedules the tick for a connecting turnaround ping whose buffer is
  /// scheduled at `anchor` and heard `audioDelay` later. The request crossed
  /// to the main actor, so the call may have connected or hung up since:
  /// a tick then would be stray.
  @discardableResult
  func voiceTick(_ cue: DotScopeSimulation.Cue, at anchor: ContinuousClock.Instant, audioDelay: Double) -> Bool {
    guard canPlayVoice, sounds.ticksAreDue else { return false }
    let pattern = VoiceHapticDesign.tick(cue, audioDelay: audioDelay)
    if VoiceHapticEngine.isSupported {
      return voiceEngine.play(pattern, at: anchor, kind: .tick)
    }
    let due = anchor + .seconds(pattern.transients.first ?? 0)
    fallbackTicks.removeAll(where: \.isCancelled)
    fallbackTicks.append(Task { [weak self] in
      try? await Task.sleep(until: due, clock: .continuous)
      guard !Task.isCancelled, self?.isActive() == true else { return }
      self?.fallback(.sweepPass)
    })
    return true
  }

  func cancelVoiceTicks() {
    voiceEngine.cancel(.tick)
    for task in fallbackTicks { task.cancel() }
    fallbackTicks.removeAll()
  }

  /// The connect chord's bloom, anchored where its buffer was scheduled.
  func voiceConnected(at anchor: ContinuousClock.Instant, audioDelay: Double, origin: Float, overshoot: Float = 0, width: Float) {
    cancelVoiceTicks()
    guard canPlayVoice else { return }
    let pattern = VoiceHapticDesign.connect(audioDelay: audioDelay, origin: origin, overshoot: overshoot, width: width)
    if !voiceEngine.play(pattern, at: anchor) { fallback(.connected) }
  }

  /// The landing as the ending sweep, which began at `anchor`, reaches End.
  /// Plays on the Core Haptics engine only while it belongs to a call: a
  /// hang-up before the call's clock starts (preflight, the microphone
  /// prompt) would start an earlier call's engine with nothing left to stop
  /// it. Returns whether it played on the engine.
  @discardableResult
  func voiceHangUp(drawn: Bool, origin: Float, overshoot: Float = 0, width: Float, at anchor: ContinuousClock.Instant) -> Bool {
    cancelVoiceTicks()
    guard canPlayVoice else { return false }
    let pattern = VoiceHapticDesign.hangUp(drawn: drawn, origin: origin, overshoot: overshoot, width: width)
    let due = anchor + .seconds(pattern.transients.first ?? 0)
    // A press's `.cancel` already answered: a landing too close to it would
    // blur into a stutter, and the UIKit stand-in is that same feedback.
    let pressed = lastCancel.map { anchor - $0 < .seconds(1) } ?? false
    if pressed, let lastCancel, due - lastCancel < .seconds(VoiceHapticDesign.minimumGap) { return false }
    if voiceEngine.isCallActive, voiceEngine.play(pattern, at: anchor) { return true }
    guard !pressed else { return false }
    fallbackHangUp?.cancel()
    fallbackHangUp = Task { [weak self] in
      try? await Task.sleep(until: due, clock: .continuous)
      guard !Task.isCancelled, self?.isActive() == true else { return }
      self?.fallback(.ended)
    }
    return false
  }

  /// The rumble under the hang-up glide, whose sound started at `anchor`.
  func voiceGlide(at anchor: ContinuousClock.Instant, audioDelay: Double) {
    guard canPlayVoice else { return }
    voiceEngine.play(VoiceHapticDesign.glide(audioDelay: audioDelay), at: anchor)
  }

  /// The call's clock ended: no more ticks, and its engine is no longer kept for it.
  func endVoiceCall() {
    cancelVoiceTicks()
    voiceEngine.endCall()
  }

  /// After a call, before its audio session is deactivated. Leaves a call
  /// started since alone.
  func finishVoice() async {
    await voiceEngine.finish()
  }

  private func fallback(_ haptic: VoiceCallHaptic) {
    occur(haptic.fallback)
    // The call's next cue may use another generator: keep them all awake.
    prepareVoiceFallbacks()
  }

  private func prepareVoiceFallbacks() {
    for haptic in [VoiceCallHaptic.sweepPass, .connected, .muted, .unmuted, .ended] {
      generator(for: haptic.fallback).prepare()
    }
  }
}

/// iOS mutes every haptic and system sound in the app while its audio
/// session records, unless the session allows them. Dictation and calls
/// both record, and both have controls that tick mid-recording.
nonisolated enum AudioSessionHaptics {
  struct AudioState: Equatable, Sendable {
    var category: String
    var mode: String
    var allowsHaptics: Bool
    var dictating: Bool
    var otherAudio: Bool

    static func current() -> Self {
      let session = AVAudioSession.sharedInstance()
      return Self(
        category: session.category.rawValue,
        mode: session.mode.rawValue,
        allowsHaptics: session.allowHapticsAndSystemSoundsDuringRecording,
        dictating: DictationAudioSession.isRecording,
        otherAudio: session.isOtherAudioPlaying
      )
    }
  }

  /// What a haptic request met: the app, the call and the audio session.
  struct Met: Equatable, Sendable {
    var appActive: Bool
    var callActive: Bool
    var audio: AudioState
  }

  /// Which haptics get a trace line. Every one in Developer Mode and the
  /// lab; otherwise only one that met something new since the last line, so
  /// a muted haptic still shows what muted it without a timeline event and
  /// journal write for every tap.
  struct TraceFilter: Sendable {
    private var last: Met?

    mutating func admits(_ met: Met, every: Bool) -> Bool {
      defer { last = met }
      return every || met != last
    }
  }

  static let traced = OSAllocatedUnfairLock(initialState: TraceFilter())

  /// One content-free line: what was asked for, whether the app was active,
  /// and what the audio session was doing.
  static func traceLine(kind: String, appActive: Bool, callActive: Bool, audio: AudioState) -> String {
    let category = audio.category.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
    let mode = audio.mode.replacingOccurrences(of: "AVAudioSessionMode", with: "")
    return "haptic_\(kind) app=\(appActive ? "active" : "inactive") audio=\(category)/\(mode)"
      + " allow=\(audio.allowsHaptics ? 1 : 0) dictating=\(audio.dictating ? 1 : 0)"
      + " call=\(callActive ? 1 : 0) other=\(audio.otherAudio ? 1 : 0)"
  }
}

nonisolated extension DependencyValues {
  var haptics: HapticsClient {
    get { self[HapticsClient.self] }
    set { self[HapticsClient.self] = newValue }
  }
}

#if DEBUG
/// `-lab-haptic-caption`: haptics can't be recorded, so a lab recording shows
/// each one LiveHaptics receives as a caption at the top of the screen.
@MainActor
enum HapticLabCaption {
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-haptic-caption")
  private static var window: UIWindow?
  private static var label: UILabel?
  private static var generation = 0
  private static var recent: [String] = []
  private static var lastShown: ContinuousClock.Instant?

  static func show(_ kind: String) {
    guard isEnabled, let label = label ?? makeLabel() else { return }
    generation += 1
    let shown = generation
    // Haptics a press plays together (End's cancel and the call's cue) read as one caption.
    let now = ContinuousClock.now
    if let lastShown, now - lastShown < .milliseconds(500) { recent.append(kind) } else { recent = [kind] }
    lastShown = now
    label.text = "  haptic · \(recent.joined(separator: " + "))  "
    label.layer.removeAllAnimations()
    label.alpha = 1
    Task {
      // motion-allow: sleep-visual-timer -- the caption's 1.2 s read, a dwell
      try? await Task.sleep(for: .seconds(1.2))
      guard shown == generation else { return }
      Motion.dim.animate(reduceMotion: MotionReduce.isEnabled) { label.alpha = 0 }
    }
  }

  private static func makeLabel() -> UILabel? {
    guard let scene = ActiveScene.scene(UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first) else { return nil }
    let window = UIWindow(windowScene: scene)
    window.windowLevel = .alert + 1
    window.isUserInteractionEnabled = false
    window.backgroundColor = .clear
    let label = UILabel()
    label.font = .monospacedSystemFont(ofSize: 15, weight: .semibold)
    label.textColor = .white
    label.backgroundColor = .systemOrange
    label.layer.cornerRadius = 8
    label.layer.masksToBounds = true
    label.translatesAutoresizingMaskIntoConstraints = false
    let root = UIViewController()
    root.view.backgroundColor = .clear
    root.view.isUserInteractionEnabled = false
    root.view.addSubview(label)
    NSLayoutConstraint.activate([
      label.centerXAnchor.constraint(equalTo: root.view.centerXAnchor),
      label.topAnchor.constraint(equalTo: root.view.safeAreaLayoutGuide.topAnchor, constant: 56),
      label.heightAnchor.constraint(equalToConstant: 30),
    ])
    window.rootViewController = root
    window.isHidden = false
    self.window = window
    self.label = label
    return label
  }
}
#endif
