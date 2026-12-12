import ComposableArchitecture
import Foundation

/// Preferences and their platform effects. Home supplies the current server;
/// session navigation (including the onboarding playground) stays with Home.
@Reducer
struct HomeSettingsFeature {
  @ObservableState
  struct State: Equatable {
    var server: OpenCodeServer
    @Shared var isSidebarShown: Bool

    init(server: OpenCodeServer, isSidebarShown: Shared<Bool> = Shared(.sidebarShown)) {
      self.server = server
      _isSidebarShown = isSidebarShown
    }
  }

  @CasePathable
  enum Action: Equatable, Sendable {
    case sidebarToggled
    case inAppNoticeModeChanged(InAppNoticeMode)
    case experimentalFeatureChanged(ExperimentalFeature, Bool)
    /// Settings › Experimental › All Experiments.
    case allExperimentsChanged(Bool)
    /// All Experiments switched this experiment; its side effects run here.
    case experimentalFeatureApplied(ExperimentalFeature, Bool)
    /// Settings › Advanced › Sound Effects › Volume (0–1); plays a sample at the new level.
    case soundEffectsVolumeChanged(Double)
    case soundEffectsSendChanged(Bool)
    case voiceModeEnabledChanged(Bool)
    case raiseToTalkChanged(Bool)
    case voiceEngineChanged(VoiceEngine)
    case serverVoiceProviderChanged(ServerVoiceProvider)
    /// Settings › Voice › Voice Provider.
    case voiceServerChanged(VoiceServerChoice)
    /// Settings › Voice › Delegator.
    case voiceDelegatorChoiceChanged(VoiceDelegatorChoice)
    /// Asks the server that brokers calls whether it offers the voice routes.
    case checkServerVoiceSupport
    case serverVoiceSupportLoaded(serverID: String, ServerVoiceSupport)
    /// The connected server's voice models, so Automatic knows before a call
    /// whether it can take one or this iPhone's key should.
    case voiceModelsLoaded(serverID: String, asked: Int, ServerVoiceModelsAnswer)
    case callVoiceChanged(CallVoice)
    case openAIAPIKeyChanged(String?)
    case xaiAPIKeyChanged(String?)
    case verifiedVoiceKeyFingerprintChanged(String?)
    case developerModeChanged(Bool)
    case motionWatchChanged(Bool)
    case touchProbeChanged(Bool)
    case voiceDemoModeChanged(Bool)
    case onboardingPlaygroundOpened
    /// Settings › Experimental › Show Welcome (Welcome Preview).
    case welcomeOpened
    case appThemeChanged(AppTheme)
    case appearanceColorSchemeChanged(AppearanceColorScheme)
    case returnKeySendsChanged(Bool)
    /// Settings › Sessions › Start In.
    case newSessionStartChanged(NewSessionStart)
    /// Settings › Sessions › Open at Launch, for this server.
    case openAtLaunchChanged(OpenAtLaunch)
    /// Agent Selection: the agent new sessions start with ("" is the server's).
    case defaultAgentChanged(String)
  }

  @Dependency(\.serverVoice) var serverVoice
  @Dependency(\.diagnostics) var diagnostics
  @Dependency(\.haptics) var haptics
  @Dependency(\.soundEffects) var soundEffects

  @discardableResult
  private func setShared<Key: SharedKey>(_ key: Key.Default, to next: Key.Value) -> Bool
  where Key.Value: Equatable {
    @Shared(key) var current
    guard current != next else { return false }
    $current.withLock { $0 = next }
    return true
  }

  /// What switching one experiment does beyond its saved switch. Home ends
  /// a Session Live Activity switched off (`HomeFeature+Core`).
  private func experimentalFeatureApplied(_ feature: ExperimentalFeature, _ on: Bool) -> Effect<Action> {
    switch feature {
    case .soundEffects:
      if ExperimentalFeature.soundEffects.isActive(on) { soundEffects.prepare() }
      return .none
    default:
      return .none
    }
  }

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      let server = state.server
      switch action {
      case .sidebarToggled:
        let next = !state.isSidebarShown
        state.$isSidebarShown.withLock { $0 = next }
        return .none

      case let .inAppNoticeModeChanged(next):
        setShared(.inAppNoticeMode, to: next)
        return .none

      case let .experimentalFeatureChanged(feature, on):
        guard setShared(.experimental(feature), to: on) else { return .none }
        @Shared(.allExperiments) var all
        if all, feature.joinsAll { setShared(.allExperimentsSkips(feature), to: !on) }
        return experimentalFeatureApplied(feature, on)

      case let .allExperimentsChanged(on):
        guard setShared(.allExperiments, to: on) else { return .none }
        let changed = on ? ExperimentalFeature.switchAllOn() : ExperimentalFeature.restoreFromAll()
        return .merge(changed.map { .send(.experimentalFeatureApplied($0.feature, $0.on)) })

      case let .experimentalFeatureApplied(feature, on):
        return experimentalFeatureApplied(feature, on)

      case let .soundEffectsVolumeChanged(next):
        guard setShared(.soundEffectsVolume, to: min(1, max(0, next))) else { return .none }
        soundEffects.play(.replyDone)
        return .none

      case let .soundEffectsSendChanged(on):
        setShared(.soundEffectsSend, to: on)
        return .none

      case let .voiceModeEnabledChanged(on):
        setShared(.voiceModeEnabled, to: on)
        return .none

      case let .raiseToTalkChanged(on):
        setShared(.raiseToTalk, to: on)
        return .none

      case let .voiceEngineChanged(engine):
        setShared(.voiceEngineMigratedToGPTLive, to: true)
        setShared(.voiceEngine, to: engine)
        return .none

      case let .serverVoiceProviderChanged(provider):
        setShared(.serverVoiceProvider, to: provider)
        return .none

      case let .voiceServerChanged(choice):
        setShared(.voiceServerChoice, to: choice)
        return .none

      case let .voiceDelegatorChoiceChanged(choice):
        setShared(.voiceDelegatorChoice, to: choice)
        return .none

      case .checkServerVoiceSupport:
        @Shared(.voiceServerChoice) var choice
        if choice == .connected {
          $choice.withLock { $0 = $0.pinningConnected(to: server) }
        }
        @Shared(.serverVoiceProvider) var provider = .openAI
        @Shared(.voiceModelsByServer) var answers: [String: ServerVoiceModelsAnswer]
        @Shared(.serverVoiceSupportByServer) var support: [String: ServerVoiceSupport]
        @Shared(.openAIAPIKey) var openAIKey: String?
        @Shared(.voiceEngine) var engine = .gptLive
        let readiness = VoiceReadiness(
          answers: answers, support: support,
          hasPhoneKey: !(openAIKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, engine: engine
        )
        let pick = VoiceBroker(
          choice: choice, provider: provider, connected: server,
          saved: VoiceFeature.savedServers, readiness: readiness
        )
        let asksModels = pick.isAutomatic && provider == .openAI
        guard asksModels || pick.server != nil else { return .none }
        let epoch = VoiceModelsCache.epoch(of: server.persistenceID)
        return .run { [serverVoice, broker = pick.server] send in
          if asksModels {
            let models = await serverVoice.models(server)
            await send(.voiceModelsLoaded(
              serverID: server.persistenceID, asked: epoch, models.map(ServerVoiceModelsAnswer.listed) ?? .noAnswer
            ))
          }
          guard let broker else { return }
          let support = await serverVoice.checkSupport(broker)
          await send(.serverVoiceSupportLoaded(serverID: broker.persistenceID, support))
        }

      case let .voiceModelsLoaded(serverID, epoch, answer):
        VoiceModelsCache.record(answer, serverID: serverID, asked: epoch)
        return .none

      case let .serverVoiceSupportLoaded(serverID, support):
        guard support == .supported || support == .unsupported else { return .none }
        @Shared(.serverVoiceSupportByServer) var supportByServer: [String: ServerVoiceSupport]
        guard supportByServer[serverID] != support else { return .none }
        $supportByServer.withLock { $0[serverID] = support }
        return .none

      case let .callVoiceChanged(voice):
        setShared(.callVoice, to: voice)
        return .none

      case let .openAIAPIKeyChanged(key):
        setShared(.openAIAPIKey, to: key)
        return .none

      case let .xaiAPIKeyChanged(key):
        setShared(.xaiAPIKey, to: key)
        return .none

      case let .verifiedVoiceKeyFingerprintChanged(fingerprint):
        setShared(.verifiedVoiceKeyFingerprint, to: fingerprint)
        return .none

      case let .developerModeChanged(on):
        setShared(.developerMode, to: on)
        diagnostics.developerModeChanged(on)
        // Traces need a timeline.
        if on, !diagnostics.isEnabled() {
          diagnostics.setEnabled(true)
        }
        return .none

      case let .motionWatchChanged(on):
        diagnostics.setMotionWatchEnabled(on)
        return .none

      case let .touchProbeChanged(on):
        setShared(.touchProbe, to: on)
        diagnostics.setTouchProbeEnabled(on)
        return .none

      case let .voiceDemoModeChanged(on):
        setShared(.voiceDemoMode, to: on)
        return .none

      case .onboardingPlaygroundOpened, .welcomeOpened:
        return .none

      case let .appThemeChanged(next):
        guard setShared(.appTheme, to: next) else { return .none }
        @Shared(.appearanceColorScheme) var scheme = .system
        ThemePalette.applyToWindows(theme: next, colorScheme: scheme, animated: true)
        haptics.play(.selection)
        return .none

      case let .appearanceColorSchemeChanged(next):
        guard setShared(.appearanceColorScheme, to: next) else { return .none }
        @Shared(.appTheme) var theme = .system
        ThemePalette.applyToWindows(theme: theme, colorScheme: next, animated: true)
        haptics.play(.selection)
        return .none

      case let .returnKeySendsChanged(on):
        setShared(.returnKeySends, to: on)
        return .none

      case let .newSessionStartChanged(start):
        setShared(.newSessionStart, to: start)
        return .none

      case let .openAtLaunchChanged(next):
        guard OpenAtLaunch.stored(serverID: server.persistenceID) != next else { return .none }
        OpenAtLaunch.store(next, serverID: server.persistenceID)
        return .none

      case let .defaultAgentChanged(id):
        setShared(.defaultAgentID, to: id)
        return .none
      }
    }
  }
}
