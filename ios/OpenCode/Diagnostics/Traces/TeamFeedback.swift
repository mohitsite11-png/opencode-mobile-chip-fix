#if !APP_STORE
import Dependencies
import Foundation
import ScrawlKit
import Synchronization

/// A per-person `opencode://team/join?member=<id>&t=<token>[&name=<Name>&url=<base>]`
/// enrollment link (also accepts `opencode-ios://`).
nonisolated struct TeamFeedbackInvite: Equatable, Sendable {
  static let defaultIngestURL = URL(string: "https://problems.kitlangton.com/api/scrawl/opencode-ios")!
  static let allowedIngestHosts: Set<String> = [
    "problems.kitlangton.com",
    "opencode-team-board.anomalyco.workers.dev",
  ]
  static let loopbackIngestHosts: Set<String> = [
    "127.0.0.1",
    "localhost",
    "::1",
    "[::1]",
  ]
  static var allowsLoopbackIngest: Bool {
#if DEBUG
    true
#else
    false
#endif
  }

  var memberID: String
  var memberName: String?
  var token: String
  var ingestURL: URL

  var displayName: String {
    Self.displayName(memberName: memberName, memberID: memberID)
  }

  var destinationHost: String {
    Self.destinationHost(for: ingestURL)
  }

  static func displayName(memberName: String?, memberID: String) -> String {
    if let memberName, !memberName.isEmpty { return memberName }
    return memberID
  }

  static func destinationHost(for ingestURL: URL) -> String {
    guard let host = ingestURL.host() else { return ingestURL.absoluteString }
    if let port = ingestURL.port {
      return "\(host):\(port)"
    }
    return host
  }

  init(memberID: String, memberName: String? = nil, token: String, ingestURL: URL = Self.defaultIngestURL) {
    self.memberID = memberID
    self.memberName = memberName
    self.token = token
    self.ingestURL = ingestURL
  }

  init?(url: URL) {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let scheme = components.scheme?.lowercased(),
          scheme == "opencode" || scheme == "opencode-ios",
          let host = components.host?.lowercased(),
          host == "team" || host == "team-feedback"
    else { return nil }
    let pathParts = components.path.split(separator: "/", omittingEmptySubsequences: true)
    guard pathParts.isEmpty || (pathParts.count == 1 && pathParts[0].lowercased() == "join") else {
      return nil
    }
    var params: [String: String] = [:]
    for item in components.queryItems ?? [] {
      if let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
        params[item.name.lowercased()] = value
      }
    }
    guard let memberRaw = params["member"] ?? params["id"],
          Self.isValidMemberID(memberRaw),
          let token = params["t"] ?? params["token"],
          Self.isValidToken(token)
    else { return nil }
    let name = params["name"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    let ingestURL: URL
    if let rawURL = params["url"] {
      guard let parsed = Self.resolveIngestURL(rawURL) else { return nil }
      ingestURL = parsed
    } else {
      ingestURL = Self.defaultIngestURL
    }
    self.init(
      memberID: memberRaw.lowercased(),
      memberName: (name?.isEmpty == false) ? name : nil,
      token: token,
      ingestURL: ingestURL
    )
  }

  private static func isValidMemberID(_ value: String) -> Bool {
    guard !value.isEmpty, value.count <= 64 else { return false }
    return value.unicodeScalars.allSatisfy { scalar in
      CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" || scalar == "."
    }
  }

  private static func isValidToken(_ value: String) -> Bool {
    guard value.count >= 8, value.count <= 256 else { return false }
    return !value.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains)
  }

  static func resolveIngestURL(_ raw: String, allowLoopback: Bool = Self.allowsLoopbackIngest) -> URL? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          !trimmed.contains("@"),
          !trimmed.contains("\\"),
          var components = URLComponents(string: trimmed),
          let scheme = components.scheme?.lowercased(),
          let host = components.host?.lowercased(),
          !host.isEmpty,
          components.percentEncodedHost?.lowercased() == host,
          components.user == nil,
          components.password == nil,
          components.query == nil,
          components.fragment == nil,
          !components.percentEncodedPath.lowercased().contains("%2f"),
          !components.percentEncodedPath.lowercased().contains("%5c"),
          !components.path.contains("..")
    else { return nil }

    let isAllowedHTTPS = scheme == "https"
      && allowedIngestHosts.contains(host)
      && (components.port == nil || components.port == 443)
    let isAllowedLoopback = allowLoopback
      && (scheme == "http" || scheme == "https")
      && loopbackIngestHosts.contains(host)
    guard isAllowedHTTPS || isAllowedLoopback else { return nil }

    components.scheme = scheme
    components.host = host
    if components.port == 443, scheme == "https" {
      components.port = nil
    }
    switch components.path {
    case "", "/", "/api/scrawl/opencode-ios", "/api/scrawl/opencode-ios/",
      "/api/scrawl/opencode-ios/ingest", "/api/scrawl/opencode-ios/ingest/":
      components.path = "/api/scrawl/opencode-ios"
    default:
      return nil
    }
    return components.url
  }
}

/// Stored in the Keychain (`dev.kitlangton.opencode.team-feedback`) once the
/// person taps Accept on Join Team Feedback. Never overwrites personal Scrawl
/// Keychain credentials (`dev.kitlangton.scrawl`).
nonisolated struct TeamFeedbackEnrollment: Codable, Equatable, Sendable {
  var memberID: String
  var memberName: String?
  var token: String
  var ingestURL: URL
  var enrolledAt: Date

  var displayName: String {
    TeamFeedbackInvite.displayName(memberName: memberName, memberID: memberID)
  }

  var destinationHost: String {
    TeamFeedbackInvite.destinationHost(for: ingestURL)
  }
}

nonisolated struct TeamFeedbackClient: Sendable {
  var loadEnrollment: @Sendable () -> TeamFeedbackEnrollment?
  var saveEnrollment: @Sendable (TeamFeedbackEnrollment) -> Void
  var clearEnrollment: @Sendable () -> Void
  var takeLaunchInvite: @Sendable () -> TeamFeedbackInvite?
  var activate: @MainActor @Sendable (TeamFeedbackEnrollment, _ practiceLane: Bool) -> Void
  var deactivate: @MainActor @Sendable () -> Void
  var startPracticeRecording: @MainActor @Sendable () -> Void
  var stopPracticeRecording: @MainActor @Sendable () -> Void
  var requestReplayTutorial: @Sendable () -> Void
  var requestLeave: @Sendable () -> Void
}

nonisolated extension TeamFeedbackClient: DependencyKey {
  static let liveValue = Self(
    loadEnrollment: { TeamFeedbackRuntime.shared.loadEnrollment() },
    saveEnrollment: { TeamFeedbackRuntime.shared.saveEnrollment($0) },
    clearEnrollment: { TeamFeedbackRuntime.shared.clearEnrollment() },
    takeLaunchInvite: { TeamFeedbackRuntime.shared.takeLaunchInvite() },
    activate: { enrollment, practiceLane in
      TeamFeedbackRuntime.shared.activate(enrollment, practiceLane: practiceLane)
    },
    deactivate: { TeamFeedbackRuntime.shared.deactivate() },
    startPracticeRecording: { TeamFeedbackRuntime.shared.startPracticeRecording() },
    stopPracticeRecording: { TeamFeedbackRuntime.shared.stopPracticeRecording() },
    requestReplayTutorial: {
      NotificationCenter.default.post(name: TeamFeedbackRuntime.replayTutorialNotification, object: nil)
    },
    requestLeave: {
      NotificationCenter.default.post(name: TeamFeedbackRuntime.leaveRequestedNotification, object: nil)
    }
  )

  static let testValue = Self(
    loadEnrollment: { nil },
    saveEnrollment: { _ in },
    clearEnrollment: {},
    takeLaunchInvite: { nil },
    activate: { _, _ in },
    deactivate: {},
    startPracticeRecording: {},
    stopPracticeRecording: {},
    requestReplayTutorial: {},
    requestLeave: {}
  )
}

nonisolated extension DependencyValues {
  var teamFeedback: TeamFeedbackClient {
    get { self[TeamFeedbackClient.self] }
    set { self[TeamFeedbackClient.self] = newValue }
  }
}

@MainActor
struct TeamFeedbackScrawlDriver {
  var isRecording: () -> Bool
  var isStarting: () -> Bool
  var serverURLs: () -> [URL]
  var setTeamEndpoint: (URL?, String?) -> Void
  var setNarration: (Bool) -> Void
  var setTimelineSupplement: ((@MainActor @Sendable ([String: Any]) async -> [String: Any])?) -> Void
  var setOnRecordingSubmitted: ((@MainActor @Sendable (URL, URL) async -> Bool)?) -> Void
  var start: () -> Void
  var stop: () -> Void
  var discard: () -> Void

  static let live = Self(
    isRecording: { Scrawl.shared.isRecording },
    isStarting: { Scrawl.shared.isStarting },
    serverURLs: { Scrawl.shared.serverURLs },
    setTeamEndpoint: { url, token in Scrawl.shared.setTeamEndpoint(url: url, token: token) },
    setNarration: { Scrawl.shared.narration = $0 },
    setTimelineSupplement: { Scrawl.shared.timelineSupplement = $0 },
    setOnRecordingSubmitted: { Scrawl.shared.onRecordingSubmitted = $0 },
    start: { Scrawl.shared.start() },
    stop: { Scrawl.shared.stop() },
    discard: { Scrawl.shared.discard() }
  )
}

nonisolated final class TeamFeedbackRuntime: Sendable {
  fileprivate static let shared = TeamFeedbackRuntime()

  static let didChangeNotification = Notification.Name("OpenCode.TeamFeedbackDidChange")
  static let practiceSubmittedNotification = Notification.Name("OpenCode.TeamFeedbackPracticeSubmitted")
  static let replayTutorialNotification = Notification.Name("OpenCode.TeamFeedbackReplayTutorial")
  static let leaveRequestedNotification = Notification.Name("OpenCode.TeamFeedbackLeaveRequested")

  private static let keychainKey = "enrollment"
  private let keychain: KeychainStorage
  private let scrawl: @MainActor @Sendable () -> TeamFeedbackScrawlDriver
  private let state = Mutex<RuntimeState>(RuntimeState())

  private struct RuntimeState {
    var pendingInvite: TeamFeedbackInvite?
    var checkedLaunchArguments = false
  }

  init(
    keychain: KeychainStorage = .live(service: "dev.kitlangton.opencode.team-feedback"),
    scrawl: @escaping @MainActor @Sendable () -> TeamFeedbackScrawlDriver = { .live }
  ) {
    self.keychain = keychain
    self.scrawl = scrawl
  }

  func takeLaunchInvite() -> TeamFeedbackInvite? {
    state.withLock { state in
      checkLaunchArgumentsIfNeeded(&state)
      let invite = state.pendingInvite
      state.pendingInvite = nil
      return invite
    }
  }

  func loadEnrollment() -> TeamFeedbackEnrollment? {
    state.withLock { checkLaunchArgumentsIfNeeded(&$0) }
    guard let data = keychain.data(for: Self.keychainKey), !data.isEmpty else { return nil }
    return try? JSONDecoder().decode(TeamFeedbackEnrollment.self, from: data)
  }

  private func checkLaunchArgumentsIfNeeded(_ state: inout RuntimeState) {
#if DEBUG
    guard !state.checkedLaunchArguments else { return }
    state.checkedLaunchArguments = true
    let process = ProcessInfo.processInfo
    if process.arguments.contains("-lab-team-feedback-reset") {
      keychain.set(Data(), for: Self.keychainKey)
    }
    if state.pendingInvite == nil {
      let raw = process.environment["OPENCODE_LAB_TEAM_INVITE_URL"]
        ?? UserDefaults.standard.string(forKey: "lab-team-invite")
      if let raw, let url = URL(string: raw), let invite = TeamFeedbackInvite(url: url) {
        state.pendingInvite = invite
      }
    }
#endif
  }

  func saveEnrollment(_ enrollment: TeamFeedbackEnrollment) {
    guard let data = try? JSONEncoder().encode(enrollment) else { return }
    keychain.set(data, for: Self.keychainKey)
    NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
  }

  func clearEnrollment() {
    keychain.set(Data(), for: Self.keychainKey)
    NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
  }

  @MainActor
  func activate(_ enrollment: TeamFeedbackEnrollment, practiceLane: Bool) {
    let driver = scrawl()
    let baseURL = TeamFeedbackInvite.resolveIngestURL(enrollment.ingestURL.absoluteString) ?? enrollment.ingestURL
    driver.setTeamEndpoint(baseURL, enrollment.token)
#if DEBUG
    if ProcessInfo.processInfo.environment["OPENCODE_LAB_SERVER_URL"] != nil {
      driver.setNarration(false)
    }
#endif
    driver.setTimelineSupplement { [enrollment, practiceLane] existing in
      await Self.makeTimelineSupplement(
        existing: existing,
        enrollment: enrollment,
        practiceLane: practiceLane
      )
    }
    driver.setOnRecordingSubmitted { [enrollment] _, _ in
      NotificationCenter.default.post(name: Self.practiceSubmittedNotification, object: nil)
#if DEBUG
      if enrollment.token.hasPrefix("pbcap_test") {
        return true
      }
#endif
      return false
    }
  }

  @MainActor
  func deactivate() {
    let driver = scrawl()
    if driver.isRecording() || driver.isStarting() {
      driver.discard()
    }
    driver.setTimelineSupplement(nil)
    driver.setOnRecordingSubmitted(nil)
    driver.setTeamEndpoint(nil, nil)
    NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
  }

  @MainActor
  func startPracticeRecording() {
    scrawl().start()
  }

  @MainActor
  func stopPracticeRecording() {
    let driver = scrawl()
    if driver.isRecording() || driver.isStarting() {
      driver.stop()
    } else {
      NotificationCenter.default.post(name: Self.practiceSubmittedNotification, object: nil)
    }
  }

  /// Builds the redacted `ProblemReportBundle` and merges it into the Scrawl
  /// timeline JSON before the recording is written and queued to the board.
  static func makeTimelineSupplement(
    existing: [String: Any],
    enrollment: TeamFeedbackEnrollment,
    practiceLane: Bool,
    reportID: UUID = UUID(),
    device: ProblemReportDevice? = nil,
    crashedLastRun: Bool = false,
    now: Date = Date(),
    diagnostics: DiagnosticsClient = .liveValue
  ) async -> [String: Any] {
    var contextDict = (existing["context"] as? [String: String]) ?? [:]
    let sessionID = contextDict["session"]
    // Never send raw server friendly names or addresses in Team Feedback.
    contextDict.removeValue(forKey: "server")
    let lane = (practiceLane || contextDict["lane"] == "test") ? "test" : "team"
    contextDict["source"] = "team-feedback"
    contextDict["lane"] = lane
    contextDict["member"] = enrollment.memberID
    if let memberName = enrollment.memberName, !memberName.isEmpty {
      contextDict["memberName"] = memberName
    }

    let screens = (existing["screens"] as? [[String: Any]]) ?? []
    let screen = screens.reversed().compactMap { $0["name"] as? String }.first { !$0.isEmpty } ?? "Session"
    let reportContext = ProblemReportContext(
      sessionID: sessionID,
      serverID: "",
      screen: screen,
      project: nil,
      connection: "Connected",
      call: nil
    )
    let bundle = await ProblemReportsBuild.make(
      id: reportID,
      note: "",
      crashedLastRun: crashedLastRun,
      context: reportContext,
      device: device,
      now: now,
      screenshot: nil,
      diagnostics: diagnostics
    )
    let reportBody = makeProblemReportPayload(bundle)

    var supplement: [String: Any] = [
      "device": bundle.report.device.model,
      "context": contextDict,
      "lane": lane,
      "member": enrollment.memberID,
      "problemReport": reportBody,
    ]
    if let changes = existing["contextChanges"] as? [[String: Any]] {
      supplement["contextChanges"] = changes.filter { ($0["key"] as? String) != "server" }
    }
    return supplement
  }

  /// Shapes the redacted `ProblemReportBundle` to match the Problems board's
  /// `problemReport` contract (`packages/server/src/scrawl.ts`, `packages/web/src/capture.ts`).
  static func makeProblemReportPayload(_ bundle: ProblemReportBundle) -> [String: Any] {
    let report = bundle.report
    let systemParts = report.device.system.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
    let systemName = systemParts.first.map(String.init) ?? "iOS"
    let systemVersion = systemParts.count > 1 ? String(systemParts[1]) : report.device.system

    let recentTimeline: [Any] = bundle.files[ProblemReportBundle.File.timelineJSON]
      .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [Any] } ?? []
    let recentLogs: [String] = bundle.files[ProblemReportBundle.File.appLog]
      .map {
        String(decoding: $0, as: UTF8.self)
          .split(separator: "\n", omittingEmptySubsequences: true)
          .map(String.init)
      } ?? []
    let motionJumps: [Any] = bundle.files[ProblemReportBundle.File.motionJumps]
      .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [Any] } ?? []

    let connectionRaw = report.context.connection.trimmingCharacters(in: .whitespacesAndNewlines)
    let connectionPhase = connectionRaw.isEmpty ? "connected" : connectionRaw.lowercased()
    var deviceDict: [String: Any] = [
      "model": report.device.model,
      "systemName": systemName,
      "systemVersion": systemVersion,
      "appVersion": report.device.appVersion,
      "build": report.device.build,
      "distribution": report.device.distribution,
    ]
    if let liveActivities = report.device.liveActivities, !liveActivities.isEmpty {
      deviceDict["liveActivities"] = liveActivities
    }

    var bundleDict: [String: Any] = [
      "device": deviceDict,
      "connection": [
        "phase": connectionPhase,
        "serverReachability": "Healthy",
      ],
      "recentTimeline": recentTimeline,
      "recentLogs": recentLogs,
      "motionJumps": motionJumps,
    ]
    if let previousRunData = bundle.files[ProblemReportBundle.File.previousRun], !previousRunData.isEmpty {
      bundleDict["previousRun"] = String(decoding: previousRunData, as: UTF8.self)
    }

    let reportMarkdown = ProblemReportBuilder.attachment(bundle).trimmingCharacters(in: .whitespacesAndNewlines)
    var payload: [String: Any] = [
      "id": report.id.uuidString,
      "createdAt": report.createdAt.formatted(.iso8601),
      "trigger": "scrawl",
      "crashedLastRun": report.crashedLastRun,
      "reportMarkdown": reportMarkdown,
      "bundle": bundleDict,
    ]
    if let sessionID = report.context.sessionID {
      payload["sessionID"] = sessionID
    }
    return payload
  }
}
#endif
