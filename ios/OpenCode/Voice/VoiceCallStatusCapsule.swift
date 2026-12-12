import ComposableArchitecture
import SwiftUI

/// What the call's status pill above the composer says (Ryan and Kit,
/// 2026-11-26: not on the orb; a capsule like the other composer pills).
/// Connecting and a live call have none: the orb shows them.
nonisolated enum VoiceCallStatus: Equatable, Sendable {
  /// The call is moving to a new connection (after `VoiceFeature`'s
  /// one-second grace; a quick swap stays invisible).
  case reconnecting
  /// The connection was lost and couldn't be restored.
  case failed
}

extension VoiceFeature.State {
  /// The composer's call status pill, if any. A call that couldn't start
  /// keeps its failure card above the composer, which names the provider
  /// and its fix.
  var composerStatus: VoiceCallStatus? {
    switch phase {
    case .live, .endingAfterGoodbye: isReconnecting ? .reconnecting : nil
    case .dropped: .failed
    case .connecting, .ended, .failed: nil
    }
  }
}

/// The failed pill's menu.
nonisolated enum VoiceCallStatusChoice: CaseIterable, Sendable {
  /// A new call that remembers this one; its start is the haptic (`.confirm`).
  case retry
  /// Lets the lost call go (`.cancel`).
  case dismiss

  var title: String {
    switch self {
    case .retry: "Retry"
    case .dismiss: "Dismiss"
    }
  }

  var systemImage: String {
    switch self {
    case .retry: "arrow.clockwise"
    case .dismiss: "xmark"
    }
  }

  var action: VoiceFeature.Action {
    switch self {
    case .retry: .rejoinTapped
    case .dismiss: .endPressed
    }
  }
}

/// The call's status pill is laid out as the background-work pill (34 pt
/// glass in a 44 pt target, an 18 pt glyph slot centred on the end-cap,
/// every composer pill's trailing inset), with its glyph nudged onto the
/// end-cap's optical centre.
nonisolated enum VoiceCallStatusTunables {
  /// The spinner and the hang-up glyph sit a little right in their 18 pt
  /// slot: moved back, their blurred ink centres on the end-cap's (OC-477).
  static let glyphNudge = Tunable<CGFloat>("call.status.glyphNudge", "Status pill glyph nudge right (pt)", default: -1.0 / 6.0, in: -3...3, step: 1.0 / 6.0)

  static func register(in store: TuningStore = .shared) { store.register(glyphNudge) }
}

/// A composer pill on the trailing side of the pill row. Reconnecting is a
/// plain label. A lost call's whole pill opens a menu: Retry or Dismiss.
struct VoiceCallStatusCapsule: View {
  let status: VoiceCallStatus
  let onChoice: (VoiceCallStatusChoice) -> Void

  var body: some View {
    MotionSwap(status) { status in
      switch status {
      case .reconnecting:
        label(status)
          .foregroundStyle(.secondary)
          .openCodeGlass(in: .capsule)
          .padding(.vertical, BackgroundWorkMotion.capsuleInset)
          .frame(minHeight: 44)
          .accessibilityElement(children: .combine)
          .accessibilityIdentifier("call-status-capsule")
      case .failed:
        // The slim glass stands behind the menu's 44 pt target.
        Menu {
          ForEach(VoiceCallStatusChoice.allCases, id: \.self) { choice in
            Button(choice.title, systemImage: choice.systemImage) { onChoice(choice) }
          }
        } label: {
          label(status)
            .foregroundStyle(.primary)
            .padding(.vertical, BackgroundWorkMotion.capsuleInset)
            .openCodeTapTarget()
        }
        // Borderless, like the Session sheet's Export: the `.button` style
        // with `.plain` laid a 44 pt platter over the slim pill.
        .menuStyle(.borderlessButton)
        .buttonStyle(.plain)
        .tint(.primary)
        .menuOrder(.fixed)
        .contentShape(.rect)
        .background {
          Color.clear
            .openCodeGlass(in: .capsule)
            .padding(.vertical, BackgroundWorkMotion.capsuleInset)
            .allowsHitTesting(false)
        }
        .accessibilityLabel("Call failed")
        .accessibilityHint("Shows Retry and Dismiss")
        .accessibilityActions {
          ForEach(VoiceCallStatusChoice.allCases, id: \.self) { choice in
            Button(choice.title) { onChoice(choice) }
          }
        }
        .accessibilityIdentifier("call-status-capsule")
      }
    }
    .onAppear { VoiceCallStatusTunables.register() }
  }

  /// Laid out like `BackgroundWorkCapsuleLabel`.
  private func label(_ status: VoiceCallStatus) -> some View {
    HStack(spacing: ComposerTunables.pillGlyphGap.value) {
      Group {
        switch status {
        case .reconnecting: ProgressView().controlSize(.small)
        // Red on the lost call only (Kit), the system's own red, which
        // deepens under Increase Contrast; the label keeps its colour.
        case .failed: Image(systemName: "phone.down.circle.fill").foregroundStyle(Color(.systemRed))
        }
      }
      .font(.subheadline)
      .dynamicTypeSize(...DynamicTypeSize.xLarge)
      .offset(x: VoiceCallStatusTunables.glyphNudge.value)
      .frame(width: 18)
      .accessibilityHidden(true)
      Text(status == .reconnecting ? "Reconnecting…" : "Call failed")
        .font(.subheadline.weight(.medium))
        .lineLimit(1)
        // Never shortened: the pill row stacks the pills when they don't fit.
        .fixedSize()
    }
    .padding(.leading, BackgroundWorkTunables.glyphLeading.value)
    .padding(.trailing, ComposerTunables.pillTrailing.value)
    .frame(minHeight: 34)
  }
}
