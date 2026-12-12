import ComposableArchitecture
import SwiftUI

/// The call's row in the composer's glass while an agent asks to see the
/// screen (`ios_voice_request_screen`): “Share Screen?”, its reason, ✕ and
/// Share. The row itself is gone before the picture is taken.
struct VoiceScreenRequestCard: View {
  let store: StoreOf<VoiceFeature>
  let request: ClientToolCall

  var body: some View {
    VoiceCallRowContent(
      systemImage: "rectangle.on.rectangle", title: "Share Screen?",
      detail: request.reason ?? "Voice wants to see your screen", detailLines: 2,
      spoken: spoken
    ) {
      VoiceCallRowIconButton(systemImage: "xmark", label: "Not Now") { store.send(.screenRequest(.notNowTapped)) }
        .accessibilityIdentifier("voice-screen-request-not-now")
      VoiceCallRowPrimaryButton(title: "Share") { store.send(.screenRequest(.shareTapped)) }
        .accessibilityHint("Sends a picture of this app to the agent")
        .accessibilityIdentifier("voice-screen-request-share")
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("voice-screen-request")
  }

  private var spoken: String {
    ["Needs your input. Voice wants to see your screen", request.reason].compactMap(\.self).joined(separator: ". ")
  }
}
