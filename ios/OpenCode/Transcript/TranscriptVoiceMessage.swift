import ComposableArchitecture
import Sharing
import SwiftUI

/// A Voice message's bubble, and every user bubble's fill: an agent's reveal
/// (`AgentMessageReveal`) lights it on arrival. The badge on its corner
/// (`VoiceMessageIndicator`) is what sets it apart; backgrounds that also differ were compared
/// (`prototypes/voice-delegation-display/#voice-message-variants`) and set
/// aside, so the treatment stays in this one place.
enum VoiceMessageStyle {
  /// The user's own bubble: same fill, no outline.
  case standard
  /// No fill, a hairline outline.
  case outlined

  static let current = VoiceMessageStyle.standard
}

struct VoiceMessageBackground: ViewModifier {
  var style: VoiceMessageStyle
  var isPending: Bool
  var reveal = AgentMessageReveal.Frame.rest
  var corners = UserSurfaceCorners.round
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  func body(content: Content) -> some View {
    let shape = corners.shape(radius: TranscriptMetrics.bubbleCornerRadius)
    switch style {
    case .standard:
      // Matches `TranscriptUserBubble`, pending dimming included.
      content.background {
        if reveal == .rest {
          shape.fill(ThemePalette.userBubble.opacity(isPending ? 0.55 : 1))
            // Only the shape: a run's corners tighten or round on their own,
            // even while the list morphs the row around them.
            .animation(PromotionMotion.animation(reduceMotion: reducedMotion), value: corners)
        } else {
          // One layer, so the body's fade-in doesn't let the fill show through the light.
          ZStack {
            shape.fill(ThemePalette.userBubble.opacity(isPending ? 0.55 : 1))
            AgentMessageRevealLight(light: reveal.light, corners: corners)
          }
          .compositingGroup()
          .opacity(reveal.body)
        }
      }
    case .outlined:
      content
        .background {
          if reveal != .rest { AgentMessageRevealLight(light: reveal.light, corners: corners).opacity(reveal.body) }
        }
        .overlay {
          shape.strokeBorder(contrast == .increased ? AnyShapeStyle(ThemePalette.secondaryText) : AnyShapeStyle(ThemePalette.border), lineWidth: 1)
            .opacity(isPending ? 0.55 : 1)
            .opacity(reveal.body)
        }
    }
  }
}

/// How a Voice message says it came from Voice. `cornerBadge` is the design;
/// `labelRow` is the fallback if the badge doesn't work on the phone: flip
/// `TranscriptVoiceMessageView.indicator` to switch.
nonisolated enum VoiceMessageIndicator: Equatable, Sendable {
  /// A waveform badge on the bubble's top leading corner, like a tapback;
  /// the label row only ever holds the pending label.
  case cornerBadge
  /// "↗ Steering  〰 Voice" above the bubble: the pending part leads, so
  /// delivery removes it without moving Voice.
  case labelRow

  enum LabelPart: Hashable, Sendable {
    case pending(OpenCodeDelivery)
    case voice
  }

  /// What a Voice message shows besides its bubble.
  struct Chrome: Equatable, Sendable {
    var badge: Bool
    /// The label row above the bubble, leading to trailing; empty means none.
    var labels: [LabelPart]
    /// "Call log attached", a quiet caption under the bubble, so it never
    /// joins the label row above.
    var callLogCaption = false
  }

  func chrome(pending: OpenCodeDelivery?, callLogAttached: Bool = false) -> Chrome {
    let pendingPart = pending.map { [LabelPart.pending($0)] } ?? []
    switch self {
    case .cornerBadge: return Chrome(badge: true, labels: pendingPart, callLogCaption: callLogAttached)
    case .labelRow: return Chrome(badge: false, labels: pendingPart + [.voice], callLogCaption: callLogAttached)
    }
  }
}

/// The voice agent prompting the session on the user's behalf, in its own
/// framing: the user's bubble (`VoiceMessageStyle`) marked as Voice
/// (`VoiceMessageIndicator`), which is all that sets it apart. The prompt
/// itself (the user's words and the call's transcript) is a long press away.
struct TranscriptVoiceMessageView: View {
  nonisolated static let indicator = VoiceMessageIndicator.cornerBadge

  let delegation: VoiceHandoff.Delegation
  /// The full prompt as the session received it.
  let prompt: String
  var pending: OpenCodeDelivery?
  /// When it arrived, if the list saw it arrive: its reveal runs from then.
  var arrival: TimeInterval?
  /// While it waits as steering: Move to Queue and Delete join its menu.
  var pendingActions: TranscriptPendingActions?
  var onCopy: (String) -> Void = { _ in }
  /// Its place in a run of user messages: the run's label shows once, over
  /// its first message, and its corners tighten where it meets the next.
  var run = UserMessageRun.alone
  /// Marks its bubble and label, so a promotion morphs it like any message.
  var messageID = ""
  var style = VoiceMessageStyle.current
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  /// As `TranscriptUserMessageView.morphs`: the list morphs the promotion.
  @Environment(\.promotionMorph) private var morphs
  @ScaledMetric(relativeTo: .caption) private var scaledBadgeDiameter: CGFloat = 20

  private var isPending: Bool { pending != nil }
  /// Capped, so at accessibility sizes the badge stays clear of the text.
  private var badgeDiameter: CGFloat { min(scaledBadgeDiameter, VoiceMessageBadge.maximumDiameter) }

  var body: some View {
    AgentMessageRevealClock(arrival: arrival) { reveal in
      message(reveal)
    }
    .frame(maxWidth: .infinity, alignment: .trailing)
    .animation(morphs ? nil : PromotionMotion.animation(reduceMotion: reducedMotion), value: pending)
    .animation(morphs ? nil : PromotionMotion.animation(reduceMotion: reducedMotion), value: run)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Voice message")
    .accessibilityValue([delegation.displayText, delegation.callLogAttached ? "Call log attached" : nil, pending?.pendingLabel].compactMap(\.self).joined(separator: ", "))
    .accessibilityIdentifier("voice-message")
    .accessibilityAction(named: "Copy") { onCopy(delegation.displayText) }
    .accessibilityAction(named: "Copy Full Message") { onCopy(prompt) }
    .accessibilityActions { pendingActions?.accessibilityActions() }
  }

  private func message(_ reveal: AgentMessageReveal.Frame) -> some View {
    let chrome = Self.indicator.chrome(pending: run.joinsAbove ? nil : pending, callLogAttached: delegation.callLogAttached)
    let corners = run.bubbleCorners(hasAttachments: false)
    return VStack(alignment: .trailing, spacing: TranscriptMetrics.compact) {
      if !chrome.labels.isEmpty {
        // Trailing-aligned, so a leading pending part leaves without moving Voice.
        HStack(spacing: TranscriptMetrics.clustered) {
          ForEach(chrome.labels, id: \.self) { part in
            switch part {
            case let .pending(delivery):
              TranscriptPendingLabel(delivery: delivery)
                .transition(morphs ? .identity : PromotionMotion.pendingLabelTransition(reduceMotion: reducedMotion))
            case .voice:
              Label("Voice", systemImage: "waveform")
                .labelStyle(SmallGlyphLabelStyle())
            }
          }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .opacity(reveal.body)
        .padding(.trailing, TranscriptMetrics.contentGutter)
        .background(SendLandingProbe(itemID: messageID + SendLandingProbe.labelSuffix).accessibilityHidden(true))
        .transition(morphs ? .identity : .opacity)
      }
      TrailingFractionLayout(fraction: TranscriptMetrics.maximumUserBubbleFraction) {
        Text(delegation.displayText)
          .font(.body)
          .lineSpacing(2)
          .foregroundStyle(ThemePalette.text)
          .opacity(isPending ? 0.6 : 1)
          .opacity(reveal.text)
          .padding(.horizontal, TranscriptMetrics.contentGutter)
          .padding(.vertical, TranscriptMetrics.bubbleVertical)
          .modifier(VoiceMessageBackground(style: style, isPending: isPending, reveal: reveal, corners: corners))
          .background(SendLandingProbe(itemID: messageID).accessibilityHidden(true))
          // Where its surfaces start, the badge's overhang included, so a
          // promotion's morph carries the whole badge with the bubble. On the
          // bubble, not the row-wide layout, so the message's accessibility
          // frame stays the bubble's.
          .background(
            SendLandingProbe(itemID: messageID + SendLandingProbe.surfacesSuffix)
              .padding(.top, chrome.badge ? -VoiceMessageBadge.overhang(diameter: badgeDiameter) : 0)
              .accessibilityHidden(true)
          )
          .contentShape(.contextMenuPreview, corners.shape(radius: TranscriptMetrics.bubbleCornerRadius))
          // Long press opens the menu (and the prompt's preview), not text selection.
          .contextMenu {
            Button("Copy", systemImage: "square.on.square") { onCopy(delegation.displayText) }
            Button("Copy Full Message", systemImage: "doc.plaintext") { onCopy(prompt) }
            pendingActions?.queueAndDelete
          } preview: {
            ScrollView {
              Text(prompt)
                .font(TranscriptMetrics.codeFont)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            .frame(width: 340)
            .frame(maxHeight: 480)
          }
          .overlay(alignment: .topLeading) {
            if chrome.badge {
              let overhang = VoiceMessageBadge.overhang(diameter: badgeDiameter)
              VoiceMessageBadge(diameter: badgeDiameter)
                .compositingGroup()
                .opacity(reveal.body)
                .offset(x: -overhang, y: -overhang)
            }
          }
      }
      // The badge overhangs the bubble's top; keep it inside the row, except
      // in a run, where it overlaps the 4 pt gap like a tapback rather than
      // widening it.
      .padding(.top, chrome.badge && !run.joinsAbove ? VoiceMessageBadge.overhang(diameter: badgeDiameter) : 0)

      if chrome.callLogCaption {
        Label("Call log attached", systemImage: "paperclip")
          .labelStyle(SmallGlyphLabelStyle())
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .opacity(reveal.body)
          .padding(.trailing, TranscriptMetrics.contentGutter)
      }
    }
  }
}

/// A Voice message's mark: a small waveform in a circle on the bubble's top
/// leading corner, like a tapback but quieter, ringed in the transcript's
/// background so it reads against the bubble. Opaque, so Reduce Transparency
/// leaves it alone; Increase Contrast adds an edge and darkens the glyph.
private struct VoiceMessageBadge: View {
  /// Larger, and its circle would reach the bubble's first line.
  static let maximumDiameter: CGFloat = 22
  static let ring: CGFloat = 2
  /// The badge's centre sits this far inside the bubble's corner, at every size.
  static let inset: CGFloat = 4

  /// How far the ringed badge reaches past the bubble's top and leading edges.
  static func overhang(diameter: CGFloat) -> CGFloat { diameter / 2 + ring - inset }

  let diameter: CGFloat
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    let increased = contrast == .increased
    Image(systemName: "waveform")
      .font(.system(size: diameter * 0.5, weight: .semibold))
      .foregroundStyle(increased ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
      .frame(width: diameter, height: diameter)
      .background {
        Circle()
          .fill(ThemePalette.userBubble)
          .overlay { Circle().fill(Color(.label).opacity(0.07)) }
          .overlay { if increased { Circle().strokeBorder(ThemePalette.border, lineWidth: 1) } }
      }
      .padding(Self.ring)
      .background(Circle().fill(ThemePalette.canvas))
      .accessibilityHidden(true)
  }
}
