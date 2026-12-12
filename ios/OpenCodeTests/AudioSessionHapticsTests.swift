import AVFoundation
import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

struct AudioSessionHapticsTests {
  @Test func traceLineIsContentFreeAndNamesWhatMutesHaptics() {
    let audio = AudioSessionHaptics.AudioState(
      category: AVAudioSession.Category.playAndRecord.rawValue,
      mode: AVAudioSession.Mode.voiceChat.rawValue,
      allowsHaptics: false,
      dictating: true,
      otherAudio: false
    )
    #expect(
      AudioSessionHaptics.traceLine(kind: "impact", appActive: true, callActive: false, audio: audio)
        == "haptic_impact app=active audio=PlayAndRecord/VoiceChat allow=0 dictating=1 call=0 other=0"
    )
  }

  /// Outside Developer Mode and the lab, twenty taps against the same audio
  /// session make one trace line, and a change (dictation muting haptics)
  /// makes another; with tracing on, every tap gets one.
  @Test func tracesEveryHapticOnlyWhileTracingOtherwiseOnlyWhatChanged() {
    let ambient = AudioSessionHaptics.Met(
      appActive: true, callActive: false,
      audio: .init(category: AVAudioSession.Category.ambient.rawValue, mode: AVAudioSession.Mode.default.rawValue,
                   allowsHaptics: true, dictating: false, otherAudio: false)
    )
    var muted = ambient
    muted.audio.category = AVAudioSession.Category.playAndRecord.rawValue
    muted.audio.allowsHaptics = false
    muted.audio.dictating = true

    var filter = AudioSessionHaptics.TraceFilter()
    let quiet = (0..<20).count { _ in filter.admits(ambient, every: false) }
    #expect(quiet == 1)
    let changes = [muted, muted, ambient].map { filter.admits($0, every: false) }
    #expect(changes == [true, false, true])
    let tracing = (0..<20).count { _ in filter.admits(ambient, every: true) }
    #expect(tracing == 20)
  }
}

/// The real microphone and audio session in the simulator. Opt-in, because
/// it records: `TEST_RUNNER_OPENCODE_LIVE_DICTATION=1`, with the microphone
/// granted to the host app (`simctl privacy <udid> grant microphone ai.opencode.mobilecode`).
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OPENCODE_LIVE_DICTATION"] == "1"))
struct LiveDictationAudioSessionTests {
  private let dictation = DictationClient.liveValue

  @Test func recordingAllowsHaptics() async throws {
    let press = dictation.begin()
    let transcripts = try await dictation.start(press)
    #expect(DictationAudioSession.isRecording)
    #expect(AVAudioSession.sharedInstance().category == .playAndRecord)
    #expect(AVAudioSession.sharedInstance().allowHapticsAndSystemSoundsDuringRecording)
    await dictation.stop(press)
    #expect(!DictationAudioSession.isRecording)
    _ = transcripts
  }

  /// A drawer switch mid-dictation cancels the reducer's effect, which ends
  /// the stream and never calls stop().
  @Test func cancellingTheTranscriptStreamStopsTheMicrophone() async throws {
    let transcripts = try await dictation.start(dictation.begin())
    #expect(DictationAudioSession.isRecording)
    let reader = Task {
      for try await _ in transcripts {}
    }
    reader.cancel()
    _ = await reader.result
    for _ in 0..<200 where DictationAudioSession.isRecording {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!DictationAudioSession.isRecording, "the mic outlived its cancelled dictation")
  }

  /// After a cancelled stream, a newer dictation is never stopped by the old one's teardown.
  @Test func aCancelledStreamLeavesANewerDictationRunning() async throws {
    let first = try await dictation.start(dictation.begin())
    let reader = Task { for try await _ in first {} }
    let secondPress = dictation.begin()
    let second = try await dictation.start(secondPress)
    reader.cancel()
    _ = await reader.result
    try await Task.sleep(for: .milliseconds(300))
    #expect(DictationAudioSession.isRecording, "an earlier stream's cancellation stopped the newer dictation")
    await dictation.stop(secondPress)
    #expect(!DictationAudioSession.isRecording)
    _ = second
  }

  /// Stop finalizes for up to a second; a press meanwhile starts a newer
  /// recording, and the old stop must not deactivate its session after.
  @Test func aFinishingStopNeverReleasesANewerRecording() async throws {
    let firstPress = dictation.begin()
    _ = try await dictation.start(firstPress)
    let stopping = Task { await dictation.stop(firstPress) }
    let secondPress = dictation.begin()
    let second = try await dictation.start(secondPress)
    let ended = LockIsolated(false)
    let reader = Task {
      for try await _ in second {}
      ended.setValue(true)
    }
    await stopping.value
    let heard = DictationLatency.marks["first_audio"]
    try await Task.sleep(for: .milliseconds(500))
    #expect(DictationAudioSession.isRecording)
    #expect(!ended.value, "the older stop ended the newer recording")
    #expect(heard != nil || DictationLatency.marks["first_audio"] != nil, "the newer recording hears audio")
    reader.cancel()
    await dictation.stop(secondPress)
  }

  /// A cancel releases the mic and the session at once, without waiting for
  /// the model, and leaves nothing recording.
  @Test func cancellingReleasesTheMicAtOnce() async throws {
    let press = dictation.begin()
    _ = try await dictation.start(press)
    let clock = ContinuousClock()
    let elapsed = await clock.measure { await dictation.cancel(press) }
    #expect(!DictationAudioSession.isRecording)
    #expect(elapsed < .milliseconds(500), "cancel took \(elapsed)")
  }

  /// Press to hot mic, measured from the press with the model prepared as
  /// the session screen does. The steps print for the log.
  @Test func theMicIsHotSoonAfterThePress() async throws {
    await dictation.prepare()
    for attempt in 1...3 {
      DictationLatency.touchDown()
      let press = dictation.begin()
      let transcripts = try await dictation.start(press)
      for _ in 0..<300 where DictationLatency.marks["first_audio"] == nil {
        try await Task.sleep(for: .milliseconds(5))
      }
      let marks = DictationLatency.marks
      print("dictation latency \(attempt): \(marks.sorted { $0.value < $1.value }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
      #expect(marks["mic_live"] != nil)
      await dictation.cancel(press)
      _ = transcripts
    }
  }
}
