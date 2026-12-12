#if DEBUG
import ComposableArchitecture
import SwiftUI

/// UI tests post these Darwin notifications to start a call while something
/// covers the call button.
enum VoiceLabTrigger: String, CaseIterable {
  case startCall = "ai.opencode.lab.voice-start"
  /// Raise to Talk's detector firing: the simulator has no proximity sensor.
  case raiseToEar = "ai.opencode.lab.voice-raise"
  /// A hang-up from outside the call's own controls, such as the Live
  /// Activity's End or the agent ending the call.
  case endCall = "ai.opencode.lab.voice-end"
  /// An agent's `ios_voice_play_audio` (Audio in Calls), with the lab's silent player.
  case playAudio = "ai.opencode.lab.voice-play-audio"

  var notification: Notification.Name { Notification.Name("OpenCodeLab." + rawValue) }

  /// Forwards the Darwin notifications to the main thread's notification center, once.
  static let bridge: Void = LabDarwinNotifications.forward(allCases.map(\.rawValue)) { Notification.Name("OpenCodeLab." + $0) }
}

/// The visible session acts on the voice lab triggers.
struct VoiceLabTriggers: ViewModifier {
  let store: StoreOf<SessionFeature>
  let isEnabled: Bool

  func body(content: Content) -> some View {
    if isEnabled, VoiceLabDemo.isEnabled {
      content
        .onAppear { VoiceLabTrigger.bridge }
        .onReceive(NotificationCenter.default.publisher(for: VoiceLabTrigger.startCall.notification)) { _ in
          if store.voice == nil { store.send(.voiceTapped) }
        }
        .onReceive(NotificationCenter.default.publisher(for: VoiceLabTrigger.raiseToEar.notification)) { _ in
          store.send(.raisedToEar)
        }
        .onReceive(NotificationCenter.default.publisher(for: VoiceLabTrigger.endCall.notification)) { _ in
          store.send(.voice(.presented(.endPressed)))
        }
        .onReceive(NotificationCenter.default.publisher(for: VoiceLabTrigger.playAudio.notification)) { _ in
          let call = ClientToolCall(connection: ClientToolCall.labConnection, id: .number(1), tool: .voicePlayAudio, url: "https://example.com/audio/night-drive.mp3", title: "Night Drive")
          store.send(.voice(.presented(.callAudio(.playRequested(call)))))
        }
    } else {
      content
    }
  }
}
#endif
