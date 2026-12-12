import ComposableArchitecture
import Foundation
import Observation
import Testing
@testable import OpenCode

struct DiagnosticsRecorderTests {
  @Test func unfinishedRequestTimingIsForgottenOnDisableAgeAndCount() throws {
    let clock = Clock()
    let recorder = DiagnosticsRecorder(enabled: true, maximumEvents: 1, retentionSeconds: 5, defaults: nil,
                                       monotonicNow: { clock.now() })
    let url = try #require(URL(string: "https://example.invalid/api/info"))
    func start(_ id: String) { recorder.requestStarted(id: id, method: "GET", url: url, reason: nil) }
    func end(_ id: String) {
      recorder.requestEnded(id: id, method: "GET", url: url, statusCode: 200,
                            errorCategory: nil, decodedBytes: 0, contentEncoding: nil)
    }
    start("disabled")
    recorder.setEnabled(false)
    recorder.setEnabled(true)
    end("disabled")
    #expect(recorder.snapshot().last?.durationMilliseconds == nil)
    start("old")
    clock.value += 6
    _ = recorder.snapshot()
    end("old")
    #expect(recorder.snapshot().last?.durationMilliseconds == nil)
    start("first")
    clock.value += 1
    start("second")
    end("first")
    #expect(recorder.snapshot().last?.durationMilliseconds == nil)
  }

  @Test func unfinishedRequestTimingsAreSweptPeriodicallyNotPerEvent() throws {
    let clock = Clock()
    let recorder = DiagnosticsRecorder(enabled: true, maximumEvents: 5_000, retentionSeconds: 900, defaults: nil,
                                       monotonicNow: { clock.now() })
    let url = try #require(URL(string: "https://example.invalid/api/info"))
    let events = DiagnosticsRecorder.requestPruneEveryEvents * 4
    for index in 0..<events {
      recorder.requestStarted(id: "r\(index)", method: "GET", url: url, reason: nil)
    }
    // One sweep at the first event (nothing had run yet), then one every 64
    // events: four for 256, not one per event.
    #expect(recorder.requestPruneCount == 4)
  }

  @Test func streamProgressCountsLinesNotWireBytesAndOnlyMarksLongGaps() throws {
    var progress = DiagnosticsStreamProgress(startedAt: 1)
    let first = progress.receiveLine(byteCount: 12, now: 2)
    let heartbeat = progress.receiveLine(byteCount: 0, now: 3)
    let resumed = progress.receiveLine(byteCount: 18, now: 35)
    #expect(!first && !heartbeat && resumed)
    let recorder = DiagnosticsRecorder(enabled: true, defaults: nil, monotonicNow: { 40 })
    recorder.stream(.disconnected, requestID: "request", correlation: .init(), progress: progress)
    let event = try #require(recorder.snapshot().first)
    #expect(event.streamLineBytes == 30 && event.streamLines == 3)
    #expect(event.wireBytes == nil && event.decodedBytes == nil)
    #expect(event.lastEventAgeMilliseconds == 5_000)
  }
  @Test func classifiesAddressesWithoutRetainingThemOrGuessingInterfaces() {
    for (address, scope) in [
      ("127.12.0.1", DiagnosticsPathScope.loopback), ("100.64.0.1", .tailnet),
      ("100.127.255.254", .tailnet), ("100.128.0.1", .wan),
      ("172.16.0.1", .lan), ("172.32.0.1", .wan), ("169.254.1.2", .lan),
      ("::1", .loopback), ("fd7a:115c:a1e0::12", .tailnet),
      ("fe80::123%en0", .lan), ("::ffff:100.64.1.2", .tailnet), ("2606:4700::1111", .wan),
    ] {
      #expect(DiagnosticsNetworkAddress(address)?.scope == scope)
    }
    #expect(DiagnosticsNetworkAddress("100.64.0.1")?.family == .ipv4)
    #expect(DiagnosticsNetworkAddress("::ffff:100.64.0.1")?.family == .ipv6)
    for address in [nil, "", "peer.ts.net", "secret/path", "999.1.1.1"] {
      #expect(DiagnosticsNetworkAddress(address) == nil)
    }
  }

  @Test func failurePhaseUsesOnlyUnfinishedTimestampEvidence() {
    let date = Date(timeIntervalSince1970: 1)
    var phases = DiagnosticsNetworkPhases()
    #expect(phases.unfinished == nil)
    phases.dnsStart = date
    #expect(phases.unfinished == .dns)
    phases.dnsEnd = date
    phases.connectStart = date
    #expect(phases.unfinished == .tcp)
    phases.tlsStart = date
    #expect(phases.unfinished == .tls, "TLS is nested in connect")
    phases.tlsEnd = date
    phases.connectEnd = date
    phases.requestStart = date
    #expect(phases.unfinished == .requestWrite)
    phases.requestEnd = date
    #expect(phases.unfinished == .ttfb)
    phases.responseStart = date
    #expect(phases.unfinished == .bodyRead)
    phases.responseEnd = date
    #expect(phases.unfinished == nil)
  }

  @Test func missingResponseBytesStayUnknownAndDecodeIsAnIndependentMeasurement() throws {
    let recorder = DiagnosticsRecorder(enabled: true, defaults: nil)
    let url = try #require(URL(string: "https://example.invalid/api/info"))
    recorder.requestEnded(id: "failed", method: "GET", url: url, statusCode: nil,
                          errorCategory: .timeout, decodedBytes: nil, contentEncoding: nil, failurePhase: .ttfb)
    recorder.decoded(requestID: "other", correlation: .init(attempt: 2), milliseconds: 13, failed: true)
    let events = recorder.snapshot()
    #expect(events[0].decodedBytes == nil && events[0].contentEncoding == nil)
    #expect(events[0].failurePhase == .ttfb)
    #expect(events[1].decodeMilliseconds == 13 && events[1].failurePhase == .decode)
    #expect(events[1].attempt == 2)
  }

  nonisolated final class Clock: @unchecked Sendable {
    var value: TimeInterval = 100
    var calls = 0

    func now() -> TimeInterval {
      calls += 1
      return value
    }
  }

  @Test
  func boundsByCountAndAgeAndUsesMonotonicDurations() throws {
    let clock = Clock()
    let recorder = DiagnosticsRecorder(
      enabled: true, maximumEvents: 3, retentionSeconds: 10, defaults: nil,
      monotonicNow: { clock.now() }, wallNow: { Date(timeIntervalSince1970: 1_000) }
    )
    let url = try #require(URL(string: "https://example.test/api/session/ses_safe/message?password=hunter2"))
    recorder.requestStarted(id: "one", method: "GET", url: url, reason: "refresh")
    clock.value = 101.25
    recorder.requestEnded(
      id: "one", method: "GET", url: url, statusCode: 200,
      errorCategory: nil, decodedBytes: 1_024, contentEncoding: "gzip"
    )
    recorder.recordMark("snapshot_apply", sessionID: "ses_safe")
    recorder.recordMark("fresh_content_laid_out", sessionID: "ses_safe")

    let bounded = recorder.snapshot()
    #expect(bounded.count == 3)
    #expect(bounded.first?.durationMilliseconds == 1_250)
    #expect(bounded.first?.path == "/api/session/ses_safe/message?password=<redacted>")

    clock.value = 112
    recorder.recordMark("after_retention", sessionID: nil)
    #expect(recorder.snapshot().map(\.name) == ["after_retention"])
  }

  /// A full recorder drops its oldest event per new one without shifting
  /// the rest: memory stays within the cap plus one chunk, and the snapshot
  /// keeps exact arrival order across chunk boundaries.
  @Test
  func fullRecorderDropsTheOldestInOrderWithinOneChunkOfTheCap() {
    let clock = Clock()
    let cap = 600
    let recorder = DiagnosticsRecorder(enabled: true, maximumEvents: cap, retentionSeconds: 900, defaults: nil,
                                       monotonicNow: { clock.now() })
    for index in 0..<5_000 {
      recorder.recordMark("m\(index)", sessionID: nil)
      #expect(recorder.storedEventCount <= cap + DiagnosticsTimeline.chunkSize)
    }
    #expect(recorder.snapshot().map(\.name) == (4_400..<5_000).map { "m\($0)" })
    // A snapshot shares the chunks; recording after it changes neither.
    let before = recorder.snapshot()
    recorder.recordMark("after", sessionID: nil)
    #expect(before.count == cap && before.last?.name == "m4999")
    #expect(recorder.snapshot().last?.name == "after")
  }

  @Test
  func retentionDropsAgedEventsAcrossChunksAndTranscriptsOffForgetsExcerpts() {
    let clock = Clock()
    let recorder = DiagnosticsRecorder(enabled: true, maximumEvents: 5_000, retentionSeconds: 10, defaults: nil,
                                       monotonicNow: { clock.now() })
    recorder.setIncludesTranscripts(true)
    for index in 0..<700 {
      clock.value = 100 + Double(index) / 100
      recorder.recordVoice("v\(index)", sessionID: nil, excerpt: "said \(index)")
    }
    // At 113.5 the events before 103.5 (the first 350) have aged out.
    clock.value = 113.5
    let kept = recorder.snapshot()
    #expect(kept.map(\.name) == (350..<700).map { "v\($0)" })
    #expect(kept.allSatisfy { $0.excerpt != nil })
    recorder.setIncludesTranscripts(false)
    #expect(recorder.snapshot().allSatisfy { $0.excerpt == nil })
    recorder.setIncludesTranscripts(true)
    #expect(recorder.snapshot().allSatisfy { $0.excerpt == nil }, "Excerpts are forgotten, not hidden")
    clock.value = 200
    #expect(recorder.snapshot().isEmpty)
    #expect(recorder.storedEventCount == 0)
  }

  @Test
  func timelineRemovesAcrossChunkBoundaries() {
    var timeline = DiagnosticsTimeline()
    func event(_ index: Int) -> DiagnosticsEvent {
      DiagnosticsEvent(id: UUID(), kind: .mark, monotonicSeconds: Double(index), wallDate: .distantPast, name: "e\(index)")
    }
    for index in 0..<1_000 { timeline.append(event(index)) }
    timeline.removeFirst(255)
    #expect(timeline.first?.name == "e255" && timeline.count == 745)
    timeline.removeFirst(1)
    #expect(timeline.first?.name == "e256" && timeline.storedCount == 1_000 - 256)
    timeline.removeFirst(500)
    #expect(timeline.events.map(\.name) == (756..<1_000).map { "e\($0)" })
    timeline.removeFirst { $0.monotonicSeconds < 900 }
    #expect(timeline.first?.name == "e900" && timeline.count == 100)
    timeline.removeFirst(1_000)
    #expect(timeline.isEmpty && timeline.events.isEmpty && timeline.storedCount == 0)
    timeline.append(event(1))
    #expect(timeline.events.map(\.name) == ["e1"])
  }

  /// Streaming-rate marks reach only the lab and perf-signpost runs: in any
  /// other build they return before building their values.
  @Test
  func streamingMarksDoNoWorkOutsideALabOrPerfRun() {
    #expect(!PerfTimeline.isEnabled)
    var built = 0
    func values() -> [String: Int] {
      built += 1
      return ["changed": 1]
    }
    for _ in 0..<200 { LabMarks.streamingMark("snapshot_apply", sessionID: "ses_1", values: values()) }
    #expect(built == 0)
  }

  @Test
  func socketErrnosClassifyAsOfflineOrTimeout() {
    let posix = { (code: Int32) in DiagnosticsErrorCategory(NSError(domain: NSPOSIXErrorDomain, code: Int(code))) }
    for code in [ENOTCONN, ECONNRESET, ECONNABORTED, EPIPE, ENETDOWN, ENETUNREACH, EHOSTDOWN, EHOSTUNREACH] {
      #expect(posix(code) == .offline)
    }
    #expect(posix(ETIMEDOUT) == .timeout)
    #expect(posix(EACCES) == .transport)
    #expect(DiagnosticsErrorCategory(URLError(.networkConnectionLost)) == .offline)
    #expect(DiagnosticsErrorCategory(NSError(domain: NSCocoaErrorDomain, code: Int(ENOTCONN))) == .transport)
  }

  @Test
  func voiceSocketEventsAreStreamEventsWithTheirCodes() throws {
    let recorder = DiagnosticsRecorder(enabled: true, defaults: nil)
    let underlying = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTCONN))
    let failure = NSError(domain: NSURLErrorDomain, code: URLError.unknown.rawValue, userInfo: [NSUnderlyingErrorKey: underlying])
    let diagnostic = RealtimeTransportDiagnostic(error: failure, closeCode: .abnormalClosure, closeReason: "  ")
    #expect(diagnostic.closeReason == nil)
    #expect(diagnostic.errorCategory == .offline)
    #expect(RealtimeTransportDiagnostic(error: RealtimeClientError.transportLost(diagnostic)) == diagnostic)

    recorder.recordVoiceSocketEvent(
      "voice_socket_dropped",
      domain: diagnostic.domain,
      code: diagnostic.code,
      closeCode: diagnostic.closeCode,
      underlyingDomain: diagnostic.underlyingDomain,
      underlyingCode: diagnostic.underlyingCode,
      closeReason: "going away",
      errorCategory: diagnostic.errorCategory
    )
    recorder.recordMark("voice_socket_reconnected", sessionID: nil)

    let events = recorder.snapshot()
    #expect(events.map(\.kind) == [.stream, .stream])
    let dropped = try #require(events.first)
    #expect(dropped.reason == "domain=NSURLErrorDomain code=-1 closeCode=1006 underlying=NSPOSIXErrorDomain:57 closeReason=going away")
    #expect(dropped.statusCode == -1)
    #expect(recorder.exportText().contains("voice_socket_dropped status=-1 error=offline domain=NSURLErrorDomain"))
  }

  @Test
  func disabledPathRecordsNothing() {
    let clock = Clock()
    let recorder = DiagnosticsRecorder(enabled: false, defaults: nil, monotonicNow: { clock.now() })
    recorder.recordMark("secret prompt body", sessionID: "ses_private")
    #expect(recorder.snapshot().isEmpty)
    #expect(clock.calls == 0)
  }

  @Test
  func exportsNeverContainQueryValuesOrAuthorizationHeaders() throws {
    let recorder = DiagnosticsRecorder(enabled: true, defaults: nil)
    let url = try #require(URL(string: "https://user:password@example.test/api/session/ses_123?password=super-secret&token=private"))
    recorder.requestStarted(id: "request", method: "GET", url: url, reason: "test")
    recorder.requestEnded(
      id: "request", method: "GET", url: url, statusCode: 200,
      errorCategory: nil, decodedBytes: 20, contentEncoding: "gzip"
    )
    let export = String(decoding: recorder.exportJSON(), as: UTF8.self)
    #expect(export.contains("ses_123"))
    #expect(export.contains("password=<redacted>"))
    #expect(!export.contains("super-secret"))
    #expect(!export.contains("private"))
    #expect(!export.localizedCaseInsensitiveContains("Authorization"))
    #expect(!export.contains("user:password"))
  }

  @Test
  func textExportSnapshot() {
    let event = DiagnosticsEvent(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
      kind: .requestEnd,
      monotonicSeconds: 42,
      wallDate: Date(timeIntervalSince1970: 0),
      name: "request_end",
      navigationEpoch: 2,
      method: "GET",
      path: "/api/session/ses_example/message?limit=<redacted>",
      statusCode: 200,
      durationMilliseconds: 125,
      decodedBytes: 326_000,
      contentEncoding: "gzip"
    )
    #expect(DiagnosticsRecorder.exportText([event]) == """
    OpenCode diagnostics
    Events: 1

    +0.000s [requestEnd] request_end epoch=2 GET /api/session/ses_example/message?limit=<redacted> 125ms status=200 decoded=326000 encoding=gzip
    """ + "\n")
  }

  @Test
  func classifiesTransportAndHTTPFailures() {
    #expect(DiagnosticsErrorCategory(URLError(.timedOut)) == .timeout)
    #expect(DiagnosticsErrorCategory(URLError(.notConnectedToInternet)) == .offline)
    #expect(DiagnosticsErrorCategory(URLError(.cancelled)) == .cancelled)
    #expect(DiagnosticsErrorCategory(status: 401) == .unauthorized)
    #expect(DiagnosticsErrorCategory(status: 404) == .notFound)
    #expect(DiagnosticsErrorCategory(status: 503) == .server(503))
  }

  @Test
  func headerResolutionNotifiesObserversWhenChanged() {
    let recorder = DiagnosticsRecorder(enabled: true, defaults: nil)
    let env = SessionHeaderStyle.Environment(osVersion: "27.0")
    let resolved = SessionHeaderStyle.shipped.resolved(for: env)
    let invalidations = LockIsolated(0)
    withObservationTracking {
      _ = recorder.lastHeaderResolution
    } onChange: {
      invalidations.withValue { $0 += 1 }
    }
    recorder.recordHeader(env, resolved)
    #expect(invalidations.value == 1)
    #expect(recorder.lastHeaderResolution?.environment == env)
    #expect(recorder.lastHeaderResolution?.resolved == resolved)

    withObservationTracking {
      _ = recorder.lastHeaderResolution
    } onChange: {
      invalidations.withValue { $0 += 1 }
    }
    recorder.recordHeader(env, resolved)
    #expect(invalidations.value == 1, "Unchanged header resolution does not re-invalidate observers")
  }
}
