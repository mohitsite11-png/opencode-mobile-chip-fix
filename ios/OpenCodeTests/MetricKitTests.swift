import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

struct MetricKitTests {
  private let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

  private func makeDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appending(component: "metrickit-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func sampleDiagnosticPayload(
    index: Int,
    crashes: Int = 1,
    hangs: Int = 0,
    cpu: Int = 0,
    disk: Int = 0,
    jsonSize: Int = 64
  ) -> MetricKitPayload {
    let padding = String(repeating: "x", count: max(0, jsonSize - 24))
    let json = "{\"idx\":\(index),\"pad\":\"\(padding)\"}"
    return MetricKitPayload(
      id: UUID(),
      kind: .diagnostic,
      receivedAt: baseDate.addingTimeInterval(TimeInterval(index)),
      windowStart: baseDate.addingTimeInterval(TimeInterval(index * 60)),
      windowEnd: baseDate.addingTimeInterval(TimeInterval(index * 60 + 60)),
      applicationVersion: "0.1.0 (37)",
      counts: MetricKitPayload.Counts(
        crashes: crashes,
        hangs: hangs,
        cpuExceptions: cpu,
        diskWriteExceptions: disk,
        terminationCategory: crashes > 0 ? "badAccess" : nil
      ),
      jsonUTF8: json
    )
  }

  private func sampleMetricPayload(index: Int, groups: [String] = ["cpu", "memory"], jsonSize: Int = 64) -> MetricKitPayload {
    let padding = String(repeating: "m", count: max(0, jsonSize - 24))
    let json = "{\"idx\":\(index),\"pad\":\"\(padding)\"}"
    return MetricKitPayload(
      id: UUID(),
      kind: .metric,
      receivedAt: baseDate.addingTimeInterval(TimeInterval(index)),
      windowStart: baseDate.addingTimeInterval(TimeInterval(index * 3_600)),
      windowEnd: baseDate.addingTimeInterval(TimeInterval((index + 24) * 3_600)),
      applicationVersion: "0.1.0 (37)",
      counts: MetricKitPayload.Counts(metricGroups: groups),
      jsonUTF8: json
    )
  }

  @Test
  func storeDefaultsCapSinglePayloadAt256KiBAndTotalAt2MiB() {
    #expect(MetricKitStore.defaultMaximumPayloads == 20)
    #expect(MetricKitStore.defaultMaximumBytes == 2 * 1_024 * 1_024)
    #expect(MetricKitStore.defaultMaximumSinglePayloadBytes == 256 * 1_024)
  }

  @Test
  func storeBoundsByPayloadCountAndPersistsAsynchronouslyAcrossReloads() throws {
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = MetricKitStore(directory: dir, maximumPayloads: 3, maximumBytes: 64 * 1_024)
    for index in 1...5 {
      store.record(sampleDiagnosticPayload(index: index))
    }
    store.flush()

    let retained = store.payloads()
    #expect(retained.count == 3)
    #expect(retained.first?.jsonUTF8.contains("\"idx\":3") == true)
    #expect(retained.last?.jsonUTF8.contains("\"idx\":5") == true)

    let reloaded = MetricKitStore(directory: dir, maximumPayloads: 3, maximumBytes: 64 * 1_024)
    reloaded.flush()
    #expect(reloaded.payloads() == retained)

    reloaded.clear()
    #expect(reloaded.payloads().isEmpty)
    reloaded.flush()

    let afterClear = MetricKitStore(directory: dir)
    afterClear.flush()
    #expect(afterClear.payloads().isEmpty)
  }

  @Test
  func storeEnforcesEncodedFileByteLimitAndSummarizesOversizedPayloadsAsValidJSON() throws {
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let maxFileBytes = 2_400
    let maxSingleBytes = 900
    let store = MetricKitStore(
      directory: dir,
      maximumPayloads: 20,
      maximumBytes: maxFileBytes,
      maximumSinglePayloadBytes: maxSingleBytes
    )

    store.record(sampleDiagnosticPayload(index: 1, jsonSize: 800))
    store.record(sampleMetricPayload(index: 2, jsonSize: 800))
    store.record(sampleDiagnosticPayload(index: 3, hangs: 2, jsonSize: 800))
    store.flush()

    let fileURL = dir.appending(component: "metrickit-payloads.json")
    let fileData = try Data(contentsOf: fileURL)
    #expect(fileData.count <= maxFileBytes, "Encoded file bytes on disk must stay within maximumBytes")

    let retained = store.payloads()
    #expect(retained.count == 2)
    #expect(retained.first?.jsonUTF8.contains("\"idx\":2") == true)
    #expect(retained.last?.jsonUTF8.contains("\"idx\":3") == true)
    for item in retained {
      #expect(MetricKitStore.isValidJSON(item.jsonUTF8))
    }

    // Oversized single payload is summarized into valid JSON rather than truncated mid-string.
    let oversized = sampleDiagnosticPayload(index: 4, crashes: 2, hangs: 1, jsonSize: 5_000)
    store.record(oversized)
    store.flush()
    let afterOversized = store.payloads()
    let summarized = try #require(afterOversized.last)
    #expect(summarized.byteCount <= maxSingleBytes)
    #expect(MetricKitStore.isValidJSON(summarized.jsonUTF8), "Summarized oversized payload must remain valid JSON")
    let obj = try #require(
      JSONSerialization.jsonObject(with: Data(summarized.jsonUTF8.utf8)) as? [String: Any]
    )
    #expect(obj["summarizedOversizedPayload"] as? Bool == true)
    #expect(obj["originalBytes"] as? Int == oversized.byteCount)

    let updatedFileData = try Data(contentsOf: fileURL)
    #expect(updatedFileData.count <= maxFileBytes)
  }

  @Test
  func storePostsDidChangeNotificationOnMainThread() async throws {
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = MetricKitStore(directory: dir)
    let postedOnMain = LockIsolated<Bool?>(nil)
    let token = NotificationCenter.default.addObserver(
      forName: DiagnosticsRecorder.didChange,
      object: store,
      queue: nil
    ) { _ in
      postedOnMain.setValue(Thread.isMainThread)
    }
    defer { NotificationCenter.default.removeObserver(token) }

    let payload = sampleDiagnosticPayload(index: 1)
    await Task.detached {
      store.record(payload)
    }.value

    for _ in 0..<100 where postedOnMain.value == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(postedOnMain.value == true, "DiagnosticsRecorder.didChange must be posted on the main queue")
    store.flush()
  }

  @Test
  func storeSkipsRecordingWhenDiagnosticsDisabled() throws {
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let enabled = LockIsolated(false)
    let store = MetricKitStore(directory: dir, isRecordingEnabled: { enabled.value })
    store.record(sampleDiagnosticPayload(index: 1))
    store.flush()
    #expect(store.payloads().isEmpty)

    enabled.setValue(true)
    store.record(sampleDiagnosticPayload(index: 2))
    store.flush()
    #expect(store.payloads().count == 1)

    enabled.setValue(false)
    #expect(store.payloads().isEmpty)
  }

  @Test
  func shareExportIncludesMetricKitDiagnosticAndMetricPayloadsInTextAndJSON() throws {
    let event = DiagnosticsEvent(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000010")!,
      kind: .requestEnd,
      monotonicSeconds: 10,
      wallDate: baseDate,
      name: "request_end",
      method: "GET",
      path: "/api/info",
      statusCode: 200,
      durationMilliseconds: 42
    )
    let crashPayload = sampleDiagnosticPayload(index: 1, crashes: 1, hangs: 2, cpu: 1, disk: 0, jsonSize: 48)
    let metricPayload = sampleMetricPayload(index: 2, groups: ["appLaunch", "memory"], jsonSize: 48)

    let textExport = DiagnosticsExport(
      format: .text,
      events: [event],
      metricKitPayloads: [crashPayload, metricPayload]
    )
    let text = String(decoding: textExport.textData(), as: UTF8.self)
    #expect(text.contains("Events: 1"))
    #expect(text.contains("MetricKit payloads: 2"))
    #expect(text.contains("[diagnostic] kind=diagnostic crashes=1 hangs=2 cpu=1 disk=0 launch=0 termination=badAccess"))
    #expect(text.contains("[metric] kind=metric groups=appLaunch,memory"))
    #expect(text.contains(crashPayload.jsonUTF8))
    #expect(text.contains(metricPayload.jsonUTF8))

    let jsonExport = DiagnosticsExport(
      format: .json,
      events: [event],
      metricKitPayloads: [crashPayload, metricPayload]
    )
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let bundle = try decoder.decode(DiagnosticsRecorder.ShareBundle.self, from: jsonExport.jsonData())
    #expect(bundle.events == [event])
    #expect(bundle.metricKitPayloads == [crashPayload, metricPayload])
  }

  @Test
  func largeStackEncodesCallStackTreesTooDeepForASecondaryThread() async throws {
    // MetricKit's call-stack trees nest one subFrames array per frame. A
    // tree about 200 frames deep overflowed the 512 KB stack in a TestFlight
    // crash (build 718). JSONEncoder caps nesting at 512 containers, an
    // object plus an array per frame, so 250 frames is near its limit.
    // Build, encode and free the tree on the large stack: tearing it down
    // recurses too.
    let depth = 250
    let (data, stackSize) = await LargeStack.run {
      (try? JSONEncoder().encode(DeepFrame(depth: depth)), pthread_get_stacksize_np(pthread_self()))
    }
    #expect(stackSize >= LargeStack.stackSize)
    let json = try #require(data)
    #expect(json.count > depth * "{\"subFrames\":[".count)
  }
}

private nonisolated struct DeepFrame: Encodable {
  let address: Int
  let subFrames: [DeepFrame]

  init(depth: Int) {
    address = depth
    subFrames = depth > 0 ? [DeepFrame(depth: depth - 1)] : []
  }
}
