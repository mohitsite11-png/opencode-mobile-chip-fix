import XCTest

/// Photos with the keyboard up (OC-354): the sheet grows from the + menu over
/// the keys, which stay up, and folds back onto it.
extension PlusMenuLabTests {
  /// Kit: “it should still take the shape as when the keyboard's down. It
  /// shouldn't be a different look.” With the keyboard up, Photos grows the
  /// menu into the same sheet, over the keys, which stay up underneath, and
  /// “fill[s] to the edge of the screen following the corner radius”.
  func testPhotosWithTheKeyboardUpTakesTheKeyboardDownShape() async throws {
    try await start(appearance: "dark")
    let screen = app.windows.firstMatch.frame
    func restingSheet(_ label: String) async throws -> (grid: CGRect, glass: CGRect) {
      try await openMenu()
      tap(app.buttons["Photos"])
      XCTAssertTrue(grid.waitForExistence(timeout: 3), "The grid (\(label))")
      try await waitUntilStill([grid])
      try await waitUntil(timeout: 4) { (self.trace.value as? String ?? "").contains("open: ") }
      let opened = trace.value as? String ?? ""
      print("PHOTOSHEET shape \(label) \(opened)")
      let glass = try XCTUnwrap(GlassMotion.frames("open", in: opened)?.last?.rect, opened)
      save("shape-\(label)")
      return (grid.frame, glass)
    }
    let down = try await restingSheet("keyboard-down")
    tap(app.buttons["plus-photo-back"])
    XCTAssertTrue(menu.waitForExistence(timeout: 3))
    try await waitUntilStill([menu])
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.3)).tap()
    try await waitUntil(timeout: 4) { !self.menu.exists }

    let keyboard = app.keyboards.firstMatch
    tap(answerField(named: "Message"))
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    try await waitUntilStill([composer])
    XCTAssertLessThan(keyboard.frame.minY, screen.maxY - 120, "A software keyboard")
    let up = try await restingSheet("keyboard-up")
    // The same top; over the keys it runs to the screen's sides and foot.
    XCTAssertEqual(up.grid.minY, down.grid.minY, accuracy: 3, "Same grid top: \(up.grid) vs \(down.grid)")
    XCTAssertEqual(up.glass.minY, down.glass.minY, accuracy: 3, "Same glass top: \(up.glass) vs \(down.glass)")
    XCTAssertEqual(down.glass.minX, 8, accuracy: 1, "Inset with the keyboard down: \(down.glass)")
    for (name, frame) in [("glass", up.glass), ("grid", up.grid)] {
      XCTAssertEqual(frame.minX, screen.minX, accuracy: 1, "Edge to edge (\(name)): \(frame)")
      XCTAssertEqual(frame.maxX, screen.maxX, accuracy: 1, "Edge to edge (\(name)): \(frame)")
      XCTAssertEqual(frame.maxY, screen.maxY, accuracy: 1, "To the screen's foot (\(name)): \(frame)")
    }
    // The sheet draws over the keys, which stay up beneath it: it's what's
    // there for hit tests and VoiceOver.
    XCTAssertTrue(photo(3).isHittable, "A photo over the keys is what's there")
    XCTAssertTrue(app.buttons["plus-photo-back"].isHittable, "Back over the keys is what's there")
    XCTAssertFalse(app.keys.firstMatch.exists && app.keys.firstMatch.isHittable, "No key under the sheet is reachable")
    tap(photo(3))
    XCTAssertTrue(app.buttons["plus-photo-add"].waitForExistence(timeout: 2), "A photo over the keys takes the tap")
    tap(photo(3))

    tap(app.buttons["plus-photo-back"])
    XCTAssertTrue(menu.waitForExistence(timeout: 3))
    try await waitUntil(timeout: 3) { self.menu.isHittable }
    try await waitUntilStill([menu])
    XCTAssertTrue(keyboard.waitForExistence(timeout: 2), "The keyboard is back where it was")
    XCTAssertLessThan(keyboard.frame.minY, screen.maxY - 120, "The keys are back on screen: \(keyboard.frame)")
    save("shape-keyboard-up-back")
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.3)).tap()
    try await waitUntil(timeout: 4) { !self.menu.exists }
    XCTAssertTrue(keyboard.waitForExistence(timeout: 2) && keyboard.isHittable, "The keys take taps again")
  }

  /// The public fallback for drawing over the keys: with private APIs off
  /// (`-disable-private-apis`), the keyboard-window lookup finds nothing and
  /// the sheet rests on the keys' top in the app's window, the keys still up.
  func testPhotosWithTheKeyboardUpWithoutPrivateAPIsRestsOnTheKeys() async throws {
    try await start(appearance: "dark", arguments: ["-disable-private-apis"])
    let keyboard = app.keyboards.firstMatch
    tap(answerField(named: "Message"))
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    try await waitUntilStill([composer])
    let keys = keyboard.frame
    try await openMenu()
    tap(app.buttons["Photos"])
    XCTAssertTrue(grid.waitForExistence(timeout: 3), "The grid")
    try await waitUntilStill([grid])
    try await waitUntil(timeout: 4) { (self.trace.value as? String ?? "").contains("open: ") }
    let opened = trace.value as? String ?? ""
    let glass = try XCTUnwrap(GlassMotion.frames("open", in: opened)?.last?.rect, opened)
    save("fallback-keyboard-up")
    XCTAssertLessThanOrEqual(glass.maxY, keys.minY + 2, "On the keys' top: \(glass) vs \(keys)")
    XCTAssertTrue(keyboard.exists && keyboard.frame.minY < app.windows.firstMatch.frame.maxY - 120, "The keys stay up")
    XCTAssertTrue(photo(3).isHittable, "A photo takes taps")
    tap(photo(3))
    XCTAssertTrue(app.buttons["plus-photo-add"].waitForExistence(timeout: 2), "A pick")
    tap(photo(3))
    tap(app.buttons["plus-photo-back"])
    XCTAssertTrue(menu.waitForExistence(timeout: 3))
    try await waitUntilStill([menu])
    XCTAssertTrue(keyboard.exists, "The keyboard is where it was")
  }

  /// Kit's ask (OC-354): Photos grows the menu's bubble into a full-width
  /// grid over the keyboard, which stays; the rows blur out as the grid
  /// blurs in, Back folds it onto the menu, and nothing jumps.
  func testPhotosGrowsTheMenuIntoASheetAndBackWithoutAJump() async throws {
    for (appearance, reduceMotion) in [("dark", false), ("light", false), ("dark", true)] {
      try await start(appearance: appearance, arguments: reduceMotion ? ["-lab-reduce-motion", "YES"] : [])
      let label = "\(appearance)\(reduceMotion ? " reduce motion" : "")"
      let keyboard = app.keyboards.firstMatch
      tap(answerField(named: "Message"))
      XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
      try await waitUntilStill([composer])
      let composerRest = composer.frame
      let screen = app.windows.firstMatch.frame
      let softwareKeyboard = keyboard.frame.minY < screen.maxY - 120

      try await openMenu()
      let menuRest = menu.frame
      tap(app.buttons["Photos"])
      XCTAssertTrue(grid.waitForExistence(timeout: 3), "The grid (\(label))")
      try await waitUntilStill([grid])
      save("sheet-\(appearance)\(reduceMotion ? "-reduced" : "")")
      // The keys stay up, the sheet drawn over them.
      XCTAssertTrue(keyboard.exists, "Photos keep the keyboard (\(label))")
      XCTAssertFalse(app.keys.firstMatch.exists && app.keys.firstMatch.isHittable, "No key under the sheet is reachable (\(label))")
      // It stays on the keyboard, sunk under the sheet (`composer.morph.photoComposerSink`).
      XCTAssertEqual(composer.frame.minY, composerRest.minY + (reduceMotion ? 0 : 28), accuracy: 1, "The composer stays put (\(label))")
      XCTAssertGreaterThan(grid.frame.width, screen.width - 40, "As wide as the screen (\(label)): \(grid.frame)")
      // Over the keys, the shape it has with the keyboard down.
      XCTAssertGreaterThan(app.buttons["plus-photo-back"].frame.maxY, screen.maxY - 50, "Down to the bottom (\(label), software keyboard \(softwareKeyboard))")
      XCTAssertFalse(menu.isHittable, "The menu gave way to the sheet (\(label))")
      XCTAssertTrue(app.buttons["plus-photo-camera"].isHittable, "The camera comes first (\(label))")
      XCTAssertEqual(
        app.buttons["plus-photo-camera"].frame.minY, grid.frame.minY, accuracy: 2,
        "Top row is flush with the top of the photo sheet (\(label))"
      )
      let grabber = app.buttons["plus-photo-grabber"]
      XCTAssertTrue(grabber.exists, "Sheet grabber at top of photo sheet (\(label))")
      XCTAssertEqual(grabber.frame.midX, grid.frame.midX, accuracy: 4, "Grabber is centred over the middle photo of the first row (\(label))")
      // The grid runs edge to edge in the glass (gridInset 0) and the grabber
      // band overlays its top row (`pickers.photos.grabberOver`).
      XCTAssertEqual(grabber.frame.minY, grid.frame.minY, accuracy: 4, "Grabber band sits over the top of the photo grid (\(label))")
      XCTAssertGreaterThan(grabber.frame.maxY, grid.frame.minY, "Grabber band overlays the top photo row (\(label))")
      let allPhotos = app.buttons["plus-photo-all-photos"]
      XCTAssertTrue(allPhotos.waitForExistence(timeout: 2), "Bottom-right All Photos pill (\(label))")
      let allPhotosFrame = allPhotos.frame
      XCTAssertGreaterThan(allPhotosFrame.maxX, screen.maxX - 40, "All Photos sits at the bottom right (\(label)): \(allPhotosFrame) vs \(screen)")
      XCTAssertTrue(photo(0).waitForExistence(timeout: 2), "Photos (\(label))")
      XCTAssertTrue((photo(1).value as? String ?? "").contains("0:14"), "Video duration badge (\(label)): \(String(describing: photo(1).value))")
      XCTAssertGreaterThan(try app.inkFraction(in: photo(0).frame), 0.005, "Painted (\(label))")

      try await waitUntil(timeout: 4) { (self.trace.value as? String ?? "").contains("open: ") }
      let opened = trace.value as? String ?? ""
      print("PHOTOSHEET open \(label) \(opened)")
      let open = try XCTUnwrap(GlassMotion.frames("open", in: opened), opened)
      if reduceMotion {
        XCTAssertEqual(Set(open.map { "\($0.rect)" }).count, 1, "Under Reduce Motion it fades where it rests (\(label))")
      } else {
        // It starts on the menu's glass, exactly, with the Photos row at full opacity.
        let first = try XCTUnwrap(open.first?.rect)
        XCTAssertEqual(first.minX, menuRest.minX, accuracy: 3, "Grows from the menu (\(label)): \(first) vs \(menuRest)")
        XCTAssertEqual(first.maxY, menuRest.maxY, accuracy: 3, "Grows from the menu (\(label)): \(first) vs \(menuRest)")
        let openOutgoing = GlassMotion.shares("open-outgoing", in: opened)
        let firstOutgoing = try XCTUnwrap(openOutgoing.first?.share, "Outgoing menu rows traced (\(label)): \(opened)")
        XCTAssertEqual(firstOutgoing, 1.0, accuracy: 0.02, "Photos row starts at full opacity and never vanishes first (\(label))")
        let worst = GlassMotion.largestStep([(name: "open", start: 0, frames: open)])
        XCTAssertLessThan(worst.step, 110, "No jump as it grows (\(label)): \(worst.at)")
      }

      // Picks count up on Add; Back drops them and lands on the menu.
      // The grabber band now overlays the top row: pick below it.
      tap(photo(3))
      tap(photo(2))
      let add = app.buttons["plus-photo-add"]
      XCTAssertTrue(add.waitForExistence(timeout: 2))
      XCTAssertFalse(allPhotos.exists, "All Photos pill morphs into Add while tiles are picked (\(label))")
      XCTAssertEqual(add.frame.maxX, allPhotosFrame.maxX, accuracy: 8, "Add N Photos shares All Photos's bottom-right edge (\(label))")
      XCTAssertEqual(add.label, "Add 2 Photos")
      save("picked-\(appearance)\(reduceMotion ? "-reduced" : "")")
      tap(app.buttons["plus-photo-back"])
      try await waitUntil(timeout: 3) { !self.grid.exists }
      XCTAssertTrue(menu.waitForExistence(timeout: 2))
      try await waitUntil(timeout: 3) { self.menu.isHittable }
      XCTAssertTrue(keyboard.waitForExistence(timeout: 2), "The keyboard stayed (\(label))")
      try await waitUntilStill([menu])
      XCTAssertEqual(menu.frame.minY, menuRest.minY, accuracy: 2, "The menu where it was (\(label))")
      if !reduceMotion {
        try await waitUntil(timeout: 4) { (self.trace.value as? String ?? "").contains("close: ") }
        let closed = trace.value as? String ?? ""
        print("PHOTOSHEET back \(label) \(closed)")
        let close = try XCTUnwrap(GlassMotion.frames("close", in: closed), closed)
        let last = try XCTUnwrap(close.last?.rect)
        XCTAssertEqual(last.maxY, menuRest.maxY, accuracy: 3, "Folds onto the menu (\(label)): \(last) vs \(menuRest)")
        let worst = GlassMotion.largestStep([(name: "close", start: 0, frames: close)])
        XCTAssertLessThan(worst.step, 110, "No jump as it folds (\(label)): \(worst.at)")
        // Kit: “the menu is cut off and then it kind of appears.” Drawn
        // over the keys, the sheet needs no copy there: there's only one.
        XCTAssertEqual(GlassMotion.frames("band-close", in: closed)?.count ?? 0, 0, "One sheet over the keys (\(label))")
      }

      // Again, and Add attaches the pick and puts everything away.
      tap(app.buttons["Photos"])
      XCTAssertTrue(photo(1).waitForExistence(timeout: 3))
      if !reduceMotion, appearance == "dark" {
        let compactMinY = grid.frame.minY
        XCTAssertTrue(allPhotos.waitForExistence(timeout: 2))
        tap(grabber)
        try await waitUntilStill([grid])
        // Expanded meets the header.
        XCTAssertLessThan(grid.frame.minY, compactMinY - 24, "Tapping the grabber expands sheet (\(label)): \(grid.frame.minY) vs \(compactMinY)")
        XCTAssertLessThan(grid.frame.minY, title.frame.maxY + 40, "Expanded meets the header (\(label))")
        XCTAssertTrue(allPhotos.exists, "System library remains available in the expanded sheet (\(label))")
        let dragStart = grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        let dragEnd = dragStart.withOffset(CGVector(dx: 0, dy: 220))
        dragStart.press(forDuration: 0.05, thenDragTo: dragEnd)
        try await waitUntilStill([grid])
        XCTAssertEqual(grid.frame.minY, compactMinY, accuracy: 8, "Dragging down collapses back to compact (\(label))")
        XCTAssertTrue(allPhotos.waitForExistence(timeout: 2), "All Photos returns in compact mode (\(label))")
      }
      tap(photo(4))
      XCTAssertEqual(add.label, "Add 1 Photo")
      tap(add)
      try await waitUntil(timeout: 3) { !self.grid.exists && !self.menu.exists }
      XCTAssertTrue(app.descendants(matching: .any)["pending-attachment-0"].waitForExistence(timeout: 5), "Attached (\(label))")
      XCTAssertTrue(app.buttons["Send message"].exists, "Send control shown (\(label))")
      XCTAssertTrue(keyboard.waitForExistence(timeout: 3), "The keyboard as it was (\(label))")
      try await waitUntilStill([composer], timeout: 6)
      if !reduceMotion {
        try await Task.sleep(for: .milliseconds(1600))
        let addedClose = trace.value as? String ?? ""
        print("PHOTOSHEET add-close \(label) \(addedClose)")
        let closeFrames = try XCTUnwrap(GlassMotion.frames("close", in: addedClose), addedClose)
        let firstClose = try XCTUnwrap(closeFrames.first?.rect)
        let finalRect = try XCTUnwrap(closeFrames.last?.rect)
        XCTAssertLessThan(finalRect.width, 60, "Add folds into the + (\(label)): \(finalRect) from \(firstClose)")
        XCTAssertGreaterThan(finalRect.minY, firstClose.minY + 40, "Dismissing sheet moves down (\(label)): \(firstClose) -> \(finalRect)")
        for idx in 1..<closeFrames.count {
          XCTAssertGreaterThanOrEqual(
            closeFrames[idx].rect.minY, closeFrames[idx - 1].rect.minY - 0.5,
            "Dismissing sheet never moves up (\(label)) at frame \(idx): \(closeFrames[idx - 1].rect) -> \(closeFrames[idx].rect)"
          )
        }
        let flightRaw = flightTrace.value as? String ?? ""
        print("PHOTOFLIGHT add-close \(label) \(flightRaw)")
        XCTAssertTrue(flightRaw.contains("findings=0"), "Zero flight findings (\(label)): \(flightRaw)")
      }
      save("added-\(appearance)\(reduceMotion ? "-reduced" : "")")
    }
  }
}
