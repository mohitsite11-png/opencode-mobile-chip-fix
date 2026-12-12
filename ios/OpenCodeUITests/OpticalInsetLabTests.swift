import Foundation
import UIKit
import XCTest

/// OC-477: a glyph in a rounded shape reads as centred where its blurred
/// ink's mass sits, not where its bounding box does. In a capsule's end that
/// optical centre sits on the end-cap's centre (`x = radius`, `y = height / 2`),
/// in a circle on its centre, within half a point; and no ink sits closer to
/// the curve than the glyph sits to the top edge (a little slack for corners).
/// Measured from screenshots of the composer's + and trailing Send at rest, the
/// background-work capsule's glyph and count (shells, subagents, both), the
/// queued pill, the drawer's New Session and the call's Call failed pill, in dark, light and a large text
/// size. Each measurement writes an annotated crop (centroid dot, end-cap
/// crosshair, the ink nearest the curve) to `$OPTICAL_INSETS_OUT` (or
/// `.lab-output/optical-insets/`).
@MainActor
final class OpticalInsetLabTests: SessionLabUITestCase {
  private static let output: URL = {
    if let path = ProcessInfo.processInfo.environment["OPTICAL_INSETS_OUT"], !path.isEmpty {
      return URL(fileURLWithPath: path)
    }
    // Remote workers mount the sources read-only: fall back to the runner's temp.
    let repo = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent(".lab-output/optical-insets")
    if (try? FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)) != nil { return repo }
    return FileManager.default.temporaryDirectory.appendingPathComponent("optical-insets")
  }()

  private var capsule: XCUIElement { app.buttons["background-activity"] }
  private var composer: XCUIElement { app.descendants(matching: .any)["session-composer"] }
  private var plus: XCUIElement { app.descendants(matching: .any)["attachment-menu-button"] }
  private var mic: XCUIElement { app.buttons["Dictate message"] }
  private var send: XCUIElement { app.buttons["Send message"] }

  func testComposerAndCapsuleGlyphsSitEquallyInsetAtRest() async throws {
    var failures: [String] = []
    for (tag, arguments) in Self.appearances {
      try await openBackgroundWork(arguments: arguments)
      try await waitUntilStill([plus, mic, composer])
      let pixels = try snapshot()
      let outline = Outline.capsule(composer.frame)
      check(try optical([pixels], "\(tag)-composer-plus", outline, anchor: .leadingCap, search: plus.frame.insetBy(dx: 3, dy: -20)), "\(tag) +", into: &failures)
      // The Plus Menu keeps an empty Send, dimmed, in the trailing slot with
      // the mic beside it: the disc, a circle filling its slot, is what sits
      // in the end-cap, so its slot's centre is its optical centre.
      if send.exists {
        let cap = CGPoint(x: outline.rect.maxX - outline.radius, y: outline.rect.midY)
        let dx = send.frame.midX - cap.x, dy = send.frame.midY - cap.y
        print(String(format: "OPTICAL %@-composer-send slot %@ centre Δx %+.2f Δy %+.2f", tag, NSCoder.string(for: send.frame), dx, dy))
        if abs(dx) > Self.centreTolerance || abs(dy) > Self.centreTolerance {
          failures.append(String(format: "%@ Send: slot centre %+.2f pt across, %+.2f pt down from the end-cap's", tag, dx, dy))
        }
      } else {
        check(try optical([pixels], "\(tag)-composer-mic", outline, anchor: .trailingCap, search: mic.frame.insetBy(dx: 3, dy: -20)), "\(tag) mic", into: &failures)
      }

      for counts in [[0, 1], [0, 2], [1, 0], [2, 0], [1, 2]] {
        _ = try await fixture(path: "/lab/background-work", body: ["counts": counts])
        let label = BackgroundWorkLabel(agents: counts[0], shells: counts[1]).text
        try await waitUntil(timeout: 8) { self.capsule.label == label }
        try await waitUntilStill([capsule])
        try await Task.sleep(for: .milliseconds(700))
        let name = "\(tag)-capsule-\(counts[0])a\(counts[1])s"
        try await checkCapsuleGlyphs(name, "\(tag) \(label)", agents: counts[0], shells: counts[1], into: &failures)
      }
      app.terminate()
    }
    XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
  }

  /// The drawer's New Session pill and the queued pill: each leading symbol
  /// optically centred on its capsule's end-cap, clear of the curve.
  func testPillGlyphsSitEquallyInsetAtRest() async throws {
    var failures: [String] = []
    for (tag, arguments) in Self.appearances {
      check(try await newSessionPillOptical(tag, arguments: arguments), "\(tag) New Session", into: &failures)
      check(try await queuedPillOptical(tag, arguments: arguments), "\(tag) queued", into: &failures)
    }
    XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
  }

  /// The call's “Call failed” pill: its hang-up glyph optically centred on
  /// the capsule's end-cap, clear of the curve, as the background-work pill's;
  /// and, right-aligned, its glass ending where the composer's does.
  func testCallStatusPillGlyphSitsInItsEndCap() async throws {
    var failures: [String] = []
    for (tag, arguments) in Self.appearances {
      app.terminate()
      try await start(
        mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
        launchArguments: arguments + ["-voice-mode-enabled", "<true/>", "-voice-engine", "gpt-live", "-voice-server", "connected", "-tuning-enabled", "NO"],
        environment: voiceDemo(launchEnvironment).merging([
          "OPENCODE_LAB_VOICE_CONNECT_DELAY": "0.5", "OPENCODE_LAB_VOICE_DROP_AT": "0.5",
        ]) { $1 }
      )
      _ = try await fixture(path: "/lab/voice-models", body: ["state": "ready"])
      startCallFromDrawer()
      let pill = app.buttons["call-status-capsule"].firstMatch
      XCTAssertTrue(pill.waitForExistence(timeout: 15), "\(tag): the lost call's pill shows")
      try await waitUntilStill([pill])
      try await Task.sleep(for: .milliseconds(700))
      // Slim glass, 5 pt above and below inside the 44 pt target.
      let glass = pill.frame.insetBy(dx: 0, dy: 5)
      let pixels = try snapshot()
      // Only the end-cap, short of the label: the red glyph is darker than
      // the label's white in dark, so the label would outweigh it.
      let cap = CGRect(x: glass.minX + 1, y: glass.minY + 1, width: glass.height - 5, height: glass.height - 2)
      let result = try optical([pixels], "\(tag)-gate-call-failed", .capsule(glass), anchor: .leadingCap, search: cap)
      check(result, "\(tag) Call failed", into: &failures)
      let composer = self.composer.frame
      let pillEdge = trailingGlassEdge(pixels, y: glass.midY, near: glass.maxX)
      let composerEdge = trailingGlassEdge(pixels, y: composer.midY, near: composer.maxX)
      print(String(format: "OPTICAL %@-call-failed trailing edge %.2f, composer's %.2f", tag, pillEdge, composerEdge))
      if abs(pillEdge - composerEdge) > Self.centreTolerance {
        failures.append(String(format: "%@ Call failed: trailing edge %+.2f pt from the composer's", tag, pillEdge - composerEdge))
      }
      app.terminate()
    }
    XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
  }

  private static let appearances: [(String, [String])] = [
    ("dark", ["-lab-interface-style", "dark"]),
    ("light", ["-lab-interface-style", "light"]),
    ("dark-ax", ["-lab-interface-style", "dark", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]),
  ]

  /// Not asserted: the composer's other states, measured for the board.
  func testSurveyComposerGlyphInsets() async throws {
    try await openBackgroundWork(arguments: interfaceStyleArguments("dark") + ["-lab-pasteboard-image"])
    _ = try await fixture(path: "/lab/background-work", body: ["counts": [0, 0]])
    try await waitUntil(timeout: 5) { !self.capsule.exists }
    let message = answerField(named: "Message")
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    try await waitUntilStill([plus, composer])
    try surveyComposer("keyboard")
    message.typeText("First line of a longer message\nsecond line\nthird")
    try await waitUntilStill([plus, composer])
    try surveyComposer("multiline")
    tap(button("Add attachment"))
    let paste = app.buttons["Paste"]
    if paste.waitForExistence(timeout: 5) {
      try await Task.sleep(for: .milliseconds(600))
      tap(paste)
      if app.descendants(matching: .any)["pending-attachment-0"].waitForExistence(timeout: 5) {
        try await waitUntilStill([plus, composer])
        try surveyComposer("attachment")
      }
    }
    app.terminate()

    try await start(mode: "question", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark"))
    let custom = app.buttons["request-custom"]
    if custom.waitForExistence(timeout: 10) {
      try await waitUntilStill([custom, composer])
      let pixels = try snapshot()
      _ = try measure(pixels, "request-mark", glyph: custom.frame, in: composer.frame)
      if mic.exists { _ = try measure(pixels, "request-mic", glyph: mic.frame, in: composer.frame) }
    }
    app.terminate()
  }

  /// Not asserted: the rest of the app's glyphs in their glass, for the board.
  /// Header buttons and title, drawer search, rows and footer, the request
  /// bar and dock, pills and chips, the Session sheet and the call tray, in
  /// dark, light and Accessibility M. Rows land in `insets.tsv`.
  func testSurveyAppGlyphInsets() async throws {
    for (tag, arguments) in [
      ("dark", interfaceStyleArguments("dark")),
      ("light", interfaceStyleArguments("light")),
      ("dark-ax", interfaceStyleArguments("dark") + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]),
    ] {
      try await surveyHeaderAndDrawer(tag, arguments: arguments)
      try await surveyRequestBar(tag, arguments: arguments)
      try await surveyPills(tag, arguments: arguments)
    }
  }

  private func surveyHeaderAndDrawer(_ tag: String, arguments: [String]) async throws {
    try await openBackgroundWork(arguments: arguments)
    let drawerButton = button("Open sessions")
    let menu = app.descendants(matching: .any)["session-menu"]
    let title = app.buttons["session-title"]
    try await waitUntilStill([drawerButton, menu, title])
    var pixels = try snapshot()
    _ = try measureCircle(pixels, "\(tag)-header-drawer", drawerButton.frame)
    _ = try measureCircle(pixels, "\(tag)-header-more", menu.frame)
    _ = try measure(pixels, "\(tag)-header-title", glyph: title.frame, in: title.frame, search: title.frame.insetBy(dx: 4, dy: 2))

    // The expanded composer's model chip and level.
    tap(answerField(named: "Message"))
    let model = app.buttons["composer-model"]
    if model.waitForExistence(timeout: 5) {
      try await waitUntilStill([model, composer])
      pixels = try snapshot()
      _ = try measure(pixels, "\(tag)-chip-model", glyph: model.frame, in: model.frame, search: model.frame.insetBy(dx: 1, dy: 4))
      let level = app.descendants(matching: .any)["composer-level"]
      if level.exists { _ = try measure(pixels, "\(tag)-chip-level", glyph: level.frame, in: level.frame, search: level.frame.insetBy(dx: 1, dy: 4)) }
    }
    app.terminate()

    try await openBackgroundWork(arguments: arguments)
    try await openDrawer()
    let search = app.buttons["drawer-search"]
    let settings = button("Settings")
    let newSession = button("New Session")
    let row = drawerRow("ses_approval_root")
    try await waitUntilStill([settings, newSession])
    pixels = try snapshot()
    if search.exists { _ = try measureCircle(pixels, "\(tag)-drawer-search", search.frame) }
    _ = try measureCircle(pixels, "\(tag)-drawer-settings", settings.frame)
    _ = try measurePillGlyph(pixels, "\(tag)-drawer-new-session", newSession.frame)
    if row.exists { _ = try measure(pixels, "\(tag)-drawer-row", glyph: row.frame, in: row.frame, search: row.frame.insetBy(dx: 2, dy: 2)) }
    app.terminate()

    // The Session sheet's header, last: a sheet left up would cover the rest.
    try await openBackgroundWork(arguments: arguments)
    let sheetTitle = app.buttons["session-title"]
    try await waitUntilStill([sheetTitle])
    sheetTitle.tap()
    guard app.descendants(matching: .any)["session-sheet"].waitForExistence(timeout: 5) else {
      print("OPTICAL \(tag)-sheet did not open")
      return app.terminate()
    }
    try await Task.sleep(for: .seconds(1.5))
    pixels = try snapshot()
    // Each tile's symbol, in the tile's top half: centred, and its top inset.
    for id in ["pin", "read", "mute", "compact", "fork", "export"] {
      let tile = app.buttons["session-sheet-\(id)"]
      guard tile.exists else { continue }
      let frame = tile.frame
      _ = try measure(pixels, "\(tag)-sheet-tile-\(id)", glyph: frame, in: frame, search: CGRect(x: frame.minX + 2, y: frame.minY + 2, width: frame.width - 4, height: frame.height * 0.55))
    }
    // The title row's status orb against the row's leading edge and top.
    let titleRow = app.buttons["session-sheet-title"]
    if titleRow.exists {
      let frame = titleRow.frame
      _ = try measure(pixels, "\(tag)-sheet-title-orb", glyph: frame, in: frame, search: CGRect(x: frame.minX + 1, y: frame.minY + 1, width: min(frame.height, 40), height: frame.height - 2))
    }
    app.terminate()
  }

  private func surveyRequestBar(_ tag: String, arguments: [String]) async throws {
    try await start(mode: "question", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: arguments)
    let custom = app.buttons["request-custom"]
    guard custom.waitForExistence(timeout: 10) else { return app.terminate() }
    try await waitUntilStill([custom, composer])
    let pixels = try snapshot()
    _ = try measure(pixels, "\(tag)-request-mark", glyph: custom.frame, in: composer.frame)
    for id in ["request-back", "request-dismiss"] {
      let control = app.buttons[id]
      if control.exists { _ = try measureCircle(pixels, "\(tag)-\(id)", control.frame) }
    }
    app.terminate()
  }

  /// The Transcript playground: the queued pill beside the background-work
  /// capsule, and Scroll to Latest.
  private func surveyPills(_ tag: String, arguments: [String]) async throws {
    app.terminate()
    launch(arguments: ["-tuning-enabled", "YES", "-tuning-playground", "transcript"] + arguments)
    let queued = app.buttons["queued-messages"].firstMatch
    guard queued.waitForExistence(timeout: 10) else { return app.terminate() }
    try await waitUntilStill([queued])
    let pixels = try snapshot()
    // Slim glass, 5 pt above and below inside the 44 pt target.
    _ = try measurePillGlyph(pixels, "\(tag)-pill-queued", queued.frame.insetBy(dx: 0, dy: 5))
    let latest = button("Scroll to latest")
    if latest.exists { _ = try measureCircle(pixels, "\(tag)-pill-latest", latest.frame.insetBy(dx: 5, dy: 5)) }
    app.terminate()
  }

  private func newSessionPillOptical(_ tag: String, arguments: [String]) async throws -> Optical {
    try await openBackgroundWork(arguments: arguments)
    try await openDrawer()
    let newSession = button("New Session")
    try await waitUntilStill([newSession])
    let pill = newSession.frame
    let result = try optical([try snapshot()], "\(tag)-gate-new-session", .capsule(pill), anchor: .leadingCap, search: pill.insetBy(dx: 1, dy: 1))
    app.terminate()
    return result
  }

  private func queuedPillOptical(_ tag: String, arguments: [String]) async throws -> Optical {
    app.terminate()
    launch(arguments: ["-tuning-enabled", "YES", "-tuning-playground", "transcript"] + arguments)
    let queued = app.buttons["queued-messages"].firstMatch
    XCTAssertTrue(queued.waitForExistence(timeout: 10))
    try await waitUntilStill([queued])
    // Slim glass, 5 pt above and below inside the 44 pt target.
    let pill = queued.frame.insetBy(dx: 0, dy: 5)
    let result = try optical([try snapshot()], "\(tag)-gate-queued", .capsule(pill), anchor: .leadingCap, search: pill.insetBy(dx: 1, dy: 1))
    app.terminate()
    return result
  }

  /// Where glass on the row through `y` ends, within 6 pt of `near`: the
  /// strongest luminance step there.
  private func trailingGlassEdge(_ pixels: Snapshot, y: CGFloat, near: CGFloat) -> CGFloat {
    let step = 1 / pixels.scale
    func lum(_ x: CGFloat) -> Double {
      guard let c = pixels.rgb(at: CGPoint(x: x, y: y)) else { return 0 }
      return 0.2126 * Double(c.r) + 0.7152 * Double(c.g) + 0.0722 * Double(c.b)
    }
    var best = (near, 0.0)
    for x in stride(from: near - 6, through: near + 6, by: step) {
      let d = abs(lum(x) - lum(x + step))
      if d > best.1 { best = (x, d) }
    }
    return best.0
  }

  /// A capsule's leading symbol: ink searched in the square at its end.
  private func measurePillGlyph(_ pixels: Snapshot, _ name: String, _ pill: CGRect) throws -> Insets {
    try measure(pixels, name, glyph: pill, in: pill, search: CGRect(x: pill.minX + 2, y: pill.minY + 2, width: pill.height, height: pill.height - 4))
  }

  /// A glyph in a circle (or square) of glass the size of its frame: ink is
  /// searched inside the circle's inscribed square.
  private func measureCircle(_ pixels: Snapshot, _ name: String, _ frame: CGRect) throws -> Insets {
    let inset = min(frame.width, frame.height) * 0.15
    return try measure(pixels, name, glyph: frame, in: frame, search: frame.insetBy(dx: inset, dy: inset))
  }

  /// The glass around `point`: on each side the strongest luminance step
  /// within 40 pt (the rim), on the row and column through `point`.
  private func glassEdges(_ pixels: Snapshot, from point: CGPoint, left: CGFloat) -> CGRect {
    let step = 1 / pixels.scale
    func lum(_ p: CGPoint) -> Double {
      guard let c = pixels.rgb(at: p) else { return 0 }
      return 0.2126 * Double(c.r) + 0.7152 * Double(c.g) + 0.0722 * Double(c.b)
    }
    func edge(along: (CGFloat) -> CGPoint, from start: CGFloat, to stop: CGFloat) -> CGFloat {
      var best = (start, 0.0)
      for t in stride(from: start, through: stop, by: start < stop ? step : -step) {
        let d = abs(lum(along(t)) - lum(along(t + (start < stop ? step : -step))))
        if d > best.1 { best = (t, d) }
      }
      return best.0
    }
    let minX = edge(along: { CGPoint(x: $0, y: point.y) }, from: left + 30, to: left - 10)
    let maxX = edge(along: { CGPoint(x: $0, y: point.y) }, from: point.x + 10, to: point.x + 40)
    let minY = edge(along: { CGPoint(x: point.x, y: $0) }, from: point.y - 15, to: point.y - 45)
    let maxY = edge(along: { CGPoint(x: point.x, y: $0) }, from: point.y + 15, to: point.y + 45)
    return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
  }

  // MARK: Measuring

  struct Insets: CustomStringConvertible {
    var leading: CGFloat
    var top: CGFloat
    var trailing: CGFloat
    var bottom: CGFloat
    var description: String {
      String(format: "L %.1f  T %.1f  R %.1f  B %.1f", leading, top, trailing, bottom)
    }
  }

  private func openBackgroundWork(arguments: [String]) async throws {
    try await start(mode: "background-work", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: arguments)
    XCTAssertTrue(capsule.waitForExistence(timeout: 10))
    XCTAssertTrue(plus.waitForExistence(timeout: 10))
  }

  private func surveyComposer(_ state: String) throws {
    let pixels = try snapshot()
    let glass = composer.frame
    _ = try measure(pixels, "\(state)-composer-plus", glyph: plus.frame, in: glass)
    let trailing = [mic, button("Send message")].first { $0.exists && glass.contains($0.frame.center) }
    if let trailing { _ = try measure(pixels, "\(state)-composer-trailing", glyph: trailing.frame, in: glass) }
  }

  /// The capsule's glass is its button inset 5 pt top and bottom. Its glyph
  /// is a disc of dots (the orb, the shell glyph, or both side by side), then
  /// its count. Twelve screenshots a quarter second apart, each pixel at its
  /// brightest, so moving light fills each whole dot field rather than one
  /// frame's.
  /// - The first disc, by the extent of all its dots, on the end-cap centre.
  /// - The shell glyph's chevron, by its blurred mass, on its disc's centre.
  /// - Both shown: the second disc the first's size and height (a pair).
  /// - The count's first digit level in the glass.
  private func checkCapsuleGlyphs(_ name: String, _ what: String, agents: Int, shells: Int, into failures: inout [String]) async throws {
    var shots = [try snapshot()]
    for _ in 0..<11 {
      try await Task.sleep(for: .milliseconds(250))
      shots.append(try snapshot())
    }
    let button = capsule.frame
    let glass = CGRect(x: button.minX, y: button.minY + 5, width: button.width, height: button.height - 10)
    let outline = Outline.capsule(glass)
    let region = CGRect(x: glass.minX + 1, y: glass.minY + 1, width: min(110, glass.width - 2), height: glass.height - 2)
    let pair = agents > 0 && shells > 0
    let disc = try optical(shots, name, outline, anchor: .leadingCap, search: region, field: true)
    check(disc, "\(what) glyph", into: &failures)
    var shellDisc = disc
    if pair {
      shellDisc = try optical(shots, name + "-shell", outline, anchor: .leadingCap, search: region, run: 1, field: true)
      if let a = disc.extent, let b = shellDisc.extent {
        var problems: [String] = []
        // The same grid; a brighter disc's edge halos widen its extent by
        // up to a few pixels.
        if abs(a.width - b.width) > 1.5 || abs(a.height - b.height) > 1.5 { problems.append(String(format: "discs %.1f × %.1f and %.1f × %.1f pt", a.width, a.height, b.width, b.height)) }
        if abs(a.midY - b.midY) > Self.centreTolerance { problems.append(String(format: "shell disc %+.2f pt below the orb", b.midY - a.midY)) }
        if !problems.isEmpty {
          let failure = "\(what) pair: " + problems.joined(separator: "; ")
          print("OPTICAL FAIL \(failure)")
          failures.append(failure)
        }
      }
    }
    if shells > 0, let field = shellDisc.extent {
      // The bright chevron alone, by its blurred mass, against its disc.
      let chevron = try optical(shots, name + "-chevron", .capsule(field), anchor: .centre, search: field.insetBy(dx: -1, dy: -1))
      if abs(chevron.dx) > Self.centreTolerance || abs(chevron.dy) > Self.centreTolerance {
        let failure = "\(what) chevron in its disc: \(chevron)"
        print("OPTICAL FAIL \(failure)")
        failures.append(failure)
      }
    }
    let digit = try optical(shots, name + "-digit", outline, anchor: .leadingCap, search: region, run: pair ? 2 : 1)
    check(digit, "\(what) count", verticalOnly: true, into: &failures)
  }


  /// Ink is whatever differs from the glass behind it by more than 35% of the
  /// strongest difference in the search area, so antialiasing doesn't count
  /// and the threshold holds for white, grey and black glyphs alike.
  /// One screenshot, kept for its crops as well as its samples.
  struct Snapshot {
    let image: CGImage
    let pixels: ScreenPixels
    var scale: CGFloat { pixels.scale }
    func rgb(at point: CGPoint) -> (r: Int, g: Int, b: Int)? { pixels.rgb(at: point) }
  }

  private func snapshot() throws -> Snapshot {
    let frame = try app.screenFrame()
    return Snapshot(image: frame.image, pixels: frame.pixels)
  }

  private func measure(_ pixels: Snapshot, _ name: String, glyph frame: CGRect, in glass: CGRect, search: CGRect? = nil) throws -> Insets {
    // 6 pt in from the hit frame: the frame's corners reach past a capsule's
    // rounded end, the glyph never does.
    let area = (search ?? frame.insetBy(dx: 6, dy: 6)).intersection(glass.insetBy(dx: 1, dy: 1))
    let step = 1 / pixels.scale
    func luminance(_ p: (r: Int, g: Int, b: Int)) -> Double { 0.2126 * Double(p.r) + 0.7152 * Double(p.g) + 0.0722 * Double(p.b) }
    var samples: [(CGPoint, Double)] = []
    for y in stride(from: area.minY, to: area.maxY, by: step) {
      for x in stride(from: area.minX, to: area.maxX, by: step) {
        let point = CGPoint(x: x, y: y)
        if let p = pixels.rgb(at: point) { samples.append((point, luminance(p))) }
      }
    }
    let sorted = samples.map(\.1).sorted()
    let background = try XCTUnwrap(sorted.isEmpty ? nil : sorted[sorted.count / 2], "\(name): nothing to sample")
    let strongest = samples.map { abs($0.1 - background) }.max() ?? 0
    XCTAssertGreaterThan(strongest, 30, "\(name): no glyph drawn")
    var ink = CGRect.null
    for (point, value) in samples where abs(value - background) > strongest * 0.35 {
      ink = ink.union(CGRect(origin: point, size: CGSize(width: step, height: step)))
    }
    let insets = Insets(leading: ink.minX - glass.minX, top: ink.minY - glass.minY, trailing: glass.maxX - ink.maxX, bottom: glass.maxY - ink.maxY)
    print("OPTICAL \(name) ink \(ink.integralDescription) glass \(glass.integralDescription) \(insets)")
    try annotate(pixels, name, ink: ink, glass: glass, insets: insets)
    return insets
  }

  /// A crop of the glyph and its capsule's nearest corner, scaled 6×, with
  /// the glass edges, the ink box and its insets drawn on.
  private func annotate(_ pixels: Snapshot, _ name: String, ink: CGRect, glass: CGRect, insets: Insets) throws {
    let nearLeading = ink.midX < glass.midX
    let span = max(40, max(ink.height, ink.width) + 2 * max(min(insets.top, insets.bottom), 8) + 12)
    let crop = CGRect(
      x: nearLeading ? glass.minX - 6 : glass.maxX + 6 - span,
      y: ink.midY - span / 2,
      width: span, height: span
    )
    let s = pixels.scale
    let source = try XCTUnwrap(pixels.image.cropping(to: CGRect(x: crop.minX * s, y: crop.minY * s, width: crop.width * s, height: crop.height * s).integral))
    let zoom: CGFloat = 6
    let size = CGSize(width: crop.width * zoom, height: crop.height * zoom + 44)
    let image = UIGraphicsImageRenderer(size: size).image { context in
      let cg = context.cgContext
      UIColor.black.setFill()
      cg.fill(CGRect(origin: .zero, size: size))
      cg.interpolationQuality = .none
      UIImage(cgImage: source).draw(in: CGRect(x: 0, y: 0, width: crop.width * zoom, height: crop.height * zoom))
      func local(_ r: CGRect) -> CGRect {
        CGRect(x: (r.minX - crop.minX) * zoom, y: (r.minY - crop.minY) * zoom, width: r.width * zoom, height: r.height * zoom)
      }
      cg.setLineWidth(2)
      UIColor.systemTeal.setStroke()
      cg.stroke(local(glass))
      UIColor.systemPink.setStroke()
      cg.stroke(local(ink))
      // Each inset drawn as a dimension line from the glass edge to the ink.
      let font = UIFont.monospacedSystemFont(ofSize: 18, weight: .semibold)
      func dimension(from a: CGPoint, to b: CGPoint, _ value: CGFloat) {
        let p = CGPoint(x: (a.x - crop.minX) * zoom, y: (a.y - crop.minY) * zoom)
        let q = CGPoint(x: (b.x - crop.minX) * zoom, y: (b.y - crop.minY) * zoom)
        UIColor.systemYellow.setStroke()
        cg.move(to: p)
        cg.addLine(to: q)
        cg.strokePath()
        let label = String(format: "%.1f", value) as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.systemYellow]
        let size = label.size(withAttributes: attributes)
        let vertical = abs(p.x - q.x) < 1
        let at = vertical
          ? CGPoint(x: p.x + 6, y: (p.y + q.y) / 2 - size.height / 2)
          : CGPoint(x: (p.x + q.x) / 2 - size.width / 2, y: p.y - size.height - 4)
        label.draw(at: at, withAttributes: attributes)
      }
      let sideX = nearLeading ? glass.minX : glass.maxX
      let inkX = nearLeading ? ink.minX : ink.maxX
      dimension(from: CGPoint(x: sideX, y: ink.midY), to: CGPoint(x: inkX, y: ink.midY), nearLeading ? insets.leading : insets.trailing)
      if glass.minY > crop.minY { dimension(from: CGPoint(x: ink.midX, y: glass.minY), to: CGPoint(x: ink.midX, y: ink.minY), insets.top) }
      if glass.maxY < crop.maxY { dimension(from: CGPoint(x: ink.midX, y: ink.maxY), to: CGPoint(x: ink.midX, y: glass.maxY), insets.bottom) }
      (name as NSString).draw(at: CGPoint(x: 10, y: crop.height * zoom + 10), withAttributes: [
        .font: font, .foregroundColor: UIColor.white,
      ])
    }
    // Evidence only: a write that fails never fails the measurement.
    try? FileManager.default.createDirectory(at: Self.output, withIntermediateDirectories: true)
    try? image.pngData()?.write(to: Self.output.appendingPathComponent("\(name).png"))
    appendRow("\(name)\t\(String(format: "%.2f\t%.2f\t%.2f\t%.2f", insets.leading, insets.top, insets.trailing, insets.bottom))\n")
  }

  private func appendRow(_ line: String) {
    let table = Self.output.appendingPathComponent("insets.tsv")
    if let handle = try? FileHandle(forWritingTo: table) {
      handle.seekToEndOfFile()
      handle.write(Data(line.utf8))
      try? handle.close()
    } else {
      try? Data(line.utf8).write(to: table)
    }
  }
}

// MARK: Optical centre

extension OpticalInsetLabTests {
  /// A glass shape: a rounded rectangle (a capsule when the radius is half
  /// its height, a circle when it is also square).
  struct Outline {
    var rect: CGRect
    var radius: CGFloat
    static func capsule(_ rect: CGRect) -> Outline { Outline(rect: rect, radius: min(rect.width, rect.height) / 2) }

    /// How far inside the outline `p` is (negative outside).
    func clearance(_ p: CGPoint) -> CGFloat {
      let qx = abs(p.x - rect.midX) - (rect.width / 2 - radius)
      let qy = abs(p.y - rect.midY) - (rect.height / 2 - radius)
      let outside = hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - radius
      return -outside
    }

    func path() -> UIBezierPath { UIBezierPath(roundedRect: rect, cornerRadius: radius) }
  }

  /// Where a glyph should read as centred.
  enum Anchor {
    /// The centre of a capsule's leading or trailing semicircle.
    case leadingCap, trailingCap
    /// The shape's centre (a circle or square button).
    case centre

    func target(in outline: Outline) -> CGPoint {
      let r = outline.rect
      switch self {
      case .leadingCap: return CGPoint(x: r.minX + outline.radius, y: r.midY)
      case .trailingCap: return CGPoint(x: r.maxX - outline.radius, y: r.midY)
      case .centre: return CGPoint(x: r.midX, y: r.midY)
      }
    }
  }

  struct Optical: CustomStringConvertible {
    /// The glyph's ink, its blurred mass's centroid, and where that should be.
    var ink: CGRect
    var centre: CGPoint
    var target: CGPoint
    /// The least distance from any ink to the outline, the ink point it is
    /// measured at, and the ink's distance to the nearer of top and bottom.
    var clearance: CGFloat
    var nearest: CGPoint
    var top: CGFloat
    /// Space from the glyph's ink to the next run of ink (its label), if any.
    var gap: CGFloat?
    /// A dot field's extent, every drawn dot included (`field`).
    var extent: CGRect?
    var dx: CGFloat { centre.x - target.x }
    var dy: CGFloat { centre.y - target.y }
    var description: String {
      String(format: "centre Δx %+.2f Δy %+.2f · curve %.1f vs top %.1f", dx, dy, clearance, top)
        + (gap.map { String(format: " · gap %.1f", $0) } ?? "")
    }
  }

  /// The optical centre may sit this far from its target, on each axis.
  static var centreTolerance: CGFloat { 0.5 }
  /// Ink may come this much nearer the outline than the glyph's top inset:
  /// a squarish glyph centred in a round end has corners a little nearer the
  /// curve than its flat top is to the top edge; more than this reads as
  /// crowding.
  static var curveSlack: CGFloat { 2 }

  /// Measures the glyph in `search` (the `run`-th run of inked columns, from
  /// the end nearest `anchor`; all of them for `.centre`) against `outline`.
  /// Ink is weighted by how far each pixel differs from the glass behind it
  /// (the brightest of `shots`, so a blinking part counts), blurred with a
  /// Gaussian of σ = 20% of the glyph's height, and its centroid taken. A
  /// symmetric blur keeps the centroid where the weighted ink's is; it is
  /// kept so the crop shows the mass the eye reads. `field`: see below.
  func optical(_ shots: [Snapshot], _ name: String, _ outline: Outline, anchor: Anchor, search: CGRect, run: Int = 0, field: Bool = false) throws -> Optical {
    let scale = shots[0].scale
    let step = 1 / scale
    let area = search.intersection(outline.rect.insetBy(dx: 0.5, dy: 0.5))
    let cols = Int(area.width * scale), rows = Int(area.height * scale)
    XCTAssertGreaterThan(cols * rows, 0, "\(name): empty search")
    func lum(_ p: (r: Int, g: Int, b: Int)) -> Double { 0.2126 * Double(p.r) + 0.7152 * Double(p.g) + 0.0722 * Double(p.b) }
    func point(_ i: Int, _ j: Int) -> CGPoint { CGPoint(x: area.minX + (CGFloat(i) + 0.5) * step, y: area.minY + (CGFloat(j) + 0.5) * step) }
    // Per-pixel difference from the glass: the median luminance of the area.
    var diff = [Double](repeating: 0, count: cols * rows)
    for shot in shots {
      var values = [Double](repeating: 0, count: cols * rows)
      for j in 0..<rows { for i in 0..<cols { values[j * cols + i] = shot.rgb(at: point(i, j)).map(lum) ?? 0 } }
      let background = values.sorted()[values.count / 2]
      for k in values.indices { diff[k] = max(diff[k], abs(values[k] - background)) }
    }
    // The glass's own rim highlight is not ink.
    for j in 0..<rows { for i in 0..<cols where outline.clearance(point(i, j)) < 2 { diff[j * cols + i] = 0 } }
    let strongest = diff.max() ?? 0
    XCTAssertGreaterThan(strongest, 30, "\(name): no glyph drawn")
    let mask = diff.map { $0 > strongest * 0.35 }
    // Runs of inked columns, joined across gaps under 3 pt.
    var runs: [ClosedRange<Int>] = []
    // A field's faint dots count, so its run spans the whole disc.
    let runMask = field ? diff.map { $0 > strongest * 0.05 } : mask
    for i in 0..<cols where (0..<rows).contains(where: { runMask[$0 * cols + i] }) {
      if let last = runs.last, CGFloat(i - last.upperBound) * step < 3 { runs[runs.count - 1] = last.lowerBound...i } else { runs.append(i...i) }
    }
    let ordered = anchor == .trailingCap ? Array(runs.reversed()) : runs
    let chosen: ClosedRange<Int>
    if anchor == .centre, let first = runs.first, let last = runs.last { chosen = first.lowerBound...last.upperBound }
    else { chosen = try XCTUnwrap(ordered.dropFirst(run).first, "\(name): no run \(run) of ink") }
    let next = ordered.dropFirst(run + 1).first

    var ink = CGRect.null
    var clearance = CGFloat.infinity, nearest = CGPoint.zero
    var weight = [Double](repeating: 0, count: cols * rows)
    var extent = CGRect.null
    for j in 0..<rows {
      for i in chosen {
        let k = j * cols + i
        // Antialiasing counts in proportion; the glass's own grain doesn't.
        weight[k] = diff[k] > strongest * 0.12 ? min(1, diff[k] / strongest) : 0
        if field, diff[k] > strongest * 0.05 {
          let p = point(i, j)
          extent = extent.union(CGRect(x: p.x - step / 2, y: p.y - step / 2, width: step, height: step))
        }
        guard mask[k] else { continue }
        let p = point(i, j)
        ink = ink.union(CGRect(x: p.x - step / 2, y: p.y - step / 2, width: step, height: step))
        let c = outline.clearance(p)
        if c < clearance { clearance = c; nearest = p }
      }
    }
    // Gaussian blur, separable, on a grid padded by 3σ, then the centroid.
    let sigma = max(1, Double(ink.height * scale) * 0.2)
    let pad = Int((3 * sigma).rounded(.up))
    let w = cols + 2 * pad, h = rows + 2 * pad
    let kernel = (-pad...pad).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
    var padded = [Double](repeating: 0, count: w * h)
    for j in 0..<rows { for i in 0..<cols { padded[(j + pad) * w + i + pad] = weight[j * cols + i] } }
    var pass = [Double](repeating: 0, count: w * h)
    for j in 0..<h { for i in 0..<w {
      var sum = 0.0
      for (t, k) in kernel.enumerated() { let x = i + t - pad; if x >= 0, x < w { sum += padded[j * w + x] * k } }
      pass[j * w + i] = sum
    } }
    var mass = 0.0, mx = 0.0, my = 0.0
    for j in 0..<h { for i in 0..<w {
      var sum = 0.0
      for (t, k) in kernel.enumerated() { let y = j + t - pad; if y >= 0, y < h { sum += pass[y * w + i] * k } }
      mass += sum; mx += sum * Double(i - pad); my += sum * Double(j - pad)
    } }
    XCTAssertGreaterThan(mass, 0, "\(name): no ink")
    let blurred = CGPoint(x: area.minX + (CGFloat(mx / mass) + 0.5) * step, y: area.minY + (CGFloat(my / mass) + 0.5) * step)
    // A dot field whose light runs around it (`field`) reads as its whole
    // field: lit dots draw bigger, so it is centred by the extent of every
    // drawn dot, the faintest included, not by mass.
    let centre = field && !extent.isNull ? CGPoint(x: extent.midX, y: extent.midY) : blurred
    let glass = outline.rect
    let gap = next.map { CGFloat(anchor == .trailingCap ? chosen.lowerBound - $0.upperBound - 1 : $0.lowerBound - chosen.upperBound - 1) * step }
    let result = Optical(
      ink: ink, centre: centre, target: anchor.target(in: outline),
      clearance: clearance, nearest: nearest, top: min(ink.minY - glass.minY, glass.maxY - ink.maxY), gap: gap, extent: field && !extent.isNull ? extent : nil
    )
    print("OPTICAL \(name) ink \(ink.integralDescription) glass \(glass.integralDescription) \(result)")
    annotateOptical(shots[0], name, outline, result)
    appendRow(String(format: "%@\t%.2f\t%.2f\t%.2f\t%.2f\t%@\n", name, result.dx, result.dy, result.clearance, result.top, result.gap.map { String(format: "%.2f", $0) } ?? "-"))
    return result
  }

  func check(_ o: Optical, _ what: String, verticalOnly: Bool = false, into failures: inout [String]) {
    var problems: [String] = []
    if !verticalOnly, abs(o.dx) > Self.centreTolerance { problems.append(String(format: "optical centre %+.2f pt across from the end-cap's", o.dx)) }
    // A lining figure's mass follows its shape ("1" is top-heavy), so a
    // count is centred by its ink box; a glyph by its blurred mass.
    let down = verticalOnly ? o.ink.midY - o.target.y : o.dy
    if abs(down) > Self.centreTolerance { problems.append(String(format: "%@ %+.2f pt down from the middle", verticalOnly ? "ink box" : "optical centre", down)) }
    if !verticalOnly, o.clearance < o.top - Self.curveSlack { problems.append(String(format: "ink %.1f pt from the curve, %.1f from the top", o.clearance, o.top)) }
    guard !problems.isEmpty else { return }
    let failure = "\(what): " + problems.joined(separator: "; ") + " · \(o)"
    print("OPTICAL FAIL \(failure)")
    failures.append(failure)
  }

  /// A crop around the glyph and its end of the glass, scaled 6×: the outline
  /// (teal), the blurred ink mass (magenta haze), its centroid (white dot),
  /// the end-cap's centre (yellow crosshair) and the ink nearest the curve
  /// (orange dot).
  func annotateOptical(_ shot: Snapshot, _ name: String, _ outline: Outline, _ o: Optical) {
    let glass = outline.rect
    let span = max(glass.height + 12, o.ink.width + 24, 44)
    let nearLeading = o.target.x < glass.midX || o.target.x - glass.minX < span / 2
    let x0 = nearLeading ? glass.minX - 6 : min(glass.maxX + 6 - span, o.ink.minX - 12)
    let crop = CGRect(x: x0, y: o.target.y - span / 2, width: span, height: span)
    let s = shot.scale
    guard let source = shot.image.cropping(to: CGRect(x: crop.minX * s, y: crop.minY * s, width: crop.width * s, height: crop.height * s).integral) else { return }
    let zoom: CGFloat = 6
    let size = CGSize(width: crop.width * zoom, height: crop.height * zoom + 70)
    let image = UIGraphicsImageRenderer(size: size).image { context in
      let cg = context.cgContext
      UIColor.black.setFill()
      cg.fill(CGRect(origin: .zero, size: size))
      cg.interpolationQuality = .none
      UIImage(cgImage: source).draw(in: CGRect(x: 0, y: 0, width: crop.width * zoom, height: crop.height * zoom))
      func local(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - crop.minX) * zoom, y: (p.y - crop.minY) * zoom) }
      cg.saveGState()
      cg.translateBy(x: -crop.minX * zoom, y: -crop.minY * zoom)
      cg.scaleBy(x: zoom, y: zoom)
      let path = outline.path()
      path.lineWidth = 2 / zoom
      UIColor.systemTeal.setStroke()
      path.stroke()
      cg.restoreGState()
      // The end-cap's centre: a crosshair across the whole crop, faint, and a bold one.
      let t = local(o.target)
      UIColor.systemYellow.withAlphaComponent(0.35).setStroke()
      cg.setLineWidth(1)
      cg.move(to: CGPoint(x: t.x, y: 0)); cg.addLine(to: CGPoint(x: t.x, y: crop.height * zoom))
      cg.move(to: CGPoint(x: 0, y: t.y)); cg.addLine(to: CGPoint(x: crop.width * zoom, y: t.y))
      cg.strokePath()
      UIColor.systemYellow.setStroke()
      cg.setLineWidth(3)
      cg.move(to: CGPoint(x: t.x - 16, y: t.y)); cg.addLine(to: CGPoint(x: t.x + 16, y: t.y))
      cg.move(to: CGPoint(x: t.x, y: t.y - 16)); cg.addLine(to: CGPoint(x: t.x, y: t.y + 16))
      cg.strokePath()
      // The ink nearest the curve, and the way out to it.
      let n = local(o.nearest)
      UIColor.systemOrange.setFill()
      cg.fillEllipse(in: CGRect(x: n.x - 4, y: n.y - 4, width: 8, height: 8))
      // The optical centre.
      let c = local(o.centre)
      UIColor.black.setFill()
      cg.fillEllipse(in: CGRect(x: c.x - 9, y: c.y - 9, width: 18, height: 18))
      UIColor.systemPink.setFill()
      cg.fillEllipse(in: CGRect(x: c.x - 7, y: c.y - 7, width: 14, height: 14))
      let font = UIFont.monospacedSystemFont(ofSize: 17, weight: .semibold)
      (name as NSString).draw(at: CGPoint(x: 10, y: crop.height * zoom + 8), withAttributes: [.font: font, .foregroundColor: UIColor.white])
      (o.description as NSString).draw(at: CGPoint(x: 10, y: crop.height * zoom + 36), withAttributes: [.font: font, .foregroundColor: UIColor.systemYellow])
    }
    try? FileManager.default.createDirectory(at: Self.output, withIntermediateDirectories: true)
    try? image.pngData()?.write(to: Self.output.appendingPathComponent("\(name).png"))
  }
}

/// The capsule's accessibility label for its counts.
private struct BackgroundWorkLabel {
  let agents: Int
  let shells: Int
  var text: String {
    var groups: [String] = []
    if agents > 0 { groups.append("\(agents) subagent" + (agents == 1 ? "" : "s")) }
    if shells > 0 { groups.append("\(shells) shell" + (shells == 1 ? "" : "s")) }
    return groups.joined(separator: " · ")
  }
}

extension CGRect {
  fileprivate var center: CGPoint { CGPoint(x: midX, y: midY) }
  fileprivate var integralDescription: String {
    String(format: "(%.1f, %.1f, %.1f × %.1f)", minX, minY, width, height)
  }
}
