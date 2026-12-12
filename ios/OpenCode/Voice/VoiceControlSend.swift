import Foundation

nonisolated enum VoiceControlSend {
  /// Never include the command payload or an error's localized description.
  static func recordFailure(_ name: StaticString, error: any Error) {
    let diagnostic = RealtimeTransportDiagnostic(error: error)
    AppLog.voice.error("voice_control_send_failed command=\(name) \(diagnostic.logSummary)")
  }
}
