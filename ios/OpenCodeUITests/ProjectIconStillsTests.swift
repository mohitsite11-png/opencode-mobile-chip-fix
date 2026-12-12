// test-tier: drawer
import XCTest

@MainActor
final class ProjectIconStillsTests: SessionLabUITestCase {
  func testCurrentServerIconsInDarkDrawer() async throws {
    let environment = launchEnvironment
    try await connect(
      mode: "intro", waitFor: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark"), environment: environment
    )
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 6])
    let row = drawerRow("ses_lab_other_upload")
    XCTAssertTrue(row.waitForExistence(timeout: 8))
    try await waitUntilStill([row])
    try await beat(1)
    capture("current-server-project-icons-dark")
  }
}
