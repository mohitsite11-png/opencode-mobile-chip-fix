import ComposableArchitecture
import SwiftUI

/// A call's rows (an agent's screen request or link, audio playing on the
/// call) live in the composer's own glass, which grows up around them. Each
/// row is laid
/// out on the composer's controls: the glyph centred where its + is, the
/// title where its text starts, and every button the size of Send's disc,
/// the last one where Send sits. The values come from `ComposerTunables`,
/// so the rows and the composer can't drift apart.
nonisolated enum VoiceCallRowMetrics {
  static var minHeight: CGFloat { ComposerTunables.barHeight.value }
  /// The + glyph's centre, from the glass's leading edge.
  static var glyphCenter: CGFloat { ComposerTunables.plusOffset.value }
  /// The message's leading edge, from the glass's (its row sits the
  /// glass's inner padding in).
  static var textLeading: CGFloat { ComposerTunables.innerHorizontal.value + ComposerTunables.textLeading.value }
  /// A control's ink inside its 44 pt target, each side, as Send's disc.
  static var controlInk: CGFloat { (44 - ComposerTunables.buttonDiameter.value) / 2 }
  /// From the glass's trailing edge to the last control's target.
  static var trailingInset: CGFloat { ComposerTunables.trailingGap.value - controlInk }
}

/// A row's one line: a glyph, a title with its detail under it, and its
/// controls inline on the right.
struct VoiceCallRowContent<Actions: View>: View {
  let systemImage: String
  let title: String
  var detail: String? = nil
  var detailLines = 1
  /// What VoiceOver reads for the title and detail, when not just them.
  var spoken: String? = nil
  @ViewBuilder let actions: Actions

  var body: some View {
    HStack(spacing: 0) {
      Image(systemName: systemImage)
        .font(.body.weight(.medium))
        .foregroundStyle(.secondary)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .frame(width: 44)
        .padding(.leading, VoiceCallRowMetrics.glyphCenter - 22)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 1) {
        Text(title)
          .font(.subheadline.weight(.semibold))
          .lineLimit(1)
        if let detail {
          Text(detail)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(detailLines)
        }
      }
      .padding(.leading, VoiceCallRowMetrics.textLeading - VoiceCallRowMetrics.glyphCenter - 22)
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .combine)
      .modifier(SpokenLabel(text: spoken))
      HStack(spacing: ComposerTunables.trailingSpacing.value) { actions }
        .padding(.trailing, VoiceCallRowMetrics.trailingInset)
    }
    .padding(.vertical, ComposerTunables.innerVertical.value)
    .frame(minHeight: VoiceCallRowMetrics.minHeight)
  }
}

private struct SpokenLabel: ViewModifier {
  let text: String?
  func body(content: Content) -> some View {
    if let text { content.accessibilityLabel(text) } else { content }
  }
}

/// A row's round control: the composer's disc and glyph weight (Send's
/// size, the dictation ×'s fill).
struct VoiceCallRowIconButton: View {
  let systemImage: String
  let label: String
  let action: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    Button(action: action) {
      ComposerControlLabel(
        systemImage: systemImage, showsProgress: false,
        font: .body.weight(.medium), foreground: .primary,
        background: AnyShapeStyle(Color(.tertiarySystemFill)), reducedMotion: reduceMotion
      )
    }
    .buttonStyle(.plain)
    .contentShape(.accessibility, .rect)
    .accessibilityLabel(label)
  }
}

/// A row's yes (Share): Send's fill as a pill at its disc's height,
/// lettered like the docked request bar's pill.
struct VoiceCallRowPrimaryButton: View {
  let title: String
  let action: () -> Void
  /// Grows with the text like Send's disc, up to the 44 pt slot.
  @ScaledMetric(relativeTo: .body) private var height: CGFloat = 34

  var body: some View {
    Button(action: action) {
      Text(title)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(ThemePalette.sendButtonForeground)
        .padding(.horizontal, 14)
        .frame(minWidth: 64, minHeight: min(height * (ComposerTunables.buttonDiameter.value / 34), 44))
        .background(ThemePalette.sendButtonBackground, in: .capsule)
        .padding(.horizontal, VoiceCallRowMetrics.controlInk)
        .frame(minHeight: 44)
        .contentShape(.rect)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
    .buttonStyle(.plain)
    .contentShape(.accessibility, .rect)
  }
}

/// What the call has up in the composer's glass right now.
struct VoiceCallRows: Equatable {
  var screen: ClientToolCall?
  var link: ClientToolCall?
  /// Audio on the call: its row sits on the bar, under any request.
  var track: CallAudioTrack?

  /// The request on its row: one at a time, a screen request first.
  var request: ClientToolCall? { screen ?? link }
  var isEmpty: Bool { request == nil && track == nil }

  /// Whichever rows `live` has replace these; the rest stay, still drawn
  /// while the glass folds over them.
  mutating func take(_ live: VoiceCallRows) {
    if live.request != nil { screen = live.screen; link = live.link }
    if live.track != nil { track = live.track }
  }

  /// The rows `live` no longer has.
  mutating func drop(missingFrom live: VoiceCallRows) {
    if live.request == nil { screen = nil; link = nil }
    if live.track == nil { track = nil }
  }
}

extension VoiceCallRows {
  /// An ended call has none.
  init(_ store: StoreOf<VoiceFeature>?) {
    self.init()
    guard let store, !store.phase.isTerminal else { return }
    screen = store.screenRequest.pending
    link = screen == nil ? store.openLink.pending : nil
    track = store.callAudio.track
  }
}

/// How far the glass reaches above the bar for the call's rows. A row stays
/// drawn after it goes until the glass has folded over it, so a leaving row
/// is covered by the glass, never cut away. Opening carries the incoming
/// speed and settles with a touch of give; folding is quicker and doesn't
/// bounce. Both retarget mid-flight with their velocity.
@MainActor @Observable
final class VoiceCallRowsPanel {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  /// Drawn: the live rows plus any still folding away.
  private(set) var shown = VoiceCallRows()
  /// The room above the bar, as animated.
  private(set) var room: CGFloat = 0
  /// The room the track holds under a request, animated with `room` so a
  /// live request rides with the glass when a track starts or stops under it.
  private(set) var trackRoom: CGFloat = 0
  @ObservationIgnored private var live = VoiceCallRows()
  @ObservationIgnored private var heights: [Row: CGFloat] = [:]
  @ObservationIgnored private var target: CGFloat = 0
  @ObservationIgnored private var trackTarget: CGFloat = 0
  @ObservationIgnored private var dropTask: Task<Void, Never>?

  enum Row: Hashable { case request, track }

  static let open = Animation.spring(duration: 0.46, bounce: 0.16)
  static let close = Animation.spring(duration: 0.34, bounce: 0)
  /// Past the fold, so a leaving row is gone only once it's covered.
  static let linger = Duration.seconds(0.6)

  func update(_ rows: VoiceCallRows, reduceMotion: Bool) {
    live = rows
    shown.take(rows)
    retarget(reduceMotion: reduceMotion)
  }

  func measured(_ row: Row, height: CGFloat, reduceMotion: Bool) {
    guard heights[row] != height else { return }
    heights[row] = height
    retarget(reduceMotion: reduceMotion)
  }

  static func room(for rows: VoiceCallRows, heights: [Row: CGFloat]) -> CGFloat {
    (rows.request != nil ? heights[.request] ?? 0 : 0) + (rows.track != nil ? heights[.track] ?? 0 : 0)
  }

  private func retarget(reduceMotion: Bool) {
    let wasClosed = room == 0 && target == 0
    let next = Self.room(for: live, heights: heights)
    // While both rows fold away together, keep the request above the track;
    // when only the track goes under a live request, fold its slot to 0.
    let nextTrack: CGFloat = if live.track != nil {
      heights[.track] ?? 0
    } else if live.request != nil || shown.track == nil {
      0
    } else {
      trackTarget
    }
    if next != target || nextTrack != trackTarget {
      let opening = next > target || (next == target && nextTrack > trackTarget)
      target = next
      trackTarget = nextTrack
      withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : opening ? Self.open : Self.close) {
        room = next
        trackRoom = nextTrack
      }
    }
    guard shown != live else {
      dropTask?.cancel()
      dropTask = nil
      return
    }
    if wasClosed, next == 0 {
      dropTask?.cancel()
      dropTask = nil
      shown.drop(missingFrom: live)
      trackTarget = 0
      trackRoom = 0
      return
    }
    dropTask?.cancel()
    dropTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: Self.linger)
      guard let self, !Task.isCancelled else { return }
      shown.drop(missingFrom: live)
      if shown.track == nil {
        trackTarget = 0
        trackRoom = 0
      }
    }
  }
}

/// The rows, standing on the bar inside the glass's room above it.
struct VoiceCallRowsPanelContent: View {
  let store: StoreOf<VoiceFeature>
  let panel: VoiceCallRowsPanel
  let live: VoiceCallRows

  var body: some View {
    ZStack(alignment: .bottom) {
      if let track = panel.shown.track {
        VoiceCallAudioRow(store: store, track: track)
          .modifier(MeasuredRow(row: .track, panel: panel))
          .modifier(LeavingRow(isLeaving: live.track == nil))
      }
      Group {
        if let screen = panel.shown.screen {
          VoiceScreenRequestCard(store: store, request: screen)
        } else if let link = panel.shown.link {
          VoiceOpenLinkCard(store: store, request: link)
        }
      }
      .modifier(MeasuredRow(row: .request, panel: panel))
      .modifier(LeavingRow(isLeaving: live.request == nil))
      .padding(.bottom, panel.trackRoom)
    }
    // Its own height, whatever room the glass has grown to so far.
    .fixedSize(horizontal: false, vertical: true)
    .containerShape(.rect(cornerRadius: ComposerTunables.cornerRadius.value))
    .frame(maxWidth: .infinity)
  }
}

private struct MeasuredRow: ViewModifier {
  let row: VoiceCallRowsPanel.Row
  let panel: VoiceCallRowsPanel
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
      panel.measured(row, height: $0, reduceMotion: reduceMotion)
    }
  }
}

/// A row going away blurs out ahead of the glass folding over it.
private struct LeavingRow: ViewModifier {
  let isLeaving: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content
      .opacity(isLeaving ? 0 : 1)
      .blur(radius: isLeaving && !reduceMotion ? 6 : 0)
      .allowsHitTesting(!isLeaving)
      .accessibilityHidden(isLeaving)
      .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.22, bounce: 0), value: isLeaving)
  }
}
