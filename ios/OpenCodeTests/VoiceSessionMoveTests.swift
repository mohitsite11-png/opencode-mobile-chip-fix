import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// From Kit's Oct 24 call: switching sessions with the orb flashed “Now
/// talking in SEER”, “Now talking in HOME” (“I'm the one to switch
/// sessions”).
@MainActor
struct VoiceSessionMoveTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let home = OpenCodeSession(id: "ses_move_home", title: "HOME", projectID: "p", directory: "/Users/kit/home", updatedAt: .distantPast)
  private let seer = OpenCodeSession(id: "ses_move_seer", title: "SEER", projectID: "p", directory: "/Users/kit/seer", updatedAt: .distantPast)

  private func movedCall(reason: String) -> VoiceFeature.State {
    var voice = VoiceFeature.State(server: server, session: home)
    voice.phase = .live
    voice.retarget(to: seer, reason: reason, endedAt: Date(timeIntervalSince1970: 10))
    return voice
  }

  private func forgetTranscripts() {
    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord]
    $transcripts.withLock { records in
      for id in [home.id, seer.id] { records["\(server.id):\(id)"] = nil }
    }
  }

  private func retargetDelta(_ voice: VoiceFeature.State) async -> String? {
    let deltas = LockIsolated<[String?]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.voiceCall.retarget = {}
      $0.voiceCall.updateInstructions = { _, delta in deltas.withValue { $0.append(delta) } }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
    }
    await store.send(.targetChanged)
    await store.finish()
    return deltas.value.last ?? nil
  }

  @Test func aSwitchTheUserMadeIsQuietButTheModelStillHearsIt() async throws {
    defer { forgetTranscripts() }
    let voice = movedCall(reason: "you opened it")
    #expect(voice.unpromptedMove == nil, "No “Now talking in” notice")
    let delta = try #require(await retargetDelta(voice))
    #expect(delta.hasPrefix(VoiceInstructions.retargetPrefix))
    #expect(delta.contains("\"SEER\""))
    // Simon (Nov 25): not told the user is looking, a switch they made
    // still stays quiet; they picked the session.
    #expect(!voice.screenVisibility.userSeesScreen)
    #expect(delta.contains("knows where they are: don't announce or mention the move"))
    #expect(!delta.contains("name the session you're on now"))

    var looking = voice
    looking.userLooking = true
    let seen = try #require(await retargetDelta(looking))
    #expect(seen.contains("knows where they are: don't announce or mention the move"))
  }

  @Test func aMoveTheUserDidntMakeIsNoticed() async throws {
    defer { forgetTranscripts() }
    let voice = movedCall(reason: VoiceFeature.State.MoveReason.agentSwitched)
    #expect(voice.unpromptedMove == voice.moves)
    let delta = try #require(await retargetDelta(voice))
    #expect(delta.contains("The call moved because the voice agent switched"))
    #expect(!delta.contains("don't announce"))

    // The user switching back is their own again.
    var back = voice
    back.retarget(to: home, reason: "you opened it", endedAt: Date(timeIntervalSince1970: 20))
    #expect(back.unpromptedMove == nil)
  }
}
