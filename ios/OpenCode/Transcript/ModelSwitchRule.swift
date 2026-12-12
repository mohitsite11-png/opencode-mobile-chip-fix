import SwiftUI

/// What a model switch reads as, like the desktop app's divider: “Switched
/// to Claude Opus 5.5 · High”, the model by its catalog name (its ID until
/// the catalog has it, or for a model it lacks) and the thinking level when it isn't the default.
/// A switch back to the same model's default level says Default, so it
/// never reads as no change.
nonisolated struct ModelSwitchLabel: Equatable, Sendable {
  var title: String
  var variant: String?

  init(model: OpenCodeModelRef, previous: OpenCodeModelRef?, name: String?) {
    title = "Switched to \(name ?? model.id)"
    if let variant = Self.level(model) {
      self.variant = ModelVariant.label(variant)
    } else if let previous, previous.sameModel(as: model), Self.level(previous) != nil {
      variant = "Default"
    } else {
      variant = nil
    }
  }

  var accessibilityLabel: String {
    let thinking = variant.map { $0 == ModelVariant.label("none") ? "thinking off" : "\($0) thinking" }
    return [title, thinking].compactMap { $0 }.joined(separator: ", ")
  }

  private static func level(_ ref: OpenCodeModelRef) -> String? {
    guard let variant = ref.variant, !variant.isEmpty, variant != "default" else { return nil }
    return variant
  }
}

/// A quiet centred rule where the session's model or thinking level changed,
/// like compaction's, with the provider's mark as on desktop. A long name
/// truncates at its end, before the level, which stays in view;
/// accessibility sizes wrap.
struct ModelSwitchRule: View {
  var label: ModelSwitchLabel
  var providerID: String
  @ScaledMetric(relativeTo: .caption) private var iconSize: CGFloat = 12
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  var body: some View {
    HStack(spacing: TranscriptMetrics.standard) {
      line
      HStack(spacing: 6) {
        if ProviderIcon.showsInlineMark(for: providerID) {
          providerMark
            .frame(width: iconSize, height: iconSize)
        }
        if dynamicTypeSize.isAccessibilitySize {
          Text(verbatim: [label.title, label.variant].compactMap { $0 }.joined(separator: " · "))
            .multilineTextAlignment(.center)
        } else {
          HStack(spacing: 0) {
            Text(verbatim: label.title).lineLimit(1)
            if let variant = label.variant { Text(verbatim: " · \(variant)").fixedSize() }
          }
        }
      }
      .font(.caption)
      .foregroundStyle(.secondary)
      .layoutPriority(1)
      line
    }
    .frame(maxWidth: .infinity)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(label.accessibilityLabel)
    .accessibilityIdentifier("transcript-model-switch")
  }

  /// The provider's mark, or filled sparkles for one without a mark (the
  /// shared fallback's outline sparkles read faint at this size).
  @ViewBuilder private var providerMark: some View {
    if UIImage(named: "provider-\(providerID)") != nil {
      ProviderIcon(providerID: providerID)
    } else {
      Image(systemName: "sparkles").resizable().scaledToFit().accessibilityHidden(true)
    }
  }

  private var line: some View {
    Rectangle().frame(minWidth: 16, maxWidth: .infinity).frame(height: 1).foregroundStyle(.quaternary)
  }
}
