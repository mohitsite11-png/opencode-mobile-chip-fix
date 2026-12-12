import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Settings › Experimental › All Experiments (p217).
@MainActor
struct AllExperimentsTests {
  private let server = OpenCodeServer(url: "https://example.test", username: "", password: "")

  private func withDefaults(_ name: String, _ body: (UserDefaults) async -> Void) async {
    let suite = "all-experiments-\(name)-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    await withDependencies { $0.defaultAppStorage = defaults } operation: { await body(defaults) }
  }

  private func store(_ log: LockIsolated<[String]>) -> TestStoreOf<HomeSettingsFeature> {
    let store = TestStore(initialState: HomeSettingsFeature.State(server: server, isSidebarShown: Shared(value: false))) {
      HomeSettingsFeature()
    } withDependencies: {
      $0.soundEffects = .recording(log)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  private func settle(_ store: TestStoreOf<HomeSettingsFeature>) async {
    await store.finish()
    await store.skipReceivedActions(strict: false)
  }

  private func on(_ feature: ExperimentalFeature) -> Bool { Shared(.experimental(feature)).wrappedValue }

  /// On turns on every experiment in the pane, except the ones that ask for
  /// a permission or share data, and runs what each switch does.
  @Test func onTurnsOnEveryExperimentThatJoinsAll() async {
    await withDefaults("on") { defaults in
      defaults.set(true, forKey: "experimental-all-skip-inbox-sidebar")
      let log = LockIsolated<[String]>([])
      let store = store(log)
      await store.send(.allExperimentsChanged(true))
      await settle(store)
      for feature in ExperimentalGroup.allCases.flatMap(\.features) {
        let expected = ![ExperimentalFeature.agentSelection, .backgroundCallIntent, .shareScreenWithAgents, .inboxSidebar].contains(feature)
        #expect(on(feature) == expected, "\(feature)")
      }
      #expect(!ExperimentalFeature.agentSelection.joinsAll, "the agent chip is only for those who ask for it")
      #expect(!ExperimentalFeature.backgroundCallIntent.joinsAll)
      #expect(!ExperimentalFeature.shareScreenWithAgents.joinsAll)
      #expect(!ExperimentalFeature.welcomePreview.joinsAll, "switches outside the pane aren't in it")
      #expect(!on(.welcomePreview))
      #expect(log.value == ["sound.prepare"], "Sound Effects preloads as All turns it on")
      #expect(Shared(.allExperiments).wrappedValue)
    }
  }

  /// While it's on, one experiment can still be switched off, and stays off
  /// the next time All turns on.
  @Test func aSwitchTurnedOffWhileAllIsOnIsSkipped() async {
    await withDefaults("skip") { defaults in
      let store = store(LockIsolated([]))
      await store.send(.allExperimentsChanged(true))
      await settle(store)
      await store.send(.experimentalFeatureChanged(.inboxSidebar, false))
      #expect(!on(.inboxSidebar))
      #expect(defaults.bool(forKey: "experimental-all-skip-inbox-sidebar"))
      await store.send(.allExperimentsChanged(false))
      await store.send(.allExperimentsChanged(true))
      await settle(store)
      #expect(!on(.inboxSidebar), "skipped stays off")
      #expect(on(.sessionLiveActivity))
      await store.send(.experimentalFeatureChanged(.inboxSidebar, true))
      #expect(!defaults.bool(forKey: "experimental-all-skip-inbox-sidebar"), "switching it back on unskips it")
      await settle(store)
    }
  }

  /// Off puts back each switch as it was before, and runs what the
  /// switches that change do.
  @Test func offRestoresEachEarlierSwitch() async {
    await withDefaults("off") { defaults in
      defaults.set(true, forKey: "experimental-hide-models")
      defaults.set(true, forKey: "experimental-sound-effects")
      defaults.set(true, forKey: "experimental-background-call-intent")
      let log = LockIsolated<[String]>([])
      let store = store(log)
      await store.send(.allExperimentsChanged(true))
      await settle(store)
      await store.send(.experimentalFeatureChanged(.soundEffects, false))
      await store.send(.allExperimentsChanged(false))
      await settle(store)
      for feature in ExperimentalGroup.allCases.flatMap(\.features) {
        let expected = [ExperimentalFeature.hideModels, .soundEffects, .backgroundCallIntent].contains(feature)
        #expect(on(feature) == expected, "\(feature)")
      }
      #expect(log.value == ["sound.prepare"], "back on as before, preloaded again")
      #expect(defaults.object(forKey: "experimental-all-saved-hide-models") == nil, "nothing saved while it's off")
      #expect(defaults.bool(forKey: "experimental-all-skip-sound-effects"), "the skip is kept for next time")
    }
  }

  /// An experiment that arrives while All is on (nothing saved for it)
  /// starts on at launch, unless it was skipped, and goes back off with All.
  @Test func aNewExperimentStartsOnWhileAllIsOn() async {
    await withDefaults("new") { defaults in
      defaults.set(true, forKey: "experimental-all")
      for feature in ExperimentalFeature.joiningAll where feature != .inAppBrowser && feature != .inboxSidebar {
        defaults.set(true, forKey: "experimental-\(feature.rawValue)")
        defaults.set(false, forKey: "experimental-all-saved-\(feature.rawValue)")
      }
      defaults.set(true, forKey: "experimental-all-skip-inbox-sidebar")
      ExperimentalFeature.adoptNewExperimentsIntoAll()
      #expect(on(.inAppBrowser))
      #expect(!on(.inboxSidebar), "skipped before, still off")
      #expect(defaults.object(forKey: "experimental-all-saved-in-app-browser") as? Bool == false)
      ExperimentalFeature.adoptNewExperimentsIntoAll()
      #expect(on(.inAppBrowser))

      let store = store(LockIsolated([]))
      await store.send(.allExperimentsChanged(false))
      await settle(store)
      #expect(!on(.inAppBrowser))
    }
  }

  /// Agent Selection isn't part of All: switching All on or off, and
  /// launch while it's on, leave the agent chip as the person set it.
  @Test(arguments: [false, true])
  func allLeavesAgentSelectionAlone(agentOn: Bool) async {
    await withDefaults("agent-\(agentOn)") { defaults in
      defaults.set(agentOn, forKey: "experimental-agent-selection")
      let store = store(LockIsolated([]))
      await store.send(.allExperimentsChanged(true))
      await settle(store)
      #expect(on(.agentSelection) == agentOn)
      #expect(on(.hideModels), "the rest of the Composer group still joins")
      ExperimentalFeature.adoptNewExperimentsIntoAll()
      #expect(on(.agentSelection) == agentOn)
      #expect(defaults.object(forKey: "experimental-all-saved-agent-selection") == nil, "nothing saved for it")
      await store.send(.experimentalFeatureChanged(.agentSelection, !agentOn))
      #expect(defaults.object(forKey: "experimental-all-skip-agent-selection") == nil, "flipping it isn't a skip")
      await store.send(.allExperimentsChanged(false))
      await settle(store)
      #expect(on(.agentSelection) == !agentOn, "All turning off keeps the person's choice")
    }
  }

  /// With All off, launch changes nothing.
  @Test func launchLeavesSwitchesAloneWhileAllIsOff() async {
    await withDefaults("launch-off") { defaults in
      ExperimentalFeature.adoptNewExperimentsIntoAll()
      #expect(ExperimentalFeature.allCases.allSatisfy { !on($0) })
      #expect(defaults.dictionaryRepresentation().keys.allSatisfy { !$0.hasPrefix("experimental-all-saved-") })
    }
  }

  /// All switching Session Live Activity off ends the activity, as the
  /// switch itself does.
  @Test func allSwitchingTheLiveActivityOffEndsIt() async {
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    state.sessionActivity = SessionLiveActivity.Tracked(
      attributes: SessionActivityAttributes(serverKey: "s", sessionID: "ses_1"),
      content: .init(title: "Run", phase: .working, startedAt: Date(timeIntervalSince1970: 0))
    )
    let pushes = LockIsolated<[SessionActivityAttributes.ContentState?]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    await store.send(.settings(.experimentalFeatureApplied(.sessionLiveActivity, false))) {
      $0.sessionActivity = nil
    }
    await store.finish()
    #expect(pushes.value == [nil])
  }
}
