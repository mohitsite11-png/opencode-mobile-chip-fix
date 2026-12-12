import Foundation
import Sharing

/// Settings › Voice › Delegator (the `voiceSessionDelegator` experiment):
/// whether GPT-Live uses its built-in Responses API delegator or steers a real
/// OpenCode session on the connected server.
nonisolated enum VoiceDelegatorChoice: RawRepresentable, Hashable, Sendable {
  /// The default stateless `/v1/responses` delegator (`VoiceDelegator`).
  case builtIn
  /// Finds or creates a dedicated `"Voice"` session on the connected server,
  /// cached by session ID per server.
  case automaticSession
  /// Steers whichever session is currently open on the iPhone screen.
  case viewedSession
  /// Steers a specific session picked in Settings, never changing its model.
  case pickedSession(PickedSession)

  nonisolated struct PickedSession: Codable, Hashable, Sendable {
    /// `VoiceDelegatorWorkspace.serverID(_:)`, never a server URL or credential.
    var serverID: String
    var sessionID: String
    var title: String
    var projectName: String?

    init(serverID: String, sessionID: String, title: String, projectName: String? = nil) {
      self.serverID = serverID
      self.sessionID = sessionID
      self.title = title
      self.projectName = projectName
    }

    init(session: OpenCodeSession, on server: OpenCodeServer) {
      let folder = URL(fileURLWithPath: session.directory).lastPathComponent
      self.init(
        serverID: VoiceDelegatorWorkspace.serverID(server),
        sessionID: session.id,
        title: VoiceFeature.State.usableTitle(session.title) ?? "New session",
        projectName: folder.isEmpty || folder == "/" ? nil : folder
      )
    }

    var displayTitle: String {
      VoiceFeature.State.usableTitle(title) ?? "Session"
    }
  }

  init(rawValue: String) {
    switch rawValue {
    case "", "built-in":
      self = .builtIn
    case "automatic":
      self = .automaticSession
    case "viewed":
      self = .viewedSession
    default:
      if let data = rawValue.data(using: .utf8),
         let picked = try? JSONDecoder().decode(PickedSession.self, from: data),
         !picked.sessionID.isEmpty,
         !picked.serverID.isEmpty {
        self = .pickedSession(picked)
      } else {
        self = .builtIn
      }
    }
  }

  var rawValue: String {
    switch self {
    case .builtIn:
      return ""
    case .automaticSession:
      return "automatic"
    case .viewedSession:
      return "viewed"
    case let .pickedSession(picked):
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      guard let data = try? encoder.encode(picked),
            let encoded = String(data: data, encoding: .utf8)
      else { return "" }
      return encoded
    }
  }

  var usesOpenCodeSession: Bool {
    self != .builtIn
  }

  var picked: PickedSession? {
    guard case let .pickedSession(picked) = self else { return nil }
    return picked
  }

  /// Whether a picked session belongs to `server` (true for non-picked modes).
  func belongs(to server: OpenCodeServer?) -> Bool {
    guard case let .pickedSession(picked) = self, let server else { return true }
    return picked.serverID == VoiceDelegatorWorkspace.serverID(server)
  }
}

/// Whether OpenCode Session delegation is available for the active voice route.
nonisolated enum VoiceDelegatorRouteAvailability: Equatable, Sendable {
  case available
  /// Gemini Live delegates straight to the session on screen without a delegator.
  case geminiLive
  /// Realtime and Grok Voice delegate straight to the session on screen without a delegator.
  case unsupportedEngine(VoiceEngine)

  var isAvailable: Bool {
    self == .available
  }

  var explanation: String? {
    switch self {
    case .available:
      return nil
    case .geminiLive:
      return "Gemini Live delegates straight to the session on screen. Choose an OpenAI Voice Provider to use an OpenCode session."
    case let .unsupportedEngine(engine):
      return "\(engine.title) delegates straight to the session on screen. Switch Voice Model to GPT-Live to use an OpenCode session."
    }
  }

  static func resolve(
    route: VoiceRoute,
    selectedEngine: VoiceEngine,
    isGeminiProvider: Bool = false
  ) -> Self {
    if selectedEngine != .grok, route == .server(.geminiLive) || isGeminiProvider {
      return .geminiLive
    }
    if selectedEngine != .gptLive {
      return .unsupportedEngine(selectedEngine)
    }
    return .available
  }
}

extension SharedKey where Self == AppStorageKey<VoiceDelegatorChoice>.Default {
  /// Settings › Voice › Delegator. Built-in by default.
  nonisolated static var voiceDelegatorChoice: Self {
    Self[.appStorage("voice-delegator-choice"), default: .builtIn]
  }
}

extension SharedKey where Self == FileStorageKey<[String: String]>.Default {
  /// Cached Automatic `"Voice"` delegator session ID per server (`srv_…` → `ses_…`).
  nonisolated static var voiceDelegatorSessionIDs: Self {
    Self[.fileStorage(.documentsDirectory.appending(component: "voice-delegator-sessions.json")), default: [:]]
  }
}
