import Foundation

/// A deterministic, seeded scenario that replays an exact sequence of preset
/// loads and timed actions in a Tuning Playground and records a full frame-by-
/// frame `MotionCaptureWire`.
nonisolated struct PlaygroundScenario: Codable, Equatable, Identifiable, Sendable {
  struct Step: Codable, Equatable, Sendable {
    /// Milliseconds from the start of the scenario (at 1× time scale).
    var atMs: Int
    /// Action name (`stream`, `promote`, `tools`, `send`, `disclosures`,
    /// `jump`, `new`, `permission`, `question`, `call`, `dictation`,
    /// `transcriptPreset`, `drawerPreset`, `drawerToggle`, `composerState`).
    var action: String
    var value: String?
    var key: String?
    var flag: Bool?

    init(atMs: Int, action: String, value: String? = nil, key: String? = nil, flag: Bool? = nil) {
      self.atMs = atMs
      self.action = action
      self.value = value
      self.key = key
      self.flag = flag
    }
  }

  var id: String
  var title: String
  var description: String
  var playground: TuningPlayground
  var seed: UInt64
  var initialPreset: String
  var tunables: [String: TuneValue]?
  var timeScale: Double?
  var eventSpeed: Double?
  var durationMs: Int
  var steps: [Step]

  /// Deterministic anchor date derived from `seed`, so `timestampID` and
  /// relative day/time stamps produce identical IDs and heights on every build.
  static func baseDate(seed: UInt64) -> Date {
    // 2026-10-13T16:41:00Z + deterministic offset in 0..<3600s
    let offset = Double(seed % 3_600)
    return Date(timeIntervalSince1970: 1_791_909_660 + offset)
  }
}
