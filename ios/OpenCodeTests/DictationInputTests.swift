import AVFoundation
import Speech
import Testing
@testable import OpenCode

/// The microphone starts before the speech model is ready; `DictationInput`
/// holds what it hears until the analyzer connects.
struct DictationInputTests {
  private let micFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
  private let analyzerFormat = AVAudioFormat(
    commonFormat: .pcmFormatInt16,
    sampleRate: 16_000,
    channels: 1,
    interleaved: true
  )!

  /// A microphone buffer whose samples all convert to `value`, to tell buffers apart.
  private func buffer(_ value: Int16) -> AVAudioPCMBuffer {
    let buffer = AVAudioPCMBuffer(pcmFormat: micFormat, frameCapacity: 480)!
    buffer.frameLength = 480
    let sample = Float(value) / Float(Int16.max)
    for index in 0..<480 { buffer.floatChannelData![0][index] = sample }
    return buffer
  }

  private func connect(_ input: DictationInput) -> AsyncStream<AnalyzerInput> {
    let (stream, builder) = AsyncStream<AnalyzerInput>.makeStream()
    input.connect(converter: BufferConverter(from: micFormat, to: analyzerFormat), builder: builder)
    return stream
  }

  private func values(_ stream: AsyncStream<AnalyzerInput>) async -> [Int16] {
    var values: [Int16] = []
    for await item in stream {
      let buffer = item.buffer
      guard buffer.frameLength > 0 else { continue }
      let sample = withExtendedLifetime(buffer) {
        buffer.int16ChannelData?[0][Int(buffer.frameLength) - 1]
      }
      if let sample { values.append(sample) }
    }
    return values
  }

  /// The first words, spoken while the model loaded, reach it first and in order.
  @Test func audioHeardWhileTheModelPreparesReachesItFirst() async {
    let input = DictationInput()
    input.append(buffer(1))
    input.append(buffer(2))
    input.append(buffer(3))
    let stream = connect(input)
    input.append(buffer(4))
    input.end()
    #expect(await values(stream) == [1, 2, 3, 4])
  }

  /// Letting go before the model is ready: it still gets everything heard.
  @Test func stoppingBeforeTheModelIsReadyKeepsTheAudio() async {
    let input = DictationInput()
    input.append(buffer(1))
    input.end()
    input.append(buffer(2))
    #expect(await values(connect(input)) == [1])
  }

  /// A cancel throws away what was heard and anything after.
  @Test func cancellingDiscardsTheAudio() async {
    let input = DictationInput()
    input.append(buffer(1))
    input.discard()
    input.append(buffer(2))
    #expect(input.isDiscarded)
    #expect(await values(connect(input)).isEmpty)
  }

  /// iOS 27's `AnalyzerInput(buffer:)` traps on Float32 or multi-channel PCM;
  /// `BufferConverter` always converts to mono 16-bit integer PCM even when handed
  /// a Float32 target or stereo microphone input, passes matching mono Int16
  /// through, and drops route-mismatched buffers.
  @Test func convertsFloat32AndStereoInputToMonoInt16ForAnalyzerInput() async {
    let stereoMic = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    let stereoBuffer = AVAudioPCMBuffer(pcmFormat: stereoMic, frameCapacity: 480)!
    stereoBuffer.frameLength = 480
    let sample = Float(7) / Float(Int16.max)
    for channel in 0..<2 {
      for index in 0..<480 { stereoBuffer.floatChannelData![channel][index] = sample }
    }
    let input = DictationInput()
    input.append(stereoBuffer)
    let (stream, builder) = AsyncStream<AnalyzerInput>.makeStream()
    input.connect(converter: BufferConverter(from: stereoMic, to: stereoMic), builder: builder)
    // A route-changed buffer with a mismatched format is dropped rather than fed through.
    input.append(buffer(9))
    input.end()
    var outputs: [(commonFormat: AVAudioCommonFormat, channels: AVAudioChannelCount, sampleRate: Double, sample: Int16)] = []
    for await item in stream {
      let pcm = item.buffer
      let last = withExtendedLifetime(pcm) {
        pcm.int16ChannelData?[0][Int(pcm.frameLength) - 1]
      }
      if let last {
        outputs.append((pcm.format.commonFormat, pcm.format.channelCount, pcm.format.sampleRate, last))
      }
    }
    #expect(outputs.count == 1)
    #expect(outputs.first?.commonFormat == .pcmFormatInt16)
    #expect(outputs.first?.channels == 1)
    #expect(outputs.first?.sampleRate == 48_000)
    #expect(outputs.first?.sample == 7)

    // Matching mono Int16 passes straight through without conversion.
    let int16Buffer = AVAudioPCMBuffer(pcmFormat: analyzerFormat, frameCapacity: 160)!
    int16Buffer.frameLength = 160
    for index in 0..<160 { int16Buffer.int16ChannelData![0][index] = 11 }
    let passthrough = DictationInput()
    passthrough.append(int16Buffer)
    let (passthroughStream, passthroughBuilder) = AsyncStream<AnalyzerInput>.makeStream()
    passthrough.connect(
      converter: BufferConverter(from: analyzerFormat, to: analyzerFormat),
      builder: passthroughBuilder
    )
    passthrough.end()
    #expect(await values(passthroughStream) == [11])
  }
}
