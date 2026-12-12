import ComposableArchitecture
import SwiftUI

/// The Inbox Sidebar's Select button, beside search in the drawer's header:
/// it puts the list in edit mode (`InboxSidebarSelection`).
struct InboxSelectButton: View {
  let store: StoreOf<HomeFeature>
  /// Ends any search first: the selection is over the whole inbox.
  let willSelect: () -> Void

  var body: some View {
    Button {
      willSelect()
      store.send(.inboxSidebar(.selection(.selectTapped)))
    } label: {
      Image(systemName: "checkmark.circle")
        .font(.body.weight(.semibold))
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .foregroundStyle(.primary)
        .openCodeGlassCircle(DrawerSearchPill.size)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Select")
    .accessibilityIdentifier("inbox-select")
    .accessibilityShowsLargeContentViewer {
      Label("Select", systemImage: "checkmark.circle")
    }
  }
}

/// While the Inbox Sidebar selects, `content` (the drawer's title and
/// search, or New Session and Settings) gives way to `replacement`: the new
/// one enters on the frame the old one starts to leave (`motionSwap`). The
/// old one leaves the hierarchy, so neither touches nor VoiceOver find it.
struct InboxSelectionSwap<Replacement: View>: ViewModifier {
  let store: StoreOf<HomeFeature>
  let isOn: Bool
  @ViewBuilder let replacement: () -> Replacement
  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  @ViewBuilder
  func body(content: Content) -> some View {
    if isOn {
      swap(content)
    } else {
      content
    }
  }

  private func swap(_ content: Content) -> some View {
    let selecting = store.inboxSidebarStatus.selection != nil
    return ZStack {
      if selecting {
        replacement()
          .transition(.motionSwap(reduceMotion: reducedMotion))
      } else {
        content
          .transition(.motionSwap(reduceMotion: reducedMotion))
      }
    }
    .animation(Motion.swap.animation(selecting ? .enter : .exit, reduceMotion: reducedMotion), value: selecting)
  }
}

/// Stops `content` taking touches while the Inbox Sidebar selects (the
/// strip that raises New Session's and Settings' targets).
struct InboxSelectionHitGate: ViewModifier {
  let store: StoreOf<HomeFeature>
  let isOn: Bool

  func body(content: Content) -> some View {
    content.allowsHitTesting(!(isOn && store.inboxSidebarStatus.selection != nil))
  }
}

/// The header while selecting: “N Selected” where the server's name sits,
/// and Cancel Selection where search sits.
struct InboxSelectionHeader: View {
  let store: StoreOf<HomeFeature>
  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  var body: some View {
    let count = store.state.inboxSidebarSelectionSummary?.count ?? 0
    HStack(spacing: DrawerTunables.searchGap.value) {
      Text(count == 0 ? "Select Sessions" : "\(count) Selected")
        .font(DrawerTunables.titleFont.value.font.weight(.bold))
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .contentTransition(.numericText(value: Double(count)))
        .animation(Motion.layout.animation(reduceMotion: reducedMotion), value: count)
        .padding(.leading, DrawerMetrics.textInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("inbox-selection-count")
      Button {
        store.send(.inboxSidebar(.selection(.cancelTapped)))
      } label: {
        Image(systemName: "xmark")
          .font(.body.weight(.semibold))
          .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
          .foregroundStyle(.primary)
          .openCodeGlassCircle(DrawerSearchPill.size)
      }
      .buttonStyle(.plain)
      .keyboardShortcut(.cancelAction)
      .accessibilityLabel("Cancel Selection")
      .accessibilityIdentifier("inbox-selection-cancel")
      .accessibilityShowsLargeContentViewer {
        Label("Cancel Selection", systemImage: "xmark")
      }
    }
  }
}

/// The footer while selecting, in New Session's and Settings' place: Mark as
/// Read (or Unread), Archive, Delete, and More (Select All, Mute) in one
/// glass capsule. Nothing selected leaves only Select All.
struct InboxSelectionActionBar: View {
  let store: StoreOf<HomeFeature>

  var body: some View {
    let summary = store.state.inboxSidebarSelectionSummary ?? InboxSidebarSelectionSummary()
    let none = summary.count == 0
    let reads = summary.anyUnread || none
    HStack(spacing: 0) {
      action(reads ? "Mark as Read" : "Mark as Unread", reads ? "envelope.open" : "envelope.badge", id: "inbox-selection-read", enabled: !none) {
        store.send(.inboxSidebar(.selection(.readTapped)))
      }
      .disabled(none)
      action("Archive", "archivebox", id: "inbox-selection-archive", enabled: !none) {
        store.send(.inboxSidebar(.selection(.archiveTapped)))
      }
      .disabled(none)
      action("Delete", "trash", id: "inbox-selection-delete", enabled: !none) {
        store.send(.inboxSidebar(.selection(.deleteTapped)))
      }
      .disabled(none)
      .confirmationDialog(
        "Delete \(store.inboxSidebarStatus.selection?.ids.count ?? 0) Sessions?",
        isPresented: Binding(
          get: { store.inboxSidebarStatus.selection?.isConfirmingDelete == true },
          set: { if !$0 { store.send(.inboxSidebar(.selection(.deleteCancelled))) } }
        ),
        titleVisibility: .visible
      ) {
        Button("Delete", role: .destructive) { store.send(.inboxSidebar(.selection(.deleteConfirmed))) }
        Button("Cancel", role: .cancel) { store.send(.inboxSidebar(.selection(.deleteCancelled))) }
      } message: {
        Text("This removes them from the server for all clients.")
      }
      Menu {
        Button(
          summary.allSelected ? "Deselect All" : "Select All",
          systemImage: summary.allSelected ? "circle" : "checkmark.circle"
        ) {
          store.send(.inboxSidebar(.selection(.selectAllTapped)))
        }
        .disabled(summary.total == 0)
        Button(summary.allMuted ? "Unmute" : "Mute", systemImage: summary.allMuted ? "bell" : "bell.slash") {
          store.send(.inboxSidebar(.selection(.muteTapped)))
        }
        .disabled(none)
      } label: {
        face("ellipsis", enabled: true)
      }
      .accessibilityLabel("More")
      .accessibilityIdentifier("inbox-selection-more")
    }
    .frame(height: DrawerTunables.footerHeight.value)
    .openCodeGlass(in: .capsule)
  }

  private func action(_ title: String, _ symbol: String, id: String, enabled: Bool, _ perform: @escaping () -> Void) -> some View {
    Button(action: perform) {
      face(symbol, enabled: enabled)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(title)
    .accessibilityIdentifier(id)
    .accessibilityShowsLargeContentViewer {
      Label(title, systemImage: symbol)
    }
  }

  /// Each control takes a quarter of the capsule, its whole share the target.
  private func face(_ symbol: String, enabled: Bool) -> some View {
    Image(systemName: symbol)
      .font(.body.weight(.semibold))
      .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
      .foregroundStyle(enabled ? .primary : .tertiary)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .contentShape(.rect)
      .openCodeTapTarget()
  }
}
