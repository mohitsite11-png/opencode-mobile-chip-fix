import Foundation

/// Where the selected voice provider's credentials live: in this iPhone's
/// keychain for a specific provider, or on the OpenCode server that brokers
/// calls, as that provider's key or as the server's OpenCode Console connection.
nonisolated enum VoiceKeySource: Equatable, Sendable {
  case phone(VoiceProvider)
  case server(providerName: String)
  /// The server's OpenCode Console connection: OpenCode hosts the call and
  /// bills the connection's workspace.
  case openCode

  var rowTitle: String {
    switch self {
    case let .phone(provider): provider.keyRowTitle
    case .server, .openCode: "Key on Your Server"
    }
  }

  /// Settings › Voice's footer: whose key, or which workspace, pays for calls.
  var footer: String {
    switch self {
#if APP_STORE
    case .phone: "Calls go through your OpenCode server, using its OpenAI key or its OpenCode Console connection."
#else
    case .phone: "Calls use your own OpenAI or xAI key."
#endif
    case let .server(providerName): "Calls use your server’s \(providerName) key."
    case .openCode: "Calls are billed to your server’s OpenCode Console workspace."
    }
  }

  var isPhoneKey: Bool {
    if case .phone = self { return true }
    return false
  }
}

/// Status shown at a glance on the provider key row in Settings › Voice.
nonisolated enum VoiceKeyStatus: Equatable, Sendable {
  case missing
  case saved
  case checking
  case verified
  case invalid(String)
  case onServer(providerName: String)

  var badgeTitle: String {
    switch self {
    case .missing: "Missing"
    case .saved, .invalid: "Saved"
    case .checking: "Checking…"
    case .verified: "Verified"
    case let .onServer(providerName): providerName
    }
  }
}
