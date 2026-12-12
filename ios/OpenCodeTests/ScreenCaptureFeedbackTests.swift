import Dependencies
import Synchronization
import Testing
@testable import OpenCode

/// Every self-capture flashes and plays the shutter after it captures, and
/// only when it captured something.
@MainActor
struct ScreenCaptureFeedbackTests {
  private struct Refused: Error {}

  @Test func shuttersAfterASuccessfulCapture() throws {
    let events = Mutex<[String]>([])
    let result = withDependencies {
      $0.screenCaptureFeedback.shutter = { _ in events.withLock { $0.append("shutter") } }
    } operation: {
      ScreenCaptureFeedback.capture(in: nil) { () -> Result<Int, Refused> in
        events.withLock { $0.append("capture") }
        return .success(1)
      }
    }
    #expect(try result.get() == 1)
    #expect(events.withLock { $0 } == ["capture", "shutter"], "The flash is never in the picture")
  }

  @Test func refusedCapturesShowNothing() {
    let shutters = Mutex(0)
    withDependencies {
      $0.screenCaptureFeedback.shutter = { _ in shutters.withLock { $0 += 1 } }
    } operation: {
      _ = ScreenCaptureFeedback.capture(in: nil) { () -> Result<Int, Refused> in .failure(Refused()) }
      _ = ScreenCaptureFeedback.capture(in: nil, optional: { () -> Int? in nil })
    }
    #expect(shutters.withLock { $0 } == 0)
  }

  @Test func optionalCapturesShutterWhenTheyCapture() {
    let shutters = Mutex(0)
    let image = withDependencies {
      $0.screenCaptureFeedback.shutter = { _ in shutters.withLock { $0 += 1 } }
    } operation: {
      ScreenCaptureFeedback.capture(in: nil, optional: { () -> Int? in 7 })
    }
    #expect(image == 7)
    #expect(shutters.withLock { $0 } == 1)
  }

  @Test func flashFollowsAccessibilitySettings() {
    #expect(ScreenFlashStyle.resolve(reduceMotion: false, dimFlashingLights: true) == nil)
    #expect(ScreenFlashStyle.resolve(reduceMotion: true, dimFlashingLights: true) == nil)
    let flash = ScreenFlashStyle.resolve(reduceMotion: false, dimFlashingLights: false)
    #expect(flash == .init(tone: .white, peak: ScreenFlashTunables.opacity.value, reduceMotion: false))
    let dim = ScreenFlashStyle.resolve(reduceMotion: true, dimFlashingLights: false)
    #expect(dim == .init(tone: .dim, peak: ScreenFlashTunables.reducedOpacity.value, reduceMotion: true))
    #expect(dim.map { $0.peak < (flash?.peak ?? 0) && $0.duration < (flash?.duration ?? 0) } == true, "Softer and shorter")
  }

  /// The shutter outside a call is the app's own sound, registered from a
  /// WAV so it follows the Ring/Silent switch everywhere.
  @Test func shutterWavIsMono16BitPCM() {
    let samples = VoiceShutterSound.raw.map { $0 * (ShutterSystemSound.peak / VoiceShutterSound.peak) }
    let wav = ShutterSystemSound.wav(samples, sampleRate: 24_000)
    func u32(_ at: Int) -> UInt32 { wav[at..<at + 4].enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * $1.offset) } }
    func u16(_ at: Int) -> UInt16 { UInt16(wav[at]) | UInt16(wav[at + 1]) << 8 }
    #expect(String(decoding: wav[0..<4], as: UTF8.self) == "RIFF")
    #expect(String(decoding: wav[8..<12], as: UTF8.self) == "WAVE")
    #expect(u16(20) == 1 && u16(22) == 1 && u32(24) == 24_000 && u16(34) == 16, "PCM, mono, 24 kHz, 16-bit")
    #expect(Int(u32(40)) == samples.count * 2 && wav.count == 44 + samples.count * 2)
    let loudest = stride(from: 44, to: wav.count, by: 2).map { abs(Int(Int16(bitPattern: u16($0)))) }.max() ?? 0
    #expect(abs(Double(loudest) / Double(Int16.max) - Double(ShutterSystemSound.peak)) < 0.01)
  }
}
