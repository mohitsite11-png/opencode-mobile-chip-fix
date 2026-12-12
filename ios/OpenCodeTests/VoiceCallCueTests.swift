import Foundation
import Synchronization
import Testing
@testable import OpenCode

/// The call's sounds are Wisp's (wisp b55d486), bundled per pack.
struct VoiceCallCueTests {
  private func peak(_ samples: [Float]) -> Float { samples.map(abs).max() ?? 0 }

  @Test(arguments: VoiceCallSoundPack.allCases.filter { $0 != .silent })
  func everyPackBundlesEveryCueSoftAndClean(_ pack: VoiceCallSoundPack) {
    for cue in VoiceCallCue.allCases {
      let samples = VoiceCallSoundBank.rawSamples(cue, pack: pack)
      #expect(samples.count > 900, "\(pack) \(cue) loads")
      // Wisp's levels: nothing louder than its connect.
      #expect(peak(samples) > 0.02 && peak(samples) < 0.25, "\(pack) \(cue) peak \(peak(samples))")
      // Each starts and ends at rest, so none clicks.
      #expect(abs(samples.first ?? 1) < 0.002 && abs(samples.last ?? 1) < 0.002, "\(pack) \(cue) ends")
    }
  }

  /// Wisp's own render of Breath Ping, its default: lengths exact, peaks
  /// within IMA4's error.
  @Test func breathPingMatchesWispsRender() {
    let wisp: [VoiceCallCue: (frames: Int, peak: Float)] = [
      .callStart: (13_440, 0.16), .connectingLoop: (36_000, 0.045), .connect: (23_040, 0.2), .hangUp: (9_120, 0.16),
      .toolLook: (2_280, 0.05), .toolOpen: (1_800, 0.06), .toolSteer: (2_760, 0.055), .toolStep: (1_008, 0.035),
    ]
    #expect(VoiceCallSoundPack.default == .breathPing)
    for (cue, expected) in wisp {
      let samples = VoiceCallSoundBank.rawSamples(cue, pack: .breathPing)
      #expect(samples.count == expected.frames, "\(cue) length")
      #expect(abs(peak(samples) - expected.peak) < 0.006, "\(cue) peak \(peak(samples))")
    }
  }

  /// The loop is one period: wrapping round is no bigger a step than any inside it.
  @Test(arguments: VoiceCallSoundPack.allCases.filter { $0 != .silent })
  func connectingLoopIsSeamless(_ pack: VoiceCallSoundPack) throws {
    let loop = VoiceCallSoundBank.rawSamples(.connectingLoop, pack: pack)
    #expect(loop.count == 36_000)
    let last = try #require(loop.last), first = try #require(loop.first)
    let largestStep = zip(loop, loop.dropFirst()).map { abs($1 - $0) }.max() ?? 0
    #expect(abs(first - last) <= largestStep)
  }

  @Test func silentPlaysNothing() {
    for cue in VoiceCallCue.allCases { #expect(VoiceCallSoundBank.rawSamples(cue, pack: .silent).isEmpty) }
  }

  @Test func scannerCuesMapToConnectAndHangUp() {
    #expect(VoiceCallSoundBank.samples(for: .connected) == VoiceCallSoundBank.samples(.connect))
    #expect(VoiceCallSoundBank.samples(for: .ended) == VoiceCallSoundBank.samples(.hangUp))
    #expect(VoiceCallSoundBank.samples(for: .sweepRight).isEmpty)
    #expect(VoiceCallSoundBank.samples(for: .sweepLeft).isEmpty)
  }

  /// The hang-up tail plays the whole cue before it's stopped, in every pack.
  @Test func endTailOutlastsTheHangUpCue() {
    for pack in VoiceCallSoundPack.allCases where pack != .silent {
      let samples = VoiceCallSoundBank.rawSamples(.hangUp, pack: pack)
      let length = Double(samples.count) / PCM.sampleRate
      #expect(VoiceCallSoundBank.endTailWait(for: samples) > length + 0.05, "\(pack) tail for a \(length) s hang-up")
    }
  }

  @Test func toolsPickTheirCueAsWispDoes() {
    // The screenshot plays the shutter as it captures instead.
    #expect(VoiceCallCue.tool(named: "capture_app_screenshot") == nil)
    #expect(VoiceCallCue.tool(named: "read_session") == .toolLook)
    #expect(VoiceCallCue.tool(named: "open_session") == .toolOpen)
    #expect(VoiceCallCue.tool(named: "create_session") == .toolOpen)
    #expect(VoiceCallCue.tool(named: "send_message") == .toolSteer)
    #expect(VoiceCallCue.tool(named: "ios_voice_watch_session") == .toolSteer)
    #expect(VoiceCallCue.tool(named: "shell") == .toolStep)
    #expect(VoiceCallCue.tool(named: "functions.read") == .toolStep)
    #expect(VoiceCallCue.tool(named: "edit") == .toolStep)
    // A script by what its code calls, Wisp's names included.
    #expect(VoiceCallCue.tool(named: "execute", code: "await tools.wisp.look({})") == .toolLook)
    #expect(VoiceCallCue.tool(named: "execute", code: "await tools.wisp.computer({op: 'click'})") == .toolOpen)
    #expect(VoiceCallCue.tool(named: "execute", code: "await tools.seer.current()") == .toolSteer)
    #expect(VoiceCallCue.tool(named: "execute", code: "await tools.shell({command: 'ls'})") == .toolStep)
    #expect(VoiceCallCue.tool(named: "execute", code: "return 1 + 1") == nil)
    #expect(VoiceCallCue.tool(named: "ios_voice_say") == nil)
    #expect(VoiceCallCue.tool(named: "ios_voice_end_call") == nil)
  }

  @Test func toolCuesAreSpacedAsWispSpacesThem() {
    var throttle = VoiceToolCueThrottle()
    let admitted = [
      (VoiceCallCue.toolLook, 0.0), (.toolOpen, 0.4), (.toolOpen, 0.5), (.toolStep, 1.5), (.toolSteer, 1.5), (.toolStep, 2.8),
    ].map { throttle.admit($0.0, at: $0.1) }
    // None within 450 ms of the last; a step none within 1.2 s.
    #expect(admitted == [true, false, true, false, true, true])
  }

  @Test func toolCuesPlayOnlyWhileLive() {
    let sounds = VoiceCallSounds()
    let played = Mutex<[Int]>([])
    let loop = Mutex<[Bool]>([])
    let id = UUID()
    sounds.startCallClock(
      id: id,
      loop: { raw in loop.withLock { $0.append(raw != nil) } },
      playTool: { raw in played.withLock { $0.append(raw.count) } }
    ) { _ in }
    #expect(loop.withLock { $0 } == [true], "The connecting loop starts with the call")
    sounds.toolCalled(name: "shell", code: nil)
    #expect(played.withLock { $0 }.isEmpty, "Not while connecting")

    sounds.noteConnected(id: id)
    #expect(loop.withLock { $0 } == [true, false], "The loop lets go on connect")
    sounds.toolCalled(name: "read_session", code: nil)
    sounds.toolCalled(name: "open_session", code: nil)
    sounds.toolCalled(name: "ios_voice_say", code: nil)
    #expect(played.withLock { $0 } == [VoiceCallSoundBank.samples(.toolLook).count])

    _ = sounds.endCallClock(id: id, playEndCue: false)
    sounds.toolCalled(name: "send_message", code: nil)
    #expect(played.withLock { $0 }.count == 1, "Not after the call")
  }

  @Test func shutterIsSoftShortAndClean() {
    let samples = VoiceShutterSound.raw
    #expect(Double(samples.count) / PCM.sampleRate < 0.2)
    #expect(abs(peak(samples) - VoiceShutterSound.peak) < 0.001, "A tool cue's level")
    #expect(abs(samples.first ?? 1) < 0.002 && abs(samples.last ?? 1) < 0.002, "Starts and ends at rest")
    #expect(VoiceShutterSound.samples(pack: .silent).isEmpty)
  }

  /// A call owns the shutter from its tap: it never reaches the system's
  /// player, and it plays on the call's engine only once live.
  @Test func shutterPlaysOnTheCallOnlyWhileLive() {
    let sounds = VoiceCallSounds()
    #expect(!sounds.shutter(), "No call: the app’s UI sound plays it")

    let played = Mutex<[Int]>([])
    let id = UUID()
    sounds.startCallClock(id: id, playTool: { raw in played.withLock { $0.append(raw.count) } }) { _ in }
    #expect(sounds.shutter(), "Connecting: the call owns the audio")
    #expect(played.withLock { $0 }.isEmpty, "Quiet until live")

    sounds.noteConnected(id: id)
    #expect(sounds.shutter())
    #expect(played.withLock { $0 } == [VoiceShutterSound.samples().count])

    _ = sounds.endCallClock(id: id, playEndCue: false)
    #expect(!sounds.shutter(), "After the call: the app’s UI sound plays it")
    #expect(played.withLock { $0 }.count == 1)
  }
}
