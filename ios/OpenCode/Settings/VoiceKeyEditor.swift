#if !APP_STORE
import ComposableArchitecture
import SwiftUI

/// The selected model's provider key, its reveal button and Verify: under
/// Grok's xAI Key row, and on Your OpenAI Account.
struct VoiceKeyEditor: View {
  let store: StoreOf<VoiceSettingsFeature>
  var send: (HomeFeature.SettingsAction) -> Void
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  var body: some View {
    let keyInput = HStack(spacing: 8) {
      Group {
        if store.revealsKey {
          TextField(store.activeProvider.keyPlaceholder, text: apiKeyBinding)
            .font(.subheadline.monospaced())
        } else {
          SecureField(store.activeProvider.keyPlaceholder, text: apiKeyBinding)
        }
      }
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .textContentType(.password)
      .accessibilityIdentifier("voice-api-key-field")

      Button {
        store.send(.toggleRevealKeyTapped)
      } label: {
        Image(systemName: store.revealsKey ? "eye.slash" : "eye")
          .font(.body)
          .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
          .frame(width: 44, height: 44)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .foregroundStyle(.secondary)
      .accessibilityLabel(store.revealsKey ? "Hide key" : "Show key")
      .accessibilityShowsLargeContentViewer {
        Label(store.revealsKey ? "Hide key" : "Show key", systemImage: store.revealsKey ? "eye.slash" : "eye")
      }
    }
    let verifyButton = Button("Verify") {
      store.send(.verifyKeyTapped)
    }
    .buttonStyle(.bordered)
    .controlSize(.small)
    .frame(minHeight: 44)
    .disabled(store.activeAPIKey.isEmpty || store.isCheckingKey)
    .accessibilityIdentifier("voice-verify-key-button")

    return VStack(alignment: .leading, spacing: 8) {
      if dynamicTypeSize.isAccessibilitySize {
        VStack(alignment: .leading, spacing: 8) {
          keyInput
          verifyButton
        }
      } else {
        HStack(spacing: 8) {
          keyInput
          verifyButton
        }
      }

      if let error = store.keyVerificationError {
        Label(error, systemImage: "exclamationmark.circle.fill")
          .font(.footnote)
          .foregroundStyle(.red)
          .textSelection(.enabled)
          .accessibilityIdentifier("voice-key-error")
      }
    }
  }

  private var apiKeyBinding: Binding<String> {
    let provider = store.activeProvider
    return Binding(
      get: { store.voiceEngine.apiKey(openAI: store.openAIAPIKey, xAI: store.xaiAPIKey) ?? "" },
      set: { value in
        store.send(.apiKeyEdited(value))
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = trimmed.isEmpty ? nil : trimmed
        switch provider {
        case .openAI: send(.openAIAPIKeyChanged(saved))
        case .xAI: send(.xaiAPIKeyChanged(saved))
        }
      }
    )
  }
}
#endif
