import QuartzCore
import UIKit
@testable import OpenCode

#if DEBUG
/// Deterministic run-loop pumping for drawer invalidation counts: wait for what
/// a step causes instead of a fixed few milliseconds a loaded simulator can miss.
extension DrawerPerfProbe {
  /// Pumps until `condition` holds (up to 1 s), then one more tick so a stray
  /// extra evaluation still shows.
  @MainActor
  static func pump(until condition: () -> Bool, view: UIView) {
    let deadline = Date().addingTimeInterval(1)
    repeat {
      tick(view, 0.002)
    } while !condition() && Date() < deadline
    tick(view, 0.005)
  }

  /// Pumps until two ticks in a row evaluate nothing (up to 1 s).
  @MainActor
  static func pumpUntilQuiet(_ view: UIView) {
    let deadline = Date().addingTimeInterval(1)
    var quietTicks = 0
    while quietTicks < 2, Date() < deadline {
      reset()
      tick(view, 0.005)
      let evaluations = homeBodyEvaluations + drawerBodyEvaluations + rowBodyEvaluations + headerBackdropEvaluations
      quietTicks = evaluations == 0 ? quietTicks + 1 : 0
    }
  }

  @MainActor
  private static func tick(_ view: UIView, _ seconds: TimeInterval) {
    CATransaction.flush()
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    view.layoutIfNeeded()
  }
}
#endif
