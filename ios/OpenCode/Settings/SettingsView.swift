import ComposableArchitecture
import CryptoKit
import SwiftUI

struct SessionSettingsView: View {
  let server: OpenCodeServer
  let connectionStatus: HomeFeature.State.ConnectionStatus
  /// The server a switch is connecting to; Settings stays open through it.
  var switchingTo: OpenCodeServer? = nil
  let connectionErrorMessage: String?
  var credentialsRejected = false
  let onSwitchServer: (OpenCodeServer) -> Void
  let onRenameServer: (String) -> Void
  let onRetryConnection: () -> Void
  var onEditServer: () -> Void = {}
  /// Server management on the server page: Home's actions.
  let onServerAction: (HomeFeature.Action) -> Void
  /// Opened from the drawer's Manage Servers…: the server page is pushed
  /// at once.
  var focusesServers = false
  /// Opened from a failed call's card: Voice, and the page under it, are
  /// pushed at once.
  var voicePage: VoiceSettingsPage? = nil
  /// Nil when this build offers no notifications.
  var notifications: StoreOf<HomeFeature>? = nil
  /// Home, for What’s New and the pages its features try.
  let home: StoreOf<HomeFeature>
  /// Settings' stack, for the swipe back and VoiceOver's escape.
  let navigator: SettingsNavigator
  /// Back at the root closes Settings.
  let onClose: () -> Void
  @Shared(.appTheme) private var appTheme = .system
  @Shared(.voiceModeEnabled) private var voiceModeEnabled = false
#if !APP_STORE
  @Shared(.developerMode) private var developerMode = false
#endif
  @Shared(.experimental(.hideModels)) private var hideModelsExperiment = false
  @State private var isRenamingServer = false
  @State private var serverNameDraft = ""
  /// A failed call's card opens Settings at Voice.
  @State private var showsVoice = false
  @State private var openedVoicePage = false

  var body: some View {
    NavigationStack {
      page
        .toolbar {
          ToolbarItem(placement: .topBarLeading) {
            Button("Back", systemImage: "chevron.backward", action: onClose)
              .accessibilityIdentifier("BackButton")
          }
        }
        .background { SettingsNavigationReader(navigator: navigator).frame(width: 0, height: 0) }
    }
    // One level at a time: a pushed page goes back to the one before it, and
    // only the root page closes Settings.
    .accessibilityAction(.escape) { navigator.escape() }
    .hidesFromProblemReports()
    .alert("Rename Server", isPresented: $isRenamingServer) {
      TextField("Name", text: $serverNameDraft, prompt: Text(server.friendlyName))
        .textInputAutocapitalization(.words)
      Button("Cancel", role: .cancel) {}
      Button("Save") { onRenameServer(serverNameDraft) }
    } message: {
      Text("Only this iPhone uses the name. Leave it blank for “\(server.friendlyName)”.")
    }
  }

  private var page: some View {
    List {
      Section {
        ConnectionCard(
          server: server,
          status: connectionStatus,
          switchingTo: switchingTo,
          error: connectionErrorMessage,
          credentialsRejected: credentialsRejected,
          onRetry: onRetryConnection,
          onEditServer: onEditServer,
          // Settings stays open: the card shows the switch, then the new server.
          onSwitch: onSwitchServer,
          onRename: {
            serverNameDraft = server.name ?? ""
            isRenamingServer = true
          },
          onServerAction: onServerAction,
          opensServerPage: focusesServers
        )
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
      }
#if APP_STORE
      // Under the server it describes, as Developer held it before.
      ServerDetailsSettingsSection(server: server)
#endif

      // Preferences: Appearance, Sessions, Voice, and Notifications; then What’s New.
      Section {
        NavigationLink {
          AppearanceSettingsView { home.send(.settings($0)) }
        } label: {
          SettingsRow("Appearance", symbol: "paintpalette.fill", color: .purple, value: appTheme.title)
        }
        .accessibilityIdentifier("settings-appearance")
        NavigationLink {
          SessionsSettingsView(
            defaultDirectory: home.defaultDirectory,
            openAtLaunch: home.openAtLaunch,
            openAtLaunchTitle: home.openAtLaunchTitle
          ) { home.send(.settings($0)) }
        } label: {
          SettingsRow("Sessions", symbol: "bubble.left.fill", color: .blue)
        }
        .accessibilityIdentifier("settings-sessions")
        if ExperimentalFeature.hideModels.isActive(hideModelsExperiment) {
          NavigationLink {
            ModelVisibilitySettingsView(server: home.server)
          } label: {
            SettingsRow("Models", symbol: "cpu", color: .teal)
          }
          .accessibilityIdentifier("settings-models")
        }
        NavigationLink {
          VoiceSettingsView(server: home.server, sessions: home.sessions) { home.send(.settings($0)) }
        } label: {
          SettingsRow("Voice", symbol: "waveform", color: .indigo, value: voiceModeEnabled ? "On" : "Off")
        }
        .accessibilityIdentifier("settings-voice")
        if let notifications {
          NavigationLink {
            NotificationSettingsView(store: notifications)
          } label: {
            SettingsRow("Notifications", symbol: "bell.badge.fill", color: .red,
                        value: notifications.notificationPermission == .enabled ? "On" : "Off")
          }
          .accessibilityIdentifier("settings-notifications")
        }
      }
#if APP_STORE
      Section {
        ControlsAndShortcutsSettingsRow()
        NavigationLink {
          DiagnosticsView(server: server) { home.send(.settings($0)) }
        } label: {
          SettingsRow("About", symbol: "info.circle.fill", color: .gray)
        }
        .accessibilityIdentifier("settings-about")
        if FeedbackConfiguration.isAvailable {
          Button {
            home.send(.feedback(.requested(FeedbackContext(screen: "Settings", instance: server.friendlyName))))
          } label: {
            SettingsRow("Send Feedback", symbol: "text.bubble.fill", color: .green)
          }
          .foregroundStyle(.primary)
          .accessibilityIdentifier("settings-feedback")
        }
        Link(destination: AppLinks.privacyPolicy) {
          SettingsRow("Privacy Policy", symbol: "hand.raised.fill", color: .blue)
        }
        .foregroundStyle(.primary)
        .accessibilityIdentifier("settings-privacy-policy")
      } footer: {
        Text(AppVersion.current.label)
          .font(.footnote.monospacedDigit())
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity)
          .padding(.top, 14)
          .textSelection(.enabled)
          .accessibilityIdentifier("settings-version")
      }
#else
      Section {
        NavigationLink {
          WhatsNewList(store: home)
            .toolbar {
              ToolbarItem(placement: .topBarTrailing) {
                Menu {
                  Toggle("Show in Drawer", isOn: Binding(
                    get: { home.whatsNew.isButtonEnabled },
                    set: { home.send(.whatsNew(.buttonEnabledChanged($0))) }
                  ))
                } label: {
                  Image(systemName: "ellipsis")
                }
                .accessibilityLabel("What’s New options")
              }
            }
        } label: {
          SettingsRow("What’s New", symbol: "sparkles", color: .orange)
        }
        .accessibilityIdentifier("settings-whats-new")
        ControlsAndShortcutsSettingsRow()
        if FeedbackConfiguration.isAvailable {
          Button {
            home.send(.feedback(.requested(FeedbackContext(screen: "Settings", instance: server.friendlyName))))
          } label: {
            SettingsRow("Send Feedback", symbol: "text.bubble.fill", color: .green)
          }
          .foregroundStyle(.primary)
          .accessibilityIdentifier("settings-feedback")
        }
      }
      Section {
        NavigationLink {
          ExperimentalSettingsView { home.send(.settings($0)) }
        } label: {
          ExperimentalSettingsRow()
        }
        .accessibilityIdentifier("settings-experimental")
        NavigationLink {
          DiagnosticsView(server: server) { home.send(.settings($0)) }
        } label: {
          SettingsRow("Developer", symbol: "hammer.fill", color: .teal, value: developerMode ? "On" : "Off")
        }
        .accessibilityIdentifier("settings-developer")
      } footer: {
        VStack(alignment: .leading, spacing: 14) {
          Text("Unfinished features, diagnostics, and live tuning.")
          Text(AppVersion.current.label)
            .font(.footnote.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .textSelection(.enabled)
            .accessibilityIdentifier("settings-version")
        }
      }
#endif
    }
    .listSectionSpacing(.compact)
    .navigationTitle("Settings")
    .screenName("Settings")
    .navigationBarTitleDisplayMode(.inline)
    .navigationDestination(isPresented: $showsVoice) {
      VoiceSettingsView(server: home.server, sessions: home.sessions, opensPage: voicePage) { home.send(.settings($0)) }
    }
    .onAppear {
      guard voicePage != nil, !openedVoicePage else { return }
      openedVoicePage = true
      showsVoice = true
    }
  }
}

@Reducer
struct VoiceSettingsFeature {
  @ObservableState
  struct State: Equatable {
    /// The server calls start from; the last one used when nil.
    var server: OpenCodeServer?
    var sessions: [OpenCodeSession] = []
    @Shared(.serverVoiceSupportByServer) var serverVoiceSupportByServer: [String: ServerVoiceSupport]
    @Shared(.savedServer) var savedServer: OpenCodeServer?
    @Shared(.savedServers) var savedServers
    @Shared(.cachedHomeSnapshots) var cachedHomeSnapshots: [String: CachedHomeSnapshot]
    @Shared(.experimental(.voiceSessionDelegator)) var voiceSessionDelegatorExperiment = false
    @Shared(.voiceDelegatorChoice) var voiceDelegatorChoice = .builtIn
    @Shared(.serverVoiceProvider) var serverVoiceProvider = .openAI
    @Shared(.voiceServerChoice) var voiceServer
    /// Each saved server's voice models, the connected one's too, by `persistenceID`, as it last answered.
    @Shared(.voiceModelsByServer) var voiceModelsByServer: [String: ServerVoiceModelsAnswer]
    @Shared(.voiceModeEnabled) var voiceModeEnabled = false
    @Shared(.voiceEngine) var voiceEngine = .gptLive
    @Shared(.callVoice) var callVoice = .default
    @Shared(.raiseToTalk) var raiseToTalk = false
    @Shared(.callSoundPack) var callSoundPack
    @Shared(.openAIAPIKey) var openAIAPIKey: String?
    @Shared(.xaiAPIKey) var xaiAPIKey: String?
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    var isEditingKey = false
    var revealsKey = false
    var isCheckingKey = false
    var keyVerificationError: String?
    var previewingVoice: CallVoice?
    var previewError: String?
    init(server: OpenCodeServer? = nil, sessions: [OpenCodeSession] = []) {
      self.server = server
      self.sessions = sessions
    }

    var activeProvider: VoiceProvider {
      voiceEngine.provider
    }

    /// The model alone while Voice Provider names who runs it.
    var modelRowValue: String {
      showsProviderRow ? voiceEngine.title : voiceEngine.providerModelTitle
    }

    /// The Voice Provider row stands in for the key row. Grok always uses
    /// this iPhone's xAI key, so it keeps its key row.
    var showsProviderRow: Bool { voiceEngine != .grok }

    var serverVoiceSupport: ServerVoiceSupport {
      broker.support(in: serverVoiceSupportByServer)
    }

    var route: VoiceRoute {
      broker.route(
        engine: voiceEngine, support: serverVoiceSupport, hasOpenAIKey: hasOpenAIKey,
        hasXAIKey: !(xaiAPIKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      )
    }

    var keyRowTitle: String {
      keySource.rowTitle
    }

    var activeAPIKey: String {
      (voiceEngine.apiKey(openAI: openAIAPIKey, xAI: xaiAPIKey) ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isActiveKeyVerified: Bool {
      voiceEngine.hasVerifiedAPIKey(
        openAI: openAIAPIKey,
        xAI: xaiAPIKey,
        verifiedFingerprint: verifiedKeyFingerprint
      )
    }

    var keyStatus: VoiceKeyStatus {
      if case let .server(providerName) = keySource {
        return .onServer(providerName: providerName)
      }
      if keySource == .openCode { return .onServer(providerName: "OpenCode") }
      guard !activeAPIKey.isEmpty else { return .missing }
      if isCheckingKey { return .checking }
      if let keyVerificationError { return .invalid(keyVerificationError) }
      if isActiveKeyVerified { return .verified }
      return .saved
    }

    var keyBadgeTitle: String {
      keyStatus.badgeTitle
    }

    var canPreviewVoices: Bool {
      !activeAPIKey.isEmpty
    }

    var previewDisabledHint: String? {
      canPreviewVoices ? nil : "Add your \(activeProvider.name) key to preview voices"
    }
  }

  @CasePathable
  enum Action: Equatable {
    case task
    case voiceModeEnabledChanged(Bool)
    case voiceEngineChanged(VoiceEngine)
    case routeChanged
    case keyRowTapped
    case apiKeyEdited(String)
    case toggleRevealKeyTapped
    case verifyKeyTapped
    case keyVerificationFinished(key: String, model: String, Result<String, RealtimePreflightError>)
    case callVoiceSelected(CallVoice)
    case previewVoiceTapped(CallVoice)
    case voicePreviewFinished(CallVoice)
    case voicePreviewFailed(CallVoice)
    case voicePickerDisappeared
    case raiseToTalkChanged(Bool)
    case callSoundPackSelected(VoiceCallSoundPack)
    case providerPageAppeared
    case voiceModelsLoaded(serverID: String, asked: Int, ServerVoiceModelsAnswer)
    case voiceDelegatorChoiceChanged(VoiceDelegatorChoice)
    case delegatorPageAppeared
    case delegatorSessionsLoaded([OpenCodeSession])
  }

  nonisolated enum CancelID: Hashable, Sendable {
    case verifyKey
    case voicePreview
    case voiceModels(serverID: String)
    case delegatorSessions
  }

  @Dependency(\.continuousClock) private var clock
  @Dependency(\.realtimePreflight) private var realtimePreflight
  @Dependency(\.voicePreview) private var voicePreview
  @Dependency(\.serverVoice) var serverVoice
  @Dependency(\.openCodeClient) private var openCodeClient

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .task:
        let voiceServers = checkVoiceServers([state.connectedServer].compactMap { $0 })
        guard state.voiceModeEnabled, state.keySource.isPhoneKey else { return voiceServers }
        return .merge(voiceServers, verifyCurrentKey(state: &state, debounce: true))

      case let .voiceModeEnabledChanged(on):
        if state.voiceModeEnabled != on {
          state.$voiceModeEnabled.withLock { $0 = on }
        }
        if !on {
          state.isEditingKey = false
          state.revealsKey = false
          state.isCheckingKey = false
          state.keyVerificationError = nil
          return .merge(
            .cancel(id: CancelID.verifyKey),
            stopPreview(&state)
          )
        }
        guard state.keySource.isPhoneKey else { return .none }
        return verifyCurrentKey(state: &state, debounce: true)

      case let .voiceEngineChanged(engine):
        @Shared(.voiceEngineMigratedToGPTLive) var migrated = false
        if !migrated {
          $migrated.withLock { $0 = true }
        }
        let previousProvider = state.activeProvider
        if state.voiceEngine != engine {
          state.$voiceEngine.withLock { $0 = engine }
        }
        if previousProvider != engine.provider {
          state.revealsKey = false
        }
        state.isCheckingKey = false
        state.keyVerificationError = nil
        state.previewError = nil
        let stopEffect = stopPreview(&state)
        guard state.voiceModeEnabled, state.keySource.isPhoneKey else {
          return .merge(.cancel(id: CancelID.verifyKey), stopEffect)
        }
        return .merge(stopEffect, verifyCurrentKey(state: &state, debounce: true))

      case .routeChanged:
        if !state.keySource.isPhoneKey {
          state.isEditingKey = false
          state.revealsKey = false
          state.isCheckingKey = false
          state.keyVerificationError = nil
          return .cancel(id: CancelID.verifyKey)
        }
        return .none

      case .keyRowTapped:
        guard state.keySource.isPhoneKey else { return .none }
        state.isEditingKey.toggle()
        if !state.isEditingKey {
          state.revealsKey = false
        }
        return .none

      case let .apiKeyEdited(rawValue):
        // The selected model's provider: Your OpenAI Account edits it while a server takes calls too.
        let provider = state.activeProvider
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = trimmed.isEmpty ? nil : trimmed
        switch provider {
        case .openAI:
          if state.openAIAPIKey != saved {
            state.$openAIAPIKey.withLock { $0 = saved }
          }
        case .xAI:
          if state.xaiAPIKey != saved {
            state.$xaiAPIKey.withLock { $0 = saved }
          }
        }
        state.isCheckingKey = false
        state.keyVerificationError = nil
        state.previewError = nil
        if saved == nil {
          return .merge(
            .cancel(id: CancelID.verifyKey),
            stopPreview(&state)
          )
        }
        guard state.voiceModeEnabled else { return .cancel(id: CancelID.verifyKey) }
        return verifyCurrentKey(state: &state, debounce: true)

      case .toggleRevealKeyTapped:
        state.revealsKey.toggle()
        return .none

      case .verifyKeyTapped:
        guard !state.activeAPIKey.isEmpty, !state.isCheckingKey else {
          return .none
        }
        return verifyCurrentKey(state: &state, debounce: false)

      case let .keyVerificationFinished(key, model, result):
        guard state.activeAPIKey == key, state.voiceEngine.modelID == model else {
          return .none
        }
        state.isCheckingKey = false
        switch result {
        case let .success(fingerprint):
          state.keyVerificationError = nil
          if state.verifiedKeyFingerprint != fingerprint {
            state.$verifiedKeyFingerprint.withLock { $0 = fingerprint }
          }
        case let .failure(error):
          state.keyVerificationError = error.localizedDescription
        }
        return .none

      case let .callVoiceSelected(voice):
        guard state.callVoice != voice else { return .none }
        state.$callVoice.withLock { $0 = voice }
        return .none

      case let .previewVoiceTapped(voice):
        guard state.canPreviewVoices else { return .none }
        if state.previewingVoice == voice {
          return stopPreview(&state)
        }
        state.previewingVoice = voice
        state.previewError = nil
        let provider = state.activeProvider
        let apiKey = state.activeAPIKey
        return .run { send in
          do {
            try await voicePreview.play(voice, provider, apiKey)
            await send(.voicePreviewFinished(voice))
          } catch is CancellationError {
            return
          } catch {
            guard !Task.isCancelled else { return }
            await send(.voicePreviewFailed(voice))
          }
        }
        .cancellable(id: CancelID.voicePreview, cancelInFlight: true)

      case let .voicePreviewFinished(voice):
        if state.previewingVoice == voice {
          state.previewingVoice = nil
        }
        return .none

      case let .voicePreviewFailed(voice):
        if state.previewingVoice == voice {
          state.previewingVoice = nil
        }
        state.previewError = VoicePreviewError.failed.localizedDescription
        return .none

      case .voicePickerDisappeared:
        state.previewError = nil
        return stopPreview(&state)

      case let .raiseToTalkChanged(on):
        guard state.raiseToTalk != on else { return .none }
        state.$raiseToTalk.withLock { $0 = on }
        return .none

      case let .callSoundPackSelected(pack):
        guard state.callSoundPack != pack else { return .none }
        state.$callSoundPack.withLock { $0 = pack }
        return .none

      case .providerPageAppeared:
        return checkVoiceServers(state.otherSavedServers)

      case let .voiceModelsLoaded(serverID, epoch, answer):
        VoiceModelsCache.record(answer, serverID: serverID, asked: epoch)
        return .none

      case let .voiceDelegatorChoiceChanged(choice):
        guard state.voiceDelegatorChoice != choice else { return .none }
        state.$voiceDelegatorChoice.withLock { $0 = choice }
        return .none

      case .delegatorPageAppeared:
        guard let server = state.connectedServer else { return .none }
        return .run { [openCodeClient] send in
          guard let snapshot = try? await openCodeClient.homeSnapshot(server), !Task.isCancelled else { return }
          await send(.delegatorSessionsLoaded(snapshot.sessions))
        }
        .cancellable(id: CancelID.delegatorSessions, cancelInFlight: true)

      case let .delegatorSessionsLoaded(sessions):
        state.sessions = sessions
        return .none
      }
    }
  }

  private func stopPreview(_ state: inout State) -> Effect<Action> {
    guard state.previewingVoice != nil else { return .none }
    state.previewingVoice = nil
    return .merge(
      .cancel(id: CancelID.voicePreview),
      .run { _ in
        await voicePreview.stop()
      }
    )
  }

  private func verifyCurrentKey(state: inout State, debounce: Bool) -> Effect<Action> {
    let key = state.activeAPIKey
    let model = state.voiceEngine.modelID
    guard !key.isEmpty else {
      state.isCheckingKey = false
      state.keyVerificationError = nil
      return .cancel(id: CancelID.verifyKey)
    }
    let fingerprint = VoiceKeyFingerprint.make(key: key, model: model)
    if debounce, state.verifiedKeyFingerprint == fingerprint {
      state.isCheckingKey = false
      state.keyVerificationError = nil
      return .cancel(id: CancelID.verifyKey)
    }
    state.isCheckingKey = !debounce
    state.keyVerificationError = nil
    return .run { send in
      do {
        if debounce {
          try await clock.sleep(for: .milliseconds(800))
        }
        try Task.checkCancellation()
        try await realtimePreflight.verify(key, model)
        await send(.keyVerificationFinished(key: key, model: model, .success(fingerprint)))
      } catch is CancellationError {
        return
      } catch let preflightError as RealtimePreflightError {
        guard !Task.isCancelled else { return }
        await send(.keyVerificationFinished(key: key, model: model, .failure(preflightError)))
      } catch {
        guard !Task.isCancelled else { return }
        await send(.keyVerificationFinished(
          key: key,
          model: model,
          .failure(.service(error.localizedDescription))
        ))
      }
    }
    .cancellable(id: CancelID.verifyKey, cancelInFlight: true)
  }
}

/// Voice: its own page, with the call's dot scope at rest above the switch,
/// model, provider key, voice, and options.
struct VoiceSettingsView: View {
  var server: OpenCodeServer? = nil
  var sessions: [OpenCodeSession] = []
  /// The page under Voice a failed call's card opens.
  var opensPage: VoiceSettingsPage? = nil
  var send: (HomeFeature.SettingsAction) -> Void = { _ in }

  var body: some View {
    AdvancedSettingsView(server: server, sessions: sessions, opensPage: opensPage, send: send)
      .navigationTitle("Voice")
      .screenName("Settings › Voice")
  }
}

/// The Voice page's content:
/// 1. Enable Voice
/// 2. The Voice Provider row (`VoiceProviderSettingsRow`) and Model; for
///    Grok, Model (provider plus model) and its xAI Key row. Then Voice
/// 3. Options: Raise to Talk and Call History
struct AdvancedSettingsView: View {
  var send: (HomeFeature.SettingsAction) -> Void = { _ in }
  /// A failed call's card: the Voice Provider page, or Your OpenAI Account
  /// under it, pushed on arrival.
  var opensPage: VoiceSettingsPage?
  /// What the page's store is first made with.
  private let server: OpenCodeServer?
  private let sessions: [OpenCodeSession]
  @State private var showsProvider = false
  @State private var openedPage = false
  @Environment(\.raiseToEar) private var raiseToEar
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @State private var storeSlot = MadeOnce<StoreOf<VoiceSettingsFeature>>()

  init(
    server: OpenCodeServer? = nil,
    sessions: [OpenCodeSession] = [],
    opensPage: VoiceSettingsPage? = nil,
    send: @escaping (HomeFeature.SettingsAction) -> Void = { _ in }
  ) {
    self.send = send
    self.opensPage = opensPage
    self.server = server
    self.sessions = sessions
  }

  /// Made once for the page's lifetime: this `init` runs on every render of
  /// the page above, and a store built here opened its shared keys each time.
  private var store: StoreOf<VoiceSettingsFeature> {
    storeSlot.make {
      Store(initialState: VoiceSettingsFeature.State(server: server, sessions: sessions)) {
        VoiceSettingsFeature()
      }
    }
  }

  private var showsRaiseToTalk: Bool {
#if DEBUG
    if ProcessInfo.processInfo.environment["OPENCODE_LAB_RAISE_TO_TALK_SUPPORTED"] == "1" {
      return true
    }
#endif
    return raiseToEar.isSupported()
  }

  var body: some View {
    List {
      scopeSection
      enableSection
      if store.voiceModeEnabled {
        configurationSection
      }
      optionsSection
    }
    .listSectionSpacing(.compact)
    .navigationBarTitleDisplayMode(.inline)
    .task {
      store.send(.task)
    }
    // The server that brokers calls, asked again when it changes.
    .task(id: store.broker.server?.persistenceID) {
      guard store.broker.server != nil else { return }
      send(.checkServerVoiceSupport)
    }
    .onChange(of: store.keySource) { _, _ in
      store.send(.routeChanged)
    }
    .navigationDestination(isPresented: $showsProvider) {
      VoiceProviderDetailPage(store: store, send: send, opensAccount: opensPage == .account)
    }
    .onAppear {
      guard !openedPage, store.showsProviderRow, opensPage == .provider || opensPage == .account else { return }
      openedPage = true
      showsProvider = true
    }
  }

  private var scopeSection: some View {
    Section {
      DotScopeView(mode: .preview(active: store.voiceModeEnabled))
        .frame(height: 96)
        .animation(Motion.swap.animation(reduceMotion: reducedMotion), value: store.voiceModeEnabled)
        .clipShape(.rect(cornerRadius: 22, style: .continuous))
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .accessibilityHidden(true)
    }
  }

  private var enableSection: some View {
    Section {
      Toggle(
        "Enable Voice",
        isOn: Binding(
          get: { store.voiceModeEnabled },
          set: {
            store.send(.voiceModeEnabledChanged($0))
            send(.voiceModeEnabledChanged($0))
          }
        )
      )
      .accessibilityIdentifier("voice-enable-toggle")
    } footer: {
      if !store.voiceModeEnabled {
        Text(voiceFooterText)
      }
    }
  }

  private var configurationSection: some View {
    Section {
      if store.showsProviderRow {
        VoiceProviderSettingsRow(store: store, send: send)
      }
      if store.route != .server(.geminiLive) {
        modelRow
      }
      if !store.showsProviderRow {
        keyRow
#if !APP_STORE
        if store.isEditingKey, store.keySource.isPhoneKey {
          // The key, revealed or about to be, out of every screenshot.
          VoiceKeyEditor(store: store, send: send).hidesFromScreenshots()
        }
#endif
      }
      voicePickerRow
      if store.showsDelegatorRow {
        VoiceDelegatorSettingsRow(store: store, send: send)
      }
    } footer: {
      Text(voiceFooterText)
    }
  }

  private var optionsSection: some View {
    Section {
      if store.voiceModeEnabled, showsRaiseToTalk {
        Toggle(
          "Raise to Talk",
          isOn: Binding(
            get: { store.raiseToTalk },
            set: {
              store.send(.raiseToTalkChanged($0))
              send(.raiseToTalkChanged($0))
            }
          )
        )
        .accessibilityHint("Raise your iPhone to your ear on a session to start a call through the earpiece")
        .accessibilityIdentifier("voice-raise-to-talk")
      }
      if store.voiceModeEnabled {
        Picker(
          "Call Sounds",
          selection: Binding(get: { store.callSoundPack }, set: { store.send(.callSoundPackSelected($0)) })
        ) {
          ForEach(VoiceCallSoundPack.allCases) { pack in
            Text(pack.title).tag(pack)
          }
        }
        .accessibilityIdentifier("voice-call-sounds")
      }
      NavigationLink {
        VoiceCallLogList()
      } label: {
        Text("Call History")
      }
      .accessibilityIdentifier("diagnostics-history")
    }
  }

  private var voiceFooterText: String { store.keySource.footer }

  private var modelRow: some View {
    Menu {
      ForEach(VoiceProvider.callable) { provider in
        Section(provider.name) {
          Picker(
            provider.name,
            selection: Binding(
              get: { store.voiceEngine },
              set: {
                store.send(.voiceEngineChanged($0))
                send(.voiceEngineChanged($0))
              }
            )
          ) {
            ForEach(provider.engines) { engine in
              Text(engine.title).tag(engine)
            }
          }
        }
      }
    } label: {
      Group {
        if dynamicTypeSize.isAccessibilitySize {
          VStack(alignment: .leading, spacing: 2) {
            Text("Model")
              .foregroundStyle(.primary)
            HStack(spacing: 5) {
              Text(store.modelRowValue)
                .foregroundStyle(.secondary)
              Image(systemName: "chevron.up.chevron.down")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            }
          }
        } else {
          HStack(spacing: 8) {
            Text("Model")
              .foregroundStyle(.primary)
            Spacer(minLength: 8)
            Text(store.modelRowValue)
              .foregroundStyle(.secondary)
              .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.tertiary)
              .accessibilityHidden(true)
          }
        }
      }
      .frame(minHeight: 28)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
    .accessibilityLabel("Voice Model")
    .accessibilityValue(store.modelRowValue)
    .accessibilityIdentifier("voice-model-picker")
  }

  @ViewBuilder
  private var keyRow: some View {
    if store.keySource.isPhoneKey {
      Button {
        withAnimation(Motion.layout.animation(reduceMotion: reducedMotion)) {
          store.send(.keyRowTapped)
        }
      } label: {
        Group {
          if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
              Text(store.keyRowTitle)
                .foregroundStyle(.primary)
              keyStatusAccessory
            }
          } else {
            HStack(spacing: 8) {
              Text(store.keyRowTitle)
                .foregroundStyle(.primary)
              Spacer(minLength: 8)
              keyStatusAccessory
            }
          }
        }
        .frame(minHeight: 28)
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityElement(children: .combine)
      .accessibilityLabel(store.keyRowTitle)
      .accessibilityValue(store.keyBadgeTitle)
      .accessibilityHint("Tap to edit your \(store.activeProvider.name) API key")
      .accessibilityIdentifier("voice-key-row")
    } else {
      LabeledContent(store.keyRowTitle, value: store.keyBadgeTitle)
        .accessibilityIdentifier("voice-key-row")
    }
  }

  private var keyStatusAccessory: some View {
    HStack(spacing: 6) {
      switch store.keyStatus {
      case .verified:
        Image(systemName: "checkmark.circle.fill")
          .font(.subheadline)
          .foregroundStyle(.green)
          .accessibilityHidden(true)
        Text("Verified")
          .foregroundStyle(.secondary)
      case .checking:
        ProgressView()
          .controlSize(.small)
        Text("Checking…")
          .foregroundStyle(.secondary)
      case .saved:
        Text("Saved")
          .foregroundStyle(.secondary)
      case .invalid:
        Image(systemName: "exclamationmark.circle.fill")
          .font(.subheadline)
          .foregroundStyle(.orange)
          .accessibilityHidden(true)
        Text("Saved")
          .foregroundStyle(.secondary)
      case .missing:
        Text("Missing")
          .foregroundStyle(.secondary)
      case let .onServer(providerName):
        Text(providerName)
          .foregroundStyle(.secondary)
      }
      Image(systemName: "chevron.right")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.tertiary)
        .rotationEffect(.degrees(store.isEditingKey ? 90 : 0))
        .accessibilityHidden(true)
    }
  }

  private var voicePickerRow: some View {
    NavigationLink {
      CallVoicePicker(store: store, send: send)
    } label: {
      LabeledContent("Voice", value: CallVoicePicker.rowValue(store.callVoice, engine: store.voiceEngine))
    }
    .accessibilityIdentifier("voice-picker-row")
  }
}

/// Settings → Voice → Voice: the voices the selected model offers, each with a
/// preview button that speaks a short cached TTS sample.
struct CallVoicePicker: View {
  @Bindable var store: StoreOf<VoiceSettingsFeature>
  var send: (HomeFeature.SettingsAction) -> Void = { _ in }

  init(
    store: StoreOf<VoiceSettingsFeature>,
    send: @escaping (HomeFeature.SettingsAction) -> Void = { _ in }
  ) {
    self.store = store
    self.send = send
  }

  /// The row's value: the voice calls will use, and the saved one when the
  /// model doesn't offer it. Another provider's voice is never offered, so
  /// it goes unmentioned.
  static func rowValue(_ saved: CallVoice, engine: VoiceEngine) -> String {
    let voice = saved.resolved(for: engine)
    return isMissing(saved, on: engine) ? "\(voice.title) · \(saved.title) unavailable" : voice.title
  }

  /// A saved voice from the engine's own provider that the engine lacks.
  static func isMissing(_ saved: CallVoice, on engine: VoiceEngine) -> Bool {
    saved.provider == engine.provider && !saved.isSupported(by: engine)
  }

  var body: some View {
    let engine = store.voiceEngine
    let selected = store.callVoice.resolved(for: engine)
    List {
      if let previewError = store.previewError {
        Section {
          Label(previewError, systemImage: "exclamationmark.circle.fill")
            .font(.subheadline)
            .foregroundStyle(.red)
            .accessibilityIdentifier("voice-preview-error")
        }
      }
      Section {
        ForEach(CallVoice.supported(by: engine)) { voice in
          voiceRow(voice, isSelected: voice == selected)
        }
      } footer: {
        Text(footerText(selected: selected, engine: engine))
      }
    }
    .listSectionSpacing(.compact)
    .navigationTitle("Voice")
    .navigationBarTitleDisplayMode(.inline)
    .onDisappear {
      store.send(.voicePickerDisappeared)
    }
  }

  private func voiceRow(_ voice: CallVoice, isSelected: Bool) -> some View {
    let isPlaying = store.previewingVoice == voice
    return HStack(spacing: 8) {
      Button {
        store.send(.callVoiceSelected(voice))
        send(.callVoiceChanged(voice))
      } label: {
        HStack(spacing: 10) {
          VStack(alignment: .leading, spacing: 2) {
            Text(voice.title)
              .foregroundStyle(Color.primary)
            if let accent = voice.accent {
              Text(accent)
                .font(.footnote)
                .foregroundStyle(Color.secondary)
            }
          }
          Spacer(minLength: 4)
          Image(systemName: "checkmark")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.accentColor)
            .opacity(isSelected ? 1 : 0)
            .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier("call-voice-\(voice.rawValue)")
      .accessibilityAddTraits(isSelected ? .isSelected : [])

#if !APP_STORE
      // Previews speak through the phone's own key, which the App Store build doesn't keep.
      Button {
        store.send(.previewVoiceTapped(voice))
      } label: {
        ZStack {
          Circle()
            .fill(isPlaying ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.06))
            .frame(width: 28, height: 28)
          Image(systemName: isPlaying ? "stop.fill" : "play.fill")
            .font(.system(size: 10.5, weight: .bold))
            .offset(x: isPlaying ? 0 : 0.75)
            .foregroundStyle(
              isPlaying
                ? Color.accentColor
                : store.canPreviewVoices ? Color.secondary : Color.secondary.opacity(0.38)
            )
        }
        .frame(width: 44, height: 44)
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .disabled(!store.canPreviewVoices)
      .padding(.vertical, -8)
      .padding(.trailing, -8)
      .accessibilityLabel(isPlaying ? "Stop \(voice.title) preview" : "Preview \(voice.title)")
      .accessibilityValue(isPlaying ? "Playing" : "")
      .accessibilityHint(store.previewDisabledHint ?? "")
      .accessibilityIdentifier("voice-preview-\(voice.rawValue)")
#endif
    }
  }

  private func footerText(selected: CallVoice, engine: VoiceEngine) -> String {
#if APP_STORE
    let canPreview = true
#else
    let canPreview = store.canPreviewVoices
#endif
    if !canPreview {
      return "Add your \(store.activeProvider.name) key in Voice settings to preview voices."
    }
    if Self.isMissing(store.callVoice, on: engine) {
      return "\(store.callVoice.title) isn’t available on \(engine.title), so calls use \(selected.title). Applies to your next call."
    }
    return "Applies to your next call."
  }
}

/// The verified-key check's fingerprint: Settings records it, and a call
/// skips its preflight when the key and model still match.
nonisolated enum VoiceKeyFingerprint {
  static func make(key: String, model: String) -> String {
    SHA256.hash(data: Data("\(model):\(key)".utf8)).map { String(format: "%02x", $0) }.joined()
  }
}

/// What's running: the version derived from git history, the build number,
/// and the commit, stamped in at build time ("Version 0.2.3 (226) · ec7d822").
nonisolated struct AppVersion: Equatable, Sendable {
  var version: String
  var build: String
  var commit: String?

  static let current = AppVersion(info: Bundle.main.infoDictionary ?? [:])
  /// The App Store build shows the version the App Store lists (`appStoreVersion`).
#if APP_STORE
  static let showsStoreVersion = true
#else
  static let showsStoreVersion = false
#endif

  init(version: String, build: String, commit: String?) {
    self.version = version
    self.build = build
    self.commit = commit
  }

  init(info: [String: Any]) {
    // The per-commit version; the App Store version only as a fallback.
    version = (Self.showsStoreVersion ? nil : info["OpenCodeVersion"] as? String)
      ?? info["CFBundleShortVersionString"] as? String ?? "?"
    build = info["CFBundleVersion"] as? String ?? "?"
    commit = (info["OpenCodeCommit"] as? String).flatMap { $0.isEmpty ? nil : $0 }
  }

  var label: String {
    "Version \(version) (\(build))" + (commit.map { " · \($0)" } ?? "")
  }
}
