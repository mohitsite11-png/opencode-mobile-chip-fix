import ComposableArchitecture
import Foundation
import MetricKit
import OSLog
import Synchronization

/// A single MetricKit diagnostic or daily metric payload retained on device.
/// Payloads stay on this iPhone unless the user explicitly exports diagnostics
/// via Settings › Diagnostics › Troubleshooting › Share.
nonisolated struct MetricKitPayload: Codable, Equatable, Identifiable, Sendable {
  enum Kind: String, Codable, Equatable, Sendable {
    case diagnostic
    case metric
  }

  struct Counts: Codable, Equatable, Sendable {
    var crashes: Int = 0
    var hangs: Int = 0
    var cpuExceptions: Int = 0
    var diskWriteExceptions: Int = 0
    var appLaunches: Int = 0
    var memoryExceptions: Int = 0
    var metricGroups: [String] = []
    var terminationCategory: String? = nil
  }

  var id: UUID
  var kind: Kind
  var receivedAt: Date
  var windowStart: Date
  var windowEnd: Date
  var applicationVersion: String?
  var counts: Counts
  var jsonUTF8: String

  var byteCount: Int {
    jsonUTF8.utf8.count
  }

  /// Privacy-safe summary of counts and types only; never stack frames, paths, or user text.
  var logSummary: String {
    switch kind {
    case .diagnostic:
      var parts = [
        "kind=diagnostic",
        "crashes=\(counts.crashes)",
        "hangs=\(counts.hangs)",
        "cpu=\(counts.cpuExceptions)",
        "disk=\(counts.diskWriteExceptions)",
        "launch=\(counts.appLaunches)",
      ]
      if counts.memoryExceptions > 0 {
        parts.append("memory=\(counts.memoryExceptions)")
      }
      if let category = counts.terminationCategory, !category.isEmpty {
        parts.append("termination=\(category)")
      }
      parts.append("bytes=\(byteCount)")
      return parts.joined(separator: " ")
    case .metric:
      let groups = counts.metricGroups.isEmpty ? "daily" : counts.metricGroups.joined(separator: ",")
      return "kind=metric groups=\(groups) bytes=\(byteCount)"
    }
  }
}

/// Bounded on-device store for MetricKit diagnostic and daily metric payloads
/// in Application Support (`OpenCode/Diagnostics/MetricKit`).
///
/// Synchronous snapshots (`payloads()`) read exclusively from memory; all JSON
/// encoding, decoding, and file I/O run on a serial background queue outside
/// the state mutex.
nonisolated final class MetricKitStore: @unchecked Sendable {
  static let defaultMaximumPayloads = 20
  static let defaultMaximumBytes = 2 * 1_024 * 1_024
  static let defaultMaximumSinglePayloadBytes = 256 * 1_024

  private struct State {
    var payloads: [MetricKitPayload] = []
    var loaded = false
    var generation = 0
  }

  private struct OversizedPayloadSummary: Codable, Equatable, Sendable {
    var summarizedOversizedPayload = true
    var kind: MetricKitPayload.Kind
    var originalBytes: Int
    var maximumBytes: Int
    var applicationVersion: String?
    var counts: MetricKitPayload.Counts
  }

  let directory: URL
  let maximumPayloads: Int
  let maximumBytes: Int
  let maximumSinglePayloadBytes: Int
  private let isRecordingEnabled: @Sendable () -> Bool
  private let queue = DispatchQueue(label: "opencode.diagnostics.metrickit", qos: .utility)
  private let state = Mutex(State())
  private let notifier = CoalescedNotifier()

  private var fileURL: URL {
    directory.appending(component: "metrickit-payloads.json")
  }

  init(
    directory: URL,
    maximumPayloads: Int = MetricKitStore.defaultMaximumPayloads,
    maximumBytes: Int = MetricKitStore.defaultMaximumBytes,
    maximumSinglePayloadBytes: Int = MetricKitStore.defaultMaximumSinglePayloadBytes,
    isRecordingEnabled: @escaping @Sendable () -> Bool = { true }
  ) {
    self.directory = directory
    self.maximumPayloads = max(1, maximumPayloads)
    self.maximumBytes = max(1_024, maximumBytes)
    self.maximumSinglePayloadBytes = max(256, min(maximumSinglePayloadBytes, self.maximumBytes))
    self.isRecordingEnabled = isRecordingEnabled
    queue.async { [self] in
      loadIfNeededOnQueue()
    }
  }

  static func liveDirectory() -> URL {
    .applicationSupportDirectory
      .appending(component: "OpenCode", directoryHint: .isDirectory)
      .appending(component: "Diagnostics", directoryHint: .isDirectory)
      .appending(component: "MetricKit", directoryHint: .isDirectory)
  }

  func record(_ payload: MetricKitPayload) {
    guard isRecordingEnabled() else { return }
    let bounded = Self.boundedSinglePayload(payload, maxBytes: maximumSinglePayloadBytes)
    let retainedCount = state.withLock { state -> Int in
      state.payloads.append(bounded)
      if state.payloads.count > maximumPayloads {
        state.payloads.removeFirst(state.payloads.count - maximumPayloads)
      }
      return state.payloads.count
    }
    queue.async { [self] in
      loadIfNeededOnQueue()
      persistOnQueue()
    }
    AppLog.app.notice(
      "MetricKit stored payload: \(bounded.logSummary) retained=\(retainedCount)"
    )
    notifyChange()
  }

  /// Synchronous in-memory snapshot; never performs disk I/O on the calling thread.
  func payloads() -> [MetricKitPayload] {
    guard isRecordingEnabled() else { return [] }
    return state.withLock { $0.payloads }
  }

  func clear() {
    let gen = state.withLock { state -> Int in
      state.generation += 1
      state.loaded = true
      state.payloads.removeAll()
      return state.generation
    }
    queue.async { [self] in
      guard state.withLock({ $0.generation == gen }) else { return }
      try? FileManager.default.removeItem(at: fileURL)
    }
    notifyChange()
  }

  /// Waits for queued loads, encodes, and writes; used by unit tests.
  func flush() {
    queue.sync {}
  }

  private func loadIfNeededOnQueue() {
    let (alreadyLoaded, gen) = state.withLock { ($0.loaded, $0.generation) }
    guard !alreadyLoaded else { return }
    let diskPayloads = Self.loadFromDisk(at: fileURL)
    let needsPersist = state.withLock { state -> Bool in
      guard !state.loaded, state.generation == gen else { return false }
      state.loaded = true
      guard !diskPayloads.isEmpty else { return false }
      let existingIDs = Set(state.payloads.map(\.id))
      let older = diskPayloads.filter { !existingIDs.contains($0.id) }
      let hadNewerInMemory = !state.payloads.isEmpty
      state.payloads = older + state.payloads
      if state.payloads.count > maximumPayloads {
        state.payloads.removeFirst(state.payloads.count - maximumPayloads)
      }
      return hadNewerInMemory
    }
    if needsPersist {
      persistOnQueue()
    }
    if !diskPayloads.isEmpty {
      notifyChange()
    }
  }

  private func persistOnQueue() {
    let (snapshot, gen) = state.withLock { ($0.payloads, $0.generation) }
    var trimmed = snapshot
    let data = Self.encodeAndTrim(
      &trimmed,
      maximumPayloads: maximumPayloads,
      maximumBytes: maximumBytes
    )
    let keptIDs = Set(trimmed.map(\.id))
    let droppedIDs = Set(snapshot.map(\.id)).subtracting(keptIDs)
    let shouldWrite = state.withLock { state -> Bool in
      guard state.generation == gen else { return false }
      if !droppedIDs.isEmpty {
        state.payloads.removeAll { droppedIDs.contains($0.id) }
      }
      return true
    }
    if shouldWrite {
      Self.writeDataToDisk(data, directory: directory, fileURL: fileURL)
    }
  }

  private func notifyChange() {
    notifier.schedule(object: self)
  }

  /// Summarizes any payload over `maxBytes` (or with invalid JSON) into a valid
  /// JSON summary object so retained `jsonUTF8` is never truncated mid-JSON.
  static func boundedSinglePayload(_ payload: MetricKitPayload, maxBytes: Int) -> MetricKitPayload {
    if payload.byteCount <= maxBytes, isValidJSON(payload.jsonUTF8) {
      return payload
    }
    var copy = payload
    let summary = OversizedPayloadSummary(
      kind: payload.kind,
      originalBytes: payload.byteCount,
      maximumBytes: maxBytes,
      applicationVersion: payload.applicationVersion,
      counts: payload.counts
    )
    let summaryData = (try? encoder.encode(summary)) ?? Data("{\"summarizedOversizedPayload\":true}".utf8)
    copy.jsonUTF8 = String(decoding: summaryData, as: UTF8.self)
    return copy
  }

  static func isValidJSON(_ string: String) -> Bool {
    guard let data = string.data(using: .utf8), !data.isEmpty else { return false }
    return (try? JSONSerialization.jsonObject(with: data)) != nil
  }

  fileprivate static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return encoder
  }()

  private static let decoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }()

  /// Enforces both `maximumPayloads` and `maximumBytes` against the actual
  /// encoded `[MetricKitPayload]` file bytes.
  private static func encodeAndTrim(
    _ payloads: inout [MetricKitPayload],
    maximumPayloads: Int,
    maximumBytes: Int
  ) -> Data {
    if payloads.count > maximumPayloads {
      payloads.removeFirst(payloads.count - maximumPayloads)
    }
    var data = (try? encoder.encode(payloads)) ?? Data("[]".utf8)
    while data.count > maximumBytes, !payloads.isEmpty {
      payloads.removeFirst()
      data = (try? encoder.encode(payloads)) ?? Data("[]".utf8)
    }
    return data
  }

  private static func loadFromDisk(at fileURL: URL) -> [MetricKitPayload] {
    guard let data = try? Data(contentsOf: fileURL) else { return [] }
    return (try? decoder.decode([MetricKitPayload].self, from: data)) ?? []
  }

  private static func writeDataToDisk(_ data: Data, directory: URL, fileURL: URL) {
    let manager = FileManager.default
    try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
    try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }
}

// MARK: - Live Subscriber (Private Process-Wide Instance)

private nonisolated final class LiveMetricKitSubscriber: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
  fileprivate static let shared = LiveMetricKitSubscriber()

  let store = MetricKitStore(
    directory: MetricKitStore.liveDirectory(),
    isRecordingEnabled: { DiagnosticsRecorder.shared.isEnabled }
  )
  private let started = Mutex(false)
  private let tasks = Mutex<[Task<Void, Never>]>([])

  func start() {
    let shouldStart = started.withLock { alreadyStarted in
      defer { alreadyStarted = true }
      return !alreadyStarted
    }
    guard shouldStart else { return }

#if compiler(>=6.4)
    if #available(iOS 27.0, *) {
      startModernStreams()
    } else {
      MXMetricManager.shared.add(self)
    }
#else
    MXMetricManager.shared.add(self)
#endif
  }

#if compiler(>=6.4)
  @available(iOS 27.0, *)
  private func startModernStreams() {
    let manager = MetricManager()
    let diagnosticTask = Task.detached(priority: .utility) { [store] in
      for await report in manager.diagnosticReports {
        // A memory-exception or stack-overflow report can carry a call-stack
        // tree hundreds of frames deep. JSONEncoder recurses once per frame
        // and overflows the 512 KB cooperative-pool stack.
        if let payload = await LargeStack.run({ Self.makePayload(from: report) }) {
          store.record(payload)
        }
      }
    }
    let metricTask = Task.detached(priority: .utility) { [store] in
      for await report in manager.metricReports {
        if let payload = Self.makePayload(from: report) {
          store.record(payload)
        }
      }
    }
    tasks.withLock { $0 = [diagnosticTask, metricTask] }
  }
#endif

  func didReceive(_ payloads: [MXDiagnosticPayload]) {
    for payload in payloads {
      store.record(Self.makePayload(from: payload))
    }
  }

  func didReceive(_ payloads: [MXMetricPayload]) {
    for payload in payloads {
      store.record(Self.makePayload(from: payload))
    }
  }

  static func makePayload(from payload: MXDiagnosticPayload, receivedAt: Date = Date()) -> MetricKitPayload {
    let counts = MetricKitPayload.Counts(
      crashes: payload.crashDiagnostics?.count ?? 0,
      hangs: payload.hangDiagnostics?.count ?? 0,
      cpuExceptions: payload.cpuExceptionDiagnostics?.count ?? 0,
      diskWriteExceptions: payload.diskWriteExceptionDiagnostics?.count ?? 0,
      appLaunches: payload.appLaunchDiagnostics?.count ?? 0
    )
    let version = payload.crashDiagnostics?.first?.applicationVersion
      ?? payload.hangDiagnostics?.first?.applicationVersion
      ?? payload.cpuExceptionDiagnostics?.first?.applicationVersion
      ?? payload.diskWriteExceptionDiagnostics?.first?.applicationVersion
      ?? payload.appLaunchDiagnostics?.first?.applicationVersion
    let json = String(decoding: payload.jsonRepresentation(), as: UTF8.self)
    return MetricKitPayload(
      id: UUID(),
      kind: .diagnostic,
      receivedAt: receivedAt,
      windowStart: payload.timeStampBegin,
      windowEnd: payload.timeStampEnd,
      applicationVersion: version,
      counts: counts,
      jsonUTF8: json
    )
  }

  static func makePayload(from payload: MXMetricPayload, receivedAt: Date = Date()) -> MetricKitPayload {
    var groups: [String] = []
    if payload.cpuMetrics != nil { groups.append("cpu") }
    if payload.gpuMetrics != nil { groups.append("gpu") }
    if payload.memoryMetrics != nil { groups.append("memory") }
    if payload.applicationLaunchMetrics != nil { groups.append("appLaunch") }
    if payload.applicationResponsivenessMetrics != nil { groups.append("responsiveness") }
    if payload.applicationExitMetrics != nil { groups.append("appExit") }
    if payload.diskIOMetrics != nil { groups.append("diskIO") }
    if payload.diskSpaceUsageMetrics != nil { groups.append("diskSpace") }
    if payload.networkTransferMetrics != nil { groups.append("network") }
    if payload.animationMetrics != nil { groups.append("animation") }
    let json = String(decoding: payload.jsonRepresentation(), as: UTF8.self)
    return MetricKitPayload(
      id: UUID(),
      kind: .metric,
      receivedAt: receivedAt,
      windowStart: payload.timeStampBegin,
      windowEnd: payload.timeStampEnd,
      applicationVersion: payload.latestApplicationVersion,
      counts: MetricKitPayload.Counts(metricGroups: groups),
      jsonUTF8: json
    )
  }

#if compiler(>=6.4)
  @available(iOS 27.0, *)
  static func makePayload(from report: DiagnosticReport, receivedAt: Date = Date()) -> MetricKitPayload? {
    guard let data = try? MetricKitStore.encoder.encode(report) else { return nil }
    var counts = MetricKitPayload.Counts()
    switch report.result {
    case let .crash(crash):
      counts.crashes = 1
      counts.terminationCategory = crash.terminationCategory?.rawValue
    case .hang:
      counts.hangs = 1
    case .cpuException:
      counts.cpuExceptions = 1
    case .diskWriteException:
      counts.diskWriteExceptions = 1
    case .appLaunch:
      counts.appLaunches = 1
    case .memoryException:
      counts.memoryExceptions = 1
    @unknown default:
      break
    }
    return MetricKitPayload(
      id: UUID(),
      kind: .diagnostic,
      receivedAt: receivedAt,
      windowStart: report.timeRange.start,
      windowEnd: report.timeRange.end,
      applicationVersion: "\(report.environment.applicationVersion) (\(report.environment.applicationBuildVersion))",
      counts: counts,
      jsonUTF8: String(decoding: data, as: UTF8.self)
    )
  }

  @available(iOS 27.0, *)
  static func makePayload(from report: MetricReport, receivedAt: Date = Date()) -> MetricKitPayload? {
    guard let data = try? MetricKitStore.encoder.encode(report) else { return nil }
    let groupNames = Set(
      report.intervalEntries.flatMap { $0.values.map { $0.metricGroup.rawValue } }
        + report.stateEntries.flatMap { $0.values.map { $0.metricGroup.rawValue } }
    ).sorted()
    let version = report.environment.map { "\($0.latestApplicationVersion) (\($0.applicationBuildVersion))" }
    return MetricKitPayload(
      id: UUID(),
      kind: .metric,
      receivedAt: receivedAt,
      windowStart: report.timeRange.start,
      windowEnd: report.timeRange.end,
      applicationVersion: version,
      counts: MetricKitPayload.Counts(metricGroups: groupNames),
      jsonUTF8: String(decoding: data, as: UTF8.self)
    )
  }
#endif
}

// MARK: - Large Stack

/// Runs deeply recursive work (encoding MetricKit call-stack trees) on a
/// dedicated thread whose stack is far larger than a cooperative-pool or
/// secondary thread's 512 KB.
nonisolated enum LargeStack {
  static let stackSize = 16 * 1024 * 1024

  static func run<Value: Sendable>(_ body: @escaping @Sendable () -> Value) async -> Value {
    await withCheckedContinuation { continuation in
      let thread = Thread { continuation.resume(returning: body()) }
      thread.stackSize = stackSize
      thread.qualityOfService = .utility
      thread.start()
    }
  }
}

// MARK: - Dependency Client

nonisolated struct MetricKitClient: Sendable {
  var start: @Sendable () -> Void = {}
  var payloads: @Sendable () -> [MetricKitPayload] = { [] }
  var record: @Sendable (MetricKitPayload) -> Void = { _ in }
  var clear: @Sendable () -> Void = {}
}

nonisolated extension MetricKitClient: DependencyKey {
  static let liveValue = Self(
    start: { LiveMetricKitSubscriber.shared.start() },
    payloads: { LiveMetricKitSubscriber.shared.store.payloads() },
    record: { LiveMetricKitSubscriber.shared.store.record($0) },
    clear: { LiveMetricKitSubscriber.shared.store.clear() }
  )

  static let testValue = Self()
}
