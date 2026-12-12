import ComposableArchitecture
import SwiftUI

/// The drawer's search: one glass circle at rest that stretches leftward into
/// the search field while a circular Liquid Glass × button buds off its
/// trailing edge. Tapping × or pressing Escape clears the query, dismisses the
/// keyboard, and merges the × back into the search button. Under Reduce Motion
/// the two states cross-fade in place.
///
/// Whether search is open or focused lives in `DrawerSearchState`, read here
/// and by the header/footer fade modifiers in their own bodies inside the
/// drawer's hosting controller so `HomeView` is not rebuilt during the morph.

struct DrawerSearchPill: View {
  /// The circle at rest, and the field's height (`drawer.list.searchSize`).
  static var size: CGFloat { DrawerTunables.searchSize.value }
  /// The glass grows from its circle on `Motion.panelOpen` and folds back on
  /// `panelClose`; under Reduce Motion the two states cross-fade.
  static func morph(opening: Bool, reduceMotion: Bool) -> Animation {
    Motion.panelOpen.animation(opening ? .enter : .exit, reduceMotion: reduceMotion)
  }
  /// The magnifier's box, centered in the circle and, opened, starting on
  /// the drawer's one leading edge (`DrawerMetrics.textInset` into the row).
  private static let glyphWidth: CGFloat = 20
  /// Space between the open search field capsule and the circular × button.
  private static let cancelGap: CGFloat = 10
  /// Merge threshold for `GlassEffectContainer` so the × droplet fuses with
  /// and separates from the search capsule during the morph.
  private static let glassSpacing: CGFloat = 12

  @Dependency(\.haptics) private var haptics
  @Namespace private var glassNamespace
  @FocusState private var isFocused: Bool
  let state: DrawerSearchState
  /// Read only by `DrawerSearchField`, so a keystroke updates the field and
  /// the list, never the pill or the drawer around it.
  let store: StoreOf<HomeFeature>
  let reducedMotion: Bool
  let onEnd: () -> Void

  var body: some View {
    let isSearching = state.isSearching
    GlassEffectContainer(spacing: Self.glassSpacing) {
      HStack(spacing: Self.cancelGap) {
        searchCapsule(isSearching: isSearching)
        if isSearching {
          cancelButton
        }
      }
      .frame(maxWidth: .infinity, alignment: .trailing)
    }
    .tint(.primary)
    // Reduce Motion: a new identity per state, so they cross-fade rather
    // than stretch.
    .id(reducedMotion ? AnyHashable(isSearching) : AnyHashable("search"))
    .transition(.opacity)
    .frame(maxWidth: .infinity, alignment: .trailing)
    .onChange(of: isFocused) { _, focused in
      DrawerKeyboardHold.setDrawerSearching(focused)
      if state.isFocused != focused {
        state.isFocused = focused
      }
    }
    .onChange(of: state.isSearching) { _, searching in
      DrawerKeyboardHold.setDrawerSearching(searching)
      if searching {
        if !isFocused { isFocused = true }
        if !state.isFocused { state.isFocused = true }
      } else {
        if isFocused { isFocused = false }
        if state.isFocused { state.isFocused = false }
      }
    }
  }

  private func begin() {
    guard !state.isSearching else {
      DrawerKeyboardHold.setDrawerSearching(true)
      isFocused = true
      state.isFocused = true
      return
    }
    withAnimation(Self.morph(opening: true, reduceMotion: reducedMotion)) {
      state.isSearching = true
    }
    isFocused = true
    state.isFocused = true
  }

  private func end(playHaptic: Bool) {
    if playHaptic {
      haptics.play(.cancel)
    }
    isFocused = false
    state.isFocused = false
    withAnimation(Self.morph(opening: false, reduceMotion: reducedMotion)) {
      state.isSearching = false
      onEnd()
    }
  }

  private func searchCapsule(isSearching: Bool) -> some View {
    HStack(spacing: 0) {
      Image(systemName: "magnifyingglass")
        .font(.body.weight(.semibold))
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .foregroundStyle(isSearching ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
        .frame(width: Self.glyphWidth, height: Self.size)
        .padding(.leading, isSearching ? DrawerMetrics.textInset : (Self.size - Self.glyphWidth) / 2)
        .padding(.trailing, isSearching ? 8 : (Self.size - Self.glyphWidth) / 2)
        .accessibilityHidden(true)
      if isSearching {
        DrawerSearchField(store: store, isFocused: $isFocused) { end(playHaptic: false) }
          .padding(.trailing, 12)
          .frame(maxWidth: .infinity)
          .transition(.opacity)
      }
    }
    .frame(height: Self.size)
    // Content folding away never shows past the glass.
    .clipShape(.capsule)
    // One glass value in both states: a different one (interactive only at
    // rest, say) is new glass, which dematerializes and appears again
    // rather than morphing.
    .openCodeGlass(in: .capsule, interactive: true)
    .glassEffectID("search", in: glassNamespace)
    .glassEffectTransition(reducedMotion ? .materialize : .matchedGeometry)
    .openCodeTapTarget(minSize: Self.size)
    // The button at rest; opened, the magnifier and the field's padding
    // focus the field.
    .onTapGesture {
      begin()
    }
    // No branching here: one view in both states, or the glass couldn't
    // morph. At rest it's the button; opened, the field.
    .accessibilityElement(children: isSearching ? .contain : .ignore)
    .accessibilityLabel(isSearching ? "" : "Search sessions")
    .accessibilityAddTraits(isSearching ? [] : .isButton)
    .accessibilityAction { if !isSearching { begin() } }
    .accessibilityIdentifier(isSearching ? "drawer-search-pill" : "drawer-search")
    // Same view in both states (no branching modifier), so the glass morphs.
    .accessibilityShowsLargeContentViewer {
      if !isSearching {
        Label("Search sessions", systemImage: "magnifyingglass")
      }
    }
  }

  private var cancelButton: some View {
    Button {
      end(playHaptic: true)
    } label: {
      Image(systemName: "xmark")
        .font(.body.weight(.semibold))
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .foregroundStyle(.primary)
        .frame(width: Self.size, height: Self.size)
        .openCodeGlass(in: .circle, interactive: true)
        .glassEffectID("cancel", in: glassNamespace)
        .glassEffectTransition(reducedMotion ? .materialize : .matchedGeometry)
        .openCodeTapTarget(minSize: Self.size)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Cancel Search")
    .accessibilityShowsLargeContentViewer {
      Label("Cancel Search", systemImage: "xmark")
    }
    .accessibilityIdentifier("drawer-search-cancel")
  }
}

/// The search field: the one view that reads the query.
private struct DrawerSearchField: View {
  @Bindable var store: StoreOf<HomeFeature>
  let isFocused: FocusState<Bool>.Binding
  let onEscape: () -> Void

  var body: some View {
    TextField("Search", text: $store.search)
      .textFieldStyle(.plain)
      .dynamicTypeSize(...DynamicTypeSize.accessibility1)
      .focused(isFocused)
      .submitLabel(.search)
      .onKeyPress(.escape) {
        onEscape()
        return .handled
      }
      .accessibilityLabel("Search sessions")
  }
}

/// Whether the drawer's search is open or focused: observed inside the drawer's
/// own hosting controller, so opening and closing animate there without
/// rebuilding `HomeView`.
@Observable
final class DrawerSearchState {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  var isSearching = false
  var isFocused = false
}

/// The drawer's title fades out beneath the opening search glass (`swap`'s
/// exit, quicker than the glass grows) and back on its entrance, and stops
/// taking touches and VoiceOver focus.
struct DrawerSearchTitleFade: ViewModifier {
  let state: DrawerSearchState
  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  func body(content: Content) -> some View {
    let isSearching = state.isSearching
    content
      .opacity(isSearching ? 0 : 1)
      .animation(Motion.swap.animation(isSearching ? .exit : .enter, reduceMotion: reducedMotion), value: isSearching)
      .allowsHitTesting(!isSearching)
      .accessibilityHidden(isSearching)
  }
}

/// Fades the drawer's floating bottom controls out of the way while the search
/// field owns the keyboard, observed inside the drawer's hosting controller.
struct DrawerSearchFocusFade: ViewModifier {
  let state: DrawerSearchState
  let reducedMotion: Bool

  func body(content: Content) -> some View {
    let isFocused = state.isFocused
    content
      .opacity(isFocused ? 0 : 1)
      .allowsHitTesting(!isFocused)
      .accessibilityHidden(isFocused)
      .animation(Motion.swap.animation(isFocused ? .exit : .enter, reduceMotion: reducedMotion), value: isFocused)
  }
}

/// Disables the raised bottom control hit targets while the search field owns
/// the keyboard, observed inside the drawer's hosting controller.
struct DrawerSearchFocusHitTesting: ViewModifier {
  let state: DrawerSearchState

  func body(content: Content) -> some View {
    content.allowsHitTesting(!state.isFocused)
  }
}
