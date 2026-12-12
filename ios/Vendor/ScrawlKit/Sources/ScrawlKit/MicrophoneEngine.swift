#if os(iOS)
import AVFAudio
import ScrawlAudioException

/// Redacted recording failures for the host app's logger, never audio or device details.
public struct ScrawlMicrophoneFailure: Sendable {
  public let operation: String
  public let code: Int
}

/// The recorder's AVFAudio boundary. All operations run on MicrophoneCapture's serial queue.
/// The closures let tests inject a route disappearing between format lookup and tap installation.
final class MicrophoneEngine {
  struct Operations {
    var format: () -> AVAudioFormat
    var install: (@escaping AVAudioNodeTapBlock) -> Void
    var remove: () -> Void
    var prepare: () -> Void
    var start: () throws -> Void
    var stop: () -> Void
  }

  let notificationObject: AnyObject
  private let operations: Operations
  private var hasTap = false

  convenience init() {
    let engine = AVAudioEngine()
    // Remember the node we actually tapped. A reset may replace engine.inputNode.
    var tappedNode: AVAudioNode?
    self.init(notificationObject: engine, operations: Operations(
      format: { engine.inputNode.outputFormat(forBus: 0) },
      install: { handler in
        let input = engine.inputNode
        tappedNode = input
        // Let AVFAudio select the current hardware format, rather than passing the
        // snapshot read before another engine changed the process-wide audio route.
        input.installTap(onBus: 0, bufferSize: 4096, format: nil, block: handler)
      },
      remove: {
        defer { tappedNode = nil }
        tappedNode?.removeTap(onBus: 0)
      },
      prepare: { engine.prepare() },
      start: { try engine.start() },
      stop: { engine.stop() }
    ))
  }

  init(notificationObject: AnyObject = NSObject(), operations: Operations) {
    self.notificationObject = notificationObject
    self.operations = operations
  }

  func start(deliver: @escaping AVAudioNodeTapBlock) throws {
    try stop()
    do {
      try Self.perform {
        let format = operations.format()
        guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0 else {
          throw NSError(domain: "ScrawlMicrophone", code: 2)
        }
        // Installation may partly succeed before AVFAudio raises an exception.
        hasTap = true
        operations.install(deliver)
        operations.prepare()
        try operations.start()
      }
    } catch {
      // Never leave a partially installed tap for the next route-change retry.
      try? stop()
      throw error
    }
  }

  func stop() throws {
    var failure: (any Error)?
    if hasTap {
      hasTap = false
      do { try Self.perform(operations.remove) } catch { failure = error }
    }
    // Even a rejected tap removal must not prevent stopping this recorder's engine.
    do { try Self.perform(operations.stop) } catch { failure = failure ?? error }
    if let failure { throw failure }
  }

  private static func perform(_ operation: () throws -> Void) throws {
    var result: Result<Void, any Error> = .success(())
    guard ScrawlAudioTry({ result = Result { try operation() } }) else {
      throw NSError(domain: "ScrawlMicrophone", code: 1)
    }
    try result.get()
  }
}
#endif
