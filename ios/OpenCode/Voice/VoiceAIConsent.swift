import ComposableArchitecture
import Sharing
import SwiftUI

/// The App Store build asks once per provider before a call first sends the
/// microphone to it (App Review 5.1.2(i), docs/releasing.md#app-store-build).
/// Other builds never ask.
nonisolated enum VoiceAIConsent {
  static func isGiven(_ provider: ServerVoiceProvider) -> Bool {
    @Shared(.voiceAIConsent(provider)) var given
    return given
  }

  /// Only from a reducer (`VoiceFeature`'s `aiConsentAnswered`).
  static func record(_ provider: ServerVoiceProvider) {
    @Shared(.voiceAIConsent(provider)) var given
    guard !given else { return }
    $given.withLock { $0 = true }
  }

  /// Who hears the call, as the sheet names them.
  static func company(_ provider: ServerVoiceProvider) -> String {
    switch provider {
    case .openAI: "OpenAI"
    case .geminiLive: "Google"
    }
  }
}

extension VoiceFeature {
  /// The consent sheet's answer: Continue records it and starts the call;
  /// Not Now (or a swipe) backs out of the call.
  func answerAIConsent(_ agreed: Bool, _ state: inout State) -> Effect<Action> {
    guard let provider = state.pendingAIConsent else { return .none }
    state.pendingAIConsent = nil
    guard agreed else {
      haptics.play(.cancel)
      return .send(.delegate(.ended))
    }
    VoiceAIConsent.record(provider)
    return .send(.start)
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// The person agreed that calls may send audio to `provider`.
  nonisolated static func voiceAIConsent(_ provider: ServerVoiceProvider) -> Self {
    Self[.appStorage("voice-ai-consent-\(provider.rawValue)"), default: false]
  }
}

/// Before the first call to a provider: what it hears and where it goes,
/// with Continue and Not Now. Swiping it away is Not Now.
struct VoiceAIConsentSheet: View {
  let provider: ServerVoiceProvider
  let onAnswer: (Bool) -> Void

  private var company: String { VoiceAIConsent.company(provider) }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        Image(systemName: "waveform")
          .font(.title.weight(.semibold))
          .foregroundStyle(.tint)
          .frame(width: 56, height: 56)
          .background(.tint.opacity(0.15), in: .rect(cornerRadius: 14))
          .accessibilityHidden(true)
        Text("Voice Calls Use \(company)")
          .font(.title2.weight(.bold))
          .accessibilityAddTraits(.isHeader)
        Text("Voice calls send your microphone audio to \(company) through your OpenCode server, so it can hear you and answer. \(company) handles it under its own privacy policy.")
        Text("Dictation stays on this \(ThisDevice.name). You can turn Voice off in Settings at any time.")
          .foregroundStyle(.secondary)
        Link("Privacy Policy", destination: AppLinks.privacyPolicy)
          .font(.subheadline)
      }
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 24)
      .padding(.top, 32)
    }
    .scrollBounceBehavior(.basedOnSize)
    .safeAreaInset(edge: .bottom, spacing: 16) {
      VStack(spacing: 12) {
        Button { onAnswer(true) } label: {
          Text("Continue").frame(maxWidth: .infinity)
        }
        .openCodePrimaryButton()
        .accessibilityIdentifier("voice-consent-continue")
        Button { onAnswer(false) } label: {
          Text("Not Now").frame(maxWidth: .infinity)
        }
        .openCodeSecondaryButton()
        .accessibilityIdentifier("voice-consent-not-now")
      }
      .padding(.horizontal, 24)
      .padding(.bottom, 8)
    }
    .presentationDetents([.fraction(0.62), .large])
    .screenName("Voice Consent")
  }
}
