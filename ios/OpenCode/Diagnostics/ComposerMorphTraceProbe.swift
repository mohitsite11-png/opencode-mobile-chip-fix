#if DEBUG
import SwiftUI

/// The trace as an accessibility value, refreshed after each phase has had
/// time to land.
struct ComposerMorphTraceProbe: View {
  let name: String
  let generation: Int
  var spam: (() -> Void)?
  @State private var value = ""
  @State private var history = ""

  var body: some View {
    if ComposerMorphTrace.isEnabled {
      HStack(spacing: 0) {
        Color.clear
          .frame(width: 1, height: 1)
          .accessibilityElement()
          .accessibilityIdentifier("\(name)-trace")
          .accessibilityValue(value)
        Color.clear
          .frame(width: 1, height: 1)
          .accessibilityElement()
          .accessibilityIdentifier("\(name)-trace-history")
          .accessibilityValue(history)
      }
      .onReceive(NotificationCenter.default.publisher(for: ComposerMorphTrace.spamRequested)) { _ in spam?() }
      .onAppear { ComposerMorphTrace.installSpamBridge() }
        .task(id: generation) {
          for _ in 0..<4 {
            try? await Task.sleep(for: .milliseconds(400))
            value = ComposerMorphTrace.summary(name)
            history = ComposerMorphTrace.history(name)
          }
        }
    }
  }
}
#endif
