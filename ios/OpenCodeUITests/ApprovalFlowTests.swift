import Foundation
import XCTest

/// Runs the installed app against scripts/approval-fixture.py. Only the fixture
/// and the DEBUG saved-server connection are seeded: selecting, typing,
/// dismissing and replying use real UI.
@MainActor
final class ApprovalFlowTests: FixtureUITestCase {
  /// Dictation speaks scripted words through the real composer machinery.
  override var launchEnvironment: [String: String] {
    super.launchEnvironment.merging([
      "OPENCODE_LAB_DICTATION": "1",
      "OPENCODE_LAB_DICTATION_TEXT": dictatedAnswer,
    ]) { $1 }
  }

  private let dictatedAnswer = "Draft it and I’ll post it after lunch"

  func testQuestionThenPermissionDockForTheSubagentWithExactPayloads() async throws {
    try await start(mode: "normal")
    capture("01-question-dock")
    // A subagent's request names it.
    XCTAssertTrue(text(containing: "UI checks").waitForExistence(timeout: 5))
    try answerQuestion("Keyboard, scrolling, and safe permission actions")
    capture("02-question-keyboard-and-free-response")
    tap(button("request-send"))

    let answer = try await waitForPosts(1).posts[0]
    assertForm(answer, answer: ["q0": .string("Use native controls"), "q1": .string("Keyboard, scrolling, and safe permission actions")])
    // The permission takes the dock next.
    XCTAssertTrue(button("request-allow-once").waitForExistence(timeout: 8))
    XCTAssertFalse(button("request-review-close").exists)
    // Folded to a summary; expanded, the long permission measures afresh
    // after the short page before it: its body takes the dock's full
    // scrolling height, and every path is reachable.
    XCTAssertLessThan(requestDock.frame.height, 340)
    tap(button("request-summary"))
    try await waitUntil { self.requestDock.frame.height > 340 }
    capture("03-permission-long-command")
    let lastResource = text(containing: "LongResourceName12.swift")
    reveal(lastResource)
    XCTAssertTrue(lastResource.isHittable)
    capture("04-permission-last-resource")
    tap(button("request-allow-once"))

    let state = try await waitForPosts(2)
    assertPermission(state.posts[1], reply: "once")
    XCTAssertEqual(state.posts.filter(\.accepted).count, 2)
    XCTAssertTrue(state.pendingFormIDs.isEmpty)
    XCTAssertTrue(state.pendingPermissionIDs.isEmpty)
    try await waitUntil { !self.requestDock.exists }
    XCTAssertTrue(answerField(named: "Message").waitForExistence(timeout: 5))
    capture("05-all-requests-complete")
  }

  func testDockKeepsTheSelectedAnswerAcrossPages() async throws {
    try await start(mode: "question")
    tap(button("Use native controls"))
    XCTAssertTrue(app.staticTexts["What should we verify?"].waitForExistence(timeout: 5))
    tap(button("request-back"))
    let choice = button("Use native controls")
    try await waitUntil { choice.exists && choice.isSelected }
    capture("06-dock-back-keeps-answer")
    tap(button("request-next"))
    try enterAnswer("Draft survives paging")
    tap(button("request-send"))
    let state = try await waitForPosts(1)
    assertForm(state.posts[0], answer: ["q0": .string("Use native controls"), "q1": .string("Draft survives paging")])
  }

  func testQueueCanReviewPermissionBeforeQuestion() async throws {
    try await start(mode: "normal")
    tap(button("request-queue"))
    tap(app.buttons["Shell"])
    XCTAssertTrue(button("request-allow-once").waitForExistence(timeout: 5))
    capture("07-selected-permission-in-queue")
    decline("deny")
    assertPermission(try await waitForPosts(1).posts[0], reply: "reject")
    XCTAssertTrue(button("Use native controls").waitForExistence(timeout: 8))
    decline("dismiss")
    assertFormCancellation(try await waitForPosts(2).posts[1])
  }

  /// The request bar's mic and its Deny, Next or Send keep to their own
  /// slots for VoiceOver too: a plain button beside the gesture-backed mic
  /// once reported a frame spanning both (OC-465).
  func testRequestBarControlsKeepTheirAccessibilityFramesBesideTheMic() async throws {
    for (mode, trailing) in [("permission-no-save", ["request-deny"]), ("normal", ["request-next", "request-send"])] {
      try await start(mode: mode)
      let control = app.buttons.matching(NSPredicate(format: "identifier IN %@", trailing)).firstMatch
      let mic = app.buttons["Dictate message"]
      XCTAssertTrue(control.waitForExistence(timeout: 8), "\(mode): \(trailing) exists")
      XCTAssertTrue(mic.waitForExistence(timeout: 3), "\(mode): the mic exists")
      try await Task.sleep(for: .seconds(0.8))
      XCTAssertLessThanOrEqual(mic.frame.maxX, control.frame.minX + 0.5,
                               "\(mode): the mic (\(mic.frame)) stays clear of \(trailing) (\(control.frame))")
      XCTAssertEqual(mic.frame.midY, control.frame.midY, accuracy: 1, "\(mode): the mic and \(trailing) share a row")
    }
  }

  func testPermissionWithoutSavePatternsCannotBeAlwaysAllowed() async throws {
    try await start(mode: "permission-no-save")
    XCTAssertTrue(button("request-deny").waitForExistence(timeout: 5))
    XCTAssertFalse(button("request-always").exists)
    capture("08-permission-without-save-patterns")
    decline("deny")
    assertPermission(try await waitForPosts(1).posts[0], reply: "reject")
  }

  func testAlwaysAllowShowsItsScopeThenSends() async throws {
    try await start(mode: "permission")
    capture("09-always-allow")
    // The scope is the button's value; a tap shows it, and the popover's
    // Always Allow gives it.
    XCTAssertEqual(button("request-always").value as? String, "xcodebuild test *, /fixture/approval-playground/OpenCode/Features/Approvals/*")
    tap(button("request-always"))
    let confirm = button("request-always-confirm")
    XCTAssertTrue(confirm.waitForExistence(timeout: 3))
    XCTAssertTrue(app.staticTexts["/fixture/approval-playground/OpenCode/Features/Approvals/*"].exists)
    let unsent = try await fixtureState().posts
    XCTAssertTrue(unsent.isEmpty, "Nothing is sent before the confirm")
    tap(confirm)
    assertPermission(try await waitForPosts(1).posts[0], reply: "always")
  }

  /// A long scope reads in full before it's given: every pattern whole,
  /// the list scrolling above a confirm that stays in reach.
  func testLongScopeReadsInFullBeforeAlwaysAllow() async throws {
    try await start(mode: "permission-long-scope", launchArguments: interfaceStyleArguments("dark"))
    tap(button("request-always"))
    let confirm = button("request-always-confirm")
    XCTAssertTrue(confirm.waitForExistence(timeout: 3))
    try await beat(0.8)
    capture("long-scope-popover")
    let list = app.scrollViews["request-scope-list"]
    XCTAssertTrue(list.exists)
    for pattern in Self.longScope {
      XCTAssertTrue(list.staticTexts[pattern].exists, "Shown whole: \(pattern)")
    }
    // The longest wraps rather than truncating: taller than one line.
    let longest = list.staticTexts[Self.longScope[0]]
    XCTAssertGreaterThan(longest.frame.height, 30)
    XCTAssertTrue(confirm.isHittable, "Confirm in reach above the scrolled list")
    // The last pattern scrolls into view with confirm still in reach (a
    // popover's scroll view won't take `swipeUp`, so drag it).
    let last = list.staticTexts[Self.longScope.last!]
    XCTAssertGreaterThan(last.frame.maxY, list.frame.maxY, "The list scrolls")
    let origin = app.coordinate(withNormalizedOffset: .zero)
    let from = origin.withOffset(CGVector(dx: list.frame.midX, dy: list.frame.maxY - 16))
    from.press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: list.frame.midX, dy: list.frame.minY + 8)), withVelocity: .fast, thenHoldForDuration: 0.2)
    try await waitUntil(timeout: 3) { last.frame.maxY <= list.frame.maxY + 1 }
    XCTAssertTrue(confirm.isHittable)
    XCTAssertLessThanOrEqual(confirm.frame.maxY, app.frame.maxY)
    tap(confirm)
    assertPermission(try await waitForPosts(1).posts[0], reply: "always")
  }

  /// `LONG_SCOPE` in scripts/approval-fixture.py.
  private static let longScope = [
    "xcodebuild test -project OpenCode.xcodeproj -scheme OpenCode -destination 'platform=iOS Simulator,name=iPhone 17 Pro Max' *",
    "/fixture/approval-playground/OpenCode/Features/Approvals/Generated/Fixtures/Snapshots/VeryLongDirectoryNameThatKeepsGoing/*",
    "git status *",
    "git diff *",
    "swift build *",
    "bun scripts/board.ts *",
    "/fixture/approval-playground/scripts/*",
    "/fixture/approval-playground/TestPlans/*",
  ]

  func testEmptyPermissionResourcesStillHaveSafeActions() async throws {
    try await start(mode: "permission-empty")
    XCTAssertTrue(button("request-deny").waitForExistence(timeout: 5))
    XCTAssertFalse(button("request-always").exists)
    capture("10-empty-permission-resources")
    tap(button("request-allow-once"))
    assertPermission(try await waitForPosts(1).posts[0], reply: "once")
  }

  /// The fixture refuses the first reply with a 500, which the app doesn't
  /// repeat on its own (it would quietly send again after a 503).
  func testRefusedSubmitPreservesAnswerUntilRetry() async throws {
    try await start(mode: "submit-failure")
    try answerQuestion("Keep this answer after a failed send")
    tap(button("request-send"))
    let failed = try await waitForPosts(1)
    XCTAssertEqual(failed.posts[0].status, 500)
    XCTAssertFalse(failed.posts[0].accepted)
    XCTAssertEqual(failed.pendingFormIDs, [formID])
    let error = text(containing: "Couldn’t send answer")
    XCTAssertTrue(error.waitForExistence(timeout: 5))
    capture("11-submit-failure-answer-retained")
    // Cross the real app's two-second pending-request refresh interval. A
    // successful refresh must not erase an unresolved submission error.
    try await Task.sleep(for: .milliseconds(2500))
    XCTAssertTrue(error.exists)
    XCTAssertTrue(button("request-send").isHittable)
    XCTAssertEqual(answerField(named: "Your answer").value as? String, "Keep this answer after a failed send")
    tap(button("request-send"))
    let retried = try await waitForPosts(2)
    XCTAssertEqual(retried.posts.map(\.status), [500, 204])
    XCTAssertEqual(retried.posts[0].payload, retried.posts[1].payload)
    assertForm(retried.posts[1], answer: ["q0": .string("Use native controls"), "q1": .string("Keep this answer after a failed send")])
    try await waitUntil { !self.requestDock.exists }
    XCTAssertTrue(answerField(named: "Message").waitForExistence(timeout: 5))
    capture("12-submit-retry-succeeded")
  }

  /// p229: a drag down on the docked question folds it to a bar above the
  /// composer, a tap on the bar brings it back, and a refused send reads one
  /// quiet line with Send turned Retry.
  func testDockedQuestionFoldsToItsBarAndAFailedSendOffersRetry() async throws {
    try await start(mode: "submit-failure", launchArguments: interfaceStyleArguments("dark"))
    let choice = button("Use native controls")
    XCTAssertTrue(choice.waitForExistence(timeout: 5))
    try await waitUntilStill([requestDock])
    try await beat()
    capture("p229-01-open")

    let caption = requestDock.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.04))
    caption.press(forDuration: 0.05, thenDragTo: caption.withOffset(CGVector(dx: 0, dy: 240)), withVelocity: 500, thenHoldForDuration: 0.05)
    let expand = app.buttons["request-expand"]
    XCTAssertTrue(expand.waitForExistence(timeout: 3))
    try await waitUntilStill([requestDock])
    XCTAssertFalse(choice.isHittable)
    capture("p229-02-folded")

    // Folded, the dock still holds the question: the composer stays its answer.
    try await beat()
    tap(expand)
    try await waitUntil { choice.isHittable }
    try await waitUntilStill([requestDock])
    capture("p229-03-open-again")

    try answerQuestion("Keep this answer after a failed send")
    tap(button("request-send"))
    _ = try await waitForPosts(1)
    XCTAssertTrue(text(containing: "Couldn’t send answer").waitForExistence(timeout: 5))
    try await waitUntil { self.app.buttons["request-send"].label == "Retry" }
    try await beat()
    capture("p229-04-failed")
  }

  func testRemovedPromptCannotSubmitStaleAnswer() async throws {
    try await start(mode: "question")
    try answerQuestion("Do not send after this request expires")
    // Simulates another client settling this server-owned request. No UI or
    // application state is touched; the app sees its ordinary REST/SSE update.
    try await reset(mode: "expired")
    try await waitUntil { !self.requestDock.exists }
    XCTAssertTrue(answerField(named: "Message").waitForExistence(timeout: 5))
    let state = try await fixtureState()
    XCTAssertTrue(state.posts.isEmpty)
    XCTAssertTrue(state.pendingFormIDs.isEmpty)
    capture("13-prompt-expired")
  }

  func testInitialFetchFailureShowsRetryAndRecoversOnRefresh() async throws {
    // The fixture's reads fail with a 500, which the app doesn't repeat on
    // its own, so the error settles after the dock's single quiet retry.
    try await start(mode: "initial-fetch-failure", expectsReview: false)
    let error = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "HTTP 500")).firstMatch
    XCTAssertTrue(error.waitForExistence(timeout: 8))
    capture("14-initial-fetch-failure")
    let retry = app.buttons["request-load-error"]
    XCTAssertTrue(retry.waitForExistence(timeout: 5))
    // Exercise retry while the server still fails, so reconciliation cannot
    // replace this button between checking it and tapping its snapshot.
    tap(retry)
    XCTAssertTrue(error.exists)
    // Recover without an SSE event; the normal REST refresh must discover it.
    try await reset(mode: "question", emitEvent: false)
    try await waitForRequestDock()
    XCTAssertTrue(button("Use native controls").waitForExistence(timeout: 5))
    capture("15-fetch-recovered")
    let state = try await fixtureState()
    XCTAssertTrue(state.posts.isEmpty)
  }

  func testNoOptionsAllowsFreeResponse() async throws {
    try await start(mode: "empty-options")
    XCTAssertTrue(app.staticTexts["What should we verify?"].exists)
    XCTAssertFalse(button("request-send").isEnabled, "Send waits for an answer")
    capture("16-free-response-empty")
    try enterAnswer("A freely typed answer with no predefined options")
    // The dock stands clear of the keyboard, like the composer.
    let keyboard = app.keyboards.firstMatch
    try await waitUntil { keyboard.exists && keyboard.frame.minY - self.requestDock.frame.maxY >= 6 }
    capture("17-free-response-keyboard")
    tap(button("request-send"))
    assertForm(try await waitForPosts(1).posts[0], answer: ["q0": .string("A freely typed answer with no predefined options")])
  }

  func testManyOptionsScrollAndKeepMultipleSelections() async throws {
    try await start(mode: "many-options")
    tap(button("Check 01"))
    try await waitUntil { self.button("Check 01").isSelected }
    capture("18-many-options-first-selection")
    tap(button(lastOption))
    try await waitUntil { self.button(self.lastOption).isSelected }
    capture("19-many-options-long-last-option")
    tap(button("request-send"))
    assertForm(try await waitForPosts(1).posts[0], answer: ["q0": .strings(["Check 01", lastOption])])
  }

  func testEmptyQuestionCanBeDismissedWithoutInventingAnswers() async throws {
    // Deliberately malformed server data: Core normally requires a nonempty
    // fields array. Keep an escape hatch instead of a blank blocking dock.
    try await start(mode: "empty-question")
    capture("20-empty-question")
    decline("dismiss")
    assertFormCancellation(try await waitForPosts(1).posts[0])
  }

  // MARK: Reasons

  func testDenyingWithAReasonTellsTheAgentWhatToDoInstead() async throws {
    try await start(mode: "lab-shell", sessionTitle: "Approval playground")
    XCTAssertTrue(text(containing: "rm -rf .lab-output").waitForExistence(timeout: 5))
    // The panel names the action with the tool's own description.
    XCTAssertTrue(text(containing: "Clear the old lab output").exists)
    // One step: the reason goes in the composer's row, beside Deny.
    let reason = answerField(named: "Reason")
    XCTAssertTrue(reason.waitForExistence(timeout: 5))
    reason.tap()
    reason.typeText("Write the new run to .lab-output/run-2")
    capture("21-deny-with-reason")
    tap(button("request-deny"))
    let post = try await waitForPosts(1).posts[0]
    XCTAssertEqual(post.path, "/api/session/\(rootID)/permission/\(permissionID)/reply")
    XCTAssertEqual(post.payload?.decision, "reject")
    XCTAssertEqual(post.payload?.message, "Write the new run to .lab-output/run-2")
    try await waitUntil { !self.requestDock.exists }
    // The denied call reads as an answer, not a failure.
    let group = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Used")).firstMatch
    try await waitUntil(timeout: 8) { group.label.hasSuffix(", Denied") }
    XCTAssertFalse(group.label.contains("Failed"))
    capture("22-denied-row")
  }

  func testDismissingWithAReasonSendsItWithTheCancellation() async throws {
    try await start(mode: "dinner")
    decline("dismiss", reason: "Draft it, I’ll send it myself")
    let post = try await waitForPosts(1).posts[0]
    XCTAssertEqual(post.method, "DELETE")
    XCTAssertEqual(post.path, "/api/session/\(rootID)/form/\(formID)")
    XCTAssertEqual(post.message, "Draft it, I’ll send it myself")
    let row = app.buttons["transcript-question"]
    XCTAssertTrue(row.waitForExistence(timeout: 8))
    XCTAssertEqual(row.label, "Send in Slack, Dismissed")
    capture("23-dismissed-row")
  }

  // MARK: Scenarios

  /// Every request type, docked then settled, in light and dark. The
  /// captures are the dock's review gallery.
  func testEveryRequestTypeDocksAndSettlesQuietly() async throws {
    let appearances = ProcessInfo.processInfo.environment["OPENCODE_DOCK_APPEARANCES"].map { $0.split(separator: ",").map(String.init) } ?? ["light", "dark"]
    for appearance in appearances {
      for mode in ["dinner", "dinner-multi", "dinner-text", "dinner-three", "lab-shell", "lab-edit"] {
        try await start(mode: mode, launchArguments: interfaceStyleArguments(appearance))
        capture("dock-\(mode)-\(appearance)")
        switch mode {
        case "dinner":
          tap(button("Bring Slack forward"))
          capture("dock-\(mode)-selected-\(appearance)")
          tap(button("request-send"))
        case "dinner-multi":
          tap(button("Vegetarian count"))
          tap(button("Parking"))
          let field = answerField(named: "Your answer")
          field.tap()
          field.typeText("Sam: tree nuts")
          capture("dock-\(mode)-other-keyboard-\(appearance)")
          tap(button("request-send"))
        case "dinner-text":
          try enterAnswer("7:50")
          capture("dock-\(mode)-keyboard-\(appearance)")
          tap(button("request-send"))
        case "dinner-three":
          tap(button("Bring Slack forward"))
          XCTAssertTrue(app.staticTexts["Which notes should go with the ETA?"].waitForExistence(timeout: 5))
          tap(button("Allergies"))
          capture("dock-\(mode)-page-2-\(appearance)")
          tap(button("request-next"))
          try enterAnswer("7:50")
          tap(button("request-send"))
        default:
          tap(button("request-allow-once"))
        }
        _ = try await waitForPosts(1)
        try await waitUntil(timeout: 10) { !self.requestDock.exists }
        if mode.hasPrefix("dinner") {
          let row = app.buttons["transcript-question"]
          XCTAssertTrue(row.waitForExistence(timeout: 8))
          capture("settled-\(mode)-\(appearance)")
          tap(row)
          try await Task.sleep(for: .milliseconds(500))
          capture("settled-\(mode)-expanded-\(appearance)")
        } else {
          try await Task.sleep(for: .milliseconds(800))
          capture("settled-\(mode)-\(appearance)")
        }
      }
    }
  }

  func testTheDockAnswersInReduceMotionAndLargeText() async throws {
    try await start(mode: "dinner-three", launchArguments: ["-lab-reduce-motion", "YES", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
    capture("dock-accessibility-large-text")
    tap(button("Bring Slack forward"))
    XCTAssertTrue(app.staticTexts["Which notes should go with the ETA?"].waitForExistence(timeout: 5))
    tap(button("Parking"))
    tap(button("request-next"))
    try enterAnswer("7:50")
    tap(button("request-send"))
    assertForm(try await waitForPosts(1).posts[0], owner: rootID, answer: [
      "q0": .string("Bring Slack forward"), "q1": .strings(["Parking"]), "q2": .string("7:50"),
    ])
  }

  // MARK: From the bar (D-31 B)

  /// A long question scrolls on its own; the choices under it stay in reach.
  func testLongQuestionScrollsWhileChoicesStay() async throws {
    try await start(mode: "dinner-long")
    let question = app.scrollViews["request-question"]
    XCTAssertTrue(question.waitForExistence(timeout: 5))
    let choices = ["Last writer wins", "Per-field merge", "Full CRDT"].map { button($0) }
    for choice in choices { XCTAssertTrue(choice.isHittable, "\(choice.label) is in reach without scrolling") }
    let resting = choices.map(\.frame)
    // The question is capped: shorter than the text it holds.
    XCTAssertLessThan(question.frame.height, 260)
    capture("long-question")
    question.swipeUp(velocity: .slow)
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertTrue(text(containing: "Which should the plan assume?").isHittable, "The question's end scrolls into view")
    XCTAssertEqual(choices.map(\.frame), resting, "The choices hold still while the question scrolls")
    capture("long-question-scrolled")
    tap(choices[1])
    tap(button("request-send"))
    assertForm(try await waitForPosts(1).posts[0], owner: rootID, answer: ["q0": .string("Per-field merge")])
  }

  /// Typing in the composer's row answers the question; the request leaves
  /// a one-line settled row.
  func testTypingInTheComposerAnswersAndLeavesASettledRow() async throws {
    try await start(mode: "dinner")
    let field = answerField(named: "Your answer")
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    // A short question isn't scrolled or capped: its first line sits at the
    // top of its area, under no fade.
    let question = app.scrollViews["request-question"]
    let firstLine = text(containing: "I found the right group DM")
    XCTAssertTrue(firstLine.waitForExistence(timeout: 5))
    XCTAssertGreaterThanOrEqual(firstLine.frame.minY, question.frame.minY - 0.5)
    XCTAssertLessThanOrEqual(firstLine.frame.maxY, question.frame.maxY + 0.5)
    XCTAssertFalse(button("request-send").isEnabled, "Send stays quiet until there's an answer")
    field.tap()
    field.typeText("Text them I’m 10 minutes out")
    let custom = button("request-custom")
    try await waitUntil { custom.isSelected }
    XCTAssertTrue(button("request-send").isEnabled)
    capture("typed-answer")
    tap(button("request-send"))
    assertForm(try await waitForPosts(1).posts[0], owner: rootID, answer: ["q0": .string("Text them I’m 10 minutes out")])
    try await waitUntil { !self.requestDock.exists }
    let row = app.buttons["transcript-question"]
    XCTAssertTrue(row.waitForExistence(timeout: 8))
    XCTAssertEqual(row.label, "Send in Slack, Text them I’m 10 minutes out")
    // The composer is the session's again.
    XCTAssertTrue(answerField(named: "Message").waitForExistence(timeout: 5))
  }

  /// Dictating in the composer's row answers with the composer's own
  /// dictation: the scope bar, the words, and its Send.
  func testDictatingInTheComposerAnswers() async throws {
    try await start(mode: "dinner")
    let mic = app.buttons["Dictate message"]
    XCTAssertTrue(mic.waitForExistence(timeout: 5))
    mic.tapDrawn()
    let send = button("Send dictation")
    XCTAssertTrue(send.waitForExistence(timeout: 3))
    XCTAssertTrue(button("Cancel dictation").exists, "The composer's + is the recording's ×")
    // The panel stays above the recording bar.
    XCTAssertTrue(requestDock.exists)
    try await Task.sleep(for: .milliseconds(1_600))
    capture("dictating-answer")
    send.tapDrawn()
    assertForm(try await waitForPosts(1).posts[0], owner: rootID, answer: ["q0": .string(dictatedAnswer)])
    try await waitUntil { !self.requestDock.exists }
    XCTAssertTrue(answerField(named: "Message").waitForExistence(timeout: 5))
  }

  /// × dismisses at once, with nothing asked.
  func testCloseDismissesAtOnce() async throws {
    try await start(mode: "dinner")
    tap(button("request-dismiss"))
    let post = try await waitForPosts(1).posts[0]
    XCTAssertEqual(post.method, "DELETE")
    XCTAssertEqual(post.path, "/api/session/\(rootID)/form/\(formID)")
    XCTAssertNil(post.message)
    try await waitUntil { !self.requestDock.exists }
    let row = app.buttons["transcript-question"]
    XCTAssertTrue(row.waitForExistence(timeout: 8))
    XCTAssertEqual(row.label, "Send in Slack, Dismissed")
  }

  /// Several questions page inside the same surface, each keeping its
  /// own words in the composer's row.
  func testQuestionsPageInsideTheSurface() async throws {
    try await start(mode: "dinner-three")
    XCTAssertTrue(text(containing: "1 of 3").exists)
    tap(button("Bring Slack forward"))
    XCTAssertTrue(app.staticTexts["Which notes should go with the ETA?"].waitForExistence(timeout: 5))
    XCTAssertTrue(text(containing: "2 of 3").exists)
    let field = answerField(named: "Your answer")
    field.tap()
    field.typeText("Sam: tree nuts")
    tap(button("Parking"))
    tap(button("request-next"))
    XCTAssertTrue(text(containing: "3 of 3").waitForExistence(timeout: 5))
    // The last page's row starts empty; the second page's words wait.
    try await waitUntil { ((field.value as? String) ?? "").isEmpty }
    tap(button("request-back"))
    try await waitUntil { (field.value as? String) == "Sam: tree nuts" }
    tap(button("request-next"))
    try enterAnswer("7:50")
    tap(button("request-send"))
    assertForm(try await waitForPosts(1).posts[0], owner: rootID, answer: [
      "q0": .string("Bring Slack forward"), "q1": .strings(["Sam: tree nuts", "Parking"]), "q2": .string("7:50"),
    ])
  }

  /// Under Reduce Motion the panel still stands on the composer's glass
  /// (the full shape cross-fades in over the bar's), not bare over the
  /// transcript.
  func testReduceMotionPanelHasItsGlass() async throws {
    try await start(mode: "dinner", launchArguments: ["-lab-reduce-motion", "YES"] + interfaceStyleArguments("dark"))
    XCTAssertTrue(button("Bring Slack forward").waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(900))
    let panel = requestDock.frame
    let screenshot = XCUIScreen.main.screenshot().image
    // The fold's wider hit shape (`RequestCollapseClip`) never widens the
    // panel's accessibility frame past the screen.
    XCTAssertGreaterThan(panel.minX, 0, "The panel's frame starts on screen: \(panel)")
    XCTAssertLessThan(panel.maxX, screenshot.size.width, "The panel's frame ends on screen: \(panel)")
    let image = try XCTUnwrap(screenshot.cgImage)
    let width = image.width, height = image.height
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    rgba.withUnsafeMutableBytes { buffer in
      let context = CGContext(
        data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      )
      context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    let scale = CGFloat(width) / screenshot.size.width
    func brightness(_ rect: CGRect) -> Double {
      var total = 0.0, count = 0.0
      for x in stride(from: rect.minX, to: rect.maxX, by: 2) {
        for y in stride(from: rect.minY, to: rect.maxY, by: 2) {
          let px = Int(x * scale), py = Int(y * scale)
          guard px >= 0, py >= 0, px < width, py < height else { continue }
          let offset = (py * width + px) * 4
          total += Double(Int(rgba[offset]) + Int(rgba[offset + 1]) + Int(rgba[offset + 2])) / 3
          count += 1
        }
      }
      return count == 0 ? 0 : total / count
    }
    // The panel's 20 pt edge, beside its text, against the margin outside it.
    let glass = brightness(CGRect(x: panel.minX + 5, y: panel.midY - 20, width: 8, height: 40))
    let outside = brightness(CGRect(x: panel.minX - 14, y: panel.midY - 20, width: 8, height: 40))
    capture("reduce-motion-panel-glass")
    XCTAssertGreaterThan(glass, outside + 6, "The panel has the composer's glass under Reduce Motion (glass \(glass), outside \(outside))")
  }

  // MARK: Before and after

  /// The request dock's before/after (`scripts/lab-compare.sh`): a single
  /// choice by tapping, your own answer (dictated through the composer
  /// where the build can, typed under Other where it can't), a permission
  /// denied with a reason, and a form of two questions.
  func testRequestDockComparison() async throws {
    // 1. A single choice, answered by tapping.
    try await start(mode: "dinner")
    try await Task.sleep(for: .milliseconds(800))
    try await markSyncPoint()
    tap(button("Bring Slack forward"))
    try await Task.sleep(for: .milliseconds(500))
    try await markSyncPoint()
    tap(button("request-send"))
    _ = try await waitForPosts(1)
    try await Task.sleep(for: .milliseconds(1_500))

    // 2. Your own answer.
    try await start(mode: "dinner")
    try await Task.sleep(for: .milliseconds(800))
    let other = button("request-other")
    if other.exists {
      try await markSyncPoint()
      tap(other)
      let field = answerField(named: "Your answer")
      field.typeText(dictatedAnswer)
      try await Task.sleep(for: .milliseconds(500))
      try await markSyncPoint()
      tap(button("request-send"))
    } else {
      try await markSyncPoint()
      app.buttons["Dictate message"].tapDrawn()
      try await Task.sleep(for: .milliseconds(1_900))
      // The recording bar's touches never reach the marker's hook.
      try await markSyncPoint(.now)
      button("Send dictation").tapDrawn()
    }
    _ = try await waitForPosts(1)
    try await Task.sleep(for: .milliseconds(1_500))

    // 3. A permission, denied with a reason.
    try await start(mode: "lab-shell")
    try await Task.sleep(for: .milliseconds(800))
    let reasonText = "Write the new run to .lab-output/run-2"
    try await markSyncPoint()
    if app.textViews["Reason"].exists {
      let reason = app.textViews["Reason"]
      reason.tap()
      reason.typeText(reasonText)
      try await Task.sleep(for: .milliseconds(400))
      try await markSyncPoint()
      tap(button("request-deny"))
    } else {
      tap(button("request-deny"))
      let reason = answerField(named: "Reason")
      XCTAssertTrue(reason.waitForExistence(timeout: 5))
      reason.typeText(reasonText)
      try await Task.sleep(for: .milliseconds(400))
      try await markSyncPoint()
      tap(button("request-deny-confirm"))
    }
    let denial = try await waitForPosts(1).posts[0]
    XCTAssertEqual(denial.payload?.message, reasonText)
    try await Task.sleep(for: .milliseconds(1_500))

    // 4. A form of two questions, arriving on the open session.
    try await markSyncPoint(.now)
    try await reset(mode: "question")
    try await waitForRequestDock()
    XCTAssertTrue(button("Use native controls").waitForExistence(timeout: 8))
    try await Task.sleep(for: .milliseconds(1_200))
    try await markSyncPoint()
    tap(button("Use native controls"))
    XCTAssertTrue(app.staticTexts["What should we verify?"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(500))
    try await markSyncPoint()
    try enterAnswer("Keyboard and scrolling")
    try await Task.sleep(for: .milliseconds(400))
    try await markSyncPoint()
    tap(button("request-send"))
    _ = try await waitForPosts(1)
    try await Task.sleep(for: .milliseconds(1_500))
    try await markSyncEnd()
  }

  // MARK: Approval fixture

  private let childID = "ses_approval_child"
  private let rootID = "ses_approval_root"
  private let formID = "frm_approval_choices"
  private let permissionID = "per_approval_shell"
  private let lastOption = "Check 24: long option text wraps without hiding its selection control or description"

  private func fixtureState() async throws -> FixtureState {
    let data = try await fixture(path: "/fixture/state")
    return try JSONDecoder().decode(FixtureState.self, from: data)
  }

  private func waitForPosts(_ count: Int) async throws -> FixtureState {
    for _ in 0..<50 {
      let state = try await fixtureState()
      if state.posts.count >= count {
        XCTAssertEqual(state.posts.count, count, "Unexpected duplicate network submission")
        return state
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTFail("Fixture did not record \(count) replies")
    return try await fixtureState()
  }

  private func assertForm(_ post: RecordedPost, owner: String? = nil, answer: [String: FormAnswer], file: StaticString = #filePath, line: UInt = #line) {
    let owner = owner ?? childID
    XCTAssertEqual(post.path, "/api/session/\(owner)/form/\(formID)/reply", file: file, line: line)
    XCTAssertEqual(post.sessionID, owner, file: file, line: line)
    XCTAssertEqual(post.requestID, formID, file: file, line: line)
    XCTAssertEqual(post.payload?.answer, answer, file: file, line: line)
    XCTAssertNil(post.payload?.answers, file: file, line: line)
    XCTAssertTrue(post.accepted, file: file, line: line)
    XCTAssertEqual(post.status, 204, file: file, line: line)
  }

  private func assertFormCancellation(_ post: RecordedPost, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(post.method, "DELETE", file: file, line: line)
    XCTAssertEqual(post.path, "/api/session/\(childID)/form/\(formID)", file: file, line: line)
    XCTAssertEqual(post.sessionID, childID, file: file, line: line)
    XCTAssertEqual(post.requestID, formID, file: file, line: line)
    XCTAssertNil(post.payload, file: file, line: line)
    XCTAssertTrue(post.accepted, file: file, line: line)
  }

  private func assertPermission(_ post: RecordedPost, reply: String, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(post.path, "/api/session/\(childID)/permission/\(permissionID)/reply", file: file, line: line)
    XCTAssertEqual(post.sessionID, childID, file: file, line: line)
    XCTAssertEqual(post.requestID, permissionID, file: file, line: line)
    XCTAssertEqual(post.payload?.decision, reply, file: file, line: line)
    XCTAssertTrue(post.accepted, file: file, line: line)
  }
}

nonisolated struct FixtureState: Decodable {
  var posts: [RecordedPost]
  var pendingFormIDs: [String]
  var pendingPermissionIDs: [String]
}

nonisolated struct RecordedPost: Decodable {
  struct Payload: Decodable, Equatable {
    var answer: [String: FormAnswer]?
    var answers: [[String]]?
    var decision: String?
    var message: String?
  }
  var method: String
  var path: String
  var sessionID: String
  var requestID: String
  var payload: Payload?
  var message: String?
  var status: Int
  var accepted: Bool
}

nonisolated enum FormAnswer: Decodable, Equatable {
  case string(String)
  case strings([String])

  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let string = try? container.decode(String.self) { self = .string(string) }
    else { self = .strings(try container.decode([String].self)) }
  }
}
