import AVFoundation
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

nonisolated func handoffBody(_ text: String) -> [String: RealtimeJSON]? {
  guard let json = text.split(separator: "\n", maxSplits: 1).last else { return nil }
  return try? JSONDecoder().decode([String: RealtimeJSON].self, from: Data(json.utf8))
}

/// Holds an async dependency open per key until the test resolves it.
nonisolated struct Cue<Value: Sendable>: Sendable {
  private typealias Channel = AsyncStream<Result<Value, OpenCodeClientError>>
  private let channels: [String: (stream: Channel, continuation: Channel.Continuation)]

  init(_ keys: [String]) {
    channels = Dictionary(uniqueKeysWithValues: keys.map { ($0, Channel.makeStream()) })
  }

  func wait(_ key: String) async throws(OpenCodeClientError) -> Value {
    if let stream = channels[key]?.stream {
      for await result in stream { return try result.get() }
    }
    throw OpenCodeClientError(message: "No answer for \(key)")
  }

  func resolve(_ key: String, _ value: Value) { channels[key]?.continuation.yield(.success(value)) }
  func fail(_ key: String, _ message: String) { channels[key]?.continuation.yield(.failure(OpenCodeClientError(message: message))) }
}

nonisolated final class FakeVoiceAudioSession: VoiceAudioSessionControlling, @unchecked Sendable {
  nonisolated enum Event: Equatable, Sendable {
    case setCategory(AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions)
    case setActive(Bool)
    case deactivated
    case overrideOutputAudioPort(AVAudioSession.PortOverride)
    case playbackStarted
    case playbackEnqueued(bytes: Int)
    case volumeChanged(Float)
    case stopped
  }

  nonisolated private struct State: Sendable {
    var category: AVAudioSession.Category = .soloAmbient
    var mode: AVAudioSession.Mode = .default
    var categoryOptions: AVAudioSession.CategoryOptions = []
    var outputPorts: [AVAudioSession.Port]
    var overridePort: AVAudioSession.PortOverride = .none
    var events: [Event] = []
    var volumes: [Float] = []
  }

  private let state: LockIsolated<State>
  /// Runs as the session activates, on the start's task.
  let onActivate = LockIsolated<(@Sendable () throws -> Void)?>(nil)
  /// Runs as the call category is set, before activating.
  let onCategory = LockIsolated<(@Sendable () -> Void)?>(nil)
  /// Runs as the engine reads the route, while it builds the graph.
  let onRoute = LockIsolated<(@Sendable () -> Void)?>(nil)

  init(outputPorts: [AVAudioSession.Port]) {
    self.state = LockIsolated(State(outputPorts: outputPorts))
  }

  var category: AVAudioSession.Category { state.value.category }
  var mode: AVAudioSession.Mode { state.value.mode }
  var categoryOptions: AVAudioSession.CategoryOptions { state.value.categoryOptions }
  var outputPorts: [AVAudioSession.Port] { state.value.outputPorts }
  var isInputAvailable: Bool { true }
  var outputLatency: TimeInterval { 0.008 }
  var ioBufferDuration: TimeInterval { 0.023 }
  var events: [Event] { state.value.events }
  var volumes: [Float] { state.value.volumes }

  var routeDescription: String {
    onRoute.value?()
    let ports = state.value.outputPorts.map(\.rawValue).joined(separator: ", ")
    return "route in: MicrophoneBuiltIn · out: \(ports)"
  }

  func setOutputPorts(_ ports: [AVAudioSession.Port]) {
    state.withValue { $0.outputPorts = ports }
  }

  func clearEvents() {
    state.withValue {
      $0.events.removeAll()
      $0.volumes.removeAll()
    }
  }

  func requestRecordPermission() async -> Bool { true }
  func setPreferredInputNil() throws {}

  func setCategory(
    _ category: AVAudioSession.Category,
    mode: AVAudioSession.Mode,
    options: AVAudioSession.CategoryOptions
  ) throws {
    state.withValue {
      $0.category = category
      $0.mode = mode
      $0.categoryOptions = options
      $0.events.append(.setCategory(category, mode: mode, options: options))
    }
    onCategory.value?()
  }

  func setPrefersNoInterruptionsFromSystemAlerts(_ value: Bool) throws {}
  func setAllowHapticsAndSystemSoundsDuringRecording(_ value: Bool) throws {}

  func setActive(_ active: Bool) throws {
    state.withValue { $0.events.append(.setActive(active)) }
    if active { try onActivate.value?() }
  }

  func deactivate() throws {
    state.withValue { $0.events.append(.deactivated) }
  }

  func overrideOutputAudioPort(_ portOverride: AVAudioSession.PortOverride) throws {
    state.withValue {
      $0.overridePort = portOverride
      if !VoiceAudioRoute.hasExternalOutput($0.outputPorts) {
        $0.outputPorts = [portOverride == .speaker ? .builtInSpeaker : .builtInReceiver]
      }
      $0.events.append(.overrideOutputAudioPort(portOverride))
    }
  }

  func notePlaybackStarted() {
    state.withValue { $0.events.append(.playbackStarted) }
  }

  func notePlaybackEnqueued(bytes: Int) {
    state.withValue { $0.events.append(.playbackEnqueued(bytes: bytes)) }
  }

  func notePlaybackVolume(_ volume: Float) {
    state.withValue {
      $0.volumes.append(volume)
      $0.events.append(.volumeChanged(volume))
    }
  }

  func noteStopped() {
    state.withValue { $0.events.append(.stopped) }
  }
}

nonisolated final class SuspendingTestCoordinator: VoiceCallTestingCoordinator, @unchecked Sendable {
  private let onCheckIsFinished: @Sendable () async -> Bool
  private let onEnd: @Sendable () async -> Void
  private let isFinishedCalls = LockIsolated(0)
  private let endCalls = LockIsolated(0)

  init(
    onCheckIsFinished: @escaping @Sendable () async -> Bool,
    onEnd: @escaping @Sendable () async -> Void = {}
  ) {
    self.onCheckIsFinished = onCheckIsFinished
    self.onEnd = onEnd
  }

  func checkIsFinished() async -> Bool {
    isFinishedCalls.withValue { $0 += 1 }
    return await onCheckIsFinished()
  }

  func setAtEar(_ atEar: Bool) async {}

  func end() async {
    endCalls.withValue { $0 += 1 }
    await onEnd()
  }

  func waitForIsFinishedCall(count: Int) async {
    while isFinishedCalls.value < count {
      await Task.yield()
    }
  }

  func waitForEndCall() async {
    while endCalls.value < 1 {
      await Task.yield()
    }
  }
}
