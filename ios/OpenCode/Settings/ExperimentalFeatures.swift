import Dependencies
import Foundation
import Sharing

/// Settings › Experimental's sections, in order, all open.
nonisolated enum ExperimentalGroup: String, CaseIterable, Identifiable, Sendable {
  case composer, calls, drawer, transcript

  var id: String { rawValue }

  var title: String {
    switch self {
    case .composer: "Composer"
    case .calls: "Calls"
    case .transcript: "Transcript"
    case .drawer: "Drawer"
    }
  }

  /// The group's experiments, in Settings order.
  var features: [ExperimentalFeature] { ExperimentalFeature.allCases.filter { $0.group == self } }
}

nonisolated extension ExperimentalFeature {
  /// Switches of removed experiments (Session Switcher, Title Is the Switch,
  /// Floating Call, Call Tray, the Model Picker menu and the switches before
  /// it) and of ones now always on (Composer Autocomplete, Server Flow, New
  /// Plus Menu, Project Icons, Image Link Previews, Living Orb, New Messages
  /// Divider, Open Links from Calls, Audio in Calls, Server Details, Server
  /// Voice, One Picker), with the call-style migration's markers.
  /// Nothing reads them; they're cleared at launch.
  static let retiredKeys = [
    "experimental-session-switcher", "experimental-server-title-switch",
    "experimental-composer-autocomplete", "experimental-server-flow",
    "experimental-plus-menu-sheet", "experimental-project-icons",
    "experimental-floating-call", "experimental-call-tray",
    "call-style-migrated-living-orb", "call-style-migrated-orb-default",
    "experimental-model-picker", "experimental-new-model-picker", "experimental-custom-model-picker",
  ] + [
    "image-link-previews", "living-orb", "new-messages-divider",
    "open-links-from-calls", "audio-in-calls", "server-details", "server-voice",
    "one-picker",
  ].flatMap {
    ["experimental-\($0)", "experimental-all-skip-\($0)", "experimental-all-saved-\($0)"]
  }

  static func removeRetiredSwitches(in defaults: UserDefaults) {
    for key in retiredKeys { defaults.removeObject(forKey: key) }
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// One experimental feature's switch, off by default.
  nonisolated static func experimental(_ feature: ExperimentalFeature) -> Self {
    Self[.appStorage("experimental-\(feature.rawValue)"), default: false]
  }
}

/// The experimental switches as reducers read them, overridable in tests.
nonisolated struct ExperimentalFeatures: Sendable {
  var isEnabled: @Sendable (ExperimentalFeature) -> Bool

  func callAsFunction(_ feature: ExperimentalFeature) -> Bool { isEnabled(feature) }
}

nonisolated extension ExperimentalFeatures: DependencyKey {
  static let liveValue = ExperimentalFeatures { feature in
#if APP_STORE
    // The App Store build has no Experimental page: every experiment is off.
    return false
#else
#if DEBUG || PERF
    if labEnabled.contains(feature) { return true }
#endif
    @Shared(.experimental(feature)) var enabled
    return enabled
#endif
  }

#if DEBUG || PERF
  /// Lab runs turn experiments on with `OPENCODE_LAB_EXPERIMENTS=in-app-browser,…`.
  static let labEnabled: Set<ExperimentalFeature> = Set(
    (ProcessInfo.processInfo.environment["OPENCODE_LAB_EXPERIMENTS"] ?? "")
      .split(separator: ",")
      .compactMap { ExperimentalFeature(rawValue: String($0)) }
  )
#endif

  static let testValue = ExperimentalFeatures { _ in false }

  /// Every experiment on, or only `features`.
  static func enabling(_ features: Set<ExperimentalFeature> = Set(ExperimentalFeature.allCases)) -> Self {
    ExperimentalFeatures { features.contains($0) }
  }
}

nonisolated extension DependencyValues {
  var experimentalFeatures: ExperimentalFeatures {
    get { self[ExperimentalFeatures.self] }
    set { self[ExperimentalFeatures.self] = newValue }
  }
}
