import ObjectiveC
import XCTest

/// The composer's resting ↔ focused morph (OC-520): one row `+ Message 🎙 ⏹`
/// at rest, the field over `+ model 🎙 ⏹` with the keyboard up. Every control
/// rides one layout from its resting place to its focused one with the
/// keyboard: tapping in, swiping down and up, a drag on the transcript that
/// carries the keys part-way and back, quick toggles, the drawer, with an
/// attachment, Add Photos handing the keys back, and under Reduce Motion. `-lab-focus-trace` counts each
/// control's one-frame jumps per moment (`ComposerFocusTrace`); every count
/// is zero. Run under `scripts/lab-compare.sh` it records instead of asserting.
@MainActor
final class ComposerFocusLabTests: SessionLabUITestCase {
  private var message: XCUIElement { answerField(named: "Message") }
  private var keyboard: XCUIElement { app.keyboards.firstMatch }
  private var composer: XCUIElement { app.descendants(matching: .any)["session-composer"] }

  private func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
  }

  private func mark(_ segment: String) {
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("ai.opencode.lab.focus.\(segment)" as CFString), nil, nil, true
    )
  }

  private func startLab(
    reduceMotion: Bool = false, arguments extra: [String] = [], environment: [String: String]? = nil
  ) async throws {
    let arguments = interfaceStyleArguments(LabCompare.appearance ?? "dark") + ["-lab-focus-trace"]
      + (reduceMotion ? ["-lab-reduce-motion", "YES"] : []) + extra
    // A running session: Stop holds Send's place and the mic sits beside it.
    try await start(
      mode: "tool-running", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: arguments, environment: environment
    )
    XCTAssertTrue(message.waitForExistence(timeout: 10))
    try await waitUntilStill([composer])
    // Warm the keyboard once so its first show isn't a cold one.
    tap(message)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(700))
    swipeComposer(dy: 110)
    try await Task.sleep(for: .milliseconds(900))
  }

  private func swipeComposer(dy: CGFloat) {
    let rect = composer.frame
    let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: rect.midX, dy: rect.minY + 18))
    start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)), withVelocity: .fast, thenHoldForDuration: 0)
  }

  /// `composer-focus-trace`: `segment.role` → jumps.
  private func jumps() async throws -> [String: Int] {
    mark("dump")
    try await Task.sleep(for: .milliseconds(400))
    // A recorded side may be a build without the trace (lab-compare's before).
    if LabCompare.isRecording { return [:] }
    let element = app.descendants(matching: .any)["composer-focus-trace"]
    XCTAssertTrue(element.waitForExistence(timeout: 3))
    let value = element.value as? String ?? ""
    print("FOCUSTRACE \(value)")
    return Dictionary(value.split(separator: " ").compactMap { pair in
      let parts = pair.split(separator: "=", maxSplits: 1)
      guard parts.count == 2, let count = Int(parts[1].split(separator: "/").first ?? "") else { return nil }
      return (String(parts[0]), count)
    }, uniquingKeysWith: { $1 })
  }

  private func assertNoJumps(_ jumps: [String: Int], file: StaticString = #filePath, line: UInt = #line) {
    guard !LabCompare.isRecording else { return }
    XCTAssertFalse(jumps.isEmpty, "The trace saw the composer", file: file, line: line)
    // `rest` is the launch and the keyboard's warm-up, before any moment.
    for (key, count) in jumps.sorted(by: { $0.key < $1.key }) where count > 0 && !key.hasPrefix("rest.") {
      XCTFail("\(key) jumped \(count) time(s)", file: file, line: line)
    }
  }

  func testComposerMorphsWithTheKeyboard() async throws {
    try await startLab()

    mark("focus")
    try await markSyncPoint(.now)
    tap(message)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(900))

    mark("swipe-down")
    try await markSyncPoint(.now)
    swipeComposer(dy: 110)
    try await Task.sleep(for: .milliseconds(900))

    mark("swipe-up")
    try await markSyncPoint(.now)
    swipeComposer(dy: -70)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(900))

    // The transcript dismisses the keys interactively: down into the keys,
    // back up while still held, down again and released.
    let top = keyboard.frame.minY / app.frame.height
    mark("drag")
    try await markSyncPoint(.now)
    TouchPath.drag(through: [
      (point(0.5, 0.45), 0),
      (point(0.5, top - 0.03), 0.8),
      (point(0.5, top + 0.08), 1.8),
      (point(0.5, top + 0.08), 2.1),
      (point(0.5, top + 0.02), 2.5),
      (point(0.5, top + 0.16), 3.1),
      (point(0.5, top + 0.06), 3.6),
    ])
    try await Task.sleep(for: .milliseconds(900))
    mark("drag-release")
    try await markSyncPoint(.now)
    TouchPath.drag(through: [
      (point(0.5, 0.45), 0),
      (point(0.5, top + 0.02), 0.3),
      (point(0.5, top + 0.2), 0.7),
      (point(0.5, 0.97), 0.85),
    ])
    try await Task.sleep(for: .milliseconds(1100))

    // Quick toggles, each interrupting the last.
    mark("toggle")
    try await markSyncPoint(.now)
    for _ in 0..<3 {
      swipeComposer(dy: -70)
      try await Task.sleep(for: .milliseconds(140))
      swipeComposer(dy: 110)
      try await Task.sleep(for: .milliseconds(140))
    }
    try await Task.sleep(for: .milliseconds(900))
    // The drawer covers lab-compare's sync marker: recordings end here.
    if LabCompare.isRecording {
      try await markSyncEnd()
      _ = try await jumps()
      return
    }

    // The drawer opens over a focused composer and closes again.
    tap(message)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(800))
    mark("drawer-open")
    try await markSyncPoint(.now)
    point(0.02, 0.42).press(forDuration: 0.05, thenDragTo: point(0.86, 0.42), withVelocity: 300, thenHoldForDuration: 0.2)
    try await waitUntil(timeout: 5) { self.firstDrawerRow.isHittable }
    try await Task.sleep(for: .milliseconds(900))
    mark("drawer-close")
    try await markSyncPoint(.now)
    app.buttons["Close session list"].tap()
    try await Task.sleep(for: .milliseconds(1200))
    try await markSyncEnd()

    assertNoJumps(try await jumps())
  }

  /// With an attachment the composer keeps its two rows; only the keyboard moves.
  func testComposerWithAnAttachmentFollowsTheKeyboard() async throws {
    try await startLab(arguments: ["-lab-pasteboard-image"])
    tap(message)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    tap(app.buttons["attachment-menu-button"])
    let paste = app.buttons["Paste"]
    XCTAssertTrue(paste.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    tap(paste)
    XCTAssertTrue(app.descendants(matching: .any)["pending-attachment-0"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(900))
    if !keyboard.exists {
      tap(message)
      try await Task.sleep(for: .milliseconds(900))
    }
    mark("attach-dismiss")
    swipeComposer(dy: 110)
    try await Task.sleep(for: .milliseconds(900))
    mark("attach-focus")
    tap(message)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(900))
    assertNoJumps(try await jumps())
  }

  /// Adding photos from the + menu's sheet with the keyboard up: the composer
  /// keeps its two rows and the controls stay where they are.
  func testComposerHoldsStillWhenAddPhotosReturnsTheKeyboard() async throws {
    let environment = launchEnvironment
    try await startLab(arguments: ["-lab-photo-fixture"], environment: environment)
    tap(message)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(700))
    tap(app.buttons["attachment-menu-button"])
    let menu = app.descendants(matching: .any)["attachment-menu"]
    XCTAssertTrue(menu.waitForExistence(timeout: 3))
    try await waitUntilStill([menu])
    tap(app.buttons["Photos"])
    let photo = app.buttons["plus-photo-lab-photo-0"]
    XCTAssertTrue(photo.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    photo.tapDrawn()
    let add = app.buttons["plus-photo-add"]
    XCTAssertTrue(add.waitForExistence(timeout: 3))
    try await Task.sleep(for: .milliseconds(450))
    mark("add-return")
    try await markSyncPoint(.now)
    tap(add)
    XCTAssertTrue(app.descendants(matching: .any)["pending-attachment-0"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(1500))
    try await markSyncEnd()
    // The capsule's height here is the photo hand-off's growth, not the morph.
    let jumps = try await jumps()
    guard !LabCompare.isRecording else { return }
    XCTAssertFalse(jumps.isEmpty)
    for (key, count) in jumps.sorted(by: { $0.key < $1.key }) where count > 0 && key.hasPrefix("add-return.")
      && ["plus", "mic", "trailing", "model"].contains(key.split(separator: ".").last.map(String.init) ?? "") {
      XCTFail("\(key) jumped \(count) time(s)")
    }
  }

  /// Under Reduce Motion the controls cross-fade in place of travelling.
  func testComposerCrossFadesUnderReduceMotion() async throws {
    try await startLab(reduceMotion: true)
    mark("reduced-focus")
    tap(message)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(900))
    mark("reduced-dismiss")
    swipeComposer(dy: 110)
    try await Task.sleep(for: .milliseconds(900))
    // The capsule and placeholder change place at once; the controls
    // don't move and the model chip fades.
    let jumps = try await jumps()
    XCTAssertFalse(jumps.isEmpty)
    guard !LabCompare.isRecording else { return }
    for (key, count) in jumps.sorted(by: { $0.key < $1.key }) where count > 0 && key.hasPrefix("reduced-")
      && ["plus", "mic", "trailing", "model"].contains(key.split(separator: ".").last.map(String.init) ?? "") {
      XCTFail("\(key) jumped \(count) time(s)")
    }
  }
}

/// A one-finger path with waypoints, through XCTest's event synthesizer
/// (`XCPointerEventPath`), for drags that turn back mid-gesture.
@MainActor
enum TouchPath {
  /// Quick taps, each touch down at its offset (s) and up `hold` later, in
  /// one event record: a person's double tap, far quicker than two `tap()`s,
  /// which wait for the app to idle between them.
  static func taps(_ taps: [(XCUICoordinate, TimeInterval)], hold: TimeInterval = 0.05) {
    guard let pathClass = NSClassFromString("XCPointerEventPath") as? NSObject.Type,
          let recordClass = NSClassFromString("XCSynthesizedEventRecord") as? NSObject.Type else {
      XCTFail("XCTest's event synthesizer isn't available")
      return
    }
    typealias Init = @convention(c) (AnyObject, Selector, CGPoint, Double) -> AnyObject
    typealias Lift = @convention(c) (AnyObject, Selector, Double) -> Void
    typealias RecordInit = @convention(c) (AnyObject, Selector, NSString, Int) -> AnyObject
    typealias Add = @convention(c) (AnyObject, Selector, AnyObject) -> Void
    func imp<T>(_ object: AnyObject, _ name: String, as: T.Type) -> (T, Selector) {
      let selector = NSSelectorFromString(name)
      return (unsafeBitCast(object.method(for: selector), to: T.self), selector)
    }
    func alloc(_ type: NSObject.Type) -> AnyObject {
      (type as AnyObject).perform(NSSelectorFromString("alloc")).takeUnretainedValue()
    }
    let record = alloc(recordClass)
    let (initRecord, recordSel) = imp(record, "initWithName:interfaceOrientation:", as: RecordInit.self)
    let event = initRecord(record, recordSel, "taps" as NSString, 1)
    let (add, addSel) = imp(event, "addPointerEventPath:", as: Add.self)
    for (coordinate, offset) in taps {
      let path = alloc(pathClass)
      let (initPath, initSel) = imp(path, "initForTouchAtPoint:offset:", as: Init.self)
      let made = initPath(path, initSel, coordinate.screenPoint, offset)
      let (lift, liftSel) = imp(made, "liftUpAtOffset:", as: Lift.self)
      lift(made, liftSel, offset + hold)
      add(event, addSel, made)
    }
    let synthesize = NSSelectorFromString("synthesizeWithError:")
    typealias Synth = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<NSError?>?) -> Bool
    let run = unsafeBitCast(event.method(for: synthesize), to: Synth.self)
    var error: NSError?
    if !run(event, synthesize, &error) { XCTFail("Taps failed: \(String(describing: error))") }
  }

  static func drag(through points: [(XCUICoordinate, TimeInterval)]) {
    fingers([points])
  }

  /// Several fingers in one event record, each down at its first waypoint's
  /// offset and up just after its last: a second finger landing mid-swipe.
  static func fingers(_ fingers: [[(XCUICoordinate, TimeInterval)]]) {
    guard !fingers.isEmpty, fingers.allSatisfy({ !$0.isEmpty }),
          let pathClass = NSClassFromString("XCPointerEventPath") as? NSObject.Type,
          let recordClass = NSClassFromString("XCSynthesizedEventRecord") as? NSObject.Type else {
      XCTFail("XCTest's event synthesizer isn't available")
      return
    }
    typealias Init = @convention(c) (AnyObject, Selector, CGPoint, Double) -> AnyObject
    typealias Move = @convention(c) (AnyObject, Selector, CGPoint, Double) -> Void
    typealias Lift = @convention(c) (AnyObject, Selector, Double) -> Void
    typealias RecordInit = @convention(c) (AnyObject, Selector, NSString, Int) -> AnyObject
    typealias Add = @convention(c) (AnyObject, Selector, AnyObject) -> Void
    func imp<T>(_ object: AnyObject, _ name: String, as: T.Type) -> (T, Selector) {
      let selector = NSSelectorFromString(name)
      return (unsafeBitCast(object.method(for: selector), to: T.self), selector)
    }
    func alloc(_ type: NSObject.Type) -> AnyObject {
      (type as AnyObject).perform(NSSelectorFromString("alloc")).takeUnretainedValue()
    }
    let record = alloc(recordClass)
    let (initRecord, recordSel) = imp(record, "initWithName:interfaceOrientation:", as: RecordInit.self)
    let event = initRecord(record, recordSel, "drag" as NSString, 1)
    let (add, addSel) = imp(event, "addPointerEventPath:", as: Add.self)
    for points in fingers {
      let first = points[0]
      let path = alloc(pathClass)
      let (initPath, initSel) = imp(path, "initForTouchAtPoint:offset:", as: Init.self)
      let made = initPath(path, initSel, first.0.screenPoint, first.1)
      let (move, moveSel) = imp(made, "moveToPoint:atOffset:", as: Move.self)
      // A move every 1/60 s between waypoints: the finger travels, never teleports.
      var last = (first.0.screenPoint, first.1)
      for (coordinate, offset) in points.dropFirst() {
        let to = coordinate.screenPoint
        let steps = max(1, Int(((offset - last.1) * 60).rounded()))
        for step in 1...steps {
          let t = Double(step) / Double(steps)
          let at = CGPoint(x: last.0.x + (to.x - last.0.x) * t, y: last.0.y + (to.y - last.0.y) * t)
          move(made, moveSel, at, last.1 + (offset - last.1) * t)
        }
        last = (to, offset)
      }
      let (lift, liftSel) = imp(made, "liftUpAtOffset:", as: Lift.self)
      lift(made, liftSel, (points.last?.1 ?? 0) + 0.02)
      add(event, addSel, made)
    }
    let synthesize = NSSelectorFromString("synthesizeWithError:")
    if event.responds(to: synthesize) {
      typealias Synth = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<NSError?>?) -> Bool
      let run = unsafeBitCast(event.method(for: synthesize), to: Synth.self)
      var error: NSError?
      if !run(event, synthesize, &error) { XCTFail("Touch path failed: \(String(describing: error))") }
    } else {
      XCTFail("XCSynthesizedEventRecord can't synthesize")
    }
  }
}
