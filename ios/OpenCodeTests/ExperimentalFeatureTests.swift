import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct ExperimentalFeatureTests {
  @Test func experimentsAreOffByDefaultAndPersistUnderAStableKey() {
    let defaults = UserDefaults(suiteName: "experimental-\(UUID().uuidString)")!
    withDependencies {
      $0.defaultAppStorage = defaults
    } operation: {
      #expect(ExperimentalFeatures.liveValue(.inAppBrowser) == false)
      @Shared(.experimental(.inAppBrowser)) var inAppBrowser
      #expect(inAppBrowser == false)
      $inAppBrowser.withLock { $0 = true }
      #expect(ExperimentalFeatures.liveValue(.inAppBrowser))
      #expect(defaults.bool(forKey: "experimental-in-app-browser"), "The key is the phone's saved choice: never rename it")
    }
    #expect(ExperimentalFeatures.testValue(.inAppBrowser) == false)
    #expect(ExperimentalFeatures.enabling([.inAppBrowser])(.inAppBrowser))
  }

  /// No experiment starts on: graduated features have no switch at all.
  @Test func everyExperimentIsOffUntilSwitchedOn() {
    let fresh = UserDefaults(suiteName: "experimental-fresh-\(UUID().uuidString)")!
    withDependencies {
      $0.defaultAppStorage = fresh
    } operation: {
      for feature in ExperimentalFeature.allCases {
        #expect(ExperimentalFeatures.liveValue(feature) == false, "\(feature) starts off")
      }
    }
  }

  /// Welcome Preview moved to Developer › Playgrounds; it's not in the pane.
  @Test func welcomePreviewLeftExperimental() {
    #expect(ExperimentalFeature.allCases.filter { $0.group == nil } == [.welcomePreview])
    #expect(!ExperimentalGroup.allCases.flatMap(\.features).contains(.welcomePreview))
  }

  @Test func everyExperimentHasACopyForSettings() {
    for feature in ExperimentalFeature.allCases {
      #expect(!feature.title.isEmpty)
      guard let summary = feature.summary else { continue }
      #expect(!summary.isEmpty)
      #expect(!summary.hasSuffix("."), "One line, no trailing period")
      #expect(summary.split(separator: " ").count <= 6, "A few words: \(summary)")
    }
    #expect(ExperimentalFeature.inAppBrowser.title == "In-App Browser")
  }

  @Test func everyExperimentSitsInOneGroupInAStableOrder() {
    #expect(ExperimentalGroup.allCases == [.composer, .calls, .drawer, .transcript])
    #expect(Set(ExperimentalGroup.allCases.flatMap(\.features)) == Set(ExperimentalFeature.allCases.filter { $0.group != nil }))
    #expect(ExperimentalGroup.composer.features == [.agentSelection, .hideModels])
    #expect(ExperimentalGroup.calls.features == [.backgroundCallIntent, .voiceSessionDelegator, .shareScreenWithAgents, .voiceCallMemory])
    #expect(ExperimentalGroup.drawer.features == [.inboxSidebar, .sessionLiveActivity, .soundEffects])
    #expect(ExperimentalGroup.transcript.features == [.inAppBrowser])
    #expect(ExperimentalGroup.allCases.map(\.title) == ["Composer", "Calls", "Drawer", "Transcript"])
  }

  /// Removed experiments and ones now always on (p217) leave no switch
  /// behind, whatever was saved.
  @Test func removedExperimentsLeaveNoSwitchBehind() {
    let retired = [
      "session-switcher", "server-title-switch",
      "composer-autocomplete", "server-flow", "plus-menu-sheet", "project-icons",
      "floating-call", "call-tray", "image-link-previews", "living-orb", "new-messages-divider",
      "open-links-from-calls", "audio-in-calls", "server-details", "server-voice", "one-picker",
      "model-picker", "new-model-picker", "custom-model-picker",
    ]
    let defaults = UserDefaults(suiteName: "experimental-retired-\(UUID().uuidString)")!
    for (index, name) in retired.enumerated() {
      defaults.set(index.isMultiple(of: 2), forKey: "experimental-\(name)")
    }
    defaults.set(true, forKey: "experimental-in-app-browser")
    for name in retired {
      #expect(ExperimentalFeature(rawValue: name) == nil, "\(name)")
    }
    defaults.set(true, forKey: "experimental-all-saved-living-orb")
    defaults.set(true, forKey: "experimental-all-skip-image-link-previews")
    defaults.set(true, forKey: "experimental-all-saved-server-voice")
    defaults.set(true, forKey: "experimental-all-saved-one-picker")
    defaults.set(true, forKey: "call-style-migrated-living-orb")
    defaults.set(true, forKey: "call-style-migrated-orb-default")
    ExperimentalFeature.removeRetiredSwitches(in: defaults)
    for name in retired {
      #expect(defaults.object(forKey: "experimental-\(name)") == nil, "\(name)")
    }
    for key in ["experimental-all-saved-living-orb", "experimental-all-skip-image-link-previews", "experimental-all-saved-server-voice",
                "experimental-all-saved-one-picker", "call-style-migrated-living-orb", "call-style-migrated-orb-default"] {
      #expect(defaults.object(forKey: key) == nil, "\(key)")
    }
    #expect(defaults.bool(forKey: "experimental-in-app-browser"), "Live experiments keep their switch")
  }

  @Test func voiceDemoModeRequiresDeveloperMode() {
    let defaults = UserDefaults(suiteName: "experimental-dev-\(UUID().uuidString)")!
    withDependencies {
      $0.defaultAppStorage = defaults
    } operation: {
      @Shared(.developerMode) var developerMode
      @Shared(.experimental(.inAppBrowser)) var inAppBrowser
      @Shared(.voiceDemoMode) var demoMode

      $inAppBrowser.withLock { $0 = true }
      $demoMode.withLock { $0 = true }
      $developerMode.withLock { $0 = false }

      #expect(ExperimentalFeature.inAppBrowser.isActive(true) == true)
      #expect(ExperimentalFeatures.liveValue(.inAppBrowser) == true)
      #expect(VoiceAudioDemoMode.isEnabled == false)

      $developerMode.withLock { $0 = true }
      #expect(VoiceAudioDemoMode.isEnabled == true)
    }
  }
}
