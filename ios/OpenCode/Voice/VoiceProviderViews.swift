import SwiftUI

/// Voice Provider's sizes (Settings › Voice, and a failed call's card).
nonisolated enum VoiceProviderTunables {
  static let rowTile = Tunable<CGFloat>("settings.voiceProvider.rowTile", "Provider row tile", default: 52, in: 36...72, step: 1)
  static let headerTile = Tunable<CGFloat>("settings.voiceProvider.headerTile", "Provider page tile", default: 72, in: 48...96, step: 1)
  static let listTile = Tunable<CGFloat>("settings.voiceProvider.listTile", "Provider list tile", default: 36, in: 24...48, step: 1)
  static let cornerRatio = Tunable<CGFloat>("settings.voiceProvider.cornerRatio", "Tile corner ratio", default: 0.27, in: 0.15...0.5, step: 0.01)
  static let symbolRatio = Tunable<CGFloat>("settings.voiceProvider.symbolRatio", "Tile symbol ratio", default: 0.44, in: 0.3...0.6, step: 0.01)
  static let unavailableOpacity = Tunable<Double>("settings.voiceProvider.unavailableOpacity", "Unavailable tile opacity", default: 0.6, in: 0.3...1, step: 0.05)
  static let failureTile = Tunable<CGFloat>("voice.failure.tile", "Failure tile", default: 40, in: 28...56, step: 1)
  static let failureBadge = Tunable<CGFloat>("voice.failure.badge", "Failure badge", default: 18, in: 12...26, step: 1)
  static let failureBadgeOffset = Tunable<CGFloat>("voice.failure.badgeOffset", "Failure badge offset", default: 5, in: 0...10, step: 0.5)
  static let failureCorner = Tunable<CGFloat>("voice.failure.corner", "Failure card corner", default: 22, in: 12...32, step: 1)

  static func register(in store: TuningStore = .shared) {
    store.register(rowTile, headerTile, listTile, cornerRatio, symbolRatio)
    store.register(unavailableOpacity)
    store.register(failureTile, failureBadge, failureBadgeOffset, failureCorner)
  }
}

/// A logo-free tile: a waveform for OpenAI, a person for your own account,
/// code brackets for OpenCode, a sparkle for Gemini, the device for a
/// server that can't run calls.
struct VoiceProviderTile: View {
  enum Kind: Equatable { case openAI, openAIAccount, openCode, gemini, device(String) }

  let kind: Kind
  var size: CGFloat = 36

  init(kind: Kind, size: CGFloat = 36) {
    self.kind = kind
    self.size = size
  }

  init(brand: VoiceProviderOption.Brand?, size: CGFloat = 36) {
    switch brand {
    case .openAI: kind = .openAI
    case .openAIAccount: kind = .openAIAccount
    case .openCode: kind = .openCode
    case .gemini: kind = .gemini
    case nil: kind = .device("desktopcomputer")
    }
    self.size = size
  }

  init(option: VoiceProviderOption, size: CGFloat = 36) {
    if option.place == .phone {
      self.init(kind: .openAIAccount, size: size)
    } else {
      self.init(brand: option.brand, size: size)
    }
  }

  private var symbol: String {
    switch kind {
    case .openAI: "waveform"
    case .openAIAccount: "person.fill"
    case .openCode: "chevron.left.forwardslash.chevron.right"
    case .gemini: "sparkle"
    case let .device(symbol): symbol
    }
  }

  private var colors: [Color] {
    switch kind {
    case .openAI, .openAIAccount: [Color(red: 0.13, green: 0.72, blue: 0.56), Color(red: 0.04, green: 0.52, blue: 0.42)]
    case .openCode: [Color(white: 0.32), Color(white: 0.12)]
    case .gemini: [Color(red: 0.36, green: 0.47, blue: 1), Color(red: 0.52, green: 0.3, blue: 0.93)]
    case .device: [Color(white: 0.62), Color(white: 0.5)]
    }
  }

  var body: some View {
    let _ = VoiceProviderTunables.register()
    let shape = RoundedRectangle(cornerRadius: size * VoiceProviderTunables.cornerRatio.value, style: .continuous)
    Image(systemName: symbol)
      .font(.system(size: size * VoiceProviderTunables.symbolRatio.value, weight: .semibold))
      .foregroundStyle(.white)
      .frame(width: size, height: size)
      .background(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom), in: shape)
      .overlay(shape.stroke(.white.opacity(0.12), lineWidth: 0.5))
      .accessibilityHidden(true)
  }
}

/// A provider's state as a symbol and a word, so it never rests on colour
/// alone. Nothing while the state isn't known.
struct VoiceProviderStatus: View {
  let state: VoiceProviderState
  var prominent = false

  private var color: Color {
    switch state {
    case .ready: .green
    case .noKey: .orange
    case .needsUpdate: .blue
    case .offline, .unknown: .secondary
    }
  }

  var body: some View {
    if let label = state.label, let symbol = state.symbol {
      if prominent {
        HStack(spacing: 5) {
          Image(systemName: symbol)
            .accessibilityHidden(true)
          Text(label)
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(color.opacity(0.14), in: .capsule)
      } else {
        HStack(spacing: 4) {
          Image(systemName: symbol)
            .imageScale(.small)
            .foregroundStyle(color)
            .accessibilityHidden(true)
          Text(label)
            .foregroundStyle(.secondary)
        }
      }
    }
  }
}

/// A failed call's card: the provider that
/// couldn't start it, badged, one sentence, and the one button that fixes it.
struct VoiceProviderFailureCard: View {
  let diagnosis: VoiceCallDiagnosis
  /// Who ran the call; nil on this iPhone, or a server that couldn't say.
  let brand: VoiceProviderOption.Brand?
  let onFix: () -> Void
  let onClose: () -> Void

  private var tile: VoiceProviderTile {
    let size = VoiceProviderTunables.failureTile.value
    if diagnosis.place == nil { return VoiceProviderTile(kind: .openAIAccount, size: size) }
    return VoiceProviderTile(brand: brand, size: size)
  }

  var body: some View {
    let _ = VoiceProviderTunables.register()
    let badge = VoiceProviderTunables.failureBadge.value
    let offset = VoiceProviderTunables.failureBadgeOffset.value
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .top, spacing: 12) {
        tile
          .overlay(alignment: .bottomTrailing) {
            Image(systemName: "exclamationmark")
              .font(.system(size: badge * 0.56, weight: .heavy))
              .foregroundStyle(.white)
              .frame(width: badge, height: badge)
              .background(.orange, in: .circle)
              .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 2))
              .offset(x: offset, y: offset)
              .accessibilityHidden(true)
          }
        VStack(alignment: .leading, spacing: 2) {
          Text("Couldn’t Start Call")
            .font(.subheadline.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
          Text(diagnosis.sentence)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("voice-failure-sentence")
        }
        Spacer(minLength: 0)
        VoiceFailureCloseButton(action: onClose)
      }
      Button(diagnosis.fix.title, action: onFix)
        .openCodePrimaryButton()
        .frame(minHeight: 44)
        .accessibilityIdentifier("voice-failure-fix")
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .openCodeGlass(in: .rect(cornerRadius: VoiceProviderTunables.failureCorner.value))
    .accessibilityElement(children: .contain)
  }
}

/// A failed call's ×: Close, as the bar's End.
struct VoiceFailureCloseButton: View {
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Image(systemName: "xmark")
        .font(.footnote.weight(.semibold))
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .foregroundStyle(.secondary)
        .frame(width: 44, height: 44)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .padding(.vertical, -12)
    .padding(.trailing, -10)
    .accessibilityLabel("Close")
    .accessibilityShowsLargeContentViewer {
      Label("Close", systemImage: "xmark")
    }
  }
}
