import SwiftUI
import UIKit

/// The time reveal: a drag on the open drawer's rows toward the card slides
/// them to show their times (`DrawerTimeReveal`). The container, not the
/// recognizer, remembers that a pan is a reveal, so the rows always get
/// their `.ended`: however the pan ends, is cut short or never reports its
/// end (a second finger, Catch Up opening, touch recovery resetting it).
extension SessionDrawerViewController {
  /// Takes the pan's event when it belongs to a reveal.
  func handleReveal(_ recognizer: DirectionalPanGestureRecognizer) -> Bool {
    if recognizer.state == .began {
      // A reveal still open here lost its end: it ends before this pan.
      endReveal()
      guard recognizer.isRevealingTimes else { return false }
      isRevealInFlight = true
      onReveal(.began)
      onReveal(.changed(recognizer.translation(in: view).x))
      return true
    }
    guard isRevealInFlight else { return false }
    if recognizer.state == .changed {
      onReveal(.changed(recognizer.translation(in: view).x))
    } else {
      endReveal()
    }
    return true
  }

  /// The rows slide home: the reveal's pan ended or was cut short, or the
  /// drawer shut under it.
  func endReveal() {
    guard isRevealInFlight else { return }
    isRevealInFlight = false
    onReveal(.ended)
  }
}
