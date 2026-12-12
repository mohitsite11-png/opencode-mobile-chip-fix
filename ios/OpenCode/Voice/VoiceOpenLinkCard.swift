import ComposableArchitecture
import SwiftUI

/// The call's row in the composer's glass while an agent asks to open a
/// link on the phone (`ios_voice_open_url`): “Open Uber?”, its host, ✕ and
/// Open.
struct VoiceOpenLinkCard: View {
  let store: StoreOf<VoiceFeature>
  let request: ClientToolCall

  private var title: String { VoiceOpenLinkFeature.cardTitle(request.title) }
  private var host: String? {
    guard case let .success(url) = VoiceOpenLinkFeature.link(for: request) else { return nil }
    return VoiceOpenLinkFeature.displayHost(url)
  }

  var body: some View {
    VoiceCallRowContent(systemImage: "arrow.up.forward.app", title: title, detail: host, spoken: spoken) {
      VoiceCallRowIconButton(systemImage: "xmark", label: "Not Now") { store.send(.openLink(.notNowTapped)) }
        .accessibilityIdentifier("voice-open-link-not-now")
      VoiceCallRowPrimaryButton(title: "Open") { store.send(.openLink(.openTapped)) }
        .accessibilityHint("Opens the link in its app or Safari")
        .accessibilityIdentifier("voice-open-link-open")
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("voice-open-link")
  }

  private var spoken: String {
    ["Needs your input. \(title)", host].compactMap(\.self).joined(separator: " ")
  }
}
