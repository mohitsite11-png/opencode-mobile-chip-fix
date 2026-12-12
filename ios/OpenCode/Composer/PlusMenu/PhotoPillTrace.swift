import SwiftUI

/// Opt-in render probes for the photo footer's selection morph. These measure
/// the actual hosted layout/presentation layers, not a second spring simulation.
extension View {
  func photoPillTrace(_ name: String) -> some View {
    background {
      #if DEBUG
      if ProcessInfo.processInfo.environment["OPENCODE_PHOTO_PILL_TRACE"] == "1" {
        PhotoPillTraceAnchor(name: name)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
      #endif
    }
  }
}

#if DEBUG
private struct PhotoPillTraceAnchor: UIViewRepresentable {
  let name: String

  func makeUIView(context: Context) -> UIView {
    let view = UIView()
    view.isUserInteractionEnabled = false
    view.accessibilityIdentifier = "photo-pill-trace-" + name
    return view
  }

  func updateUIView(_ view: UIView, context: Context) {}
}
#endif
