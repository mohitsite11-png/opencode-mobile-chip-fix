import AVFoundation
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

struct VoiceUplinkWatchTests {
  private let t0 = Date(timeIntervalSince1970: 1_000)

  @Test func quickSendsStayHealthy() {
    var watch = VoiceUplinkWatch()
    for i in 0..<50 {
      let at = t0.addingTimeInterval(Double(i) * 0.1)
      watch.sendStarted(at: at)
      #expect(watch.sendFinished(at: at.addingTimeInterval(0.004)) == nil)
      #expect(watch.check(at: at.addingTimeInterval(0.05)) == nil)
    }
    #expect(!watch.isPoor)
  }

  @Test func aStuckSendIsPoorBeforeItReturnsThenRecoversAfterQuietSends() {
    var watch = VoiceUplinkWatch()
    watch.sendStarted(at: t0)
    #expect(watch.check(at: t0.addingTimeInterval(0.5)) == nil)
    #expect(watch.check(at: t0.addingTimeInterval(1.1)) == true)
    #expect(watch.check(at: t0.addingTimeInterval(2.0)) == nil, "reported once")
    // It finally goes out after 3.9 s (Kit's call), then sends are quick again.
    #expect(watch.sendFinished(at: t0.addingTimeInterval(3.9)) == nil)
    var recoveredAt: Double?
    for i in 1...60 {
      let at = t0.addingTimeInterval(3.9 + Double(i) * 0.1)
      watch.sendStarted(at: at)
      _ = watch.sendFinished(at: at.addingTimeInterval(0.004))
      if watch.check(at: at.addingTimeInterval(0.01)) == false { recoveredAt = 3.9 + Double(i) * 0.1; break }
    }
    let recovered = try? #require(recoveredAt)
    #expect((recovered ?? 0) >= 3.9 + VoiceUplinkWatch.recoverAfter - 0.01)
    #expect(!watch.isPoor)
  }

  @Test func aSlowFinishedSendIsPoor() {
    var watch = VoiceUplinkWatch()
    watch.sendStarted(at: t0)
    #expect(watch.sendFinished(at: t0.addingTimeInterval(1.8)) == true)
    #expect(watch.isPoor)
  }
}

nonisolated struct ReplyWatchCoreTests {
  nonisolated struct Step: Sendable {
    var event: ReplyWatch.Event
    var expectedEffects: [ReplyWatch.Effect]
  }

  nonisolated struct Scenario: Sendable, CustomTestStringConvertible {
    var name: String
    var initial: ReplyWatch
    var steps: [Step]
    var expectedWatchedIDs: [String]
    var expectedCompletedOutcomes: [ReplyWatch.Outcome]
    var testDescription: String { name }
  }

  private static let blogPrompt = ReplyWatch.Prompt(promptID: "msg_blog", sessionID: "ses_blog", title: "Blog game")
  private static let settledBlogPrompt = ReplyWatch.Prompt(
    promptID: "msg_blog",
    sessionID: "ses_blog",
    title: "Blog game",
    isFetchingSettledReply: true
  )

  private static var scenarios: [Scenario] {
    [
      Scenario(
        name: "stalled /wait rescued by SSE executionEnded",
        initial: ReplyWatch(callPhase: .live),
        steps: [
          Step(
            event: .sent([blogPrompt]),
            expectedEffects: [
              .log(.watchStarted(promptID: "msg_blog", sessionID: "ses_blog", title: "Blog game")),
              .startWait(blogPrompt),
            ]
          ),
          Step(
            event: .sseExecutionEnded(sessionID: "ses_blog"),
            expectedEffects: [
              .log(.settled(promptID: "msg_blog", title: "Blog game", source: .sse)),
              .fetchSettledReply(settledBlogPrompt, source: .sse),
            ]
          ),
          Step(
            event: .waitSucceeded(promptID: "msg_blog", reply: "Implemented the scoring loop."),
            expectedEffects: [
              .cancelWatch(promptID: "msg_blog"),
              .log(.resolved(promptID: "msg_blog", title: "Blog game", outcome: .replied("Implemented the scoring loop."))),
              .announce(sessionID: "ses_blog", promptIDs: ["msg_blog"], text: ReplyWatch.Outcome.replied("Implemented the scoring loop.").notice(for: "Blog game")),
              .findBackgroundWork(sessionID: "ses_blog", promptID: "msg_blog", title: "Blog game", turn: 0, reply: "Implemented the scoring loop."),
            ]
          ),
        ],
        expectedWatchedIDs: [],
        expectedCompletedOutcomes: [.replied("Implemented the scoring loop.")]
      ),
      Scenario(
        name: "finishing during a network blip fetches reply immediately when session is inactive",
        initial: ReplyWatch(callPhase: .live),
        steps: [
          Step(
            event: .sent([blogPrompt]),
            expectedEffects: [
              .log(.watchStarted(promptID: "msg_blog", sessionID: "ses_blog", title: "Blog game")),
              .startWait(blogPrompt),
            ]
          ),
          Step(
            event: .waitFailed(
              promptID: "msg_blog",
              .retryable("Couldn’t reach the OpenCode server"),
              sessionStillActive: false
            ),
            expectedEffects: [
              .log(.settled(promptID: "msg_blog", title: "Blog game", source: .snapshot)),
              .fetchSettledReply(settledBlogPrompt, source: .snapshot),
            ]
          ),
          Step(
            event: .waitSucceeded(promptID: "msg_blog", reply: "Finished during the blip."),
            expectedEffects: [
              .cancelWatch(promptID: "msg_blog"),
              .log(.resolved(promptID: "msg_blog", title: "Blog game", outcome: .replied("Finished during the blip."))),
              .announce(sessionID: "ses_blog", promptIDs: ["msg_blog"], text: ReplyWatch.Outcome.replied("Finished during the blip.").notice(for: "Blog game")),
              .findBackgroundWork(sessionID: "ses_blog", promptID: "msg_blog", title: "Blog game", turn: 0, reply: "Finished during the blip."),
            ]
          ),
        ],
        expectedWatchedIDs: [],
        expectedCompletedOutcomes: [.replied("Finished during the blip.")]
      ),
      Scenario(
        name: "off-screen session finishing over SSE while viewing another active session",
        initial: ReplyWatch(activeSessionIDs: ["ses_ios"], callPhase: .live),
        steps: [
          Step(
            event: .sent([blogPrompt]),
            expectedEffects: [
              .log(.watchStarted(promptID: "msg_blog", sessionID: "ses_blog", title: "Blog game")),
              .startWait(blogPrompt),
            ]
          ),
          Step(
            event: .sseExecutionEnded(sessionID: "ses_blog"),
            expectedEffects: [
              .log(.settled(promptID: "msg_blog", title: "Blog game", source: .sse)),
              .fetchSettledReply(settledBlogPrompt, source: .sse),
            ]
          ),
          Step(
            event: .waitSucceeded(promptID: "msg_blog", reply: "Off-screen work done."),
            expectedEffects: [
              .cancelWatch(promptID: "msg_blog"),
              .log(.resolved(promptID: "msg_blog", title: "Blog game", outcome: .replied("Off-screen work done."))),
              .announce(sessionID: "ses_blog", promptIDs: ["msg_blog"], text: ReplyWatch.Outcome.replied("Off-screen work done.").notice(for: "Blog game")),
              .findBackgroundWork(sessionID: "ses_blog", promptID: "msg_blog", title: "Blog game", turn: 0, reply: "Off-screen work done."),
            ]
          ),
        ],
        expectedWatchedIDs: [],
        expectedCompletedOutcomes: [.replied("Off-screen work done.")]
      ),
      Scenario(
        name: "catching up after a reconnect via active-session snapshot",
        initial: ReplyWatch(callPhase: .live),
        steps: [
          Step(
            event: .sent([blogPrompt]),
            expectedEffects: [
              .log(.watchStarted(promptID: "msg_blog", sessionID: "ses_blog", title: "Blog game")),
              .startWait(blogPrompt),
            ]
          ),
          Step(
            event: .reconnected,
            expectedEffects: [
              .refreshActiveSessions(source: .reconnect),
            ]
          ),
          Step(
            event: .activeSessionsSnapshot([], source: .reconnect),
            expectedEffects: [
              .log(.settled(promptID: "msg_blog", title: "Blog game", source: .reconnect)),
              .fetchSettledReply(settledBlogPrompt, source: .reconnect),
            ]
          ),
          Step(
            event: .waitSucceeded(promptID: "msg_blog", reply: "Caught up after reconnect."),
            expectedEffects: [
              .cancelWatch(promptID: "msg_blog"),
              .log(.resolved(promptID: "msg_blog", title: "Blog game", outcome: .replied("Caught up after reconnect."))),
              .announce(sessionID: "ses_blog", promptIDs: ["msg_blog"], text: ReplyWatch.Outcome.replied("Caught up after reconnect.").notice(for: "Blog game")),
              .findBackgroundWork(sessionID: "ses_blog", promptID: "msg_blog", title: "Blog game", turn: 0, reply: "Caught up after reconnect."),
            ]
          ),
        ],
        expectedWatchedIDs: [],
        expectedCompletedOutcomes: [.replied("Caught up after reconnect.")]
      ),
      Scenario(
        name: "session that ended earlier and then receives a new prompt before executionStarted starts a wait without announcing",
        initial: {
          var watch = ReplyWatch(activeSessionIDs: ["ses_blog"], callPhase: .live)
          watch.setSessionActive("ses_blog", false)
          return watch
        }(),
        steps: [
          Step(
            event: .sseExecutionEnded(sessionID: "ses_blog"),
            expectedEffects: []
          ),
          Step(
            event: .sent([blogPrompt]),
            expectedEffects: [
              .log(.watchStarted(promptID: "msg_blog", sessionID: "ses_blog", title: "Blog game")),
              .startWait(blogPrompt),
            ]
          ),
        ],
        expectedWatchedIDs: ["msg_blog"],
        expectedCompletedOutcomes: []
      ),
      Scenario(
        name: "duplicate completion is ignored",
        initial: ReplyWatch(callPhase: .live),
        steps: [
          Step(
            event: .sent([blogPrompt]),
            expectedEffects: [
              .log(.watchStarted(promptID: "msg_blog", sessionID: "ses_blog", title: "Blog game")),
              .startWait(blogPrompt),
            ]
          ),
          Step(
            event: .waitSucceeded(promptID: "msg_blog", reply: "First completion."),
            expectedEffects: [
              .cancelWatch(promptID: "msg_blog"),
              .log(.resolved(promptID: "msg_blog", title: "Blog game", outcome: .replied("First completion."))),
              .announce(sessionID: "ses_blog", promptIDs: ["msg_blog"], text: ReplyWatch.Outcome.replied("First completion.").notice(for: "Blog game")),
              .findBackgroundWork(sessionID: "ses_blog", promptID: "msg_blog", title: "Blog game", turn: 0, reply: "First completion."),
            ]
          ),
          Step(
            event: .waitSucceeded(promptID: "msg_blog", reply: "Duplicate completion."),
            expectedEffects: []
          ),
          Step(
            event: .sent([blogPrompt]),
            expectedEffects: []
          ),
        ],
        expectedWatchedIDs: [],
        expectedCompletedOutcomes: [.replied("First completion.")]
      ),
      Scenario(
        name: "call ending mid-watch cancels in-flight watches and ignores late replies",
        initial: ReplyWatch(callPhase: .live),
        steps: [
          Step(
            event: .sent([blogPrompt]),
            expectedEffects: [
              .log(.watchStarted(promptID: "msg_blog", sessionID: "ses_blog", title: "Blog game")),
              .startWait(blogPrompt),
            ]
          ),
          Step(
            event: .callPhaseChanged(.ended),
            expectedEffects: [
              .cancelWatch(promptID: "msg_blog"),
            ]
          ),
          Step(
            event: .waitSucceeded(promptID: "msg_blog", reply: "Too late."),
            expectedEffects: []
          ),
        ],
        expectedWatchedIDs: [],
        expectedCompletedOutcomes: []
      ),
    ]
  }

  @Test(arguments: scenarios)
  func replyWatchStateMachineScenarios(scenario: Scenario) {
    var state = scenario.initial
    for step in scenario.steps {
      let (next, effects) = state.transition(step.event)
      #expect(effects == step.expectedEffects)
      state = next
    }
    #expect(state.watched.map(\.promptID) == scenario.expectedWatchedIDs)
    #expect(state.completed.map(\.outcome) == scenario.expectedCompletedOutcomes)
  }

  @Test func statusSummaryReflectsLiveSessionRunStateTrackedWorkAndInFlightRequests() {
    let viewing = OpenCodeSession(id: "ses_ios", title: "OPENCODE IOS", projectID: "p", directory: "/Users/kit/opencode-ios", updatedAt: .distantPast)
    var watch = ReplyWatch(activeSessionIDs: ["ses_blog"], callPhase: .live)
    _ = watch.step(.sent([.init(promptID: "msg_blog", sessionID: "ses_blog", title: "Blog game")]))

    let idleViewing = watch.statusSummary(
      viewing: viewing,
      needsInput: false,
      draftDirectory: viewing.directory,
      hasDirectVoiceWork: false,
      otherDelegatorRequestsInFlight: 1,
      screen: .visible
    )
    #expect(idleViewing.contains("The user is viewing session \"OPENCODE IOS\" (id ses_ios, project opencode-ios, idle)."))
    #expect(idleViewing.contains("- \"Blog game\" (id ses_blog, prompt msg_blog): working (live status: active on server)."))
    #expect(idleViewing.contains("Other voice delegator requests currently in flight: 1."))

    watch.setSessionActive("ses_ios", true)
    let activeViewing = watch.statusSummary(
      viewing: viewing,
      needsInput: true,
      draftDirectory: viewing.directory,
      screen: .visible
    )
    #expect(activeViewing.contains("The user is viewing session \"OPENCODE IOS\" (id ses_ios, project opencode-ios, working). It is waiting on a pending request: the user's approval or answer goes through list_requests and answer_question or reply_permission, never send_message."))
  }
}
