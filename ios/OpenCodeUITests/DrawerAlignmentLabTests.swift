import XCTest

/// One unchanged journey records both builds and reports control centres in points.
@MainActor
final class DrawerAlignmentLabTests: SessionLabUITestCase {
  func testControlsStayOnTheSessionLines() async throws {
    try await reset(mode: "intro")
    var environment = launchEnvironment
    environment["OPENCODE_LAB_SERVER_NAME"] = "My Mac"
    launch(arguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"), environment: environment)
    let phone = button("Open sessions")
    let showSidebar = app.buttons["Show sidebar"]
    let hideSidebar = app.buttons["Hide sidebar"]
    try await waitUntil(timeout: 20) { phone.exists || showSidebar.exists || hideSidebar.exists }
    let isSidebar = !phone.exists
    if isSidebar {
      if showSidebar.exists { tap(showSidebar) }
    } else {
      tap(phone)
    }
    let row = app.buttons["drawer-session-row-ses_lab_rendering"]
    let session = row.exists ? row : app.buttons.matching(NSPredicate(
      format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@",
      "drawer-session-row-", "Session rendering lab"
    )).firstMatch
    XCTAssertTrue(session.waitForExistence(timeout: 15))
    tap(session)
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 15))
    if isSidebar && hideSidebar.exists { tap(hideSidebar) }
    let toggle = isSidebar ? showSidebar : phone
    let plus = app.buttons["Add attachment"]
    XCTAssertTrue(plus.waitForExistence(timeout: 10))
    try await waitUntilStill([toggle, plus])
    let headerFrame = toggle.frame
    let plusFrame = plus.frame
    let moreFrame = app.buttons["More"].frame
    capture("alignment-session-closed")

    try await markSyncPoint()
    tap(toggle)
    let search = app.buttons["drawer-search"]
    let newSession = app.buttons["New Session"]
    let settings = app.buttons["Settings"]
    XCTAssertTrue(search.waitForExistence(timeout: 5))
    try await waitUntilStill([search, newSession, settings])
    let frames = ["session-toggle": headerFrame, "session-more": moreFrame,
                  "composer-plus": plusFrame, "drawer-search": search.frame,
                  "drawer-new-session": newSession.frame, "drawer-settings": settings.frame]
    let report = frames.keys.sorted().map { key in
      let frame = frames[key]!
      return String(format: "%@: centre=(%.2f, %.2f) frame=(%.2f, %.2f, %.2f, %.2f)",
                    key, frame.midX, frame.midY, frame.minX, frame.minY, frame.width, frame.height)
    }.joined(separator: "\n")
    print("DRAWER_ALIGNMENT \(LabCompare.side ?? "test")\n\(report)")
    let attachment = XCTAttachment(string: report)
    attachment.name = "control-centres-points"
    attachment.lifetime = .keepAlways
    add(attachment)
    capture("alignment-drawer-open")
    // The same test must finish on the before build to produce synced evidence.
    if LabCompare.side != "before" {
      XCTAssertEqual(search.frame.midY, headerFrame.midY, accuracy: 1)
      XCTAssertEqual(newSession.frame.midY, plusFrame.midY, accuracy: 1)
      XCTAssertEqual(settings.frame.midY, plusFrame.midY, accuracy: 1)
    }
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint()
    tap(isSidebar ? hideSidebar : app.buttons["Close session list"])
    try await waitUntilStill([toggle, plus])
    XCTAssertEqual(toggle.frame.midY, headerFrame.midY, accuracy: 1)
    XCTAssertEqual(plus.frame.midY, plusFrame.midY, accuracy: 1)
    try await Task.sleep(for: .seconds(1))
    try await markSyncEnd()
  }
}
