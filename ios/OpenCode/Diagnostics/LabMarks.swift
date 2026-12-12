import Darwin
import Foundation
import Synchronization
#if DEBUG
import UIKit
#endif

/// Shared-clock timing marks for the responsiveness gauntlet and the opt-in
/// on-device diagnostics timeline. Every mark is an
/// OSLog line in `opencode.perf`; when a DEBUG (or PERF) build is launched with
/// `OPENCODE_LAB_MARKS_URL`, the same mark is also posted to the fixture so
/// its choreography timeline and the app's state changes can be paired.
/// Wall clock, not monotonic: the fixture runs on the same machine as the
/// simulator and stamps its own actions with `Date()` too.
enum LabMarks {
  private nonisolated static let onceKeys = Mutex<Set<String>>([])
  nonisolated static let endpoint: URL? = {
#if DEBUG || PERF
    guard let raw = ProcessInfo.processInfo.environment["OPENCODE_LAB_MARKS_URL"] else { return nil }
    return URL(string: raw)
#else
    return nil
#endif
  }()

  nonisolated static var isEnabled: Bool { endpoint != nil }
  nonisolated static var needsNetworkMetrics: Bool {
    endpoint != nil || DiagnosticsRecorder.shared.isEnabled
  }

  nonisolated static func mark(
    _ name: String,
    sessionID: String? = nil,
    values: [String: Int] = [:]
  ) {
    if needsNetworkMetrics { log(name, sessionID: sessionID, values: values) }
    DiagnosticsRecorder.shared.recordMark(name, sessionID: sessionID)
    post(name, sessionID: sessionID, values: values)
  }

  /// A mark made at streaming rate (each delta batch, each in-place tail
  /// update): the lab and a perf-signpost run get it, the on-device
  /// timeline and its journal don't. Recorded there, a few minutes of
  /// streaming filled the timeline and pushed out the requests and stream
  /// events a report needs.
  nonisolated static func streamingMark(
    _ name: String,
    sessionID: String? = nil,
    values: @autoclosure () -> [String: Int] = [:]
  ) {
    guard PerfTimeline.isEnabled else { return }
    let values = values()
    log(name, sessionID: sessionID, values: values)
    post(name, sessionID: sessionID, values: values)
  }

  private nonisolated static func log(_ name: String, sessionID: String?, values: [String: Int]) {
    if values.isEmpty {
      AppLog.perf.info("\(name) session=\(sessionID ?? "-")")
    } else {
      let detail = values.keys.sorted().map { "\($0)=\(values[$0] ?? 0)" }.joined(separator: " ")
      AppLog.perf.info("\(name) session=\(sessionID ?? "-") \(detail)")
    }
  }

  private nonisolated static func post(_ name: String, sessionID: String?, values: [String: Int]) {
    guard endpoint != nil else { return }
    var body: [String: Any] = ["name": name, "t": Int(Date().timeIntervalSince1970 * 1000)]
    if let sessionID { body["sessionID"] = sessionID }
    for (key, value) in values { body[key] = value }
    if name == "session_first_frame", body["footprintKB"] == nil {
      body["footprintKB"] = physicalFootprintKB()
    }
    post(body)
  }

  nonisolated static func physicalFootprintKB() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
    let kr = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    guard kr == KERN_SUCCESS else { return 0 }
    return Int(info.phys_footprint / 1_024)
  }

  nonisolated static func markOnce(_ name: String, sessionID: String? = nil) {
    let key = "\(name):\(sessionID ?? "-")"
    if onceKeys.withLock({ $0.insert(key).inserted }) { mark(name, sessionID: sessionID) }
  }

  nonisolated static func networkTask(
    requestID: String, path: String, metrics: URLSessionTaskMetrics,
    correlation: NetworkRetry.Correlation? = nil
  ) {
    DiagnosticsRecorder.shared.networkMetrics(requestID: requestID, path: path, metrics: metrics, correlation: correlation)
#if DEBUG || PERF
    guard endpoint != nil, let transaction = metrics.transactionMetrics.last else { return }
    var body: [String: Any] = [
      "name": "network_task",
      "t": Int(Date().timeIntervalSince1970 * 1000),
      "path": path,
      "reused": transaction.isReusedConnection,
    ]
    if let name = transaction.networkProtocolName { body["protocol"] = name }
    if let start = transaction.connectStartDate, let end = transaction.connectEndDate {
      body["connectMs"] = Int(end.timeIntervalSince(start) * 1_000)
    }
    if let start = transaction.secureConnectionStartDate, let end = transaction.secureConnectionEndDate {
      body["tlsMs"] = Int(end.timeIntervalSince(start) * 1_000)
    }
    post(body)
#endif
  }

#if DEBUG || PERF
  /// A lab-only event with scalar fields (counts, kinds, never content):
  /// the smoothness suite's frame windows, stalls and motion findings.
  nonisolated static func post(event name: String, _ fields: [String: Any]) {
    guard endpoint != nil else { return }
    post(fields.merging(["name": name, "t": Int(Date().timeIntervalSince1970 * 1000)]) { $1 })
  }
#endif

  private nonisolated static func post(_ body: [String: Any]) {
    guard let endpoint, JSONSerialization.isValidJSONObject(body), let data = try? JSONSerialization.data(withJSONObject: body) else { return }
    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    request.httpBody = data
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.timeoutInterval = 2
    URLSession.shared.dataTask(with: request).resume()
  }

#if DEBUG
  /// `-lab-promotion-trace`'s frames: `[ms, bubbleY, bubbleAlpha, workingY, offset]`.
  nonisolated static func promotionTrace(sessionID: String?, frames: [[Double]]) {
    guard endpoint != nil else { return }
    post(["name": "promotion_trace", "t": Int(Date().timeIntervalSince1970 * 1000), "sessionID": sessionID ?? "", "frames": frames])
  }

  /// A send flight's frames under `-lab-promotion-trace` (see `ComposerSendTransition`).
  nonisolated static func sendFlightTrace(frames: [[Double]]) {
    guard endpoint != nil else { return }
    post(["name": "send_flight_trace", "t": Int(Date().timeIntervalSince1970 * 1000), "frames": frames])
  }

  /// `-lab-working-trace`'s frames: `[ms, row (0 Working, 1 reply end), rowTop, rowHeight,
  /// indicatorBlur, indicatorAlpha, copyBlur, copyAlpha, offset]`.
  nonisolated static func workingTrace(sessionID: String?, frames: [[Double]]) {
    guard endpoint != nil else { return }
    post(["name": "working_trace", "t": Int(Date().timeIntervalSince1970 * 1000), "sessionID": sessionID ?? "", "frames": frames])
  }

  /// `-lab-motion-trace`'s frames (see `TranscriptMotionTrace`).
  /// Split so every post stays under the lab's 128 KB body limit.
  nonisolated static func motionTrace(frames: [[String: Any]]) {
    guard endpoint != nil, !frames.isEmpty else { return }
    let body: [String: Any] = ["name": "motion_trace", "t": Int(Date().timeIntervalSince1970 * 1000), "frames": frames]
    guard JSONSerialization.isValidJSONObject(body), let data = try? JSONSerialization.data(withJSONObject: body) else { return }
    if data.count > 100_000, frames.count > 1 {
      motionTrace(frames: Array(frames[..<(frames.count / 2)]))
      motionTrace(frames: Array(frames[(frames.count / 2)...]))
      return
    }
    post(body)
  }

  nonisolated static func transcriptSnapshot(sessionID: String?, ids: [String], vanished: [String], reappeared: [String], rows: [[String: String]] = [], inserted: [String] = [], reconfigured: [String] = [], reloaded: [String] = [], order: [String] = []) {
    guard endpoint != nil else { return }
    post(["name": "transcript_snapshot", "t": Int(Date().timeIntervalSince1970 * 1000),
          "sessionID": sessionID ?? "", "ids": ids, "vanished": vanished, "reappeared": reappeared,
          "rows": rows, "insertedIDs": inserted, "reconfigured": reconfigured, "reloaded": reloaded, "order": order])
  }
#endif
}

#if DEBUG
/// A 2×2 pt pass-through window above the app for publishing a lab trace's
/// accessibility value without modal presentations hiding it.
@MainActor
struct LabTraceWindow {
  let identifier: String
  let label: String
  private var window: UIWindow?
  private weak var element: UIView?

  var value: String? {
    get { element?.accessibilityValue }
    set { element?.accessibilityValue = newValue }
  }

  mutating func install(in appWindow: UIWindow?, initialValue: @autoclosure () -> String? = nil) {
    guard window == nil, let scene = appWindow?.windowScene else { return }
    let window = UIWindow(windowScene: scene)
    window.windowLevel = .alert + 1
    window.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
    window.isUserInteractionEnabled = false
    let element = UIView(frame: window.bounds)
    element.alpha = 0.02
    element.isAccessibilityElement = true
    element.accessibilityIdentifier = identifier
    element.accessibilityLabel = label
    element.accessibilityValue = initialValue()
    window.addSubview(element)
    window.isHidden = false
    self.window = window
    self.element = element
  }
}
#endif

/// Darwin notifications that UI tests post to poke the app (they carry no
/// payload). One C callback serves every name, so each bridge is a call
/// instead of its own `CFNotificationCenterAddObserver` block.
nonisolated enum LabDarwinNotifications {
  private static let handlers = Mutex<[String: @MainActor @Sendable (String) -> Void]>([:])

  /// Runs `handler` on the main actor, with the name, each time one of
  /// `names` is posted. Observing a name again replaces its handler.
  static func observe(_ names: [String], _ handler: @escaping @MainActor @Sendable (String) -> Void) {
    for name in names {
      let isNew = handlers.withLock { $0.updateValue(handler, forKey: name) == nil }
      guard isNew else { continue }
      CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), nil,
        { _, _, name, _, _ in
          guard let name = name?.rawValue as String?,
                let handler = LabDarwinNotifications.handlers.withLock({ $0[name] }) else { return }
          DispatchQueue.main.async { MainActor.assumeIsolated { handler(name) } }
        },
        name as CFString, nil, .deliverImmediately
      )
    }
  }

  /// Reposts each of `names` on the main thread's notification center as `notification(name)`.
  static func forward(_ names: [String], as notification: @escaping @MainActor @Sendable (String) -> Notification.Name) {
    observe(names) { NotificationCenter.default.post(name: notification($0), object: nil) }
  }
}
