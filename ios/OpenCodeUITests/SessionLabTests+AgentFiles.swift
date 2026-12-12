import XCTest

/// Agent files open in native viewers, and anything opened can be saved.
extension SessionLabTests {
  func testAgentFilesOpenInNativeViewers() async throws {
    struct Reads: Decodable {
      struct Read: Decodable { var path: String; var range: String?; var status: Int }
      var fileReads: [Read]
    }
    func reads(of name: String) async throws -> [Reads.Read] {
      try JSONDecoder().decode(Reads.self, from: await fixture(path: "/lab/state")).fileReads.filter { $0.path.hasSuffix(name) }
    }
    let done = app.buttons["agent-file-done"]
    func close() throws {
      tap(done)
      XCTAssertTrue(done.waitForNonExistence(timeout: 5))
    }

    // The app keeps the download in Caches across launches: the second
    // appearance opens the cached copy after the server answers 304.
    let revision = UUID().uuidString // Older lab runs may have cached the same movie.
    var cached = false
    for appearance in ["light", "dark"] {
      try await startLab("files", launchArguments: interfaceStyleArguments(appearance))
      let video = app.buttons["Open drawer-demo.mp4"]
      XCTAssertTrue(video.waitForExistence(timeout: 10))
      XCTAssertTrue(app.buttons["Open drawer-spec.pdf"].exists)
      XCTAssertTrue(app.buttons["Open memo.m4a"].exists)
      XCTAssertTrue(app.buttons["drawer.png"].exists)
      capture("agent-files-transcript-\(appearance)")

      // A path in inline code opens the code viewer on its line.
      let codeLink = app.links["OpenCode/SessionView.swift:12"]
      XCTAssertTrue(codeLink.waitForExistence(timeout: 5))
      revealBelowHeader(codeLink)
      codeLink.tap()
      XCTAssertTrue(app.descendants(matching: .any)["agent-file-code"].waitForExistence(timeout: 10))
      XCTAssertTrue(text(containing: "The drawer fix: the jump button shares the pill row.").waitForExistence(timeout: 5))
      capture("agent-file-code-\(appearance)")
      try close()

      revealBelowHeader(app.buttons["Open drawer-spec.pdf"])
      tap(app.buttons["Open drawer-spec.pdf"])
      XCTAssertTrue(app.descendants(matching: .any)["agent-file-quick-look"].waitForExistence(timeout: 10))
      try await Task.sleep(for: .seconds(1.5))
      capture("agent-file-pdf-\(appearance)")
      try close()

      // Without range support the video downloads, with progress, then plays.
      _ = try await fixture(path: "/lab/files", body: ["ranges": false, "bytesPerSecond": 600_000, "revision": revision])
      revealBelowHeader(video)
      tap(video)
      let progress = app.descendants(matching: .any).matching(NSPredicate(
        format: "identifier == %@ AND label CONTAINS %@ AND label CONTAINS %@", "agent-file-status", "Downloading", " of "
      )).firstMatch
      if !cached {
        XCTAssertTrue(progress.waitForExistence(timeout: 8))
        capture("agent-file-downloading-\(appearance)")
      }
      XCTAssertTrue(app.descendants(matching: .any)["agent-file-player"].waitForExistence(timeout: 20))
      try await Task.sleep(for: .seconds(1.5))
      capture("agent-file-video-\(appearance)")
      try close()
      let downloaded = try await reads(of: "drawer-demo.mp4")
      if cached {
        XCTAssertEqual(downloaded.map(\.status), [200, 304], "A probe, then the cached copy revalidated")
      } else {
        XCTAssertEqual(downloaded.map(\.status), [200, 200], "A probe, then the whole file")
      }
      cached = true

      // With range support it streams: AVPlayer asks for byte ranges.
      _ = try await fixture(path: "/lab/files", body: ["ranges": true, "bytesPerSecond": 0])
      revealBelowHeader(video)
      tap(video)
      XCTAssertTrue(app.descendants(matching: .any)["agent-file-player-streaming"].waitForExistence(timeout: 10))
      var ranged = 0
      for _ in 0..<40 where ranged < 3 {
        try await Task.sleep(for: .milliseconds(200))
        ranged = try await reads(of: "drawer-demo.mp4").filter { $0.status == 206 }.count
      }
      XCTAssertGreaterThanOrEqual(ranged, 3, "The probe plus AVPlayer's own range requests")
      try await Task.sleep(for: .seconds(1))
      capture("agent-file-video-streaming-\(appearance)")
      try close()

      revealBelowHeader(app.buttons["Open memo.m4a"])
      tap(app.buttons["Open memo.m4a"])
      XCTAssertTrue(app.descendants(matching: .any)["agent-file-player-streaming"].waitForExistence(timeout: 10))
      try await Task.sleep(for: .seconds(1))
      capture("agent-file-audio-\(appearance)")
      try close()

      let missing = app.links["logs/build.log"]
      XCTAssertTrue(missing.waitForExistence(timeout: 5))
      revealBelowHeader(missing)
      missing.tap()
      XCTAssertTrue(app.staticTexts["File Not Found"].waitForExistence(timeout: 10))
      capture("agent-file-missing-\(appearance)")
      try close()

      // Markdown renders like a reply; its source is a toggle away, and a
      // relative link inside it opens on a pushed page.
      let notes = app.links["docs/voice-routing.md"]
      XCTAssertTrue(notes.waitForExistence(timeout: 5))
      revealBelowHeader(notes)
      notes.tap()
      XCTAssertTrue(app.descendants(matching: .any)["agent-file-markdown"].waitForExistence(timeout: 10))
      XCTAssertTrue(app.staticTexts["Executive Summary"].waitForExistence(timeout: 5))
      XCTAssertFalse(text(containing: "## Executive").exists, "Rendered, not raw")
      capture("agent-file-markdown-\(appearance)")
      tap(app.buttons["agent-file-source-toggle"])
      XCTAssertTrue(text(containing: "## Executive Summary").waitForExistence(timeout: 5))
      capture("agent-file-markdown-source-\(appearance)")
      tap(app.buttons["agent-file-source-toggle"])
      let specLink = app.descendants(matching: .any)["agent-file-markdown"].links["the design spec"]
      XCTAssertTrue(specLink.waitForExistence(timeout: 5))
      specLink.tap()
      XCTAssertTrue(app.descendants(matching: .any)["agent-file-quick-look"].waitForExistence(timeout: 10))
      tap(app.navigationBars.buttons.element(boundBy: 0))
      XCTAssertTrue(app.descendants(matching: .any)["agent-file-markdown"].waitForExistence(timeout: 5))
      try close()

      // A write tool row opens the file it wrote. It sits above the reply,
      // whose images leave it scrolled out of the list's cells.
      let used = button("Used 1 tool")
      for _ in 0..<8 where !used.exists { app.collectionViews.firstMatch.swipeDown(velocity: .slow) }
      revealBelowHeader(used)
      tap(used)
      tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Write")).firstMatch)
      tap(app.buttons["tool-open-file"])
      XCTAssertTrue(app.descendants(matching: .any)["agent-file-code"].waitForExistence(timeout: 10))
      try close()
    }
  }

  /// Anything that opens can be saved: a streamed video downloads its copy
  /// only when Share is tapped, then the share sheet opens with Save Video;
  /// a full-screen transcript image shares the page on screen.
  func testOpenedFilesAndImagesCanBeSaved() async throws {
    struct Reads: Decodable {
      struct Read: Decodable { var path: String; var status: Int }
      var fileReads: [Read]
    }
    func statuses() async throws -> [Int] {
      try JSONDecoder().decode(Reads.self, from: await fixture(path: "/lab/state")).fileReads
        .filter { $0.path.hasSuffix("drawer-demo.mp4") }.map(\.status)
    }
    func label(_ text: String) -> XCUIElement {
      app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", text)).firstMatch
    }

    try await startLab("files")
    _ = try await fixture(path: "/lab/files", body: ["ranges": true, "revision": UUID().uuidString])
    let video = app.buttons["Open drawer-demo.mp4"]
    XCTAssertTrue(video.waitForExistence(timeout: 10))
    revealBelowHeader(video)
    tap(video)
    XCTAssertTrue(app.descendants(matching: .any)["agent-file-player-streaming"].waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1.5))
    capture("share-streamed-video")
    let share = app.buttons["agent-file-share"]
    XCTAssertTrue(share.waitForExistence(timeout: 5), "A streamed video still offers Share")
    let streamed = try await statuses()
    XCTAssertFalse(streamed.contains(200), "Streaming alone never downloads the whole file")
    tap(share)
    XCTAssertTrue(label("Save Video").waitForExistence(timeout: 15), "The share sheet opens once the copy lands")
    let shared = try await statuses()
    XCTAssertTrue(shared.contains(200), "Share downloaded the whole file")
    try await Task.sleep(for: .seconds(1))
    capture("share-streamed-video-sheet")
  }

  func testTranscriptImagesCanBeSaved() async throws {
    try await startLab("tool-image", launchArguments: ["-lab-photo-save", "allow"])
    let preview = app.buttons["Open tool image 1 of 1"]
    XCTAssertTrue(preview.waitForExistence(timeout: 8))
    tap(preview)
    let close = app.buttons["Close"]
    let saveToPhotos = app.buttons["Save to Photos"]
    let share = app.buttons["Share"]
    let fullScreen = app.images["Tool image 1 of 1"]
    XCTAssertTrue(fullScreen.waitForExistence(timeout: 5))
    XCTAssertFalse(close.exists)
    XCTAssertFalse(saveToPhotos.exists)
    XCTAssertFalse(share.exists)
    try await Task.sleep(for: .seconds(1))
    fullScreen.tap()
    try await waitUntil(timeout: 3) { close.isHittable && saveToPhotos.isHittable && share.isHittable }
    capture("share-transcript-image")
    tap(saveToPhotos)
    tap(share)
    let save = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Save Image")).firstMatch
    XCTAssertTrue(save.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1))
    capture("share-transcript-image-sheet")
  }
}
