import Foundation
import UIKit
import XCTest

/// Shared launch, navigation, and fixture-control helpers for the native UI
/// suites. DEBUG (and PERF) builds pre-seed the saved server from
/// `OPENCODE_LAB_SERVER_URL` (see `AppFeature.State.init`), so every launch
/// restores a connected app; subclasses point `serverURL` at their fixture.
@MainActor
class FixtureUITestCase: XCTestCase {
  let app = XCUIApplication()

  var serverURL: String {
    ProcessInfo.processInfo.environment["APPROVAL_FIXTURE_URL"] ?? "http://127.0.0.1:4105"
  }

  /// Launch environment for the app under test; labs that collect timing marks
  /// point the DEBUG build at their `/lab/mark` endpoint.
  var launchEnvironment: [String: String] {
    ["OPENCODE_PASSWORD": "", "OPENCODE_LAB_SERVER_URL": serverURL]
  }
  var additionalLaunchArguments: [String] { [] }

  /// Launches with a fixed English locale and system keyboard, the suite's
  /// appearance arguments, then `arguments`. `environment` defaults to `launchEnvironment`.
  /// Under `scripts/lab-compare.sh` it also loads the sync marker.
  func launch(arguments: [String] = [], environment: [String: String]? = nil) {
    let launch = LabCompare.launch(
      // Shared simulators can retain another app's keyboard extension. Pin
      // only this launch, without changing the simulator's global preferences.
      arguments: [
        "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        "-AppleKeyboards", "(\"en_US@sw=QWERTY;hw=Automatic\")",
      ] + additionalLaunchArguments + arguments,
      environment: environment ?? launchEnvironment
    )
    app.launchArguments = launch.arguments
    app.launchEnvironment = launch.environment
    app.launch()
  }

  func interfaceStyleArguments(_ appearance: String) -> [String] {
    ["-lab-interface-style", appearance]
  }

  func start(
    mode: String,
    expectsReview: Bool = true,
    sessionTitle: String = "Approval playground",
    launchArguments: [String] = [],
    environment: [String: String]? = nil
  ) async throws {
    let session = try await connect(
      mode: mode, waitFor: sessionTitle, launchArguments: launchArguments, environment: environment
    )
    tap(session)
    if expectsReview { try await waitForRequestDock() }
  }

  /// Launch against the fixture and open the session drawer with `waitFor` visible.
  @discardableResult
  func connect(
    mode: String,
    waitFor sessionTitle: String,
    launchArguments: [String] = [],
    environment: [String: String]? = nil
  ) async throws -> XCUIElement {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: mode)
    launch(arguments: launchArguments, environment: environment)

    let openSessions = button("Open sessions")
    XCTAssertTrue(openSessions.waitForExistence(timeout: 20))
    // XCTest can call the header's drawer button unhittable (at accessibility
    // text sizes, say) while it's drawn on screen and takes taps: tap where
    // it's drawn rather than scrolling the transcript looking for it.
    let openDrawer = {
      if !openSessions.isHittable, self.app.frame.contains(openSessions.frame) {
        openSessions.tapDrawn()
      } else {
        self.tap(openSessions)
      }
    }
    openDrawer()
    let session = app.buttons.matching(NSPredicate(
      // Inbox Sidebar's rows stand in when an earlier run left it on.
      format: "(identifier BEGINSWITH %@ OR identifier BEGINSWITH %@) AND label BEGINSWITH %@",
      "drawer-session-row-", "inbox-row-", sessionTitle
    )).firstMatch
    // The list may still be loading behind a drawer that's already open; tap
    // again only if the drawer didn't open (its button is still on screen).
    if !session.waitForExistence(timeout: 3), !app.buttons["New Session"].exists, openSessions.exists { openDrawer() }
    XCTAssertTrue(session.waitForExistence(timeout: 15))
    return session
  }

  // MARK: Elements

  func button(_ prefix: String) -> XCUIElement {
    app.buttons.matching(NSPredicate(format: "identifier == %@ OR label BEGINSWITH %@", prefix, prefix)).firstMatch
  }

  func text(containing fragment: String) -> XCUIElement {
    app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
  }

  func answerField(named label: String) -> XCUIElement {
    let field = app.textFields[label]
    return field.exists ? field : app.textViews[label]
  }

  /// A live call's orb ("Voice call"). Its panel holds Mute and End.
  var callOrb: XCUIElement { app.buttons["floating-call-orb"] }

  /// Ends the live call, opening the orb's panel first when End isn't showing.
  func endVoiceCall(file: StaticString = #filePath, line: UInt = #line) {
    let end = button("End voice call")
    if !end.exists {
      tap(callOrb, file: file, line: line)
      XCTAssertTrue(end.waitForExistence(timeout: 3), file: file, line: line)
    }
    tap(end, file: file, line: line)
  }

  /// The drawer's search field, opened from the search button in its header.
  func drawerSearchField() -> XCUIElement {
    let field = app.textFields["Search sessions"]
    if !field.exists { tap(app.buttons["drawer-search"]) }
    XCTAssertTrue(field.waitForExistence(timeout: 3))
    return field
  }

  func drawerRow(_ sessionID: String) -> XCUIElement {
    app.buttons["drawer-session-row-\(sessionID)"]
  }

  var transcriptList: XCUIElement { app.collectionViews["transcript-list"] }

  /// The session screen has no navigation bar; the drawer is the way back to
  /// the list. Rows exist from the drawer's first frame but only become
  /// hittable once the content card has moved off them.
  func openDrawer(timeout: TimeInterval = 10) async throws {
    tap(button("Open sessions"))
    try await waitUntil(timeout: timeout) { self.firstDrawerRow.isHittable }
  }

  /// The drawer's Call button, the app's one call button (“Start Call”;
  /// “Show Call” during a call). The session screen offers none.
  var drawerCallButton: XCUIElement { app.buttons["drawer-call"] }

  /// Starts a call the way people do: opens the drawer and taps its Call
  /// button. The drawer stays open under the orb; `closesDrawer` then taps
  /// the session card beside it (near its top, clear of the orb), so the
  /// session is in front again.
  func startCallFromDrawer(closesDrawer: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
    let open = button("Open sessions")
    // Just after `start` the drawer is still closing over the session (with
    // Reduce Motion off), its button not back yet: wait for it to settle
    // shut or open rather than skip opening it.
    let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
      open.exists || (self.firstDrawerRow.isHittable && self.drawerCallButton.exists)
    }, object: nil)
    _ = XCTWaiter.wait(for: [settled], timeout: 5)
    if open.exists { tap(open, file: file, line: line) }
    XCTAssertTrue(drawerCallButton.waitForExistence(timeout: 8), "The drawer offers a call", file: file, line: line)
    tapDrawerFooter(drawerCallButton, file: file, line: line)
    guard closesDrawer else { return }
    closeSessionDrawer(file: file, line: line)
  }

  /// Taps the session card beside the open drawer, near its top, clear of
  /// a floating call's orb, and waits for the drawer to close.
  func closeSessionDrawer(file: StaticString = #filePath, line: UInt = #line) {
    let card = app.buttons["Close session list"]
    XCTAssertTrue(card.waitForExistence(timeout: 5), file: file, line: line)
    card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 5), "The drawer closed", file: file, line: line)
  }

  /// Taps New Session or Settings at the open drawer's foot. The composer's
  /// keyboard, held beside the drawer (`DrawerKeyboardHold`), is still
  /// reported where the system put it, over those controls, so XCTest calls
  /// them unhittable: with the keys up, tap where the control is drawn.
  func tapDrawerFooter(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
    guard app.keyboards.firstMatch.exists else { return tap(element, file: file, line: line) }
    XCTAssertTrue(element.waitForExistence(timeout: 5), file: file, line: line)
    element.tapDrawn()
  }

  /// Settings pushes over the drawer; Back is the navigation bar's system
  /// back button (Settings' own under Reduce Motion), and returns to it.
  var settingsBackButton: XCUIElement {
    app.navigationBars["Settings"].buttons
      .matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Back'")).firstMatch
  }

  var firstDrawerRow: XCUIElement {
    app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "drawer-session-row-")).firstMatch
  }

  // MARK: Attachments

  /// The system photo picker shown inline in the attachment card. It runs
  /// out of process, but XCUITest reaches its grid through accessibility.
  var inlinePhotoPicker: XCUIElement { app.otherElements["inline-photo-picker"] }

  /// One grid cell, newest first, for its label and selection state. The
  /// remote grid reports unreliable cell frames: tap with `tapPickerItem`.
  func pickerItem(_ index: Int) -> XCUIElement {
    inlinePhotoPicker.images.matching(identifier: "PXGGridLayout-Info").element(boundBy: index)
  }

  /// How many grid cells show as selected.
  var selectedPickerItemCount: Int {
    inlinePhotoPicker.images.matching(NSPredicate(format: "selected == true")).count
  }

  /// + → Photos. The menu morphs into the picker card.
  func openInlinePhotoPicker(file: StaticString = #filePath, line: UInt = #line) {
    tap(app.buttons["Add attachment"], file: file, line: line)
    tap(app.buttons["Photos"], file: file, line: line)
    XCTAssertTrue(inlinePhotoPicker.waitForExistence(timeout: 5), file: file, line: line)
    XCTAssertTrue(pickerItem(1).waitForExistence(timeout: 10), "The simulator must contain sample photos", file: file, line: line)
    // The picker explains limited access once per install, over its grid.
    let notice = inlinePhotoPicker.buttons["OK"]
    if notice.waitForExistence(timeout: 1) { notice.tap() }
  }

  /// Taps a cell of the picker's default three-column grid, scrolled to
  /// the top, by its position in the card.
  func tapPickerItem(_ index: Int) {
    let frame = inlinePhotoPicker.frame
    let pitch = frame.width / 3
    let point = CGVector(dx: (CGFloat(index % 3) + 0.5) * pitch, dy: (CGFloat(index / 3) + 0.5) * pitch)
    inlinePhotoPicker.coordinate(withNormalizedOffset: .zero).withOffset(point).tap()
  }

  // MARK: Requests

  /// The pending request, docked in the composer's place.
  var requestDock: XCUIElement { app.descendants(matching: .any)["request-dock"] }

  /// Waits for a request to dock. Nothing opens a sheet on its own.
  func waitForRequestDock(timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) async throws {
    XCTAssertTrue(requestDock.waitForExistence(timeout: timeout), "A pending request docks in the composer's place", file: file, line: line)
    XCTAssertFalse(button("request-review-close").exists, "Requests dock; no sheet opens on its own", file: file, line: line)
  }

  /// The approval fixture's two questions: a single choice that moves on by
  /// itself, then a free answer.
  func answerQuestion(_ text: String) throws {
    tap(button("Use native controls"))
    XCTAssertTrue(app.staticTexts["What should we verify?"].waitForExistence(timeout: 5))
    try enterAnswer(text)
  }

  func enterAnswer(_ text: String) throws {
    let field = answerField(named: "Your answer")
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    reveal(field)
    field.tap()
    field.typeText(text)
    XCTAssertEqual(field.value as? String, text)
  }

  /// The composer's row while a request docks: your own answer, or the
  /// reason a Deny or Dismiss carries.
  var requestBarField: XCUIElement {
    let answer = answerField(named: "Your answer")
    return answer.exists ? answer : answerField(named: "Reason")
  }

  /// Deny or Dismiss in one step, with an optional reason for the agent
  /// typed into the composer's row first.
  func decline(_ verb: String, reason: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
    if let reason {
      let field = requestBarField
      XCTAssertTrue(field.waitForExistence(timeout: 5), file: file, line: line)
      field.tap()
      field.typeText(reason)
    }
    tap(button("request-\(verb)"), file: file, line: line)
  }

  // MARK: Interaction

  func tap(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
    reveal(element)
    XCTAssertTrue(element.exists || element.waitForExistence(timeout: 5), file: file, line: line)
    let drawnControl = restsInOpenModelPicker(element) || (!element.isHittable && restsInComposerOrAttachmentMenu(element))
    XCTAssertTrue(drawnControl || element.isHittable, file: file, line: line)
    XCTAssertTrue(element.isEnabled, file: file, line: line)
    // Audited controls take their centre and corners in turn (TapPoints.swift).
    if TapAudit.covers(element) { element.tapDrawn() } else if drawnControl { element.tapDrawn(at: .centre) } else { element.tap() }
  }

  /// The Plus Menu's composer text view, model chip and UIPasteControl report false
  /// `isHittable` on iOS 27 even though coordinate taps focus/paste. Scrolling
  /// for these fixed controls only moves the transcript or dismisses the menu.
  /// Keep the fallback bounded to their drawn surfaces; tests still assert
  /// the resulting keyboard, draft, attachment or dismissal.
  func restsInComposerOrAttachmentMenu(_ element: XCUIElement) -> Bool {
    guard element.exists, !element.frame.isEmpty, app.frame.contains(element.frame) else { return false }
    let menu = app.descendants(matching: .any)["attachment-menu"]
    if element.label == "Paste", menu.exists, menu.frame.insetBy(dx: -1, dy: -1).contains(element.frame) {
      return true
    }
    let composer = app.descendants(matching: .any)["session-composer"]
    guard composer.exists, composer.frame.insetBy(dx: -1, dy: -1).contains(element.frame) else { return false }
    let input = element.elementType == .textView && element.label == "Message"
    let model = element.elementType == .button && element.label == "Choose model"
    guard input || model, !menu.exists,
          !app.buttons["plus-photo-all-photos"].exists, !app.descendants(matching: .any)["model-list"].exists
    else { return false }
    let keyboard = app.keyboards.firstMatch
    return !keyboard.exists || !keyboard.frame.intersects(element.frame)
  }

  /// iOS 27's XCTest (Xcode 27.0) reports everything in the open model list,
  /// its level stack and its row menu as unhittable while they're modal and
  /// the list's search field holds the keyboard, though taps land. Their own
  /// controls resting wholly on screen (list rows wholly inside the visible
  /// rows) are tapped where they sit instead of scrolled for, which would
  /// pull the list closed.
  func restsInOpenModelPicker(_ element: XCUIElement) -> Bool {
    let list = app.descendants(matching: .any)["model-list"]
    guard element.exists, list.exists else { return false }
    let id = element.identifier
    guard ["model-row-", "model-stack-level-", "model-menu-", "model-list-grabber", "model-search"]
      .contains(where: id.hasPrefix)
    else { return false }
    let frame = element.frame
    let window = app.windows.firstMatch.frame
    guard !frame.isEmpty, window.contains(frame) else { return false }
    let keyboard = app.keyboards.firstMatch
    if keyboard.exists, keyboard.frame.intersects(frame) { return false }
    guard id.hasPrefix("model-row-") else { return true }
    let rows = list.scrollViews.firstMatch
    return rows.exists && rows.frame.insetBy(dx: -1, dy: -1).contains(frame)
  }

  /// Runs `body` without XCTest waiting for the app to settle around each
  /// action. iOS 27's glass context menu keeps animations open for as long
  /// as it's up, so a hold, a tap inside its menu and the tap that closes it
  /// each wait out XCTest's 60 s idle timeout otherwise (the SwiftUI list
  /// too). Private (`-[XCUIApplication _performWithInteractionOptions:block:]`,
  /// skip pre- and post-event quiescence); plain `body` if it goes away.
  func withoutSettling<T>(_ body: () throws -> T) throws -> T {
    let selector = NSSelectorFromString("_performWithInteractionOptions:block:")
    guard app.responds(to: selector) else { return try body() }
    typealias Perform = @convention(c) (AnyObject, Selector, UInt, @convention(block) () -> Void) -> Void
    let perform = unsafeBitCast(app.method(for: selector), to: Perform.self)
    return try withoutActuallyEscaping(body) { body in
      var result: Result<T, Error>?
      perform(app, selector, 0b11) { result = Result { try body() } }
      guard let result else { return try body() }
      return try result.get()
    }
  }

  /// Holds `element` until its context menu opens (`withoutSettling`).
  func holdForMenu(_ element: XCUIElement, duration: TimeInterval = 1.0) {
    _ = try? withoutSettling { element.press(forDuration: duration) }
  }

  /// Closes an open context menu by tapping clear of it (`withoutSettling`).
  func dismissMenu() {
    _ = try? withoutSettling { app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.96)).tap() }
  }

  func reveal(_ element: XCUIElement) {
    if !element.exists { _ = element.waitForExistence(timeout: 2) }
    // The dock clips its choices under its actions, so a clipped row isn't
    // hittable; scroll the dock for anything in its column (its scroll
    // view's own accessibility frame is unreliable), the transcript otherwise.
    for _ in 0..<18 {
      if element.exists && (element.isHittable || restsInOpenModelPicker(element) || restsInComposerOrAttachmentMenu(element)) { return }
      let dock = requestDock
      let inDock = dock.exists && element.exists
        && element.frame.minX >= dock.frame.minX - 1 && element.frame.maxX <= dock.frame.maxX + 1
      let scroll = inDock ? dock : app.scrollViews.allElementsBoundByIndex.last(where: \.isHittable) ?? app
      if element.exists && element.frame.midY < scroll.frame.midY { scroll.swipeDown(velocity: .slow) }
      else { scroll.swipeUp(velocity: .slow) }
    }
    XCTFail("Could not expose a safe tap point for \(element.label)")
  }

  func capture(_ name: String) {
    let attachment = XCTAttachment(screenshot: app.screenshot())
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  /// Writes a screenshot to `.lab-output/<folder>` and attaches it, so a
  /// recording keeps its stills beside the result bundle.
  func saveScreen(_ name: String, into folder: String) {
    let data = app.screenshot().pngRepresentation
    let output = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent(".lab-output/\(folder)")
    try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    try? data.write(to: output.appendingPathComponent("\(name).png"))
    let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  /// The `key=value …` measurements a `-lab-…-trace` probe leaves in
  /// `element`'s value, by key.
  func labValues(_ element: XCUIElement) -> [String: CGFloat] {
    guard element.waitForExistence(timeout: 2), let value = element.value as? String else { return [:] }
    return Dictionary(value.split(separator: " ").compactMap { pair in
      let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
      guard parts.count == 2, let number = Double(parts[1]) else { return nil }
      return (parts[0], CGFloat(number))
    }, uniquingKeysWith: { $1 })
  }

  /// The scripted lab call's launch environment, its audio muted, so no sound
  /// reaches the room. `environment` is the suite's `super.launchEnvironment`.
  func voiceDemo(_ environment: [String: String]) -> [String: String] {
    var environment = environment
    environment["OPENCODE_LAB_VOICE_DEMO"] = "1"
    environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] = "1"
    return environment
  }

  func beat(_ seconds: Double = 1.2) async throws {
    try await Task.sleep(for: .seconds(seconds))
  }

  /// New text glides up from behind the composer while the transcript
  /// follows, and XCTest fails a hittability query on text that moves under
  /// it instead of answering false. Wait for the text to rest above the
  /// composer; pixel checks prove it is painted.
  func waitUntilAboveComposer(_ element: XCUIElement, timeout: TimeInterval = 20) async throws {
    let composer = app.descendants(matching: .any)["session-composer"]
    var previous = CGRect.null
    try await waitUntil(timeout: timeout) {
      guard element.exists else { return false }
      let frame = element.frame
      defer { previous = frame }
      return frame == previous && frame.minY >= 0 && frame.maxY <= composer.frame.minY
    }
  }

  /// Waits until every element exists and holds its frame across three
  /// samples: entrances, springs and layout passes have settled. Measure a
  /// frame you compare later only after this, not after a fixed pause.
  func waitUntilStill(_ elements: [XCUIElement], timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line) async throws {
    var previous: [CGRect] = []
    var still = 0
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      let present = elements.allSatisfy(\.exists)
      let frames = present ? elements.map(\.frame) : []
      still = present && frames == previous ? still + 1 : 0
      if still >= 2 { return }
      previous = frames
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTFail("Still moving after \(timeout) s: \(previous)", file: file, line: line)
  }

  func waitUntil(timeout: TimeInterval = 8, _ condition: @escaping () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertTrue(condition(), "UI did not reach the expected state")
  }

  // MARK: Fixture

  func reset(mode: String, emitEvent: Bool = true) async throws {
    _ = try await fixture(path: "/fixture/reset", body: ["mode": mode, "emitEvent": emitEvent])
  }

  func fixture(path: String, body: [String: Any]? = nil) async throws -> Data {
    var components = try XCTUnwrap(URLComponents(string: serverURL))
    components.path = path
    components.query = nil
    var request = URLRequest(url: try XCTUnwrap(components.url))
    request.timeoutInterval = 5
    if let body {
      request.httpMethod = "POST"
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let (data, response) = try await URLSession.shared.data(for: request)
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "Start the loopback fixture before running UI tests")
    return data
  }
}

/// Base class for UI tests driven by `scripts/session-lab.py`.
@MainActor
class SessionLabUITestCase: FixtureUITestCase {
  /// Xcode exposes `TEST_RUNNER_SESSION_LAB_PORT` here as `SESSION_LAB_PORT`.
  /// Point parallel runs at their own `scripts/session-lab.py --port N serve`;
  /// two runners resetting one fixture contaminate each other.
  override var serverURL: String {
    let environment = ProcessInfo.processInfo.environment
    return "http://127.0.0.1:" + (environment["SESSION_LAB_PORT"] ?? environment["TEST_RUNNER_SESSION_LAB_PORT"] ?? "4110")
  }

  /// Report sessions (made by the app or a test) outlive checkpoint
  /// selection. Left over from earlier tests they stack above Session
  /// rendering lab in the drawer, and about sixteen push its row under the
  /// bottom buttons, where `connect` can't tap it. Each test starts without
  /// them; best effort, since some lab tests skip without a fixture.
  override func setUp() async throws {
    try await super.setUp()
    TapAudit.reset()
    guard let stateURL = URL(string: serverURL + "/lab/state"),
      let (data, _) = try? await URLSession.shared.data(from: stateURL),
      let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let sessions = state["reportSessions"] as? [String: Any]
    else { return }
    for id in sessions.keys {
      guard let url = URL(string: serverURL + "/api/session/" + id) else { continue }
      var request = URLRequest(url: url)
      request.httpMethod = "DELETE"
      request.timeoutInterval = 5
      _ = try? await URLSession.shared.data(for: request)
    }
  }

  /// Checkpoints are selected, not reset; `mode` is a `session-lab.py` checkpoint.
  override func reset(mode: String, emitEvent: Bool = true) async throws {
    _ = try await fixture(path: "/lab/select", body: ["checkpoint": mode])
  }

  /// Every checkpoint reuses one session id, so a transcript persisted by the
  /// previous test would be restored as this test's first frame.
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_DISABLE_TRANSCRIPT_DISK_CACHE"] = "1"
    return environment
  }

  func fetchLabState() async throws -> [String: Any] {
    try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any] ?? [:]
  }

  func unwrapLabState(file: StaticString = #filePath, line: UInt = #line) async throws -> [String: Any] {
    let data = try await fixture(path: "/lab/state")
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], file: file, line: line)
  }

  /// Polls `/lab/state` until `check` holds. It asks the fixture over HTTP,
  /// not accessibility, so waiting doesn't stall the app's main thread while
  /// a scroll trace records its motion.
  func waitForLab(
    _ description: String, timeout: TimeInterval = 30,
    file: StaticString = #filePath, line: UInt = #line,
    _ check: @escaping ([String: Any]) -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    var state: [String: Any] = [:]
    while Date() < deadline {
      state = try await fetchLabState()
      if check(state) { return }
      try await Task.sleep(for: .milliseconds(200))
    }
    XCTFail("The lab never reached \(description) in \(timeout) s", file: file, line: line)
  }

  /// Waits for the lab's scripted stream (window stream, arrivals, a turn,
  /// a tool burst, delegations) to finish; the next one can't start before.
  func waitForLabStreamToEnd(timeout: TimeInterval = 30, file: StaticString = #filePath, line: UInt = #line) async throws {
    try await waitForLab("the end of its stream", timeout: timeout, file: file, line: line) {
      $0["windowStreamActive"] as? Bool == false
    }
  }

  /// Transcript content a following reader has carried up under the session
  /// header still reports itself hittable, but a tap there lands on the
  /// header (the title opens the Session sheet). Scrolls the transcript back
  /// until `element` sits below the header.
  func revealBelowHeader(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(element.waitForExistence(timeout: 10), file: file, line: line)
    let title = app.buttons["session-title"]
    let transcript = app.collectionViews.firstMatch
    for _ in 0..<8 {
      guard title.exists, element.frame.minY < title.frame.maxY + 24 else { return }
      transcript.swipeDown(velocity: .slow)
    }
    XCTFail("\(element.label) stays under the session header", file: file, line: line)
  }

  /// With `-lab-glass-trace`, each stage the background-work glass passed
  /// through, and why it closed without landing (`fade`, `reset`).
  func backgroundWorkStages() -> [String] {
    let log = app.descendants(matching: .any)["background-work-stages"]
    return (log.value as? String ?? "").split(separator: " ").map(String.init)
  }
}

extension XCUIApplication {
  /// Premultiplied RGBA bytes of the screenshot pixels inside `frame` (points).
  /// Accessibility can report content that a stale hosted cell never painted;
  /// pixels prove it is on screen.
  func rgba(in frame: CGRect) throws -> [UInt8] {
    let pixels = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
    let scaleX = CGFloat(pixels.width) / self.frame.width
    let scaleY = CGFloat(pixels.height) / self.frame.height
    let rect = CGRect(x: frame.minX * scaleX, y: frame.minY * scaleY, width: frame.width * scaleX, height: frame.height * scaleY)
      .integral.intersection(CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
    let crop = try XCTUnwrap(pixels.cropping(to: rect))
    let width = crop.width, height = crop.height
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    rgba.withUnsafeMutableBytes { buffer in
      let context = CGContext(
        data: buffer.baseAddress, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
      )
      context?.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return rgba
  }

  /// Fraction of pixels inside `frame` that differ from its top-left
  /// background pixel: ink proves glyphs are painted.
  func inkFraction(in frame: CGRect) throws -> Double {
    let pixels = try rgba(in: frame)
    let background = pixels[0..<3].map(Int.init)
    return fraction(of: pixels) { offset in
      zip(background, pixels[offset..<offset + 3]).contains { abs($0 - Int($1)) > 48 }
    }
  }

  /// One screenshot, kept as its image (for crops) and its pixels, so every
  /// sample and crop comes from one frame.
  func screenFrame() throws -> (image: CGImage, pixels: ScreenPixels) {
    let image = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
    let width = image.width, height = image.height
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    rgba.withUnsafeMutableBytes { buffer in
      let context = CGContext(
        data: buffer.baseAddress, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
      )
      context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return (image, ScreenPixels(rgba: rgba, width: width, height: height, scale: CGFloat(width) / self.frame.width))
  }

  /// One screenshot, sampled by point.
  func screenPixels() throws -> ScreenPixels {
    try screenFrame().pixels
  }

  /// Fraction of near-black pixels inside `frame` (light appearance only).
  func darkFraction(in frame: CGRect) throws -> Double {
    let pixels = try rgba(in: frame)
    return fraction(of: pixels) { max(pixels[$0], pixels[$0 + 1], pixels[$0 + 2]) < 90 }
  }

  private func fraction(of pixels: [UInt8], where matches: (Int) -> Bool) -> Double {
    let count = stride(from: 0, to: pixels.count, by: 4).count(where: matches)
    return Double(count) / Double(pixels.count / 4)
  }
}

struct ScreenPixels {
  let rgba: [UInt8]
  let width: Int
  let height: Int
  /// Pixels per point.
  let scale: CGFloat

  /// The pixel under `point` (in points), or nil off screen.
  func rgb(at point: CGPoint) -> (r: Int, g: Int, b: Int)? {
    let x = Int(point.x * scale), y = Int(point.y * scale)
    guard x >= 0, y >= 0, x < width, y < height else { return nil }
    let offset = (y * width + x) * 4
    return (Int(rgba[offset]), Int(rgba[offset + 1]), Int(rgba[offset + 2]))
  }

  /// Fraction of `count` points on a circle of `radius` around `center` that match.
  func fraction(around center: CGPoint, radius: CGFloat, count: Int = 72, where matches: ((r: Int, g: Int, b: Int)) -> Bool) -> Double {
    let hits = (0..<count).count(where: { index in
      let angle = Double(index) / Double(count) * 2 * .pi
      let point = CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
      return rgb(at: point).map(matches) ?? false
    })
    return Double(hits) / Double(count)
  }

  /// Fraction of the points in a square of `side` around `center`, every half point, that match.
  func fraction(in center: CGPoint, side: CGFloat, where matches: ((r: Int, g: Int, b: Int)) -> Bool) -> Double {
    let steps = Int(side * 2)
    var hits = 0
    for row in 0...steps {
      for column in 0...steps {
        let point = CGPoint(x: center.x - side / 2 + CGFloat(column) / 2, y: center.y - side / 2 + CGFloat(row) / 2)
        if rgb(at: point).map(matches) ?? false { hits += 1 }
      }
    }
    return Double(hits) / Double((steps + 1) * (steps + 1))
  }
}
