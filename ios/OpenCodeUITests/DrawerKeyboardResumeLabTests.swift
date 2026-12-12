// test-tier: drawer
import XCTest

/// The app left with the drawer open over the composer's keyboard: back in
/// it and closing the drawer, the keys are on screen under the composer.
/// UIKit sets the keyboard window's frame on return while the keys sit
/// beside the drawer, which once left them that far aside after the close:
/// the keyboard up with little or none of it drawn, the composer floating a
/// keyboard's height above nothing.
@MainActor
final class DrawerKeyboardResumeLabTests: SessionLabUITestCase {
  private var keyboard: XCUIElement { app.keyboards.firstMatch }
  private var message: XCUIElement { answerField(named: "Message") }
  private var closeCard: XCUIElement { app.buttons["Close session list"] }

  func testClosingTheDrawerAfterResumingKeepsTheKeysOnScreen() async throws {
    try await start(
      mode: "background-work", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark")
    )
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    let screen = app.frame

    for round in 1...2 {
      if !keyboard.exists { message.tapDrawn() }
      XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "Round \(round): the composer takes the keyboard")
      try await Task.sleep(for: .milliseconds(500))

      button("Open sessions").tap()
      try await waitUntil(timeout: 5) { self.closeCard.exists }
      try await Task.sleep(for: .milliseconds(800))

      XCUIDevice.shared.press(.home)
      try await Task.sleep(for: .seconds(1.5))
      app.activate()
      try await waitUntil(timeout: 5) { self.closeCard.exists }
      try await Task.sleep(for: .seconds(1))

      closeCard.tap()
      try await waitUntil(timeout: 5) { !self.closeCard.exists }
      try await Task.sleep(for: .seconds(1))

      XCTAssertTrue(keyboard.exists, "Round \(round): the keyboard is still up")
      let keys = keyboard.frame
      XCTAssertEqual(keys.minX, screen.minX, accuracy: 1, "Round \(round): the keys are on screen, not aside: \(keys)")
      XCTAssertEqual(keys.maxX, screen.maxX, accuracy: 1, "Round \(round): the keys fill the width: \(keys)")
      XCTAssertGreaterThan(message.frame.maxY, keys.minY - 120, "Round \(round): the composer rests on the keys")
    }
  }
}
