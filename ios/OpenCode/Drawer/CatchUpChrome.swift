import ComposableArchitecture
import SwiftUI

/// The stage around the catch-up card: progress and Undo above it, the two
/// dispositions below it, and the Drift field dot-matrix backdrop behind it.
/// Once the last card goes the chrome fades as Catch Up closes itself
/// (`CatchUpFinish.swift`).
struct CatchUpChrome: View {
  let remaining: Int
  let canUndo: Bool
  let onExit: () -> Void
  let onUndo: () -> Void
  let onDismiss: (HomeFeature.CatchUpDisposition) -> Void
  @Environment(\.accessibilityReduceMotion) var reducedMotion
  @State private var displayedRemaining = 1

  var body: some View {
    CatchUpTunables.register()
    let shownRemaining = remaining > 0 ? remaining : displayedRemaining
    return VStack(spacing: 0) {
      GlassEffectContainer {
        ZStack {
          RollingNumber(
            text: "\(shownRemaining) Left",
            font: .textStyle(.headline, weight: .semibold, monospacedDigits: true),
            alignment: .center
          )
          .dynamicTypeSize(...DynamicTypeSize.accessibility1)
          .opacity(remaining == 0 ? 0 : 1) // tap-target: ok a label, not a control; hidden from VoiceOver below
          .accessibilityHidden(remaining == 0)
          .accessibilityAddTraits(.isHeader)
          .accessibilityIdentifier("catch-up-remaining")
          HStack {
            Button(action: onExit) {
              Image(systemName: "chevron.backward")
                .font(.body.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(.primary)
                .openCodeGlassCircle()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Leave Catch Up")
            .accessibilityShowsLargeContentViewer {
              Label("Leave Catch Up", systemImage: "chevron.backward")
            }
            Spacer()
            Button(action: onUndo) {
              Text("Undo")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .foregroundStyle(canUndo ? .primary : .tertiary)
                .padding(.horizontal, 16)
                .frame(minWidth: 44, minHeight: 44)
                .openCodeGlass(in: .capsule, interactive: canUndo)
                .openCodeTapTarget()
            }
            .buttonStyle(.plain)
            .disabled(!canUndo)
            .accessibilityShowsLargeContentViewer {
              Text("Undo")
            }
          }
          .padding(.horizontal, CatchUpMetrics.sideInset)
        }
      }
      .frame(height: CatchUpMetrics.headerHeight)

      Spacer(minLength: 0)

      HStack(spacing: 12) {
        Button { onDismiss(.keepUnread) } label: {
          Text("Keep Unread")
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .frame(maxWidth: .infinity)
        }
        .openCodeSecondaryButton()
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityShowsLargeContentViewer {
          Text("Keep Unread")
        }
        Button { onDismiss(.markRead) } label: {
          Text("Mark as Read")
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .frame(maxWidth: .infinity)
        }
        .openCodePrimaryButton()
        .tint(Color(uiColor: CatchUpMetrics.readControlColor))
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityShowsLargeContentViewer {
          Text("Mark as Read")
        }
      }
      .padding(.horizontal, 16)
      .frame(height: CatchUpMetrics.footerHeight)
      .opacity(remaining == 0 ? 0 : 1)
      .offset(y: remaining == 0 && !reducedMotion ? 6 : 0)
      .disabled(remaining == 0)
      .accessibilityHidden(remaining == 0)
    }
    .background {
      CatchUpDriftFieldView(isFinished: remaining == 0)
        .ignoresSafeArea()
    }
    .onAppear {
      if remaining > 0 { displayedRemaining = remaining }
    }
    .onChange(of: remaining) { _, newValue in
      if newValue > 0 { displayedRemaining = newValue }
    }
    // The chrome leaves on `Motion.microOut` (dropping 6 pt), a fade under
    // Reduce Motion.
    .animation(Motion.microIn.animation(remaining == 0 ? .exit : .enter, reduceMotion: reducedMotion), value: remaining == 0)
    // The card owns keyboard avoidance; the stage stays put beneath the keys.
    .ignoresSafeArea(.keyboard)
  }
}

/// Evaluates the drawer's `List` only when `drawerHost.rootView` is updated,
/// so Catch Up card swipes don't rebuild the hidden drawer inside `HomeView.body`.
struct DeferredDrawerContent<Content: View>: View {
  let content: () -> Content
  var body: some View { content() }
}

/// Equatable by preview store revision and context so SwiftUI skips re-evaluating
/// the preview card's `SessionView` when `HomeView` updates for unrelated state,
/// and reuses the preview `SessionView` scaffold across swipes.
struct CatchUpPreviewCard: View, Equatable {
  let store: StoreOf<SessionFeature>
  let revision: Int
  let listContext: SessionListContext
  let sidebarShown: Bool?

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.revision == rhs.revision
      && lhs.listContext == rhs.listContext
      && lhs.sidebarShown == rhs.sidebarShown
  }

  var body: some View {
    SessionView(
      store: store,
      onCatchUpOpen: {},
      listContext: listContext,
      sidebarShown: sidebarShown
    )
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}
