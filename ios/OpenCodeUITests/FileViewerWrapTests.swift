import XCTest

/// Wrap Lines in the file viewer is remembered: across files and launches.
/// Also recorded by `scripts/lab-compare.sh`, where it stops after the
/// reopened file (the before build opens it unwrapped).
@MainActor
final class FileViewerWrapTests: SessionLabUITestCase {
  private var codeLink: XCUIElement { app.links["OpenCode/SessionView.swift:12"] }
  private var done: XCUIElement { app.buttons["agent-file-done"] }
  private var wrap: XCUIElement { app.buttons["Wrap Lines"] }
  private var unwrap: XCUIElement { app.buttons["Don’t Wrap Lines"] }

  private func startLab() async throws {
    try await start(mode: "files", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark"))
    XCTAssertTrue(codeLink.waitForExistence(timeout: 10))
  }

  private func openCode() async throws {
    revealBelowHeader(codeLink)
    codeLink.tap()
    XCTAssertTrue(app.descendants(matching: .any)["agent-file-code"].waitForExistence(timeout: 10))
    try await waitUntil(timeout: 5) { self.wrap.exists || self.unwrap.exists }
    try await Task.sleep(for: .seconds(1))
  }

  private func close() async throws {
    tap(done)
    XCTAssertTrue(done.waitForNonExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))
  }

  func testWrapLinesIsRemembered() async throws {
    try await startLab()
    // Start unwrapped, whatever an earlier run left.
    try await openCode()
    if unwrap.exists { tap(unwrap) }
    XCTAssertTrue(wrap.waitForExistence(timeout: 5))
    try await close()

    try await markSyncPoint()
    try await openCode()
    try await markSyncPoint()
    tap(wrap)
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncPoint()
    try await close()
    try await markSyncPoint()
    try await openCode()
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncEnd()
    guard !LabCompare.isRecording else { return }

    XCTAssertTrue(unwrap.exists, "Another opening keeps lines wrapped")
    try await close()
    // And so does the next launch.
    try await startLab()
    try await openCode()
    XCTAssertTrue(unwrap.exists, "A relaunch keeps lines wrapped")
    tap(unwrap)
    XCTAssertTrue(wrap.waitForExistence(timeout: 5))
    try await close()
  }

  func testLargeJSONFileOpensAndScrolls() async throws {
    try await start(mode: "large-json-file", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark"))

    // Upload a ~1.5 MB minified JSON fixture to the lab server's file store.
    let entries = (0..<12_000).map { i in
      #"{"id":"event_\#(i)","seq":\#(i),"ok":true,"durationMs":\#(i * 3),"detail":"Trace event payload \#(i) for large JSON viewer scroll check"}"#
    }.joined(separator: ",")
    let jsonBytes = Data(("[" + entries + "]").utf8)
    XCTAssertGreaterThan(jsonBytes.count, 1_400_000)

    let uploadURL = try XCTUnwrap(URL(
      string: "\(serverURL)/api/experimental/fs/write?path=/tmp/opencode-lab/uploads/trace.json&location%5Bdirectory%5D=/fixture/approval-playground"
    ))
    var uploadRequest = URLRequest(url: uploadURL)
    uploadRequest.httpMethod = "POST"
    uploadRequest.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    uploadRequest.httpBody = jsonBytes
    let (_, uploadResponse) = try await URLSession.shared.data(for: uploadRequest)
    XCTAssertEqual((uploadResponse as? HTTPURLResponse)?.statusCode, 200)

    let traceLink = app.links["/tmp/opencode-lab/uploads/trace.json"]
    XCTAssertTrue(traceLink.waitForExistence(timeout: 10))
    revealBelowHeader(traceLink)
    traceLink.tap()

    let codeView = app.descendants(matching: .any)["agent-file-code"]
    XCTAssertTrue(codeView.waitForExistence(timeout: 10), "1.5 MB minified JSON opens promptly in the lazy viewer")
    try await waitUntil(timeout: 5) { self.wrap.exists || self.unwrap.exists }
    let initialValue = codeView.value as? String ?? ""
    XCTAssertTrue(initialValue.contains("\"id\": \"event_0\""), "Minified JSON is pretty-printed on open")

    // Scroll down several times and toggle line wrapping without stalling the main thread.
    codeView.swipeUp()
    codeView.swipeUp()
    if wrap.exists {
      tap(wrap)
      XCTAssertTrue(unwrap.waitForExistence(timeout: 5))
      codeView.swipeUp()
      tap(unwrap)
      XCTAssertTrue(wrap.waitForExistence(timeout: 5))
    } else {
      tap(unwrap)
      XCTAssertTrue(wrap.waitForExistence(timeout: 5))
      codeView.swipeUp()
    }
    try await close()
  }
}
