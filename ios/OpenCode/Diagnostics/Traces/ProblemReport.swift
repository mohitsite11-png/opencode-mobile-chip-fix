import CryptoKit
import Foundation

/// Where the app was. No credentials or server addresses: the server is
/// identified by its persistence ID and the session by its ID.
nonisolated struct ProblemReportContext: Codable, Equatable, Sendable {
  var sessionID: String?
  var serverID: String = ""
  var screen: String = ""
  var project: String?
  var connection: String = ""
  var call: String?
}

nonisolated struct ProblemReportDevice: Codable, Equatable, Sendable {
  var appVersion: String
  var build: String
  var distribution: String
  var system: String
  var model: String
  var liveActivities: String?

  static let current: Self = {
    let info = Bundle.main.infoDictionary ?? [:]
    let os = ProcessInfo.processInfo.operatingSystemVersion
    var system = utsname()
    uname(&system)
    let machine = withUnsafeBytes(of: system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]
    let distribution = InternalBuild.isDebug ? "Debug" : (InternalBuild.isTestFlight ? "TestFlight" : "App Store")
    return Self(
      appVersion: info["CFBundleShortVersionString"] as? String ?? "?",
      build: info["CFBundleVersion"] as? String ?? "?",
      distribution: distribution,
      system: "iOS \(os.majorVersion).\(os.minorVersion)" + (os.patchVersion > 0 ? ".\(os.patchVersion)" : ""),
      model: simulated.map { "\($0) (Simulator)" } ?? machine
    )
  }()
}

nonisolated struct ProblemReport: Codable, Equatable, Identifiable, Sendable {
  var id: UUID
  var createdAt: Date
  var note: String = ""
  var crashedLastRun = false
  var device: ProblemReportDevice
  var context: ProblemReportContext
  /// The last few telling timeline lines, for the readable summary.
  var highlights: [String] = []

  var title: String {
    crashedLastRun ? "Problem report (after crash)" : "Problem report"
  }

  /// The ID the sheet shows and copies.
  var shortID: String { Self.shortID(id) }

  static func shortID(_ id: UUID) -> String {
    String(id.uuidString.prefix(8)).lowercased()
  }
}

/// A report and its files, each already within its share of the size budget.
nonisolated struct ProblemReportBundle: Equatable, Sendable {
  var report: ProblemReport
  var files: [String: Data]

  enum File {
    static let timelineText = "timeline.txt"
    static let timelineJSON = "timeline.json"
    static let appLog = "app-log.txt"
    static let previousRun = "previous-run.txt"
    static let screenshot = "screenshot.jpg"
    static let motionJumps = "motion-jumps.json"
    static let motionJumpsText = "motion-jumps.txt"
  }
}

nonisolated enum ProblemReportBuilder {
  /// The whole bundle stays under 2 MB.
  static let screenshotLimit = 600_000
  static let timelineJSONLimit = 700_000
  static let timelineTextLimit = 300_000
  static let appLogLimit = 300_000
  static let previousRunLimit = 150_000
  static let motionJumpsLimit = 200_000
  static let motionJumpsTextLimit = 40_000
  /// The previous run is attached when it ended this recently, or crashed.
  static let previousRunWindow: TimeInterval = 900

  static func make(
    id: UUID,
    note: String = "",
    crashedLastRun: Bool = false,
    context: ProblemReportContext,
    device: ProblemReportDevice,
    now: Date,
    events: [DiagnosticsEvent],
    appLog: [String] = [],
    previousRun: [DiagnosticsEvent] = [],
    screenshot: Data?,
    motionJumps: [MotionWatchEvent] = []
  ) -> ProblemReportBundle {
    var context = context
    context.serverID = safeServerID(context.serverID)
    var report = ProblemReport(
      id: id, createdAt: now, note: note, crashedLastRun: crashedLastRun,
      device: device, context: context
    )
    let recorded = crashedLastRun && !previousRun.isEmpty ? previousRun + events : events
    report.highlights = highlights(in: recorded)
    var files: [String: Data] = [:]
    files[ProblemReportBundle.File.timelineText] = Data(tail(DiagnosticsRecorder.exportText(recorded, wallClock: true), limit: timelineTextLimit).utf8)
    files[ProblemReportBundle.File.timelineJSON] = boundedJSON(recorded, limit: timelineJSONLimit)
    if !appLog.isEmpty {
      files[ProblemReportBundle.File.appLog] = Data(tail(appLog.joined(separator: "\n") + "\n", limit: appLogLimit).utf8)
    }
    if let last = previousRun.last, crashedLastRun || now.timeIntervalSince(last.wallDate) <= previousRunWindow {
      files[ProblemReportBundle.File.previousRun] = Data(tail(DiagnosticsRecorder.exportText(previousRun, wallClock: true), limit: previousRunLimit).utf8)
    }
    if let screenshot, screenshot.count <= screenshotLimit {
      files[ProblemReportBundle.File.screenshot] = screenshot
    }
    if !motionJumps.isEmpty {
      files[ProblemReportBundle.File.motionJumps] = boundedMotionJumpsJSON(motionJumps, limit: motionJumpsLimit)
      files[ProblemReportBundle.File.motionJumpsText] = Data(tail(MotionWatch.exportText(motionJumps), limit: motionJumpsTextLimit).utf8)
    }
    return ProblemReportBundle(report: report, files: files)
  }

  /// Voice turns, streams, lifecycle, navigation, and failed requests: what
  /// a reader scans first. Newest last.
  static func highlights(in events: [DiagnosticsEvent], count: Int = 15) -> [String] {
    let telling = events.filter { event in
      switch event.kind {
      case .voice, .stream, .lifecycle, .navigation: true
      case .requestEnd: (event.errorCategory != nil && event.errorCategory != .cancelled) || (event.statusCode ?? 200) >= 400
      case .mark: event.name.hasPrefix("motion_jump_")
      case .requestStart, .networkMetrics: false
      }
    }
    let text = DiagnosticsRecorder.exportText(Array(telling.suffix(count)), wallClock: true)
    return text.split(separator: "\n", omittingEmptySubsequences: false)
      .dropFirst(4)
      .filter { !$0.isEmpty }
      .map(String.init)
  }

  /// The readable summary uploaded with a trace.
  static func summary(_ report: ProblemReport, hasScreenshot: Bool) -> String {
    let device = report.device
    let context = report.context
    var lines = ["## OpenCode iOS: \(report.title)", ""]
    let note = report.note.trimmingCharacters(in: .whitespacesAndNewlines)
    if !note.isEmpty {
      lines += note.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }
      lines.append("")
    }
    var screen = context.screen
    if let sessionID = context.sessionID { screen += " `\(sessionID)`" }
    if let project = context.project { screen += " in \(project)" }
    lines += [
      "- Reported: \(report.createdAt.formatted(.iso8601))",
      "- App: \(device.appVersion) (\(device.build)), \(device.distribution)",
      "- Device: \(device.model), \(device.system)",
    ]
    if let sessionID = context.sessionID { lines.append("- Session: `\(sessionID)`") }
    if !context.serverID.isEmpty { lines.append("- Server ID: `\(safeServerID(context.serverID))`") }
    lines += [
      "- Screen: \(screen)",
      "- Connection: \(context.connection)",
    ]
    if report.crashedLastRun { lines.append("- Previous run: ended unexpectedly") }
    if let call = context.call { lines.append("- Call: \(call)") }
    if let liveActivities = device.liveActivities { lines.append("- Live Activities: \(liveActivities)") }
    if !hasScreenshot { lines.append("- Screenshot: none") }
    if !report.highlights.isEmpty {
      lines += ["", report.crashedLastRun ? "Recent timeline (including previous run):" : "Recent timeline:", "```text"]
      lines += report.highlights
      lines.append("```")
    }
    return lines.joined(separator: "\n")
  }

  /// What a report sends into its session: a header line like a Scrawl
  /// capture's, so the agent knows what it is, then the uploaded summary.
  /// `traceURL` is nil when the upload failed.
  static func sessionMessage(_ bundle: ProblemReportBundle, traceURL: URL?) -> String {
    let hasScreenshot = bundle.files[ProblemReportBundle.File.screenshot] != nil
    let header = sessionMessageHeader(bundle, traceURL: traceURL, failedFallback: "The trace upload failed, so only this summary arrived.")
    return (header + ["", summary(bundle.report, hasScreenshot: hasScreenshot)]).joined(separator: "\n")
  }

  private static func sessionMessageHeader(_ bundle: ProblemReportBundle, traceURL: URL?, failedFallback: String) -> [String] {
    let report = bundle.report
    let device = report.device
    let hasScreenshot = bundle.files[ProblemReportBundle.File.screenshot] != nil
    let traceLine = traceURL.map { "Trace (timeline, app log\(hasScreenshot ? ", screenshot" : "")): \($0.absoluteString)" } ?? failedFallback
    return [
      "[problem report \(report.shortID) · \(device.model) · OpenCode iOS \(device.appVersion) (\(device.build))]",
      "Sent from Report a Problem in the OpenCode iOS app (Developer Mode). Report ID: \(report.id.uuidString)",
      traceLine,
    ]
  }

  /// A server key as reports carry it: a persistence ID ("user|https://host")
  /// becomes its short hash, so no address or username leaves the phone.
  static func safeServerID(_ serverID: String) -> String {
    serverID.contains("|") || serverID.contains("://") ? ShareConversation.serverKey(for: serverID) : serverID
  }

  /// The session message's ID, made from the report's, so a retry of the same
  /// message is admitted once. The summary and the follow-up link differ.
  static func sessionMessageID(_ id: UUID, followUp: Bool) -> String {
    let digest = SHA256.hash(data: Data("problem-report:\(id.uuidString):\(followUp ? "link" : "summary")".utf8))
    return "msg_" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
  }

  /// The report attached to its session message: the summary, then the
  /// timeline, app log, previous run and Motion Watch jumps it carries.
  static func attachmentName(_ report: ProblemReport) -> String {
    "report-\(report.shortID).md"
  }

  static func attachment(_ bundle: ProblemReportBundle) -> String {
    let hasScreenshot = bundle.files[ProblemReportBundle.File.screenshot] != nil
    var sections = [summary(bundle.report, hasScreenshot: hasScreenshot)]
    let files: [(String, String)] = [
      ("Timeline", ProblemReportBundle.File.timelineText),
      ("App log", ProblemReportBundle.File.appLog),
      ("Previous run", ProblemReportBundle.File.previousRun),
      ("Motion Watch jumps", ProblemReportBundle.File.motionJumpsText),
    ]
    for (title, name) in files {
      guard let data = bundle.files[name], !data.isEmpty else { continue }
      sections.append("## \(title)\n\n```text\n\(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines))\n```")
    }
    return sections.joined(separator: "\n\n") + "\n"
  }

  /// The short message that carries the attachment: the header line, the
  /// note, the report ID and the trace link. The model also reads the
  /// attachment's path, which `OpenCodePromptPresentation` appends.
  static func sessionMessageWithAttachment(_ bundle: ProblemReportBundle, traceURL: URL?) -> String {
    let report = bundle.report
    var lines = sessionMessageHeader(
      bundle,
      traceURL: traceURL,
      failedFallback: "The trace upload failed; the attached report is the only copy."
    )
    let note = report.note.trimmingCharacters(in: .whitespacesAndNewlines)
    if !note.isEmpty {
      lines.append("")
      lines += note.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }
    }
    lines += ["", "The full report (device, build, screen, timeline and app log) is attached as \(attachmentName(report)); read it with your file tools."]
    return lines.joined(separator: "\n")
  }

  /// Sent after a retry uploads a report whose summary already reached the session.
  static func sessionTraceFollowUp(_ report: ProblemReport, traceURL: URL) -> String {
    "[problem report \(report.shortID) · trace uploaded]\nThe retry uploaded the trace for report \(report.id.uuidString): \(traceURL.absoluteString)"
  }

  /// The end of `text` within `limit` UTF-8 bytes, cut at a line.
  static func tail(_ text: String, limit: Int) -> String {
    guard text.utf8.count > limit else { return text }
    let bytes = Array(text.utf8.suffix(limit))
    let start = bytes.firstIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? 0
    return "… (earlier lines omitted)\n" + String(decoding: bytes[start...], as: UTF8.self)
  }

  /// The newest events whose JSON fits `limit`.
  static func boundedJSON(_ events: [DiagnosticsEvent], limit: Int) -> Data {
    var kept = events[...]
    var data = DiagnosticsRecorder.exportJSON(Array(kept))
    while data.count > limit, !kept.isEmpty {
      kept = kept.dropFirst(max(1, kept.count / 4))
      data = DiagnosticsRecorder.exportJSON(Array(kept))
    }
    return data
  }

  /// The newest Motion Watch jumps (with their 2 s frame traces) whose JSON fits `limit`.
  /// When trimming a single jump's frame list, removes frames farthest from
  /// `only.frame` first so the jump frame itself and its immediate neighbors stay intact.
  static func boundedMotionJumpsJSON(_ events: [MotionWatchEvent], limit: Int) -> Data {
    var kept = events[...]
    var data = MotionWatch.exportJSON(Array(kept))
    while data.count > limit, !kept.isEmpty {
      if kept.count == 1, var only = kept.first, only.frames.count > 1 {
        let removeCount = max(1, only.frames.count / 4)
        for _ in 0..<removeCount where only.frames.count > 1 {
          let firstDist = abs((only.frames.first?.index ?? only.frame) - only.frame)
          let lastDist = abs((only.frames.last?.index ?? only.frame) - only.frame)
          if firstDist >= lastDist, only.frames.first?.index != only.frame {
            only.frames.removeFirst()
          } else if only.frames.last?.index != only.frame {
            only.frames.removeLast()
          } else {
            break
          }
        }
        kept = [only][...]
      } else {
        kept = kept.dropFirst(max(1, kept.count / 2))
      }
      data = MotionWatch.exportJSON(Array(kept))
    }
    return data
  }
}
