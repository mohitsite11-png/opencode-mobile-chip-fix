import XCTest

/// Math typeset natively and Mermaid diagrams drawn in replies, in light
/// and dark: pixels prove each paints, and a diagram opens full screen.
@MainActor
final class MathDiagramLabTests: SessionLabUITestCase {
  private func startLab(_ appearance: String) async throws {
    try await start(
      mode: "math-diagrams", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(appearance)
    )
  }

  private func diagram(_ type: String) -> XCUIElement {
    app.descendants(matching: .any)
      .matching(NSPredicate(format: "identifier == 'mermaid-diagram' AND value == %@", type)).firstMatch
  }

  private var displayMath: XCUIElement { app.descendants(matching: .any)["math-display"] }
  private var inlineMath: XCUIElement { app.staticTexts["inline-math"] }

  /// Scrolls the transcript until `element` is fully on screen above the composer.
  private func bringOnScreen(_ element: XCUIElement) async throws {
    let composer = app.descendants(matching: .any)["session-composer"]
    for _ in 0..<10 {
      if element.exists, element.frame.minY > 110, element.frame.maxY < composer.frame.minY - 8 { break }
      let up = !element.exists || element.frame.midY < app.frame.midY
      let start = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.35 : 0.65))
      start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: up ? 220 : -220)), withVelocity: 400, thenHoldForDuration: 0.3)
    }
    try await waitUntilStill([element])
  }

  private func assertPaints(_ element: XCUIElement, _ name: String, minimum: Double) throws {
    let ink = try app.inkFraction(in: element.frame.insetBy(dx: 18, dy: 6))
    XCTAssertGreaterThan(ink, minimum, "\(name) paints (ink \(ink))")
  }

  /// Screenshots of the reply alone, so the same capture runs against any
  /// build (the renderer before and after).
  func testMathAndDiagramsCapture() async throws {
    for appearance in ["light", "dark"] {
      try await startLab(appearance)
      let heading = text(containing: "Math and diagrams")
      if !heading.waitForExistence(timeout: 10) { transcriptList.swipeDown(velocity: .slow) }
      XCTAssertTrue(heading.waitForExistence(timeout: 10))
      try await bringOnScreen(heading)
      capture("math-diagrams-\(appearance)-top")
      transcriptList.swipeUp(velocity: .slow)
      try await Task.sleep(for: .seconds(2))
      capture("math-diagrams-\(appearance)-diagrams")
      transcriptList.swipeUp(velocity: .slow)
      try await Task.sleep(for: .seconds(2))
      capture("math-diagrams-\(appearance)-end")
    }
  }

  func testMathAndDiagramsPaintAndOpenTheViewer() async throws {
    for appearance in ["light", "dark"] {
      try await startLab(appearance)

      XCTAssertTrue(inlineMath.waitForExistence(timeout: 10), "Inline math is typeset")
      XCTAssertTrue(inlineMath.label.contains(#"A = \pi r^2"#), inlineMath.label)
      XCTAssertTrue(text(containing: "Lunch was $5 and coffee $10").exists, "Currency stays text")
      try await bringOnScreen(inlineMath)
      try assertPaints(inlineMath, "Inline math (\(appearance))", minimum: 0.02)

      XCTAssertTrue(displayMath.waitForExistence(timeout: 5), "Display math is typeset, not shown as source")
      try await bringOnScreen(displayMath)
      try assertPaints(displayMath, "Display math (\(appearance))", minimum: 0.01)
      capture("math-\(appearance)")

      for type in ["Flowchart", "Sequence diagram"] {
        let card = diagram(type)
        if !card.waitForExistence(timeout: 20) {
          XCTFail("The \(type) never rendered: \(app.descendants(matching: .any).matching(identifier: "mermaid-diagram").allElementsBoundByIndex.map { $0.value as? String ?? "" })")
          return
        }
        try await bringOnScreen(card)
        try await Task.sleep(for: .milliseconds(500))
        try assertPaints(card, "\(type) (\(appearance))", minimum: 0.01)
        capture("diagram-\(type)-\(appearance)")
      }

      // A tap opens the diagram full screen, sharp enough to zoom into.
      let flowchart = diagram("Flowchart")
      try await bringOnScreen(flowchart)
      flowchart.tap()
      // The viewer opens on the image alone; a tap shows its controls.
      let close = app.buttons["Close"]
      let image = app.images["Diagram, Flowchart"]
      XCTAssertTrue(image.waitForExistence(timeout: 8), "The diagram opens in the viewer")
      try await waitUntilStill([image])
      try assertPaints(image, "Full-screen diagram (\(appearance))", minimum: 0.005)
      capture("diagram-viewer-\(appearance)")
      image.tap()
      try await waitUntil(timeout: 3) { close.isHittable }
      close.tap()
      try await waitUntil(timeout: 5) { !close.exists }

      // Holding it offers its source.
      try await bringOnScreen(flowchart)
      flowchart.press(forDuration: 1.2)
      let viewSource = app.buttons["View Source"]
      XCTAssertTrue(viewSource.waitForExistence(timeout: 5))
      viewSource.tap()
      let source = app.descendants(matching: .any)["mermaid-source"]
      XCTAssertTrue(source.waitForExistence(timeout: 5), "View Source shows the Mermaid code")
      XCTAssertTrue(text(containing: "flowchart TD").waitForExistence(timeout: 3))
      capture("diagram-source-\(appearance)")
      tap(app.buttons["Done"])
      try await waitUntil(timeout: 5) { !source.exists }
    }
  }
}
