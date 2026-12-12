import ComposableArchitecture
import Testing
@testable import OpenCode

/// Uses only APIs present before the resolver, so it also runs on the base commit.
@MainActor
struct VoiceRoutingBaselineTests {
  @Test func aServerNeverHidesGroksPhoneKey() {
    let state = VoiceSettingsFeature.State()
    let engine = state.voiceEngine
    let provider = state.serverVoiceProvider
    defer {
      state.$voiceEngine.withLock { $0 = engine }
      state.$serverVoiceProvider.withLock { $0 = provider }
    }
    state.$voiceEngine.withLock { $0 = .grok }
    for provider in ServerVoiceProvider.allCases {
      state.$serverVoiceProvider.withLock { $0 = provider }
      #expect(state.keySource == .phone(.xAI))
      #expect(state.keyRowTitle == "xAI Key")
    }
  }
}
