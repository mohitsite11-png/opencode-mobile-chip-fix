import Foundation
import Sharing

/// What a server last said of its voice models
/// (`GET /api/experimental/voice/models`): its list, empty when it has no
/// such route (an older OpenCode), or nothing when it didn't answer.
nonisolated enum ServerVoiceModelsAnswer: Equatable, Sendable {
  case listed([ServerVoiceModel])
  case noAnswer

  var models: [ServerVoiceModel] {
    if case let .listed(models) = self { return models }
    return []
  }
}

extension SharedKey where Self == InMemoryKey<[String: ServerVoiceModelsAnswer]>.Default {
  /// Each saved server's last voice models answer, by `persistenceID`.
  /// Settings › Voice asks; calls read it to choose automatically.
  nonisolated static var voiceModelsByServer: Self {
    Self[.inMemory("voice-models-by-server"), default: [:]]
  }
}

extension SharedKey where Self == InMemoryKey<[String: Int]>.Default {
  /// How many times each server (by `persistenceID`) reconnected: an
  /// answer asked before the latest says nothing of the server now.
  nonisolated static var voiceModelsEpochs: Self {
    Self[.inMemory("voice-models-epochs"), default: [:]]
  }
}

/// Voice models answers kept across reconnects only while still true:
/// reducers ask with `epoch(of:)`, record with `record`, and a reconnect
/// `invalidate`s the server's answer and any request still in flight.
nonisolated enum VoiceModelsCache {
  static func epoch(of serverID: String) -> Int {
    @Shared(.voiceModelsEpochs) var epochs: [String: Int]
    return epochs[serverID] ?? 0
  }

  /// Whether the answer landed: one asked before a reconnect doesn't.
  @discardableResult
  static func record(_ answer: ServerVoiceModelsAnswer, serverID: String, asked epoch: Int) -> Bool {
    @Shared(.voiceModelsByServer) var answers: [String: ServerVoiceModelsAnswer]
    guard epoch == self.epoch(of: serverID), answers[serverID] != answer else { return false }
    $answers.withLock { $0[serverID] = answer }
    return true
  }

  /// The server reconnected: maybe set up or updated since. Its answer and
  /// any still being asked no longer count, so it's asked again.
  static func invalidate(serverID: String) {
    @Shared(.voiceModelsEpochs) var epochs: [String: Int]
    @Shared(.voiceModelsByServer) var answers: [String: ServerVoiceModelsAnswer]
    $epochs.withLock { $0[serverID, default: 0] += 1 }
    if answers[serverID] != nil {
      $answers.withLock { $0.removeValue(forKey: serverID) }
    }
  }
}

/// Whether a provider can place a call now, read from what its server
/// already reports: its voice models (which hold a key), whether it has the
/// voice routes, and whether it answered.
nonisolated enum VoiceProviderState: Equatable, Sendable {
  /// Not asked yet, or the server can't say (it brokers calls but predates
  /// the models list): no status is shown.
  case unknown
  case ready
  case noKey
  case needsUpdate
  case offline

  /// A server's state for `call`, from its models answer and voice support.
  static func server(
    _ answer: ServerVoiceModelsAnswer?, support: ServerVoiceSupport?, call: VoiceRoute.Server
  ) -> Self {
    if support == .unsupported { return .needsUpdate }
    switch answer {
    case nil: return .unknown
    case .noAnswer: return .offline
    case .listed([]): return support == .supported ? .unknown : .needsUpdate
    case let .listed(models): return ServerVoiceModels.offers(call, in: models) ? .ready : .noKey
    }
  }

  static func phone(hasKey: Bool) -> Self { hasKey ? .ready : .noKey }

  /// Sentence case: a status, not a control.
  var label: String? {
    switch self {
    case .unknown: nil
    case .ready: "Ready"
    case .noKey: "No key"
    case .needsUpdate: "Update OpenCode"
    case .offline: "Offline"
    }
  }

  var symbol: String? {
    switch self {
    case .unknown: nil
    case .ready: "checkmark.circle.fill"
    case .noKey: "exclamationmark.circle.fill"
    case .needsUpdate: "arrow.down.circle.fill"
    case .offline: "wifi.slash"
    }
  }
}

/// What every entry point knows of each provider when it resolves a call.
nonisolated struct VoiceReadiness: Equatable, Sendable {
  var answers: [String: ServerVoiceModelsAnswer] = [:]
  var support: [String: ServerVoiceSupport] = [:]
  var hasPhoneKey = false
  var engine: VoiceEngine = .gptLive

  /// The server call a provider on a server would start.
  func call(_ provider: ServerVoiceProvider) -> VoiceRoute.Server {
    provider == .geminiLive ? .geminiLive : .openAI(engine == .gptLive ? .gptLive : .realtime)
  }

  func state(of server: OpenCodeServer, provider: ServerVoiceProvider = .openAI) -> VoiceProviderState {
    .server(answers[server.persistenceID], support: support[server.persistenceID], call: call(provider))
  }

  /// Who'd run `provider`'s calls on `server`: OpenCode when its Console
  /// connection hosts them there.
  func brand(of server: OpenCodeServer, provider: ServerVoiceProvider) -> VoiceProviderOption.Brand {
    if provider == .geminiLive { return .gemini }
    let models = answers[server.persistenceID]?.models ?? []
    return ServerVoiceModels.hostedByOpenCode(call(.openAI), in: models) ? .openCode : .openAI
  }
}

/// A provider calls can use, and where it runs.
nonisolated struct VoiceProviderOption: Equatable, Identifiable, Sendable {
  enum Brand: Equatable, Sendable { case openAI, openCode, gemini, openAIAccount }
  enum Place: Equatable, Sendable {
    case server(OpenCodeServer)
    case phone
  }

  let place: Place
  /// Nil for a server that can't run calls now: who'd run them isn't known.
  let brand: Brand?
  let state: VoiceProviderState
  /// What picking it stores in Voice Provider.
  let choice: VoiceServerChoice
  let provider: ServerVoiceProvider

  var id: String {
    switch place {
    case let .server(server): "\(server.persistenceID)|\(provider.rawValue)"
    case .phone: "phone"
    }
  }

  var placeName: String {
    switch place {
    case let .server(server): server.friendlyName
    case .phone: "This iPhone"
    }
  }

  var title: String {
    switch brand {
    case .openAI: "OpenAI"
    case .openCode: "OpenCode"
    case .gemini: "Gemini Live"
    case .openAIAccount: "Your OpenAI Account"
    case nil: placeName
    }
  }

  /// "OpenAI on My Mac", or the server's name alone while it can't run calls.
  var name: String { brand == nil ? title : "\(title) on \(placeName)" }
  var subtitle: String { brand == nil ? (state.label ?? "") : "On \(placeName)" }
  var isReady: Bool { state == .ready }
}

/// Settings › Voice › Voice Provider: which provider calls use, chosen
/// automatically or picked, and the rest.
nonisolated struct VoiceProviderCatalog: Equatable, Sendable {
  /// What new calls use: Automatic's pick, or the person's.
  let active: VoiceProviderOption
  let isAutomatic: Bool
  /// Providers ready to take calls, other than the active one.
  let others: [VoiceProviderOption]
  /// Your OpenAI Account, on this iPhone.
  let account: VoiceProviderOption
  /// Servers with no provider ready, and why.
  let unavailable: [VoiceProviderOption]

  init(
    choice: VoiceServerChoice, provider: ServerVoiceProvider,
    connected: OpenCodeServer?, others otherServers: [OpenCodeServer], readiness: VoiceReadiness
  ) {
    let pick = VoicePick.resolve(
      choice: choice, provider: provider, connected: connected, saved: otherServers, readiness: readiness
    )
    isAutomatic = pick.isAutomatic
    account = VoiceProviderOption(
      place: .phone, brand: .openAIAccount, state: .phone(hasKey: readiness.hasPhoneKey),
      choice: .phone, provider: .openAI
    )
    func option(_ server: OpenCodeServer, _ provider: ServerVoiceProvider) -> VoiceProviderOption {
      let state = readiness.state(of: server, provider: provider)
      return VoiceProviderOption(
        // Unknown: a server that brokers calls but can't say whose; OpenAI's, as it starts them.
        place: .server(server),
        brand: state == .ready || state == .unknown ? readiness.brand(of: server, provider: provider) : nil,
        // Always the server itself: picking the connected one must survive a switch.
        state: state, choice: VoiceServerChoice(server),
        provider: provider
      )
    }
    switch pick.place {
    case .phone: active = account
    case let .server(server): active = option(server, pick.provider)
    }
    let activeID = active.id
    let servers = [connected].compactMap { $0 } + otherServers
    var ready: [VoiceProviderOption] = []
    var unavailable: [VoiceProviderOption] = []
    for server in servers {
      let offers = ServerVoiceProvider.allCases.map { option(server, $0) }.filter(\.isReady)
      if offers.isEmpty {
        // The server's own state for an OpenAI call says why it can't; one
        // not heard from yet isn't listed.
        let shown = option(server, .openAI)
        if shown.id != activeID, shown.state != .unknown { unavailable.append(shown) }
      } else {
        ready += offers.filter { $0.id != activeID }
      }
    }
    others = ready
    self.unavailable = unavailable
  }
}

/// Where a new call goes: the person's pick, or Automatic's.
nonisolated struct VoicePick: Equatable, Sendable {
  let place: VoiceProviderOption.Place
  let provider: ServerVoiceProvider
  /// Chosen automatically: when the call can't start there, it may move on.
  let isAutomatic: Bool

  var server: OpenCodeServer? {
    if case let .server(server) = place { return server }
    return nil
  }

  /// Automatic takes the first that can place the call: the connected
  /// server, this iPhone's key, then the other saved servers. The connected
  /// server counts until it's known it can't (its support check still
  /// decides); another server only once it's known ready. With none ready,
  /// the connected server, whose failure says why. A pick is never swapped;
  /// one no longer saved chooses automatically, and so does Automatic only
  /// for OpenAI.
  static func resolve(
    choice: VoiceServerChoice, provider: ServerVoiceProvider,
    connected: OpenCodeServer?, saved: [OpenCodeServer], readiness: VoiceReadiness
  ) -> Self {
    switch choice {
    case .phone:
#if APP_STORE
      // No phone keys in the App Store build: an old This iPhone pick chooses automatically.
      break
#else
      return VoicePick(place: .phone, provider: .openAI, isAutomatic: false)
#endif
    case .connected:
      if let connected { return VoicePick(place: .server(connected), provider: provider, isAutomatic: false) }
    case .saved:
      if let server = choice.savedServer(in: saved) {
        return VoicePick(place: .server(server), provider: provider, isAutomatic: false)
      }
      if let connected, choice.savedServer(in: [connected]) != nil {
        return VoicePick(place: .server(connected), provider: provider, isAutomatic: false)
      }
    case .automatic:
      // Gemini Live picked as the provider is a pick too: it stays on the
      // connected server (before Voice Provider, that's where it ran).
      if provider == .geminiLive, let connected {
        return VoicePick(place: .server(connected), provider: provider, isAutomatic: false)
      }
    }
    if let connected, [.ready, .unknown].contains(readiness.state(of: connected)) {
      return VoicePick(place: .server(connected), provider: .openAI, isAutomatic: true)
    }
#if !APP_STORE
    if readiness.hasPhoneKey {
      return VoicePick(place: .phone, provider: .openAI, isAutomatic: true)
    }
#endif
    let others = saved.filter { $0.persistenceID != connected?.persistenceID }
    if let ready = others.first(where: { readiness.state(of: $0) == .ready }) {
      return VoicePick(place: .server(ready), provider: .openAI, isAutomatic: true)
    }
    if let connected {
      return VoicePick(place: .server(connected), provider: .openAI, isAutomatic: true)
    }
    return VoicePick(place: .phone, provider: .openAI, isAutomatic: true)
  }
}

/// Where Settings opens from a failed call's card: Settings › Voice, its
/// Voice Provider page, or Your OpenAI Account under it.
nonisolated enum VoiceSettingsPage: Equatable, Sendable {
  case voice, provider, account
}

/// The server brokering a call, as the call bar and its failure name it.
nonisolated struct VoiceCallPlace: Equatable, Sendable {
  let name: String
  let brand: VoiceProviderOption.Brand
}

/// The one button a failed call's card offers, besides closing it.
nonisolated enum VoiceCallFix: Equatable, Sendable {
  case setUpOnIPhone
  case chooseProvider
  case updateOpenCode
  case openSettings

  /// Where Update OpenCode sends the person.
  static let downloadURL = URL(string: "https://opencode.ai/download")!

  /// Where Set Up on iPhone opens Settings: Your OpenAI Account under a
  /// diagnosed failure, else Voice. The App Store build keeps no key on the
  /// phone, so its provider page says what's missing.
  static func setUpPage(diagnosed: Bool) -> VoiceSettingsPage {
#if APP_STORE
    .provider
#else
    diagnosed ? .account : .voice
#endif
  }

  var title: String {
    switch self {
    case .setUpOnIPhone: "Set Up on iPhone"
    case .chooseProvider: "Choose Provider"
    case .updateOpenCode: "Update OpenCode"
    case .openSettings: "Open Settings"
    }
  }
}

/// Why a call couldn't start, in one plain sentence, and what fixes it.
nonisolated struct VoiceCallDiagnosis: Equatable, Sendable {
  let sentence: String
  let fix: VoiceCallFix
  /// The server that couldn't start it; nil on this iPhone.
  let place: String?

  /// `message` is the failure's text; `route` the call's, and `place` the
  /// server that brokered it.
  static func diagnose(message: String, route: VoiceRoute, place: String?) -> Self {
    if message == VoiceAudioError.microphoneDenied.errorDescription {
      return VoiceCallDiagnosis(sentence: message, fix: .openSettings, place: nil)
    }
    let server = place ?? "Your server"
    if message == ServerVoiceError.unsupportedServerNotice || route == .unavailable(.serverUnsupported) {
      return VoiceCallDiagnosis(sentence: "\(server) needs a newer OpenCode for voice calls.", fix: .updateOpenCode, place: place)
    }
    if case let .unavailable(.missingPhoneKey(engine)) = route {
      return VoiceCallDiagnosis(sentence: missingKey(engine), fix: phoneFix, place: nil)
    }
    if case .server = route {
      let lowered = message.lowercased()
      let sentence = if message == ServerVoiceError.missingKeyNotice || lowered.contains("api key") || lowered.contains("sign-in") {
        "\(server) doesn’t have a key for voice calls."
      } else if message == RealtimePreflightError.noConnection.errorDescription || lowered.contains("offline")
        || lowered.contains("could not connect") || lowered.contains("timed out") {
        "Couldn’t reach \(server)."
      } else {
        "\(server) couldn’t start the call."
      }
      return VoiceCallDiagnosis(sentence: sentence, fix: .chooseProvider, place: place)
    }
    if message == RealtimePreflightError.rejectedAPIKey.errorDescription {
      return VoiceCallDiagnosis(sentence: "OpenAI didn’t accept the key on this iPhone.", fix: phoneFix, place: nil)
    }
    if let engine = route.engine, message == VoiceRoute.Reason.missingPhoneKey(engine).message {
      return VoiceCallDiagnosis(sentence: missingKey(engine), fix: phoneFix, place: nil)
    }
    return VoiceCallDiagnosis(sentence: message, fix: phoneFix, place: nil)
  }

#if APP_STORE
  /// The App Store build has no key on the phone to set up: the provider page says what's missing.
  private static let phoneFix = VoiceCallFix.chooseProvider

  private static func missingKey(_ engine: VoiceEngine) -> String {
    "Couldn’t find an OpenCode server for voice calls."
  }
#else
  private static let phoneFix = VoiceCallFix.setUpOnIPhone

  private static func missingKey(_ engine: VoiceEngine) -> String {
    "Add your \(engine.provider.name) API key to call from this iPhone."
  }
#endif
}
