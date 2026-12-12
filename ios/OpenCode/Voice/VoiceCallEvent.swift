import Foundation

/// Semantic view of one call: what was said, what the model asked for, and
/// how the audio path is doing. Bytes, base64, and timing stay below this.
nonisolated enum VoiceCallEvent: Equatable, Sendable {
  case connected
  case userSpeechStarted
  case userTranscript(itemID: String, text: String, final: Bool)
  case assistantDelta(itemID: String?, delta: String)
  case assistantDone(itemID: String?, text: String)
  case assistantPlaybackFinished
  case functionCall(callID: String, name: String, arguments: RealtimeJSON)
  /// GPT-Live delegated to its Responses backend (Server Voice): the
  /// delegator runs there, and its tool calls come back through the call.
  case serverDelegation(callID: String)
  case audioInterrupted
  case audioResumed
  case routeChanged
  /// The session dropped and a replacement is being opened.
  case reconnecting
  case reconnected
  /// Microphone audio is backing up on the way out (true), or flowing again.
  case connectionPoor(Bool)
  case serviceError(String)
}
