import UIKit
import XCTest

/// The keyboard across the drawer, against `scripts/gauntlet-fixture.py`:
/// switching to another session leaves it down until the composer is
/// tapped; closing the drawer back onto the same session gives it back.
@MainActor
final class DrawerKeyboardTests: GauntletUITestCase {
  override var serverURL: String {
    "http://127.0.0.1:" + (ProcessInfo.processInfo.environment["GAUNTLET_PORT"] ?? "4120")
  }
  override var additionalLaunchArguments: [String] {
    interfaceStyleArguments(ProcessInfo.processInfo.environment["DRAWER_KEYBOARD_APPEARANCE"] ?? "dark")
      + (reducesMotion ? ["-lab-reduce-motion", "YES"] : [])
  }
  private var reducesMotion = false

  private var keyboard: XCUIElement { app.keyboards.firstMatch }
  private var title: XCUIElement { app.descendants(matching: .any)["session-title"] }

  /// The card's left edge, dragged most of the way across: the drawer opens
  /// under the finger, as a reader swipes it.
  private func swipeDrawerOpen() async throws {
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.4))
    start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.42)), withVelocity: .default, thenHoldForDuration: 0)
    try await waitUntil(timeout: 5) { self.drawerRow(self.id(2)).isHittable }
  }

  private func focusComposer() async throws {
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 10))
    tap(message)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "The composer takes the keyboard")
    try await Task.sleep(for: .milliseconds(900))
  }

  /// The real keys slide with the card (OC-244): mid-drag they're shifted
  /// right as far as the card is, and resting open they sit beside the
  /// drawer, under the card's edge, clear of its controls.
  func testTheKeysSlideWithTheCard() async throws {
    try await connect(mode: "scenario", waitFor: "Investigate slow startup")
    tap(drawerRow(id(1)))
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(800))
    try await focusComposer()
    let keys = keyboard.frame
    let before = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)

    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.4))
    let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.41))
    let during = try await screenshot(after: .milliseconds(1_100)) {
      start.press(forDuration: 0.05, thenDragTo: middle, withVelocity: 160, thenHoldForDuration: 1.2)
    }
    attach(during, "mid-drag-keys")
    let moving = try keysShift(from: before, to: during, keys: keys)
    XCTAssertGreaterThan(moving.shift, 60, "Mid-drag, the keys move with the card")
    XCTAssertLessThan(moving.difference, 0.3, "Mid-drag, the keys are the same keys, shifted (difference \(moving.difference))")
    try assertOneCard(during, before: before, cardEdge: moving.shift, keys: keys, "Mid-drag")

    // Released past halfway it rests open, and the keys rest beside it.
    try await waitUntil(timeout: 5) { self.drawerRow(self.id(2)).isHittable }
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertTrue(keyboard.exists, "The keys stay up beside the open drawer")
    let card = app.buttons["Close session list"].frame.minX
    let open = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
    attach(open, "open-keys")
    let resting = try keysShift(from: before, to: open, keys: keys)
    XCTAssertEqual(resting.shift, card, accuracy: 3, "Resting open, the keys start at the card's edge")
    XCTAssertLessThan(resting.difference, 0.3)
    try assertOneCard(open, before: before, cardEdge: card, keys: keys, "Resting open")

    // Frame by frame as the screen shows it, the card's edge above the
    // keyboard and the keyboard's below should be one edge. The keyboard's
    // window doesn't always reach the screen in the same frame as the card
    // (a step of one frame's travel while it moves, in some frames and not
    // others), so the seams are recorded as an expected failure until that's
    // resolved; the test still fails if none is caught mid-move.
    let closing = try await seams(keys: keys) {
      self.point(0.95, 0.3).press(forDuration: 0.02, thenDragTo: self.point(0.25, 0.32), withVelocity: 180, thenHoldForDuration: 0)
    }
    expectOneEdge(closing, "Closing")
    XCTAssertTrue(keyboard.waitForExistence(timeout: 3))
    try await Task.sleep(for: .milliseconds(800))

    let back = try keysShift(from: before, to: XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage), keys: keys)
    XCTAssertEqual(back.shift, 0, accuracy: 2, "Closed, the keys are back in place")

    // Opening by a drag.
    let opening = try await seams(keys: keys) {
      self.point(0.06, 0.4).press(forDuration: 0.02, thenDragTo: self.point(0.86, 0.42), withVelocity: 180, thenHoldForDuration: 0)
    }
    XCTAssertGreaterThanOrEqual(opening.count + closing.count, 2, "The screen was caught mid-move: \(opening) \(closing)")
    expectOneEdge(opening, "Opening")
    try await waitUntil(timeout: 5) { self.drawerRow(self.id(2)).isHittable }
    app.buttons["Close session list"].tap()
    XCTAssertTrue(keyboard.waitForExistence(timeout: 3))
    try await Task.sleep(for: .milliseconds(800))

    // The keys beside the open drawer leave its controls to it. (Accessibility
    // still reports the keyboard where it was, so tap where New Session is.)
    button("Open sessions").tap()
    try await waitUntil(timeout: 5) { self.drawerRow(self.id(2)).isHittable }
    try await Task.sleep(for: .milliseconds(600))
    let newSession = app.buttons["New Session"]
    XCTAssertTrue(newSession.exists)
    newSession.tapDrawn()
    try await waitUntil(timeout: 5) { !self.app.buttons["Close session list"].exists }
    try await Task.sleep(for: .milliseconds(1_000))
    XCTAssertFalse(keyboard.exists, "A new session opens with the keyboard down")
  }

  private func attach(_ image: CGImage, _ name: String) {
    let attachment = XCTAttachment(image: UIImage(cgImage: image))
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  /// How far right the keys moved between two screenshots: the shift (in
  /// points) at which a band across the top rows of keys matches best, and
  /// how far apart they are there: the mean difference of their luminance,
  /// each side normalized, so the keys still match under the card's dim.
  private func keysShift(from first: CGImage, to second: CGImage, keys: CGRect) throws -> (shift: CGFloat, difference: Double) {
    let band = CGRect(x: keys.minX, y: keys.minY + keys.height * 0.18, width: keys.width, height: keys.height * 0.3).integral
    let width = Int(band.width), height = Int(band.height)
    let a = try luminance(first, in: band), b = try luminance(second, in: band)
    var best = (shift: CGFloat(0), difference: Double.infinity)
    for shift in 0...(width - 60) {
      let columns = width - shift
      var left: [Double] = [], right: [Double] = []
      left.reserveCapacity(columns * height)
      right.reserveCapacity(columns * height)
      for row in 0..<height {
        for column in 0..<columns {
          left.append(a[row * width + column])
          right.append(b[row * width + column + shift])
        }
      }
      let difference = zip(normalized(left), normalized(right)).reduce(0) { $0 + abs($1.0 - $1.1) } / Double(left.count)
      if difference < best.difference { best = (CGFloat(shift), difference) }
    }
    return best
  }

  private func normalized(_ values: [Double]) -> [Double] {
    let mean = values.reduce(0, +) / Double(values.count)
    let deviation = max(spread(values), 1e-6)
    return values.map { ($0 - mean) / deviation }
  }

  /// The standard deviation of `values`: how much contrast a region has.
  private func spread(_ values: [Double]) -> Double {
    let mean = values.reduce(0, +) / Double(values.count)
    return (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)).squareRoot()
  }

  /// Luminance (0–255) of `rect` (points), one value per point.
  private func luminance(_ image: CGImage, in rect: CGRect, resolution: CGFloat = 1) throws -> [Double] {
    let rect = rect.integral
    let width = Int(rect.width * resolution), height = Int(max(1, rect.height * resolution))
    let scale = CGFloat(image.width) / app.frame.width
    let crop = try XCTUnwrap(image.cropping(to: CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral))
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    bytes.withUnsafeMutableBytes { buffer in
      CGContext(
        data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      )?.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return stride(from: 0, to: bytes.count, by: 4).map {
      0.2126 * Double(bytes[$0]) + 0.7152 * Double(bytes[$0 + 1]) + 0.0722 * Double(bytes[$0 + 2])
    }
  }

  private func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
  }

  /// The card's left edge on row `y` (points): where the black drawer gives
  /// way to the card's dimmed grey, scanning in from the right.
  private func leftEdge(_ image: CGImage, y: CGFloat) throws -> CGFloat? {
    let scale = CGFloat(image.width) / app.frame.width
    let row = Array(try luminance(image, in: CGRect(x: 0, y: y, width: app.frame.width, height: 1), resolution: scale)
      .prefix(Int(app.frame.width * scale)))
    // The last run of drawer black before the card, left of the keys.
    var x = row.count - 1
    while x > 0, row[x] > 6 { x -= 1 }
    guard x < row.count - 1, row[(x + 1)...].prefix(6).allSatisfy({ $0 > 10 }) else { return nil }
    return CGFloat(x + 1) / scale
  }

  private func scheduledScreenshot(_ name: String) async throws -> CGImage? {
    var components = try XCTUnwrap(URLComponents(string: serverURL))
    components.path = "/lab/screenshot"
    components.queryItems = [URLQueryItem(name: "name", value: name)]
    let url = try XCTUnwrap(components.url)
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline {
      let object = try JSONSerialization.jsonObject(with: try await URLSession.shared.data(from: url).0) as? [String: Any]
      if object?["ready"] as? Bool == true {
        return (object?["png"] as? String).flatMap { Data(base64Encoded: $0) }.flatMap { UIImage(data: $0)?.cgImage }
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    return nil
  }

  private func expectOneEdge(_ seams: [(above: CGFloat, below: CGFloat)], _ what: String) {
    let steps = seams.map { String(format: "%.1f/%.1f", $0.above, $0.below) }
    XCTContext.runActivity(named: "\(what) seams (card above / keyboard below, pt): \(steps)") { _ in }
    XCTExpectFailure("The keyboard's window can reach the screen a frame apart from the card while it moves", options: .nonStrict()) {
      for seam in seams {
        XCTAssertEqual(seam.above, seam.below, accuracy: 1.5, "\(what), the keyboard's edge stepped from the card's: \(steps)")
      }
    }
  }

  /// Screenshots every 100 ms while `gesture` runs: where the card's left
  /// edge lies high on the card and where the keyboard's lies below it, for
  /// each one caught with the card a third of the way open or more.
  private func seams(keys: CGRect, during gesture: () -> Void) async throws -> [(above: CGFloat, below: CGFloat)] {
    let udid = try XCTUnwrap(ProcessInfo.processInfo.environment["SIMULATOR_UDID"])
    let names = (0..<16).map { "seam-\($0)-\(UUID().uuidString)" }
    for (index, name) in names.enumerated() {
      _ = try await fixture(path: "/lab/screenshot", body: ["udid": udid, "name": name, "delayMs": 100 + index * 100])
    }
    gesture()
    var seams: [(above: CGFloat, below: CGFloat)] = []
    for name in names {
      guard let shot = try await scheduledScreenshot(name) else { continue }
      // High on the card, clear of the drawer's rows and the card's corner.
      guard let above = try leftEdge(shot, y: 125), let below = try leftEdge(shot, y: keys.minY + 70),
            above > 110, below > 110, below < app.frame.width - 20 else { continue }
      seams.append((above, below))
    }
    return seams
  }

  /// The card and its keys read as one card (OC-244 I-114): past the
  /// card's rounded bottom-left corner the drawer shows, not the keyboard's
  /// square corner, and the keys are dimmed as much as the card's own
  /// content, with no seam where the keyboard begins.
  private func assertOneCard(
    _ shot: CGImage, before: CGImage, cardEdge: CGFloat, keys: CGRect, _ what: String,
    file: StaticString = #filePath, line: UInt = #line
  ) throws {
    let height = app.frame.height
    // 10 pt in and 2 pt up lies outside a corner of any phone's radius,
    // and inside the keyboard's backdrop.
    let corner = try luminance(shot, in: CGRect(x: cardEdge + 8, y: height - 3, width: 4, height: 2))
    let drawer = try luminance(shot, in: CGRect(x: cardEdge - 14, y: height - 3, width: 4, height: 2))
    let gap = abs(corner.reduce(0, +) / Double(corner.count) - drawer.reduce(0, +) / Double(drawer.count))
    XCTAssertLessThan(gap, 8, "\(what): the keyboard shows past the card's rounded corner (luminance off by \(gap))", file: file, line: line)

    // Dimmed the same: a blend scales a region's contrast by the same factor
    // wherever it lies, so the keys' contrast falls as the card's does.
    let keysBand = CGRect(x: keys.minX + 4, y: keys.minY + keys.height * 0.18, width: min(120, keys.width - cardEdge - 8), height: keys.height * 0.3)
    let cardBand = CGRect(x: 4, y: height * 0.2, width: min(120, keys.width - cardEdge - 8), height: height * 0.4)
    func contrast(_ image: CGImage, _ rect: CGRect, shifted: CGFloat) throws -> Double {
      try spread(luminance(image, in: rect.offsetBy(dx: shifted, dy: 0)))
    }
    let keysRatio = try contrast(shot, keysBand, shifted: cardEdge) / contrast(before, keysBand, shifted: 0)
    let cardRatio = try contrast(shot, cardBand, shifted: cardEdge) / contrast(before, cardBand, shifted: 0)
    XCTAssertEqual(keysRatio, cardRatio, accuracy: 0.12, "\(what): the keys are dimmed \(keysRatio), the card \(cardRatio)", file: file, line: line)
  }

  /// A host-side screenshot `delay` into `gesture` (XCUITest blocks until
  /// the finger lifts).
  private func screenshot(after delay: Duration, during gesture: () -> Void) async throws -> CGImage {
    let udid = try XCTUnwrap(ProcessInfo.processInfo.environment["SIMULATOR_UDID"], "Mid-gesture captures need the simulator")
    let name = "keys-\(UUID().uuidString)"
    _ = try await fixture(path: "/lab/screenshot", body: ["udid": udid, "name": name, "delayMs": Int(delay / .milliseconds(1))])
    gesture()
    var components = try XCTUnwrap(URLComponents(string: serverURL))
    components.path = "/lab/screenshot"
    components.queryItems = [URLQueryItem(name: "name", value: name)]
    let url = try XCTUnwrap(components.url)
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline {
      let object = try JSONSerialization.jsonObject(with: try await URLSession.shared.data(from: url).0) as? [String: Any]
      if object?["ready"] as? Bool == true {
        let png = try XCTUnwrap((object?["png"] as? String).flatMap { Data(base64Encoded: $0) }, "\(object?["error"] ?? "No screenshot")")
        return try XCTUnwrap(UIImage(data: png)?.cgImage)
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    throw XCTSkip("The fixture never took the screenshot")
  }

  /// OC-342: Settings, pushed over a drawer swiped open while the composer
  /// had the keyboard, never shows the keyboard, and back on the drawer it
  /// stays down until the composer is tapped. Both a slow drag and a flick.
  func testSettingsOverTheSwipedOpenDrawerHidesTheKeyboard() async throws {
    try await connect(mode: "scenario", waitFor: "Investigate slow startup")
    tap(drawerRow(id(1)))
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(800))

    for flick in [false, true] {
      let what = flick ? "Flicked open" : "Dragged open"
      try await focusComposer()
      try await markSyncPoint()
      let start = point(0.06, 0.4), end = point(flick ? 0.5 : 0.85, 0.42)
      start.press(forDuration: 0.05, thenDragTo: end, withVelocity: flick ? .fast : 220, thenHoldForDuration: 0)
      try await waitUntil(timeout: 5) { self.drawerRow(self.id(2)).isHittable }
      try await Task.sleep(for: .milliseconds(700))

      try await markSyncPoint()
      // Accessibility still reports the keys where the system put them, over
      // the drawer's controls, so tap where Settings is.
      let settings = app.buttons["Settings"]
      XCTAssertTrue(settings.exists)
      settings.tapDrawn()
      XCTAssertTrue(app.buttons["Back"].waitForExistence(timeout: 5), "Settings opens")
      try await Task.sleep(for: .milliseconds(1_200))
      capture("settings-keyboard-\(flick ? "flick" : "drag")")
      if !LabCompare.isRecording {
        XCTAssertEqual(app.keyboards.count, 0, "\(what), Settings shows no keyboard")
      }

      try await markSyncPoint()
      tap(app.buttons["Back"])
      try await waitUntil(timeout: 5) { self.drawerRow(self.id(2)).isHittable }
      try await Task.sleep(for: .milliseconds(800))
      if !LabCompare.isRecording {
        XCTAssertEqual(app.keyboards.count, 0, "\(what), back on the drawer the keyboard stays down")
      }
      tap(app.buttons["Close session list"])
      try await Task.sleep(for: .milliseconds(1_000))
      if !LabCompare.isRecording {
        XCTAssertEqual(app.keyboards.count, 0, "\(what), after Settings the keyboard waits for the composer")
      }
    }
    try await markSyncEnd()
  }

  func testSwitchingSessionsFromTheDrawerLeavesTheKeyboardDown() async throws {
    try await switchingSessionsLeavesTheKeyboardDown()
  }

  /// Under Reduce Motion the drawer opens and closes without its spring,
  /// and an uncached session's card arrives after the drawer has closed.
  func testSwitchingSessionsUnderReduceMotionLeavesTheKeyboardDown() async throws {
    reducesMotion = true
    try await switchingSessionsLeavesTheKeyboardDown()
  }

  private func switchingSessionsLeavesTheKeyboardDown() async throws {
    try await connect(mode: "scenario", waitFor: "Investigate slow startup")
    tap(drawerRow(id(1)))
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(800))

    // Back to the same session: the keyboard comes back, as it always has.
    try await focusComposer()
    let keys = keyboard.frame
    let before = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
    try await swipeDrawerOpen()
    try await Task.sleep(for: .milliseconds(700))
    XCTAssertTrue(keyboard.exists, "The keys stay up beside the open drawer")
    tap(app.buttons["Close session list"])
    XCTAssertTrue(keyboard.waitForExistence(timeout: 3), "Closing onto the same session gives it back")
    try await Task.sleep(for: .milliseconds(900))

    // To another session: it stays down until the composer is tapped.
    try await swipeDrawerOpen()
    try await Task.sleep(for: .milliseconds(700))
    tap(drawerRow(id(2)))
    try await waitUntil(timeout: 5) { self.title.label.contains(Self.gauntletTitles[1]) }
    try await Task.sleep(for: .milliseconds(1_500))
    XCTAssertFalse(keyboard.exists, "Another session opens with the keyboard down")
    capture("switch-keyboard-down\(reducesMotion ? "-reduced-motion" : "")")
    try await focusComposer()
    let shown = try keysShift(from: before, to: XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage), keys: keys)
    XCTAssertEqual(shown.shift, 0, accuracy: 2, "The next keyboard comes up in its place, not beside the drawer")
  }
}
