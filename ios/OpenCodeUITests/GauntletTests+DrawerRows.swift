import XCTest

extension GauntletTests {
  /// The drawer's text shares one leading edge: the title, search, section
  /// headers, shortcut rows and every session row, with indicators in a
  /// gutter left of it and the selected highlight standing out past it.
  func testDrawerSharesOneLeadingTextEdge() async throws {
    for appearance in ["light", "dark"] {
      appearanceOverride = appearance
      try await connectDrawer()
      for session in [id(6), id(7)] where !status(session).contains("Pinned") {
        drawerRow(session).press(forDuration: 0.8)
        tap(app.buttons["Pin"])
        try await waitUntil(timeout: 2) { self.status(session).contains("Pinned") }
      }
      try await act("ask", ["sessionID": id(7)])
      try await act("start", ["sessionID": id(3)])
      try await act("end", ["sessionID": id(4)])
      try await waitUntil(timeout: 5) {
        self.status(self.id(7)).contains("Needs your input")
          && self.status(self.id(3)).contains("Working")
          && self.status(self.id(4)).contains("Unread")
      }
      try await Task.sleep(for: .milliseconds(400))
      capture("drawer-left-edge-\(appearance)")

      // Ink, not frames: headers report their whole cell. The drawer's title
      // sets the edge; every section header starts there, and every row's
      // text is painted from it with nothing in the few points before, so an
      // indicator in the gutter never pushes a title along.
      func firstInk(_ element: XCUIElement, y: CGFloat? = nil) throws -> CGFloat? {
        let strip = CGRect(x: 0, y: y ?? element.frame.midY - 8, width: 200, height: 16)
        return try inkColumns(in: strip).firstIndex(of: true).map(CGFloat.init)
      }
      let title = app.descendants(matching: .any)["drawer-title"]
      XCTAssertEqual(title.label, "Kit’s MacBook Pro", "One server: the title is its name")
      XCTAssertNotEqual(title.elementType, .button, "and plain, no menu: there's nothing to switch to")
      XCTAssertFalse(title.label.contains("127.0.0.1") || title.label.contains(":"), "never its address or port")
      let edge = try XCTUnwrap(try firstInk(title))
      XCTAssertEqual(edge, 20, accuracy: 3, "One leading edge, 20 pt in, with no gutter before it")
      // A header's text sits at the bottom of its cell, below the room above
      // it, so its whole cell is searched rather than a strip at its middle.
      for header in ["Pinned", "Recents"] {
        let cell = app.staticTexts[header].frame
        let ink = try inkColumns(in: CGRect(x: 0, y: cell.minY, width: 200, height: cell.height)).firstIndex(of: true).map(CGFloat.init)
        XCTAssertEqual(try XCTUnwrap(ink), edge, accuracy: 2, "\(header) starts on the title's edge")
      }
      let rows = [app.buttons["drawer-catch-up"]] + [1, 3, 4, 6, 7].map { drawerRow(id($0)) }
      for row in rows {
        let ink = try inkColumns(in: CGRect(x: edge - 6, y: row.frame.midY - 8, width: 14, height: 16))
        XCTAssertFalse(ink.prefix(5).contains(true), "\(row.label): nothing in the 5 pt before the text edge")
        XCTAssertTrue(ink.dropFirst(5).prefix(7).contains(true), "\(row.label): its text starts on the edge")
      }
      let selected = drawerRow(id(1))
      XCTAssertTrue(selected.isSelected)
      let highlight = try inkColumns(in: CGRect(x: 0, y: selected.frame.midY - 8, width: edge, height: 16), threshold: 12).firstIndex(of: true)
      XCTAssertLessThan(try XCTUnwrap(highlight, "The selected row is highlighted"), Int(edge) - 4, "The highlight stands out past the text edge")
      // Status trails the title, under the search button: the unread,
      // waiting and working rows have ink at their trailing end and none
      // before their titles.
      let drawerWidth = min(app.frame.width * 0.75, 400)
      let statusMaxX = drawerWidth - 24
      for session in [id(3), id(4), id(7)] {
        let row = drawerRow(session)
        let status = try inkColumns(in: CGRect(x: statusMaxX - 30, y: row.frame.midY - 8, width: 32, height: 16))
        XCTAssertTrue(status.contains(true), "\(row.label): its status trails the title")
        let lead = try inkColumns(in: CGRect(x: 2, y: row.frame.midY - 8, width: edge - 4, height: 16))
        XCTAssertFalse(lead.contains(true), "\(row.label): nothing before the title")
      }
      app.terminate()
    }
  }

  /// The strongest contrast in `element`'s frame against its top-left pixel:
  /// near 255 for primary text, well under it for secondary.
  private func peakContrast(_ element: XCUIElement) throws -> Int {
    let pixels = try app.rgba(in: element.frame)
    let background = pixels[0..<3].map(Int.init)
    return stride(from: 0, to: pixels.count, by: 4).map { offset in
      (0..<3).map { abs(Int(pixels[offset + $0]) - background[$0]) }.max() ?? 0
    }.max() ?? 0
  }

  /// Per point column of `frame`, whether any pixel differs from the frame's
  /// top-left pixel by more than `threshold` in a channel.
  private func inkColumns(in frame: CGRect, threshold: Int = 48) throws -> [Bool] {
    let pixels = try app.rgba(in: frame)
    let scale = CGFloat(XCUIScreen.main.screenshot().image.cgImage?.width ?? 1) / app.frame.width
    // `rgba` crops the pixel-integral rect.
    let left = (frame.minX * scale).rounded(.down)
    let width = Int((frame.maxX * scale).rounded(.up) - left), height = pixels.count / 4 / max(width, 1)
    let background = pixels[0..<3].map(Int.init)
    return (0..<Int(frame.width)).map { point in
      let columns = max(0, Int((frame.minX + CGFloat(point)) * scale - left))..<min(width, Int((frame.minX + CGFloat(point + 1)) * scale - left))
      return columns.contains { x in
        (0..<height).contains { y in
          let offset = (y * width + x) * 4
          return zip(background, pixels[offset..<offset + 3]).contains { abs($0 - Int($1)) > threshold }
        }
      }
    }
  }

  /// The drawer's title is always the server in use by name; with one
  /// server just the name, with several "My Mac ⌄", a menu of the servers and Manage
  /// Servers…. An outage dims it, with no mark beside it, and its menu (one
  /// server gains one only then) offers Try Again. Search is a glass button
  /// beside it that opens the field in the title's place.
  func testDrawerTitleServersAndSearch() async throws {
    for appearance in ["light", "dark"] {
      appearanceOverride = appearance
      var environment = launchEnvironment
      environment["OPENCODE_LAB_SERVER_NAME"] = "My Mac"
      environment["OPENCODE_LAB_EXTRA_SERVERS"] = "http://studio.tail1234.ts.net:4096,http://kits-mini.local:4096"
      try await connect(mode: "scenario", waitFor: "Investigate slow startup", environment: environment)
      let title = app.descendants(matching: .any)["drawer-title"]
      XCTAssertTrue(title.waitForExistence(timeout: 5))
      XCTAssertEqual(title.label, "My Mac", "Several servers: the title is the server in use")
      try await Task.sleep(for: .milliseconds(500))
      capture("v2-three-servers-\(appearance)")
      XCTAssertGreaterThan(try peakContrast(title), 215, "Online, the title is at full strength")

      // An outage dims the title, and the menu offers Try Again.
      try await act("outage", ["enabled": true])
      try await waitUntil(timeout: 15) { title.value as? String == "Offline" }
      try await Task.sleep(for: .milliseconds(500))
      XCTAssertLessThan(try peakContrast(title), 195, "Offline, the title dims")
      XCTAssertFalse(app.buttons["Offline"].exists, "and nothing appears beside it")
      capture("v2-three-servers-offline-\(appearance)")
      tap(title)
      XCTAssertTrue(app.buttons["Try Again"].waitForExistence(timeout: 3), "Several servers: Try Again is in the menu")
      XCTAssertTrue(app.buttons["Manage Servers…"].exists)
      try await Task.sleep(for: .milliseconds(400))
      capture("v2-server-menu-offline-\(appearance)")
      tap(app.buttons["Try Again"])
      try await act("outage", ["enabled": false])
      try await waitUntil(timeout: 20) { (title.value as? String ?? "").isEmpty }
      try await Task.sleep(for: .milliseconds(500))
      XCTAssertGreaterThan(try peakContrast(title), 215, "Back online, it's at full strength again")

      tap(title)
      XCTAssertTrue(app.buttons["Manage Servers…"].waitForExistence(timeout: 3))
      XCTAssertTrue(app.buttons["Studio"].exists || app.switches["Studio"].exists, "Names, never addresses: studio.tail1234.ts.net reads Studio")
      XCTAssertTrue(app.buttons["Kits Mini"].exists || app.switches["Kits Mini"].exists, "kits-mini.local reads Kits Mini")
      try await Task.sleep(for: .milliseconds(400))
      capture("v2-server-menu-\(appearance)")
      tap(app.buttons["Manage Servers…"])
      // Settings, at the server page: every saved server, the current one
      // checked, and Add Server; each has Rename, Edit and (but the
      // current) Remove.
      let studio = app.buttons["settings-server-Studio"]
      XCTAssertTrue(studio.waitForExistence(timeout: 5), "Manage Servers… opens the server page")
      XCTAssertTrue(studio.isHittable)
      XCTAssertTrue((app.buttons["settings-server-My Mac"].value as? String)?.hasPrefix("Current server, ") == true, "VoiceOver reads the current server and its address")
      XCTAssertTrue(app.buttons["settings-add-server"].exists)
      try await Task.sleep(for: .milliseconds(500))
      capture("v2-settings-servers-\(appearance)")
      tap(app.buttons["Studio options"])
      XCTAssertTrue(app.buttons["Remove…"].waitForExistence(timeout: 3), "Another server can be removed")
      XCTAssertTrue(app.buttons["Rename…"].exists)
      tap(app.buttons["Edit…"])
      let form = app.navigationBars["Edit Server"]
      XCTAssertTrue(form.waitForExistence(timeout: 5), "Edit… opens the server's form over Settings")
      tap(form.buttons["Cancel"])
      try await waitUntil(timeout: 5) { !form.exists }
      XCTAssertTrue(studio.waitForExistence(timeout: 3), "Cancel returns to the server page")
      // Back to Settings, then Back to the drawer, open as it was.
      tap(app.navigationBars.buttons["Settings"])
      XCTAssertTrue(settingsBackButton.waitForExistence(timeout: 5))
      tap(settingsBackButton)
      try await waitUntil(timeout: 5) { self.app.descendants(matching: .any)["drawer-title"].isHittable }

      let search = drawerSearchField()
      XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "Search opens focused")
      // The glass grows over the title, which fades out beneath it.
      try await waitUntil(timeout: 2) { !(title.exists && title.isHittable) }
      search.typeText("composer")
      try await waitUntil(timeout: 5) { !self.drawerRow(self.id(1)).exists }
      XCTAssertTrue(drawerRow(id(2)).exists, "Search filters the list")
      try await Task.sleep(for: .milliseconds(400))
      capture("v2-search-\(appearance)")
      tap(app.buttons["drawer-search-cancel"])
      try await waitUntil(timeout: 3) { title.isHittable }
      XCTAssertTrue(drawerRow(id(1)).waitForExistence(timeout: 3), "and clears the search")

      // Search belongs to one visit: closing the drawer ends it, keyboard
      // and all, and so does choosing a session.
      drawerSearchField().typeText("composer")
      try await waitUntil(timeout: 5) { !self.drawerRow(self.id(1)).exists }
      tap(app.buttons["Close session list"])
      XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 5))
      try await waitUntil(timeout: 3) { !self.app.keyboards.firstMatch.exists }
      try await openDrawer()
      XCTAssertTrue(title.waitForExistence(timeout: 3), "Reopened, the drawer shows its title")
      XCTAssertTrue(drawerRow(id(1)).exists, "and every session")
      drawerSearchField().typeText("composer")
      try await waitUntil(timeout: 5) { !self.drawerRow(self.id(1)).exists }
      tap(drawerRow(id(2)))
      XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 5))
      try await openDrawer()
      XCTAssertTrue(title.waitForExistence(timeout: 3), "Choosing a session ends the search")
      XCTAssertTrue(drawerRow(id(1)).exists)
      app.terminate()

      // An outage: the saved server's address answers nothing.
      environment["OPENCODE_LAB_SERVER_URL"] = "http://127.0.0.1:4199"
      environment["OPENCODE_LAB_EXTRA_SERVERS"] = nil
      environment["OPENCODE_LAB_SERVER_NAME"] = nil
      launch(environment: environment)
      try await openDrawer()
      XCTAssertTrue(title.waitForExistence(timeout: 5))
      try await waitUntil(timeout: 15) { title.value as? String == "Offline" }
      XCTAssertFalse(title.label.contains("127.0.0.1") || title.label.contains(":") || title.label == "Sessions",
                     "One server: its name, never its address")
      try await Task.sleep(for: .milliseconds(500))
      XCTAssertLessThan(try peakContrast(title), 195, "One server offline: the title dims")
      XCTAssertFalse(app.buttons["Offline"].exists, "with no mark or retry button beside it")
      capture("v2-one-server-offline-\(appearance)")
      // Offline, the one server's title becomes a menu: Try Again and Manage Servers….
      tap(title)
      XCTAssertTrue(app.buttons["Try Again"].waitForExistence(timeout: 3), "One server: Try Again is in the title's menu")
      try await Task.sleep(for: .milliseconds(400))
      capture("v2-one-server-menu-offline-\(appearance)")
      tap(app.buttons["Manage Servers…"])
      // The server page offers to edit the server that won't connect.
      XCTAssertTrue(app.buttons["settings-edit-current-server"].waitForExistence(timeout: 5), "An outage offers Edit Server")
      app.terminate()
    }
  }

  /// Review captures for the dots-on-the-right drawer: every unread, then a
  /// mix of unread, waiting and working with Catch Up, no notifications at
  /// all, and search open, in both appearances.
  func testCaptureDrawerStatusOnTheRight() async throws {
    for appearance in ["light", "dark"] {
      appearanceOverride = appearance
      try await connectDrawer()
      if !status(id(6)).contains("Pinned") {
        drawerRow(id(6)).press(forDuration: 0.8)
        tap(app.buttons["Pin"])
        try await waitUntil(timeout: 2) { self.status(self.id(6)).contains("Pinned") }
      }
      try await Task.sleep(for: .milliseconds(600))
      capture("dots-right-unread-\(appearance)")

      try await act("ask", ["sessionID": id(6)])
      try await act("start", ["sessionID": id(3)])
      try await act("end", ["sessionID": id(4)])
      try await waitUntil(timeout: 5) {
        self.status(self.id(6)).contains("Needs your input") && self.status(self.id(3)).contains("Working")
      }
      XCTAssertTrue(app.buttons["drawer-catch-up"].exists)
      try await Task.sleep(for: .milliseconds(600))
      capture("dots-right-mixed-\(appearance)")

      // Answering lets the waiting run carry on; end it and the other.
      try await act("resolve", ["sessionID": id(6)])
      try await act("end", ["sessionID": id(6)])
      try await act("end", ["sessionID": id(3)])
      try await waitUntil(timeout: 5) {
        !self.status(self.id(3)).contains("Working") && !self.status(self.id(6)).contains("Working")
          && !self.status(self.id(6)).contains("Needs your input")
      }
      let catchUp = app.buttons["drawer-catch-up"]
      if catchUp.waitForExistence(timeout: 2) {
        catchUp.press(forDuration: 1.0)
        tap(app.buttons["Mark All as Read"])
      }
      // Anything the fixture's clock finished meanwhile is read too.
      try await Task.sleep(for: .milliseconds(800))
      for index in 1...8 where status(id(index)).contains("Unread") {
        drawerRow(id(index)).press(forDuration: 1.0)
        if app.buttons["Mark as Read"].waitForExistence(timeout: 3) { tap(app.buttons["Mark as Read"]) }
        try await Task.sleep(for: .milliseconds(500))
      }
      let quiet = (1...8).allSatisfy { index in
        let value = status(id(index))
        return !value.contains("Unread") && !value.contains("Working") && !value.contains("Needs your input")
      }
      XCTAssertTrue(quiet, "No notifications anywhere")
      try await Task.sleep(for: .milliseconds(600))
      capture("dots-right-none-\(appearance)")

      drawerSearchField().typeText("composer")
      try await waitUntil(timeout: 5) { !self.drawerRow(self.id(1)).exists }
      try await Task.sleep(for: .milliseconds(400))
      capture("dots-right-search-\(appearance)")
      app.terminate()
    }
  }

  /// A hold leaves nothing behind however it ends: a short one that lifts
  /// the row but never opens its menu, and an Unpin from the menu, which
  /// moves the row away while its menu closes.
  func testDrawerRowHoldLeavesNothingBehind() async throws {
    try await connectDrawer()
    if !status(id(6)).contains("Pinned") {
      drawerRow(id(6)).press(forDuration: 0.8)
      tap(app.buttons["Pin"])
      try await waitUntil(timeout: 2) { self.status(self.id(6)).contains("Pinned") }
    }
    let lift = app.descendants(matching: .any)["drawer-lift-view"]
    let cover = app.descendants(matching: .any)["drawer-lift-cover"]
    let row = drawerRow(id(6))
    try await waitUntilStill([row])

    // A hold that starts to lift the row, then scrolls away before its
    // menu (a short press alone would be a tap); on a loaded Mac the menu
    // can still open, which then closes from beside the drawer.
    row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
      forDuration: 0.35,
      thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 2.5)),
      withVelocity: .slow,
      thenHoldForDuration: 0
    )
    if app.buttons["Unpin"].waitForExistence(timeout: 1) {
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.96)).tap()
      try await waitUntil(timeout: 3) { !self.app.buttons["Unpin"].exists }
    }
    try await Task.sleep(for: .milliseconds(1_800))
    XCTAssertFalse(lift.exists, "A short hold leaves no lifted row behind")
    XCTAssertFalse(cover.exists)
    XCTAssertGreaterThan(try app.inkFraction(in: row.frame), 0.005, "The row paints in its place")

    // Another short hold, then a full one straight after: the first one's
    // late release must not take the second one's lift.
    row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
      forDuration: 0.35,
      thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 2.5)),
      withVelocity: .fast,
      thenHoldForDuration: 0
    )
    if app.buttons["Unpin"].exists {
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.96)).tap()
      try await waitUntil(timeout: 3) { !self.app.buttons["Unpin"].exists }
    }
    let card = row.frame.insetBy(dx: -24, dy: -24)
    row.press(forDuration: 1.0)
    XCTAssertTrue(app.buttons["Unpin"].waitForExistence(timeout: 3))
    // Past the first hold's release: the lifted row still shows on its card.
    try await Task.sleep(for: .milliseconds(1_200))
    XCTAssertGreaterThan(try app.inkFraction(in: card), 0.005, "The second hold's lifted row stays on its card")
    capture("hold-second-within-a-second")
    tap(app.buttons["Unpin"])
    try await waitUntil(timeout: 3) { !self.status(self.id(6)).contains("Pinned") }
    try await Task.sleep(for: .milliseconds(1_500))
    XCTAssertFalse(lift.exists, "Unpin leaves no lifted row behind")
    XCTAssertFalse(cover.exists, "or a cover")
    XCTAssertGreaterThan(try app.inkFraction(in: drawerRow(id(6)).frame), 0.005, "The row paints in its new place")
    XCTAssertTrue(button("New Session").isHittable)
    capture("hold-unpinned")
  }

  /// A held row lifts as one rounded shape, the row's own highlight, and
  /// leaves its place while the menu is up, so no second shape shows
  /// behind it: selected and not, pinned and recent, mid-hold and open.
  func testDrawerRowHoldLiftsOneShape() async throws {
    for appearance in ["light", "dark"] {
      appearanceOverride = appearance
      try await connectDrawer()
      for session in [id(1), id(6)] where !status(session).contains("Pinned") {
        holdForMenu(drawerRow(session), duration: 0.8)
        try withoutSettling { tap(app.buttons["Pin"]) }
        try await waitUntil(timeout: 2) { self.status(session).contains("Pinned") }
      }
      XCTAssertTrue(drawerRow(id(1)).isSelected)
      for (session, name) in [(id(1), "pinned-selected"), (id(6), "pinned"), (id(3), "recent")] {
        let row = drawerRow(session)
        try await waitUntilStill([row])
        try await captureDuring("hold-\(name)-\(appearance)", after: [.milliseconds(450), .milliseconds(1_300)]) {
          holdForMenu(row)
        }
        XCTAssertTrue(app.buttons["Delete"].waitForExistence(timeout: 3), "\(name): the menu is open")
        try await Task.sleep(for: .milliseconds(500))
        capture("hold-\(name)-\(appearance)-open")
        dismissMenu()
        try await waitUntil(timeout: 3) { !self.app.buttons["Delete"].exists }
        try await waitUntil(timeout: 3) { row.isHittable }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertGreaterThan(try app.inkFraction(in: row.frame), 0.005, "\(name): the row is back in its place")
      }
      app.terminate()
    }
  }

  /// Review evidence: the drawer held half open, the card in the display's
  /// corners and the list behind it half dimmed.
  func testCaptureDrawerMidDrag() async throws {
    for appearance in ["light", "dark"] {
      appearanceOverride = appearance
      try await connectDrawer()
      tap(drawerRow(id(1)))
      XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(600))
      let window = app.windows.firstMatch.frame
      let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 24, dy: window.height * 0.45))
      try await captureDuring("drawer-mid-drag-\(appearance)", after: [.milliseconds(1_700), .milliseconds(2_200)]) {
        start.press(
          forDuration: 0.05,
          thenDragTo: start.withOffset(CGVector(dx: window.width * 0.75 * 0.45, dy: 0)),
          withVelocity: XCUIGestureVelocity(400),
          thenHoldForDuration: 2.0
        )
      }
      XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 3), "Released short of halfway, it falls back shut")
      app.terminate()
    }
  }

  /// A rested finger keeps what its hold began: a long press in the
  /// composer that then moves sideways never drags the drawer open.
  func testLongPressInTheComposerThenASidewaysMoveLeavesTheDrawerShut() async throws {
    try await connectDrawer()
    open(id(1))
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    tap(message)
    message.typeText("Hold here, then slide")
    let start = message.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
    start.press(forDuration: 1.0, thenDragTo: start.withOffset(CGVector(dx: 220, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.3)
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertTrue(button("Open sessions").exists, "The drawer stayed shut")
    XCTAssertFalse(drawerRow(id(1)).isHittable)
    XCTAssertTrue(app.keyboards.firstMatch.exists, "The hold's editing wasn't cancelled")
    capture("composer-hold-then-slide-\(appearance)")
  }

  // MARK: Drawer hold and time reveal

  /// Holding a row, recent or pinned, opens the plain menu over the lifted
  /// row: no session preview above it, and the row lifts on its rounded
  /// highlight, not as bare text.
  func testDrawerRowHoldShowsThePlainMenu() async throws {
    for appearance in ["light", "dark"] {
      appearanceOverride = appearance
      try await connectDrawer()
      if !status(id(6)).contains("Pinned") {
        holdForMenu(drawerRow(id(6)), duration: 0.8)
        try withoutSettling { tap(app.buttons["Pin"]) }
        try await waitUntil(timeout: 2) { self.status(self.id(6)).contains("Pinned") }
      }
      for (session, name) in [(id(3), "recent"), (id(6), "pinned")] {
        let row = drawerRow(session)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertEqual(status(session).contains("Pinned"), name == "pinned")
        try await waitUntilStill([row])
        let resting = row.frame
        holdForMenu(row, duration: 0.8)
        XCTAssertTrue(app.buttons[name == "pinned" ? "Unpin" : "Pin"].waitForExistence(timeout: 3), "\(name): the menu is open")
        XCTAssertTrue(app.buttons["Delete"].exists)
        XCTAssertTrue(app.buttons["Mark as Read"].exists || app.buttons["Mark as Unread"].exists)
        XCTAssertTrue(app.buttons["Mute"].exists || app.buttons["Unmute"].exists)
        // UIKit labels the menu's lifted platter Preview: here it's the row's
        // height, not a session drawn above the menu.
        let platter = app.descendants(matching: .any)["Preview"]
        if platter.exists {
          XCTAssertLessThan(platter.frame.height, resting.height + 24, "\(name): no session preview above the menu: \(platter.frame)")
        }
        let lift = app.descendants(matching: .any)["drawer-lift-view"]
        XCTAssertTrue(lift.exists, "\(name): the row itself lifts")
        let lifted = lift.frame
        XCTAssertLessThan(abs(lifted.midY - resting.midY), 24, "\(name): the lifted row stays over its place")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertGreaterThan(try app.inkFraction(in: resting.insetBy(dx: -12, dy: -12)), 0.005, "\(name): the lifted row paints")
        capture("drawer-\(name)-hold-menu-\(appearance)")
        if appearance == "dark" {
          // In dark the raised surface stands out from the black drawer. The
          // system draws the lifted card a little scaled and shifted from the
          // row, so find its leading edge along the row's middle: black, then
          // a few points of grey surface before the title.
          let pixels = try app.screenPixels()
          let y = lifted.midY
          let edge = stride(from: CGFloat(0), to: 120, by: 0.5).first { x in (pixels.rgb(at: CGPoint(x: x, y: y))?.r ?? 0) > 12 }
          let start = try XCTUnwrap(edge, "\(name): no lifted surface along y=\(y)")
          let surface = [2, 4].compactMap { pixels.rgb(at: CGPoint(x: start + $0, y: y)) }
          XCTAssertTrue(surface.count == 2 && surface.allSatisfy { (16...70).contains($0.r) },
                        "\(name): the lifted row keeps its rounded highlight: \(surface) from x=\(start)")
        }

        dismissMenu()
        try await waitUntil(timeout: 3) { !self.app.buttons["Delete"].exists }
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertFalse(lift.exists, "\(name): closing leaves no lifted row behind")
        XCTAssertFalse(app.descendants(matching: .any)["drawer-lift-cover"].exists)
        XCTAssertTrue(row.isHittable, "The drawer stays open")
        XCTAssertFalse(row.isSelected, "Closing the menu opens nothing")
      }
      app.terminate()
    }
  }

  /// A drag toward the card slides the rows to show their times, and they
  /// spring back on release. Under Reduce Motion the times fade in place.
  func testDragTowardTheCardRevealsTimesAndSpringsBack() async throws {
    for (appearance, reduced) in [("light", false), ("dark", false), ("light", true)] {
      appearanceOverride = appearance
      reducesMotion = reduced
      try await connectDrawer()
      let row = drawerRow(id(3))
      XCTAssertTrue(row.waitForExistence(timeout: 5))
      let resting = row.frame
      let time = try XCTUnwrap(status(id(3)).components(separatedBy: ", ").last)
      XCTAssertFalse(time.isEmpty, "VoiceOver reads the time without the gesture")
      let trace = app.descendants(matching: .any)["drawer-time-reveal"]
      XCTAssertTrue(trace.exists)
      let name = "drawer-time-reveal-\(appearance)\(reduced ? "-reduced-motion" : "")"
      try await captureDuring(name, after: [.milliseconds(900)]) {
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).press(
          forDuration: 0.05,
          thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)),
          withVelocity: .slow,
          thenHoldForDuration: 1.2
        )
      }
      try await waitUntil(timeout: 3) { (trace.value as? String)?.hasSuffix("offset=0") == true }
      let value = try XCTUnwrap(trace.value as? String)
      let peak = Double(value.components(separatedBy: " ")[0].dropFirst("peak=".count)) ?? -1
      XCTAssertTrue(value.contains("progress=1.00"), "The times showed in full: \(value)")
      if reduced {
        XCTAssertEqual(peak, 0, "Reduce Motion never slides the rows: \(value)")
      } else {
        XCTAssertGreaterThan(peak, 60, "The rows slid to uncover the times: \(value)")
        XCTAssertLessThan(peak, 120, "and rubber-banded short of the finger: \(value)")
      }
      try await Task.sleep(for: .milliseconds(600))
      XCTAssertEqual(row.frame, resting, "The rows spring back")
      XCTAssertTrue(drawerRow(id(1)).isSelected, "The drag opened nothing")
      XCTAssertFalse(row.isSelected)
      XCTAssertTrue(row.isHittable, "The drawer stays open")
      capture("\(name)-released")
      app.terminate()
    }
    reducesMotion = false
  }

  /// Rows have no swipe actions: a leftward pan over one slides the session
  /// back over the drawer, following the finger, and opens nothing. Delete
  /// lives in the hold menu.
  func testLeftwardPanOverARowClosesTheDrawerAndDeleteLivesInTheMenu() async throws {
    try await connectDrawer()
    let selected = drawerRow(id(1))
    let other = drawerRow(id(2))
    XCTAssertTrue(selected.isSelected)

    // Released short of halfway: the card follows the finger, then falls back.
    try await captureDuring("drawer-close-pan-held-\(appearance)", after: [.milliseconds(700)]) {
      other.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)).press(
        forDuration: 0.05,
        thenDragTo: other.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5)),
        withVelocity: .slow,
        thenHoldForDuration: 1.0
      )
    }
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertTrue(other.isHittable, "A short drag falls back open")
    XCTAssertFalse(app.buttons["Delete"].exists, "No row action is revealed")
    XCTAssertFalse(other.isSelected)

    // A flick starting on a row closes the drawer without opening the row.
    other.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)).press(
      forDuration: 0.05,
      thenDragTo: other.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
      withVelocity: .fast,
      thenHoldForDuration: 0
    )
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 3), "The pan over a row closes the drawer")
    XCTAssertFalse(app.buttons["Delete"].exists)
    XCTAssertTrue(title.label.contains(Self.gauntletTitles[0]), "The row under the pan stays closed")
    capture("drawer-close-pan-closed-\(appearance)")

    // Delete, from the hold menu, still asks first.
    try await openDrawer()
    let target = drawerRow(id(8))
    target.press(forDuration: 0.8)
    let delete = app.buttons["Delete"]
    XCTAssertTrue(delete.waitForExistence(timeout: 3))
    tap(delete)
    XCTAssertTrue(text(containing: "removes the session from the server for all clients").waitForExistence(timeout: 3))
    capture("drawer-delete-confirmation-\(appearance)")
    tap(app.buttons.matching(identifier: "Delete").allElementsBoundByIndex.last ?? app.buttons["Delete"])
    try await waitUntil(timeout: 3) { !target.exists }
    let state = try JSONSerialization.jsonObject(with: try await fixture(path: "/lab/state")) as? [String: Any]
    let sessions = state?["sessions"] as? [[String: Any]] ?? []
    XCTAssertFalse(sessions.contains { $0["id"] as? String == id(8) }, "DELETE must remove the fixture's server session")
  }
}
