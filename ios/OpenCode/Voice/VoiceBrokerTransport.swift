import Dependencies
import Foundation

/// A session an OpenCode server brokers on its own key (Server Voice). This
/// layer handles SDP replies, never microphone, speaker, audio formats or RTP;
/// backend instructions stay on the data channel.
nonisolated struct VoiceBrokerTransport: Sendable {
  var server: OpenCodeServer

  init(server: OpenCodeServer) {
    self.server = server
  }

  init?(config: LiveSessionConfig) {
    guard let server = config.serverVoice else { return nil }
    self.server = server
  }

  /// The SDP answer.
  func exchange(config: LiveSessionConfig, sdp: String) async throws -> String {
    try await exchange(
      model: config.model, session: config.sessionPayload(includeAudioFormat: false),
      sdp: sdp, dcid: Int(LiveRTC.dataChannelID)
    )
  }

  /// A refusal keeps its status: 0 when the server didn't answer, 404 when it
  /// has no voice route.
  func exchange(model: String, session: RealtimeJSON?, sdp: String, dcid: Int?) async throws -> String {
    @Dependency(\.serverVoice) var serverVoice
    do {
      try Task.checkCancellation()
      let request = ServerVoiceSessionRequest(
        model: model, session: session, transport: .webrtc(sdp: sdp, dcid: dcid)
      )
      guard case let .webrtc(answer) = try await serverVoice.createSession(server, request) else {
        throw ServerVoiceError.invalidResponse
      }
      return answer
    } catch let error as CancellationError {
      throw error
    } catch let error as ServerVoiceError {
      let status: Int = if case let .rejected(code, _) = error { code } else if error == .unsupportedRoute { 404 } else { 0 }
      throw LiveRTCRejected(status: status, message: error.localizedDescription)
    } catch {
      throw LiveRTCRejected(status: 0, message: ServerVoiceError.formattedMessage(serverMessage: error.localizedDescription, statusCode: 0))
    }
  }
}
