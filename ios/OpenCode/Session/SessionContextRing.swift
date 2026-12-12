import SwiftUI

/// How full the model's context window is: neutral, then orange from 80%
/// and red from 95%, matching where a compaction becomes worth it.
struct SessionContextRing: View {
  let fraction: Double
  var lineWidth: CGFloat = 3.5
  var trackOpacity: Double = 0.2
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @Environment(\.colorSchemeContrast) private var contrast

  static func percent(_ fraction: Double) -> Int { Int((fraction * 100).rounded()) }

  static func tint(for fraction: Double) -> Color {
    if fraction >= 0.95 { return .red }
    if fraction >= 0.8 { return .orange }
    return .primary
  }

  var body: some View {
    let clamped = min(max(fraction, 0), 1)
    ZStack {
      Circle()
        .stroke(Color.primary.opacity(contrast == .increased ? trackOpacity * 2 : trackOpacity), lineWidth: lineWidth)
      Circle()
        .trim(from: 0, to: clamped)
        // Butt ends read as a gauge rather than a spinner.
        .stroke(Self.tint(for: fraction), style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt))
        .rotationEffect(.degrees(-90))
    }
    .padding(lineWidth / 2)
    .animation(Motion.layout.animation(reduceMotion: reducedMotion), value: clamped)
    .accessibilityHidden(true)
  }
}

/// "64% of 400K", or the token count when the window is unknown.
enum SessionContextText {
  static func summary(tokens: Int, limit: Int?) -> String {
    guard let limit, limit > 0 else { return "\(tokens.formatted()) tokens" }
    let percent = SessionContextRing.percent(Double(tokens) / Double(limit))
    return "\(percent)% of \(limit.formatted(.number.notation(.compactName)))"
  }

  static func accessibilityValue(tokens: Int, limit: Int?) -> String {
    guard let limit, limit > 0 else { return "\(tokens.formatted()) tokens" }
    let percent = SessionContextRing.percent(Double(tokens) / Double(limit))
    return "\(percent)% used of \(limit.formatted()) tokens"
  }
}
