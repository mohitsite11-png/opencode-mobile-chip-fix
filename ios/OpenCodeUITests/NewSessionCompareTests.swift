import Foundation
import XCTest

/// A new session for `scripts/lab-compare.sh` (OC-209), unchanged on both
/// builds: before, the project is a capsule in the header and the Project
/// sheet; after, recent projects sit above the composer and fold down to the
/// chosen one while composing, the sheet browses the server's folders, and a
/// call creates the session at once. Each touch is marked; where a build
/// lacks the control, the same touch lands somewhere harmless.
@MainActor
final class NewSessionCompareTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] { voiceDemo(super.launchEnvironment) }

  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  private func point(_ p: CGPoint) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: p.x, dy: p.y))
  }

  /// A spot that does nothing on either build: the empty draft above the composer.
  private var harmless: CGPoint { CGPoint(x: app.frame.midX, y: app.frame.height * 0.3) }

  /// Sending changes the header right under the marker (the title arrives),
  /// which can split its flash in two: mark the moment, then send a beat later.
  private func send() async throws {
    let target = app.buttons["Send message"].frame
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(0.5))
    point(CGPoint(x: target.midX, y: target.midY)).tap()
  }

  private func tapMarked(_ element: XCUIElement, orElse fallback: CGPoint? = nil) async throws {
    let target = element.exists && element.isHittable ? CGPoint(x: element.frame.midX, y: element.frame.midY) : (fallback ?? harmless)
    try await markSyncPoint()
    point(target).tap()
  }

  private func openNewSession() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab")
    try await openDrawer()
    let newSession = button("New Session")
    XCTAssertTrue(newSession.waitForExistence(timeout: 5))
    try await waitUntilStill([newSession, firstDrawerRow])
    try await Task.sleep(for: .seconds(1))
    try await tapMarked(newSession)
    try await Task.sleep(for: .seconds(2.5))
  }

  /// Project subtitle, native sheet, and an outside-the-five choice: every
  /// action starts on the same video frame on both builds.
  func testProjectPickerContinuity() async throws {
    try await openNewSession()
    func row(_ name: String) -> XCUIElement {
      app.buttons.matching(identifier: "draft-project-row").matching(NSPredicate(format: "label == %@", name)).firstMatch
    }
    let names = ["Session lab", "harbor-api", "tidepool-web", "field-notes"]
    let initialY = names.map { row($0).frame.minY }
    for name in ["field-notes", "harbor-api"] {
      try await markSyncPoint()
      tap(row(name))
      try await Task.sleep(for: .seconds(1))
    }
    try await markSyncPoint()
    tap(app.buttons["draft-projects-all"])
    XCTAssertTrue(app.navigationBars["Project"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))
    capture("project-picker-dark")
    let search = app.searchFields.firstMatch
    tap(search)
    search.typeText("pantry")
    let pantry = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'pantry'")).firstMatch
    XCTAssertTrue(pantry.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(0.5))
    try await markSyncPoint()
    tap(pantry)
    XCTAssertTrue(app.navigationBars["Project"].waitForNonExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))
    let outsideY = names.map { row($0).frame.minY }
    print("PROJECT_SLOTS outside delta: \(zip(initialY, outsideY).map { $1 - $0 })")
    try await markSyncPoint()
    tap(row("harbor-api"))
    try await Task.sleep(for: .seconds(1))
    print("PROJECT_SLOTS return delta: \(zip(initialY, names.map { row($0).frame.minY }).map { $1 - $0 })")
    try await markSyncEnd()
  }

  /// Choose a recent project, start typing, send.
  func testNewSessionWithARecentProject() async throws {
    try await openNewSession()
    let project = app.buttons.matching(identifier: "draft-project-row").matching(NSPredicate(format: "label == 'tidepool-web'")).firstMatch
    let capsule = app.buttons["Project"]
    // After: the row. Before: the header's capsule, then the sheet's row.
    try await tapMarked(project.exists ? project : capsule)
    try await Task.sleep(for: .seconds(1.8))
    try await tapMarked(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'tidepool-web'")).firstMatch)
    try await Task.sleep(for: .seconds(1.8))
    let message = answerField(named: "Message")
    try await tapMarked(message)
    try await Task.sleep(for: .seconds(1.5))
    message.typeText("Rename the offline banner")
    try await Task.sleep(for: .seconds(1))
    try await send()
    try await Task.sleep(for: .seconds(4))
    try await markSyncEnd()
  }

  /// Choose a recent project and start a call: after, the call's session is
  /// created at once; before, it waits for the call's first request.
  func testNewSessionCall() async throws {
    try await openNewSession()
    let project = app.buttons.matching(identifier: "draft-project-row").matching(NSPredicate(format: "label == 'field-notes'")).firstMatch
    // After: the row, twice. Before: the header's capsule, then the sheet's row.
    try await tapMarked(project.exists ? project : app.buttons["Project"])
    try await Task.sleep(for: .seconds(1.8))
    try await tapMarked(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'field-notes'")).firstMatch)
    try await Task.sleep(for: .seconds(1.8))
    tap(button("Open sessions"))
    _ = drawerCallButton.waitForExistence(timeout: 5)
    try await tapMarked(drawerCallButton)
    closeSessionDrawer()
    try await Task.sleep(for: .seconds(6))
    // Before, End rests on the call bar; after, it's in the orb's panel.
    let end = button("End voice call")
    if !end.exists { tap(callOrb) }
    try await tapMarked(end)
    try await Task.sleep(for: .seconds(2.5))
    try await markSyncEnd()
  }

  /// Choose a folder on the server (after only), then send.
  func testNewSessionInAServerFolder() async throws {
    try await openNewSession()
    let all = app.buttons["All Projects"]
    try await tapMarked(all.exists ? all : app.buttons["Project"])
    XCTAssertTrue(app.navigationBars["Project"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.5))
    let title = app.navigationBars["Project"].frame
    let sheetTitle = CGPoint(x: title.midX, y: title.midY)
    try await tapMarked(app.buttons["choose-folder"], orElse: sheetTitle)
    try await Task.sleep(for: .seconds(1.5))
    try await tapMarked(app.buttons["code"], orElse: sheetTitle)
    try await Task.sleep(for: .seconds(1.5))
    try await tapMarked(app.buttons["lantern-ios"], orElse: sheetTitle)
    try await Task.sleep(for: .seconds(1.5))
    try await tapMarked(app.buttons["Select Folder"], orElse: sheetTitle)
    try await Task.sleep(for: .seconds(1.8))
    // Before, the sheet is still up: Cancel. After, it closed on Select.
    let cancel = app.buttons["Cancel"]
    try await tapMarked(cancel.exists ? cancel : app.buttons["no-such-control"])
    try await Task.sleep(for: .seconds(1.5))
    let message = answerField(named: "Message")
    try await tapMarked(message)
    try await Task.sleep(for: .seconds(1.2))
    message.typeText("Hello from the folder")
    try await Task.sleep(for: .seconds(1))
    try await send()
    try await Task.sleep(for: .seconds(4))
    try await markSyncEnd()
  }
}
