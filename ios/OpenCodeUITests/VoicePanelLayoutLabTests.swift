// test-tier: lab
import XCTest

/// The Living Orb's card beside the subagents row and the keyboard: the card
/// opening over a session with background work, the message field tapped
/// while it's open, folding back to the orb, and the card opening again from
/// the orb riding the keyboard. Runs unchanged on the base build, so
/// `scripts/lab-compare.sh --test VoicePanelLayoutLabTests/testCardOverSubagentsAndKeyboard`
/// gives a synced before and after.
@MainActor
final class VoicePanelLayoutLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_VOICE_DEMO"] = "1"
    environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] = "1"
    return environment
  }

  private var orb: XCUIElement { app.buttons["floating-call-orb"] }

  func testCardOverSubagentsAndKeyboard() async throws {
    let appearance = LabCompare.appearance ?? ProcessInfo.processInfo.environment["LAB_APPEARANCE"] ?? "dark"
    try await start(mode: "background-work", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(appearance))
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    _ = try await fixture(path: "/lab/background-work", body: ["counts": [1, 0]])
    try await waitUntil(timeout: 8) { capsule.label == "1 subagent" }
    let field = app.textViews.firstMatch
    let message = point(field.frame)
    startCallFromDrawer()
    XCTAssertTrue(orb.waitForExistence(timeout: 8))
    try await Task.sleep(for: .seconds(2.5))
    try await waitUntilStill([orb, capsule])
    let orbAt = point(orb.frame)

    // The card opens beside (or over) the subagents row.
    try await markSyncPoint()
    orbAt.tap()
    try await Task.sleep(for: .seconds(1.6))
    let status = app.descendants(matching: .any)["floating-call-status"]
    XCTAssertTrue(status.waitForExistence(timeout: 3))
    capture("card-subagents-\(appearance)")

    // The message field, where it still shows with the card open: the
    // keyboard comes up under the card.
    try await markSyncPoint()
    if field.exists, field.isHittable { message.tap() }
    try await Task.sleep(for: .seconds(1.6))
    capture("card-keyboard-\(appearance)")
    let minimizeAt = point(button("Minimize").frame)
    try await markSyncPoint()
    minimizeAt.tap()
    try await Task.sleep(for: .seconds(1.6))

    // The keyboard up: the orb rides above it, then the card opens there.
    if !app.keyboards.firstMatch.exists {
      message.tap()
      try await Task.sleep(for: .seconds(1.6))
    }
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 4))
    capture("orb-keyboard-\(appearance)")
    let raisedOrb = point(orb.frame)
    try await markSyncPoint()
    raisedOrb.tap()
    try await Task.sleep(for: .seconds(1.6))
    capture("card-from-keyboard-\(appearance)")
    let minimize = point(button("Minimize").frame)
    try await markSyncPoint()
    minimize.tap()
    try await Task.sleep(for: .seconds(1.4))
    try await markSyncEnd()

    endCall()
    XCTAssertTrue(orb.waitForNonExistence(timeout: 5))
  }

  /// A keyboard the composer doesn't ride (the drawer's search) shrinks the
  /// card to the orb, which rests above that keyboard, still reachable, and
  /// back where it was once the search is cancelled.
  func testDrawerSearchKeepsTheOrbAboveTheKeyboard() async throws {
    try await start(mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark"))
    startCallFromDrawer()
    XCTAssertTrue(orb.waitForExistence(timeout: 8))
    try await Task.sleep(for: .seconds(2.5))
    try await waitUntilStill([orb])
    let rest = orb.frame
    point(rest).tap()
    let status = app.descendants(matching: .any)["floating-call-status"]
    XCTAssertTrue(status.waitForExistence(timeout: 3))
    try await Task.sleep(for: .seconds(1.2))

    tap(button("Open sessions"))
    let search = app.buttons["drawer-search"]
    XCTAssertTrue(search.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    tap(search)
    let keyboard = app.keyboards.firstMatch
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 5) { self.orb.exists && self.orb.isHittable }
    try await Task.sleep(for: .seconds(1.2))
    try await waitUntilStill([orb])
    capture("orb-drawer-search")
    XCTAssertLessThan(orb.frame.maxY, keyboard.frame.minY, "The orb rests above the drawer search's keyboard")
    XCTAssertTrue(orb.isHittable)

    let cancel = app.buttons["drawer-search-cancel"].exists ? app.buttons["drawer-search-cancel"] : app.buttons["Cancel"]
    tap(cancel)
    try await waitUntil(timeout: 5) { !keyboard.exists }
    try await Task.sleep(for: .seconds(1.2))
    try await waitUntilStill([orb])
    XCTAssertEqual(orb.frame.maxY, rest.maxY, accuracy: 2, "The orb goes back to its rest once the keyboard has gone")

    endCall()
    XCTAssertTrue(orb.waitForNonExistence(timeout: 5))
  }

  /// A call left live outlasts the app, and the next launch (the other side
  /// of a lab-compare) loses its server, so every run ends it, failed or not.
  override func tearDown() async throws {
    endCall()
    try await super.tearDown()
  }

  private func endCall() {
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("ai.opencode.lab.voice-end" as CFString), nil, nil, true
    )
  }

  private func point(_ frame: CGRect) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY))
  }
}
