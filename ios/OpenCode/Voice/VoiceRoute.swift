import Foundation

/// The only precedence table for a new call. Never contains a phone key.
nonisolated enum VoiceRoute: Equatable, Sendable {
  case server(Server)
  case phoneKey(VoiceEngine)
  case unavailable(Reason)

  enum OpenAI: Equatable, Sendable {
    case gptLive, realtime
    var engine: VoiceEngine { self == .gptLive ? .gptLive : .realtime }
  }

  enum Server: Equatable, Sendable {
    case openAI(OpenAI)
    case geminiLive
  }

  enum Reason: Equatable, Sendable {
    case missingPhoneKey(VoiceEngine)
    case serverUnsupported

    var message: String {
      switch self {
#if APP_STORE
      case .missingPhoneKey: "Couldn’t find an OpenCode server for voice calls. Set up voice on your server to call."
#else
      case let .missingPhoneKey(engine): "Add your \(engine.provider.name) API key in Settings to use Voice."
#endif
      case .serverUnsupported: ServerVoiceError.unsupportedServerNotice
      }
    }
  }

  static func resolve(
    selectedEngine: VoiceEngine,
    serverVoiceEnabled: Bool,
    serverVoiceProvider: ServerVoiceProvider,
    serverVoiceSupport: ServerVoiceSupport,
    hasOpenAIKey: Bool,
    hasXAIKey: Bool,
    fallsBackToPhoneKey: Bool = true
  ) -> Self {
#if APP_STORE
    // The App Store build calls only through a server (Server Voice): there are
    // no keys on the phone, so no phone-key route and no Grok.
    let selectedEngine = selectedEngine == .grok ? VoiceEngine.gptLive : selectedEngine
    guard serverVoiceEnabled else { return .unavailable(.missingPhoneKey(selectedEngine)) }
    guard serverVoiceSupport != .unsupported else { return .unavailable(.serverUnsupported) }
    if serverVoiceProvider == .geminiLive { return .server(.geminiLive) }
    return .server(.openAI(selectedEngine == .gptLive ? .gptLive : .realtime))
#else
    // Server Voice never owns Grok, including when Gemini is selected on the server.
    if selectedEngine == .grok {
      return hasXAIKey ? .phoneKey(.grok) : .unavailable(.missingPhoneKey(.grok))
    }
    if serverVoiceEnabled, serverVoiceProvider == .geminiLive {
      return serverVoiceSupport == .unsupported ? .unavailable(.serverUnsupported) : .server(.geminiLive)
    }
    if serverVoiceEnabled, serverVoiceSupport != .unsupported {
      return .server(.openAI(selectedEngine == .gptLive ? .gptLive : .realtime))
    }
    // A server the person picked is never swapped for the phone's key.
    if serverVoiceEnabled, !fallsBackToPhoneKey { return .unavailable(.serverUnsupported) }
    // Automatic falls back only after a confirmed unsupported route.
    return hasOpenAIKey ? .phoneKey(selectedEngine) : .unavailable(.missingPhoneKey(selectedEngine))
#endif
  }

  var isAvailable: Bool {
    if case .unavailable = self { return false }
    return true
  }

  var isServer: Bool {
    if case .server = self { return true }
    return false
  }

  var warmsPhoneConnection: Bool { self == .phoneKey(.gptLive) }
  var usesBrokerDelegator: Bool { self == .server(.openAI(.gptLive)) }
  var sendsContextDelta: Bool { engine == .gptLive || self == .server(.geminiLive) }

  /// Gemini is not an OpenAI engine, even though it shares the attached-session tools.
  var engine: VoiceEngine? {
    switch self {
    case let .phoneKey(engine): engine
    case let .server(.openAI(model)): model.engine
    case .server(.geminiLive), .unavailable: nil
    }
  }

  var logEngine: String { engine?.rawValue ?? (self == .server(.geminiLive) ? "gemini-live" : "unavailable") }
  var provider: ServerVoiceProvider { self == .server(.geminiLive) ? .geminiLive : .openAI }
  var modelID: String { engine?.modelID ?? GeminiLiveSessionConfig.defaultModel }

  var keySource: VoiceKeySource {
    switch self {
    case .server(.openAI): .server(providerName: "OpenAI")
    case .server(.geminiLive), .unavailable(.serverUnsupported): .server(providerName: "Gemini Live")
    case let .phoneKey(engine), let .unavailable(.missingPhoneKey(engine)): .phone(engine.provider)
    }
  }

  func sessionConfig(
    voice: CallVoice, context: VoiceInstructions.Context, isAtEar: Bool,
    server: OpenCodeServer, delegation: LiveDelegation = .client,
    unboundSpeechUsesInstructions: Bool = false
  ) -> RealtimeSessionConfig {
    RealtimeSessionConfig(
      engine: engine, model: modelID, voice: voice,
      instructions: VoiceInstructions.build(context, route: self),
      tools: engine == .gptLive ? [] : VoiceInstructions.tools,
      isAtEar: isAtEar, serverVoice: isServer ? server : nil,
      provider: provider, liveDelegation: usesBrokerDelegator ? delegation : .client,
      unboundSpeechUsesInstructions: unboundSpeechUsesInstructions
    )
  }
}

/// Which server brokers a new call's Server Voice session (Settings › Voice ›
/// Voice Provider), for calls on `connected`. Settings, Home, the session and a
/// call's start all resolve it here (`VoicePick.resolve`), and `route` resolves
/// the call from it. Only the broker moves: a call's session, context and
/// tools stay on its own server.
nonisolated struct VoiceBroker: Equatable, Sendable {
  /// A server brokers new calls: the pick, or Automatic's choice, is a server.
  let isEnabled: Bool
  /// The server that brokers, picked or chosen automatically. Nil while
  /// nothing brokers.
  let server: OpenCodeServer?
  /// Chosen automatically: a server without the voice routes falls back to
  /// the phone's key. A pick never does.
  let isAutomatic: Bool
  /// The provider the broker runs: the picked one, OpenAI automatically.
  let provider: ServerVoiceProvider

  init(
    choice: VoiceServerChoice, provider: ServerVoiceProvider = .openAI,
    connected: OpenCodeServer?, saved: [OpenCodeServer], readiness: VoiceReadiness = VoiceReadiness()
  ) {
    let pick = VoicePick.resolve(choice: choice, provider: provider, connected: connected, saved: saved, readiness: readiness)
    if case .phone = pick.place {
      isEnabled = false
      server = nil
    } else {
      isEnabled = true
      server = pick.server ?? connected
    }
    isAutomatic = pick.isAutomatic
    self.provider = pick.provider
  }

  static func resolve(
    choice: VoiceServerChoice, provider: ServerVoiceProvider = .openAI,
    connected: OpenCodeServer?, saved: [OpenCodeServer],
    answers: [String: ServerVoiceModelsAnswer], support: [String: ServerVoiceSupport],
    hasOpenAIKey: Bool, engine: VoiceEngine
  ) -> (broker: Self, readiness: VoiceReadiness) {
    let readiness = VoiceReadiness(answers: answers, support: support, hasPhoneKey: hasOpenAIKey, engine: engine)
    let broker = Self(choice: choice, provider: provider, connected: connected, saved: saved, readiness: readiness)
    return (broker, readiness)
  }

  /// What's known of whether the broker offers `POST /api/experimental/voice/session`.
  func support(in supportByServer: [String: ServerVoiceSupport]) -> ServerVoiceSupport {
    server.flatMap { supportByServer[$0.persistenceID] } ?? .unknown
  }

  /// The route a new call on `engine` takes through this broker.
  func route(engine: VoiceEngine, support: ServerVoiceSupport, hasOpenAIKey: Bool, hasXAIKey: Bool) -> VoiceRoute {
    VoiceRoute.resolve(
      selectedEngine: engine, serverVoiceEnabled: isEnabled, serverVoiceProvider: provider,
      serverVoiceSupport: support, hasOpenAIKey: hasOpenAIKey, hasXAIKey: hasXAIKey,
      fallsBackToPhoneKey: !isEnabled || isAutomatic
    )
  }
}
