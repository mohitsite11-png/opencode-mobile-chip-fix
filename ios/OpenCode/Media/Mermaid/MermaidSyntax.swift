import CryptoKit
import Foundation
import Synchronization

nonisolated enum MermaidTheme: String, Sendable, CaseIterable {
  case light, dark
}

/// What a rendered diagram is cached under: its source, its theme, and the
/// width it was drawn for (0 for the diagram itself, before any drawing).
nonisolated struct MermaidCacheKey: Hashable, Sendable {
  let sourceHash: String
  let theme: MermaidTheme
  let width: Int

  init(source: String, theme: MermaidTheme, width: CGFloat = 0) {
    sourceHash = MermaidSyntax.hash(source)
    self.theme = theme
    self.width = Int(width.rounded())
  }

  var diagram: MermaidCacheKey { MermaidCacheKey(sourceHash: sourceHash, theme: theme, width: 0) }

  private init(sourceHash: String, theme: MermaidTheme, width: Int) {
    self.sourceHash = sourceHash
    self.theme = theme
    self.width = width
  }

  var string: String { "\(sourceHash)|\(theme.rawValue)|\(width)" }
}

nonisolated enum MermaidSyntax {
  /// The first 16 bytes of the source's SHA-256 in hex, worked out once per
  /// source: a card asks for its keys on every body.
  static func hash(_ source: String) -> String {
    if let known = hashes.withLock({ $0[source] }) { return known }
    let digits = Array("0123456789abcdef".utf8)
    var hex: [UInt8] = []
    hex.reserveCapacity(32)
    for byte in SHA256.hash(data: Data(source.utf8)).prefix(16) {
      hex.append(digits[Int(byte >> 4)])
      hex.append(digits[Int(byte & 0x0f)])
    }
    let hash = String(decoding: hex, as: UTF8.self)
    hashes.withLock { hashes in
      if hashes.count >= 128 { hashes.removeAll(keepingCapacity: true) }
      hashes[source] = hash
    }
    hashRuns.add(1, ordering: .relaxed)
    return hash
  }

  private static let hashes = Mutex<[String: String]>([:])
  private static let hashRuns = Atomic<Int>(0)
  /// SHA-256s worked out, for tests.
  static var hashCount: Int { hashRuns.load(ordering: .relaxed) }

  /// The diagram's kind from its first statement, for VoiceOver: “Flowchart”,
  /// “Sequence diagram”. Nil when the source doesn't name a known kind.
  static func diagramType(_ source: String) -> String? {
    var inFrontMatter = false
    for (index, line) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed == "---" {
        if index == 0 || inFrontMatter { inFrontMatter.toggle(); continue }
      }
      if inFrontMatter || trimmed.isEmpty || trimmed.hasPrefix("%%") { continue }
      let keyword = trimmed.prefix { !$0.isWhitespace && $0 != ";" && $0 != ":" && $0 != "{" }
      return names[keyword.lowercased()]
    }
    return nil
  }

  private static let names: [String: String] = [
    "flowchart": "Flowchart", "flowchart-elk": "Flowchart", "graph": "Flowchart",
    "sequencediagram": "Sequence diagram",
    "classdiagram": "Class diagram", "classdiagram-v2": "Class diagram",
    "statediagram": "State diagram", "statediagram-v2": "State diagram",
    "erdiagram": "Entity relationship diagram",
    "journey": "User journey",
    "gantt": "Gantt chart",
    "pie": "Pie chart",
    "quadrantchart": "Quadrant chart",
    "requirementdiagram": "Requirement diagram",
    "gitgraph": "Git graph",
    "c4context": "C4 diagram", "c4container": "C4 diagram", "c4component": "C4 diagram",
    "c4dynamic": "C4 diagram", "c4deployment": "C4 diagram",
    "mindmap": "Mind map",
    "timeline": "Timeline",
    "zenuml": "Sequence diagram",
    "sankey": "Sankey diagram", "sankey-beta": "Sankey diagram",
    "xychart": "XY chart", "xychart-beta": "XY chart",
    "block": "Block diagram", "block-beta": "Block diagram",
    "packet": "Packet diagram", "packet-beta": "Packet diagram",
    "kanban": "Kanban board",
    "architecture": "Architecture diagram", "architecture-beta": "Architecture diagram",
    "radar-beta": "Radar chart",
    "treemap-beta": "Treemap",
  ]
}
