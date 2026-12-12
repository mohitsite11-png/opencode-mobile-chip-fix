import SwiftUI

/// Settings › Developer › Troubleshooting: the recorded timeline, its
/// summary and its export. Only this page reads the timeline, and only while
/// it's open: the Developer page under it reads recording's toggles alone.
struct DiagnosticsTroubleshootingView: View {
  struct Epoch {
    var key: Int
    var title: String
    var events: [DiagnosticsEvent]
  }

  /// The Developer page's own diagnostics dependency.
  let diagnostics: DiagnosticsClient
  @State private var enabled = false
  @State private var events: [DiagnosticsEvent] = []
  @State private var epochs: [Epoch] = []
  /// Each request's network metrics, indexed once per reload.
  @State private var metricsByRequest: [String: DiagnosticsEvent] = [:]
  @State private var motionJumps: [MotionWatchEvent] = []
  @State private var metricKitPayloads: [MetricKitPayload] = []

  var body: some View {
    List {
      if enabled {
        Section("Summary") { summary }

        if diagnostics.isMotionWatchActive() || !motionJumps.isEmpty {
          Section("Motion Watch") {
            if motionJumps.isEmpty {
              Text("No jumps recorded")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("diagnostics-motion-watch-empty")
            } else {
              ForEach(motionJumps.reversed()) { jump in
                VStack(alignment: .leading, spacing: 2) {
                  HStack(alignment: .firstTextBaseline) {
                    Text(jump.kind.rawValue)
                      .font(.subheadline.monospaced().weight(.semibold))
                    if !jump.rowKinds.isEmpty {
                      Text(jump.rowKinds.joined(separator: ", "))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Text("\(jump.frames.count)f · 2 s")
                      .font(.caption.monospacedDigit())
                      .foregroundStyle(.secondary)
                  }
                  if !jump.rows.isEmpty {
                    Text(jump.rows.joined(separator: ", "))
                      .font(.caption2.monospaced())
                      .foregroundStyle(.secondary)
                  }
                  Text(jump.detail)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("diagnostics-motion-jump-row")
              }
            }
          }
        }

        ForEach(epochs, id: \.key) { group in
          Section(group.title) {
            ForEach(group.events) { event in
              eventRow(event)
            }
          }
        }
      }
    }
    .navigationTitle("Troubleshooting")
    .screenName("Settings › Developer › Troubleshooting")
    .navigationBarTitleDisplayMode(.inline)
    .onReceive(NotificationCenter.default.publisher(for: DiagnosticsRecorder.didChange).receive(on: DispatchQueue.main)) { _ in reload() }
    .onReceive(NotificationCenter.default.publisher(for: MotionWatch.didChange).receive(on: DispatchQueue.main)) { _ in reload() }
    .onAppear { reload() }
    .toolbar {
      ToolbarItemGroup(placement: .topBarTrailing) {
        Menu("Share", systemImage: "square.and.arrow.up") {
          ShareLink("Text", item: DiagnosticsExport(format: .text, events: events, metricKitPayloads: metricKitPayloads), preview: SharePreview("OpenCode diagnostics"))
          ShareLink("JSON", item: DiagnosticsExport(format: .json, events: events, metricKitPayloads: metricKitPayloads), preview: SharePreview("OpenCode diagnostics"))
        }
        .disabled(!InternalBuild.isEnabled && events.isEmpty && metricKitPayloads.isEmpty)
        Button("Clear", systemImage: "trash", role: .destructive) {
          diagnostics.clear()
          reload()
        }
        .disabled(events.isEmpty && motionJumps.isEmpty && metricKitPayloads.isEmpty)
      }
    }
  }

  /// Stalled streams the watchdog ended, by which deadline passed.
  private var watchdogSummary: String {
    let fired = events.filter { $0.name == "sse_watchdog" }
    guard !fired.isEmpty else { return "Never fired" }
    let silent = fired.count { $0.reason == "idle" }
    return "\(fired.count - silent) didn’t open · \(silent) went silent"
  }

  private var summary: some View {
    let recent = events.filter { ($0.monotonicSeconds >= (events.last?.monotonicSeconds ?? 0) - 60) }
    let requestEnds = recent.filter { $0.kind == .requestEnd }
    let wire = recent.compactMap(\.wireBytes).reduce(0, +)
    let decoded = requestEnds.compactMap(\.decodedBytes).reduce(0, +)
    let open = events.last(where: { $0.name == "session_tap" || $0.name == "session_navigation_started" })
    let frame = event(after: open, names: ["session_first_frame"])
    let fresh = event(after: open, names: ["fresh_content_laid_out", "snapshot_apply", "transcript_response"])
    let stream = events.last(where: { $0.kind == .stream })

    return VStack(alignment: .leading, spacing: 8) {
      LabeledContent("Last session open", value: open?.sessionID ?? "—")
      LabeledContent("Tap → first frame", value: duration(from: open, to: frame))
      LabeledContent("Tap → first fresh content", value: duration(from: open, to: fresh))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("diagnostics-first-fresh-content")
      LabeledContent("SSE", value: stream?.name ?? "No event recorded")
      LabeledContent("Address race", value: events.last(where: { $0.name == "link_race" })?.reason ?? "None yet")
      LabeledContent("Network path", value: events.last(where: { $0.name == "path_change" })?.reason ?? "No change recorded")
      LabeledContent("Stream watchdog", value: watchdogSummary)
      if diagnostics.isMotionWatchActive() || !motionJumps.isEmpty {
        LabeledContent("Motion Watch", value: motionJumps.count == 1 ? "1 jump" : "\(motionJumps.count) jumps")
          .accessibilityElement(children: .combine)
          .accessibilityIdentifier("diagnostics-motion-watch-count")
      }
      if !metricKitPayloads.isEmpty {
        LabeledContent("MetricKit", value: metricKitPayloads.count == 1 ? "1 payload" : "\(metricKitPayloads.count) payloads")
      }
      LabeledContent("Last 60 seconds", value: "\(requestEnds.count) requests · \(formatBytes(wire)) wire → \(formatBytes(decoded)) decoded")
    }
    .font(.subheadline)
  }

  @ViewBuilder
  private func eventRow(_ event: DiagnosticsEvent) -> some View {
    if event.kind == .requestEnd {
      let metrics = event.requestID.flatMap { metricsByRequest[$0] }
      VStack(alignment: .leading, spacing: 4) {
        HStack(alignment: .firstTextBaseline) {
          Text("\(event.method ?? "GET") \(event.path ?? "unknown")")
            .font(.body.monospaced())
            .lineLimit(2)
          Spacer(minLength: 8)
          Text(formatMilliseconds(event.durationMilliseconds))
            .foregroundStyle(.secondary)
        }
        Text("\(formatBytes(metrics?.wireBytes)) wire → \(formatBytes(event.decodedBytes)) decoded · \(event.contentEncoding ?? "identity") · \(metrics?.protocolName ?? "protocol —") · \(metrics?.connectionReused == true ? "reused" : "new")")
          .font(.caption)
          .foregroundStyle(.secondary)
        if let metrics {
          Text("DNS \(formatMilliseconds(metrics.dnsMilliseconds)) · connect \(formatMilliseconds(metrics.connectMilliseconds)) · TLS \(formatMilliseconds(metrics.tlsMilliseconds)) · first byte \(formatMilliseconds(metrics.firstByteMilliseconds)) · download \(formatMilliseconds(metrics.downloadMilliseconds))")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        if let category = event.errorCategory {
          Text(category.description).font(.caption).foregroundStyle(.red)
        }
      }
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("diagnostics-request-row")
    } else {
      VStack(alignment: .leading, spacing: 2) {
        HStack(alignment: .firstTextBaseline) {
          Text(relativeTime(event))
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
          Text(event.name.replacingOccurrences(of: "_", with: " "))
          Spacer(minLength: 4)
          if let duration = event.durationMilliseconds { Text(formatMilliseconds(duration)).foregroundStyle(.secondary) }
        }
        if let reason = event.reason {
          Text(reason)
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
        }
      }
      .accessibilityElement(children: .combine)
    }
  }

  /// Newest navigation first. A section's title comes from all its events;
  /// its rows leave out request starts and network metrics, which only
  /// annotate a request's end row.
  static func epochs(_ events: [DiagnosticsEvent]) -> [Epoch] {
    let groups = Dictionary(grouping: events) { $0.navigationEpoch ?? 0 }
    return groups.keys.sorted(by: >).map { epoch in
      let values = groups[epoch] ?? []
      let session = values.compactMap(\.sessionID).first
      return Epoch(
        key: epoch, title: epoch == 0 ? "App" : "Navigation \(epoch) · \(session ?? "session")",
        events: values.filter { $0.kind != .requestStart && $0.kind != .networkMetrics }
      )
    }
  }

  private func event(after start: DiagnosticsEvent?, names: Set<String>) -> DiagnosticsEvent? {
    guard let start else { return nil }
    return events.first { $0.monotonicSeconds >= start.monotonicSeconds && names.contains($0.name) }
  }

  private func duration(from start: DiagnosticsEvent?, to end: DiagnosticsEvent?) -> String {
    guard let start, let end else { return "Pending" }
    return formatMilliseconds((end.monotonicSeconds - start.monotonicSeconds) * 1_000)
  }

  private func relativeTime(_ event: DiagnosticsEvent) -> String {
    guard let origin = events.first?.monotonicSeconds else { return "+0.0s" }
    return String(format: "+%.1fs", event.monotonicSeconds - origin)
  }

  private func formatMilliseconds(_ value: Double?) -> String {
    value.map { String(format: "%.0f ms", $0) } ?? "—"
  }

  private func formatBytes(_ value: Int64?) -> String {
    guard let value else { return "—" }
    return ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
  }

  @MainActor
  private func reload() {
    enabled = diagnostics.isEnabled()
    events = diagnostics.timeline()
    epochs = Self.epochs(events)
    metricsByRequest = Self.metricsByRequest(events)
    motionJumps = diagnostics.motionJumps()
    metricKitPayloads = diagnostics.metricKitPayloads()
  }

  static func metricsByRequest(_ events: [DiagnosticsEvent]) -> [String: DiagnosticsEvent] {
    var index: [String: DiagnosticsEvent] = [:]
    for event in events where event.kind == .networkMetrics {
      if let id = event.requestID { index[id] = event }
    }
    return index
  }
}
