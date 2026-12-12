import SwiftUI

/// The session header's drawer button. With In-App Notices on, it grows into
/// a capsule that names another session's update (“Upload tests · Needs your
/// input”), then folds back into its dot. The glyph still opens the drawer;
/// the label opens what it names.
struct DrawerButton: View {
  let badge: DrawerBadge?
  let notice: InAppNotice?
  /// How wide the capsule may grow: up to the header's trailing controls.
  let maxWidth: CGFloat
  var size: CGFloat = 44
  let onOpenSessions: () -> Void
  let onNoticeTapped: (InAppNotice.Target) -> Void

  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  /// What the label shows, kept while it folds away.
  @State private var shown: InAppNotice?
  @State private var expanded = false
  /// The label's natural width, measured off screen.
  @State private var labelWidth: CGFloat = 0
  /// How much of the label the capsule uncovers; springs with the capsule.
  @State private var reveal: CGFloat = 0

  private var labelFrame: CGFloat { max(0, min(labelWidth, maxWidth - size)) }

  /// The capsule grows from the button on `Motion.panelOpen` and folds back
  /// on `panelClose`; under Reduce Motion it cross-fades (`Motion.reduced`).
  private var grow: Animation { Motion.panelOpen.animation(reduceMotion: reducedMotion) }
  private var fold: Animation { Motion.panelOpen.animation(.exit, reduceMotion: reducedMotion) }

  var body: some View {
    Group {
      if reducedMotion {
        // Cross-fades in place: the capsule over the button, at full width.
        capsule(width: size, showsLabel: false)
          .accessibilityHidden(expanded)
          .overlay(alignment: .leading) {
            if expanded {
              capsule(width: size + labelFrame, showsLabel: true)
                .transition(.opacity)
            }
          }
      } else {
        capsule(width: size + reveal, showsLabel: shown != nil)
      }
    }
    // Placed outside the clipped glass capsule so the arrival glow never clips.
    .overlay(alignment: .topLeading) {
      Color.clear
        .frame(width: size, height: size)
        .overlay(alignment: .topTrailing) { DrawerBadgeDot(badge: notice == nil && shown == nil ? badge : nil) }
        .allowsHitTesting(false)
    }
    // Takes the button's place in the header; the label grows over the title.
    .frame(width: size, height: size, alignment: .leading)
    .background(alignment: .leading) {
      if let measured = notice ?? shown {
        DrawerNoticeLabel(notice: measured)
          .fixedSize()
          .hidden()
          .accessibilityHidden(true)
          .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded(.up) } action: { width in
            labelWidth = width
            guard expanded, !reducedMotion else { return }
            withAnimation(grow) { reveal = labelFrame }
          }
      }
    }
    .onChange(of: notice, initial: true) { _, notice in update(to: notice) }
    .onChange(of: maxWidth) { _, _ in
      if expanded, !reducedMotion { reveal = labelFrame }
    }
  }

  private func update(to notice: InAppNotice?) {
    if let notice {
      if shown != nil, shown != notice {
        // Another event updates it in place: the new label swaps in on the
        // frame the old one starts to leave.
        withAnimation(Motion.swap.animation(reduceMotion: reducedMotion)) { shown = notice }
      } else {
        shown = notice
      }
      if reducedMotion {
        withAnimation(grow) { expanded = true }
      } else {
        expanded = true
        withAnimation(grow) { reveal = labelFrame }
      }
    } else if expanded {
      if reducedMotion {
        withAnimation(fold) { expanded = false } completion: { if !expanded { shown = nil } }
      } else {
        expanded = false
        withAnimation(fold) { reveal = 0 } completion: { if !expanded { shown = nil } }
      }
    } else {
      shown = nil
    }
  }

  private func capsule(width: CGFloat, showsLabel: Bool) -> some View {
    HStack(spacing: 0) {
      Button(action: onOpenSessions) {
        DrawerGlyph()
          .frame(width: size, height: size)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Open sessions")
      .accessibilityValue(badge == .attention ? "A session needs your input" : badge == .unread ? "Unread sessions" : "")
      .accessibilityShowsLargeContentViewer {
        Label("Open sessions", systemImage: "line.3.horizontal")
      }
      if showsLabel, let shown {
        Button { onNoticeTapped(shown.target) } label: {
          DrawerNoticeLabel(notice: shown)
            .id(shown.events.map { "\($0.sessionID)|\($0.kind)" })
            .motionSwapTransition()
            .frame(width: labelFrame, height: size, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .opacity(expanded ? 1 : 0)
        .allowsHitTesting(expanded)
        .animation(expanded ? grow : fold, value: expanded)
        .accessibilityLabel(shown.announcement)
        .accessibilityHint(shown.target == .drawer ? "Opens sessions" : "Opens the session")
        .accessibilityIdentifier("drawer-notice")
        .accessibilityHidden(!expanded)
      }
    }
    .frame(width: width, height: size, alignment: .leading)
    .clipShape(.capsule)
    .openCodeGlass(in: .capsule, interactive: true)
    .openCodeTapTarget(minSize: size)
    // At its own width: proposed the button's square, the target's frame
    // stays 44 pt and centres the wider capsule on it, half off screen.
    .fixedSize()
  }
}

/// “Upload tests · Needs your input”: orange while it needs you, quiet when done.
struct DrawerNoticeLabel: View {
  let notice: InAppNotice

  var body: some View {
    HStack(spacing: 6) {
      Circle()
        .fill(notice.needsInput ? Color.orange : Color.blue)
        .frame(width: 8, height: 8)
      Text(notice.title)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.primary)
        .lineLimit(1)
      Text("·")
        .font(.subheadline)
        .foregroundStyle(.tertiary)
      Text(notice.status)
        .font(.subheadline.weight(notice.needsInput ? .semibold : .regular))
        .foregroundStyle(notice.needsInput ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
        .lineLimit(1)
        .layoutPriority(1)
    }
    .padding(.leading, 2)
    .padding(.trailing, 16)
    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    .accessibilityShowsLargeContentViewer {
      Text("\(notice.title) · \(notice.status)")
    }
  }
}

/// The drawer button's dot: another session needs input (orange) or is unread
/// (blue). It arrives on `Motion.microIn` and leaves on `microOut`; one
/// already showing when the button appears (opening or restoring a session)
/// is simply there, and a change of colour while it shows lands in place.
struct DrawerBadgeDot: View {
  let badge: DrawerBadge?

  @Environment(\.colorSchemeContrast) private var colorSchemeContrast

  var body: some View {
    ZStack {
      if let badge {
        Circle()
          .fill(badge == .attention ? Color.orange : Color.blue)
          .overlay {
            if colorSchemeContrast == .increased {
              Circle()
                .strokeBorder(Color(.systemBackground), lineWidth: 1.25)
            }
          }
          .frame(width: 10, height: 10)
          .motionMicroTransition()
      }
    }
    .frame(width: 10, height: 10)
    .offset(x: -3, y: 3)
  }
}

extension View {
  /// The header's title, while the drawer button's label covers it: it
  /// swaps out (`swap`'s exit, quicker than the capsule grows) on the frame
  /// the capsule starts to grow, and back in on the frame it starts to fold.
  func steppingAside(_ aside: Bool, reducedMotion: Bool) -> some View {
    opacity(aside ? 0 : 1)
      .blur(radius: aside ? MotionReduce.blur(6, reduceMotion: reducedMotion) : 0)
      .allowsHitTesting(!aside)
      .accessibilityHidden(aside)
      .animation(Motion.swap.animation(aside ? .exit : .enter, reduceMotion: reducedMotion), value: aside)
  }
}
