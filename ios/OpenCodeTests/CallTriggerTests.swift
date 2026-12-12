import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// What asked for each call is named in the log, and a resting grip can't
/// start one (docs/voice.md, The call composer).
@MainActor
struct CallTriggerTests {
  let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  let session = OpenCodeSession(id: "ses_grip", title: "Grip", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)

  private func voiceReady() -> SessionFeature.State {
    let state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.$voiceModeEnabled.withLock { $0 = true }
    state.$openAIAPIKey.withLock { $0 = "sk-test" }
    return state
  }

  private func reset(_ state: SessionFeature.State) {
    state.$voiceModeEnabled.withLock { $0 = false }
    state.$openAIAPIKey.withLock { $0 = nil }
  }

  @Test func eachTriggerHasItsOwnLogLine() {
    #expect(CallTrigger.raiseToTalk.logLine == "Call trigger: Raise to Talk")
    #expect(CallTrigger.drawer.logLine == "Call trigger: drawer call button")
    let origins: [SystemAction.Origin] = [.shortcut, .backgroundShortcut, .control, .quickAction, .other]
    let names = origins.map { CallTrigger.system($0).logLine }
    #expect(Set(names).count == origins.count, "Every system origin reads differently")
    #expect(CallTrigger.system(.shortcut).logLine.contains("Back Tap"))
  }

  @Test func systemSurfacesNameThemselves() {
    #expect(SessionEntity.lastViewed(in: nil).action(startsCall: true, origin: .shortcut)?.origin == .shortcut)
    #expect(SessionEntity.newSession(in: nil).action(startsCall: true, origin: .backgroundShortcut)?.origin == .backgroundShortcut)
    let quick = SystemQuickAction.action(type: SystemQuickAction.Kind.startCall.rawValue, userInfo: nil)
    #expect(quick?.origin == .quickAction)
    // Links never start calls, and stay unattributed.
    #expect(SystemAction(url: URL(string: "opencode://last-session")!)?.origin == .other)
  }

  @Test func onlyAQuickReleaseIsATap() {
    let down = Date(timeIntervalSince1970: 1_000)
    #expect(ComposerCallPress.isTap(began: down, released: down.addingTimeInterval(0.1)))
    #expect(ComposerCallPress.isTap(began: down, released: down.addingTimeInterval(0.34)))
    // Past the window: Stop doesn't stop.
    #expect(!ComposerCallPress.isTap(began: down, released: down.addingTimeInterval(0.35)))
    #expect(!ComposerCallPress.isTap(began: down, released: down.addingTimeInterval(0.7)))
    #expect(!ComposerCallPress.isTap(began: down, released: down.addingTimeInterval(1.5)))
    // No touch-down seen (a hardware key, assistive activation): a tap.
    #expect(ComposerCallPress.isTap(began: nil, released: down))
  }

  @Test func aDriftingThumbIsTimedFromTouchDown() {
    // Timing is the release minus the touch-down, nothing else: how far the
    // finger moved never resets it.
    let down = Date(timeIntervalSince1970: 1_000)
    for held in stride(from: 0.4, through: 2.0, by: 0.2) {
      #expect(!ComposerCallPress.isTap(began: down, released: down.addingTimeInterval(held)))
    }
  }

  @Test func onlyAQuickPressIsATap() {
    #expect(ComposerCallPress.tapWindow <= 0.35)
  }

  @Test func restartsNameThemselves() {
    #expect(CallTrigger.rejoin.logLine == "Call trigger: rejoin")
    #expect(CallTrigger.tryAgain.logLine == "Call trigger: try again")
  }
}
