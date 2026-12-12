import Foundation
import Testing
@testable import OpenCode

/// The call's status pill above the composer (`VoiceCallStatusCapsule`).
@MainActor
struct VoiceCallStatusTests {
  private func call(_ phase: VoiceFeature.State.Phase, reconnecting: Bool = false) -> VoiceFeature.State {
    var state = VoiceFeature.State(
      server: OpenCodeServer(url: "https://voice.example", username: "", password: ""),
      session: OpenCodeSession(id: "ses_voice", title: "Voice", projectID: "p", directory: "/project", updatedAt: .distantPast)
    )
    state.phase = phase
    state.isReconnecting = reconnecting
    return state
  }

  /// Only a reconnecting or lost call has a pill; connecting stays the orb's.
  @Test
  func thePillShowsOnlyReconnectingAndALostCall() {
    #expect(call(.live, reconnecting: true).composerStatus == .reconnecting)
    #expect(call(.endingAfterGoodbye(spoken: false), reconnecting: true).composerStatus == .reconnecting)
    #expect(call(.dropped).composerStatus == .failed)
    #expect(call(.live).composerStatus == nil)
    #expect(call(.connecting).composerStatus == nil)
    #expect(call(.ended).composerStatus == nil)
    // A call that couldn't start keeps its failure card, with its fix.
    #expect(call(.failed("No key")).composerStatus == nil)
  }

  /// The failed pill's menu, in order: Retry rejoins, Dismiss lets it go.
  @Test
  func theMenuRetriesOrDismisses() {
    #expect(VoiceCallStatusChoice.allCases == [.retry, .dismiss])
    #expect(VoiceCallStatusChoice.allCases.map(\.title) == ["Retry", "Dismiss"])
    #expect(VoiceCallStatusChoice.allCases.map(\.systemImage) == ["arrow.clockwise", "xmark"])
    #expect(VoiceCallStatusChoice.retry.action == .rejoinTapped)
    #expect(VoiceCallStatusChoice.dismiss.action == .endPressed)
  }
}
