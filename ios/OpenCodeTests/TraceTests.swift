import ComposableArchitecture
import Foundation
import ScrawlKit
import Testing
import UIKit
@testable import OpenCode

nonisolated private func temporaryDirectory() -> URL {
  FileManager.default.temporaryDirectory.appending(component: "reports-test-\(UUID().uuidString)", directoryHint: .isDirectory)
}

nonisolated private func event(_ name: String, at seconds: TimeInterval = 0, wall: Date = Date(timeIntervalSince1970: 1_000), kind: DiagnosticsEvent.Kind = .mark) -> DiagnosticsEvent {
  DiagnosticsEvent(id: UUID(), kind: kind, monotonicSeconds: seconds, wallDate: wall, name: name)
}

struct DiagnosticsJournalTests {
  @Test func rotatesWithinTwoSegmentsAndHandsTheTailToTheNextRun() throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = DiagnosticsJournal(directory: directory, segmentBytes: 4_000)
    #expect(journal.open(recording: true).endedUnexpectedly == false)
    for index in 0..<400 { journal.append(event("event_\(index)", at: Double(index))) }
    journal.flush()

    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
    let total = try files.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
    #expect(total <= 2 * 4_000)
    let written = journal.currentRunEvents()
    #expect(written.last?.name == "event_399")
    #expect(written.count < 400)

    // The next launch reads this run as its previous one, newest last.
    let next = DiagnosticsJournal(directory: directory, segmentBytes: 4_000)
    _ = next.open(recording: true)
    #expect(next.previousRunEvents().map(\.name) == written.map(\.name))
    #expect(next.currentRunEvents().isEmpty)
  }

  @Test func aRunThatEndsInTheForegroundIsUnexpected() {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = DiagnosticsJournal(directory: directory)
    _ = first.open(recording: true)
    first.append(event("launched"))
    first.markForeground()
    first.flush()
    #expect(DiagnosticsJournal(directory: directory).open(recording: true).endedUnexpectedly)

    let second = DiagnosticsJournal(directory: directory)
    _ = second.open(recording: true)
    second.append(event("launched"))
    second.markForeground()
    second.markBackground(waits: true)  // waited for, as at termination
    #expect(DiagnosticsJournal(directory: directory).open(recording: true).endedUnexpectedly == false)
  }

  @Test func recorderPersistsEventsAndForgetsThemWhenTurnedOff() {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = DiagnosticsJournal(directory: directory)
    let recorder = DiagnosticsRecorder(defaults: nil, defaultEnabled: true, journal: journal)
    #expect(recorder.isEnabled)
    recorder.recordMark("app_launch", sessionID: nil)
    journal.flush()
    #expect(journal.currentRunEvents().map(\.name) == ["app_launch"])

    recorder.setEnabled(false)
    journal.flush()
    #expect(journal.currentRunEvents().isEmpty)
    #expect(journal.previousRunEvents().isEmpty)
  }
}

struct InternalBuildTests {
  @Test func debugAndTestFlightRecordButTheAppStoreDoesNot() {
    #expect(InternalBuild.detect(isDebug: true, receiptURL: nil))
    #expect(InternalBuild.detect(isDebug: false, receiptURL: URL(fileURLWithPath: "/app/StoreKit/sandboxReceipt")))
    #expect(!InternalBuild.detect(isDebug: false, receiptURL: URL(fileURLWithPath: "/app/StoreKit/receipt")))
    #expect(!InternalBuild.detect(isDebug: false, receiptURL: nil))
  }

  @Test func recordingDefaultsOnOnlyWhereAsked() throws {
    #expect(DiagnosticsRecorder(defaults: nil, defaultEnabled: true).isEnabled)
    #expect(!DiagnosticsRecorder(defaults: nil).isEnabled)
    let suite = "diagnostics-test-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: DiagnosticsRecorder.defaultsKey)
    // Turning the toggle off sticks, even in builds that default on.
    #expect(!DiagnosticsRecorder(defaults: defaults, defaultEnabled: true).isEnabled)
  }

  @Test func voiceExcerptsFollowIncludeTranscripts() throws {
    let suite = "diagnostics-test-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let recorder = DiagnosticsRecorder(enabled: true, defaults: defaults, defaultEnabled: true)
    recorder.recordVoice("voice_user_transcript", sessionID: "ses_1", detail: "item=a", excerpt: String(repeating: "word ", count: 60))
    let first = try #require(recorder.snapshot().first)
    #expect(first.kind == .voice)
    #expect(first.excerpt?.count == DiagnosticsRecorder.excerptLimit)
    #expect(first.excerpt?.hasSuffix("…") == true)
    #expect(recorder.exportText().contains("voice_user_transcript item=a “word word"))
    recorder.setIncludesTranscripts(false)
    recorder.recordVoice("voice_user_transcript", sessionID: "ses_1", detail: "item=b", excerpt: "secret")
    let events = recorder.snapshot()
    #expect(events.map(\.kind) == [.voice, .voice])
    #expect(events.allSatisfy { $0.excerpt == nil })
    #expect(!recorder.exportText().contains("secret"))
  }
}

struct ProblemReportBundleTests {
  let device = ProblemReportDevice(appVersion: "0.1.0", build: "37", distribution: "TestFlight", system: "iOS 26.0", model: "iPhone18,2")

  @Test func bundleCarriesContextTimelineAppLogAndScreenshotWithoutSecrets() throws {
    let context = ProblemReportContext(
      sessionID: "ses_abc", serverID: "srv_persistence_1",
      screen: "Session", project: "opencode-ios",
      connection: "Connected", call: "Reconnecting… · 1 request working"
    )
    let events = [
      event("request_end", at: 1, kind: .requestEnd),
      event("voice_connected", at: 2, kind: .voice),
      event("voice_dropped", at: 3, kind: .voice),
    ]
    let bundle = ProblemReportBuilder.make(
      id: UUID(), note: "Stuck after reconnect",
      context: context, device: device, now: Date(timeIntervalSince1970: 2_000), events: events,
      appLog: ["2026-10-18T12:00:00Z notice network: GET /api/info: HTTP 200 after 42 ms"],
      screenshot: Data(repeating: 1, count: 1_000)
    )
    #expect(Set(bundle.files.keys) == ["timeline.txt", "timeline.json", "app-log.txt", "screenshot.jpg"])
    #expect(bundle.report.highlights.count == 2, "Successful requests aren't highlights")
    let summary = ProblemReportBuilder.summary(bundle.report, hasScreenshot: true)
    for expected in [
      "Problem report", "> Stuck after reconnect",
      "0.1.0 (37), TestFlight", "iPhone18,2, iOS 26.0",
      "- Session: `ses_abc`", "- Server ID: `srv_persistence_1`",
      "`ses_abc` in opencode-ios", "Reconnecting… · 1 request working", "voice_dropped"
    ] {
      #expect(summary.contains(expected), "\(expected)")
    }
    let everything = summary + bundle.files.values.map { String(decoding: $0, as: UTF8.self) }.joined()
    #expect(everything.contains("GET /api/info: HTTP 200 after 42 ms"))
    #expect(!summary.contains("Live Activities"))
  }

  @Test func summaryNamesTheLiveActivityState() {
    var device = device
    device.liveActivities = "Off in Settings · Couldn’t start: ActivityAuthorizationError.denied"
    let bundle = ProblemReportBuilder.make(
      id: UUID(), context: ProblemReportContext(),
      device: device, now: Date(timeIntervalSince1970: 2_000), events: [], screenshot: nil
    )
    let summary = ProblemReportBuilder.summary(bundle.report, hasScreenshot: false)
    #expect(summary.contains("- Live Activities: Off in Settings · Couldn’t start: ActivityAuthorizationError.denied"))
  }

  @Test func staysWithinTheSizeBudget() {
    let reason = String(repeating: "x", count: 400)
    var events: [DiagnosticsEvent] = []
    for index in 0..<8_000 {
      var value = event("voice_assistant_done", at: Double(index), kind: .voice)
      value.reason = reason
      events.append(value)
    }
    let bundle = ProblemReportBuilder.make(
      id: UUID(), crashedLastRun: true, context: .init(), device: device,
      now: Date(timeIntervalSince1970: 2_000), events: events, previousRun: events,
      screenshot: Data(repeating: 0, count: ProblemReportBuilder.screenshotLimit + 1)
    )
    let total = bundle.files.values.reduce(0) { $0 + $1.count }
    #expect(total < 2_000_000)
    #expect(bundle.files["screenshot.jpg"] == nil, "An oversized screenshot is left out")
    #expect(bundle.files["previous-run.txt"] != nil)
    // The newest events survive the cut.
    let json = String(decoding: bundle.files["timeline.json"]!, as: UTF8.self)
    #expect(json.contains("\"monotonicSeconds\" : 7999"))
  }

  @Test func previousRunIsAttachedOnlyAfterACrashOrWhenRecent() {
    let old = [event("old", wall: Date(timeIntervalSince1970: 0))]
    let now = Date(timeIntervalSince1970: 10_000)
    let report = ProblemReportBuilder.make(id: UUID(), context: .init(), device: device, now: now, events: [], previousRun: old, screenshot: nil)
    #expect(report.files["previous-run.txt"] == nil)
    let crash = ProblemReportBuilder.make(id: UUID(), crashedLastRun: true, context: .init(), device: device, now: now, events: [], previousRun: old, screenshot: nil)
    #expect(crash.files["previous-run.txt"] != nil)
    #expect(crash.report.highlights.isEmpty, "Plain marks aren't highlights")
  }
}

@MainActor
struct VoiceTimelineTests {
  let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  let session = OpenCodeSession(id: "ses_voice", title: "Voice lab", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)

  @Test func marksEachTurnOfACall() async {
    let marks = LockIsolated<[String]>([])
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .live
    let store = TestStore(initialState: state) { VoiceFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.continuousClock = ImmediateClock()
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceWork.submit = { _, _ in VoiceWorkAdmission(promptID: "msg_1") }
      $0.voiceWork.awaitReply = { _, _, _ in "Done." }
      $0.diagnostics.voice = { name, sessionID, detail, excerpt in
        marks.withValue { $0.append([name, sessionID ?? "-", detail ?? "", excerpt ?? ""].joined(separator: "|")) }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.callEvent(.userSpeechStarted))
    await store.send(.callEvent(.userTranscript(itemID: "u1", text: "fix the upload test", final: true)))
    await store.send(.callEvent(.functionCall(callID: "c1", name: "delegate", arguments: .object(["text": .string("Fix the upload test")]))))
    await store.receive(\.workAdmitted)
    await store.receive(\.workReplied)
    await store.send(.callEvent(.assistantDelta(itemID: "a1", delta: "Done")))
    await store.send(.callEvent(.assistantDelta(itemID: "a1", delta: ".")))
    await store.send(.callEvent(.userSpeechStarted))
    await store.send(.callEvent(.reconnecting))
    await store.send(.callEvent(.reconnected))
    await store.send(.callDropped)

    #expect(marks.value == [
      "voice_user_speech_started|ses_voice||",
      "voice_user_transcript|ses_voice|item=u1|fix the upload test",
      "voice_delegate_requested|ses_voice|callID=c1|Fix the upload test",
      "voice_work_admitted|ses_voice|callID=c1 promptID=msg_1|",
      "voice_reply_received|ses_voice|callID=c1|Done.",
      "voice_assistant_started|ses_voice|item=a1|",
      "voice_barge_in|ses_voice||",
      "voice_user_speech_started|ses_voice||",
      "voice_reconnecting|ses_voice||",
      "voice_reconnected|ses_voice||",
      "voice_dropped|ses_voice||",
    ])
  }
}

// MARK: Review fixes

struct DiagnosticsPrivacyTests {
  @Test func turningTranscriptsOffForgetsEveryExcerpt() throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let suite = "diagnostics-test-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    // A previous run that kept an excerpt.
    let earlier = DiagnosticsJournal(directory: directory, build: "1 (1)")
    _ = earlier.open(recording: true)
    var spoken = event("voice_user_transcript", kind: .voice)
    spoken.excerpt = "my bank password is hunter2"
    earlier.append(spoken)
    earlier.flush()

    let journal = DiagnosticsJournal(directory: directory, build: "1 (1)")
    let recorder = DiagnosticsRecorder(defaults: defaults, defaultEnabled: true, journal: journal)
    recorder.recordVoice("voice_user_transcript", sessionID: nil, excerpt: "call my mother")
    journal.flush()
    #expect(recorder.snapshot().first?.excerpt == "call my mother")
    #expect(recorder.previousRunEvents().first?.excerpt == "my bank password is hunter2")

    recorder.setIncludesTranscripts(false)
    journal.flush()
    #expect(recorder.snapshot().allSatisfy { $0.excerpt == nil })
    #expect(recorder.previousRunEvents().allSatisfy { $0.excerpt == nil })
    #expect(journal.currentRunEvents().allSatisfy { $0.excerpt == nil })
    #expect(journal.previousRunEvents().allSatisfy { $0.excerpt == nil })
    let onDisk = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      .map { String(decoding: (try? Data(contentsOf: $0)) ?? Data(), as: UTF8.self) }.joined()
    #expect(!onDisk.contains("hunter2"))
    #expect(!onDisk.contains("mother"))
    #expect(onDisk.contains("voice_user_transcript"), "The marks stay; only what was said goes")
  }

  @Test func pairingCodesAndFilePathsNeverReachTheTimeline() throws {
    #expect(DiagnosticsRecorder.redactedPath("/auth/connect/abc123-secret") == "/auth/connect/<redacted>")
    #expect(DiagnosticsRecorder.redactedPath("/api/fs/read/Users/kit/notes.md") == "/api/fs/read/<redacted>")
    #expect(DiagnosticsRecorder.redactedPath("/api/session/ses_1/message") == "/api/session/ses_1/message")
    let recorder = DiagnosticsRecorder(enabled: true, defaults: nil)
    let url = try #require(URL(string: "https://box.example/auth/connect/abc123-secret"))
    recorder.requestStarted(id: "pair", method: "GET", url: url, reason: "/auth/connect/abc123-secret")
    recorder.requestEnded(id: "pair", method: "GET", url: url, statusCode: 401, errorCategory: .unauthorized, decodedBytes: 0, contentEncoding: nil)
    let export = String(decoding: recorder.exportJSON(), as: UTF8.self) + recorder.exportText()
    #expect(!export.contains("abc123-secret"))
    #expect(export.contains("/auth/connect/<redacted>"))
  }

  @Test func screenshotsOnlyInTheForegroundAndAwayFromCredentials() {
    #expect(WindowSnapshot.isAllowed(applicationState: .active, credentialSurfaces: 0, firstResponder: nil))
    #expect(!WindowSnapshot.isAllowed(applicationState: .background, credentialSurfaces: 0, firstResponder: nil))
    #expect(!WindowSnapshot.isAllowed(applicationState: .inactive, credentialSurfaces: 0, firstResponder: nil))
    #expect(!WindowSnapshot.isAllowed(applicationState: .active, credentialSurfaces: 1, firstResponder: nil))
    let secure = UITextField()
    secure.isSecureTextEntry = true
    #expect(!WindowSnapshot.isAllowed(applicationState: .active, credentialSurfaces: 0, firstResponder: secure))
    #expect(WindowSnapshot.isAllowed(applicationState: .active, credentialSurfaces: 0, firstResponder: UITextField()))
  }

  @Test func changeNotificationsAreCoalesced() async throws {
    let recorder = DiagnosticsRecorder(enabled: true, defaults: nil)
    let posts = LockIsolated(0)
    let observer = NotificationCenter.default.addObserver(forName: DiagnosticsRecorder.didChange, object: recorder, queue: nil) { _ in
      posts.withValue { $0 += 1 }
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    for index in 0..<300 { recorder.recordMark("mark_\(index)", sessionID: nil) }
    #expect(await eventually { posts.value > 0 })
    #expect((1...2).contains(posts.value), "\(posts.value) notifications for 300 events")
  }

  @Test func diagnosticsIndexesMetricsByRequest() {
    var metrics = event("network_metrics", kind: .networkMetrics)
    metrics.requestID = "r1"
    var end = event("request_end", kind: .requestEnd)
    end.requestID = "r1"
    #expect(DiagnosticsTroubleshootingView.metricsByRequest([end, metrics])["r1"]?.name == "network_metrics")
  }
}

struct CrashReportTests {
  let device = ProblemReportDevice(appVersion: "0.1.0", build: "37", distribution: "TestFlight", system: "iOS 26.0", model: "iPhone18,2")

  @Test func anUpdateIsNotACrash() {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let old = DiagnosticsJournal(directory: directory, build: "0.1.0 (36)")
    _ = old.open(recording: true)
    old.append(event("launched"))
    old.markForeground()
    old.flush()
    // The update replaced the process while it was in the foreground.
    let updated = DiagnosticsJournal(directory: directory, build: "0.1.0 (37)").open(recording: true)
    #expect(updated.endedUnexpectedly == false)
  }
}

@MainActor
struct TraceUploadsTests {
  private let context = ProblemReportContext(
    sessionID: "ses_1", serverID: "srv_1",
    screen: "Session", project: "opencode-ios", connection: "Connected"
  )

  @Test func nothingOpensOrUploadsWithDeveloperModeOff() async {
    let uploads = LockIsolated<[ProblemReportBundle]>([])
    let store = TestStore(initialState: TraceUploadsFeature.State()) {
      TraceUploadsFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.traceUploader = TraceUploader(isEnabled: { false }, upload: { bundle in
        uploads.withValue { $0.append(bundle) }
        return true
      })
      $0.diagnostics.takeUnexpectedEnd = { true }
    }
    await store.send(.task)
    await store.send(.reportProblemTapped(context, to: nil))
    #expect(uploads.value.isEmpty)
  }

  @Test func noAutomaticTriggerUploadsAnythingAndACrashIsSavedForTheNextReport() async throws {
    let uploads = LockIsolated<[ProblemReportBundle]>([])
    let haptics = LockIsolated<[String]>([])
    let copied = LockIsolated<[String]>([])
    let screenshotCalls = LockIsolated(0)
    let id = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    let store = TestStore(initialState: TraceUploadsFeature.State(crashedLastRun: true)) {
      TraceUploadsFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.date.now = Date(timeIntervalSince1970: 10_000)
      $0.haptics = .recording(haptics)
      $0.pasteboard.setString = { text in copied.withValue { $0.append(text) } }
      $0.problemReportCapture.screenshot = {
        screenshotCalls.withValue { $0 += 1 }
        return Data([0xFF, 0xD8, 0xFF])
      }
      $0.diagnostics.timeline = { [event("app_launch", kind: .lifecycle)] }
      $0.diagnostics.appLog = { ["2026-10-18T12:00:00Z info app: Launch"] }
      $0.diagnostics.previousRunEvents = { [event("previous_run_step", wall: Date(timeIntervalSince1970: 0))] }
      $0.traceUploader = TraceUploader(isEnabled: { true }, upload: { bundle in
        uploads.withValue { $0.append(bundle) }
        return true
      })
    }

    // Launching does not upload anything automatically, even with a crash noted.
    await store.send(.task)
    #expect(uploads.value.isEmpty)

    // Opening the sheet and pressing Send uploads the report with the previous run attached,
    // and no screenshot when the toggle is left off by default.
    await store.send(.reportProblemTapped(context, to: nil)) {
      $0.report = .init(id: id, context: self.context)
    }
    await store.send(.noteChanged("Stream hung on resume")) {
      $0.report?.note = "Stream hung on resume"
    }
    await store.send(.sendTapped) {
      $0.report?.phase = .sending
    }
    await store.receive(.uploaded(id: id, true)) {
      $0.crashedLastRun = false
      $0.report?.phase = .sent
    }
    #expect(haptics.value == ["confirm"])
    #expect(screenshotCalls.value == 0, "Screenshot is off by default")

    let bundle = try #require(uploads.value.first)
    #expect(bundle.report.crashedLastRun)
    #expect(bundle.report.note == "Stream hung on resume")
    #expect(bundle.report.context.sessionID == "ses_1")
    #expect(bundle.report.context.serverID == "srv_1")
    #expect(bundle.files[ProblemReportBundle.File.previousRun] != nil)
    #expect(bundle.files[ProblemReportBundle.File.appLog] != nil)
    #expect(bundle.files[ProblemReportBundle.File.screenshot] == nil)

    await store.send(.copyReportIDTapped) {
      $0.report?.copiedReportID = true
    }
    #expect(haptics.value == ["confirm", "tap"])
    #expect(copied.value == ["00000000"])

    await store.send(.cancelTapped) {
      $0.report = nil
    }
  }

  @Test func failedSendShowsErrorAndRetriesOnTryAgainWithOptionalScreenshot() async throws {
    let uploads = LockIsolated<[ProblemReportBundle]>([])
    let haptics = LockIsolated<[String]>([])
    let attempt = LockIsolated(0)
    let id = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    let store = TestStore(initialState: TraceUploadsFeature.State()) {
      TraceUploadsFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.haptics = .recording(haptics)
      $0.problemReportCapture.screenshot = { Data([0xFF, 0xD8, 0xFF]) }
      $0.traceUploader = TraceUploader(isEnabled: { true }, upload: { bundle in
        uploads.withValue { $0.append(bundle) }
        return attempt.withValue {
          $0 += 1
          return $0 > 1
        }
      })
    }

    await store.send(.reportProblemTapped(context, to: nil)) {
      $0.report = .init(id: id, context: self.context)
    }
    await store.send(.includeScreenshotChanged(true)) {
      $0.report?.includesScreenshot = true
    }
    await store.send(.sendTapped) {
      $0.report?.phase = .sending
    }
    await store.receive(.uploaded(id: id, false)) {
      $0.report?.phase = .failed
    }
    #expect(haptics.value == ["confirm"])

    await store.send(.tryAgainTapped) {
      $0.report?.phase = .sending
    }
    await store.receive(.uploaded(id: id, true)) {
      $0.report?.phase = .sent
    }
    #expect(haptics.value == ["confirm", "confirm"])
    #expect(uploads.value.count == 2)
    #expect(uploads.value.last?.files[ProblemReportBundle.File.screenshot] == Data([0xFF, 0xD8, 0xFF]))
  }

  private let server = OpenCodeServer(url: "https://box.ts.net:4096", username: "opencode", password: "pw")
  private let id = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

  @Test func aSentReportReachesItsSessionWithTheReportAttached() async throws {
    let prompts = LockIsolated<[(String, String, [OpenCodeFileReference], String, OpenCodeDelivery)]>([])
    let uploads = LockIsolated<[(String?, String, String)]>([])
    let haptics = LockIsolated<[String]>([])
    let clock = TestClock()
    let (gate, openGate) = AsyncStream<Void>.makeStream()
    let destination = ProblemReportDestination(server: server, sessionID: "ses_1", directory: "/work/app")
    let store = TestStore(initialState: TraceUploadsFeature.State()) {
      TraceUploadsFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.date.now = Date(timeIntervalSince1970: 10_000)
      $0.haptics = .recording(haptics)
      $0.continuousClock = clock
      $0.diagnostics.timeline = { [event("app_launch", kind: .lifecycle)] }
      $0.traceUploader = TraceUploader(
        isEnabled: { true }, upload: { _ in true },
        traceURL: { id in URL(string: "https://logs.example/c/owner/t/\(id.uuidString)")! }
      )
      // The composer's upload, then a prompt that carries the file.
      $0.openCodeClient.uploadFile = { _, directory, url, name in
        AsyncThrowingStream { continuation in
          uploads.withValue { $0.append((directory, name, (try? String(contentsOf: url, encoding: .utf8)) ?? "")) }
          continuation.yield(.finished(path: "/tmp/opencode/uploads/1/\(name)"))
          continuation.finish()
        }
      }
      $0.openCodeClient.sendPrompt = { _, sessionID, text, _, files, messageID, delivery in
        prompts.withValue { $0.append((sessionID, text, files, messageID, delivery)) }
        for await _ in gate { break }
      }
    }

    await store.send(.reportProblemTapped(context, to: destination)) {
      $0.report = .init(id: self.id, context: self.context, destination: destination)
    }
    await store.send(.noteChanged("Composer jumped")) {
      $0.report?.note = "Composer jumped"
    }
    await store.send(.sendTapped) {
      $0.report?.phase = .sending
    }
    await store.receive(.uploaded(id: id, true)) {
      $0.report?.phase = .sent
    }
    // Closing the sheet once it's uploaded lets the session message finish.
    await store.send(.dismissed) {
      $0.report = nil
    }
    openGate.yield()
    await store.receive(.sentToSession(id: id, true)) {
      $0.toast = .sentToSession
    }
    #expect(haptics.value == ["confirm", "success"])

    let (sessionID, text, files, messageID, delivery) = try #require(prompts.value.first)
    #expect(prompts.value.count == 1)
    #expect(sessionID == "ses_1")
    #expect(delivery == .queue)
    #expect(messageID == ProblemReportBuilder.sessionMessageID(id, followUp: false))
    // The message stays short; the full report rides as a file the agent reads with its tools.
    #expect(files == [OpenCodeFileReference(name: "report-00000000.md", mime: "text/markdown", path: "/tmp/opencode/uploads/1/report-00000000.md")])
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    #expect(lines[0].hasPrefix("[problem report 00000000 · "))
    #expect(Array(lines.dropFirst()) == [
      "Sent from Report a Problem in the OpenCode iOS app (Developer Mode). Report ID: 00000000-0000-0000-0000-000000000000",
      "Trace (timeline, app log): https://logs.example/c/owner/t/00000000-0000-0000-0000-000000000000",
      "",
      "> Composer jumped",
      "",
      "The full report (device, build, screen, timeline and app log) is attached as report-00000000.md; read it with your file tools.",
    ])
    #expect(!text.contains("Recent timeline:"))
    let (directory, name, attachment) = try #require(uploads.value.first)
    #expect(uploads.value.count == 1)
    #expect(directory == "/work/app")
    #expect(name == "report-00000000.md")
    #expect(attachment.hasPrefix("## OpenCode iOS: Problem report"))
    #expect(attachment.contains("> Composer jumped"))
    #expect(attachment.contains("- Screen: Session `ses_1` in opencode-ios"))
    #expect(attachment.contains("Recent timeline:"))
    #expect(attachment.contains("## Timeline"))
    #expect(attachment.contains("app_launch"))
    #expect(!attachment.contains("://"))
    #expect(!attachment.contains("box.ts.net"))

    await clock.advance(by: TraceUploadsFeature.toastDuration)
    await store.receive(.toastExpired) {
      $0.toast = nil
    }
  }

  @Test func aFailedUploadStillSendsTheSummaryInlineWhereFilesArentSupported() async throws {
    let prompts = LockIsolated<[String]>([])
    let attachmentUploads = LockIsolated(0)
    let messageIDs = LockIsolated<[String?]>([])
    let haptics = LockIsolated<[String]>([])
    let attempt = LockIsolated(0)
    @Shared(.uploadUnsupportedServerIDs) var unsupported
    defer { $unsupported.withLock { $0 = [] } }
    let destination = ProblemReportDestination(server: server, sessionID: "ses_recent")
    let store = TestStore(initialState: TraceUploadsFeature.State()) {
      TraceUploadsFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.date.now = Date(timeIntervalSince1970: 10_000)
      $0.haptics = .recording(haptics)
      $0.continuousClock = ImmediateClock()
      $0.traceUploader = TraceUploader(
        isEnabled: { true },
        upload: { _ in attempt.withValue { $0 += 1; return $0 > 1 } },
        traceURL: { id in URL(string: "https://logs.example/c/owner/t/\(id.uuidString)")! }
      )
      $0.openCodeClient.uploadFile = { _, _, _, _ in
        attachmentUploads.withValue { $0 += 1 }
        return AsyncThrowingStream { $0.finish(throwing: OpenCodeClientError.uploadsUnsupported) }
      }
      $0.openCodeClient.sendDeliveredPrompt = { _, _, text, _ in
        prompts.withValue { $0.append(text) }
        messageIDs.withValue { $0.append(PromptMessageID.current) }
        return PromptMessageID.current ?? "msg_1"
      }
    }

    await store.send(.reportProblemTapped(context, to: destination)) {
      $0.report = .init(id: self.id, context: self.context, destination: destination)
    }
    await store.send(.sendTapped) {
      $0.report?.phase = .sending
    }
    // Try Again waits until the summary has settled in the session.
    await store.receive(.uploaded(id: id, false))
    // No file support: remembered, and the whole summary goes inline.
    await store.receive(.uploadsUnsupported(serverID: server.persistenceID))
    await store.receive(.sentToSession(id: id, true)) {
      $0.report?.deliveredToSession = true
      $0.report?.phase = .failed
      $0.toast = .sentToSession
    }
    await store.receive(.toastExpired) {
      $0.toast = nil
    }
    #expect(prompts.value.count == 1)
    #expect(prompts.value[0].contains("The trace upload failed, so only this summary arrived."))
    #expect(!prompts.value[0].contains("https://logs.example"))
    #expect(prompts.value[0].contains("## OpenCode iOS: Problem report"))

    await store.send(.tryAgainTapped) {
      $0.report?.phase = .sending
    }
    await store.receive(.uploaded(id: id, true)) {
      $0.report?.phase = .sent
    }
    await store.receive(.sentToSession(id: id, true)) {
      $0.toast = .sentToSession
    }
    await store.receive(.toastExpired) {
      $0.toast = nil
    }
    #expect(prompts.value.count == 2)
    #expect(prompts.value[1] == "[problem report 00000000 · trace uploaded]\nThe retry uploaded the trace for report 00000000-0000-0000-0000-000000000000: https://logs.example/c/owner/t/00000000-0000-0000-0000-000000000000")
    #expect(haptics.value == ["confirm", "success", "confirm", "success"])
    // Stable per report, and the summary and the link differ, so the server
    // admits each once however often they're sent.
    #expect(messageIDs.value == [
      ProblemReportBuilder.sessionMessageID(id, followUp: false),
      ProblemReportBuilder.sessionMessageID(id, followUp: true),
    ])
    #expect(messageIDs.value[0] == ProblemReportBuilder.sessionMessageID(id, followUp: false))
    #expect(messageIDs.value[0] != messageIDs.value[1])
    #expect(messageIDs.value[0]?.hasPrefix("msg_") == true)

    // The next report to this server doesn't try to attach.
    let second = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    await store.send(.dismissed) {
      $0.report = nil
    }
    await store.send(.reportProblemTapped(context, to: destination)) {
      $0.report = .init(id: second, context: self.context, destination: destination)
    }
    await store.send(.sendTapped) {
      $0.report?.phase = .sending
    }
    await store.receive(.uploaded(id: second, true)) {
      $0.report?.phase = .sent
    }
    await store.receive(.sentToSession(id: second, true)) {
      $0.report?.deliveredToSession = true
      $0.toast = .sentToSession
    }
    await store.receive(.toastExpired) {
      $0.toast = nil
    }
    #expect(attachmentUploads.value == 1)
    #expect(prompts.value.count == 3)
    #expect(prompts.value[2].contains("## OpenCode iOS: Problem report"))
  }

  @Test func aFailedAttachmentUploadSendsTheReportInline() async throws {
    let prompts = LockIsolated<[String]>([])
    let destination = ProblemReportDestination(server: server, sessionID: "ses_1", directory: "/work/app")
    let store = TestStore(initialState: TraceUploadsFeature.State()) {
      TraceUploadsFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.date.now = Date(timeIntervalSince1970: 10_000)
      $0.haptics = .recording(LockIsolated<[String]>([]))
      $0.continuousClock = ImmediateClock()
      $0.traceUploader = TraceUploader(isEnabled: { true }, upload: { _ in true }, traceURL: { _ in URL(string: "https://logs.example/t")! })
      $0.openCodeClient.uploadFile = { _, _, _, _ in
        AsyncThrowingStream { $0.finish(throwing: OpenCodeClientError(message: "The server returned HTTP 500.", statusCode: 500)) }
      }
      $0.openCodeClient.sendDeliveredPrompt = { _, _, text, _ in
        prompts.withValue { $0.append(text) }
        return "msg_1"
      }
    }

    await store.send(.reportProblemTapped(context, to: destination)) {
      $0.report = .init(id: self.id, context: self.context, destination: destination)
    }
    await store.send(.sendTapped) {
      $0.report?.phase = .sending
    }
    await store.receive(.uploaded(id: id, true)) {
      $0.report?.phase = .sent
    }
    // A one-off failure isn't remembered as unsupported.
    await store.receive(.sentToSession(id: id, true)) {
      $0.report?.deliveredToSession = true
      $0.toast = .sentToSession
    }
    await store.receive(.toastExpired) {
      $0.toast = nil
    }
    #expect(prompts.value.count == 1)
    #expect(prompts.value[0].contains("Trace (timeline, app log): https://logs.example/t"))
    #expect(prompts.value[0].contains("## OpenCode iOS: Problem report"))
  }

  @Test func closingWhileTheSummaryIsStillSendingCancelsItAndTryAgainWaits() async {
    let (gate, _) = AsyncStream<Void>.makeStream()
    let started = LockIsolated(0)
    let destination = ProblemReportDestination(server: server, sessionID: "ses_1")
    let store = TestStore(initialState: TraceUploadsFeature.State()) {
      TraceUploadsFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.date.now = Date(timeIntervalSince1970: 10_000)
      $0.haptics = .recording(LockIsolated<[String]>([]))
      $0.continuousClock = ImmediateClock()
      $0.traceUploader = TraceUploader(isEnabled: { true }, upload: { _ in false }, traceURL: { _ in URL(string: "https://logs.example/t")! })
      $0.openCodeClient.uploadFile = { _, _, _, name in
        AsyncThrowingStream { $0.yield(.finished(path: "/tmp/\(name)")); $0.finish() }
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        started.withValue { $0 += 1 }
        for await _ in gate { break }
      }
    }

    await store.send(.reportProblemTapped(context, to: destination)) {
      $0.report = .init(id: self.id, context: self.context, destination: destination)
    }
    await store.send(.sendTapped) {
      $0.report?.phase = .sending
    }
    await store.receive(.uploaded(id: id, false))
    while started.value == 0 { await Task.yield() }
    // Still sending to the session: Try Again does nothing.
    await store.send(.tryAgainTapped)
    await store.send(.dismissed) {
      $0.report = nil
    }
    await store.finish()
    #expect(started.value == 1)
  }

  @Test func aSessionThatCantBeReachedSaysSo() async {
    let haptics = LockIsolated<[String]>([])
    let destination = ProblemReportDestination(server: server, sessionID: "ses_1")
    let store = TestStore(initialState: TraceUploadsFeature.State()) {
      TraceUploadsFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.date.now = Date(timeIntervalSince1970: 10_000)
      $0.haptics = .recording(haptics)
      $0.continuousClock = ImmediateClock()
      $0.traceUploader = TraceUploader(isEnabled: { true }, upload: { _ in true }, traceURL: { _ in URL(string: "https://logs.example/t")! })
      $0.openCodeClient.uploadFile = { _, _, _, name in
        AsyncThrowingStream { $0.yield(.finished(path: "/tmp/\(name)")); $0.finish() }
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Session not found.", statusCode: 404) }
    }

    await store.send(.reportProblemTapped(context, to: destination)) {
      $0.report = .init(id: self.id, context: self.context, destination: destination)
    }
    await store.send(.sendTapped) {
      $0.report?.phase = .sending
    }
    await store.receive(.uploaded(id: id, true)) {
      $0.report?.phase = .sent
    }
    await store.receive(.sentToSession(id: id, false)) {
      $0.toast = .sessionFailed
    }
    await store.receive(.toastExpired) {
      $0.toast = nil
    }
    #expect(haptics.value == ["confirm", "error"])
  }

  @Test func theReportGoesToItsSessionElseTheMostRecentOne() {
    let older = OpenCodeSession(id: "ses_old", title: "Old", projectID: "p", directory: "/w", updatedAt: .init(timeIntervalSince1970: 100))
    let newer = OpenCodeSession(id: "ses_new", title: "New", projectID: "p", directory: "/w", updatedAt: .init(timeIntervalSince1970: 200))
    var child = OpenCodeSession(id: "ses_child", title: "Child", projectID: "p", directory: "/w", updatedAt: .init(timeIntervalSince1970: 300))
    child.parentID = "ses_new"
    let state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [older, child, newer], activeSessionIDs: []))
    #expect(state.problemReportDestination(for: context) == .init(server: server, sessionID: "ses_1"))
    #expect(state.problemReportDestination(for: .init(screen: "Home")) == .init(server: server, sessionID: "ses_new", directory: "/w"))
    // A subagent's report never posts into the subagent.
    #expect(state.problemReportDestination(for: .init(sessionID: "ses_child", screen: "Subagent session")) == .init(server: server, sessionID: "ses_new", directory: "/w"))
    var running = state
    running.activeSessionParents = ["ses_worker": "ses_old"]
    #expect(running.problemReportDestination(for: .init(sessionID: "ses_worker", screen: "Subagent session")) == .init(server: server, sessionID: "ses_new", directory: "/w"))
    let empty = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    #expect(empty.problemReportDestination(for: .init(screen: "Home")) == nil)
  }

  @Test func noReportOutputCarriesTheServerAddressOrUsername() throws {
    let secret = OpenCodeServer(url: "https://secret-box.ts.net:4096", username: "kituser", password: "pw")
    let home = HomeFeature.State(server: secret, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    let fromHome = home.problemReportContext
    #expect(fromHome.serverID == ShareConversation.serverKey(for: secret.persistenceID))
    let device = ProblemReportDevice(appVersion: "0.1.0", build: "37", distribution: "TestFlight", system: "iOS 26.0", model: "iPhone18,2")
    // An older caller's raw persistence ID is hashed too.
    for serverID in [fromHome.serverID, secret.persistenceID] {
      var reportContext = self.context
      reportContext.serverID = serverID
      let bundle = ProblemReportBuilder.make(
        id: id, note: "note", context: reportContext, device: device, now: Date(timeIntervalSince1970: 1_000),
        events: [event("app_launch", kind: .lifecycle)], screenshot: nil
      )
      var raw = bundle
      raw.report.context.serverID = secret.persistenceID
      let outputs = [
        ProblemReportBuilder.summary(bundle.report, hasScreenshot: false),
        ProblemReportBuilder.summary(raw.report, hasScreenshot: false),
        ProblemReportBuilder.sessionMessage(bundle, traceURL: nil),
        ProblemReportBuilder.sessionMessage(raw, traceURL: nil),
        String(decoding: try JSONSerialization.data(withJSONObject: DeveloperMode.traceBody(bundle)), as: UTF8.self),
        String(decoding: try JSONSerialization.data(withJSONObject: DeveloperMode.traceBody(raw)), as: UTF8.self),
      ]
      for output in outputs {
        #expect(!output.contains("://"), "\(output)")
        #expect(!output.contains(":\\/\\/"), "\(output)")
        #expect(!output.contains("kituser"))
        #expect(!output.contains("secret-box"))
      }
    }
  }

  @Test func traceUploadRidesSendRetryPolicy() async {
    #expect(TraceUploadsFeature.retryPolicy == .send)
    let device = ProblemReportDevice(appVersion: "0.1.0", build: "37", distribution: "TestFlight", system: "iOS 26.0", model: "iPhone18,2")
    let bundle = ProblemReportBuilder.make(
      id: UUID(uuidString: "4DB11E09-4794-431A-897C-F9571032F194")!,
      context: context, device: device, now: Date(timeIntervalSince1970: 1_000),
      events: [], screenshot: nil
    )
    let attempts = LockIsolated(0)
    let clock = ScriptedClock()
    let ok = await NetworkRetry.$policy.withValue(TraceUploadsFeature.retryPolicy) {
      await NetworkRetry.$clock.withValue(clock) {
        await NetworkRetry.$environment.withValue(.online(unit: 0)) {
          await DeveloperMode.upload(bundle) { request in
            let current = attempts.withValue {
              $0 += 1
              return $0
            }
            if current < 3 {
              throw URLError(.networkConnectionLost)
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
            return (Data(), response)
          }
        }
      }
    }
    #expect(ok)
    #expect(attempts.value == 3)
    #expect(clock.sleeps.count == 2)
  }

  @Test func theTraceBodyMatchesTheWorker() throws {
    let device = ProblemReportDevice(appVersion: "0.1.0", build: "37", distribution: "TestFlight", system: "iOS 26.0", model: "iPhone18,2")
    let bundle = ProblemReportBuilder.make(
      id: UUID(uuidString: "4DB11E09-4794-431A-897C-F9571032F194")!,
      note: "Button did not respond",
      context: .init(sessionID: "ses_abc", serverID: "srv_1", screen: "Session"), device: device,
      now: Date(timeIntervalSince1970: 1_000),
      events: [event("app_launch", kind: .lifecycle)],
      appLog: ["2026-10-18T12:00:00Z info app: Launch"],
      screenshot: Data([0xFF, 0xD8, 0xFF])
    )
    let body = DeveloperMode.traceBody(bundle)
    #expect(body["id"] as? String == "4DB11E09-4794-431A-897C-F9571032F194")
    #expect(body["trigger"] as? String == "report")
    #expect(body["title"] as? String == "Problem report")
    #expect(body["note"] as? String == "Button did not respond")
    #expect(body["sessionID"] as? String == "ses_abc")
    #expect(body["serverID"] as? String == "srv_1")
    #expect((body["context"] as? [String: Any])?["sessionID"] as? String == "ses_abc")
    #expect((body["context"] as? [String: Any])?["serverID"] as? String == "srv_1")
    #expect((body["device"] as? [String: Any])?["model"] as? String == "iPhone18,2")
    let files = try #require(body["files"] as? [String: String])
    #expect(files["screenshot.jpg"] == Data([0xFF, 0xD8, 0xFF]).base64EncodedString())
    #expect(files["timeline.json"]?.contains("app_launch") == true)
    #expect(files["app-log.txt"]?.contains("info app: Launch") == true)
    #expect(JSONSerialization.isValidJSONObject(body))
  }
}

@MainActor
struct TeamFeedbackTests {
  private let invite = TeamFeedbackInvite(
    memberID: "alex",
    memberName: "Alex",
    token: "pbcap_testtoken123456",
    ingestURL: URL(string: "https://problems.kitlangton.com/api/scrawl/opencode-ios")!
  )

  @Test func inviteURLParsingAcceptsMemberTokenNameAndBaseURLAndRejectsInvalidLinks() throws {
    let parsed = try #require(TeamFeedbackInvite(
      url: URL(string: "opencode://team/join?member=Alex&name=Alex%20M&t=pbcap_testtoken123456")!
    ))
    #expect(parsed.memberID == "alex")
    #expect(parsed.memberName == "Alex M")
    #expect(parsed.displayName == "Alex M")
    #expect(parsed.token == "pbcap_testtoken123456")
    #expect(parsed.ingestURL == TeamFeedbackInvite.defaultIngestURL)

    let customBase = try #require(TeamFeedbackInvite(
      url: URL(string: "opencode-ios://team/join?member=ryan&token=pbcap_ryantoken999&url=https%3A%2F%2Fproblems.kitlangton.com")!
    ))
    #expect(customBase.memberID == "ryan")
    #expect(customBase.memberName == nil)
    #expect(customBase.displayName == "ryan")
    #expect(customBase.ingestURL.absoluteString == "https://problems.kitlangton.com/api/scrawl/opencode-ios")

    for invalid in [
      "opencode-ios://scrawl?url=http://127.0.0.1:4875&token=pbcap_testtoken123456",
      "opencode://pair?code=123456&url=https://box.example",
      "opencode://team/join?member=alex",
      "opencode://team/join?member=alex&t=short",
      "opencode://team/join?member=../bad&t=pbcap_testtoken123456",
      "https://problems.kitlangton.com/team/join?member=alex&t=pbcap_testtoken123456",
      "opencode://team/join?member=alex&t=pbcap_testtoken123456&url=https%3A%2F%2Fevil.example%2Fapi%2Fscrawl%2Fopencode-ios",
      "opencode://team/join?member=alex&t=pbcap_testtoken123456&url=http%3A%2F%2Fproblems.kitlangton.com%2Fapi%2Fscrawl%2Fopencode-ios",
      "opencode://team/join?member=alex&t=pbcap_testtoken123456&url=https%3A%2F%2Fproblems.kitlangton.com%40evil.example",
      "opencode://team/join?member=alex&t=pbcap_testtoken123456&url=https%3A%2F%2Fproblems.kitlangton.com.evil.example",
      "opencode://team/join?member=alex&t=pbcap_testtoken123456&url=https%3A%2F%2Fevil-problems.kitlangton.com",
      "opencode://team/join?member=alex&t=pbcap_testtoken123456&url=https%3A%2F%2F%2570roblems.kitlangton.com",
      "opencode://team/join?member=alex&t=pbcap_testtoken123456&url=https%3A%2F%2Fproblems.kitlangton.com%252F.evil.example",
    ] {
      #expect(TeamFeedbackInvite(url: URL(string: invalid)!) == nil, "Expected nil for \(invalid)")
    }

    let workerHost = try #require(TeamFeedbackInvite(
      url: URL(string: "opencode://team/join?member=alex&t=pbcap_testtoken123456&url=https%3A%2F%2Fopencode-team-board.anomalyco.workers.dev")!
    ))
    #expect(workerHost.destinationHost == "opencode-team-board.anomalyco.workers.dev")
    #expect(parsed.destinationHost == "problems.kitlangton.com")
    #expect(TeamFeedbackInvite.resolveIngestURL("http://127.0.0.1:8787/api/scrawl/opencode-ios", allowLoopback: true)?.host() == "127.0.0.1")
    #expect(TeamFeedbackInvite.resolveIngestURL("http://127.0.0.1:8787/api/scrawl/opencode-ios", allowLoopback: false) == nil)
    #expect(TeamFeedbackInvite.resolveIngestURL("https://problems.kitlangton.com@evil") == nil)
    #expect(TeamFeedbackInvite.resolveIngestURL("https://problems.kitlangton.com:8443/api/scrawl/opencode-ios") == nil)
  }

  @Test func notNowDismissesInviteWithoutTouchingDeveloperModeOrKeychain() async {
    @Shared(.developerMode) var developerMode = false
    defer { $developerMode.withLock { $0 = false } }
    let saved = LockIsolated<[TeamFeedbackEnrollment]>([])
    let activations = LockIsolated<[(TeamFeedbackEnrollment, Bool)]>([])
    let haptics = LockIsolated<[String]>([])
    let diagnosticsTurnedOn = LockIsolated<[Bool]>([])

    let store = TestStore(initialState: TraceUploadsFeature.State()) {
      TraceUploadsFeature()
    } withDependencies: {
      $0.haptics = .recording(haptics)
      $0.diagnostics.developerModeChanged = { on in diagnosticsTurnedOn.withValue { $0.append(on) } }
      $0.teamFeedback.saveEnrollment = { enrollment in saved.withValue { $0.append(enrollment) } }
      $0.teamFeedback.activate = { enrollment, practice in activations.withValue { $0.append((enrollment, practice)) } }
    }

    await store.send(.teamInviteOpened(invite)) {
      $0.teamSheet = .invite(self.invite)
    }
    await store.send(.teamNotNowTapped) {
      $0.teamSheet = nil
    }

    #expect(!developerMode)
    #expect(saved.value.isEmpty)
    #expect(activations.value.isEmpty)
    #expect(diagnosticsTurnedOn.value.isEmpty)
    #expect(haptics.value == ["cancel"])
  }

  @Test func acceptEnrollsTurnsOnDeveloperModeWalksTutorialOnTestLaneAndSwitchesToTeamLaneOnGotIt() async {
    @Shared(.developerMode) var developerMode = false
    defer { $developerMode.withLock { $0 = false } }
    let saved = LockIsolated<[TeamFeedbackEnrollment]>([])
    let cleared = LockIsolated(0)
    let activations = LockIsolated<[(String, Bool)]>([])
    let deactivations = LockIsolated(0)
    let practiceStarts = LockIsolated(0)
    let practiceStops = LockIsolated(0)
    let diagnosticsEnabled = LockIsolated(false)
    let haptics = LockIsolated<[String]>([])
    let enrolledAt = Date(timeIntervalSince1970: 5_000)
    let expectedEnrollment = TeamFeedbackEnrollment(
      memberID: invite.memberID,
      memberName: invite.memberName,
      token: invite.token,
      ingestURL: invite.ingestURL,
      enrolledAt: enrolledAt
    )

    let store = TestStore(initialState: TraceUploadsFeature.State()) {
      TraceUploadsFeature()
    } withDependencies: {
      $0.date.now = enrolledAt
      $0.haptics = .recording(haptics)
      $0.diagnostics.isEnabled = { diagnosticsEnabled.value }
      $0.diagnostics.setEnabled = { on in diagnosticsEnabled.setValue(on) }
      $0.diagnostics.developerModeChanged = { _ in }
      $0.teamFeedback = TeamFeedbackClient(
        loadEnrollment: { saved.value.last },
        saveEnrollment: { enrollment in saved.withValue { $0.append(enrollment) } },
        clearEnrollment: {
          cleared.withValue { $0 += 1 }
          saved.setValue([])
        },
        takeLaunchInvite: { nil },
        activate: { enrollment, practice in
          activations.withValue { $0.append((enrollment.memberID, practice)) }
        },
        deactivate: { deactivations.withValue { $0 += 1 } },
        startPracticeRecording: { practiceStarts.withValue { $0 += 1 } },
        stopPracticeRecording: { practiceStops.withValue { $0 += 1 } },
        requestReplayTutorial: {},
        requestLeave: {}
      )
    }

    await store.send(.teamInviteOpened(invite)) {
      $0.teamSheet = .invite(self.invite)
    }
    await store.send(.teamAcceptTapped) {
      $0.teamEnrollment = expectedEnrollment
      $0.teamSheet = .tutorial(.init(enrollment: expectedEnrollment))
    }
    #expect(developerMode)
    #expect(diagnosticsEnabled.value)
    #expect(saved.value == [expectedEnrollment])
    #expect(activations.value.count == 1)
    #expect(activations.value.last?.0 == "alex")
    #expect(activations.value.last?.1 == true, "Tutorial activates the test lane")

    await store.send(.teamPracticeStartTapped) {
      $0.teamSheet = .tutorial(.init(
        enrollment: expectedEnrollment,
        step: .talkTapAndDraw,
        isRecordingPractice: true,
        practiceSubmitted: false
      ))
    }
    #expect(practiceStarts.value == 1)

    await store.send(.teamPracticeSendTapped) {
      $0.teamSheet = .tutorial(.init(
        enrollment: expectedEnrollment,
        step: .sendToTeamQueue,
        isRecordingPractice: false,
        practiceSubmitted: true
      ))
    }
    #expect(practiceStops.value == 1)

    await store.send(.teamGotItTapped) {
      $0.teamSheet = nil
    }
    #expect(activations.value.count == 2)
    #expect(activations.value.last?.1 == false, "Closing the tutorial switches Scrawl to the live team lane")

    await store.send(.teamReplayTutorialTapped) {
      $0.teamSheet = .tutorial(.init(enrollment: expectedEnrollment))
    }
    #expect(activations.value.last?.1 == true)

    await store.send(.teamLeaveTapped) {
      $0.teamEnrollment = nil
      $0.teamSheet = nil
    }
    #expect(cleared.value == 1)
    #expect(deactivations.value == 1)
    #expect(haptics.value == ["confirm", "tap", "confirm", "tap", "tap", "confirm"])
  }

  private static let sharedBoardTimelineFixtureJSON = """
    {
      "app": "OpenCode",
      "bundleId": "ai.opencode.client",
      "shortVersion": "0.1.0",
      "version": "37",
      "recordedAt": "2026-10-19T12:00:00Z",
      "duration": 12.5,
      "device": "iPhone18,2",
      "lane": "team",
      "member": "alex",
      "context": {
        "developerMode": "on",
        "lane": "team",
        "member": "alex",
        "memberName": "Alex",
        "session": "ses_team_1",
        "source": "team-feedback"
      },
      "screens": [
        { "t": 0, "name": "Session" }
      ],
      "problemReport": {
        "id": "4DB11E09-4794-431A-897C-F9571032F194",
        "createdAt": "2026-10-19T12:00:00Z",
        "trigger": "scrawl",
        "crashedLastRun": false,
        "sessionID": "ses_team_1",
        "reportMarkdown": "## OpenCode iOS: Problem report\\n\\n- Reported: 2026-10-19T12:00:00Z\\n- App: 0.1.0 (37), TestFlight\\n- Device: iPhone18,2, iOS 26.0\\n- Session: `ses_team_1`\\n- Screen: Session `ses_team_1`\\n- Connection: Connected\\n- Screenshot: none",
        "bundle": {
          "device": {
            "model": "iPhone18,2",
            "systemName": "iOS",
            "systemVersion": "26.0",
            "appVersion": "0.1.0",
            "build": "37",
            "distribution": "TestFlight"
          },
          "connection": {
            "phase": "connected",
            "serverReachability": "Healthy"
          },
          "recentTimeline": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "kind": "lifecycle",
              "monotonicSeconds": 1,
              "name": "app_launch",
              "wallDate": "2026-10-19T11:59:58Z"
            },
            {
              "id": "22222222-2222-2222-2222-222222222222",
              "kind": "voice",
              "monotonicSeconds": 2.5,
              "name": "voice_dropped",
              "sessionID": "ses_team_1",
              "wallDate": "2026-10-19T11:59:59Z"
            }
          ],
          "recentLogs": [
            "2026-10-19T12:00:00Z notice network: GET /api/info: HTTP 200 after 18 ms"
          ],
          "motionJumps": [
            {
              "detail": "dy=+24.0pt",
              "frame": 42,
              "frames": [],
              "id": "33333333-3333-3333-3333-333333333333",
              "kind": "offset-jump",
              "magnitudePt": 24,
              "monotonicSeconds": 2.5,
              "rowKinds": ["assistant"],
              "rows": ["row_1"],
              "runningMotions": [],
              "sessionID": "ses_team_1",
              "wallDate": "2026-10-19T11:59:59Z"
            }
          ]
        }
      }
    }
    """

  @Test func timelineSupplementAttachesRedactedProblemReportMatchingBoardSchemaAndSharedFixture() async throws {
    let enrollment = TeamFeedbackEnrollment(
      memberID: "alex",
      memberName: "Alex",
      token: "pbcap_testtoken123456",
      ingestURL: TeamFeedbackInvite.defaultIngestURL,
      enrolledAt: Date(timeIntervalSince1970: 5_000)
    )
    let reportID = UUID(uuidString: "4DB11E09-4794-431A-897C-F9571032F194")!
    let fixtureDevice = ProblemReportDevice(
      appVersion: "0.1.0",
      build: "37",
      distribution: "TestFlight",
      system: "iOS 26.0",
      model: "iPhone18,2"
    )
    let wallT0 = Date(timeIntervalSince1970: 1_792_411_198)
    let wallT1 = Date(timeIntervalSince1970: 1_792_411_199)
    let reportNow = Date(timeIntervalSince1970: 1_792_411_200)
    var diagnostics = DiagnosticsClient.testValue
    diagnostics.timeline = {
      [
        DiagnosticsEvent(
          id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
          kind: .lifecycle,
          monotonicSeconds: 1.0,
          wallDate: wallT0,
          name: "app_launch"
        ),
        DiagnosticsEvent(
          id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
          kind: .voice,
          monotonicSeconds: 2.5,
          wallDate: wallT1,
          name: "voice_dropped",
          sessionID: "ses_team_1"
        ),
      ]
    }
    diagnostics.appLog = { ["2026-10-19T12:00:00Z notice network: GET /api/info: HTTP 200 after 18 ms"] }
    diagnostics.motionJumps = {
      [
        MotionWatchEvent(
          id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
          wallDate: wallT1,
          monotonicSeconds: 2.5,
          sessionID: "ses_team_1",
          kind: .offsetJump,
          rowKinds: ["assistant"],
          rows: ["row_1"],
          detail: "dy=+24.0pt",
          frame: 42,
          magnitudePt: 24.0,
          frames: []
        ),
      ]
    }

    let existing: [String: Any] = [
      "app": "OpenCode",
      "device": "Alex’s Personal iPhone",
      "context": [
        "server": "secret-box.taila8e7c7.ts.net",
        "session": "ses_team_1",
        "developerMode": "on",
      ],
      "contextChanges": [
        ["t": 0.3, "key": "server", "value": "secret-box.taila8e7c7.ts.net"],
        ["t": 0.7, "key": "session", "value": "ses_team_2"],
      ],
      "screens": [
        ["t": 0.0, "name": "Session"],
      ],
    ]

    let supplement = await TeamFeedbackRuntime.makeTimelineSupplement(
      existing: existing,
      enrollment: enrollment,
      practiceLane: false,
      reportID: reportID,
      device: fixtureDevice,
      now: reportNow,
      diagnostics: diagnostics
    )
    #expect(JSONSerialization.isValidJSONObject(supplement))
    let serialized = String(decoding: try JSONSerialization.data(withJSONObject: supplement), as: UTF8.self)
    #expect(!serialized.contains("secret-box"))
    #expect(!serialized.contains("Alex’s Personal iPhone"))

    let context = try #require(supplement["context"] as? [String: String])
    #expect(context["server"] == nil)
    #expect(context["source"] == "team-feedback")
    #expect(context["lane"] == "team")
    #expect(context["member"] == "alex")
    #expect(context["memberName"] == "Alex")
    #expect(context["session"] == "ses_team_1")

    let report = try #require(supplement["problemReport"] as? [String: Any])
    let sharedFixture = try #require(
      JSONSerialization.jsonObject(with: Data(Self.sharedBoardTimelineFixtureJSON.utf8)) as? [String: Any]
    )
    let expectedReport = try #require(sharedFixture["problemReport"] as? [String: Any])
    let expectedBundle = try #require(expectedReport["bundle"] as? NSDictionary)

    #expect(report["id"] as? String == expectedReport["id"] as? String)
    #expect(report["createdAt"] as? String == expectedReport["createdAt"] as? String)
    #expect(report["trigger"] as? String == "scrawl")
    #expect(report["sessionID"] as? String == "ses_team_1")
    let reportMarkdown = try #require(report["reportMarkdown"] as? String)
    let expectedMarkdownPrefix = try #require(expectedReport["reportMarkdown"] as? String)
    #expect(reportMarkdown.hasPrefix(expectedMarkdownPrefix))
    #expect(reportMarkdown.contains("voice_dropped"))
    #expect(reportMarkdown.contains("GET /api/info: HTTP 200 after 18 ms"))
    #expect(reportMarkdown.contains("## Motion Watch jumps"))

    let bundle = try #require(report["bundle"] as? NSDictionary)
    #expect(bundle == expectedBundle)

    let practiceSupplement = await TeamFeedbackRuntime.makeTimelineSupplement(
      existing: existing,
      enrollment: enrollment,
      practiceLane: true,
      reportID: reportID,
      device: fixtureDevice,
      now: reportNow,
      diagnostics: diagnostics
    )
    let practiceContext = try #require(practiceSupplement["context"] as? [String: String])
    #expect(practiceContext["lane"] == "test")
    #expect(practiceSupplement["lane"] as? String == "test")
  }

  @Test func keychainPersistenceRoundTripsAndClearsWithoutTouchingPersonalScrawl() {
    let runtime = TeamFeedbackRuntime(keychain: .inMemory())
    #expect(runtime.loadEnrollment() == nil)
    let enrollment = TeamFeedbackEnrollment(
      memberID: "alex",
      memberName: "Alex",
      token: "pbcap_testtoken123456",
      ingestURL: TeamFeedbackInvite.defaultIngestURL,
      enrolledAt: Date(timeIntervalSince1970: 5_000)
    )
    runtime.saveEnrollment(enrollment)
    #expect(runtime.loadEnrollment() == enrollment)
    runtime.clearEnrollment()
    #expect(runtime.loadEnrollment() == nil)
  }

  @Test func stopPracticeRecordingAndDeactivateHandleIsStartingState() {
    var isStarting = false
    var isRecording = false
    var stopCalls = 0
    var discardCalls = 0
    var activeURL: URL?
    let driver = TeamFeedbackScrawlDriver(
      isRecording: { isRecording },
      isStarting: { isStarting },
      serverURLs: { activeURL.map { [$0] } ?? [] },
      setTeamEndpoint: { url, _ in activeURL = url },
      setNarration: { _ in },
      setTimelineSupplement: { _ in },
      setOnRecordingSubmitted: { _ in },
      start: {
        isStarting = true
        isRecording = false
      },
      stop: {
        stopCalls += 1
        isStarting = false
      },
      discard: {
        discardCalls += 1
        isStarting = false
      }
    )
    let runtime = TeamFeedbackRuntime(keychain: .inMemory(), scrawl: { driver })
    let enrollment = TeamFeedbackEnrollment(
      memberID: "alex",
      memberName: "Alex",
      token: "pbcap_testtoken123456",
      ingestURL: TeamFeedbackInvite.defaultIngestURL,
      enrolledAt: Date(timeIntervalSince1970: 5_000)
    )
    runtime.activate(enrollment, practiceLane: true)

    var prematureNotificationCount = 0
    let token = NotificationCenter.default.addObserver(
      forName: TeamFeedbackRuntime.practiceSubmittedNotification,
      object: nil,
      queue: nil
    ) { _ in
      prematureNotificationCount += 1
    }
    defer { NotificationCenter.default.removeObserver(token) }

    runtime.startPracticeRecording()
    #expect(isStarting)
    #expect(!isRecording)

    // While Scrawl is still in `isStarting`, stopping must route to `stop()`
    // rather than taking the idle fallback branch.
    runtime.stopPracticeRecording()
    #expect(stopCalls == 1)
    #expect(prematureNotificationCount == 0)

    runtime.startPracticeRecording()
    #expect(isStarting)
    runtime.deactivate()
    #expect(discardCalls == 1)
    #expect(!isStarting)
    #expect(activeURL == nil)
  }

  @Test func enrolledEndpointBuildsFinalHealthAndIngestRequestURLsWithoutDoubleIngest() throws {
    let parsedFromRoot = try #require(TeamFeedbackInvite(
      url: URL(string: "opencode://team/join?member=alex&t=pbcap_testtoken123456&url=https%3A%2F%2Fproblems.kitlangton.com")!
    ))
    let parsedFromIngestSuffix = try #require(TeamFeedbackInvite(
      url: URL(string: "opencode://team/join?member=alex&t=pbcap_testtoken123456&url=https%3A%2F%2Fproblems.kitlangton.com%2Fapi%2Fscrawl%2Fopencode-ios%2Fingest")!
    ))
    #expect(parsedFromRoot.ingestURL.absoluteString == "https://problems.kitlangton.com/api/scrawl/opencode-ios")
    #expect(parsedFromIngestSuffix.ingestURL.absoluteString == "https://problems.kitlangton.com/api/scrawl/opencode-ios")

    var configuredURLs: [URL] = []
    let driver = TeamFeedbackScrawlDriver(
      isRecording: { false },
      isStarting: { false },
      serverURLs: { configuredURLs },
      setTeamEndpoint: { url, _ in configuredURLs = url.map { [$0] } ?? [] },
      setNarration: { _ in },
      setTimelineSupplement: { _ in },
      setOnRecordingSubmitted: { _ in },
      start: {},
      stop: {},
      discard: {}
    )
    let runtime = TeamFeedbackRuntime(keychain: .inMemory(), scrawl: { driver })
    let legacyEnrollment = TeamFeedbackEnrollment(
      memberID: parsedFromRoot.memberID,
      memberName: parsedFromRoot.memberName,
      token: parsedFromRoot.token,
      ingestURL: URL(string: "https://problems.kitlangton.com/api/scrawl/opencode-ios/ingest")!,
      enrolledAt: Date(timeIntervalSince1970: 5_000)
    )
    runtime.activate(legacyEnrollment, practiceLane: false)
    defer { runtime.deactivate() }

    let configuredBase = try #require(configuredURLs.first)
    #expect(configuredBase.absoluteString == "https://problems.kitlangton.com/api/scrawl/opencode-ios")
    let healthRequest = URLRequest(url: configuredBase.appending(path: "health"))
    let ingestRequest = URLRequest(url: configuredBase.appending(path: "ingest"))
    #expect(healthRequest.url?.absoluteString == "https://problems.kitlangton.com/api/scrawl/opencode-ios/health")
    #expect(ingestRequest.url?.absoluteString == "https://problems.kitlangton.com/api/scrawl/opencode-ios/ingest")
  }

  @Test func launchInviteTaskActionReadsThroughTeamFeedbackDependency() async {
    let pendingInvite = LockIsolated<TeamFeedbackInvite?>(invite)
    let store = TestStore(initialState: TraceUploadsFeature.State()) {
      TraceUploadsFeature()
    } withDependencies: {
      $0.teamFeedback.takeLaunchInvite = {
        pendingInvite.withValue { current in
          defer { current = nil }
          return current
        }
      }
    }

    await store.send(.task) {
      $0.teamSheet = .invite(self.invite)
    }
    // A second task when nothing is stashed is a no-op.
    await store.send(.task)
  }
}
