import Foundation

nonisolated extension DiagnosticsRecorder {
  func recordVoiceMark(_ name: String) {
    voiceLog.notice(name)
    recordMark(name, sessionID: nil)
  }

  func recordVoiceSocket(_ name: String, _ diagnostic: RealtimeTransportDiagnostic, error: (any Error)?) {
    voiceLog.notice("\(name) \(diagnostic.logSummary)")
    recordVoiceSocketEvent(
      name,
      domain: diagnostic.domain,
      code: diagnostic.code,
      closeCode: diagnostic.closeCode,
      underlyingDomain: diagnostic.underlyingDomain,
      underlyingCode: diagnostic.underlyingCode,
      closeReason: diagnostic.closeReason,
      errorCategory: error.map { _ in diagnostic.errorCategory }
    )
  }

  func recordVoiceLoss(
    expiredReason: String?,
    error: (any Error)?,
    defaultDomain: String,
    expiredDomain: String,
    connected: Bool
  ) {
    if let expiredReason {
      recordVoiceSocket(
        "voice_session_expired",
        RealtimeTransportDiagnostic(domain: expiredDomain, code: 0, closeReason: expiredReason),
        error: nil
      )
      return
    }
    let diagnostic = error.map { RealtimeTransportDiagnostic(error: $0) } ?? RealtimeTransportDiagnostic(domain: defaultDomain, code: 0)
    if diagnostic.closeCode == URLSessionWebSocketTask.CloseCode.goingAway.rawValue {
      recordVoiceSocket("voice_session_expired", diagnostic, error: nil)
    } else {
      // A socket the service never confirmed didn't connect; a confirmed one dropped.
      recordVoiceSocket(connected ? "voice_socket_dropped" : "voice_connect_failed", diagnostic, error: error)
    }
  }
}
