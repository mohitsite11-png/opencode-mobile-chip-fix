import Sharing
import SwiftUI

/// Beneath the Sound Effects switch while it's on: how loud the sounds play,
/// and whether a send plays one.
struct SoundEffectsSettingsRows: View {
  var send: (HomeFeature.SettingsAction) -> Void = { _ in }
  @Shared(.soundEffectsVolume) private var volume
  @Shared(.soundEffectsSend) private var sendSound

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      LabeledContent("Volume", value: percent)
      Slider(
        value: Binding { volume } set: { send(.soundEffectsVolumeChanged($0)) },
        in: 0...1, step: 0.1
      ) {
        Text("Volume")
      } minimumValueLabel: {
        Image(systemName: "speaker.fill").accessibilityHidden(true)
      } maximumValueLabel: {
        Image(systemName: "speaker.wave.3.fill").accessibilityHidden(true)
      }
      .accessibilityLabel("Sound effects volume")
      .accessibilityValue(percent)
    }
    .accessibilityIdentifier("sound-effects-volume")

    Toggle("Send Sound", isOn: Binding { sendSound } set: { send(.soundEffectsSendChanged($0)) })
      .accessibilityIdentifier("sound-effects-send")
  }

  private var percent: String { volume.formatted(.percent.precision(.fractionLength(0))) }
}
