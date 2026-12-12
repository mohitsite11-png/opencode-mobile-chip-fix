import Foundation
import XCTest
import UIKit

extension SessionLabTests {
  func testFilesUploadThenSendAsDesktopStyleChips() async throws {
    for appearance in ["light", "dark"] {
      _ = try await fixture(path: "/lab/upload", body: ["mode": "ok", "chunkDelayMs": 40])
      try await startLab("intro", launchArguments: interfaceStyleArguments(appearance))
      XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))

      try pickFiles(["Q3 Launch Report", "training-data"])
      let report = app.descendants(matching: .any)["pending-file-Q3 Launch Report.pdf"]
      let dataset = app.descendants(matching: .any)["pending-file-training-data.zip"]
      XCTAssertTrue(dataset.waitForExistence(timeout: 15))
      try await waitUntil(timeout: 10) { (dataset.value as? String)?.hasPrefix("Uploading") == true }
      try await Task.sleep(for: .milliseconds(600))
      capture("files-uploading-\(appearance)")

      let message = answerField(named: "Message")
      tap(message)
      message.typeText("Compare these")
      dismissKeyboardTip()
      tap(button("Send message"))
      // The message waits for the upload; the draft stays until it goes.
      XCTAssertEqual(message.value as? String, "Compare these")
      capture("files-send-waiting-\(appearance)")

      let sentChip = app.descendants(matching: .any)["Attached file training-data.zip"]
      XCTAssertTrue(sentChip.waitForExistence(timeout: 90))
      XCTAssertTrue(app.descendants(matching: .any)["Attached file Q3 Launch Report.pdf"].exists)
      XCTAssertFalse(text(containing: "Attached file: `").exists, "Reference lines stay model-facing")
      XCTAssertFalse(report.exists)
      capture("files-sent-chips-\(appearance)")

      let state = try JSONSerialization.jsonObject(with: try await fixture(path: "/lab/state")) as? [String: Any]
      let uploads = try XCTUnwrap(state?["uploads"] as? [[String: Any]])
      XCTAssertEqual(Set(uploads.compactMap { ($0["path"] as? String)?.split(separator: "/").last.map(String.init) }),
                     ["Q3 Launch Report.pdf", "training-data.zip"])
      XCTAssertEqual(uploads.first { ($0["path"] as? String)?.hasSuffix(".zip") == true }?["bytes"] as? Int, 24 * 1024 * 1024)
      _ = try await fixture(path: "/lab/upload", body: ["mode": "ok", "chunkDelayMs": 0])
    }
  }

  func testLargeUploadAsksFirst() async throws {
    _ = try await fixture(path: "/lab/upload", body: ["mode": "ok", "chunkDelayMs": 0])
    try await startLab("intro")
    XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))
    let chip = app.descendants(matching: .any)["pending-file-big-recording.mov"]

    try pickFiles(["big-recording"])
    let alert = app.alerts.firstMatch
    XCTAssertTrue(alert.waitForExistence(timeout: 15))
    XCTAssertEqual(alert.label, "Upload 220.2 MB?")
    capture("files-large-upload-alert")
    tap(alert.buttons["Cancel"])
    XCTAssertFalse(chip.waitForExistence(timeout: 2), "Cancelled, nothing uploads")

    try pickFiles(["big-recording"])
    XCTAssertTrue(alert.waitForExistence(timeout: 15))
    tap(alert.buttons["Upload"])
    XCTAssertTrue(chip.waitForExistence(timeout: 10))
  }

  func testFailedUploadRetriesAndMissingRouteHidesFiles() async throws {
    for appearance in ["light", "dark"] {
      _ = try await fixture(path: "/lab/upload", body: ["mode": "fail"])
      try await startLab("intro", launchArguments: interfaceStyleArguments(appearance))
      XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))

      try pickFiles(["SessionView"])
      let retry = app.buttons["pending-file-SessionView.swift"]
      XCTAssertTrue(retry.waitForExistence(timeout: 15))
      XCTAssertEqual(retry.value as? String, "Couldn’t upload")
      try await Task.sleep(for: .milliseconds(600))
      capture("files-upload-failed-\(appearance)")

      _ = try await fixture(path: "/lab/upload", body: ["mode": "ok"])
      tap(retry)
      let chip = app.descendants(matching: .any)["pending-file-SessionView.swift"]
      try await waitUntil(timeout: 15) { (chip.value as? String) == "Swift · 82 bytes" }
      capture("files-upload-retried-\(appearance)")
      tap(app.buttons["Remove SessionView.swift"])
      try await waitUntil(timeout: 5) { !chip.exists }

      _ = try await fixture(path: "/lab/upload", body: ["mode": "missing"])
      try pickFiles(["SessionView"])
      let unsupported = app.descendants(matching: .any)["pending-file-SessionView.swift"]
      try await waitUntil(timeout: 15) { (unsupported.value as? String) == "Server doesn’t support files" }
      try await Task.sleep(for: .milliseconds(600))
      capture("files-upload-unsupported-\(appearance)")
      tap(app.buttons["Add attachment"])
      XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
      XCTAssertFalse(app.buttons["Files"].exists, "A server without the upload route hides Files")
      app.buttons["Photos"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: -3)).tap()
      _ = try await fixture(path: "/lab/upload", body: ["mode": "ok"])
    }
  }

  /// Requires a video added with `xcrun simctl addmedia`; it is the newest item.
  func testPickedVideoUploadsAsAFile() async throws {
    _ = try await fixture(path: "/lab/upload", body: ["mode": "ok", "chunkDelayMs": 0])
    try await startLab("intro")
    XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))
    openInlinePhotoPicker()
    let video = inlinePhotoPicker.images.matching(NSPredicate(format: "label BEGINSWITH %@", "Video")).firstMatch
    XCTAssertTrue(video.waitForExistence(timeout: 10))
    capture("files-picker-video")
    // The newest item leads the grid.
    tapPickerItem(0)
    let chip = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "pending-file-")).firstMatch
    XCTAssertTrue(chip.waitForExistence(timeout: 20))
    try await waitUntil(timeout: 20) { (chip.value as? String)?.hasPrefix("MP4") == true || (chip.value as? String)?.hasPrefix("MOV") == true }
    try await waitUntil { self.selectedPickerItemCount == 1 }
    try await Task.sleep(for: .milliseconds(600))
    capture("files-picker-video-uploaded")

    // Deselecting the video removes its upload chip.
    tapPickerItem(0)
    try await waitUntil { !chip.exists }
  }

  /// The menu morphs into the picker and back; picks survive the round trip.
  func testAttachmentMenuMorphsIntoInlinePicker() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("intro", launchArguments: interfaceStyleArguments(appearance))
      XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))
      let message = answerField(named: "Message")
      tap(message)
      tap(app.buttons["Add attachment"])
      XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
      XCTAssertTrue(app.buttons["Files"].exists)
      XCTAssertTrue(app.keyboards.firstMatch.exists, "Opening the floating menu keeps the keyboard")
      try await Task.sleep(for: .milliseconds(600))
      capture("attachment-menu-\(appearance)")

      tap(app.buttons["Photos"])
      XCTAssertTrue(inlinePhotoPicker.waitForExistence(timeout: 5))
      XCTAssertTrue(pickerItem(1).waitForExistence(timeout: 10))
      let notice = inlinePhotoPicker.buttons["OK"]
      if notice.waitForExistence(timeout: 1) { notice.tap() }
      XCTAssertTrue(app.buttons["Back"].isHittable)
      XCTAssertTrue(app.buttons["Show"].isHittable, "The All Photos filter floats on the card")
      try await Task.sleep(for: .milliseconds(600))
      capture("attachment-picker-\(appearance)")

      tapPickerItem(1)
      XCTAssertTrue(app.descendants(matching: .any)["pending-attachment-0"].waitForExistence(timeout: 8))
      tapPickerItem(5)
      XCTAssertTrue(app.descendants(matching: .any)["pending-attachment-1"].waitForExistence(timeout: 8))
      let composer = app.otherElements["session-composer"]
      XCTAssertLessThan(inlinePhotoPicker.frame.maxY, composer.frame.minY, "The card floats above the composer")
      try await Task.sleep(for: .milliseconds(600))
      capture("attachment-picker-picked-\(appearance)")

      tap(app.buttons["Back"])
      XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(600))
      capture("attachment-menu-back-\(appearance)")

      tap(app.buttons["Photos"])
      try await waitUntil { self.selectedPickerItemCount == 2 }

      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
      XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3), "Closing the picker returns focus")
      XCTAssertTrue(app.descendants(matching: .any)["pending-attachment-1"].exists)
      try await Task.sleep(for: .milliseconds(600))
      capture("attachment-picker-closed-\(appearance)")
    }
  }

  /// Back shrinks the card onto the menu, which stays open; Photos and Back
  /// in quick succession also settle on the menu.
  func testPhotoCardBackReturnsToTheMenu() async throws {
    try await startLab("intro", launchArguments: ["-lab-photo-fixture"])
    XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))
    tap(attachmentMenuButton)
    let photos = app.buttons["Photos"]
    let back = app.buttons["plus-photo-back"]
    // The menu grows from the + (and from the card on Back) by scaling its
    // rows, and XCTest fails a hittability query on a row still scaled near
    // zero instead of answering false: ask once the menu has come to rest.
    func menuSettles() async throws {
      try await waitUntil { !back.exists }
      try await waitUntilStill([photos])
      XCTAssertTrue(photos.isHittable)
    }
    XCTAssertTrue(photos.waitForExistence(timeout: 5))
    try await menuSettles()
    XCTAssertFalse(back.exists, "The card's controls stay out of reach behind the menu")
    let origin = app.coordinate(withNormalizedOffset: .zero)
    let overPhotos = origin.withOffset(CGVector(dx: photos.frame.midX, dy: photos.frame.midY))

    photos.tap()
    XCTAssertTrue(back.waitForExistence(timeout: 5))
    try await waitUntil { back.isHittable && !self.app.descendants(matching: .any)["attachment-menu"].exists }
    let overBack = origin.withOffset(CGVector(dx: back.frame.midX, dy: back.frame.midY))

    back.tap()
    try await menuSettles()
    XCTAssertTrue(app.buttons["Files"].isHittable)
    XCTAssertFalse(app.buttons["plus-photo-all-photos"].exists)
    XCTAssertEqual(attachmentMenuButton.label, "Close", "Back leaves the menu open")

    overPhotos.tap()
    overBack.tap()
    try await menuSettles()
    XCTAssertEqual(attachmentMenuButton.label, "Close")
  }

  /// Dragging the menu down dismisses it.
  func testAttachmentMenuDragsDownToDismiss() async throws {
    try await startLab("intro")
    XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))
    tap(app.buttons["Add attachment"])
    let photos = app.buttons["Photos"]
    XCTAssertTrue(photos.waitForExistence(timeout: 5))
    let start = photos.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 160)))
    try await waitUntil { !photos.isHittable }
    XCTAssertFalse(app.keyboards.firstMatch.exists, "A menu opened without the keyboard closes without it")
  }

  /// The + opens the menu on a tap and turns into a × that closes it.
  func testAttachmentMenuTapOpensAndTheSameButtonCloses() async throws {
    try await startLab("intro")
    XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))
    let plus = attachmentMenuButton
    XCTAssertEqual(plus.label, "Add attachment")
    plus.tap()
    XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
    try await waitUntil { plus.label == "Close" }
    XCTAssertTrue(app.buttons["Photos"].isHittable)
    let menu = app.descendants(matching: .any)["attachment-menu"]
    let composer = app.descendants(matching: .any)["session-composer"]
    XCTAssertLessThanOrEqual(menu.frame.maxY, composer.frame.minY, "The menu stands above the composer, leaving the × in place")
    plus.tap()
    try await waitUntil { !self.app.buttons["Photos"].exists && plus.label == "Add attachment" }
  }

  /// The menu and the photo card float above the composer: nothing is drawn
  /// over it, the × stays reachable, and neither the composer nor the
  /// transcript moves. The menu's glass reads like the composer's.
  func testAttachmentMenuAndPhotoCardFloatAboveTheComposer() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("intro", launchArguments: interfaceStyleArguments(appearance))
      let reply = text(containing: "I found the layout issue")
      XCTAssertTrue(reply.waitForExistence(timeout: 10))
      let composer = app.descendants(matching: .any)["session-composer"]
      let plus = attachmentMenuButton
      XCTAssertTrue(plus.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(600))
      let composerFrame = composer.frame
      let plusFrame = plus.frame
      let replyFrame = reply.frame
      // The composer right of the +: nothing may paint over it.
      let field = CGRect(x: plusFrame.maxX + 4, y: composerFrame.minY + 4, width: composerFrame.maxX - plusFrame.maxX - 8, height: composerFrame.height - 8)
      let fieldPixels = try app.rgba(in: field)

      tap(plus)
      let menu = app.descendants(matching: .any)["attachment-menu"]
      XCTAssertTrue(menu.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(700))
      XCTAssertLessThanOrEqual(menu.frame.maxY, composerFrame.minY - 8, "The menu stands above the composer")
      XCTAssertEqual(menu.frame.minX, composerFrame.minX, accuracy: 1, "Aligned with the composer's leading edge")
      XCTAssertEqual(composer.frame, composerFrame, "The composer stays put")
      XCTAssertEqual(plus.label, "Close")
      XCTAssertTrue(plus.isHittable, "The × stays reachable")
      XCTAssertGreaterThan(try app.inkFraction(in: plus.frame.insetBy(dx: 8, dy: 8)), 0.02, "The × is painted, not covered")
      XCTAssertLessThan(changedFraction(try app.rgba(in: field), fieldPixels), 0.01, "Nothing paints over the composer")
      // The same glass: an empty stretch of the menu beside its rows and of
      // the composer beside the placeholder, over the same backdrop.
      let menuGlass = try meanColor(in: CGRect(x: menu.frame.maxX - 34, y: menu.frame.midY - 6, width: 18, height: 12))
      let composerGlass = try meanColor(in: CGRect(x: composerFrame.midX + 20, y: composerFrame.midY - 6, width: 40, height: 12))
      for (menuChannel, composerChannel) in zip(menuGlass, composerGlass) {
        XCTAssertEqual(menuChannel, composerChannel, accuracy: 10, "The menu's glass matches the composer's (\(appearance))")
      }
      capture("float-menu-\(appearance)")

      tap(app.buttons["Photos"])
      XCTAssertTrue(inlinePhotoPicker.waitForExistence(timeout: 5))
      XCTAssertTrue(pickerItem(1).waitForExistence(timeout: 10))
      let notice = inlinePhotoPicker.buttons["OK"]
      if notice.waitForExistence(timeout: 1) { notice.tap() }
      try await Task.sleep(for: .milliseconds(800))
      let grid = inlinePhotoPicker.frame
      let back = app.buttons["Back"]
      let filter = app.buttons["Show"]
      XCTAssertLessThanOrEqual(grid.maxY, composerFrame.minY - 8, "The card floats above the composer")
      XCTAssertGreaterThan(grid.minX, composerFrame.minX, "The grid is inset in the card")
      XCTAssertLessThan(grid.maxX, composerFrame.maxX, "The grid is inset in the card")
      XCTAssertGreaterThan(grid.height, app.frame.height * 0.3, "About half the screen")
      XCTAssertLessThan(grid.maxY - back.frame.minY, app.frame.height * 0.55, "About half the screen")
      XCTAssertLessThanOrEqual(back.frame.maxY, grid.minY, "Back sits on the card above the grid")
      XCTAssertLessThanOrEqual(filter.frame.maxY, grid.minY, "The filter sits on the card above the grid")
      XCTAssertGreaterThanOrEqual(back.frame.width, 44)
      XCTAssertGreaterThanOrEqual(filter.frame.height, 44)
      XCTAssertEqual(composer.frame, composerFrame, "The composer stays put")
      XCTAssertEqual(reply.frame, replyFrame, "The transcript doesn't move")
      XCTAssertTrue(plus.isHittable, "The × stays reachable")
      XCTAssertLessThan(changedFraction(try app.rgba(in: field), fieldPixels), 0.01, "Nothing paints over the composer")
      capture("float-photos-\(appearance)")

      tap(plus)
      try await waitUntil { !back.exists && plus.label == "Add attachment" }
      try await Task.sleep(for: .milliseconds(700))
      XCTAssertEqual(composer.frame, composerFrame)
      XCTAssertEqual(reply.frame, replyFrame)
      XCTAssertLessThan(changedFraction(try app.rgba(in: field), fieldPixels), 0.01, "Closing leaves nothing behind")
    }
  }

  /// Fraction of pixels whose color moved by more than a little.
  private func changedFraction(_ pixels: [UInt8], _ reference: [UInt8]) -> Double {
    guard pixels.count == reference.count, !pixels.isEmpty else { return 1 }
    let changed = stride(from: 0, to: pixels.count, by: 4).count { offset in
      (0..<3).contains { abs(Int(pixels[offset + $0]) - Int(reference[offset + $0])) > 24 }
    }
    return Double(changed) / Double(pixels.count / 4)
  }

  private func meanColor(in frame: CGRect) throws -> [Double] {
    let pixels = try app.rgba(in: frame)
    let count = Double(pixels.count / 4)
    return (0..<3).map { channel in
      Double(stride(from: channel, to: pixels.count, by: 4).reduce(0) { $0 + Int(pixels[$1]) }) / count
    }
  }

  /// Press, hold, slide onto a row, and release: the row is chosen.
  func testAttachmentMenuPressHoldDragReleaseChoosesFilesAndCamera() async throws {
    // With access already granted, holding + opens the recent-photo peek.
    app.resetAuthorizationStatus(for: .photos)
    try await startLab("intro")
    XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))
    let (anchor, rows) = try await attachmentMenuGeometry()

    anchor.press(forDuration: 0.6, thenDragTo: rows["Files"]!, withVelocity: 300, thenHoldForDuration: 0.3)
    let cancel = app.buttons["Cancel"]
    XCTAssertTrue(cancel.waitForExistence(timeout: 6), "Releasing on Files opens the file picker")
    XCTAssertFalse(app.otherElements["attachment-menu"].exists, "Choosing closes the menu")
    cancel.tap()
    try await waitUntil { self.attachmentMenuButton.label == "Add attachment" }

    if let camera = rows["Camera"] {
      anchor.press(forDuration: 0.6, thenDragTo: camera, withVelocity: 300, thenHoldForDuration: 0.3)
      let close = app.buttons["Close camera"]
      XCTAssertTrue(close.waitForExistence(timeout: 6), "Releasing on Camera opens the camera")
      close.tap()
      try await waitUntil { self.attachmentMenuButton.label == "Add attachment" }
    }
  }

  /// Holding opens the menu under the finger; releasing in place or away
  /// from the rows leaves it open, and releasing on Photos opens the picker.
  func testAttachmentMenuHoldOpensAndReleaseAwayLeavesItOpen() async throws {
    app.resetAuthorizationStatus(for: .photos)
    try await startLab("intro")
    XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))
    let (anchor, rows) = try await attachmentMenuGeometry()

    anchor.press(forDuration: 0.8)
    XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 3))
    XCTAssertEqual(attachmentMenuButton.label, "Close", "A hold opens the menu and it stays open")
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
    try await waitUntil { !self.app.buttons["Photos"].exists }

    let outside = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
    anchor.press(forDuration: 0.6, thenDragTo: outside, withVelocity: 400, thenHoldForDuration: 0.2)
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertTrue(app.buttons["Photos"].isHittable, "Releasing away from the rows leaves the menu open")
    // An outside tap still dismisses it.
    outside.tap()
    try await waitUntil { !self.app.buttons["Photos"].exists }

    anchor.press(forDuration: 0.6, thenDragTo: rows["Photos"]!, withVelocity: 300, thenHoldForDuration: 0.3)
    XCTAssertTrue(app.buttons["plus-photo-back"].waitForExistence(timeout: 5), "Releasing on Photos opens the photo sheet")
  }

  /// A sideways drag from + belongs to the menu, never to the session drawer.
  func testSidewaysDragFromAttachmentButtonLeavesTheDrawerClosed() async throws {
    try await startLab("intro")
    XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))
    let plus = attachmentMenuButton
    XCTAssertTrue(plus.waitForExistence(timeout: 5))
    let anchor = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: plus.frame.midX, dy: plus.frame.midY))
    anchor.press(forDuration: 0.05, thenDragTo: anchor.withOffset(CGVector(dx: 260, dy: 0)), withVelocity: 900, thenHoldForDuration: 0.2)
    try await Task.sleep(for: .milliseconds(800))
    XCTAssertFalse(firstDrawerRow.isHittable, "The drawer stays closed")
    XCTAssertTrue(app.buttons["Photos"].isHittable, "The drag opened the menu instead, which stays open")
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
    try await waitUntil { !self.app.buttons["Photos"].exists }
  }

  /// An outside tap dismisses the modal menu; a second tap starts dictation.
  func testDictationClosesTheAttachmentMenu() async throws {
    try await startLab("intro")
    XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))
    let mic = app.buttons["Dictate message"]
    XCTAssertTrue(mic.waitForExistence(timeout: 5))
    let micPoint = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: mic.frame.midX, dy: mic.frame.midY))
    tap(attachmentMenuButton)
    XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
    micPoint.tap()
    try await waitUntil { !self.app.buttons["Photos"].exists }
    XCTAssertFalse(button("Stop dictation").exists, "The menu consumes the outside tap")
    tap(mic)
    XCTAssertTrue(button("Stop dictation").waitForExistence(timeout: 3))
    // The menu's × stays a ×, now the recording's.
    XCTAssertEqual(attachmentMenuButton.label, "Cancel dictation")
    try await Task.sleep(for: .milliseconds(500))
    attachmentMenuButton.tap()
    try await waitUntil(timeout: 3) { !self.button("Stop dictation").exists }
    XCTAssertEqual(attachmentMenuButton.label, "Add attachment")
  }

  /// Locked hands-free, the recording frees the mic's place: a swipe
  /// starting there opens the drawer.
  func testLockedDictationLeavesTheMicPositionToTheDrawer() async throws {
    dictationSentences = 30
    try await startLab("intro")
    XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))
    let mic = app.buttons["Dictate message"]
    XCTAssertTrue(mic.waitForExistence(timeout: 5))
    let micPoint = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: mic.frame.midX, dy: mic.frame.midY))
    micPoint.tap()
    XCTAssertTrue(button("Cancel dictation").waitForExistence(timeout: 3), "A tap locks the recording")
    try await Task.sleep(for: .milliseconds(600))

    micPoint.press(forDuration: 0.02, thenDragTo: micPoint.withOffset(CGVector(dx: 44, dy: 0)), withVelocity: .fast, thenHoldForDuration: 0)
    try await waitUntil(timeout: 3) { self.firstDrawerRow.isHittable }
  }

  var attachmentMenuButton: XCUIElement { app.buttons["attachment-menu-button"] }

  /// The + button's point and each row's, measured with the menu open,
  /// which is then closed again.
  private func attachmentMenuGeometry() async throws -> (XCUICoordinate, [String: XCUICoordinate]) {
    let plus = attachmentMenuButton
    XCTAssertTrue(plus.waitForExistence(timeout: 5))
    let origin = app.coordinate(withNormalizedOffset: .zero)
    let anchor = origin.withOffset(CGVector(dx: plus.frame.midX, dy: plus.frame.midY))
    anchor.tap()
    XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    var rows: [String: XCUICoordinate] = [:]
    for title in ["Camera", "Photos", "Files"] where app.buttons[title].exists {
      let frame = app.buttons[title].frame
      rows[title] = origin.withOffset(CGVector(dx: frame.midX, dy: frame.midY))
    }
    // The graduated menu covers the original + point; tapping that point
    // can choose its bottom row (including Paste), rather than dismissing.
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
    try await waitUntil { !self.app.buttons["Photos"].exists }
    return (anchor, rows)
  }

  /// Paced for a screen recording of the attachment menu: tap open and
  /// closed, press-hold-drag onto Files, Photos and back, and an outside tap.
  /// Set `TEST_RUNNER_ATTACH_TOUR` to `light`, `dark`, or `reduced-motion`.
  func testAttachmentMenuTour() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let appearance = environment["ATTACH_TOUR"] ?? environment["TEST_RUNNER_ATTACH_TOUR"] else {
      throw XCTSkip("Set TEST_RUNNER_ATTACH_TOUR to record the tour")
    }
    let arguments = appearance == "reduced-motion"
      ? interfaceStyleArguments("light") + ["-lab-reduce-motion", "YES"]
      : interfaceStyleArguments(appearance)
    try await startLab("intro", launchArguments: arguments + ["-lab-pasteboard-image"])
    XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))
    let plus = app.buttons["Add attachment"]
    XCTAssertTrue(plus.waitForExistence(timeout: 5))
    // Fixed screen coordinates: the button's label changes while it's open.
    let anchor = app.coordinate(withNormalizedOffset: .zero)
      .withOffset(CGVector(dx: plus.frame.midX, dy: plus.frame.midY))
    try await Task.sleep(for: .seconds(1.5))

    // Tap open, tap the same button (now a ×) closed.
    anchor.tap()
    XCTAssertTrue(app.buttons["Files"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.6))
    capture("tour-open-\(appearance)")
    let files = app.buttons["Files"].frame
    let photos = app.buttons["Photos"].frame
    anchor.tap()
    try await Task.sleep(for: .seconds(1.6))
    capture("tour-closed-again-\(appearance)")

    let origin = app.coordinate(withNormalizedOffset: .zero)
    let overPhotos = origin.withOffset(CGVector(dx: photos.midX, dy: photos.midY))
    let overFiles = origin.withOffset(CGVector(dx: files.midX, dy: files.midY))
    let outside = origin.withOffset(CGVector(dx: app.frame.midX, dy: app.frame.height * 0.35))

    // Press, hold, slide up the rows, and release on Files.
    anchor.press(forDuration: 0.6, thenDragTo: overFiles, withVelocity: 180, thenHoldForDuration: 0.6)
    let cancel = app.buttons["Cancel"]
    if cancel.waitForExistence(timeout: 4) {
      try await Task.sleep(for: .seconds(1.2))
      cancel.tap()
    }
    try await Task.sleep(for: .seconds(1.6))

    // Released away from the rows, the menu stays open; the × closes it.
    anchor.press(forDuration: 0.6, thenDragTo: outside, withVelocity: 260, thenHoldForDuration: 0.3)
    try await Task.sleep(for: .seconds(1.4))
    capture("tour-released-outside-\(appearance)")
    anchor.tap()
    try await Task.sleep(for: .seconds(1.4))

    // Press-drag onto Photos: the menu morphs into the inline picker.
    anchor.press(forDuration: 0.6, thenDragTo: overPhotos, withVelocity: 180, thenHoldForDuration: 0.5)
    XCTAssertTrue(inlinePhotoPicker.waitForExistence(timeout: 5))
    let notice = inlinePhotoPicker.buttons["OK"]
    if notice.waitForExistence(timeout: 1) { notice.tap() }
    try await Task.sleep(for: .seconds(2))
    capture("tour-photos-\(appearance)")
    tap(app.buttons["Back"])
    try await Task.sleep(for: .seconds(1.6))
    capture("tour-back-\(appearance)")
    tap(app.buttons["Photos"])
    try await Task.sleep(for: .seconds(1.8))
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
    try await Task.sleep(for: .seconds(1.6))
    capture("tour-closed-\(appearance)")
  }

  /// Evidence for comparing glass: transcript text runs behind the composer,
  /// the menu, and the photo card in one screenshot. Set
  /// `TEST_RUNNER_ATTACH_TOUR` to `light` or `dark`.
  func testAttachmentGlassOverTranscript() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let appearance = environment["ATTACH_TOUR"] ?? environment["TEST_RUNNER_ATTACH_TOUR"] else {
      throw XCTSkip("Set TEST_RUNNER_ATTACH_TOUR to capture the glass")
    }
    try await startLab("long", launchArguments: interfaceStyleArguments(appearance))
    let plus = attachmentMenuButton
    XCTAssertTrue(plus.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1.5))
    // Pull the transcript down a little so its text sits behind the composer.
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
    start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 150)), withVelocity: 200, thenHoldForDuration: 0.3)
    try await Task.sleep(for: .seconds(1))
    tap(plus)
    XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))
    capture("glass-menu-\(appearance)")
    tap(app.buttons["Photos"])
    XCTAssertTrue(inlinePhotoPicker.waitForExistence(timeout: 5))
    let notice = inlinePhotoPicker.buttons["OK"]
    if notice.waitForExistence(timeout: 1) { notice.tap() }
    try await Task.sleep(for: .seconds(1.5))
    capture("glass-photos-\(appearance)")
    tap(plus)
  }

  /// A fresh simulator's slide-to-type tip covers the keyboard and composer.
  func dismissKeyboardTip() {
    let tip = app.buttons["Continue"]
    if tip.waitForExistence(timeout: 1) { tip.tap() }
  }
}
