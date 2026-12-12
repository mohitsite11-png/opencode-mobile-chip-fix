import SwiftUI

/// A row opening or closing: opening on `Motion.layout`, closing on its
/// quicker exit (`Motion.collapse`), both critically damped so nothing
/// passes its place and settles back.
/// The disclosure's one curve, shared with bands that draw themselves with
/// the row's edge (`BandMotion`).
enum DisclosureMotion {
  static func phase(opening: Bool) -> MotionPhase { opening ? .enter : .exit }

  /// Closing is quicker than opening.
  static func duration(opening: Bool) -> TimeInterval {
    Motion.layout.curve(phase(opening: opening)).duration
  }

  /// SwiftUI's half (rows moving inside the cell) on the same curve.
  static func animation(opening: Bool) -> Animation {
    Motion.layout.animation(phase(opening: opening), reduceMotion: false)
  }
}
