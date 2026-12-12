import ComposableArchitecture
import SwiftUI

/// The call's row in the composer's glass while audio plays on the call
/// (Audio in Calls): its title, then Pause (or Play) and Stop.
struct VoiceCallAudioRow: View {
  let store: StoreOf<VoiceFeature>
  let track: CallAudioTrack

  var body: some View {
    VoiceCallRowContent(systemImage: "music.note", title: track.title, detail: isPaused ? "Paused" : "Playing on the call") {
      VoiceCallRowIconButton(systemImage: isPaused ? "play.fill" : "pause.fill", label: isPaused ? "Play Audio" : "Pause Audio") {
        store.send(.callAudio(isPaused ? .resumeTapped : .pauseTapped))
      }
      .accessibilityIdentifier("voice-audio-pause")
      VoiceCallRowIconButton(systemImage: "stop.fill", label: "Stop Audio") { store.send(.callAudio(.stopTapped)) }
        .accessibilityIdentifier("voice-audio-stop")
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("voice-audio-row")
  }

  private var isPaused: Bool { store.callAudio.isPaused }
}
