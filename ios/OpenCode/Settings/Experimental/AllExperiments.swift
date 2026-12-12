import Sharing

/// All Experiments (p217): one switch that turns every experiment on,
/// new ones included, except those that ask for a permission, share data or
/// add a control to every composer (`joinsAll`). It writes each experiment's own switch, so everything that
/// reads `@Shared(.experimental(…))` sees it without change.
///
/// Switching it on saves each switch (`allExperimentsSaved`) and turns on
/// all but the ones skipped; switching one off while it's on records a skip
/// (`allExperimentsSkips`), kept for next time. Switching it off puts back
/// what was saved. An experiment that arrives while it's on has nothing
/// saved yet: launch saves it and turns it on (`adoptNewExperimentsIntoAll`).
nonisolated extension ExperimentalFeature {
  /// The experiments All Experiments switches, in Settings order.
  static var joiningAll: [Self] { allCases.filter(\.joinsAll) }

  /// Saves each switch, then turns on every experiment not skipped. Returns
  /// the ones whose switch changed.
  static func switchAllOn() -> [(feature: Self, on: Bool)] {
    joiningAll.compactMap { feature in
      @Shared(.experimental(feature)) var enabled
      @Shared(.allExperimentsSaved(feature)) var saved
      @Shared(.allExperimentsSkips(feature)) var skipped
      $saved.withLock { $0 = enabled }
      return set($enabled, to: !skipped).map { (feature, $0) }
    }
  }

  /// Puts back each saved switch and forgets it, keeping the skips. Returns
  /// the ones whose switch changed.
  static func restoreFromAll() -> [(feature: Self, on: Bool)] {
    joiningAll.compactMap { feature in
      @Shared(.experimental(feature)) var enabled
      @Shared(.allExperimentsSaved(feature)) var saved
      guard let previous = saved else { return nil }
      $saved.withLock { $0 = nil }
      return set($enabled, to: previous).map { (feature, $0) }
    }
  }

  /// At launch with All Experiments on, an experiment with nothing saved
  /// arrived since: save its switch and turn it on unless it was skipped.
  static func adoptNewExperimentsIntoAll() {
    @Shared(.allExperiments) var all
    guard all else { return }
    for feature in joiningAll {
      @Shared(.experimental(feature)) var enabled
      @Shared(.allExperimentsSaved(feature)) var saved
      @Shared(.allExperimentsSkips(feature)) var skipped
      guard saved == nil else { continue }
      $saved.withLock { $0 = enabled }
      if set($enabled, to: !skipped) != nil {
        AppLog.app.info("All Experiments turned on a new experiment feature=\(feature.rawValue)")
      }
    }
  }

  private static func set(_ enabled: Shared<Bool>, to next: Bool) -> Bool? {
    guard enabled.wrappedValue != next else { return nil }
    enabled.withLock { $0 = next }
    return next
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// Settings › Experimental › All Experiments.
  nonisolated static var allExperiments: Self {
    Self[.appStorage("experimental-all"), default: false]
  }

  /// Switched off by hand while All Experiments was on: it stays off when
  /// All Experiments switches everything on.
  nonisolated static func allExperimentsSkips(_ feature: ExperimentalFeature) -> Self {
    Self[.appStorage("experimental-all-skip-\(feature.rawValue)"), default: false]
  }
}

extension SharedKey where Self == AppStorageKey<Bool?> {
  /// The switch as it was before All Experiments turned on, put back when it
  /// turns off; nil while it's off.
  nonisolated static func allExperimentsSaved(_ feature: ExperimentalFeature) -> Self {
    .appStorage("experimental-all-saved-\(feature.rawValue)")
  }
}
