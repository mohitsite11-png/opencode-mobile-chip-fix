import UIKit
import XCTest

extension XCTestCase {
  /// Puts the file tests' files in On My iPhone, so they never depend on how
  /// a simulator was set up. The simulator's runner reaches the device's
  /// shared `group.com.apple.FileProvider.LocalStorage` container directly.
  func seedOnMyiPhone() throws {
    let fileManager = FileManager.default
    var data = URL(fileURLWithPath: NSHomeDirectory())
    while data.lastPathComponent != "data", data.pathComponents.count > 1 { data.deleteLastPathComponent() }
    let groups = data.appendingPathComponent("Containers/Shared/AppGroup")
    let storage = try XCTUnwrap(
      try fileManager.contentsOfDirectory(at: groups, includingPropertiesForKeys: nil).first { group in
        let metadata = NSDictionary(contentsOf: group.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist"))
        return metadata?["MCMMetadataIdentifier"] as? String == "group.com.apple.FileProvider.LocalStorage"
      },
      "The simulator's On My iPhone container"
    ).appendingPathComponent("File Provider Storage")
    try fileManager.createDirectory(at: storage, withIntermediateDirectories: true)
    func place(_ name: String, bytes: Int, contents: () -> Data) throws {
      let url = storage.appendingPathComponent(name)
      if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size == bytes { return }
      try contents().write(to: url)
      XCTAssertEqual(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes, name)
    }
    let swift = Data("import SwiftUI\n\nstruct SessionView: View {\n  var body: some View { Text(\"UI\") }\n}\n".utf8)
    try place("SessionView.swift", bytes: swift.count) { swift }
    try place("training-data.zip", bytes: 24 * 1024 * 1024) { Data(count: 24 * 1024 * 1024) }
    // `mkfile -n 210m`: 220.2 MB.
    try place("big-recording.mov", bytes: 210 * 1024 * 1024) { Data(count: 210 * 1024 * 1024) }
    let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
      context.beginPage()
      ("Q3 Launch Report" as NSString).draw(at: CGPoint(x: 72, y: 72), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 24)])
    }
    let report = storage.appendingPathComponent("Q3 Launch Report.pdf")
    if !fileManager.fileExists(atPath: report.path) { try pdf.write(to: report) }
  }
}

extension FixtureUITestCase {
  /// + → Files → On My iPhone, then select each named file and Open.
  func pickFiles(_ names: [String]) throws {
    try seedOnMyiPhone()
    tap(app.buttons["Add attachment"])
    tap(app.buttons["Files"])
    // The picker reopens where it was last left.
    let first = app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", names[0])).firstMatch
    if !first.waitForExistence(timeout: 4) {
      let browse = app.buttons.matching(identifier: "Browse").firstMatch
      if browse.waitForExistence(timeout: 3) { browse.tap() }
      let local = app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", "On My iPhone")).firstMatch
      if local.waitForExistence(timeout: 5) { local.tap() }
    }
    for name in names {
      let item = app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
      XCTAssertTrue(item.waitForExistence(timeout: 10), "Missing \(name) in On My iPhone")
      item.tap()
    }
    let open = app.buttons["Open"]
    if open.waitForExistence(timeout: 3) { open.tap() }
  }
}
