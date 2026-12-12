import Foundation
import XCTest

/// A new session's project (D-34) on the session lab: recent projects above
/// the composer, folding down to the chosen one while composing, and folders
/// browsed on the server (`scripts/session-lab.py` serves a small tree under
/// /fixture/home).
@MainActor
final class NewSessionLabTests: SessionLabUITestCase {
  /// The motion trace posts to the lab (`-lab-motion-trace`).
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_MARKS_URL"] = serverURL + "/lab/mark"
    return environment
  }

  private var allProjects: XCUIElement { app.buttons["All Projects"] }
  private var projectList: XCUIElement { app.descendants(matching: .any)["draft-projects"] }
  private func row(_ name: String) -> XCUIElement { app.buttons.matching(identifier: "draft-project-row").matching(NSPredicate(format: "label == %@", name)).firstMatch }

  /// On screen and touchable: XCTest still lists rows faded out of a fold.
  private func shown(_ element: XCUIElement) -> Bool { element.exists && element.isHittable }

  private func openNewSession(_ arguments: [String], environment: [String: String]? = nil) async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: arguments, environment: environment)
    try await openDrawer()
    tap(button("New Session"))
    XCTAssertTrue(allProjects.waitForExistence(timeout: 8))
    try await waitUntilStill([allProjects, row("Session lab")])
  }

  /// Starting a new draft while already on a draft runs the new screen's
  /// lifecycle task once, loading its model catalog so the model pill shows
  /// the display name.
  func testNewDraftFromADraftLoadsModelsAndEffortControl() async throws {
    try await openNewSession(interfaceStyleArguments("dark"), environment: launchEnvironment)
    let model = app.buttons["composer-model"]
    // One Picker's chip shows the catalog name's short form: “Fixture
    // model” less its provider's name, never the raw ID “fixture-model”.
    let shortName = "model"
    try await waitUntil(timeout: 5) { model.value as? String == shortName }
    let tasksBefore = (try await fetchLabState()["windowMarks"] as? [[String: Any]] ?? [])
      .filter { $0["name"] as? String == "session_task_started" }.count
    try await openDrawer()
    tap(button("New Session"))
    XCTAssertTrue(allProjects.waitForExistence(timeout: 5))
    try await waitUntilStill([allProjects, model])
    let settleDeadline = Date().addingTimeInterval(1.5)
    while Date() < settleDeadline, model.value as? String != shortName {
      try await Task.sleep(for: .milliseconds(100))
    }
    capture("draft-to-draft-dark")
    XCTAssertEqual(model.value as? String, shortName, "The model pill shows the catalog name, not a raw ID")
    let tasksAfter = (try await fetchLabState()["windowMarks"] as? [[String: Any]] ?? [])
      .filter { $0["name"] as? String == "session_task_started" }.count
    XCTAssertEqual(tasksAfter, tasksBefore + 1, "The new draft runs .task once")
  }

  /// The five recent projects, the chosen one marked; composing folds the
  /// list down to the chosen row, still above the composer, and an empty
  /// field put down unfolds it again.
  func testRecentProjectsStayAboveTheComposer() async throws {
    for appearance in ["dark", "light"] {
      try await openNewSession(interfaceStyleArguments(appearance))
      let sessionsBefore = (try await fetchLabState()["reportSessions"] as? [String: Any])?.count ?? 0
      for name in ["Session lab", "harbor-api", "tidepool-web", "field-notes", "orbit-cli"] {
        XCTAssertTrue(row(name).exists, "\(name) is listed")
      }
      XCTAssertFalse(row("pantry").exists, "Five at most")
      XCTAssertTrue(row("Session lab").isSelected, "The newest project is chosen")
      XCTAssertTrue(app.buttons["Choose model"].exists, "The model stays in the composer")
      let header = app.descendants(matching: .any)["draft-title"]
      XCTAssertTrue(header.exists, "A quiet New Session capsule tops the draft")
      XCTAssertTrue(header.label.contains("New Session") && header.label.contains("Session lab"), header.label)
      capture("new-session-\(appearance)")

      tap(row("harbor-api"))
      try await waitUntil(timeout: 3) { self.row("harbor-api").isSelected && !self.row("Session lab").isSelected }
      try await waitUntil(timeout: 3) { header.label.contains("harbor-api") }
      try await waitUntilStill([row("harbor-api")])
      XCTAssertGreaterThan(try app.inkFraction(in: projectList.frame), 0.01, "The list is painted")
      capture("new-session-chosen-\(appearance)")

      let message = answerField(named: "Message")
      let chosen = row("harbor-api")
      tap(message)
      XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
      // XCTest still lists the faded rows; they leave VoiceOver and touches.
      try await waitUntil(timeout: 3) { !self.shown(self.row("Session lab")) && !self.shown(self.allProjects) }
      XCTAssertTrue(chosen.exists && chosen.isSelected, "The chosen project stays")
      try await waitUntilStill([chosen, message])
      XCTAssertLessThanOrEqual(chosen.frame.maxY, message.frame.minY, "Above the composer, not in it")
      XCTAssertGreaterThan(try app.inkFraction(in: chosen.frame), 0.02, "The chosen row is painted")
      message.typeText("Rename the offline banner")
      XCTAssertTrue(chosen.exists, "Typing keeps it")
      capture("new-session-composing-\(appearance)")

      // Emptied and put down, the field gives the whole list back.
      message.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 30))
      transcriptList.swipeDown()
      XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3), "A drag down puts the keyboard away")
      try await waitUntil(timeout: 3) { self.shown(self.allProjects) && self.shown(self.row("Session lab")) }
      XCTAssertTrue(row("harbor-api").isSelected)
      let state = try await fetchLabState()
      XCTAssertEqual((state["reportSessions"] as? [String: Any])?.count ?? 0, sessionsBefore, "Choosing never creates a session")
    }
  }

  /// Under Reduce Motion the list folds with a cross-fade; the rows and their labels are the same.
  func testFoldUnderReduceMotion() async throws {
    try await openNewSession(interfaceStyleArguments("dark") + ["-lab-reduce-motion", "YES"])
    XCTAssertTrue(row("Session lab").isSelected)
    tap(answerField(named: "Message"))
    try await waitUntil(timeout: 3) { !self.shown(self.allProjects) }
    XCTAssertTrue(row("Session lab").isSelected)
    capture("new-session-reduce-motion")
  }

  /// Sending from a draft holds everything still: the header's one capsule
  /// keeps its place as the draft becomes its session (New Session reads
  /// the same, the session menu fades into a kept slot), and the
  /// transcript's insets never change, so the bubble and Working don't jump.
  func testSendingFromADraftHoldsTheHeaderAndTranscriptStill() async throws {
    try await openNewSession(interfaceStyleArguments("dark") + ["-lab-motion-trace"])
    tap(row("harbor-api"))
    try await waitUntil(timeout: 3) { self.row("harbor-api").isSelected }
    let header = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["draft-title", "session-title"])).firstMatch
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Rename the offline banner")
    try await waitUntilStill([header, message])
    let start = header.frame
    let beforeSend = try await fetchLabState()
    let tasksBeforeSend = (beforeSend["windowMarks"] as? [[String: Any]] ?? [])
      .filter { $0["name"] as? String == "session_task_started" }.count
    let providerReadsBeforeSend = (beforeSend["reads"] as? [String: Any])?["/api/provider"] as? Int ?? 0
    let sent = Date()
    tap(app.buttons["Send message"])
    var moves: [String] = []
    let deadline = Date().addingTimeInterval(4)
    while Date() < deadline {
      guard header.exists else {
        moves.append("no capsule")
        try await Task.sleep(for: .milliseconds(50))
        continue
      }
      let frame = header.frame
      if abs(frame.minY - start.minY) > 0.5 || abs(frame.midX - start.midX) > 0.5
        || abs(frame.width - start.width) > 0.5 || abs(frame.height - start.height) > 0.5 {
        moves.append("\(start) → \(frame) (\(header.identifier))")
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertTrue(app.descendants(matching: .any)["session-title"].exists, "The draft became its session")
    XCTAssertEqual(moves, [], "The header capsule holds its place through Send and the session's arrival")
    // The last chunk posts within half a second of the last change.
    try await Task.sleep(for: .seconds(1))
    let state = try await fetchLabState()
    let tasksAfterSend = (state["windowMarks"] as? [[String: Any]] ?? [])
      .filter { $0["name"] as? String == "session_task_started" }.count
    let providerReadsAfterSend = (state["reads"] as? [String: Any])?["/api/provider"] as? Int ?? 0
    XCTAssertEqual(tasksAfterSend, tasksBeforeSend, "A draft becoming its created session does not re-run .task")
    XCTAssertEqual(providerReadsAfterSend, providerReadsBeforeSend, "A draft becoming its created session does not re-fetch models")
    let since = Int(sent.timeIntervalSince1970 * 1000)
    let frames = (state["windowMarks"] as? [[String: Any]] ?? [])
      .filter { $0["name"] as? String == "motion_trace" }
      .flatMap { $0["frames"] as? [[String: Any]] ?? [] }
      .filter { ($0["w"] as? Int ?? 0) >= since }
      .compactMap(MotionFrame.init)
      .sorted { ($0.wall, $0.index) < ($1.wall, $1.index) }
    XCTAssertFalse(frames.isEmpty, "The transcript's motion was traced")
    let jumps = MotionAuditDetector.findings(in: frames).filter(\.kind.isError)
    XCTAssertTrue(jumps.isEmpty, MotionAuditDetector.report(scenario: "send from a draft", frames: frames, findings: jumps))
    capture("new-session-sent-dark")
  }

  /// Choose Folder… browses the server one folder at a time (no location,
  /// nothing read ahead), and the first send creates the session there.
  func testChoosingAServerFolderStartsTheSessionThere() async throws {
    try await openNewSession(interfaceStyleArguments("dark"))
    let sessionsBefore = (try await fetchLabState()["reportSessions"] as? [String: Any])?.count ?? 0
    tap(allProjects)
    XCTAssertTrue(app.navigationBars["Project"].waitForExistence(timeout: 5))
    var state = try await fetchLabState()
    XCTAssertEqual((state["folderReads"] as? [Any])?.count, 0, "Opening the sheet reads no folders")
    tap(app.buttons["choose-folder"])
    XCTAssertTrue(app.navigationBars["home"].waitForExistence(timeout: 5))
    let path = app.descendants(matching: .any)["folder-path"]
    XCTAssertTrue(path.waitForExistence(timeout: 3))
    XCTAssertEqual(path.value as? String, "/fixture/home")
    capture("folder-home-dark")
    tap(app.buttons["code"])
    XCTAssertTrue(app.navigationBars["code"].waitForExistence(timeout: 5))
    tap(app.buttons["lantern-ios"])
    XCTAssertTrue(app.navigationBars["lantern-ios"].waitForExistence(timeout: 5))
    let select = app.buttons["Select Folder"]
    try await waitUntil(timeout: 5) { select.isEnabled }
    capture("folder-lantern-dark")
    tap(select)
    XCTAssertTrue(app.navigationBars["Project"].waitForNonExistence(timeout: 5))
    try await waitUntil(timeout: 3) { self.row("lantern-ios").isSelected }
    capture("folder-chosen-dark")

    state = try await fetchLabState()
    let reads = state["folderReads"] as? [[String: Any]] ?? []
    XCTAssertEqual(reads.map { $0["path"] as? String }, ["/fixture/home", "/fixture/home/code", "/fixture/home/code/lantern-ios"])
    XCTAssertTrue(reads.allSatisfy { $0["location"] is NSNull }, "Listings never name a location")
    XCTAssertEqual((state["reportSessions"] as? [String: Any])?.count ?? 0, sessionsBefore, "Choosing a folder creates nothing")

    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Hello from the folder")
    tap(app.buttons["Send message"])
    try await waitForLab("the session in the folder", timeout: 10) { state in
      let sessions = state["reportSessions"] as? [String: [String: Any]] ?? [:]
      return sessions.values.contains { $0["directory"] as? String == "/fixture/home/code/lantern-ios" }
    }
    try await waitUntil(timeout: 5) { !self.row("lantern-ios").exists }
    XCTAssertTrue(app.descendants(matching: .any)["session-title"].waitForExistence(timeout: 5), "The capsule becomes the title")
    XCTAssertFalse(app.descendants(matching: .any)["draft-title"].exists)
    // The list never comes back over the new session's transcript.
    for _ in 0..<10 {
      XCTAssertFalse(allProjects.exists, "The recent projects stay gone once the first send leaves")
      try await Task.sleep(for: .milliseconds(200))
    }
  }

  /// A folder the server can't list says so and offers Try Again; Cancel
  /// keeps what was typed and creates nothing.
  func testAFolderThatFailsOffersTryAgainAndCancelKeepsTheDraft() async throws {
    try await openNewSession(interfaceStyleArguments("light"))
    let sessionsBefore = (try await fetchLabState()["reportSessions"] as? [String: Any])?.count ?? 0
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Keep me")
    // Composing, the chosen row opens the sheet.
    tap(row("Session lab"))
    XCTAssertTrue(app.navigationBars["Project"].waitForExistence(timeout: 5))
    _ = try await fixture(path: "/lab/folders", body: ["fail": 1])
    tap(app.buttons["choose-folder"])
    XCTAssertTrue(text(containing: "Couldn’t Open Folder").waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["Select Folder"].isEnabled, "Nothing to select until it lists")
    capture("folder-failed-light")
    tap(app.buttons["Try Again"])
    XCTAssertTrue(app.buttons["code"].waitForExistence(timeout: 5))
    tap(app.navigationBars.buttons.element(boundBy: 0))
    XCTAssertTrue(app.navigationBars["Project"].waitForExistence(timeout: 3))
    tap(app.buttons["Cancel"])
    XCTAssertTrue(app.navigationBars["Project"].waitForNonExistence(timeout: 5))
    XCTAssertEqual(answerField(named: "Message").value as? String, "Keep me")
    XCTAssertTrue(row("Session lab").isSelected)
    let state = try await fetchLabState()
    XCTAssertEqual((state["reportSessions"] as? [String: Any])?.count ?? 0, sessionsBefore)
  }
}
