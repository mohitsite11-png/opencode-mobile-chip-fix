import ComposableArchitecture
import Foundation

/// Preferences saved by earlier builds, moved once as the app starts (`.task`).
extension AppFeature {
  func migrateSettingsIfNeeded(savedServers: [OpenCodeServer]) {
    recordInstallHistory(savedServers: savedServers)
    migrateVoiceEngineIfNeeded()
    ExperimentalFeature.removeRetiredSwitches(in: defaultAppStorage)
    removeAgentSelectionFromAllIfNeeded()
    ExperimentalFeature.adoptNewExperimentsIntoAll()
    removeRetiredOrbStyles()
    removeConsoleSignInIfNeeded()
#if APP_STORE
    leavePhoneKeyCalls()
#endif
  }

#if APP_STORE
  /// The App Store build calls only through a server: Grok (the phone's xAI
  /// key) becomes GPT-Live, and a This iPhone pick chooses automatically.
  private func leavePhoneKeyCalls() {
    @Shared(.voiceEngine) var voiceEngine = .gptLive
    if voiceEngine == .grok { $voiceEngine.withLock { $0 = .gptLive } }
    @Shared(.voiceServerChoice) var voiceServer
    if voiceServer == .phone { $voiceServer.withLock { $0 = .automatic } }
  }
#endif

  /// The voice orb is Wisp's alone: the old style pick and saved presets go.
  private func removeRetiredOrbStyles() {
    defaultAppStorage.removeObject(forKey: Self.retiredOrbStyleKey)
    let presets = Self.retiredOrbPresetsURL
    guard FileManager.default.fileExists(atPath: presets.path) else { return }
    do {
      try FileManager.default.removeItem(at: presets)
    } catch {
      AppLog.app.error("Couldn’t remove retired orb presets: \(OpenCodeClient.logDescription(error))")
    }
  }

  /// Agent Selection left All Experiments: its chip is for those who turn it
  /// on themselves. Once, with All Experiments on, a switch All turned on
  /// goes off; one that was on before All (saved on) stays. With All off it
  /// was turned on by hand and stays too. Its saved switch and skip go
  /// either way, since All no longer reads them.
  private func removeAgentSelectionFromAllIfNeeded() {
    @Shared(.agentSelectionLeftAll) var done = false
    guard !done else { return }
    $done.withLock { $0 = true }
    let feature = ExperimentalFeature.agentSelection
    @Shared(.allExperiments) var all
    @Shared(.experimental(feature)) var enabled
    @Shared(.allExperimentsSaved(feature)) var saved
    let onBeforeAll = saved == true
    defaultAppStorage.removeObject(forKey: "experimental-all-saved-\(feature.rawValue)")
    defaultAppStorage.removeObject(forKey: "experimental-all-skip-\(feature.rawValue)")
    guard all, enabled, !onBeforeAll else { return }
    $enabled.withLock { $0 = false }
    AppLog.app.info("Turned off Agent Selection that All Experiments had turned on")
  }

  static let retiredOrbStyleKey = "living-orb-style"
  static let retiredOrbPresetsURL = URL.documentsDirectory.appending(component: "living-orb-presets.json")

  /// Records once whether this is a new install (t485). A new one starts
  /// with What’s New read: everything listed came before the person did.
  /// Anything an earlier build saved (a server, a seen entry, a one-time
  /// migration's marker) makes it an upgrade, which keeps what it hasn't
  /// read and counts as having paired. Removing servers never resets it.
  private func recordInstallHistory(savedServers: [OpenCodeServer]) {
    @Shared(.installHistory) var history
    guard history == .unrecorded else { return }
    @Shared(.whatsNewSeenIDs) var seenIDs
    @Shared(.savedServer) var savedServer
    let upgrading = !savedServers.isEmpty || savedServer != nil || !seenIDs.isEmpty
      || InstallHistory.legacyMarkers.contains { defaultAppStorage.object(forKey: $0) != nil }
    if upgrading {
      $history.withLock { $0 = .paired }
      return
    }
    $seenIDs.withLock { $0 = Set(WhatsNewEntry.all.map(\.id)) }
    $history.withLock { $0 = .fresh }
    AppLog.app.info("fresh install marked What’s New seen entries=\(WhatsNewEntry.all.count)")
  }

  /// Earlier builds signed in to OpenCode Console here for GPT-Live: that
  /// sign-in leaves the keychain once.
  private func removeConsoleSignInIfNeeded() {
    @Shared(.consoleSignInRemoved) var removed = false
    guard !removed else { return }
    $removed.withLock { $0 = true }
    @Dependency(\.keychainStorage) var keychainStorage
    keychainStorage.remove("console-account")
  }

  /// Moves saved voice engines to GPT-Live once per install: Realtime always
  /// moves (same OpenAI provider); Grok Voice moves only when the saved OpenAI
  /// key is already verified for GPT-Live, so a Grok-only or unverified setup
  /// keeps working.
  private func migrateVoiceEngineIfNeeded() {
    @Shared(.voiceEngineMigratedToGPTLive) var migrated = false
    guard !migrated else { return }
    $migrated.withLock { $0 = true }
    guard defaultAppStorage.object(forKey: "voice-engine") != nil else { return }
    @Shared(.voiceEngine) var voiceEngine = .gptLive
    @Shared(.openAIAPIKey) var openAIAPIKey: String?
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    let target = voiceEngine.migratedToGPTLive(openAI: openAIAPIKey, verifiedFingerprint: verifiedKeyFingerprint)
    guard voiceEngine != target else {
      if voiceEngine != .gptLive {
        AppLog.voice.info("Kept voice engine \(voiceEngine.rawValue) during GPT-Live migration")
      }
      return
    }
    let previous = voiceEngine
    $voiceEngine.withLock { $0 = target }
    AppLog.voice.notice("Migrated voice engine from \(previous.rawValue) to \(target.rawValue)")
  }
}

/// What this install has been through, recorded on its first launch of a
/// build that knows (t485) and kept when servers are removed.
nonisolated enum InstallHistory: String, Sendable {
  /// Not yet recorded: the first launch of this build is still starting.
  case unrecorded
  /// Started on this build and hasn't saved a computer yet.
  case fresh
  /// Has saved a computer, now or on an earlier build.
  case paired

  /// Preferences every launch of earlier builds wrote, so their presence
  /// marks an upgrade even with no server left and no entry seen.
  static let legacyMarkers = ["console-sign-in-removed", "voice-engine-migrated-to-gpt-live"]
}

extension SharedKey where Self == AppStorageKey<InstallHistory>.Default {
  static var installHistory: Self {
    Self[.appStorage("install-history"), default: .unrecorded]
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// Whether launch has taken Agent Selection out of All Experiments on
  /// this install (`removeAgentSelectionFromAllIfNeeded`).
  static var agentSelectionLeftAll: Self {
    Self[.appStorage("agent-selection-left-all"), default: false]
  }
}

/// Saved state earlier builds left that Home reads as it restores the saved
/// server, so it moves in `State.init`, before that.
extension AppFeature.State {
  mutating func migrateBeforeRestore() {
    // Builds before per-server caches kept one snapshot.
    @Shared(.legacyCachedHomeSnapshot) var legacy: CachedHomeSnapshot?
    if let legacyCache = legacy {
      if cachedHomeSnapshots[legacyCache.serverID] == nil {
        $cachedHomeSnapshots.withLock { $0[legacyCache.serverID] = legacyCache }
      }
      $legacy.withLock { $0 = nil }
    }
    @Dependency(\.defaultAppStorage) var defaults
    Self.retireNewMessagesDivider(in: defaults)
  }

  /// New Messages Divider is always on now. While it was switched off, earlier
  /// builds stopped saving seen watermarks, so the saved ones are stale and
  /// would bring read replies back under New. Cleared once, they fall back to
  /// the server's viewed time.
  static func retireNewMessagesDivider(in defaults: UserDefaults) {
    let key = "experimental-new-messages-divider"
    guard defaults.object(forKey: key) != nil else { return }
    if !defaults.bool(forKey: key) {
      @Shared(.sessionSeenWatermarks) var watermarks
      AppLog.app.notice("Cleared \(watermarks.entries.count) seen watermarks saved with the divider off")
      $watermarks.withLock { $0 = SessionSeenWatermarks() }
    }
    defaults.removeObject(forKey: key)
  }
}
