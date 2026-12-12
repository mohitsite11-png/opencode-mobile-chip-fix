#if !APP_STORE
import ComposableArchitecture
import Foundation
import Sharing

/// Developer Mode problem reports (`Report a Problem` in the session menu).
/// Nothing leaves the phone unless the person presses Send. A crash on the
/// previous run is noted locally at launch so the next report includes it.
@Reducer
struct TraceUploadsFeature {
  /// A debugger stop or a UI test's terminate looks like a crash, so debug
  /// builds treat one as a crash only when a lab asks.
  nonisolated static var reportsCrashes: Bool {
#if DEBUG
    ProcessInfo.processInfo.arguments.contains("-lab-crash-report")
#else
    true
#endif
  }

  static let retryPolicy: RetryPolicy = .send

  @ObservableState
  struct State: Equatable {
    /// True when the previous run ended unexpectedly in the foreground,
    /// so the next report sent includes the previous run's timeline.
    var crashedLastRun = false
    var report: Report?
    /// Whether the report reached its session, shown for a moment over the
    /// sheet, or over Home once the sheet is closed.
    var toast: Toast?
    /// Active Team Feedback enrollment, restored from Keychain on launch.
    var teamEnrollment: TeamFeedbackEnrollment?
    /// Join Team Feedback confirmation or the 3-step interactive tutorial.
    var teamSheet: TeamSheet?

    enum TeamSheet: Equatable, Identifiable {
      case invite(TeamFeedbackInvite)
      case tutorial(Tutorial)

      var id: String {
        switch self {
        case let .invite(invite): "invite-\(invite.memberID)"
        case let .tutorial(tutorial): "tutorial-\(tutorial.enrollment.memberID)"
        }
      }
    }

    struct Tutorial: Equatable {
      enum Step: Int, CaseIterable, Equatable, Comparable {
        case holdThreeFingers = 1
        case talkTapAndDraw = 2
        case sendToTeamQueue = 3

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
      }

      var enrollment: TeamFeedbackEnrollment
      var step: Step = .holdThreeFingers
      var isRecordingPractice = false
      var practiceSubmitted = false
    }

    enum Toast: Equatable {
      case sentToSession
      case sessionFailed

      var message: String {
        switch self {
        case .sentToSession: "Sent to session"
        case .sessionFailed: "Couldn’t send to session"
        }
      }
    }

    struct Report: Equatable, Identifiable {
      var id: UUID
      var context: ProblemReportContext
      /// The session the report is also sent into, on this Home's server.
      var destination: ProblemReportDestination?
      var note = ""
      var includesScreenshot = false
      var phase: Phase = .composing
      var copiedReportID = false
      /// The summary reached the session, so a retry only sends the trace link.
      var deliveredToSession = false

      enum Phase: Equatable {
        case composing
        case sending
        case sent
        case failed
      }

      var shortID: String { ProblemReport.shortID(id) }
    }

    static var summaryLine: String {
      "App logs from the last \(DiagnosticsRecorder.retentionMinutes) minutes, this session’s ID, app version and device model"
    }
  }

  enum Action: Equatable {
    case task
    case reportProblemTapped(ProblemReportContext, to: ProblemReportDestination?)
    case noteChanged(String)
    case includeScreenshotChanged(Bool)
    case sendTapped
    case tryAgainTapped
    case copyReportIDTapped
    case cancelTapped
    case dismissed
    case uploaded(id: UUID, Bool)
    case sentToSession(id: UUID, Bool)
    case uploadsUnsupported(serverID: String)
    case toastExpired
    case teamInviteOpened(TeamFeedbackInvite)
    case teamAcceptTapped
    case teamNotNowTapped
    case teamTutorialStepSelected(State.Tutorial.Step)
    case teamPracticeStartTapped
    case teamPracticeSendTapped
    case teamPracticeRecordingChanged(Bool)
    case teamPracticeSubmitted
    case teamGotItTapped
    case teamSheetDismissed
    case teamReplayTutorialTapped
    case teamLeaveTapped
  }

  nonisolated enum CancelID: Hashable, Sendable {
    case upload
    case toast
  }

  static let toastDuration: Duration = .seconds(2.5)

  @Dependency(\.uuid) var uuid
  @Dependency(\.date.now) var now
  @Dependency(\.diagnostics) var diagnostics
  @Dependency(\.problemReportCapture) var capture
  @Dependency(\.traceUploader) var uploader
  @Dependency(\.haptics) var haptics
  @Dependency(\.pasteboard) var pasteboard
  @Dependency(\.openCodeClient) var openCodeClient
  @Dependency(\.continuousClock) var clock
  @Dependency(\.teamFeedback) var teamFeedback

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .task:
        if Self.reportsCrashes, diagnostics.takeUnexpectedEnd() {
          state.crashedLastRun = true
        }
        if let enrollment = teamFeedback.loadEnrollment() {
          state.teamEnrollment = enrollment
          let practice = if case .tutorial = state.teamSheet { true } else { false }
          teamFeedback.activate(enrollment, practice)
        }
        if let invite = teamFeedback.takeLaunchInvite() {
          state.teamSheet = .invite(invite)
        }
        return .none

      case let .reportProblemTapped(context, destination):
        guard uploader.isEnabled() else { return .none }
        state.report = State.Report(id: uuid(), context: context, destination: destination)
        return .none

      case let .noteChanged(note):
        guard state.report?.phase == .composing || state.report?.phase == .failed else { return .none }
        state.report?.note = note
        return .none

      case let .includeScreenshotChanged(isOn):
        guard state.report?.phase == .composing || state.report?.phase == .failed else { return .none }
        state.report?.includesScreenshot = isOn
        return .none

      case .sendTapped, .tryAgainTapped:
        return sendReport(&state)

      case let .uploaded(id, ok):
        guard state.report?.id == id, state.report?.phase == .sending else { return .none }
        if ok {
          state.crashedLastRun = false
          state.report?.phase = .sent
        } else if state.report?.destination == nil || state.report?.deliveredToSession == true {
          state.report?.phase = .failed
        }
        // Otherwise the summary is still on its way to the session: Try Again
        // waits for it (`sentToSession`), so a retry can't race it.
        return .none

      case let .sentToSession(id, ok):
        if state.report?.id == id {
          if ok { state.report?.deliveredToSession = true }
          if state.report?.phase == .sending { state.report?.phase = .failed }
        }
        state.toast = ok ? .sentToSession : .sessionFailed
        haptics.play(ok ? .success : .error)
        return .run { [clock] send in
          try await clock.sleep(for: Self.toastDuration)
          await send(.toastExpired)
        }
        .cancellable(id: CancelID.toast, cancelInFlight: true)

      case let .uploadsUnsupported(serverID):
        @Shared(.uploadUnsupportedServerIDs) var unsupported
        if !unsupported.contains(serverID) { $unsupported.withLock { _ = $0.insert(serverID) } }
        return .none

      case .toastExpired:
        state.toast = nil
        return .none

      case .copyReportIDTapped:
        guard let shortID = state.report?.shortID, state.report?.phase == .sent else { return .none }
        state.report?.copiedReportID = true
        haptics.play(.tap)
        return .run { [pasteboard] _ in
          await pasteboard.setString(shortID)
        }

      case .cancelTapped, .dismissed:
        guard let report = state.report else { return .none }
        state.report = nil
        // Once uploaded, closing the sheet lets the session message finish.
        return report.phase == .sent ? .none : .cancel(id: CancelID.upload)

      case let .teamInviteOpened(invite):
        state.teamSheet = .invite(invite)
        return .none

      case .teamNotNowTapped:
        guard case .invite = state.teamSheet else { return .none }
        state.teamSheet = nil
        haptics.play(.cancel)
        return .none

      case .teamAcceptTapped:
        guard case let .invite(invite) = state.teamSheet else { return .none }
        let enrollment = TeamFeedbackEnrollment(
          memberID: invite.memberID,
          memberName: invite.memberName,
          token: invite.token,
          ingestURL: invite.ingestURL,
          enrolledAt: now
        )
        @Shared(.developerMode) var developerMode = false
        if !developerMode {
          $developerMode.withLock { $0 = true }
        }
        diagnostics.developerModeChanged(true)
        if !diagnostics.isEnabled() {
          diagnostics.setEnabled(true)
        }
        teamFeedback.saveEnrollment(enrollment)
        teamFeedback.activate(enrollment, true)
        state.teamEnrollment = enrollment
        state.teamSheet = .tutorial(State.Tutorial(enrollment: enrollment))
        haptics.play(.confirm)
        AppLog.send.info("Team feedback enrolled for member \(enrollment.memberID)")
        return .none

      case let .teamTutorialStepSelected(step):
        guard case var .tutorial(tutorial) = state.teamSheet, tutorial.step != step else { return .none }
        tutorial.step = step
        state.teamSheet = .tutorial(tutorial)
        haptics.play(.selection)
        return .none

      case .teamPracticeStartTapped:
        guard case var .tutorial(tutorial) = state.teamSheet else { return .none }
        tutorial.isRecordingPractice = true
        if tutorial.step == .holdThreeFingers {
          tutorial.step = .talkTapAndDraw
        }
        state.teamSheet = .tutorial(tutorial)
        haptics.play(.tap)
        teamFeedback.startPracticeRecording()
        return .none

      case let .teamPracticeRecordingChanged(isRecording):
        guard case var .tutorial(tutorial) = state.teamSheet else { return .none }
        let wasRecording = tutorial.isRecordingPractice
        tutorial.isRecordingPractice = isRecording
        if isRecording, tutorial.step == .holdThreeFingers {
          tutorial.step = .talkTapAndDraw
        } else if wasRecording, !isRecording, tutorial.step < .sendToTeamQueue {
          tutorial.step = .sendToTeamQueue
        }
        state.teamSheet = .tutorial(tutorial)
        return .none

      case .teamPracticeSendTapped, .teamPracticeSubmitted:
        guard case var .tutorial(tutorial) = state.teamSheet else { return .none }
        tutorial.step = .sendToTeamQueue
        tutorial.isRecordingPractice = false
        tutorial.practiceSubmitted = true
        state.teamSheet = .tutorial(tutorial)
        if action == .teamPracticeSendTapped {
          haptics.play(.confirm)
          teamFeedback.stopPracticeRecording()
        }
        return .none

      case .teamGotItTapped:
        guard case let .tutorial(tutorial) = state.teamSheet else { return .none }
        finishTutorial(tutorial)
        state.teamSheet = nil
        haptics.play(.tap)
        return .none

      case .teamSheetDismissed:
        guard let sheet = state.teamSheet else { return .none }
        if case let .tutorial(tutorial) = sheet {
          finishTutorial(tutorial)
        }
        state.teamSheet = nil
        return .none

      case .teamReplayTutorialTapped:
        guard let enrollment = state.teamEnrollment ?? teamFeedback.loadEnrollment() else { return .none }
        state.teamEnrollment = enrollment
        teamFeedback.activate(enrollment, true)
        state.teamSheet = .tutorial(State.Tutorial(enrollment: enrollment))
        haptics.play(.tap)
        return .none

      case .teamLeaveTapped:
        guard state.teamEnrollment != nil || teamFeedback.loadEnrollment() != nil else { return .none }
        let previousMember = state.teamEnrollment?.memberID ?? "enrolled"
        state.teamEnrollment = nil
        state.teamSheet = nil
        teamFeedback.clearEnrollment()
        teamFeedback.deactivate()
        haptics.play(.confirm)
        AppLog.send.info("Team feedback left for member \(previousMember)")
        return .none
      }
    }
  }

  private func finishTutorial(_ tutorial: State.Tutorial) {
    if tutorial.isRecordingPractice {
      teamFeedback.stopPracticeRecording()
    }
    teamFeedback.activate(tutorial.enrollment, false)
  }

  private func sendReport(_ state: inout State) -> Effect<Action> {
    guard uploader.isEnabled(),
          var report = state.report,
          report.phase == .composing || report.phase == .failed
    else { return .none }
    report.phase = .sending
    report.copiedReportID = false
    state.report = report
    haptics.play(.confirm)
    let snapshot = report
    @Shared(.uploadUnsupportedServerIDs) var unsupported
    let attaches = report.destination.map { !unsupported.contains($0.server.persistenceID) } ?? false
    let crashedLastRun = state.crashedLastRun
    let at = now
    return .run { [diagnostics, capture, uploader, openCodeClient] send in
      let screenshot = snapshot.includesScreenshot ? await capture.screenshot() : nil
      let bundle = await ProblemReportsBuild.make(
        id: snapshot.id,
        note: snapshot.note,
        crashedLastRun: crashedLastRun,
        context: snapshot.context,
        now: at,
        screenshot: screenshot,
        diagnostics: diagnostics
      )
      let ok = await NetworkRetry.$policy.withValue(NetworkRetry.currentPolicy(default: Self.retryPolicy)) {
        await uploader.upload(bundle)
      }
      await send(.uploaded(id: snapshot.id, ok))
      guard let destination = snapshot.destination else { return }
      let shortID = ProblemReport.shortID(snapshot.id)
      let text: String
      var files: [OpenCodeFileReference] = []
      if snapshot.deliveredToSession {
        guard ok else { return }
        text = ProblemReportBuilder.sessionTraceFollowUp(bundle.report, traceURL: await uploader.traceURL(snapshot.id))
      } else {
        let traceURL = ok ? await uploader.traceURL(snapshot.id) : nil
        // The full report goes as a file, through the composer's upload, so
        // the agent reads it with its tools; inline when the server can't.
        let attached = attaches ? await Self.uploadAttachment(bundle, to: destination, client: openCodeClient) : .failed
        switch attached {
        case let .uploaded(file):
          files = [file]
          text = ProblemReportBuilder.sessionMessageWithAttachment(bundle, traceURL: traceURL)
        case .unsupported, .failed:
          if case .unsupported = attached {
            await send(.uploadsUnsupported(serverID: destination.server.persistenceID))
          }
          text = ProblemReportBuilder.sessionMessage(bundle, traceURL: traceURL)
        }
      }
      // Made from the report's ID, so the server admits each message once.
      let messageID = ProblemReportBuilder.sessionMessageID(snapshot.id, followUp: snapshot.deliveredToSession)
      let sent: Result<String, OpenCodeClientError> = await NetworkRetry.$policy.withValue(NetworkRetry.currentPolicy(default: Self.retryPolicy)) {
        do throws(OpenCodeClientError) {
          return .success(try await openCodeClient.sendPromptConfirming(destination.server, destination.sessionID, text, .queue, files: files, messageID: messageID))
        } catch {
          return .failure(error)
        }
      }
      switch sent {
      case let .success(messageID):
        AppLog.send.info("Problem report \(shortID) sent to \(destination.sessionID) as \(messageID): \(text.count) characters, \(files.count) files, uploaded \(ok)")
      case let .failure(error):
        AppLog.send.error("Problem report \(shortID) couldn’t reach \(destination.sessionID): \(error.logSummary)")
      }
      await send(.sentToSession(id: snapshot.id, (try? sent.get()) != nil))
    }
    .cancellable(id: CancelID.upload, cancelInFlight: true)
  }

  enum Attachment: Sendable {
    case uploaded(OpenCodeFileReference)
    case unsupported
    case failed
  }

  /// Writes the report to a temporary file and uploads it to the session's
  /// directory the way the composer uploads a file from the + menu.
  private static func uploadAttachment(
    _ bundle: ProblemReportBundle,
    to destination: ProblemReportDestination,
    client: OpenCodeClient
  ) async -> Attachment {
    let name = ProblemReportBuilder.attachmentName(bundle.report)
    let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)-\(name)")
    defer { try? FileManager.default.removeItem(at: url) }
    guard (try? Data(ProblemReportBuilder.attachment(bundle).utf8).write(to: url, options: .atomic)) != nil else { return .failed }
    do {
      for try await event in client.uploadFile(destination.server, destination.directory, url, name) {
        if case let .finished(path) = event, !path.isEmpty {
          return .uploaded(OpenCodeFileReference(name: name, mime: "text/markdown", path: path))
        }
      }
    } catch {
      let unsupported = (error as? OpenCodeClientError)?.isUnsupported == true
      AppLog.send.error("Problem report \(bundle.report.shortID) attachment \(unsupported ? "unsupported" : "failed"); sending inline")
      return unsupported ? .unsupported : .failed
    }
    return .failed
  }
}

nonisolated enum ProblemReportsBuild {
  /// Off the main actor: the timeline and the previous run can be a few hundred KB.
  @concurrent
  static func make(
    id: UUID,
    note: String = "",
    crashedLastRun: Bool = false,
    context: ProblemReportContext,
    device: ProblemReportDevice? = nil,
    now: Date,
    screenshot: Data?,
    diagnostics: DiagnosticsClient
  ) async -> ProblemReportBundle {
    var resolvedDevice = device ?? ProblemReportDevice.current
    if device == nil {
      resolvedDevice.liveActivities = diagnostics.liveActivities()
    }
    return ProblemReportBuilder.make(
      id: id,
      note: note,
      crashedLastRun: crashedLastRun,
      context: context,
      device: resolvedDevice,
      now: now,
      events: diagnostics.timeline(),
      appLog: diagnostics.appLog(),
      previousRun: diagnostics.previousRunEvents(),
      screenshot: screenshot,
      motionJumps: diagnostics.motionJumps()
    )
  }
}

/// Where a report is also sent: its session, or Home's most recent one, on
/// Home's server.
nonisolated struct ProblemReportDestination: Equatable, Sendable {
  var server: OpenCodeServer
  var sessionID: String
  /// The session's directory, where the attachment uploads (as the composer's do).
  var directory: String? = nil
}

/// Uploads a trace under this iPhone's Developer Mode owner key.
nonisolated struct TraceUploader: Sendable {
  var isEnabled: @Sendable () -> Bool
  var upload: @Sendable (ProblemReportBundle) async -> Bool
  /// The uploaded trace's page (owner key included: never log it).
  var traceURL: @Sendable (UUID) async -> URL = { id in DeveloperMode.base.appending(path: "t/\(id.uuidString)") }
}

nonisolated extension TraceUploader: DependencyKey {
  static let liveValue = Self(
    isEnabled: { DeveloperMode.isEnabled },
    upload: { bundle in await DeveloperMode.upload(bundle) },
    traceURL: { id in await DeveloperMode.traceURL(id) }
  )
  static let testValue = Self(isEnabled: { false }, upload: { _ in false })
}

nonisolated extension DependencyValues {
  var traceUploader: TraceUploader {
    get { self[TraceUploader.self] }
    set { self[TraceUploader.self] = newValue }
  }
}

/// The app window at the moment of a trace, as a JPEG.
nonisolated struct ProblemReportCapture: Sendable {
  var screenshot: @Sendable () async -> Data?
}

nonisolated extension ProblemReportCapture: DependencyKey {
  static let liveValue = Self(screenshot: { await ScreenCaptureFeedback.capture(in: WindowSnapshot.keyWindow?.windowScene, optional: { WindowSnapshot.jpeg() }) })
  static let testValue = Self(screenshot: { nil })
}

nonisolated extension DependencyValues {
  var problemReportCapture: ProblemReportCapture {
    get { self[ProblemReportCapture.self] }
    set { self[ProblemReportCapture.self] = newValue }
  }
}
#endif
