import Dependencies
import Foundation
import UIKit

/// Where the phone's tuning link goes: `scripts/tune-server.ts` on a Mac,
/// over the tailnet or loopback (the simulator). Shown on the tune page as a
/// QR code and printed by `bun scripts/tune.ts link`:
/// `opencode://tune?u=ws://my-mac.tail1234.ts.net:4791/phone&c=K7Q2MX`.
nonisolated struct TuningLink: Equatable, Sendable {
  var socketURL: URL
  /// The Mac's other addresses (its Wi-Fi or USB network), tried in turn
  /// when the first can't be reached: `&a=ws://192.168.1.20:4791/phone`.
  var alternates: [URL] = []
  /// The tune server's pairing code; it closes any socket without it.
  var code: String

  /// Every address, in the order to try them.
  var candidates: [URL] { [socketURL] + alternates }

  init?(_ text: String) {
    guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
          components.scheme == "opencode", components.host == "tune",
          let address = components.queryItems?.first(where: { $0.name == "u" })?.value,
          let code = components.queryItems?.first(where: { $0.name == "c" })?.value,
          let socketURL = Self.privateWebSocketURL(address),
          (4...16).contains(code.count), code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
    else { return nil }
    self.socketURL = socketURL
    self.code = code
    alternates = (components.queryItems ?? []).filter { $0.name == "a" }.compactMap { Self.privateWebSocketURL($0.value) }
  }

  private static func privateWebSocketURL(_ string: String?) -> URL? {
    guard let url = string.flatMap(URL.init(string:)), ["ws", "wss"].contains(url.scheme),
          let host = url.host, isPrivate(host) else { return nil }
    return url
  }

  var url: URL {
    var components = URLComponents()
    components.scheme = "opencode"
    components.host = "tune"
    components.queryItems = [.init(name: "u", value: socketURL.absoluteString)]
      + alternates.map { .init(name: "a", value: $0.absoluteString) }
      + [.init(name: "c", value: code)]
    return components.url!
  }

  /// Only a Mac on the tailnet, the local network, or this device: a link
  /// can't point the phone at a server on the internet.
  static func isPrivate(_ host: String) -> Bool {
    let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    // A single label is a LAN name, never an IPv6 literal or a number (134744072 is 8.8.8.8).
    let isSingleLabel = !host.contains(".") && !host.contains(":") && !host.allSatisfy(\.isNumber)
    if host == "localhost" || host == "::1" || host.hasSuffix(".ts.net") || host.hasSuffix(".local") || isSingleLabel {
      return !host.isEmpty
    }
    let parts = host.split(separator: ".").compactMap { Int($0) }
    guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
    switch (parts[0], parts[1]) {
    case (127, _), (10, _), (192, 168): return true
    case (172, 16...31): return true
    case (100, 64...127): return true  // Tailscale's CGNAT range
    case (169, 254): return true
    default: return false
    }
  }

  /// The host the phone talks to, for the panel.
  var hostLabel: String { socketURL.host ?? socketURL.absoluteString }
}

/// Current state of an in-app Tuning Playground, reported to the Mac page so
/// its controls mirror the phone's in real time.
nonisolated struct PlaygroundStatus: Codable, Equatable, Sendable {
  struct DrawerState: Codable, Equatable, Sendable {
    var preset: String = "richMix"
    var shortcuts: String = "both"
    var sections: String = "both"
    var longTitles = false
    var includesMuted = true
    var showsDeletionError = false
  }

  var active: TuningPlayground?
  var controlsOnMac = false
  var timeScale: Double = 1.0
  var eventSpeed: Double = 1.0
  var isReplaying = false
  var lastReplay: String?
  var transcriptPreset: String = "allRows"
  var drawer = DrawerState()
  var composerCategory: String = "Composer"
  var composerState: String = "empty"
  var appearance: String = "system"
  var textSize: String = "standard"
  var reduceMotion = false
  var usesNewModelPicker = false
  var frameCount: Int = 0
  var jumpCount: Int = 0
}

/// A command sent from the Mac tune page or `scripts/tune.ts` to drive the
/// phone's playground, slow-motion clock, or scenario runner.
nonisolated struct PlaygroundCommand: Codable, Equatable, Sendable {
  var id: String?
  var action: String
  var value: String?
  var key: String?
  var number: Double?
  var flag: Bool?
  var scenario: PlaygroundScenario?

  private enum CodingKeys: String, CodingKey {
    case id, action, value, key, number, flag, scenario
  }

  init(
    id: String? = nil,
    action: String,
    value: String? = nil,
    key: String? = nil,
    number: Double? = nil,
    flag: Bool? = nil,
    scenario: PlaygroundScenario? = nil
  ) {
    self.id = id
    self.action = action
    self.value = value
    self.key = key
    self.number = number
    self.flag = flag
    self.scenario = scenario
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(String.self, forKey: .id)
    action = try container.decode(String.self, forKey: .action)
    value = try container.decodeIfPresent(String.self, forKey: .value)
    key = try container.decodeIfPresent(String.self, forKey: .key)
    number = try container.decodeIfPresent(Double.self, forKey: .number)
    scenario = try container.decodeIfPresent(PlaygroundScenario.self, forKey: .scenario)
    if let b = try? container.decodeIfPresent(Bool.self, forKey: .flag) {
      flag = b
    } else if let n = try? container.decodeIfPresent(Int.self, forKey: .flag) {
      flag = n != 0
    } else if let s = try? container.decodeIfPresent(String.self, forKey: .flag) {
      flag = s == "true" || s == "1" || s == "yes"
    } else {
      flag = nil
    }
  }
}

/// A full scenario capture bundle sent from the phone to the Mac tune server.
nonisolated struct MotionCaptureWire: Codable, Equatable, Sendable {
  var id: String
  var scenarioID: String
  var title: String
  var playground: String
  var seed: UInt64
  var appBuild: String
  var device: String
  var timeScale: Double
  var values: [String: TuneValue]
  var frames: [MotionFrame]
  var jumps: [MotionWatchEvent]
}

/// What the phone tells the tune server.
nonisolated enum TuningPhoneMessage: Encodable, Equatable, Sendable {
  struct Hello: Equatable, Sendable {
    var code: String
    var device: String
    var app: String
    var schema: [TunableDescriptor]
    var values: [String: TuneValue]
    var context: TuningContext = .session
    var hidden: [String] = []
    var canUndo: [String] = []
    var presets: [TuningPresets] = []
    var playgroundStatus: PlaygroundStatus = .init()
    var jumps: [MotionWatchEvent] = []
  }

  case hello(Hello)
  case registered(TunableDescriptor)
  /// A value changed on the phone (from any source, so the page and the CLI
  /// see what was actually stored); nil is back to the default.
  case value(key: String, value: TuneValue?)
  case values([String: TuneValue?])
  /// What's on screen: the page shows its groups.
  case context(TuningContext)
  /// The groups settled out of the panel.
  case hidden([String])
  /// The groups whose last dice roll can be undone.
  case canUndo([String])
  case presets(TuningPresets)
  case playgroundStatus(PlaygroundStatus)
  case jumps([MotionWatchEvent])
  case capture(MotionCaptureWire)
  #if DEBUG
  case xrayCapture(MotionXRayCaptureWire)
  #endif

  init(_ event: TuningEvent) {
    switch event {
    case let .changed(key, value): self = .value(key: key, value: value)
    case let .values(values): self = .values(values)
    case let .registered(descriptor): self = .registered(descriptor)
    case let .context(context): self = .context(context)
    case let .hiddenGroups(groups): self = .hidden(groups)
    case let .rollUndoGroups(groups): self = .canUndo(groups)
    case let .presets(presets): self = .presets(presets)
    case let .playgroundStatus(status): self = .playgroundStatus(status)
    case let .jumps(jumps): self = .jumps(jumps)
    case let .capture(capture): self = .capture(capture)
    #if DEBUG
    case let .xrayCapture(capture): self = .xrayCapture(capture)
    #endif
    }
  }

  private enum CodingKeys: String, CodingKey {
    case type, code, device, app, schema, values, descriptor, key, value, context, hidden, canUndo, presets, groups, set
    case playgroundStatus, jumps, capture, capabilities
    #if DEBUG
    case xrayCapture
    #endif
  }

  private static func compactJumps(_ jumps: [MotionWatchEvent]) -> [MotionWatchEvent] {
    jumps.suffix(15).map { event in
      guard event.frames.count > 40 else { return event }
      var copy = event
      let center = event.frames.firstIndex { $0.index >= event.frame } ?? (event.frames.count / 2)
      let lo = max(0, center - 20)
      let hi = min(event.frames.count, lo + 40)
      copy.frames = Array(event.frames[lo..<hi])
      return copy
    }
  }

  /// A preset set as the page shows it: numbered chips that set values.
  private struct PresetsWire: Encodable {
    struct Preset: Encodable {
      var name: String
      var values: [String: TuneValue]
    }

    var key: String
    var label: String
    var group: String
    var keys: [String]
    var presets: [Preset]

    init(_ presets: TuningPresets) {
      key = presets.key
      label = presets.label
      group = presets.group
      keys = presets.keys
      self.presets = presets.presets.map { preset in
        Preset(name: preset.name, values: Dictionary(preset.values.map { ($0.key, $0.value) }, uniquingKeysWith: { _, last in last }))
      }
    }
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case let .hello(hello):
      try container.encode("hello", forKey: .type)
      try container.encode(hello.code, forKey: .code)
      try container.encode(["setValues"], forKey: .capabilities)
      try container.encode(hello.device, forKey: .device)
      try container.encode(hello.app, forKey: .app)
      try container.encode(hello.schema, forKey: .schema)
      try container.encode(hello.values, forKey: .values)
      try container.encode(hello.context.withGlobalGroups, forKey: .context)
      try container.encode(hello.hidden, forKey: .hidden)
      try container.encode(hello.canUndo, forKey: .canUndo)
      try container.encode(hello.presets.map(PresetsWire.init), forKey: .presets)
      try container.encode(hello.playgroundStatus, forKey: .playgroundStatus)
      try container.encode(Self.compactJumps(hello.jumps), forKey: .jumps)
    case let .registered(descriptor):
      try container.encode("registered", forKey: .type)
      try container.encode(descriptor, forKey: .descriptor)
    case let .value(key, value):
      try container.encode("value", forKey: .type)
      try container.encode(key, forKey: .key)
      if let value { try container.encode(value, forKey: .value) } else { try container.encodeNil(forKey: .value) }
    case let .values(values):
      try container.encode("values", forKey: .type)
      try container.encode(values, forKey: .values)
    case let .context(context):
      try container.encode("context", forKey: .type)
      try container.encode(context.withGlobalGroups, forKey: .context)
    case let .hidden(groups):
      try container.encode("hidden", forKey: .type)
      try container.encode(groups, forKey: .groups)
    case let .canUndo(groups):
      try container.encode("canUndo", forKey: .type)
      try container.encode(groups, forKey: .groups)
    case let .presets(presets):
      try container.encode("presets", forKey: .type)
      try container.encode(PresetsWire(presets), forKey: .set)
    case let .playgroundStatus(status):
      try container.encode("playgroundStatus", forKey: .type)
      try container.encode(status, forKey: .playgroundStatus)
    case let .jumps(jumps):
      try container.encode("jumps", forKey: .type)
      try container.encode(Self.compactJumps(jumps), forKey: .jumps)
    case let .capture(capture):
      try container.encode("capture", forKey: .type)
      try container.encode(capture, forKey: .capture)
    #if DEBUG
    case let .xrayCapture(capture):
      try container.encode("xrayCapture", forKey: .type)
      try container.encode(capture, forKey: .xrayCapture)
    #endif
    }
  }
}

/// What the tune server tells the phone.
nonisolated enum TuningServerMessage: Decodable, Equatable, Sendable {
  /// The code was right; `name` is the Mac's.
  case welcome(name: String?, capabilities: [String] = [])
  /// Set a value; nil resets it.
  case set(key: String, value: TuneValue?)
  case setValues([String: TuneValue?])
  /// Reset everything, or one group.
  case resetAll(group: String?)
  /// Roll random values for every tunable in `group`.
  case randomize(group: String)
  /// Undo the last dice roll in `group`.
  case undoRoll(group: String)
  case panel(shown: Bool)
  /// Apply a preset of the set registered as `key`.
  case preset(key: String, index: Int)
  /// Settle a group out of the panel, or bring it back.
  case hide(group: String, hidden: Bool)
  /// Open, switch, or close an in-app tuning playground.
  case playground(TuningPlayground?)
  /// Drive the active playground or slow-motion clock.
  case playgroundCommand(PlaygroundCommand)
  /// Set the shared animation time scale (`1.0`, `0.5`, `0.25`, `0.1`).
  case slowmo(Double)
  /// A message this build doesn't know.
  case unknown(String)

  private enum CodingKeys: String, CodingKey {
    case type, name, key, value, values, group, shown, index, hidden, playground, command, scale, capabilities
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let type = try container.decode(String.self, forKey: .type)
    switch type {
    case "welcome":
      self = .welcome(name: try container.decodeIfPresent(String.self, forKey: .name),
                      capabilities: try container.decodeIfPresent([String].self, forKey: .capabilities) ?? [])
    case "set":
      self = .set(key: try container.decode(String.self, forKey: .key),
                  value: try container.decodeIfPresent(TuneValue.self, forKey: .value))
    case "setValues":
      self = .setValues(try container.decode([String: TuneValue?].self, forKey: .values))
    case "resetAll":
      self = .resetAll(group: try container.decodeIfPresent(String.self, forKey: .group))
    case "randomize":
      self = .randomize(group: try container.decode(String.self, forKey: .group))
    case "undoRoll":
      self = .undoRoll(group: try container.decode(String.self, forKey: .group))
    case "panel":
      self = .panel(shown: try container.decode(Bool.self, forKey: .shown))
    case "preset":
      self = .preset(key: try container.decode(String.self, forKey: .key), index: try container.decode(Int.self, forKey: .index))
    case "hide":
      self = .hide(group: try container.decode(String.self, forKey: .group), hidden: try container.decode(Bool.self, forKey: .hidden))
    case "playground":
      let raw = try container.decodeIfPresent(String.self, forKey: .playground)
      self = .playground(raw.flatMap { TuningPlayground(rawValue: $0) ?? TuningPlayground(argument: $0) })
    case "playgroundCommand":
      let cmd = try container.decode(PlaygroundCommand.self, forKey: .command)
      self = .playgroundCommand(cmd)
    case "slowmo":
      let scale = try container.decode(Double.self, forKey: .scale)
      self = .slowmo(scale)
    default:
      self = .unknown(type)
    }
  }
}

nonisolated enum TuningRemoteError: Error, Equatable {
  /// The server closed the socket for a wrong pairing code (4401).
  case refused
}

/// One open socket to a tune server.
nonisolated struct TuningSocket: Sendable {
  var messages: AsyncThrowingStream<TuningServerMessage, any Error>
  var send: @Sendable (TuningPhoneMessage) async throws -> Void
  var close: @Sendable () -> Void
}

/// Opens tune-server sockets and copies to the pasteboard; replaced in tests.
nonisolated struct TuningRemoteClient: Sendable {
  var open: @Sendable (URL) async throws -> TuningSocket
  var device: @Sendable () async -> (name: String, app: String)
  var copy: @Sendable (String) async -> Void
}

nonisolated extension TuningRemoteClient: DependencyKey {
#if APP_STORE
  // The App Store build never pairs with a Mac: no tuning socket.
  static let liveValue = testValue
#else
  static let liveValue = TuningRemoteClient(
    open: { url in
      // An address that can't be reached fails fast, so the next is tried.
      let configuration = URLSessionConfiguration.ephemeral
      configuration.timeoutIntervalForRequest = 5
      let session = URLSession(configuration: configuration)
      let task = session.webSocketTask(with: url)
      task.maximumMessageSize = 16 << 20
      task.resume()
      let messages = AsyncThrowingStream<TuningServerMessage, any Error> { continuation in
        let reader = Task {
          do {
            while !Task.isCancelled {
              let message = try await task.receive()
              let data: Data
              switch message {
              case let .string(text): data = Data(text.utf8)
              case let .data(bytes): data = bytes
              @unknown default: continue
              }
              if let decoded = try? JSONDecoder().decode(TuningServerMessage.self, from: data) {
                continuation.yield(decoded)
              }
            }
            continuation.finish()
          } catch {
            continuation.finish(throwing: task.closeCode.rawValue == 4401 ? TuningRemoteError.refused : error)
          }
        }
        continuation.onTermination = { _ in
          reader.cancel()
          task.cancel(with: .goingAway, reason: nil)
          session.invalidateAndCancel()
        }
      }
      return TuningSocket(
        messages: messages,
        send: { message in
          let data = try JSONEncoder().encode(message)
          try await task.send(.string(String(decoding: data, as: UTF8.self)))
        },
        close: {
          task.cancel(with: .goingAway, reason: nil)
          session.invalidateAndCancel()
        }
      )
    },
    device: {
      await MainActor.run {
        (UIDevice.current.name, TuningStore.defaultAppBuild())
      }
    },
    copy: { text in
      await MainActor.run { UIPasteboard.general.string = text }
    }
  )
#endif

  static let testValue = TuningRemoteClient(
    open: { _ in throw CancellationError() },
    device: { ("iPhone", "test") },
    copy: { _ in }
  )
}

nonisolated extension DependencyValues {
  var tuningRemote: TuningRemoteClient {
    get { self[TuningRemoteClient.self] }
    set { self[TuningRemoteClient.self] = newValue }
  }
}
