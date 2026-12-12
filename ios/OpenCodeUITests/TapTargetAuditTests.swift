import Foundation
import XCTest

/// The release gate for tap areas (OC-471): every control in the states it
/// shows in, keyboard down and up, takes a first tap at its centre and at
/// its 0.1 and 0.9 inset corners, and that tap is the control's own action.
///
/// One generic hook does the checking (`LabTapLog`, DEBUG only): under
/// `-lab-tap-audit` the root reducer records and drops the store actions
/// named in `OPENCODE_LAB_TAP_ACTIONS`, so a test taps Send five times and
/// sees five `sendTapped` without sending anything. Controls whose action
/// is local (a menu, the drawer) are checked by what they show. Every state
/// also runs the in-process hit sweep (`LabHitSweep`): a point inside a
/// button that UIKit hands to another layer, or two buttons' accessibility
/// frames overlapping, fails the test.
///
/// Findings are gathered and reported together, so one run lists every
/// failing control, state and corner.
@MainActor
final class TapTargetAuditTests: SessionLabUITestCase {
  /// The inset fractions tapped: centre, then each corner.
  static let points: [(String, CGFloat, CGFloat)] = [
    ("centre", 0.5, 0.5), ("top-left", 0.1, 0.1), ("top-right", 0.9, 0.1),
    ("bottom-left", 0.1, 0.9), ("bottom-right", 0.9, 0.9),
  ]
  static let minimum: CGFloat = 43.5

  /// What the launch records and drops; set before `open`.
  private var recordedActions: [String] = []
  /// Recorded until `release()`.
  private var releasableActions: [String] = []
  private var findings: [String] = []

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_TAP_ACTIONS"] = recordedActions.joined(separator: ",")
    environment["OPENCODE_LAB_TAP_ACTIONS_RELEASABLE"] = releasableActions.joined(separator: ",")
    environment["OPENCODE_LAB_VOICE_DEMO"] = "1"
    environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] = "1"
    return environment
  }

  override var additionalLaunchArguments: [String] {
    ["-lab-tap-audit", "-lab-interface-style", "dark"]
  }

  enum Effect {
    /// The root store received this action (by its innermost case name);
    /// `then` puts back what the control also changes in the view.
    case action(String, then: Undo? = nil)
    /// This element appeared; `undo` puts the screen back.
    case shows(XCUIElement, undo: Undo)
    /// This element went away; `undo` brings it back.
    case hides(XCUIElement, undo: Undo)
  }

  enum Undo {
    case dismissMenu
    case tap(XCUIElement)
    case tapTop
    case closeDrawer
    case openDrawer
    case focus(XCUIElement)
  }

  // MARK: Tests

  /// The session screen idle, then with a typed draft, keyboard up and down:
  /// the header, the composer's +, mic, model and Send.
  func testComposerAndHeaderTakeTapsAcrossTheirTargets() async throws {
    recordedActions = ["sendTapped", "micPressBegan", "micPressReleased", "micPressLocked", "micPressArmed",
                       "sessionInfoTapped"]
    try await open("complete")
    sweep("idle")
    audit(app.buttons["session-title"], "title", .action("sessionInfoTapped"))
    audit(app.buttons["Dictate message"], "mic", .action("micPressBegan"))
    // The menu stands over its ×: a tap away closes it.
    audit(app.buttons["attachment-menu-button"], "+", .shows(app.descendants(matching: .any)["attachment-menu"], undo: .tapTop))
    audit(button("Open sessions"), "drawer", .shows(app.buttons["New Session"], undo: .closeDrawer))

    let message = answerField(named: "Message")
    message.tap()
    message.typeText("Check the tap areas")
    try await waitUntil(timeout: 3) { self.app.keyboards.firstMatch.exists }
    try await settle()
    sweep("draft, keyboard up")
    audit(app.buttons["Send message"], "Send (keyboard up)", .action("sendTapped"))
    // The model list grows out of the composer; a tap above it closes it.
    audit(app.buttons["composer-model"], "model (keyboard up)", .shows(app.descendants(matching: .any)["model-list"], undo: .tapTop))
    audit(app.buttons["Dictate message"], "mic (keyboard up)", .action("micPressBegan"))

    try await swipeKeyboardAway()
    try await settle()
    sweep("draft, keyboard down")
    audit(app.buttons["Send message"], "Send (keyboard down)", .action("sendTapped"))
    audit(app.buttons["composer-model"], "model (keyboard down)", .shows(app.descendants(matching: .any)["model-list"], undo: .tapTop))
    audit(app.buttons["session-title"], "title (draft)", .action("sessionInfoTapped"))
    // Last: a tap outside a menu only closes it.
    audit(app.buttons["session-menu"], "… menu", .shows(app.buttons["Rename"], undo: .dismissMenu))
    report()
  }

  /// Mid-run: Stop, then Steer (the delivery menu's tap) with the keyboard
  /// up and down.
  func testRunControlsTakeTapsAcrossTheirTargets() async throws {
    recordedActions = ["sendTapped", "queueTapped", "interruptTapped"]
    try await open("tool-running")
    XCTAssertTrue(app.buttons["Stop"].waitForExistence(timeout: 8))
    try await settle()
    sweep("running")
    audit(app.buttons["Stop"], "Stop", .action("interruptTapped"))

    let message = answerField(named: "Message")
    message.tap()
    message.typeText("Steer this")
    try await waitUntil(timeout: 3) { self.app.keyboards.firstMatch.exists }
    try await settle()
    sweep("running draft, keyboard up")
    audit(button("Steer message"), "Steer (keyboard up)", .action("sendTapped"))
    try await swipeKeyboardAway()
    try await settle()
    sweep("running draft, keyboard down")
    audit(button("Steer message"), "Steer (keyboard down)", .action("sendTapped"))
    report()
  }

  /// The request bar: a permission's Deny, Allow and Always; a question's
  /// choices, your own answer's mark and Next, keyboard down and up.
  func testRequestBarTakesTapsAcrossItsTargets() async throws {
    recordedActions = ["sendTapped", "permissionReplyTapped", "customMarkTapped", "dismissTapped"]
    releasableActions = ["formValueChanged"]
    try await open("permission")
    try await waitForRequestDock()
    try await settle()
    sweep("permission")
    // Always Allow shows its scope first; the popover's own button gives it.
    audit(app.buttons["request-always"], "Always", .shows(app.buttons["request-always-confirm"], undo: .dismissMenu))
    audit(app.buttons["request-allow-once"], "Allow", .action("permissionReplyTapped"))
    audit(app.buttons["request-deny"], "Deny", .action("sendTapped"))
    composerField.tap()
    try await waitUntil(timeout: 3) { self.app.keyboards.firstMatch.exists }
    try await settle()
    sweep("permission, keyboard up")
    // Deny also lowers the keyboard.
    audit(app.buttons["request-deny"], "Deny (keyboard up)", .action("sendTapped", then: .focus(composerField)))
    audit(app.buttons["request-allow-once"], "Allow (keyboard up)", .action("permissionReplyTapped"))

    try await reset(mode: "question")
    try await waitUntil(timeout: 10) { self.app.buttons["request-option-0"].exists }
    try await settle()
    sweep("question")
    audit(app.buttons["request-option-0"], "choice", .action("formValueChanged"))
    // Typing an answer sets the form's value.
    release()
    let field = composerField
    field.tap()
    field.typeText("My own answer")
    try await waitUntil(timeout: 3) { self.app.keyboards.firstMatch.exists }
    try await settle()
    // With no words yet it only raises the keyboard.
    audit(app.buttons["request-custom"], "own answer (keyboard up)", .action("customMarkTapped"))
    let next = app.buttons.matching(NSPredicate(format: "identifier IN %@", ["request-next", "request-send"])).firstMatch
    sweep("question answered, keyboard up")
    audit(next, "Next/Send (keyboard up)", .action("sendTapped"))
    try await swipeKeyboardAway()
    try await settle()
    sweep("question answered, keyboard down")
    audit(next, "Next/Send (keyboard down)", .action("sendTapped"))
    report()
  }

  /// Background work's capsule and the drawer's rows and buttons, its Call
  /// button included.
  func testPillsAndDrawerTakeTapsAcrossTheirTargets() async throws {
    recordedActions = ["sessionTapped", "newSessionTapped", "drawerCallTapped"]
    try await open("background-work")
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    try await settle()
    sweep("background work")
    audit(capsule, "background work", .shows(app.descendants(matching: .any)["background-work-panel"], undo: .tapTop))

    button("Open sessions").tapDrawn()
    try await waitUntil(timeout: 8) { self.firstDrawerRow.isHittable }
    try await settle()
    sweep("drawer")
    audit(drawerCallButton, "Call", .action("drawerCallTapped"))
    // It also closes the drawer.
    audit(app.buttons["New Session"], "New Session", .action("newSessionTapped", then: .openDrawer))
    audit(app.buttons["drawer-search"], "search", .shows(app.textFields["Search sessions"], undo: .tap(app.buttons["drawer-search-cancel"])))
    audit(app.buttons["Settings"], "Settings", .shows(app.navigationBars["Settings"], undo: .tap(settingsBackButton)))
    // Its own session's row only closes the drawer.
    audit(firstDrawerRow, "drawer row", .hides(app.buttons["New Session"], undo: .openDrawer))
    report()
  }

  /// A large accessibility text size (ax3): the composer's Send and the request bar.
  func testControlsTakeTapsAtLargeText() async throws {
    recordedActions = ["sendTapped", "permissionReplyTapped", "sessionInfoTapped"]
    try await open("complete", arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
    let message = answerField(named: "Message")
    message.tap()
    message.typeText("Large")
    try await settle()
    sweep("large text draft")
    audit(app.buttons["Send message"], "Send (ax3)", .action("sendTapped"))
    audit(app.buttons["session-title"], "title (ax3)", .action("sessionInfoTapped"))
    transcriptList.swipeDown(velocity: .fast)
    try await reset(mode: "permission")
    try await waitForRequestDock(timeout: 20)
    try await settle()
    sweep("large text permission")
    audit(app.buttons["request-deny"], "Deny (ax3)", .action("sendTapped"))
    audit(app.buttons["request-allow-once"], "Allow (ax3)", .action("permissionReplyTapped"))
    report()
  }

  // MARK: Audit

  private func open(_ checkpoint: String, arguments: [String] = []) async throws {
    loggedCount = 0
    try await start(mode: checkpoint, expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: arguments)
    continueAfterFailure = true
    _ = answerField(named: "Message").waitForExistence(timeout: 10)
    try await settle()
  }

  private func swipeKeyboardAway() async throws {
    transcriptList.swipeDown(velocity: .fast)
    // A short transcript can miss the interactive dismissal; swipe once more.
    if !poll(timeout: 3, { !self.app.keyboards.firstMatch.exists }) { transcriptList.swipeDown(velocity: .slow) }
    try await waitUntil(timeout: 3) { !self.app.keyboards.firstMatch.exists }
  }

  private func settle() async throws {
    try await Task.sleep(for: .milliseconds(700))
  }

  private var composerField: XCUIElement { app.descendants(matching: .any)["session-composer"].textViews.firstMatch }

  private var tapLog: XCUIElement { app.otherElements.matching(identifier: "lab-tap-log").firstMatch }
  /// The log's count as last read, so a tap needs one read, after it.
  private var loggedCount = 0

  /// How many actions the log has recorded, and the latest (up to 40).
  private func logged() -> (count: Int, recent: [String]) {
    guard let value = tapLog.value as? String else { return (0, []) }
    let parts = value.split(separator: " ").map(String.init)
    loggedCount = Int(parts.first ?? "0") ?? 0
    return (loggedCount, Array(parts.dropFirst()))
  }

  private func tap(at point: CGPoint) {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
  }

  private func describe(_ frame: CGRect) -> String {
    "\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))×\(Int(frame.height))"
  }

  /// Taps `element` at its centre and four inset corners, one tap each, and
  /// checks each fired `effect`, once.
  private func audit(_ element: XCUIElement, _ name: String, _ effect: Effect) {
    guard element.waitForExistence(timeout: 4) else {
      note("\(name): not on screen")
      add(screenshot: "\(name) missing")
      return
    }
    let frame = element.frame
    if frame.width < Self.minimum || frame.height < Self.minimum {
      note("\(name): target \(Int(frame.width))×\(Int(frame.height)) pt, under 44")
    }
    if !app.frame.insetBy(dx: -1, dy: -1).contains(frame) {
      note("\(name): target \(describe(frame)) is off the screen")
      add(screenshot: "\(name) off screen")
      return
    }
    for (corner, fx, fy) in Self.points {
      // The last corner's undo (closing the drawer, say) may still be moving it.
      let current = stillFrame(of: element) ?? frame
      let point = CGPoint(x: current.minX + current.width * fx, y: current.minY + current.height * fy)
      // Read afresh: a release logged after the last tap's poll counts as before.
      let before = logged().count
      tap(at: point)
      var fired = false
      switch effect {
      case let .action(action, then):
        var new: [String] = []
        fired = poll {
          let now = self.logged()
          new = Array(now.recent.suffix(max(0, now.count - before)))
          return !new.isEmpty
        }
        if fired {
          // A press logs its release (the mic's) just after: let it land
          // before the next tap reads its baseline.
          waitForQuietLog()
          if new.first != action {
            note("\(name) \(corner) at \(Int(point.x)),\(Int(point.y)) in \(describe(current)): fired \(new.joined(separator: ", ")), not \(action)")
            add(screenshot: "\(name) \(corner) wrong action")
          } else if new.filter({ $0 == action }).count > 1 {
            note("\(name) \(corner): one tap fired \(action) \(new.filter { $0 == action }.count) times")
          }
        }
        if let then { self.undo(then, element: element) { element.exists && element.isHittable } }
      case let .shows(shown, undo):
        fired = poll { shown.exists }
        if fired { self.undo(undo, element: element) { !shown.exists } }
      case let .hides(hidden, undo):
        fired = poll { !hidden.exists }
        if fired { self.undo(undo, element: element) { hidden.exists && element.exists } }
      }
      if !fired {
        note("\(name) \(corner) at \(Int(point.x)),\(Int(point.y)) in \(describe(current)): no action")
        add(screenshot: "\(name) \(corner)")
      }
    }
  }

  /// The element's frame once two reads 0.1 s apart agree (up to 2 s).
  private func stillFrame(of element: XCUIElement) -> CGRect? {
    guard element.exists else { return nil }
    var last = element.frame
    for _ in 0..<20 {
      Thread.sleep(forTimeInterval: 0.1)
      guard element.exists else { return nil }
      let now = element.frame
      if now == last { return now }
      last = now
    }
    return last
  }

  private func waitForQuietLog() {
    var last = logged().count
    for _ in 0..<6 {
      Thread.sleep(forTimeInterval: 0.25)
      let now = logged().count
      if now == last { return }
      last = now
    }
  }

  private func undo(_ undo: Undo, element: XCUIElement, until done: @escaping () -> Bool) {
    switch undo {
    case .dismissMenu:
      let region = app.otherElements["PopoverDismissRegion"]
      // Clear of the menu, which hangs from the trailing edge.
      if region.exists { region.tap() } else { tap(at: CGPoint(x: app.frame.maxX * 0.08, y: app.frame.maxY * 0.45)) }
      // The menu's fade-out still takes the next touch.
      Thread.sleep(forTimeInterval: 0.5)
    case let .tap(target):
      if target.waitForExistence(timeout: 2) { target.tapDrawn(at: .centre) }
    case .tapTop:
      tap(at: CGPoint(x: app.frame.midX, y: app.frame.maxY * 0.2))
    case .closeDrawer:
      tap(at: CGPoint(x: app.frame.maxX - 16, y: app.frame.midY))
    case .openDrawer:
      if !app.buttons["New Session"].exists { button("Open sessions").tapDrawn(at: .centre) }
    case let .focus(field):
      if !app.keyboards.firstMatch.exists { field.tapDrawn(at: .centre) }
      _ = poll(timeout: 3) { self.app.keyboards.firstMatch.exists }
    }
    _ = poll(timeout: 3, done)
    Thread.sleep(forTimeInterval: 0.35)
  }

  private func poll(timeout: TimeInterval = 2, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
      if condition() { return true }
      Thread.sleep(forTimeInterval: 0.08)
    } while Date() < deadline
    return condition()
  }

  // MARK: Hit sweep

  private var sweepReport: XCUIElement { app.otherElements.matching(identifier: "lab-hit-sweep").firstMatch }

  /// Runs the in-process sweep and records what it finds.
  private func sweep(_ state: String) {
    let before = sweepSequence()
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("ai.opencode.lab.hit-sweep" as CFString), nil, nil, true
    )
    guard poll(timeout: 4, { self.sweepSequence() > before }) else {
      note("sweep \(state): no report")
      return
    }
    let lines = (sweepReport.value as? String ?? "").split(separator: "\n").dropFirst()
    for line in lines { note("sweep \(state): \(line)") }
    if !lines.isEmpty { add(screenshot: "sweep \(state)") }
  }

  private func release() {
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("ai.opencode.lab.tap-release" as CFString), nil, nil, true
    )
  }

  private func sweepSequence() -> Int {
    guard sweepReport.exists, let value = sweepReport.value as? String else { return 0 }
    return Int(value.split(separator: "\n").first ?? "0") ?? 0
  }

  private func add(screenshot name: String) {
    let attachment = XCTAttachment(screenshot: app.screenshot())
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  /// Findings already on the board, matched by prefix: reported, and
  /// expected to fail, until their owner fixes them.
  static let known: [(prefix: String, issue: String)] = []

  private func note(_ finding: String) {
    print("TAP-AUDIT \(name): \(finding)")
    findings.append(finding)
  }

  private func report(file: StaticString = #filePath, line: UInt = #line) {
    var open: [String] = []
    for finding in findings {
      if let known = Self.known.first(where: { finding.hasPrefix($0.prefix) }) {
        XCTExpectFailure(known.issue, strict: false) { XCTFail(finding) }
      } else {
        open.append(finding)
      }
    }
    XCTAssertTrue(open.isEmpty, "Tap areas:\n" + open.joined(separator: "\n"), file: file, line: line)
  }
}
