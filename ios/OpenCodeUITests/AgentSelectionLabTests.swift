import Foundation
import XCTest

/// Agent Selection (experimental, OC-511): the agent chip lists the lab's
/// primary agents (not its subagents or hidden ones), a pick goes to the
/// server (`POST …/agent`) before the prompt, and Settings › Sessions offers
/// a Default Agent. Paced for a demo recording.
@MainActor
final class AgentSelectionLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_EXPERIMENTS"] = "agent-selection"
    return environment
  }

  private var title: XCUIElement { app.buttons["session-title"] }
  private var agentChip: XCUIElement { app.buttons["composer-agent"] }
  private var message: XCUIElement { answerField(named: "Message") }

  private func labState() async throws -> [String: Any] {
    let data = try await fixture(path: "/lab/state")
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  private func menuItem(_ name: String) -> XCUIElement {
    app.descendants(matching: .any)
      .matching(NSPredicate(format: "(elementType == %d OR elementType == %d) AND label BEGINSWITH %@",
                            XCUIElement.ElementType.button.rawValue, XCUIElement.ElementType.switch.rawValue, name))
      .firstMatch
  }

  private func pause(_ seconds: Double) async throws {
    try await Task.sleep(for: .seconds(seconds))
  }

  func testAgentChipPicksAPrimaryAgent() async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: "markdown")
    launch(arguments: interfaceStyleArguments("dark") + ["-tuning-enabled", "NO"])
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    if !(title.waitForExistence(timeout: 3) && title.label.hasPrefix("Session rendering lab")) {
      try await openDrawer()
      tap(drawerRow("ses_approval_root"))
    }
    try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Session rendering lab") }
    try await pause(1.5)

    if !agentChip.exists { tap(message) }
    XCTAssertTrue(agentChip.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 10) { self.agentChip.value as? String == "Build" }
    try await pause(1.5)

    tap(agentChip)
    let plan = menuItem("Plan")
    XCTAssertTrue(plan.waitForExistence(timeout: 5))
    XCTAssertTrue(menuItem("Docs Writer").exists, "A custom primary agent is listed")
    XCTAssertFalse(menuItem("Explore").exists, "Subagents aren't")
    XCTAssertFalse(menuItem("Title").exists, "Hidden agents aren't")
    try await pause(2.5)
    tap(plan)
    try await waitUntil(timeout: 5) { self.agentChip.value as? String == "Plan" }
    try await pause(1.5)

    tap(message)
    message.typeText("Plan the agent chip before building it")
    try await pause(1)
    let send = button("Send")
    XCTAssertTrue(send.waitForExistence(timeout: 5))
    tap(send)
    try await waitUntil(timeout: 10) {
      let state = try? JSONSerialization.jsonObject(with: (try? Data(contentsOf: URL(string: self.serverURL + "/lab/state")!)) ?? Data()) as? [String: Any]
      return state?["agentSwitches"] as? [String] == ["plan"]
    }
    try await pause(2.5)

    // Settings › Sessions › Default Agent.
    try await openDrawer()
    tapDrawerFooter(app.buttons["Settings"])
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    try await pause(1)
    tap(app.buttons["settings-sessions"])
    XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 5))
    try await pause(1.5)
    let picker = app.buttons["settings-default-agent"]
    XCTAssertTrue(picker.waitForExistence(timeout: 5))
    tap(picker)
    let docs = menuItem("Docs Writer")
    XCTAssertTrue(docs.waitForExistence(timeout: 5))
    try await pause(2)
    tap(docs)
    try await pause(2.5)
    let switches = try await labState()["agentSwitches"] as? [String]
    XCTAssertEqual(switches, ["plan"])
  }
}
