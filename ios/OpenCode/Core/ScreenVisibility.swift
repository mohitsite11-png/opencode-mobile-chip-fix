import UIKit

/// Another screen covers this one without UIKit hiding it (Settings or What’s
/// New pushed over Home in SwiftUI). `SessionDrawerViewController` sets it while
/// Settings covers Home at rest (`SettingsCover`); continuous animations beneath
/// read it to pause.
nonisolated struct ScreenCoveredTrait: UITraitDefinition {
  static let defaultValue = false
}

extension UITraitCollection {
  nonisolated var isScreenCovered: Bool { self[ScreenCoveredTrait.self] }
}

extension UIMutableTraits {
  nonisolated var isScreenCovered: Bool {
    get { self[ScreenCoveredTrait.self] }
    set { self[ScreenCoveredTrait.self] = newValue }
  }
}

/// Watches whether UIKit draws a view: in a window, with no hidden or fully
/// transparent ancestor. The page stack hides covered pages and Catch Up fades
/// the live card to 0 without telling SwiftUI or the view's controller, so
/// this observes each ancestor's layer (KVO, no polling) and reports changes.
///
/// Changes are reported on the main actor's next turn, never inside the KVO
/// callback: Core Animation sends it holding its transaction lock, and state
/// SwiftUI observes (`TranscriptTimelineGate`) changed there takes SwiftUI's
/// update lock in the opposite order from its async renderer, which holds
/// SwiftUI's while it waits for Core Animation's. The two deadlock.
@MainActor
final class ViewVisibilityObserver {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private var observations: [NSKeyValueObservation] = []
  private let onChange: @MainActor () -> Void
  /// A report is already on its way: a drag's alpha changes every frame.
  private var reportPending = false

  init(onChange: @escaping @MainActor () -> Void) {
    self.onChange = onChange
  }

  /// Whether UIKit draws `view` at all.
  static func isShown(_ view: UIView) -> Bool {
    guard view.window != nil else { return false }
    var ancestor: UIView? = view
    while let current = ancestor {
      if current.layer.isHidden || current.layer.opacity < 0.01 { return false }
      ancestor = current.superview
    }
    return true
  }

  /// Observes `view` and its current ancestors; call again when it moves.
  func observe(_ view: UIView) {
    observations.removeAll()
    guard view.window != nil else { return }
    var ancestor: UIView? = view
    while let current = ancestor {
      observations.append(current.layer.observe(\.isHidden) { [weak self] _, _ in
        MainActor.assumeIsolated { self?.layerChanged() }
      })
      observations.append(current.layer.observe(\.opacity) { [weak self] _, _ in
        MainActor.assumeIsolated { self?.layerChanged() }
      })
      ancestor = current.superview
    }
  }

  /// Runs inside Core Animation's lock: only schedules the report.
  private func layerChanged() {
    guard !reportPending else { return }
    reportPending = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      reportPending = false
      onChange()
    }
  }
}
