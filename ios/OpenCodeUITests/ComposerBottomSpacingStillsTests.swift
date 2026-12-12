import UIKit
import XCTest

/// Stills of each Bottom Spacing option (`composer.bottomSpacing`, p551) in
/// the lab's background-work session, its capsule above the composer, at
/// rest and with the keyboard up. Captures only:
///
///     TEST_RUNNER_COMPOSER_SPACING_STILLS=1 … -only-testing:OpenCodeUITests/ComposerBottomSpacingStillsTests
///
/// Stills and `measurements.tsv` land in `$COMPOSER_SPACING_OUT` (or
/// `.lab-output/composer-spacing/`), and in the result bundle.
@MainActor
final class ComposerBottomSpacingStillsTests: SessionLabUITestCase {
  private static let options: [(name: String, overrides: String)] = [
    ("1-today", "{}"),
    ("2-previous", #"{"composer.spacing.bottomGap":0,"composer.spacing.pillGap":10}"#),
    ("3-tight", #"{"composer.spacing.bottomGap":-18,"composer.spacing.pillGap":4}"#),
  ]

  private static let output: URL = {
    if let path = ProcessInfo.processInfo.environment["COMPOSER_SPACING_OUT"], !path.isEmpty {
      return URL(fileURLWithPath: path)
    }
    let repo = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent(".lab-output/composer-spacing")
    if (try? FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)) != nil { return repo }
    return FileManager.default.temporaryDirectory.appendingPathComponent("composer-spacing")
  }()

  override func setUp() async throws {
    guard ProcessInfo.processInfo.environment["COMPOSER_SPACING_STILLS"] == "1" else {
      throw XCTSkip("Captures for the Bottom Spacing decision")
    }
    try await super.setUp()
  }

  func testEachBottomSpacingOption() async throws {
    try FileManager.default.createDirectory(at: Self.output, withIntermediateDirectories: true)
    let corner = UIScreen.main.value(forKey: "_displayCornerRadius") as? CGFloat ?? -1
    var rows = ["option\tstate\tscreenH\tdisplayCorner\tcomposer(minY,maxY,minX,maxX,h)\tcapsule(minY,maxY,h)\tcomposerToEdge\tcapsuleToComposer\tkeyboardTop"]
    for option in Self.options {
      let hex = Data(option.overrides.utf8).map { String(format: "%02x", $0) }.joined()
      try await start(
        mode: "background-work", expectsReview: false, sessionTitle: "Session rendering lab",
        launchArguments: interfaceStyleArguments("dark") + ["-tuning-enabled", "YES", "-tuning-overrides", "<\(hex)>"]
      )
      let capsule = app.buttons["background-activity"]
      XCTAssertTrue(capsule.waitForExistence(timeout: 10))
      _ = try await fixture(path: "/lab/background-work", body: ["counts": [1, 2]])
      try await waitUntil(timeout: 8) { capsule.label.contains("2 shells") }
      let composer = app.descendants(matching: .any)["session-composer"]
      try await waitUntilStill([capsule, composer])
      try await Task.sleep(for: .seconds(1.5))
      save("\(option.name)-rest")
      rows.append(row(option.name, "rest", composer: composer.frame, capsule: capsule.frame, keyboardTop: nil, corner: corner))

      let field = app.textViews["Message"].firstMatch
      if field.waitForExistence(timeout: 3) {
        field.tapDrawn(at: .centre)
        let keyboard = app.keyboards.firstMatch
        if keyboard.waitForExistence(timeout: 5) {
          try await waitUntilStill([composer, keyboard])
          try await Task.sleep(for: .seconds(1))
          save("\(option.name)-keyboard")
          rows.append(row(option.name, "keyboard", composer: composer.frame, capsule: capsule.frame, keyboardTop: keyboard.frame.minY, corner: corner))
        }
      }
      app.terminate()
    }
    let table = rows.joined(separator: "\n") + "\n"
    try table.write(to: Self.output.appendingPathComponent("measurements.tsv"), atomically: true, encoding: .utf8)
    print("COMPOSER-SPACING\n" + table)
  }

  private func row(_ option: String, _ state: String, composer: CGRect, capsule: CGRect, keyboardTop: CGFloat?, corner: CGFloat) -> String {
    let screen = app.frame.height
    let f = { (value: CGFloat) in String(format: "%.1f", value) }
    return [
      option, state, f(screen), f(corner),
      [composer.minY, composer.maxY, composer.minX, composer.maxX, composer.height].map(f).joined(separator: ","),
      [capsule.minY, capsule.maxY, capsule.height].map(f).joined(separator: ","),
      f(screen - composer.maxY), f(composer.minY - capsule.maxY),
      keyboardTop.map { f($0 - composer.maxY) } ?? "-",
    ].joined(separator: "\t")
  }

  private func save(_ name: String) {
    let data = app.screenshot().pngRepresentation
    try? data.write(to: Self.output.appendingPathComponent("\(name).png"))
    let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
