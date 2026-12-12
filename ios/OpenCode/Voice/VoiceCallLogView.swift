import Dependencies
import SwiftUI
import Sharing

/// Settings → Voice → Call History: saved calls and uploaded diagnostics.
struct VoiceCallLogList: View {
  @Dependency(\.voiceCallLog) private var voiceCallLog
  @Shared(.developerMode) private var developerMode = false
  @State private var logs: [VoiceCallLog] = []
  /// Saved calls are read off the main actor; until then nothing shows.
  @State private var loaded = false
  @State private var confirmingDeleteAll = false

  var body: some View {
    List {
      if loaded, logs.isEmpty {
        ContentUnavailableView(
          "No Voice Calls Yet",
          systemImage: "waveform",
          description: Text("Calls are saved here, on this iPhone, so you can replay them.")
        )
        .listRowBackground(Color.clear)
      }
      ForEach(logs) { log in
        NavigationLink {
          VoiceCallReplayView(log: log)
        } label: {
          VStack(alignment: .leading, spacing: 2) {
            Text(log.title).lineLimit(1)
            Text("\(log.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(Self.duration(log.duration))")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
        .accessibilityIdentifier("voice-call-log-\(log.id.uuidString)")
      }
      .onDelete { offsets in
        for index in offsets { voiceCallLog.delete(logs[index].id) }
        logs.remove(atOffsets: offsets)
      }
    }
    .navigationTitle("History")
    .screenName("Settings › Voice › History")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if developerMode || !logs.isEmpty {
        ToolbarItem(placement: .topBarTrailing) {
          Menu("History options", systemImage: "ellipsis") {
#if !APP_STORE
            if developerMode {
              Link(destination: DeveloperMode.webURL) {
                Label("Open on the Web", systemImage: "safari")
              }
              ShareLink(item: DeveloperMode.webURL) {
                Label("Share Link", systemImage: "square.and.arrow.up")
              }
            }
#endif
            if !logs.isEmpty {
              Button("Delete All", systemImage: "trash", role: .destructive) { confirmingDeleteAll = true }
            }
          }
          .accessibilityIdentifier("diagnostics-history-options")
        }
      }
    }
    .confirmationDialog("Delete all voice calls?", isPresented: $confirmingDeleteAll, titleVisibility: .visible) {
      Button("Delete All", role: .destructive) {
        voiceCallLog.deleteAll()
        logs = []
      }
    }
    .task {
      logs = await voiceCallLog.savedLogs()
      loaded = true
    }
  }

  static func duration(_ seconds: Double) -> String {
    let total = Int(seconds.rounded())
    return total < 60 ? "\(total)s" : "\(total / 60)m \(total % 60)s"
  }
}

/// Replays one call: the four tracks fill in as the playhead passes, with
/// what happened so far listed beneath.
struct VoiceCallReplayView: View {
  let log: VoiceCallLog
  @State private var time: Double = 0
  @State private var playing = false
  @State private var speed: Double = 1
  /// Where playback last (re)started: wall clock and call time.
  @State private var anchor: (date: Date, time: Double)?
  @State private var scrollPosition = ScrollPosition(edge: .leading)
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private static let pointsPerSecond: CGFloat = 40
  private static let rowHeight: CGFloat = 34
  private static let labelWidth: CGFloat = 84

  var body: some View {
    VStack(spacing: 0) {
      timeline
      controls
      Divider()
      events
    }
    .navigationTitle(log.title)
    .screenName("Settings › Voice › Call Log")
    .navigationBarTitleDisplayMode(.inline)
    .onDisappear { playing = false }
  }

  // MARK: Timeline

  private var timeline: some View {
    TimelineView(.animation(minimumInterval: AmbientRate.foreground.minimumInterval, paused: !playing)) { context in
      let now = currentTime(at: context.date)
      HStack(spacing: 0) {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(VoiceCallLog.Track.allCases, id: \.self) { track in
            HStack(spacing: 6) {
              Circle().fill(Self.color(track)).frame(width: 7, height: 7)
              Text(Self.name(track)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(height: Self.rowHeight, alignment: .leading)
          }
        }
        .frame(width: Self.labelWidth, alignment: .leading)
        .padding(.leading, 12)
        .accessibilityHidden(true)

        ScrollView(.horizontal, showsIndicators: false) {
          Canvas { canvas, size in
            draw(in: &canvas, size: size, now: now)
          }
          .frame(width: max(Self.x(log.duration) + 40, 1), height: Self.rowHeight * 4)
          .contentShape(.rect)
          .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            seek(to: Double(value.location.x / Self.pointsPerSecond))
          })
        }
        .scrollPosition($scrollPosition)
        .onChange(of: Int(now * 4)) {
          // Keep the playhead in view while playing.
          guard playing else { return }
          scrollPosition.scrollTo(x: max(0, Self.x(now) - 120))
        }
      }
      .padding(.vertical, 8)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Call timeline")
      .accessibilityValue("\(VoiceCallLogList.duration(now)) of \(VoiceCallLogList.duration(log.duration))")
    }
  }

  private func draw(in canvas: inout GraphicsContext, size: CGSize, now: Double) {
    for (row, track) in VoiceCallLog.Track.allCases.enumerated() {
      let y = CGFloat(row) * Self.rowHeight
      canvas.fill(Path(CGRect(x: 0, y: y + Self.rowHeight - 0.5, width: size.width, height: 0.5)), with: .color(.secondary.opacity(0.2)))
      for span in log.spans where span.track == track {
        let end = span.end ?? span.start
        let full = CGRect(x: Self.x(span.start), y: y + 6, width: max(4, Self.x(end - span.start)), height: Self.rowHeight - 12)
        let color = Self.color(track)
        // The whole span faintly, and the played part solid: it fills in.
        canvas.fill(Path(roundedRect: full, cornerRadius: 5), with: .color(color.opacity(0.18)))
        guard now > span.start else { continue }
        var played = full
        played.size.width = max(4, min(full.width, Self.x(now - span.start)))
        canvas.fill(Path(roundedRect: played, cornerRadius: 5), with: .color(span.failed ? .red : color))
        let label = canvas.resolve(Text(span.label).font(.caption2.weight(.medium)).foregroundStyle(.white))
        canvas.drawLayer { layer in
          layer.clip(to: Path(played.insetBy(dx: 5, dy: 0)))
          layer.draw(label, at: CGPoint(x: played.minX + 5, y: played.midY), anchor: .leading)
        }
      }
    }
    for note in log.notes where note.kind == .marker {
      canvas.fill(Path(CGRect(x: Self.x(note.t), y: 0, width: 1, height: size.height)), with: .color(.secondary.opacity(now >= note.t ? 0.5 : 0.15)))
    }
    canvas.fill(Path(CGRect(x: Self.x(now) - 1, y: 0, width: 2, height: size.height)), with: .color(.red))
  }

  // MARK: Controls

  private var controls: some View {
    TimelineView(.animation(minimumInterval: 0.25, paused: !playing)) { context in
      let now = currentTime(at: context.date)
      HStack(spacing: 12) {
        Button {
          playing ? pause(at: now) : play(from: now >= log.duration ? 0 : now)
        } label: {
          Image(systemName: playing ? "pause.fill" : "play.fill")
            .font(.title3)
            .frame(width: 44, height: 44)
            .contentTransition(.symbolEffect(.replace))
        }
        .accessibilityLabel(playing ? "Pause" : "Play")

        Slider(value: Binding(get: { now }, set: { seek(to: $0) }), in: 0...max(log.duration, 0.1))
          .accessibilityLabel("Position")

        Text(VoiceCallLogList.duration(now))
          .font(.footnote.monospacedDigit())
          .foregroundStyle(.secondary)
          .frame(width: 52, alignment: .trailing)

        Menu {
          Picker("Speed", selection: Binding(get: { speed }, set: { setSpeed($0, now: now) })) {
            ForEach([0.5, 1, 2, 4], id: \.self) { Text("\($0.formatted())×").tag($0) }
          }
        } label: {
          Text("\(speed.formatted())×").font(.footnote.weight(.semibold)).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("Playback speed")
      }
      .padding(.horizontal, 12)
      .onChange(of: now >= log.duration) { _, ended in
        if ended, playing { pause(at: log.duration) }
      }
    }
  }

  // MARK: Events

  private struct Event: Identifiable {
    var id: String
    var t: Double
    var who: String
    var color: Color
    var text: String
    var block: Bool
  }

  private var allEvents: [Event] {
    let spans = log.spans.map { span in
      Event(
        id: "s-\(span.id)", t: span.start, who: Self.name(span.track), color: Self.color(span.track),
        text: [span.label, span.detail].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " — "),
        block: false
      )
    }
    let notes = log.notes.map { note in
      let who: String
      let color: Color
      switch note.kind {
      case .received: (who, color) = ("→ Delegator", Self.color(.delegator))
      case .injected: (who, color) = ("→ Voice", Self.color(.voice))
      case .audio: (who, color) = ("Audio", note.text.hasPrefix("⚠︎") ? .red : .teal)
      case .marker: (who, color) = ("•", .secondary)
      }
      return Event(
        id: "n-\(note.id)", t: note.t, who: who, color: color,
        text: note.text, block: note.kind == .received || note.kind == .injected
      )
    }
    return (spans + notes).sorted { $0.t < $1.t }
  }

  private var events: some View {
    TimelineView(.animation(minimumInterval: 0.25, paused: !playing)) { context in
      let now = currentTime(at: context.date)
      let shown = allEvents.filter { $0.t <= now }
      ScrollViewReader { proxy in
        List(shown) { event in
          Button { seek(to: event.t) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
              Text(String(format: "%.1fs", event.t))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 44, alignment: .leading)
              Text(event.who).font(.caption.weight(.semibold)).foregroundStyle(event.color).frame(width: 78, alignment: .leading)
              if event.block {
                Text(event.text)
                  .font(.caption.monospaced())
                  .padding(8)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .background(event.color.opacity(0.08))
                  .overlay(alignment: .leading) { Rectangle().fill(event.color).frame(width: 3) }
                  .clipShape(UnevenRoundedRectangle(bottomTrailingRadius: 6, topTrailingRadius: 6))
              } else {
                Text(event.text).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
              }
            }
          }
          .buttonStyle(.plain)
          .id(event.id)
          .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
        }
        .listStyle(.plain)
        .animation(Motion.layout.animation(reduceMotion: reduceMotion), value: shown.count)
        .onChange(of: shown.count) {
          guard playing, let last = shown.last else { return }
          withAnimation(Motion.layout.animation(reduceMotion: reduceMotion)) { proxy.scrollTo(last.id, anchor: .bottom) }
        }
        .overlay {
          if shown.isEmpty {
            Text("Press play to replay the call.").font(.footnote).foregroundStyle(.secondary)
          }
        }
      }
    }
  }

  // MARK: Playback

  private func currentTime(at date: Date) -> Double {
    guard playing, let anchor else { return time }
    return min(log.duration, anchor.time + date.timeIntervalSince(anchor.date) * speed)
  }

  private func play(from start: Double) {
    time = start
    anchor = (.now, start)
    playing = true
  }

  private func pause(at now: Double) {
    time = now
    playing = false
    anchor = nil
  }

  private func seek(to value: Double) {
    let clamped = min(max(0, value), log.duration)
    time = clamped
    if playing { anchor = (.now, clamped) }
  }

  private func setSpeed(_ value: Double, now: Double) {
    speed = value
    if playing { anchor = (.now, now) }
    time = now
  }

  private static func x(_ seconds: Double) -> CGFloat { CGFloat(seconds) * pointsPerSecond }

  static func color(_ track: VoiceCallLog.Track) -> Color {
    switch track {
    case .user: .orange
    case .voice: .blue
    case .delegator: .purple
    case .tool: .green
    }
  }

  static func name(_ track: VoiceCallLog.Track) -> String {
    switch track {
    case .user: "You"
    case .voice: "Voice"
    case .delegator: "Delegator"
    case .tool: "Tools"
    }
  }
}
