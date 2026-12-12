import SwiftUI

nonisolated extension TranscriptTunables {
  /// The first time a mark's divider is on screen it starts this much brighter and dims.
  static let dividerGlowLift = Tunable<Double>("transcript.divider.glowLift", "New divider glow lift", default: 0.45, in: 0...1, step: 0.05)
  static let dividerGlowDuration = Tunable<Double>("transcript.divider.glowDuration", "New divider glow dim (s)", default: 1.0, in: 0.2...3.0, step: 0.05)
}

/// Where the reader left off: a labelled rule like a compaction's, above
/// the first row that arrived while they were away.
struct NewMessagesDivider: View {
  /// When the reader first saw this mark's divider: it starts a little
  /// brighter there and dims to neutral, once (`transcript.divider.glow*`).
  var glowStart: Date?

  var body: some View {
    TranscriptRule(labelStyle: AnyShapeStyle(.secondary)) {
      Text("New")
    }
    .keyframeAnimator(initialValue: 0.0, trigger: glowStart) { rule, glow in
      rule.overlay {
        if glow > 0.001 {
          TranscriptRule(lineStyle: AnyShapeStyle(.secondary), labelStyle: AnyShapeStyle(.primary)) {
            Text("New")
          }
          .opacity(glow)
        }
      }
    } keyframes: { _ in
      MoveKeyframe(glowStart == nil ? 0 : TranscriptTunables.dividerGlowLift.value)
      CubicKeyframe(0, duration: TranscriptTunables.dividerGlowDuration.value)
    }
    .padding(.vertical, TranscriptMetrics.sectionHalf)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("New messages")
    .accessibilityIdentifier("transcript-new-messages")
  }
}
