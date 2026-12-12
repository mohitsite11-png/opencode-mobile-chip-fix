import AVFoundation
import Foundation
import Synchronization

/// Whether the microphone may reach the call: shut from the engine's start
/// (at the tap, for the connecting cues) until the call first connects.
nonisolated final class CaptureGate: Sendable {
  private let state = Mutex(false)

  var isOpen: Bool { state.withLock { $0 } }

  func open() { state.withLock { $0 = true } }
}

/// The microphone's path to the call, on the audio tap thread. Buffers from
/// before the call connects, or while muted, are dropped before conversion,
/// so none of them is buffered or sent later.
nonisolated final class CaptureForwarder: @unchecked Sendable {
  private let converter: CaptureConverter
  private let gate: CaptureGate
  private let continuation: AsyncStream<Data>.Continuation?
  private let quality: VoiceAudioQuality
  private let levels: VoiceAudioLevels

  init(
    format: AVAudioFormat,
    gate: CaptureGate,
    continuation: AsyncStream<Data>.Continuation?,
    quality: VoiceAudioQuality,
    levels: VoiceAudioLevels = .shared
  ) {
    converter = CaptureConverter(from: format)
    self.gate = gate
    self.continuation = continuation
    self.quality = quality
    self.levels = levels
  }

  func receive(_ buffer: AVAudioPCMBuffer) {
    guard gate.isOpen, !levels.isMuted else { return }
    for chunk in converter.convert(buffer) {
      levels.updateUser(pcm16: chunk)
      let result = continuation?.yield(chunk)
      if case .dropped = result { quality.captured(dropped: true) } else { quality.captured(dropped: false) }
    }
  }
}

/// Runs on the audio tap thread: hardware format → PCM16 24 kHz, accumulated
/// into fixed 100 ms chunks so the socket sees a steady message rate.
nonisolated private final class CaptureConverter: @unchecked Sendable {
  private let converter: BufferConverter
  private var pending = Data()

  init(from source: AVAudioFormat) {
    converter = BufferConverter(from: source, to: PCM.transportFormat)
  }

  func convert(_ buffer: AVAudioPCMBuffer) -> [Data] {
    guard let converted = converter.convert(buffer) else { return [] }
    pending.append(PCM.data(from: converted))

    var chunks: [Data] = []
    let chunkBytes = PCM.chunkFrames * 2
    while pending.count >= chunkBytes {
      chunks.append(pending.prefix(chunkBytes))
      pending.removeFirst(chunkBytes)
    }
    return chunks
  }
}
