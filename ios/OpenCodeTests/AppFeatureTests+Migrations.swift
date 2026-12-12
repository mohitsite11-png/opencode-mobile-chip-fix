import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Preferences earlier builds saved, moved once as the app starts
/// (`AppFeature+Migrations.swift`).
@MainActor
extension AppFeatureTests {
  /// The OpenCode Console sign-in earlier builds kept leaves the keychain on
  /// the first launch after the update, and only then.
  @Test
  func theOldConsoleSignInLeavesTheKeychainOnce() async {
    @Shared(.consoleSignInRemoved) var signInRemoved = false
    @Shared(.voiceEngineMigratedToGPTLive) var voiceEngineMigrated = false
    let wasRemoved = signInRemoved, wasMigrated = voiceEngineMigrated
    defer {
      $signInRemoved.withLock { $0 = wasRemoved }
      $voiceEngineMigrated.withLock { $0 = wasMigrated }
    }
    $signInRemoved.withLock { $0 = false }
    $voiceEngineMigrated.withLock { $0 = true }
    let keychain = KeychainStorage.inMemory()
    keychain.set(Data(#"{"accessToken":"old"}"#.utf8), for: "console-account")
    keychain.set(Data(#""sk-phone""#.utf8), for: "openai-api-key")
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.keychainStorage = keychain
    }

    await store.send(.task)
    #expect(keychain.data(for: "console-account") == nil)
    #expect(keychain.data(for: "openai-api-key") == Data(#""sk-phone""#.utf8))

    keychain.set(Data(#"{"accessToken":"again"}"#.utf8), for: "console-account")
    await store.send(.task)
    #expect(keychain.data(for: "console-account") == Data(#"{"accessToken":"again"}"#.utf8))
  }

  /// The voice orb is Wisp's alone: a saved orb style is dropped at launch.
  @Test
  func aSavedOrbStyleIsDropped() async {
    let suite = "orb-style-migration-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("silkRibbons", forKey: AppFeature.retiredOrbStyleKey)
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.defaultAppStorage = defaults
      $0.keychainStorage = .inMemory()
    }

    await store.send(.task)
    #expect(defaults.object(forKey: AppFeature.retiredOrbStyleKey) == nil)
  }

  /// Agent Selection left All Experiments. The first launch after turns off
  /// the agent chip All turned on, and keeps one the person turned on: with
  /// All off, or on before All (saved on).
  @Test(arguments: [(true, false), (false, false), (true, true)])
  func agentSelectionLeavesAllExperiments(all: Bool, savedBeforeAll: Bool) async {
    let staysOn = !all || savedBeforeAll
    let suite = "agent-selection-left-all-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(all, forKey: "experimental-all")
    defaults.set(true, forKey: "experimental-agent-selection")
    defaults.set(true, forKey: "experimental-hide-models")
    if all {
      defaults.set(savedBeforeAll, forKey: "experimental-all-saved-agent-selection")
      defaults.set(false, forKey: "experimental-all-saved-hide-models")
    }
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.defaultAppStorage = defaults
      $0.keychainStorage = .inMemory()
    }

    await store.send(.task)
    #expect(defaults.bool(forKey: "experimental-agent-selection") == staysOn)
    #expect(defaults.bool(forKey: "experimental-all") == all, "All Experiments stays as it was")
    #expect(defaults.bool(forKey: "experimental-hide-models"), "other experiments stay on")
    #expect(defaults.object(forKey: "experimental-all-saved-agent-selection") == nil, "All no longer reads it")
    #expect(defaults.bool(forKey: "agent-selection-left-all"))
  }

  /// It runs once: turning the agent chip back on by hand while All is on
  /// keeps it on at the next launch.
  @Test
  func agentSelectionLeavesAllExperimentsOnce() async {
    let suite = "agent-selection-left-all-once-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "experimental-all")
    defaults.set(true, forKey: "experimental-agent-selection")
    defaults.set(false, forKey: "experimental-all-saved-agent-selection")
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.defaultAppStorage = defaults
      $0.keychainStorage = .inMemory()
    }

    await store.send(.task)
    #expect(!defaults.bool(forKey: "experimental-agent-selection"))

    defaults.set(true, forKey: "experimental-agent-selection")
    await store.send(.task)
    #expect(defaults.bool(forKey: "experimental-agent-selection"), "turned on deliberately, it stays")
  }

  /// With the divider off, earlier builds stopped saving seen watermarks. The
  /// first launch of this build clears them before restoring the last session,
  /// so a reply read since then doesn't come back under New; with the divider
  /// on they're current, and stay.
  @Test(arguments: [false, true])
  func retiringTheDividerClearsWatermarksSavedWithItOff(dividerWasOn: Bool) {
    let suite = "divider-retired-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let saved = OpenCodeServer(url: "https://divider.example", username: "kit", password: "secret")
    // Read up to the reply: the server's viewed time is its idle time.
    let session = OpenCodeSession(
      id: "ses_read", title: "Read", projectID: "p", directory: "/project",
      updatedAt: .now, idleMilliseconds: 2_000, viewedMilliseconds: 2_000
    )
    let key = "\(saved.persistenceID)|\(session.id)"
    let stale = SessionSeenWatermark(itemID: "msg_old", viewedMilliseconds: 1_000, acknowledgedViewedMilliseconds: 2_000)

    let app = withDependencies { $0.defaultAppStorage = defaults } operation: { () -> AppFeature.State in
      let persisted = AppFeature.State()
      persisted.$savedServer.withLock { $0 = saved }
      persisted.$cachedHomeSnapshots.withLock {
        $0[saved.persistenceID] = CachedHomeSnapshot(
          serverID: saved.persistenceID, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: [])
        )
      }
      persisted.$lastViewedSessionIDs.withLock { $0[saved.persistenceID] = session.id }
      @Shared(.sessionSeenWatermarks) var watermarks
      $watermarks.withLock { $0.set(stale, for: key) }
      defaults.set(dividerWasOn, forKey: "experimental-new-messages-divider")
      return AppFeature.State()
    }

    #expect(defaults.object(forKey: "experimental-new-messages-divider") == nil, "Retired once")
    let detail = app.home?.sessionDetail
    #expect(detail?.session?.id == session.id)
    #expect(detail?.newMessagesUnread == dividerWasOn)
    #expect((detail?.newMessagesBaseline == ["msg_old"]) == dividerWasOn)
  }
}
