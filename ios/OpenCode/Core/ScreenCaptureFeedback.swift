import AudioToolbox
import ComposableArchitecture
import MediaAccessibility
import UIKit

/// What the person sees and hears when the app captures its own screen
/// (Voice Screenshots, the agent's screen tools): a camera-style flash that
/// decays, and the shutter. Every self-capture goes through
/// `ScreenCaptureFeedback.capture(in:_:)`, which captures first and flashes
/// after, so the flash is never in the picture.
nonisolated struct ScreenCaptureFeedbackClient: Sendable {
  /// The app just captured its own screen in `scene` (nil when unknown):
  /// flash it and play the shutter.
  var shutter: @MainActor @Sendable (UIWindowScene?) -> Void = { _ in }
}

nonisolated extension ScreenCaptureFeedbackClient: DependencyKey {
  static let liveValue = Self(shutter: { LiveScreenCaptureFeedback.shared.shutter(in: $0) })
  static let testValue = Self()
}

nonisolated extension DependencyValues {
  var screenCaptureFeedback: ScreenCaptureFeedbackClient {
    get { self[ScreenCaptureFeedbackClient.self] }
    set { self[ScreenCaptureFeedbackClient.self] = newValue }
  }
}

@MainActor
enum ScreenCaptureFeedback {
  /// Runs `capture` of the app's own screen in `scene`, the scene of the
  /// window it draws, then, when it succeeded, flashes that scene and plays
  /// the shutter. A refused capture shows nothing.
  static func capture<Success, Failure: Error>(
    in scene: UIWindowScene?,
    _ capture: @MainActor () -> Result<Success, Failure>
  ) -> Result<Success, Failure> {
    let result = capture()
    if case .success = result {
      @Dependency(\.screenCaptureFeedback) var feedback
      feedback.shutter(scene)
    }
    return result
  }

  /// The same for a capture that returns nothing when refused.
  static func capture<Success>(in scene: UIWindowScene?, optional capture: @MainActor () -> Success?) -> Success? {
    let image = capture()
    if image != nil {
      @Dependency(\.screenCaptureFeedback) var feedback
      feedback.shutter(scene)
    }
    return image
  }
}

/// Tuned on the phone (Settings → Diagnostics → Developer Mode → Tuning).
/// The flash decays on `Motion.dim` (`Motion.reduced` under Reduce Motion).
nonisolated enum ScreenFlashTunables {
  static let opacity = Tunable<Double>("motion.screenshotFlash.opacity", "Screenshot flash peak", default: 0.85, in: 0...1, step: 0.05)
  static let reducedOpacity = Tunable<Double>("motion.screenshotFlash.reducedOpacity", "Reduce Motion: dim peak", default: 0.18, in: 0...0.6, step: 0.02)
}

/// How the flash looks under the person's accessibility settings.
nonisolated struct ScreenFlashStyle: Equatable, Sendable {
  enum Tone: Equatable, Sendable { case white, dim }
  var tone: Tone
  var peak: Double
  /// Reduce Motion: the dim decays on `Motion.reduced`.
  var reduceMotion: Bool

  var duration: Double { Motion.dim.curve(reduceMotion: reduceMotion).duration }

  /// A white flash; with Reduce Motion a softer, shorter dim; with Dim
  /// Flashing Lights none at all.
  static func resolve(reduceMotion: Bool, dimFlashingLights: Bool) -> Self? {
    if dimFlashingLights { return nil }
    if reduceMotion {
      return Self(tone: .dim, peak: ScreenFlashTunables.reducedOpacity.value, reduceMotion: true)
    }
    return Self(tone: .white, peak: ScreenFlashTunables.opacity.value, reduceMotion: false)
  }
}

/// The live flash and shutter. The shutter is the app's own
/// (`ShutterSystemSound`), a UI sound that follows the Ring/Silent switch and
/// needs no audio session; during a call it plays on the call's own engine
/// instead (`VoiceCallCueClient`), and while dictation or media holds the
/// session it stays quiet.
@MainActor
final class LiveScreenCaptureFeedback {
  fileprivate static let shared = LiveScreenCaptureFeedback()

  private let flash = ScreenFlash()
  private let sound = ShutterSystemSound()

  func shutter(in captured: UIWindowScene?) {
    if let scene = Self.foreground(captured) ?? Self.flashScene(),
       let style = ScreenFlashStyle.resolve(
         reduceMotion: UIAccessibility.isReduceMotionEnabled,
         dimFlashingLights: MADimFlashingLightsEnabled()
       ) {
      flash.play(style, in: scene)
    }
    playShutterSound()
  }

  private func playShutterSound() {
    @Dependency(\.voiceCallCues) var callCues
    if callCues.shutter() { return }
    @Dependency(\.audioSessionOwner) var audioSession
    guard audioSession.withIdleState({ $0 }) else { return }
#if targetEnvironment(simulator)
    // Simulators play through the Mac's speakers (as `SoundEffectsPlayback.live()`).
    guard ProcessInfo.processInfo.environment["OPENCODE_SIMULATOR_SOUNDS"] == "1" else { return }
#endif
    sound.play()
  }

  private static func foreground(_ scene: UIWindowScene?) -> UIWindowScene? {
    guard let scene, scene.activationState == .foregroundActive else { return nil }
    return scene
  }

  /// When the capture didn't say: the one floating the call, else the one
  /// last touched, else the only foreground one.
  private static func flashScene() -> UIWindowScene? {
    let scenes = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .filter { $0.activationState == .foregroundActive }
    if let calling = scenes.first(where: { $0.windows.contains { !$0.isHidden && ($0 as? FloatingCallWindow)?.content.call != nil } }) {
      return calling
    }
    if let touched = ActiveScene.current, scenes.contains(where: { $0 === touched }) { return touched }
    return scenes.count == 1 ? scenes[0] : nil
  }
}

/// A window over everything (sheets, the floating call, the keyboard) that
/// shows the flash. It never takes touches, focus or the status bar, and its
/// own alpha carries the flash, so from the first frame of the decay its
/// model value is 0 and window-walking captures skip it.
@MainActor
private final class ScreenFlash {
  private var window: UIWindow?
  private var generation = 0

  func play(_ style: ScreenFlashStyle, in scene: UIWindowScene) {
    let window = window(in: scene)
    generation += 1
    let current = generation
    window.layer.removeAllAnimations()
    window.backgroundColor = style.tone == .white ? .white : .black
    window.alpha = style.peak
    window.isHidden = false
    Motion.dim.animate(reduceMotion: style.reduceMotion) {
      window.alpha = 0
    } completion: { [weak self] _ in
      guard let self, generation == current else { return }
      detach()
    }
  }

  private func window(in scene: UIWindowScene) -> UIWindow {
    if let window, window.windowScene === scene { return window }
    detach()
    let window = PassthroughFlashWindow(windowScene: scene)
    // Above the keyboard's window; no root view controller, so it never
    // takes the status bar or focus.
    window.windowLevel = UIWindow.Level(rawValue: 10_000_002)
    window.isUserInteractionEnabled = false
    window.accessibilityElementsHidden = true
    window.alpha = 0
    self.window = window
    return window
  }

  /// Off screen and out of its scene between flashes, so it's in no
  /// scene's `windows` and holds no scene alive.
  private func detach() {
    guard let window else { return }
    window.layer.removeAllAnimations()
    window.isHidden = true
    window.windowScene = nil
    self.window = nil
  }
}

private final class PassthroughFlashWindow: UIWindow {
  override var canBecomeKey: Bool { false }
  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}

/// The app's own shutter outside a call: `VoiceShutterSound`'s two clicks,
/// louder, registered once as a UI system sound
/// (`AudioServicesCreateSystemSoundID`, `kAudioServicesPropertyIsUISound`).
/// A registered sound follows the Ring/Silent switch on every device,
/// unlike the system camera shutter, which some regions force on.
@MainActor
final class ShutterSystemSound {
  /// Louder than the call's cue (0.05), which sits under speech; this plays
  /// alone at the system volume.
  static let peak: Float = 0.4

  private var soundID: SystemSoundID?

  func play() {
    guard let id = soundID ?? register() else { return }
    AudioServicesPlaySystemSound(id)
  }

  private func register() -> SystemSoundID? {
    let samples = VoiceShutterSound.raw.map { $0 * (Self.peak / VoiceShutterSound.peak) }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("opencode-shutter.wav")
    do {
      try Self.wav(samples, sampleRate: PCM.sampleRate).write(to: url, options: .atomic)
    } catch {
      AppLog.app.error("Couldn’t write the shutter sound: \((error as NSError).domain) \((error as NSError).code)")
      return nil
    }
    var id: SystemSoundID = 0
    let status = AudioServicesCreateSystemSoundID(url as CFURL, &id)
    guard status == kAudioServicesNoError else {
      AppLog.app.error("Couldn’t register the shutter sound: status=\(status)")
      return nil
    }
    var isUISound: UInt32 = 1
    AudioServicesSetProperty(kAudioServicesPropertyIsUISound, UInt32(MemoryLayout<SystemSoundID>.size), &id, UInt32(MemoryLayout<UInt32>.size), &isUISound)
    soundID = id
    return id
  }

  /// Mono 16-bit PCM WAV.
  nonisolated static func wav(_ samples: [Float], sampleRate: Double) -> Data {
    let rate = UInt32(sampleRate)
    let dataBytes = UInt32(samples.count * 2)
    var data = Data()
    func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    data.append(contentsOf: Array("RIFF".utf8)); append(36 + dataBytes)
    data.append(contentsOf: Array("WAVE".utf8))
    data.append(contentsOf: Array("fmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
    append(rate); append(rate * 2); append(UInt16(2)); append(UInt16(16))
    data.append(contentsOf: Array("data".utf8)); append(dataBytes)
    for sample in samples { append(Int16(max(-1, min(1, sample)) * Float(Int16.max))) }
    return data
  }
}
