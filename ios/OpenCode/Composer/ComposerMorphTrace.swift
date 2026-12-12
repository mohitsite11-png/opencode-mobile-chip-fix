import SwiftUI

#if DEBUG
/// `-lab-glass-trace`: a morph's glass frame by frame as SwiftUI draws it,
/// with how much of its content shows, for UI tests (`composer-morph-trace`).
/// Each open or close starts a phase: `open: x,y,w,h@ms …` then the content's
/// share each time it was drawn, `open-content: 0.00@12 …`.
@MainActor
enum ComposerMorphTrace {
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-glass-trace")
  private struct Phase {
    var name: String
    var started: CFTimeInterval
    var frames: [String] = []
    var content: [String] = []
    var outgoing: [String] = []
    var marks: [String] = []
  }
  private static var phases: [String: [Phase]] = [:]
  private static var latestContentReveal: [String: Double] = [:]

  /// A new phase for `name` (`open` or `close`), from now.
  static func begin(_ name: String, phase: String) {
    latestContentReveal[name] = phase == "open" ? 0 : 1
    if MotionXRay.shared.isRecording {
      MotionXRay.shared.recordMorphBegin(name, phase: phase)
    }
    guard isEnabled else { return }
    if name == "photo-sheet", phase == "close" { PhotoReturnTrace.begin() }
    phases[name, default: []].append(Phase(name: phase, started: CACurrentMediaTime()))
    if phases[name]!.count > 12 { phases[name]!.removeFirst() }
    // Its copy over the keys (`KeyboardBandSurface`) runs on the same phases.
    if name == "photo-sheet" { begin("photo-band", phase: phase) }
  }

  /// A moment in the current phase: `marks: prepared@12.0 spring@14.1`.
  static func mark(_ name: String, _ label: String) {
    if MotionXRay.shared.isRecording {
      MotionXRay.shared.recordMorphMark(name, label: label)
    }
    guard isEnabled, var phase = phases[name]?.last else { return }
    phase.marks.append(label + String(format: "@%.1f", (CACurrentMediaTime() - phase.started) * 1000))
    phases[name]![phases[name]!.count - 1] = phase
  }

  static func record(_ name: String, rect: CGRect) {
    guard isEnabled, var phase = phases[name]?.last else { return }
    if name == "photo-sheet" { PhotoReturnTrace.sheet = rect }
    let frame = String(format: "%.1f,%.1f,%.1f,%.1f", rect.minX, rect.minY, rect.width, rect.height)
    // Every frame drawn, so a gap is a stall, not a still frame.
    guard phase.frames.count < 240 else { return }
    phase.frames.append(frame + String(format: "@%.1f", (CACurrentMediaTime() - phase.started) * 1000))
    phases[name]![phases[name]!.count - 1] = phase
  }

  /// How much of the content showed, each time it was drawn.
  static func recordContent(_ name: String, _ shown: Double) {
    latestContentReveal[name] = shown
    guard isEnabled, var phase = phases[name]?.last, phase.content.count < 240 else { return }
    phase.content.append(String(format: "%.2f", shown) + String(format: "@%.0f", (CACurrentMediaTime() - phase.started) * 1000))
    phases[name]![phases[name]!.count - 1] = phase
  }

  static func latestReveal(for name: String, fallback: CGFloat) -> CGFloat {
    latestContentReveal[name].map { CGFloat($0) } ?? fallback
  }

  /// How much of what it grew out of showed, each time it was drawn.
  static func recordOutgoing(_ name: String, _ shown: Double) {
    guard isEnabled, var phase = phases[name]?.last, phase.outgoing.count < 240 else { return }
    phase.outgoing.append(String(format: "%.2f", shown) + String(format: "@%.0f", (CACurrentMediaTime() - phase.started) * 1000))
    phases[name]![phases[name]!.count - 1] = phase
  }

  /// The latest of each phase, as `GlassMotion.frames` reads them.
  static func summary(_ name: String) -> String {
    var latest: [String: Phase] = [:]
    for phase in phases[name] ?? [] { latest[phase.name] = phase }
    let summary = latest.values.sorted { $0.started < $1.started }
      .map {
        "\($0.name): \($0.frames.joined(separator: " "))|\($0.name)-content: \($0.content.joined(separator: " "))"
          + "|\($0.name)-outgoing: \($0.outgoing.joined(separator: " "))|\($0.name)-marks: \($0.marks.joined(separator: " "))"
      }
      .joined(separator: "|")
    guard name == "photo-sheet" else { return summary }
    var band: [String: Phase] = [:]
    for phase in phases["photo-band"] ?? [] { band[phase.name] = phase }
    let bands = band.values.sorted { $0.started < $1.started }
      .map { "|band-\($0.name): \($0.frames.joined(separator: " "))" }
      .joined()
    return summary + bands + "|return-samples: " + PhotoReturnTrace.summary
  }

  /// UI tests post this Darwin notification to open and close a morph in
  /// quick succession (`ComposerMorphSurface.labSpam`).
  static let spamRequested = Notification.Name("ai.opencode.lab.morph-spam")

  static func installSpamBridge() {
    guard isEnabled else { return }
    LabDarwinNotifications.forward([spamRequested.rawValue]) { _ in spamRequested }
  }

  /// Every phase kept, oldest first, each `open@<start ms>: x,y,w,h@ms …`
  /// (frames only), for checking open and close interrupting each other.
  static func history(_ name: String) -> String {
    (phases[name] ?? []).map { "\($0.name)@" + String(format: "%.0f", $0.started * 1000) + ": \($0.frames.joined(separator: " "))" }.joined(separator: "|")
  }
}

#endif
