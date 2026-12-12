import Foundation
import XCTest

/// Drag from Transcript (OC-407): verifies dragging a code block and a tool
/// image out of the transcript into the composer.
@MainActor
final class TranscriptDragLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_MARKS_URL"] = serverURL + "/lab/mark"
    return environment
  }

  private func startLab(
    _ checkpoint: String,
    launchArguments: [String] = [],
    environment: [String: String]? = nil
  ) async throws {
    try await start(
      mode: checkpoint,
      expectsReview: false,
      sessionTitle: "Session rendering lab",
      launchArguments: launchArguments,
      environment: environment
    )
  }

  private func dragBeginCount() async throws -> Int {
    let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
    let marks = state?["windowMarks"] as? [[String: Any]] ?? []
    return marks.filter { $0["name"] as? String == "transcript_drag_begin" }.count
  }

  func testDragCodeBlockAndImageIntoComposer() async throws {
    try await startLab(
      "markdown",
      launchArguments: interfaceStyleArguments("dark") + ["-lab-drag-trace"]
    )

    let codeBlock = text(containing: "SessionSummary")
    XCTAssertTrue(codeBlock.waitForExistence(timeout: 15), "Markdown code block should render")
    try await waitUntilStill([codeBlock])

    let composer = app.descendants(matching: .any)["session-composer"]
    XCTAssertTrue(composer.waitForExistence(timeout: 10), "Session composer should exist")
    if LabCompare.isRecording { try await markSyncPoint(.now) }

    // 1. Immediate vertical scroll over a draggable code block must not start a drag.
    let initialDrags = try await dragBeginCount()
    let scrollStart = codeBlock.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    scrollStart.press(
      forDuration: 0.05,
      thenDragTo: scrollStart.withOffset(CGVector(dx: 0, dy: -60)),
      withVelocity: .default,
      thenHoldForDuration: 0
    )
    try await Task.sleep(for: .milliseconds(300))
    let dragsAfterScroll = try await dragBeginCount()
    XCTAssertEqual(dragsAfterScroll, initialDrags, "Immediate scroll must not trigger a drag")

    // 2. A hold on code selects it, like any reply text, and lifts nothing;
    // a hold on the selected code lifts the block and drags it into the composer.
    // On the word SessionSummary, in the first line.
    let codeStart = codeBlock.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 110, dy: 12))
    let composerTarget = composer.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
    let dragsBeforeHold = try await dragBeginCount()
    codeStart.press(forDuration: 1.0)
    let copyItem = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Copy")).firstMatch
    XCTAssertTrue(copyItem.waitForExistence(timeout: 4), "A hold on code selects it and shows the menu")
    let dragsAfterHold = try await dragBeginCount()
    XCTAssertEqual(dragsAfterHold, dragsBeforeHold, "A hold that selects code lifts nothing")
    codeStart.press(forDuration: 0.7, thenDragTo: composerTarget, withVelocity: .default, thenHoldForDuration: 0.25)

    let messageField = answerField(named: "Message")
    XCTAssertTrue(messageField.waitForExistence(timeout: 5))
    let populated = NSPredicate(format: "value CONTAINS %@", "SessionSummary")
    let textArrived = XCTNSPredicateExpectation(predicate: populated, object: messageField)
    XCTAssertEqual(XCTWaiter.wait(for: [textArrived], timeout: 8), .completed, "Dragged code block should populate composer draft")

    // 3. Switch the live fixture to a tool image; verify tapping still opens the media viewer.
    _ = try await fixture(path: "/lab/select", body: ["checkpoint": "tool-image"])
    let imageTile = app.buttons["Open tool image 1 of 1"]
    XCTAssertTrue(imageTile.waitForExistence(timeout: 15), "Tool image tile should appear")
    try await waitUntilStill([imageTile])

    tap(imageTile)
    let closeImage = app.buttons["Close"]
    let viewerImage = app.images["Tool image 1 of 1"]
    XCTAssertTrue(viewerImage.waitForExistence(timeout: 5), "Tapping a draggable image tile must still open the media viewer")
    viewerImage.tap()
    try await waitUntil(timeout: 3) { closeImage.isHittable }
    closeImage.tap()
    try await waitUntil(timeout: 5) { !closeImage.exists }
    try await waitUntilStill([imageTile])

    // 4. Long-press and drag the tool image into the composer.
    let imageStart = imageTile.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    imageStart.press(forDuration: 0.7, thenDragTo: composerTarget, withVelocity: .default, thenHoldForDuration: 0.25)

    let pendingAttachment = app.descendants(matching: .any)["pending-attachment-0"]
    XCTAssertTrue(
      pendingAttachment.waitForExistence(timeout: 10),
      "Dragging a transcript image into the composer should attach it"
    )
    try await Task.sleep(for: .seconds(0.8))
    let secondAttachment = app.descendants(matching: .any)["pending-attachment-1"]
    XCTAssertFalse(
      secondAttachment.exists,
      "Dragging a single transcript image into the composer must attach it only once"
    )
    if LabCompare.isRecording { try await markSyncEnd() }
    app.terminate()
  }
}
