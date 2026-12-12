import SwiftUI

nonisolated enum StarterPromptTunables {
  static let headerGap = Tunable<CGFloat>("starterPrompts.headerGap", "Header to prompts", default: 2, in: 0...12, step: 1)
  static let listGap = Tunable<CGFloat>("starterPrompts.listGap", "Prompts to projects", default: 12, in: 0...32, step: 1)
}

extension SessionFeature.State {
  /// The first computer's ready session (t485): questions any project can
  /// answer from its files alone, so the first send shows the agent reading
  /// and replying.
  static let firstSessionStarters = [
    "What does this project do?",
    "Give me a quick tour of the code",
    "What changed here recently?",
  ]

  /// Once there's something to send, the starter prompts retire for good:
  /// erasing it doesn't bring them back.
  var composingRetiresStarterPrompts: Bool {
    !starterPrompts.isEmpty && hasPromptContent
  }
}

/// Starter prompts above a draft's recent projects. A tap types the prompt
/// into the composer for the person to send; composing, they fade away.
struct StarterPromptList: View {
  var prompts: [String]
  var onPick: (String) -> Void
  @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 22

  var body: some View {
    VStack(alignment: .leading, spacing: StarterPromptTunables.headerGap.value) {
      Text("Try Asking")
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.leading, 17)
        .accessibilityAddTraits(.isHeader)
      ForEach(prompts, id: \.self) { prompt in
        Button { onPick(prompt) } label: {
          HStack(spacing: 12) {
            Image(systemName: "text.bubble")
              .font(.body)
              .foregroundStyle(.secondary)
              .frame(width: iconWidth)
              .accessibilityHidden(true)
            Text(prompt)
              .font(.body)
              .foregroundStyle(.primary)
              .lineLimit(1)
            Spacer(minLength: 0)
          }
          // The bubble lines up with the project folders and the composer's +.
          .padding(.leading, 17)
          .padding(.trailing, 16)
          .frame(minHeight: 44)
          .openCodeTapTarget()
        }
        .buttonStyle(.plain)
        .accessibilityHint("Types it into the message")
        .accessibilityIdentifier("starter-prompt")
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("starter-prompts")
  }
}
