import UIKit

extension SessionDrawerViewController {
  /// Settings or What’s New over Home hides the card and drawer from the
  /// reader but not from UIKit: while it covers them completely and at rest
  /// (`SettingsCover`), `ScreenCoveredTrait` tells their running animations
  /// (the transcript's orbs and pulses) to pause.
  func setScreenCovered(_ covered: Bool) {
    guard covered != traitOverrides.contains(ScreenCoveredTrait.self) else { return }
    if covered {
      traitOverrides.isScreenCovered = true
    } else {
      traitOverrides.remove(ScreenCoveredTrait.self)
    }
    updateTraitsIfNeeded()
  }
}

final class DrawerCoverView: UIView {
  var onActivate: () -> Void = {}

  override func accessibilityActivate() -> Bool {
    onActivate()
    return true
  }
}
