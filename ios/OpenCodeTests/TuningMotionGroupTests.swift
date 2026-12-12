import Foundation
import Testing
@testable import OpenCode

/// The Tuning Panel's global Motion group and the Motion Playground (docs/motion.md §1).
struct TuningMotionGroupTests {
  @Test func theMotionGroupIsShownOnEveryScreen() {
    let registered = ["drawer", "catchUp", "composer", "session", "motion"]
    let contexts: [TuningContext] = [
      .session, .drawer, .catchUp, .settings, .motionPlayground, .transcriptPlayground, .sessionListPlayground,
      .catchUpPlayground, .composerPlayground, .onboardingPlayground, TuningContext("voice", groups: ["voice", "scope"]),
    ]
    for context in contexts {
      let shown = TuningPanelGroups.shown(registered: registered, context: context, showsAll: false, hidden: [])
      #expect(shown.contains("motion"), "\(context.id)")
      #expect(shown.filter { $0 == "motion" }.count == 1, "\(context.id) lists Motion once")
    }
    // After the screen's own groups; where a screen names Motion, in its own order.
    #expect(TuningPanelGroups.shown(registered: registered, context: .drawer, showsAll: false, hidden: []) == ["drawer", "motion"])
    #expect(TuningPanelGroups.shown(registered: registered, context: .settings, showsAll: false, hidden: []) == ["motion"])
    #expect(TuningPanelGroups.shown(registered: registered, context: .session, showsAll: false, hidden: []) == ["session", "motion", "composer"])
    #expect(TuningPanelGroups.shown(registered: registered, context: .drawer, showsAll: true, hidden: []) == ["drawer", "motion", "catchUp", "composer", "session"])
    // Only once its tunables are registered, and Hide Group still settles it away.
    #expect(TuningPanelGroups.shown(registered: ["drawer"], context: .drawer, showsAll: false, hidden: []) == ["drawer"])
    #expect(TuningPanelGroups.shown(registered: registered, context: .drawer, showsAll: false, hidden: ["motion"]) == ["drawer"])
    #expect(TuningContext.drawer.groups == ["drawer"], "a context's own groups stay its own")
    #expect(TuningContext.drawer.panelGroups == ["drawer", "motion"])
    #expect(TuningContext.session.panelGroups == TuningContext.session.groups)
  }

  @Test func theMotionPlaygroundIsListedAndOpensByName() {
    #expect(TuningPlayground.allCases.contains(.motion))
    #expect(TuningPlayground(argument: "motion") == .motion)
    #expect(TuningPlayground.motion.title == "Motion")
    #expect(TuningPlayground.motion.tuningContext == .motionPlayground)
    #expect(TuningContext.motionPlayground.groups == ["motion"])
  }

  @Test func theMacPageHighlightsTheMotionGroupToo() throws {
    let message = try JSONEncoder().encode(TuningPhoneMessage(.context(.motionPlayground)))
    let json = try #require(try JSONSerialization.jsonObject(with: message) as? [String: Any])
    #expect((json["context"] as? [String: Any])?["groups"] as? [String] == ["motion"])
    #expect(TuningContext.drawer.withGlobalGroups.groups == ["drawer", "motion"])
    #expect(TuningContext.drawer.withGlobalGroups.id == "drawer")
  }
}
