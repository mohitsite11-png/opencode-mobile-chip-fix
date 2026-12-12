import SwiftUI

/// Retain the departing pixels for SwiftUI's removal transition while durable
/// attachment state changes immediately. The removed tile leaves on
/// `Motion.microOut`; its siblings close the gap on `Motion.collapse`.
nonisolated enum AttachmentRemoval {
  static func animation(reduceMotion: Bool) -> Animation {
    ComposerMorph.scaled(Motion.collapse.animation(reduceMotion: reduceMotion))
  }

  /// The removal side of `motionMicro`: down to the swap pose (scale, a
  /// subtle blur, clear) on `microOut`; a fade under Reduce Motion.
  @MainActor static func transition(reduceMotion: Bool) -> AnyTransition {
    .motionMicro(reduceMotion: reduceMotion)
  }
}
