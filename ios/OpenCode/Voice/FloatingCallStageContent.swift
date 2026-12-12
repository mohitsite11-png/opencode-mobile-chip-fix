import ComposableArchitecture
import SwiftUI

/// What the card and the full sheet show, laid out at the size it's given:
/// the session and duration above the bloom, the call's details (full sheet
/// only) and status below it, the live transcript, and the controls. The
/// shape's glass and dot field are drawn by `FloatingCallSurface`.
struct FloatingCallStageContent: View {
  let store: StoreOf<VoiceFeature>
  let size: CGSize
  /// 0 laid out as the card, 1 as the full sheet.
  let fullness: CGFloat
  /// The bloom's centre and radius at this layout.
  let bloom: FloatingCallStageGeometry.Bloom
  let status: String
  let onMinimize: () -> Void

  var body: some View {
    let full = fullness
    let below = bloom.y + bloom.radius
    let statusTop = below + lerp(8, 34, full)
    let transcriptTop = statusTop + 26
    let controlsBottom = lerp(14, 40, full)
    let diameter = lerp(54, 62, full)
    let row = max(44, diameter)
    let transcriptHeight = max(0, size.height - controlsBottom - row - 12 - transcriptTop)
    ZStack(alignment: .topLeading) {
      // It drags: up to the sheet, down to the orb.
      Capsule()
        .fill(Color(.tertiaryLabel))
        .frame(width: 36, height: 5)
        .frame(width: size.width)
        .offset(y: 6)
        .accessibilityHidden(true)
      header
        .frame(width: size.width, height: 48)
        .offset(y: lerp(14, 16, full))
      Text(details)
        .font(.footnote)
        .foregroundStyle(.tertiary)
        .lineLimit(1)
        .frame(width: size.width)
        .offset(y: below + 10)
        // In once the status has moved down clear of it.
        .opacity(smooth(0.7, 1, full))
        .accessibilityHidden(full < 0.5)
      Text(status)
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .frame(width: size.width)
        .offset(y: statusTop)
        .accessibilityIdentifier("floating-call-status")
      FloatingCallTranscript(store: store)
        .frame(width: max(0, size.width - 48), height: transcriptHeight)
        .offset(x: 24, y: transcriptTop)
      controls(diameter: diameter)
        .frame(width: max(0, size.width - 20), height: row)
        .offset(x: 10, y: size.height - controlsBottom - row)
    }
    .frame(width: size.width, height: size.height, alignment: .topLeading)
  }

  private var details: String {
    "\(store.resolvedEngine.title) · \(store.directoryName)"
  }

  private var header: some View {
    HStack(spacing: 4) {
      VStack(alignment: .leading, spacing: 1) {
        Text("Talking in")
          .font(.caption)
          .foregroundStyle(.secondary)
        Text(store.sessionTitle)
          .font(.subheadline.weight(.semibold))
          .lineLimit(1)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .combine)
      FloatingCallDuration(store: store, status: status)
        .padding(.trailing, 4)
      Button(action: onMinimize) {
        Image(systemName: "chevron.down")
          .font(.body.weight(.semibold))
          .foregroundStyle(.secondary)
          .frame(width: 44, height: 44)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Minimize")
    }
    .padding(.leading, 18)
    .padding(.trailing, 8)
  }

  /// One row of equal circles on one baseline; names only for VoiceOver.
  private func controls(diameter: CGFloat) -> some View {
    HStack(spacing: 0) {
      FloatingCallControl(name: store.isMuted ? "Unmute" : "Mute", systemImage: store.isMuted ? "mic.slash.fill" : "mic.fill", diameter: diameter, isOn: store.isMuted, isEnabled: store.phase == .live) { store.send(.muteTapped) }
      FloatingCallControl(name: "Pause", systemImage: "pause.fill", diameter: diameter, isPlaceholder: true) {}
      FloatingCallControl(name: "Camera", systemImage: "video.fill", diameter: diameter, isPlaceholder: true) {}
      FloatingCallControl(name: "Add", systemImage: "plus", diameter: diameter, isPlaceholder: true) {}
      FloatingCallControl(name: "End voice call", systemImage: "phone.down.fill", diameter: diameter, isDestructive: true) { store.send(.endPressed) }
    }
  }

  private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }

  private func smooth(_ low: CGFloat, _ high: CGFloat, _ value: CGFloat) -> CGFloat {
    let t = min(1, max(0, (value - low) / (high - low)))
    return t * t * (3 - 2 * t)
  }
}

/// The call so far, you and the agent, newest at the bottom: the column is
/// anchored to the bottom and older lines rise out under a fade. The
/// agent's words arrive one by one as they stream (`CaptionWordRenderer`).
/// It never scrolls, so a vertical drag anywhere moves the sheet.
struct FloatingCallTranscript: View {
  let store: StoreOf<VoiceFeature>
  @State private var reveal: CaptionReveal
  @State private var settleTick = 0
  @State private var queueChanged: AsyncStream<Void>.Continuation?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase

  init(store: StoreOf<VoiceFeature>) {
    self.store = store
    // Opening onto a call in progress shows what's there from the first frame.
    var reveal = CaptionReveal()
    reveal.sync(store.captionTargets, revealed: true)
    reveal.trim(force: true)
    _reveal = State(initialValue: reveal)
  }

  private var animationEnd: TimeInterval { reveal.lastReveal + CaptionWordRenderer.duration }

  var body: some View {
    let _ = settleTick
    let isPaused = Date.timeIntervalSinceReferenceDate >= animationEnd || scenePhase != .active
    // The column keeps its own height, hung from the bottom of the room it's given.
    Color.clear
      .overlay(alignment: .bottom) {
        TimelineView(.animation(paused: isPaused)) { context in
          // A paused timeline's date is stale; settled drawing needs the real time.
          let now = isPaused ? Date.timeIntervalSinceReferenceDate : context.date.timeIntervalSinceReferenceDate
          column(now: now)
        }
      }
      .clipped()
    .mask {
      VStack(spacing: 0) {
        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 24)
        Color.black
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("floating-call-transcript")
    .onChange(of: store.captionTargets) { _, targets in
      reveal.sync(targets)
      queueChanged?.yield()
    }
    .task { await pace() }
    .task(id: animationEnd) {
      guard animationEnd.isFinite else { return }
      while Date.timeIntervalSinceReferenceDate < animationEnd {
        do { try await Task.sleep(for: .seconds(animationEnd - Date.timeIntervalSinceReferenceDate)) } catch { return }
      }
      // Settled: the lines that have risen out of the column are dropped, so a
      // long call never re-lays out, or re-matches, everything said so far.
      _ = reveal.trim()
      settleTick &+= 1
    }
  }

  private func column(now: TimeInterval) -> some View {
    // A line takes space from its first word, so lines still queued behind
    // another leave no gap.
    let lines = reveal.lines.filter { !$0.revealedAt.isEmpty }.suffix(16)
    return VStack(alignment: .leading, spacing: 10) {
      if lines.isEmpty {
        Text("Say something to your session.")
          .foregroundStyle(.secondary)
      }
      ForEach(lines) { line in
        let isRevealing = (line.revealedAt.last ?? -.infinity) + CaptionWordRenderer.duration > now
        VStack(alignment: .leading, spacing: 0) {
          if line.isUser {
            Text("You")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.tertiary)
              .accessibilityHidden(true)
          }
          CaptionLine(line: line).equatable()
            .textRenderer(CaptionWordRenderer(now: isRevealing ? now : .infinity, reduceMotion: reduceMotion))
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .fixedSize(horizontal: false, vertical: true)
  }

  /// Reveals queued words for the call's lifetime, waking when lines change.
  private func pace() async {
    let (changes, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    queueChanged = continuation
    defer { continuation.finish() }
    continuation.yield()
    for await _ in changes {
      while let delay = reveal.nextRevealDelay(now: Date.timeIntervalSinceReferenceDate) {
        if delay > 0 {
          do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        }
        reveal.revealNext(at: Date.timeIntervalSinceReferenceDate)
      }
    }
  }
}
