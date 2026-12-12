import ComposableArchitecture
import SwiftUI

// MARK: - One Picker Composer Chip (t785)

/// Single unified tap target in the composer's leading accessory row:
/// `[ProviderMark] Cirrus 4 High`.
///
/// - Model and level live in one 44 pt tap area (VoiceOver still gets an
///   adjustable action to step levels directly).
/// - When only the level changes, the provider mark and model short name stay
///   completely still (`blur = 0`) while only the dimmed level word rolls.
/// - When the model changes, the new model rolls in on the exact frame the old
///   one leaves, with container width leading the roll.
struct OnePickerChip: View {
  @Bindable var store: StoreOf<SessionFeature>
  let controller: OnePickerController
  var isEnabled = true
  var onOpen: () -> Void

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  struct ModelKey: Hashable {
    var id: String
    var shortName: String
    var icon: String?

    init(state: SessionFeature.State) {
      let providerID = state.currentModel?.providerID ?? "opencode"
      id = state.currentModel.map { "\($0.providerID)/\($0.id)" } ?? "none"
      shortName = state.currentModelShortName
      if ProviderIcon.showsInlineMark(for: providerID) {
        icon = OnePickerProviderMark.resolvedAssetName(
          providerID: providerID, canonical: state.currentModelInfo?.canonicalProviderID
        ) ?? "fallback:\(OnePickerProviderMark.fallbackInitial(providerID: providerID))"
      } else {
        icon = nil
      }
    }
  }

  private var modelKey: ModelKey {
    ModelKey(state: store.state)
  }

  var body: some View {
    let key = modelKey
    let scale = store.currentLevelScale
    let levelLabel = store.currentChipLevelLabel
    let showWord = OnePickerTunables.chipShowsLevelWord.value

    // Under the open picker the chip changes at once; otherwise its labels
    // roll and its width follows on `layout`.
    let chipAnim = controller.isShown ? nil : Motion.layout.animation(reduceMotion: reduceMotion)

    Button {
      guard isEnabled else { return }
      onOpen()
    } label: {
      // The level word gives way before the model name truncates; the picker
      // still shows and changes the level.
      ViewThatFits(in: .horizontal) {
        chipRow(key: key, scale: scale, levelLabel: levelLabel, withWord: showWord)
        chipRow(key: key, scale: scale, levelLabel: levelLabel, withWord: false)
      }
      .geometryGroup()
      .animation(chipAnim, value: key)
      .animation(chipAnim, value: levelLabel)
      .animation(chipAnim, value: "\(key.id)|\(levelLabel ?? "")")
      .openCodeTapTarget(accessibility: false, lowered: ComposerLayout.pickerTargetDrop)
    }
    .openCodePressStyle()
    #if DEBUG
    .background {
      OnePickerChipProbe(controller: controller)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    #endif
    .onGeometryChange(for: CGRect.self) {
      $0.frame(in: .named(AttachmentMenuAnchors.space))
    } action: { frame in
      if frame.width > 0 { controller.chipFrame = frame }
    }
    .accessibilityElement(children: .ignore)
    .openCodeAccessibilityTarget(lowered: ComposerLayout.pickerTargetDrop)
    .accessibilityLabel("Choose model")
    .accessibilityValue(
      [key.shortName, scale.map { _ in ModelLevelScale.label(store.currentLevel) }]
        .compactMap(\.self).joined(separator: ", ")
    )
    .accessibilityAddTraits(.isButton)
    .accessibilityAction {
      if isEnabled { onOpen() }
    }
    .accessibilityAdjustableAction { direction in
      guard isEnabled, let scale, let model = store.currentModelInfo else { return }
      let delta = direction == .increment ? 1 : direction == .decrement ? -1 : 0
      guard delta != 0 else { return }
      store.send(.modelRowLevelChanged(model, scale.stepped(from: store.currentLevel, by: delta)))
    }
    .accessibilityIdentifier("composer-model")
    .excludedFromDrawerPan(isEnabled: isEnabled)
  }

  private func chipRow(key: ModelKey, scale: ModelLevelScale?, levelLabel: String?, withWord: Bool) -> some View {
    let showLogo = OnePickerTunables.chipShowsLogo.value
    let showArc = OnePickerTunables.chipShowsArc.value
    let showChevron = OnePickerTunables.chipShowsChevron.value
    let levelAlpha = Double(OnePickerTunables.levelAlpha.value)
    let providerID = store.currentModel?.providerID ?? "opencode"
    return HStack(spacing: 6) {
      ZStack(alignment: .leading) {
        HStack(spacing: 5) {
          if showLogo,
             store.currentModel != nil || store.currentModelInfo != nil,
             ProviderIcon.showsInlineMark(for: providerID) {
            OnePickerProviderMark(
              providerID: providerID,
              canonical: store.currentModelInfo?.canonicalProviderID,
              size: 15
            )
            .foregroundStyle(.secondary)
          }
          Text(key.shortName)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.tail)
        }
        .id(key)
        .transition(chipRollTransition)
      }

      if let scale {
        if showArc {
          AnimatedLevelArc(scale: scale, level: store.currentLevel, size: 14.5)
            .foregroundStyle(.primary.opacity(0.78))
        }
        if withWord, let levelLabel {
          // Fits only when the model's longest level word would, so stepping
          // levels never shows the word for some and drops it for others.
          LevelWordFit {
            ZStack(alignment: .leading) {
              Text(levelLabel)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary.opacity(levelAlpha))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .id(levelLabel)
                .transition(chipRollTransition)
            }
            ForEach(scale.variants, id: \.self) { level in
              Text(ModelLevelScale.label(level))
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .hidden()
                .accessibilityHidden(true)
            }
          }
        }
      }

      if showChevron {
        Image(systemName: "chevron.down")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
    }
  }

  /// The incoming label rolls up from below on the frame the outgoing one
  /// rolls away (`motionRoll`); under Reduce Motion, a cross-fade.
  private var chipRollTransition: AnyTransition {
    controller.isShown ? .identity : .motionRoll(.up, reduceMotion: reduceMotion)
  }
}

/// Lays out its first subview, the level word shown, at its own size, but
/// asks for the widest of all its subviews (every level word) when measured
/// for its ideal width, as `ViewThatFits` does. The chip then keeps or drops
/// the word for the model as a whole, not level by level.
private struct LevelWordFit: Layout {
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let shown = subviews.first else { return .zero }
    let size = shown.sizeThatFits(.unspecified)
    guard proposal.width == nil else { return size }
    let widest = subviews.dropFirst().map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
    return CGSize(width: max(size.width, widest), height: size.height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for (index, subview) in subviews.enumerated() {
      subview.place(at: bounds.origin, proposal: index == 0 ? ProposedViewSize(bounds.size) : .zero)
    }
  }
}
