import ComposableArchitecture
import SwiftUI
import UIKit

/// The overlay: a small glass panel of this screen's tunables that floats
/// like picture-in-picture. Drag it by its header and throw it: it settles
/// against the side the throw carries it to (into a corner near the top or
/// bottom). Thrown past an edge, it tucks into a tab there; tap or pull the
/// tab to bring it back. It folds into a pill. Where it sits, and whether
/// it's folded, are kept across launches.
struct TuningOverlayView: View {
  let store: StoreOf<TuningFeature>
  let window: TuningWindow
  @Dependency(\.playgroundCommands) private var playgroundCommands
  @AppStorage("tuning-placement") private var placementText = ""
  @State private var drag: CGSize = .zero
  @State private var panelSize = CGSize(width: 300, height: 160)
  @State private var pillSize = CGSize(width: 110, height: 44)
  /// The keyboard's top, in screen points.
  @State private var keyboardTop: CGFloat?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private enum Form: Equatable { case panel, pill, tab }

  var body: some View {
    GeometryReader { proxy in
      let insets = proxy.safeAreaInsets
      // The reader's space starts at the safe area's corner.
      let screen = CGRect(
        x: -insets.leading, y: -insets.top,
        width: proxy.size.width + insets.leading + insets.trailing,
        height: proxy.size.height + insets.top + insets.bottom
      )
      let layout = TuningPlacementLayout(
        safeArea: CGRect(origin: .zero, size: proxy.size), screen: screen,
        keyboardTop: keyboardTop.map { $0 - insets.top }
      )
      let placement = TuningPlacement(text: placementText)
      let form: Form = placement.isTucked ? .tab : store.isCollapsed ? .pill : .panel
      let width = min(272, proxy.size.width - 2 * TuningPlacementLayout.margin)
      let panelVisible = store.isPanelShown && !playgroundCommands.controlsOnMac
      ZStack(alignment: .topLeading) {
        Color.clear
        if store.slowMotion.isSlowed {
          SlowMotionBadge(scale: store.slowMotion.scale)
            // Just under the Dynamic Island, clear of the clock and battery.
            .position(x: screen.midX, y: max(insets.top - 6, 10) - insets.top)
            .motionMicroTransition()
        }
        if panelVisible {
          let formSize = size(of: form)
          let center = layout.center(placement, size: formSize)
          content(form, placement: placement, layout: layout, size: formSize, width: width, maxHeight: min(proxy.size.height * 0.4, 340))
            .position(x: center.x + drag.width, y: center.y + drag.height)
            .transition(transition(for: placement.side))
        }
      }
      // Unfolding to the panel grows on `panelOpen`; folding to the pill or
      // tucking into the tab folds back on `panelClose`.
      .animation(Motion.panelOpen.animation(form == .panel ? .enter : .exit, reduceMotion: reduceMotion), value: form)
      .animation(Motion.panelOpen.animation(panelVisible ? .enter : .exit, reduceMotion: reduceMotion), value: panelVisible)
      .onChange(of: panelVisible, initial: true) { _, shown in window.isPanelShown = shown }
      .onChange(of: store.enabled) { _, enabled in
        if !enabled { TuningOverlay.shared.setEnabled(false) }
      }
    }
    .ignoresSafeArea(.keyboard)
    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
      guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
      let screenHeight = window.windowScene?.screen.bounds.height ?? UIScreen.main.bounds.height
      let top: CGFloat? = frame.minY < screenHeight - 1 ? frame.minY : nil
      withAnimation(Motion.keyboard.animation(reduceMotion: reduceMotion)) { keyboardTop = top }
    }
    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
      withAnimation(Motion.keyboard.animation(reduceMotion: reduceMotion)) { keyboardTop = nil }
    }
  }

  private func transition(for side: TuningPlacement.Side) -> AnyTransition {
    // Grows from its side; under Reduce Motion it only fades.
    .scale(scale: MotionReduce.scale(0.6, reduceMotion: reduceMotion), anchor: side == .leading ? .leading : .trailing).combined(with: .opacity)
  }

  private func size(of form: Form) -> CGSize {
    switch form {
    case .panel: panelSize
    case .pill: pillSize
    case .tab: TuningPlacementLayout.tabSize
    }
  }

  @ViewBuilder
  private func content(
    _ form: Form, placement: TuningPlacement, layout: TuningPlacementLayout,
    size: CGSize, width: CGFloat, maxHeight: CGFloat
  ) -> some View {
    switch form {
    case .panel:
      TuningPanel(store: store, width: width, maxHeight: maxHeight, dragGesture: AnyGesture(throwGesture(placement, layout: layout, size: size)))
        .onGeometryChange(for: CGSize.self) { $0.size } action: { panelSize = $0 }
        .reportsFrame("panel", to: window)
    case .pill:
      TuningPill(store: store)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { pillSize = $0 }
        // One gesture: a still finger is a tap that unfolds it.
        .gesture(throwGesture(placement, layout: layout, size: size) { store.send(.expandTapped) })
        .reportsFrame("pill", to: window)
    case .tab:
      TuningTab(side: placement.side) { untuck(placement) }
        .gesture(tabGesture(placement))
        .reportsFrame("tab", to: window)
    }
  }

  /// Follows the finger, then throws: `TuningPlacementLayout` says where
  /// it lands, and the release spring carries it there from the release speed.
  private func throwGesture(
    _ placement: TuningPlacement, layout: TuningPlacementLayout, size: CGSize, tap: (() -> Void)? = nil
  ) -> some Gesture<DragGesture.Value> {
    // Global: the dragged view's own space moves with it.
    DragGesture(minimumDistance: tap == nil ? 4 : 0, coordinateSpace: .global)
      .onChanged { drag = $0.translation }
      .onEnded { value in
        if let tap, hypot(value.translation.width, value.translation.height) < 4 {
          drag = .zero
          tap()
          return
        }
        let start = layout.center(placement, size: size)
        let released = CGPoint(x: start.x + value.translation.width, y: start.y + value.translation.height)
        let velocity = CGVector(dx: value.velocity.width, dy: value.velocity.height)
        let landing = layout.placement(releasedAt: released, velocity: velocity, size: size)
        let target = layout.center(landing, size: landing.isTucked ? TuningPlacementLayout.tabSize : size)
        let distance = hypot(target.x - released.x, target.y - released.y)
        // The spring starts at the release speed along its path.
        let along = distance > 1 ? (velocity.dx * (target.x - released.x) + velocity.dy * (target.y - released.y)) / distance : 0
        let initial = distance > 1 ? min(max(along / distance, 0), 12) : 0
        withAnimation(Motion.release.animation(initialVelocity: initial, reduceMotion: reduceMotion)) {
          placementText = landing.text
          drag = .zero
        }
      }
  }

  /// The tab slides with the finger along its edge's normal; a tap, pull or
  /// flick inward brings the panel back.
  private func tabGesture(_ placement: TuningPlacement) -> some Gesture<DragGesture.Value> {
    DragGesture(minimumDistance: 0, coordinateSpace: .global)
      .onChanged { value in
        let inward = placement.side == .leading ? max(value.translation.width, 0) : min(value.translation.width, 0)
        drag = CGSize(width: inward, height: 0)
      }
      .onEnded { value in
        if TuningPlacementLayout.pullsOut(translation: value.translation.width, velocity: value.velocity.width, side: placement.side) {
          untuck(placement)
        } else {
          let initial = MotionRelease.relativeVelocity(value.velocity.width, from: drag.width, to: 0)
          withAnimation(Motion.release.animation(initialVelocity: initial, reduceMotion: reduceMotion)) { drag = .zero }
        }
      }
  }

  private func untuck(_ placement: TuningPlacement) {
    var placement = placement
    placement.isTucked = false
    withAnimation(Motion.panelOpen.animation(reduceMotion: reduceMotion)) {
      placementText = placement.text
      drag = .zero
    }
  }
}

private extension View {
  /// Tells the window this view takes touches.
  func reportsFrame(_ id: String, to window: TuningWindow) -> some View {
    onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { window.interactiveFrames[id] = $0 }
      .onDisappear { window.interactiveFrames[id] = nil }
  }
}

/// Slow Motion is on: a small speed tag at the top of the screen that never
/// takes a touch, so a recording shows the speed it was made at.
private struct SlowMotionBadge: View {
  let scale: Double

  var body: some View {
    Text(SlowMotion.label(scale))
      .font(.caption2.weight(.bold).monospacedDigit())
      .foregroundStyle(.white)
      .padding(.horizontal, 6)
      .frame(height: 16)
      .background(Color.orange, in: Capsule())
      .allowsHitTesting(false)
      .accessibilityLabel("Slow Motion")
      .accessibilityValue(SlowMotion.label(scale))
      .accessibilityIdentifier("tuning-slow-motion-badge")
  }
}

/// The panel folded: what it tunes and how many values are changed.
private struct TuningPill: View {
  let store: StoreOf<TuningFeature>
  private let tuning = TuningStore.shared

  var body: some View {
    let changed = TuningPanel.changedCount(in: TuningPanel.shownGroups(store), overrides: tuning.observedOverrides)
    return HStack(spacing: 6) {
      Image(systemName: "slider.horizontal.3")
        .font(.caption.weight(.semibold))
      Text(TuningPanel.headerTitle(store))
        .font(.caption.weight(.semibold))
        .lineLimit(1)
      if changed > 0 {
        Text(changed, format: .number)
          .font(.caption2.weight(.semibold).monospacedDigit())
          .foregroundStyle(.orange)
      }
    }
    .padding(.horizontal, 12)
    .frame(height: 34)
    .openCodeGlass(in: Capsule(), interactive: true)
    .openCodeTapTarget()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Tuning Panel")
    .accessibilityValue(changed > 0 ? "\(changed) changed" : "")
    .accessibilityAddTraits(.isButton)
    .accessibilityAction { store.send(.expandTapped) }
    .accessibilityIdentifier("tuning-pill")
  }
}

/// The panel tucked against an edge: a slim tab to pull it back out.
private struct TuningTab: View {
  let side: TuningPlacement.Side
  let pullOut: () -> Void

  var body: some View {
    Image(systemName: side == .leading ? "chevron.compact.right" : "chevron.compact.left")
      .font(.caption.weight(.bold))
      .foregroundStyle(.secondary)
      .frame(width: TuningPlacementLayout.tabGlassWidth, height: TuningPlacementLayout.tabSize.height)
      .openCodeGlass(in: Capsule(), interactive: true)
      // Keep all 44 pt on screen, with the slim face against the same edge.
      .frame(width: TuningPlacementLayout.tabSize.width, alignment: side == .leading ? .leading : .trailing)
      .openCodeTapTarget()
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Tuning Panel")
      .accessibilityHint("Brings the panel back")
      .accessibilityAddTraits(.isButton)
      .accessibilityAction { pullOut() }
      .accessibilityIdentifier("tuning-tab")
  }
}

/// The panel: this screen's groups as collapsible sections of dense rows
/// (label, slider, value in one line), under a header you drag it by.
struct TuningPanel: View {
  let store: StoreOf<TuningFeature>
  let width: CGFloat
  let maxHeight: CGFloat
  let dragGesture: AnyGesture<DragGesture.Value>
  private let tuning = TuningStore.shared
  @AppStorage("tuning-folded-groups") private var foldedText = ""
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var listHeight: CGFloat = 0
  @State private var slowMotionHeight: CGFloat = 0

  static let headerHeight: CGFloat = 36

  var body: some View {
    _ = tuning.catalogRevision
    let groups = Self.shownGroups(store)
    return VStack(spacing: 0) {
      header(changed: Self.changedCount(in: groups, overrides: tuning.observedOverrides))
      slowMotionControl
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { slowMotionHeight = $0 }
      if groups.isEmpty {
        Text(store.showsAll ? "Nothing to tune yet" : "Nothing to tune here")
          .font(.caption)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
          .padding(.horizontal, 12)
          .padding(.bottom, 4)
      } else {
        ScrollViewReader { proxy in
          ScrollView {
            VStack(alignment: .leading, spacing: 0) {
              ForEach(groups, id: \.self) { group in
                TuningGroupSection(
                  store: store, group: group, width: width,
                  isFolded: folded.contains(group),
                  setFolded: { setFolded(group, $0) }
                )
              }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
          }
          .scrollIndicators(.hidden)
          .scrollBounceBehavior(.basedOnSize)
          .frame(height: min(listHeight, max(maxHeight - Self.headerHeight - slowMotionHeight, 60)))
          .onChange(of: store.highlightedKey) { _, key in
            guard let key else { return }
            withAnimation(Motion.layout.animation(reduceMotion: reduceMotion)) { proxy.scrollTo(key, anchor: .center) }
          }
        }
      }
    }
    .frame(width: width)
    .openCodeGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("tuning-panel")
  }

  // MARK: Header

  private func header(changed: Int) -> some View {
    HStack(spacing: 0) {
      // The handle: drag the panel by its title.
      HStack(spacing: 6) {
        Image(systemName: "slider.horizontal.3")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        Text(Self.headerTitle(store))
          .font(.footnote.weight(.semibold))
          .lineLimit(1)
          .accessibilityValue(store.lastCopied ?? "")
          .accessibilityIdentifier("tuning-title")
        remoteStatus
      }
      .padding(.leading, 12)
      .frame(maxWidth: .infinity, minHeight: Self.headerHeight, alignment: .leading)
      .contentShape(.rect)
      .gesture(dragGesture)
      Button {
        store.send(.showsAllToggled)
      } label: {
        Text("All")
          .font(.caption.weight(.semibold))
          .foregroundStyle(store.showsAll ? .primary : .secondary)
          .padding(.horizontal, 8)
          .frame(height: 24)
          .background(Color.primary.opacity(store.showsAll ? 0.14 : 0), in: .capsule)
          .frame(height: Self.headerHeight)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Show All Groups")
      .accessibilityAddTraits(store.showsAll ? .isSelected : [])
      .accessibilityIdentifier("tuning-all")
      moreMenu(changed: changed)
      iconButton("arrow.down.right.and.arrow.up.left", label: "Collapse") { store.send(.collapseTapped) }
      iconButton("xmark", label: "Close") { store.send(.closeTapped) }
        .padding(.trailing, 4)
    }
  }

  private func moreMenu(changed: Int) -> some View {
    let hidden = tuning.hiddenGroups.sorted()
    return Menu {
      if store.activePlayground != nil {
        Section {
          Button("Exit Playground", systemImage: "xmark.circle") {
            TuningOverlay.shared.openPlayground(nil)
          }
          .accessibilityIdentifier("tuning-menu-exit-playground")
        }
      }
      Section {
        switch store.remote {
        case .off, .refused:
          Button("Paste Tune Link", systemImage: "link") {
            store.send(.pasteLinkTapped)
          }
        case .connecting, .connected, .retrying:
          Button("Disconnect", systemImage: "antenna.radiowaves.left.and.right.slash") { store.send(.disconnectTapped) }
        }
      }
      Section {
        Button("Copy All Values", systemImage: "doc.on.doc") { store.send(.copyValuesTapped(group: nil)) }
          .disabled(tuning.overrides.isEmpty)
        Button("Copy All as Swift", systemImage: "swift") { store.send(.copySwiftTapped(group: nil)) }
          .disabled(tuning.overrides.isEmpty)
        Button("Reset All", systemImage: "arrow.counterclockwise", role: .destructive) { store.send(.resetTapped(group: nil)) }
          .disabled(tuning.overrides.isEmpty)
      }
      if !hidden.isEmpty {
        Section("Hidden Groups") {
          ForEach(hidden, id: \.self) { group in
            Button("Show \(TuningTitle.format(group))", systemImage: "eye") { store.send(.groupHidden(group, false)) }
          }
        }
      }
      Section {
        Button("Turn Off Tuning", systemImage: "power") { store.send(.turnOffTapped) }
      }
    } label: {
      Image(systemName: store.didCopy ? "checkmark" : "ellipsis")
        .font(.system(size: 14, weight: .semibold))
        .frame(width: 34, height: Self.headerHeight)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("More")
    .accessibilityValue(store.didCopy ? "Copied" : "")
    .accessibilityIdentifier("tuning-more")
  }

  private var remoteStatus: some View {
    let (text, tint): (String, Color?) = switch store.remote {
    case .off: ("On this iPhone", nil)
    case .connecting: ("Connecting…", .orange)
    case let .connected(name): (name ?? store.link?.hostLabel ?? "Connected", .green)
    case .retrying: ("Reconnecting…", .orange)
    case .refused: ("Wrong pairing code", .red)
    }
    return Circle()
      .fill(tint ?? .clear)
      .frame(width: 6, height: 6)
      .accessibilityElement()
      .accessibilityLabel(text)
      .accessibilityIdentifier("tuning-remote-status")
  }

  private func iconButton(_ systemImage: String, label: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: systemImage)
        .font(.system(size: 13, weight: .semibold))
        .frame(width: 34, height: Self.headerHeight)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
  }

  // MARK: Slow Motion

  private var slowMotionControl: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("Slow Motion")
        .font(.caption.weight(.semibold))
        .foregroundStyle(store.slowMotion.isSlowed ? Color.orange : Color.secondary)
        .accessibilityHidden(true)
      Picker("Slow Motion", selection: Binding(
        get: { store.slowMotion.scale },
        set: { store.send(.slowMotionSelected($0)) }
      )) {
        ForEach(SlowMotion.scales, id: \.self) { scale in
          Text(SlowMotion.label(scale)).tag(scale)
        }
      }
      .pickerStyle(.segmented)
      .accessibilityIdentifier("tuning-slow-motion")
    }
    .padding(.horizontal, 12)
    .padding(.bottom, 8)
  }

  // MARK: Groups

  private var folded: Set<String> { Set(foldedText.split(separator: ",").map(String.init)) }

  private func setFolded(_ group: String, _ isFolded: Bool) {
    var groups = folded
    if isFolded { groups.insert(group) } else { groups.remove(group) }
    withAnimation(Motion.layout.animation(isFolded ? .exit : .enter, reduceMotion: reduceMotion)) {
      foldedText = groups.sorted().joined(separator: ",")
    }
  }

  // MARK: Shared

  static func shownGroups(_ store: StoreOf<TuningFeature>) -> [String] {
    let tuning = TuningStore.shared
    let registered = tuning.descriptors.map(\.group).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    return TuningPanelGroups.shown(registered: registered, context: tuning.context, showsAll: store.showsAll, hidden: tuning.hiddenGroups)
  }

  static func headerTitle(_ store: StoreOf<TuningFeature>) -> String {
    store.showsAll ? "All" : TuningStore.shared.context.displayTitle
  }

  static func changedCount(in groups: [String], overrides: [String: TuneValue]) -> Int {
    overrides.keys.filter { key in groups.contains(String(key.prefix { $0 != "." })) }.count
  }

  /// Rows grouped by the key's second segment ("drawer.edge.…" is Edge), and
  /// under All by group too ("Drawer · Edge").
  static func sections(_ rows: [TunableDescriptor], namesGroups: Bool = false) -> [(title: String, rows: [TunableDescriptor])] {
    var sections: [(title: String, rows: [TunableDescriptor])] = []
    for row in rows {
      let parts = row.key.split(separator: ".")
      let section = parts.count > 2 ? TuningTitle.format(String(parts[1])) : ""
      let name = namesGroups ? [TuningTitle.format(row.group), section].filter { !$0.isEmpty }.joined(separator: " · ") : section
      if let index = sections.firstIndex(where: { $0.title == name }) {
        sections[index].rows.append(row)
      } else {
        sections.append((name, [row]))
      }
    }
    return sections
  }
}

/// One group: a header that folds it (with its changed count and a menu to
/// Reset, Copy as Swift, or Hide it once settled), its presets, and its rows.
/// Each part reads the store's values in its own body, so a change from
/// anywhere (a preset, the Mac) redraws it.
private struct TuningGroupSection: View {
  let store: StoreOf<TuningFeature>
  let group: String
  let width: CGFloat
  let isFolded: Bool
  let setFolded: (Bool) -> Void
  private let tuning = TuningStore.shared
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let _ = tuning.catalogRevision
    let rows = tuning.descriptors.filter { $0.group == group }
    let changed = TuningPanel.changedCount(in: [group], overrides: tuning.observedOverrides)
    let canUndo = tuning.canUndoRoll(group: group)
    let title = TuningTitle.format(group)
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 0) {
        Button {
          setFolded(!isFolded)
        } label: {
          HStack(spacing: 5) {
            Image(systemName: "chevron.right")
              .font(.system(size: 9, weight: .bold))
              .foregroundStyle(.tertiary)
              .rotationEffect(.degrees(isFolded ? 0 : 90))
            Text(title)
              .font(.caption.weight(.semibold))
            if changed > 0 {
              Text(changed, format: .number)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.orange)
            }
          }
          .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(isFolded ? "Collapsed" : "Expanded")
        .accessibilityIdentifier("tuning-group-\(group)")
        if canUndo {
          Button {
            store.send(.undoRollTapped(group: group))
          } label: {
            Image(systemName: "arrow.uturn.backward")
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(.secondary)
              .frame(width: 44, height: 44)
              .contentShape(.rect)
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Undo \(title) Roll")
          .accessibilityIdentifier("tuning-group-undo-\(group)")
        }
        Button {
          store.send(.randomizeTapped(group: group))
        } label: {
          Image(systemName: "die.face.5")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 44, height: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Randomize \(title)")
        .accessibilityIdentifier("tuning-group-dice-\(group)")
        Menu {
          if canUndo {
            Button("Undo Roll", systemImage: "arrow.uturn.backward") { store.send(.undoRollTapped(group: group)) }
          }
          Button("Randomize \(title)", systemImage: "die.face.5") { store.send(.randomizeTapped(group: group)) }
          Button("Copy Values", systemImage: "doc.on.doc") { store.send(.copyValuesTapped(group: group)) }
            .disabled(changed == 0)
          Button("Copy as Swift", systemImage: "swift") { store.send(.copySwiftTapped(group: group)) }
            .disabled(changed == 0)
          Button("Reset \(title)", systemImage: "arrow.counterclockwise") { store.send(.resetTapped(group: group)) }
            .disabled(changed == 0)
          Divider()
          Button("Hide Group", systemImage: "eye.slash") { store.send(.groupHidden(group, true)) }
        } label: {
          Image(systemName: "ellipsis")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 44, height: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) Actions")
        .accessibilityIdentifier("tuning-group-menu-\(group)")
      }
      .padding(.top, 2)
      if !isFolded {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(tuning.presets.filter { $0.group == group }, id: \.key) { presets in
            TuningPresetChips(store: store, presets: presets)
          }
          let sections = TuningPanel.sections(rows)
          ForEach(sections, id: \.title) { section in
            if sections.count > 1, !section.title.isEmpty {
              Text(section.title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.tertiary)
                .padding(.top, 4)
                .accessibilityAddTraits(.isHeader)
            }
            ForEach(section.rows, id: \.key) { descriptor in
              TuningRow(descriptor: descriptor, labelWidth: width * 0.36) { value in
                store.send(.valueChanged(key: descriptor.key, value: value))
              }
              .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                  .fill(Color.orange.opacity(store.highlightedKey == descriptor.key ? 0.18 : 0))
                  .padding(.horizontal, -6)
                  .animation(Motion.swap.animation(store.highlightedKey == descriptor.key ? .enter : .exit, reduceMotion: reduceMotion), value: store.highlightedKey == descriptor.key)
              }
              .id(descriptor.key)
            }
          }
        }
        .padding(.leading, 4)
        .padding(.bottom, 4)
        .transition(.opacity)
      }
    }
  }
}

/// A set's presets as small numbered chips that wrap, the one the values
/// match marked.
private struct TuningPresetChips: View {
  let store: StoreOf<TuningFeature>
  let presets: TuningPresets
  private let tuning = TuningStore.shared

  var body: some View {
    let selected = presets.matching(tuning.observedOverrides)
    TuningChipFlow(spacing: 4) {
      ForEach(Array(presets.presets.enumerated()), id: \.offset) { index, preset in
        let isSelected = index == selected
        Button {
          store.send(.presetSelected(key: presets.key, index: index))
        } label: {
          HStack(spacing: 3) {
            Text(index + 1, format: .number)
              .foregroundStyle(.tertiary)
            Text(preset.name)
              .foregroundStyle(isSelected ? .primary : .secondary)
          }
          .font(.caption2.weight(.semibold).monospacedDigit())
          .padding(.horizontal, 8)
          .frame(height: 22)
          .background(Color.primary.opacity(isSelected ? 0.16 : 0.06), in: .capsule)
          .padding(.vertical, 2)
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(presets.label) \(index + 1): \(preset.name)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("tuning-preset-\(presets.key)-\(index + 1)")
      }
    }
    .padding(.vertical, 2)
  }
}

/// One tunable in one line: its label, its control (a slider, a switch, or
/// a menu of choices), and its value, orange once changed; tapping a
/// changed value resets it. Reads its value in its own body.
private struct TuningRow: View {
  let descriptor: TunableDescriptor
  let labelWidth: CGFloat
  let set: (TuneValue?) -> Void
  private let tuning = TuningStore.shared

  private var value: TuneValue { tuning.observedOverrides[descriptor.key] ?? descriptor.defaultValue }
  private var isChanged: Bool { !descriptor.isDefault(value) }

  var body: some View {
    HStack(spacing: 8) {
      Text(descriptor.label)
        .font(.caption2)
        .foregroundStyle(Color.primary.opacity(isChanged ? 1 : 0.72))
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .frame(width: labelWidth, alignment: .leading)
        .accessibilityHidden(true)
      control
    }
    .frame(minHeight: 28)
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder
  private var control: some View {
    switch (descriptor.kind, value) {
    case let (.number, .number(number)):
      slider(number)
      valueText(formatted(number))
    case let (.bool, .bool(isOn)):
      Spacer(minLength: 0)
      Toggle(descriptor.label, isOn: Binding(get: { isOn }, set: { set(.bool($0)) }))
        .labelsHidden()
        .controlSize(.mini)
        .scaleEffect(0.75, anchor: .trailing)
        .frame(height: 24)
        .accessibilityIdentifier("tuning-toggle-\(descriptor.key)")
        .accessibilityActions { resetAction }
    case let (.choice, .choice(choice)):
      Spacer(minLength: 0)
      Menu {
        Picker(descriptor.label, selection: Binding(get: { choice }, set: { set(.choice($0)) })) {
          ForEach(descriptor.choices ?? [], id: \.self) { Text(TuningTitle.format($0)).tag($0) }
        }
      } label: {
        HStack(spacing: 3) {
          Text(TuningTitle.format(choice))
          Image(systemName: "chevron.up.chevron.down")
            .font(.system(size: 8, weight: .semibold))
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(isChanged ? Color.orange : .secondary)
        .frame(minHeight: 28)
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(descriptor.label)
      .accessibilityValue(TuningTitle.format(choice))
      .accessibilityIdentifier("tuning-choice-\(descriptor.key)")
      .accessibilityActions { resetAction }
    default:
      EmptyView()
    }
  }

  @ViewBuilder
  private var resetAction: some View {
    if isChanged { Button("Reset") { set(nil) } }
  }

  private func valueText(_ text: String) -> some View {
    Text(text)
      .font(.caption2.weight(.medium).monospacedDigit())
      .foregroundStyle(isChanged ? Color.orange : .secondary)
      .lineLimit(1)
      .frame(width: 34, alignment: .trailing)
      .contentShape(.rect)
      .onTapGesture { if isChanged { set(nil) } }
      .accessibilityIdentifier("tuning-value-\(descriptor.key)")
  }

  private func slider(_ number: Double) -> some View {
    let range = descriptor.effectiveRange
    let binding = Binding(get: { min(max(number, range.lowerBound), range.upperBound) }, set: { set(.number($0)) })
    return Group {
      if let step = descriptor.step {
        Slider(value: binding, in: range, step: step)
      } else {
        Slider(value: binding, in: range)
      }
    }
    .controlSize(.mini)
    .tint(isChanged ? .orange : .accentColor)
    .accessibilityLabel(descriptor.label)
    .accessibilityActions { resetAction }
    .accessibilityIdentifier("tuning-slider-\(descriptor.key)")
  }

  private func formatted(_ number: Double) -> String {
    if descriptor.swiftType == "Int" { return String(Int(number.rounded())) }
    let places = descriptor.step.map { step in
      step >= 1 ? 0 : min(3, Int((-log10(step)).rounded(.up)))
    } ?? 2
    return number.formatted(.number.precision(.fractionLength(places)))
  }
}

/// Chips that wrap onto another line rather than scroll.
private struct TuningChipFlow: Layout {
  var spacing: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let rows = rows(width: proposal.width ?? .infinity, subviews: subviews)
    let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
    return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    var y = bounds.minY
    for row in rows(width: bounds.width, subviews: subviews) {
      var x = bounds.minX
      for index in row.indices {
        let size = subviews[index].sizeThatFits(.unspecified)
        subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
        x += size.width + spacing
      }
      y += row.height + spacing
    }
  }

  private func rows(width: CGFloat, subviews: Subviews) -> [(indices: [Int], width: CGFloat, height: CGFloat)] {
    var rows: [(indices: [Int], width: CGFloat, height: CGFloat)] = []
    for index in subviews.indices {
      let size = subviews[index].sizeThatFits(.unspecified)
      if let last = rows.last, last.width + spacing + size.width <= width {
        rows[rows.count - 1].indices.append(index)
        rows[rows.count - 1].width += spacing + size.width
        rows[rows.count - 1].height = max(last.height, size.height)
      } else {
        rows.append(([index], size.width, size.height))
      }
    }
    return rows
  }
}
