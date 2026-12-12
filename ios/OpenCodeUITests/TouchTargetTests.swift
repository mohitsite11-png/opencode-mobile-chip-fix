import Foundation
import UIKit
import XCTest

/// Real touch targets measured against the HIG's 44 × 44 pt (OC-366): the
/// accessibility frame a control reports, and taps just inside its edges
/// that must act. `TOUCH_OUT` (`TEST_RUNNER_TOUCH_OUT`) also writes the
/// annotated screenshots there.
@MainActor
class TouchTargetUITestCase: SessionLabUITestCase {
  static let minimum: CGFloat = 43.5

  struct Config {
    /// The largest accessibility text size (`ax5`).
    static let largestText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    var appearance: String
    var largeText: Bool
    var name: String { "\(appearance)-\(largeText ? "ax5" : "default")" }
    var arguments: [String] { ["-lab-interface-style", appearance] + (largeText ? Self.largestText : []) }
    static let all = [Config(appearance: "light", largeText: false), Config(appearance: "dark", largeText: false),
                      Config(appearance: "light", largeText: true), Config(appearance: "dark", largeText: true)]
  }

  func open(_ checkpoint: String, arguments: [String], environment: [String: String]? = nil) async throws {
    try await start(
      mode: checkpoint, expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: arguments, environment: environment
    )
    _ = answerField(named: "Message").waitForExistence(timeout: 10)
  }

  /// Taps `point` (screen coordinates).
  func tap(at point: CGPoint) {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
  }

  /// Asserts the target is at least 44 pt each way and records it.
  func assertTarget(_ element: XCUIElement, _ name: String, file: StaticString = #filePath, line: UInt = #line) -> CGRect {
    XCTAssertTrue(element.waitForExistence(timeout: 5), "\(name) exists", file: file, line: line)
    let frame = element.frame
    XCTAssertGreaterThanOrEqual(frame.height, Self.minimum, "\(name) is \(frame.size) tall", file: file, line: line)
    XCTAssertGreaterThanOrEqual(frame.width, Self.minimum, "\(name) is \(frame.size) wide", file: file, line: line)
    return frame
  }

  /// A screenshot with each measured target boxed: green at 44 pt or more, red under.
  func record(_ name: String, _ targets: [(String, CGRect)]) {
    let shot = app.screenshot()
    let size = app.frame.size
    let format = UIGraphicsImageRendererFormat()
    format.scale = shot.image.scale
    let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
      shot.image.draw(in: CGRect(origin: .zero, size: size))
      for (label, rect) in targets {
        let small = rect.width < Self.minimum || rect.height < Self.minimum
        let color: UIColor = small ? .systemRed : .systemGreen
        context.cgContext.setFillColor(color.withAlphaComponent(0.22).cgColor)
        context.cgContext.fill(rect)
        context.cgContext.setStrokeColor(color.cgColor)
        context.cgContext.setLineWidth(1.5)
        context.cgContext.stroke(rect.insetBy(dx: 0.75, dy: 0.75))
        let text = "\(label) \(Int(rect.width.rounded()))×\(Int(rect.height.rounded()))" as NSString
        text.draw(at: CGPoint(x: max(0, rect.minX) + 2, y: rect.minY + 1), withAttributes: [
          .font: UIFont.monospacedDigitSystemFont(ofSize: 9, weight: .bold),
          .foregroundColor: UIColor.white,
          .backgroundColor: color.withAlphaComponent(0.85),
        ])
      }
    }
    guard let data = image.pngData() else { return }
    let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
    if let out = ProcessInfo.processInfo.environment["TOUCH_OUT"], !out.isEmpty {
      try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
      try? data.write(to: URL(fileURLWithPath: out).appendingPathComponent("\(name).png"))
    }
  }

  /// Writes an uncropped raw screenshot when `TOUCH_OUT` is set.
  func saveScreenshot(_ name: String) {
    let data = app.screenshot().pngRepresentation
    let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
    if let out = ProcessInfo.processInfo.environment["TOUCH_OUT"], !out.isEmpty {
      try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
      try? data.write(to: URL(fileURLWithPath: out).appendingPathComponent("\(name).png"))
    }
  }

  func runAccessibilityAudit() throws {
    try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait]) { issue in
      guard let element = issue.element else { return true }
      if element.elementType == .other { return true }
      let frame = element.frame
      if frame.isEmpty || !self.app.frame.intersects(frame) { return true }
      return false
    }
  }
}

/// The composer's controls are 44 pt targets in every state, and controls
/// it hides are gone from VoiceOver, Voice Control and touch.
@MainActor
final class ComposerTouchTargetTests: TouchTargetUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_DICTATION"] = "1"
    environment["OPENCODE_LAB_DICTATION_SENTENCES"] = "200"
    environment["OPENCODE_LAB_VOICE_DEMO"] = "1"
    environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] = "1"
    return environment
  }

  private var composer: XCUIElement { app.descendants(matching: .any)["session-composer"] }

  /// Every button whose centre lies in the composer, from one snapshot.
  private func composerButtons() throws -> [(String, CGRect)] {
    let bounds = composer.frame
    let snapshot = try app.snapshot()
    var found: [(String, CGRect)] = []
    func walk(_ node: XCUIElementSnapshot) {
      if node.identifier == "transcript-list" { return }
      let frame = node.frame
      if node.elementType == .button, frame.width > 0.5, frame.height > 0.5, bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) {
        let name = node.identifier.isEmpty ? node.label : node.identifier
        if !found.contains(where: { $0.0 == name && $0.1 == frame }) { found.append((name, frame)) }
      }
      node.children.forEach(walk)
    }
    walk(snapshot)
    return found
  }

  private func assertComposerTargets(_ state: String, _ config: Config, file: StaticString = #filePath, line: UInt = #line) async throws {
    try await Task.sleep(for: .milliseconds(900))
    let buttons = try composerButtons()
    XCTAssertFalse(buttons.isEmpty, "\(state): the composer has controls", file: file, line: line)
    for (name, frame) in buttons {
      XCTAssertGreaterThanOrEqual(min(frame.width, frame.height), Self.minimum, "\(state) \(config.name): \(name) is \(frame.size)", file: file, line: line)
    }
    record("composer-\(state)-\(config.name)", buttons)
  }

  func testComposerControlsAreAtLeast44Points() async throws {
    for config in [Config.all[0], Config.all[3]] {
      try await open("complete", arguments: config.arguments)
      try await assertComposerTargets("collapsed", config)
      let message = answerField(named: "Message")
      message.tap()
      message.typeText("Check the spacing")
      transcriptList.swipeDown(velocity: .fast)
      try await waitUntil(timeout: 3) { !self.app.keyboards.firstMatch.exists }
      try await assertComposerTargets("typed", config)

      try await open("tool-running", arguments: config.arguments)
      XCTAssertTrue(app.buttons["Stop"].waitForExistence(timeout: 8))
      try await assertComposerTargets("running", config)
      app.terminate()
    }
  }

  /// While dictating, the composer's own controls fold away under the bar:
  /// VoiceOver and Voice Control can't reach them, and a tap where one was
  /// lands on the bar. A request's hidden + is gone too.
  func testHiddenComposerControlsLeaveAccessibility() async throws {
    try await open("complete", arguments: interfaceStyleArguments("dark"))
    let mic = app.buttons["Dictate message"]
    let send = app.buttons["Send message"]
    XCTAssertTrue(mic.waitForExistence(timeout: 5))
    XCTAssertTrue(send.waitForExistence(timeout: 5))
    let sendFrame = send.frame
    mic.tapDrawn()
    XCTAssertTrue(button("Send dictation").waitForExistence(timeout: 4))
    try await Task.sleep(for: .milliseconds(900))
    for hidden in ["Dictate message", "Send message", "composer-model"] {
      XCTAssertFalse(app.buttons[hidden].exists, "\(hidden) is hidden while dictating: \(app.buttons[hidden].exists ? app.buttons[hidden].debugDescription : "")")
    }
    XCTAssertTrue(app.buttons["Cancel dictation"].exists, "The + is the recording's ×")
    record("composer-dictation-dark", try composerButtons())
    // Where the dimmed Send was, the tap reaches the bar's ↑ and sends the words.
    tap(at: CGPoint(x: sendFrame.midX, y: sendFrame.midY))
    XCTAssertTrue(text(containing: "Dictated sentence number 1").waitForExistence(timeout: 8), "The tap sent the words")
    XCTAssertFalse(callOrb.exists, "No call started")
    try await waitUntil(timeout: 5) { mic.exists }

    // A typed draft keeps the model chip in the row; it hides under the bar.
    let message = answerField(named: "Message")
    message.tap()
    message.typeText("Draft")
    XCTAssertTrue(app.buttons["composer-model"].waitForExistence(timeout: 3))
    mic.tapDrawn()
    XCTAssertTrue(button("Send dictation").waitForExistence(timeout: 4))
    try await Task.sleep(for: .milliseconds(900))
    for hidden in ["Dictate message", "Send message", "composer-model"] {
      XCTAssertFalse(app.buttons[hidden].exists, "\(hidden) is hidden while dictating a draft")
    }
    tap(button("Stop dictation"))
    try await waitUntil(timeout: 5) { self.app.buttons["composer-model"].exists }

    // During a run, the run's Stop hides too.
    try await open("tool-running", arguments: interfaceStyleArguments("dark"))
    XCTAssertTrue(app.buttons["Stop"].waitForExistence(timeout: 8))
    let runMic = app.buttons["Dictate message"]
    XCTAssertTrue(runMic.waitForExistence(timeout: 5))
    runMic.tapDrawn()
    XCTAssertTrue(button("Send dictation").waitForExistence(timeout: 4))
    try await Task.sleep(for: .milliseconds(900))
    XCTAssertFalse(app.buttons["Stop"].exists, "The run's Stop is hidden while dictating")
    XCTAssertFalse(app.buttons["Dictate message"].exists)

    // Answering a request, the hidden + (shown only as dictation's ×) is gone.
    for checkpoint in ["permission", "question"] {
      try await open(checkpoint, arguments: interfaceStyleArguments("dark"))
      try await waitForRequestDock()
      try await Task.sleep(for: .milliseconds(1200))
      XCTAssertFalse(app.buttons["attachment-menu-button"].exists, "\(checkpoint): the hidden + is out of accessibility")
      XCTAssertFalse(app.buttons["Add attachment"].exists, "\(checkpoint): no Add Attachment")
      record("composer-request-\(checkpoint)-dark", try composerButtons())
      for (name, frame) in try composerButtons() {
        XCTAssertGreaterThanOrEqual(min(frame.width, frame.height), Self.minimum, "\(checkpoint): \(name) is \(frame.size)")
      }
    }
  }

  /// Switching into a session with a cached pending-request snapshot during a
  /// call, settling that request, and ending the call leaves the former
  /// request panel's region above the composer open to transcript swipes.
  func testTranscriptAboveComposerScrollsAfterRequestAndSessionSwitch() async throws {
    try await open("complete", arguments: interfaceStyleArguments("dark") + ["-lab-reduce-motion", "YES"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "input"])
    _ = try await fixture(path: "/lab/play", body: ["action": "permission"])
    try await waitForRequestDock()
    let allowOnce = app.buttons["request-allow-once"]
    XCTAssertTrue(allowOnce.waitForExistence(timeout: 5))
    try await waitUntilStill([requestDock, allowOnce, composer])
    let panelFrame = CGRect(
      x: requestDock.frame.minX,
      y: requestDock.frame.minY,
      width: requestDock.frame.width,
      height: allowOnce.frame.maxY - requestDock.frame.minY
    )
    XCTAssertGreaterThan(panelFrame.height, 100, "The docked request panel occupies the region above the composer")

    try await openDrawer()
    let otherRow = drawerRow("ses_lab_other_upload")
    XCTAssertTrue(otherRow.waitForExistence(timeout: 5))
    tap(otherRow)
    try await waitUntil(timeout: 8) { self.app.buttons["session-title"].label.hasPrefix("Upload tests") }
    try await waitForRequestDock()

    try await openDrawer()
    let rootRow = drawerRow("ses_approval_root")
    XCTAssertTrue(rootRow.waitForExistence(timeout: 5))
    let rootRowFrame = rootRow.frame
    // Start the call first, then switch into the cached root snapshot inside
    // requestPanelLeft()'s 350 ms fold window while the call is attached.
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(),
      CFNotificationName("ai.opencode.lab.voice-start" as CFString),
      nil, nil, true
    )
    tap(at: CGPoint(x: rootRowFrame.midX, y: rootRowFrame.midY))
    XCTAssertTrue(callOrb.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 8) { self.app.buttons["session-title"].label.hasPrefix("Session rendering lab") }

    // Wait past the normal 700 ms request-panel fold window while the call is active.
    try await Task.sleep(for: .milliseconds(900))
    var replyRequest = URLRequest(url: try XCTUnwrap(URL(string: serverURL + "/api/session/ses_approval_child/permission/per_approval_shell/reply")))
    replyRequest.httpMethod = "POST"
    replyRequest.httpBody = try JSONSerialization.data(withJSONObject: ["decision": "once"])
    replyRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let (_, replyResponse) = try await URLSession.shared.data(for: replyRequest)
    XCTAssertEqual((replyResponse as? HTTPURLResponse)?.statusCode, 204)
    let continued = text(containing: "Thanks, continuing with that answer.")
    XCTAssertTrue(continued.waitForExistence(timeout: 5))

    endVoiceCall()
    XCTAssertTrue(callOrb.waitForNonExistence(timeout: 5))
    // Wait past the normal 700 ms cleanup window after the call ends.
    try await Task.sleep(for: .milliseconds(900))
    XCTAssertFalse(requestDock.exists)
    XCTAssertGreaterThan(
      continued.frame.maxY, panelFrame.midY,
      "The former request panel's room is released back to the transcript instead of stranding rows above it"
    )

    let beforeMinY = continued.frame.minY
    let startPoint = CGPoint(x: panelFrame.midX, y: panelFrame.midY)
    let endPoint = CGPoint(x: panelFrame.midX, y: min(app.frame.height - 40, panelFrame.midY + 140))
    let root = app.coordinate(withNormalizedOffset: .zero)
    root.withOffset(CGVector(dx: startPoint.x, dy: startPoint.y))
      .press(
        forDuration: 0.08,
        thenDragTo: root.withOffset(CGVector(dx: endPoint.x, dy: endPoint.y)),
        withVelocity: .slow,
        thenHoldForDuration: 0.3
      )

    let scrollToLatest = button("Scroll to latest")
    XCTAssertTrue(
      scrollToLatest.waitForExistence(timeout: 4),
      "Swiping in the former request panel's frame (\(panelFrame)) scrolls the transcript"
    )
    XCTAssertGreaterThan(
      scrollToLatest.frame.minY, panelFrame.midY,
      "Scroll to latest rests above the composer, not above a stuck phantom request panel"
    )
    XCTAssertGreaterThan(
      continued.frame.minY - beforeMinY, 80,
      "The transcript rows move downward when swiping from the former panel's frame"
    )
  }
}

/// The Session sheet title has a 44 pt target without moving its text.
@MainActor
final class TranscriptTouchTargetTests: TouchTargetUITestCase {
  private func openSheet(_ config: Config) async throws {
    try await open("complete", arguments: config.arguments)
    tap(app.buttons["session-title"])
    XCTAssertTrue(app.buttons["session-sheet-title"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(800))
    try await waitUntilStill([app.buttons["session-sheet-title"]])
  }

  /// The edges of `frame` a tap must still reach: 1.5 pt inside its top and bottom.
  private func edges(_ frame: CGRect) -> [CGPoint] {
    [CGPoint(x: frame.midX, y: frame.minY + 1.5), CGPoint(x: frame.midX, y: frame.maxY - 1.5)]
  }

  func testSessionSheetTitleTargetIsAtLeast44Points() async throws {
    for config in Config.all {
      try await openSheet(config)
      let title = assertTarget(app.buttons["session-sheet-title"], "session-sheet-title")
      record("session-sheet-title-\(config.name)", [("title", title)])
      app.terminate()
    }
  }

  /// Taps near either edge of the title open Rename Session.
  func testSessionSheetTitleEdgesAct() async throws {
    try await openSheet(Config.all[0])
    let title = app.buttons["session-sheet-title"]
    for edge in 0..<2 {
      // The alert's keyboard moves the sheet: measure it at rest each time.
      try await Task.sleep(for: .milliseconds(800))
      try await waitUntilStill([title])
      // The sheet's grabber takes touches down to the title's first line;
      // the target grows downward, 44 pt or more below that.
      let frame = title.frame
      let point = edge == 0 ? CGPoint(x: frame.midX, y: frame.minY + 3.5) : edges(frame)[1]
      XCTAssertGreaterThanOrEqual(frame.maxY - frame.minY - 3.5, 44, "\(frame) leaves 44 pt below the grabber")
      tap(at: point)
      let alert = app.alerts["Rename Session"]
      XCTAssertTrue(alert.waitForExistence(timeout: 3), "A tap at \(point) on \(title.frame) renames")
      tap(alert.buttons["Cancel"])
      try await waitUntil(timeout: 3) { !alert.exists }
    }
  }

  /// Accessibility XXXL (`ax5`) layout and audit pass across Onboarding,
  /// Manual Server Entry, Session Header/Transcript, Drawer, and Settings.
  func testAccessibilityPassScreensAndAuditsAtAx5() async throws {
    // 1. Onboarding & Manual Server Entry at ax5 (dark)
    app.terminate()
    launch(arguments: Config.all[3].arguments, environment: ["OPENCODE_PASSWORD": "", "OPENCODE_LAB_FRESH_INSTALL": "1"])
    let heading = app.staticTexts["Keep your coding sessions moving from your phone."]
    XCTAssertTrue(heading.waitForExistence(timeout: 10))
    try await Task.sleep(for: .milliseconds(600))
    saveScreenshot("after-onboarding-ax5-dark")

    let scroll = app.scrollViews.firstMatch
    XCTAssertTrue(scroll.exists)
    XCTAssertGreaterThan(scroll.frame.height, app.frame.height * 0.85, "Onboarding scroll view fills the screen at ax5 instead of losing 45% to a sticky footer")
    try runAccessibilityAudit()

    let manualButton = app.buttons["Enter a Server Manually"]
    for _ in 0..<4 where !manualButton.isHittable {
      scroll.swipeUp()
    }
    XCTAssertTrue(manualButton.waitForExistence(timeout: 5))
    XCTAssertGreaterThanOrEqual(manualButton.frame.height, 52)
    saveScreenshot("after-onboarding-bottom-ax5-dark")
    tap(manualButton)
    let showPassword = app.buttons["Show Password"]
    XCTAssertTrue(showPassword.waitForExistence(timeout: 5))
    _ = assertTarget(showPassword, "Show Password")
    saveScreenshot("after-manual-server-ax5-dark")
    try runAccessibilityAudit()

    // 2. Session Header & Transcript at ax5 (dark + light)
    for config in [Config.all[3], Config.all[2]] {
      try await open("complete", arguments: config.arguments)
      try await Task.sleep(for: .milliseconds(800))
      let sessionTitle = assertTarget(app.buttons["session-title"], "session-title")
      XCTAssertGreaterThanOrEqual(
        sessionTitle.height, 68,
        "\(config.name): session header capsule expands for two lines at ax5 (\(sessionTitle.size))"
      )
      _ = assertTarget(button("Open sessions"), "Open sessions")
      _ = assertTarget(app.buttons["session-menu"], "session-menu")
      let replyCopy = app.buttons["reply-copy"].firstMatch
      if replyCopy.exists {
        XCTAssertGreaterThanOrEqual(replyCopy.frame.minX, 0, "\(config.name): reply copy glyph is not clipped off the left edge")
      }
      saveScreenshot("after-session-ax5-\(config.appearance)")
      try runAccessibilityAudit()
    }

    // 3. Drawer & Settings at ax5 (dark), with Voice set up: the drawer's
    // call button joins Settings, its widest footer.
    var callEnvironment = launchEnvironment
    callEnvironment["OPENCODE_LAB_VOICE_DEMO"] = "1"
    callEnvironment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] = "1"
    try await open("complete", arguments: Config.all[3].arguments, environment: callEnvironment)
    let openSessions = button("Open sessions")
    if !openSessions.isHittable, app.frame.contains(openSessions.frame) {
      openSessions.tapDrawn()
    } else {
      tap(openSessions)
    }
    let newSession = app.buttons["New Session"]
    XCTAssertTrue(newSession.waitForExistence(timeout: 8))
    try await Task.sleep(for: .milliseconds(800))
    let newSessionFrame = assertTarget(newSession, "New Session")
    XCTAssertLessThanOrEqual(
      newSessionFrame.height, 76,
      "New Session pill stays on one line at ax5 instead of wrapping into a vertical stack (\(newSessionFrame.size))"
    )
    XCTAssertGreaterThanOrEqual(newSessionFrame.width, 130, "New Session keeps its words beside the call button (\(newSessionFrame.size))")
    _ = assertTarget(app.buttons["drawer-call"], "drawer-call")
    _ = assertTarget(app.buttons["Settings"], "Settings")
    let drawerSearch = app.buttons["drawer-search"]
    _ = assertTarget(drawerSearch, "drawer-search")
    XCTAssertEqual(
      app.descendants(matching: .any).matching(identifier: "drawer-search").count, 1,
      "Closed drawer search exposes a single drawer-search accessibility element"
    )
    XCTAssertEqual(
      app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Search sessions'")).count, 1,
      "Closed drawer search does not add a duplicate sibling Search sessions node"
    )
    saveScreenshot("after-drawer-ax5-dark")
    try runAccessibilityAudit()

    tap(drawerSearch)
    let searchField = app.textFields["Search sessions"]
    XCTAssertTrue(searchField.waitForExistence(timeout: 5))
    let cancelSearch = app.buttons["drawer-search-cancel"].exists ? app.buttons["drawer-search-cancel"] : app.buttons["Cancel"]
    XCTAssertTrue(cancelSearch.waitForExistence(timeout: 5))
    _ = assertTarget(cancelSearch, "drawer-search-cancel")
    try runAccessibilityAudit()
    tap(cancelSearch)
    XCTAssertTrue(drawerSearch.waitForExistence(timeout: 5))

    tap(app.buttons["Settings"])
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    saveScreenshot("after-settings-ax5-dark")
    try runAccessibilityAudit()
  }
}
