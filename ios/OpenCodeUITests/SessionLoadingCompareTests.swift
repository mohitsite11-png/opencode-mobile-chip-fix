import XCTest

@MainActor
final class SessionLoadingCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  override var launchEnvironment: [String: String] {
    var env = super.launchEnvironment
    env["OPENCODE_LAB_EXPERIMENTS"] = "mark-loading" // The before build's shipped loader.
    env["OPENCODE_LAB_MARKS_URL"] = serverURL + "/lab/mark"
    env["OPENCODE_LAB_DISABLE_TRANSCRIPT_DISK_CACHE"] = "1"
    env["OPENCODE_LAB_LAST_SESSION_ID"] = "ses_approval_root"
    return env
  }

  /// A cold 2.5 s read (long enough to show the pulse), then an immediate cached return
  /// and a cold 500 ms read.
  func testDelayedFadeAndCachedSwitch() async throws {
    addTeardownBlock { @MainActor in
      _ = try? await self.fixture(path: "/lab/latency", body: ["ms": 0])
    }
    try await start(mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: ["-lab-mark-handoff-trace"])
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    // Fifth in the list is outside Home's three-session speculative hot set.
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 6])
    try await openDrawer()
    let cold = drawerRow("ses_lab_other_5")
    XCTAssertTrue(cold.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/latency", body: ["ms": 2500])
    try await markSyncPoint()
    tap(cold)
    try await Task.sleep(for: .seconds(4))
    XCTAssertTrue(text(containing: "The reset handler").waitForExistence(timeout: 10))

    _ = try await fixture(path: "/lab/latency", body: ["ms": 0])
    try await markSyncPoint()
    try await openDrawer()
    let root = drawerRow("ses_approval_root")
    XCTAssertTrue(root.waitForExistence(timeout: 5))
    try await markSyncPoint()
    tap(root)
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint()
    try await openDrawer()
    XCTAssertTrue(cold.waitForExistence(timeout: 5))
    _ = try await fixture(path: "/lab/latency", body: ["ms": 500])
    try await markSyncPoint()
    tap(cold)
    try await Task.sleep(for: .seconds(1.5))
    XCTAssertTrue(text(containing: "The reset handler").exists)
    try await markSyncEnd()
    let trace = app.descendants(matching: .any)["mark-handoff-trace"]
    print("[simple-loading] \(LabCompare.side ?? "-"): \(trace.value as? String ?? "no trace")")
  }
}
