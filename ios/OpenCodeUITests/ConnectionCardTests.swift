import Foundation
import XCTest

/// Settings' connection card through every state, against
/// `scripts/session-lab.py`. `-lab-connection-state` scripts the connection
/// (fictional servers `my-mac` and `studio`) through the card's real model
/// and checks; screenshots in light and dark land as attachments named
/// `connection-card-<state>-<appearance>`.
@MainActor
final class ConnectionCardTests: SessionLabUITestCase {
  private var card: XCUIElement { app.descendants(matching: .any)["connection-card"] }
  private var retry: XCUIElement { app.buttons["connection-card-retry"] }

  private func openSettings(state: String, appearance: String, arguments: [String] = []) async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: "complete")
    launch(arguments: interfaceStyleArguments(appearance) + ["-lab-connection-state", state] + arguments)
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    try await openDrawer()
    tap(app.buttons["Settings"])
    XCTAssertTrue(card.waitForExistence(timeout: 5))
  }

  private var status: String { card.value as? String ?? "" }

  private func waitForStatus(_ word: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if status.hasPrefix(word) { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTFail("The card never read \(word); it reads “\(status)”", file: file, line: line)
  }

  /// The status ends on the text column's trailing edge: the scope box's
  /// inset (6) plus the trace's (12), measured from ink.
  private func assertStatusOnTheTrailingEdge(file: StaticString = #filePath, line: UInt = #line) throws {
    let frame = card.frame
    let strip = CGRect(x: frame.midX, y: frame.minY + 6 + 96 + 10, width: frame.width / 2 - 2, height: 24)
    let ink = try XCTUnwrap(app.connectionCardInk(in: strip), "The status has ink", file: file, line: line)
    XCTAssertEqual(ink.upperBound, frame.maxX - 18, accuracy: 2, "The status ends on the text column's edge", file: file, line: line)
  }

  func testEveryStateInLightAndDark() async throws {
    // State, the word it reads, and how long the trace runs before the capture.
    let states: [(String, String, Double)] = [
      ("connected", "Connected", 5), ("slow", "Slow", 5), ("unstable", "Unstable", 2.5),
      ("reconnecting", "Reconnecting", 1.5), ("offline", "Offline", 1.5), ("switching", "Switching", 0.2),
    ]
    for appearance in ["dark", "light"] {
      for (state, word, settle) in states {
        try await openSettings(state: state, appearance: appearance)
        try await waitForStatus(word)
        try await Task.sleep(for: .seconds(settle))
        capture("connection-card-\(state)-\(appearance)")
        if state == "offline" {
          XCTAssertTrue(retry.exists && retry.isHittable, "Retry is inline while Offline")
        } else {
          XCTAssertFalse(retry.exists, "Retry only while Offline")
        }
        if ["connected", "slow", "unstable"].contains(state) { try assertStatusOnTheTrailingEdge() }
        if state == "offline" {
          XCTAssertEqual(retry.frame.maxX, card.frame.maxX - 18, accuracy: 2, "Retry ends on the text column's edge")
        }
      }
    }
  }

  /// The old trace sweeps clear, the pen restarts at the left, and the new
  /// server is named on its first beat.
  func testSwitchingSweepsTheTraceClear() async throws {
    for appearance in ["dark", "light"] {
      try await openSettings(state: "switching", appearance: appearance)
      try await waitForStatus("Switching")
      try await Task.sleep(for: .seconds(0.3))
      capture("connection-card-switching-\(appearance)")
      try await waitForStatus("Connected", timeout: 8)
      XCTAssertEqual(card.label, "Studio")
      try await Task.sleep(for: .seconds(2.5))
      capture("connection-card-switched-\(appearance)")
    }
  }

  /// Kit's alternative: the word beside the glyph and number.
  func testStatusWithWords() async throws {
    for state in ["connected", "unstable"] {
      try await openSettings(state: state, appearance: "dark", arguments: ["-lab-connection-status-style", "full"])
      try await waitForStatus(state == "connected" ? "Connected" : "Unstable")
      try await Task.sleep(for: .seconds(state == "connected" ? 5 : 2.5))
      capture("connection-card-\(state)-dark-words")
      try assertStatusOnTheTrailingEdge()
    }
  }

  func testAccessibilitySizesStackTheStatusUnderTheName() async throws {
    try await openSettings(state: "connected", appearance: "dark",
                           arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
    try await waitForStatus("Connected")
    try await Task.sleep(for: .seconds(4))
    capture("connection-card-connected-dark-accessibility-size")
  }

  func testTheCardOpensTheServerPage() async throws {
    try await openSettings(state: "connected", appearance: "light")
    try await waitForStatus("Connected")
    XCTAssertEqual(card.label, "My Mac", "The card names the machine")
    XCTAssertTrue(status.contains("100.101.102.103:4096, Tailscale"))
    tap(card)
    XCTAssertTrue(app.navigationBars["My Mac"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["Servers"].exists || app.staticTexts["SERVERS"].exists)
    try await Task.sleep(for: .seconds(1))
    capture("connection-card-server-page-light")

    let addServer = app.buttons["settings-add-server"]
    XCTAssertTrue(addServer.waitForExistence(timeout: 5))
    app.coordinate(withNormalizedOffset: .zero)
      .withOffset(CGVector(dx: addServer.frame.minX + 60, dy: addServer.frame.midY))
      .tap()
    let enterAddress = app.buttons["Enter Address"]
    XCTAssertTrue(enterAddress.waitForExistence(timeout: 5))
    try await waitUntilStill([enterAddress])
    let addrField = app.textFields["Server address"]
    // The open menu now and then drops a tap on its settled row (nightly
    // 10-26): tap again while the menu is still up.
    for _ in 0..<3 where !addrField.exists {
      if enterAddress.exists {
        app.coordinate(withNormalizedOffset: .zero)
          .withOffset(CGVector(dx: enterAddress.frame.midX, dy: enterAddress.frame.midY))
          .tap()
      }
      _ = addrField.waitForExistence(timeout: 2)
    }
    XCTAssertTrue(addrField.waitForExistence(timeout: 5))
    addrField.tap()
    addrField.typeText(serverURL)
    _ = try await fixture(path: "/lab/latency", body: ["ms": 2500])
    defer { Task { _ = try? await self.fixture(path: "/lab/latency", body: ["ms": 0]) } }

    app.coordinate(withNormalizedOffset: .zero)
      .withOffset(CGVector(dx: app.frame.midX, dy: 440))
      .press(
        forDuration: 0.05,
        thenDragTo: app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: 220))
      )
    try await Task.sleep(for: .milliseconds(600))

    let connectBtn = app.buttons["Connect"]
    XCTAssertTrue(connectBtn.waitForExistence(timeout: 5))
    app.coordinate(withNormalizedOffset: .zero)
      .withOffset(CGVector(dx: connectBtn.frame.midX, dy: connectBtn.frame.midY))
      .tap()
    XCTAssertTrue(app.buttons["Connecting"].waitForExistence(timeout: 3))
    try await Task.sleep(for: .milliseconds(500))
    capture("manual-server-connecting-light")
    _ = try await fixture(path: "/lab/latency", body: ["ms": 0])
  }

  /// Played while `simctl io recordVideo` records: Connected, Unstable,
  /// Reconnecting, Offline, Retry, Connected.
  func testDroppedConnection() async throws {
    try await openSettings(state: "drop", appearance: "dark")
    try await waitForStatus("Connected")
    try await waitForStatus("Unstable", timeout: 12)
    try await waitForStatus("Reconnecting", timeout: 12)
    try await waitForStatus("Offline", timeout: 12)
    try await Task.sleep(for: .seconds(2.5))
    tap(retry)
    try await waitForStatus("Reconnecting", timeout: 3)
    try await waitForStatus("Connected", timeout: 10)
    try await Task.sleep(for: .seconds(3))
    capture("connection-card-drop-recovered-dark")
  }
}

private extension XCUIApplication {
  /// The leftmost and rightmost columns (points) inside `frame` whose pixels
  /// differ from its top-left pixel.
  func connectionCardInk(in frame: CGRect) throws -> ClosedRange<CGFloat>? {
    let pixels = try rgba(in: frame)
    let image = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
    let scale = CGFloat(image.width) / self.frame.width
    let width = Int((frame.maxX * scale).rounded(.up) - (frame.minX * scale).rounded(.down))
    let height = pixels.count / 4 / max(width, 1)
    let background = pixels[0..<3].map(Int.init)
    var columns: [Int] = []
    for x in 0..<width {
      for y in 0..<height {
        let offset = (y * width + x) * 4
        if zip(background, pixels[offset..<offset + 3]).contains(where: { abs($0 - Int($1)) > 48 }) {
          columns.append(x)
          break
        }
      }
    }
    guard let first = columns.first, let last = columns.last else { return nil }
    return (frame.minX + CGFloat(first) / scale)...(frame.minX + CGFloat(last + 1) / scale)
  }
}
