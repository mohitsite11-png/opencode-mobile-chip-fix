import ComposableArchitecture
import SwiftUI
import UIKit

// MARK: - One Picker Morphing Liquid Glass Backdrop & Foreground Surface (t785)

/// Mounted right over `sessionContent` (above the transcript, below `composerArea`
/// and `OnePickerSurface`) so ONE Liquid Glass surface refracts the transcript
/// without ever blurring the composer's foreground controls or the picker's rows.
struct OnePickerGlassBackdropModifier: ViewModifier {
  var isEnabled: Bool
  let controller: OnePickerController

  func body(content: Content) -> some View {
    content.overlay(alignment: .topLeading) {
      if isEnabled {
        ComposerGeometryScope {
          OnePickerGlassBackdrop(controller: controller)
        }
      }
    }
  }
}

struct OnePickerGlassBackdrop: View {
  let controller: OnePickerController

  @Namespace private var glassNamespace
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  var body: some View {
    GeometryReader { proxy in
      let named = proxy.frame(in: .named(AttachmentMenuAnchors.space))
      ZStack(alignment: .topLeading) {
        if controller.isShown {
          continuousGlassBody(pose: controller.motion.pose, size: proxy.size, spaceOrigin: named.origin)
        }
      }
      .transaction { $0.disablesAnimations = true }
      .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
    }
    .ignoresSafeArea()
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  @ViewBuilder
  private func continuousGlassBody(
    pose: OnePickerSimulation.FramePose,
    size: CGSize,
    spaceOrigin: CGPoint
  ) -> some View {
    let blurRadius = reduceTransparency ? 0 : OnePickerTunables.backdropBlur.value
    let dimAmount = OnePickerTunables.backdropDim.value * (reduceTransparency ? 1.5 : 1)
    let rect = pose.rect.offsetBy(dx: -spaceOrigin.x, dy: -spaceOrigin.y)
    let shape = UnevenRoundedRectangle(
      topLeadingRadius: pose.topRadius,
      bottomLeadingRadius: pose.bottomRadius,
      bottomTrailingRadius: pose.bottomRadius,
      topTrailingRadius: pose.topRadius,
      style: .continuous
    )

    if dimAmount > 0 || blurRadius > 0 {
      ComposerMorphBackdrop(
        progress: CGFloat(pose.backdropStrength),
        shown: controller.isShown,
        sheetTop: rect.minY,
        size: size,
        blur: blurRadius,
        dim: dimAmount
      )
    }

    GlassEffectContainer(spacing: 0) {
      shape
        .fill(.clear)
        .frame(width: rect.width, height: rect.height)
        .openCodeGlass(in: shape)
        .glassEffectID("one-picker-surface", in: glassNamespace)
    }
    .frame(width: rect.width, height: rect.height)
    #if DEBUG
    .background {
      OnePickerGlassProbe(controller: controller)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    #endif
    .opacity(pose.glassOpacity)
    .offset(x: rect.minX, y: rect.minY)
  }
}

/// Foreground content & touch surface of One Picker (drawn above `composerArea`,
/// over `OnePickerGlassBackdrop`'s single Liquid Glass shape):
/// - No top header: only a 36×5 pt drag handle to expand or dismiss
/// - Favorites + Recent up top, followed by server providers
/// - Native `UIButton` + `UIMenu` (`showsMenuAsPrimaryAction = true`) per adjustable row
/// - Bottom search bar right under the thumb, riding the keyboard with zero jump
struct OnePickerSurface: View {
  @Bindable var store: StoreOf<SessionFeature>
  let controller: OnePickerController
  var ceiling: CGFloat
  var liveComposer: CGRect
  var transcriptVisualOffset: (() -> CGFloat?)? = nil
  var onHideKeyboard: () -> Void = {}
  var onDismiss: () -> Void
  var onPickModelAndClose: (_ model: OpenCodeModel, _ level: String?) -> Void
  @State private var callbacks = OnePickerPanelCallbacks()

  var body: some View {
    GeometryReader { proxy in
      let named = proxy.frame(in: .named(AttachmentMenuAnchors.space))
      let global = proxy.frame(in: .global)
      ZStack(alignment: .topLeading) {
        WindowSpaceProbe { probeView, _, window in
          controller.latestViewportInSpace = named
          #if DEBUG
          controller.transcriptVisualOffset = transcriptVisualOffset
          #endif
          controller.noteWindowSpace(probeView: probeView, window: window, frameInGlobal: global, frameInNamed: named)
        }
        .frame(width: 1, height: 1)
        .allowsHitTesting(false)
        .accessibilityHidden(true)

        OnePickerCatalogPrewarm(store: store, controller: controller)
          .allowsHitTesting(false)
          .accessibilityHidden(true)

        if controller.isShown {
          Color.clear
            .contentShape(.rect)
            .onTapGesture {
              if controller.isOpen { onDismiss() }
            }
            .allowsHitTesting(controller.isOpen)
            .excludedFromDrawerPan(isEnabled: controller.isOpen)
            .accessibilityHidden(true)

          let callbacks = callbacks.with(
            onHideKeyboard: onHideKeyboard,
            onDismiss: onDismiss,
            onPickModelAndClose: onPickModelAndClose
          )
          // Built here, not in the placement's per-frame body, so a morph
          // frame passes the same panel through instead of a new one to compare.
          OnePickerPanelPlacement(
            controller: controller,
            motion: controller.motion,
            spaceOrigin: named.origin
          ) {
            OnePickerPanelContent(
              store: store,
              controller: controller,
              isSheetFallback: false,
              onHideKeyboard: { callbacks.onHideKeyboard() },
              onDismiss: { callbacks.onDismiss() },
              onPickModelAndClose: { callbacks.onPickModelAndClose($0, $1) }
            )
            .equatable()
          }
        }
      }
      .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
      .onChange(of: named, initial: true) { _, nextNamed in
        controller.latestViewportInSpace = nextNamed
        controller.syncViewport(nextNamed, ceiling: ceiling, liveComposer: liveComposer)
      }
      .onChange(of: liveComposer, initial: true) { _, nextComposer in
        if !controller.searchFocused, nextComposer.width > 0,
           nextComposer.maxY > controller.latestViewportInSpace.maxY - 140 {
          controller.restingBottomComposer = nextComposer
        }
      }
    }
    .ignoresSafeArea()
    #if DEBUG
    .overlay(alignment: .topLeading) {
      HStack(spacing: 0) {
        ComposerMorphTraceProbe(name: "model-sheet", generation: controller.traceGeneration, spam: nil)
        if ComposerMorphTrace.isEnabled {
          OnePickerIntegrityReadout(monitor: controller.integrityMonitor)
        }
      }
    }
    #endif
  }
}

#if DEBUG
/// The integrity monitor's live summary for `-lab-glass-trace` UI tests. It
/// changes every sampled frame, so only this leaf observes it.
private struct OnePickerIntegrityReadout: View {
  let monitor: OnePickerIntegrityMonitor

  var body: some View {
    Color.clear
      .frame(width: 1, height: 1)
      .accessibilityElement()
      .accessibilityIdentifier("one-picker-integrity-probe")
      .accessibilityValue(monitor.summaryValue)
  }
}
#endif

/// The panel's per-frame frame, clip, reveal and hit gating: with
/// `OnePickerPanelMorphReader`, the only part of `OnePickerSurface` that
/// observes `OnePickerMotion`.
private struct OnePickerPanelPlacement<Content: View>: View {
  let controller: OnePickerController
  let motion: OnePickerMotion
  var spaceOrigin: CGPoint
  @ViewBuilder var content: Content

  var body: some View {
    let pose = motion.pose
    let rect = pose.rect.offsetBy(dx: -spaceOrigin.x, dy: -spaceOrigin.y)
    let shape = UnevenRoundedRectangle(
      topLeadingRadius: pose.topRadius,
      bottomLeadingRadius: pose.bottomRadius,
      bottomTrailingRadius: pose.bottomRadius,
      topTrailingRadius: pose.topRadius,
      style: .continuous
    )
    let layoutWidth = max(pose.layoutSize.width, 200)
    let layoutHeight = OnePickerPanelMorph.layoutHeight(pose, controller: controller)
    let scaleX = rect.width / max(layoutWidth, 1)
    let liveComp = controller.liveComposerPresentationRectInSpace()
    let visiblePanelHeight: CGFloat = if pose.composerOpacity > 0.005 {
      if let liveComp {
        min(pose.contentClipHeight, max(0, liveComp.minY - 8 - pose.rect.minY))
      } else {
        pose.contentClipHeight
      }
    } else {
      min(rect.height, pose.contentClipHeight)
    }
    let liveRoomGate = OnePickerSimulation.smoothstep(min(max((visiblePanelHeight - 22) / 14, 0), 1))
    let panelReveal = pose.composerOpacity > 0.005 ? min(pose.contentReveal, liveRoomGate) : pose.contentReveal

    // The content takes no pose values (it reads them in its own leaf), so
    // its body (catalog, footer) doesn't run every frame of the morph.
    return content
    .frame(width: layoutWidth, height: rect.height, alignment: .top)
    .scaleEffect(x: scaleX, y: 1, anchor: .center)
    .frame(width: rect.width, height: visiblePanelHeight, alignment: .top)
    .clipped()
    .frame(width: rect.width, height: rect.height, alignment: .top)
    .opacity(panelReveal <= 0.01 ? 0 : Double(panelReveal)) // tap-target: ok gated by allowsHitTesting and accessibilityHidden below
    .mask { shape }
    .allowsHitTesting(controller.isOpen && pose.contentReveal > 0.4)
    .accessibilityHidden(!controller.isOpen)
    .offset(x: rect.minX, y: rect.minY)
    .excludedFromDrawerPan(isEnabled: controller.isShown)
  }
}

/// What the panel's interior takes from the morph each frame: the list's
/// fixed layout height, the room kept for the composer's controls while they
/// fade, and the search bar's reveal. The sheet fallback has no morph.
struct OnePickerPanelMorph: Equatable {
  var fixedListLayoutHeight: CGFloat?
  var composerControlsClearance: CGFloat
  var searchBarReveal: CGFloat

  static let still = OnePickerPanelMorph(fixedListLayoutHeight: nil, composerControlsClearance: 0, searchBarReveal: 1)

  static func layoutHeight(_ pose: OnePickerSimulation.FramePose, controller: OnePickerController) -> CGFloat {
    let baseHeight = max(pose.layoutSize.height, 220)
    guard controller.isDragging else { return baseHeight }
    return max(baseHeight, pose.rect.height)
  }

  @MainActor
  init(_ pose: OnePickerSimulation.FramePose, controller: OnePickerController) {
    let liveCompH = controller.liveComposerPresentationRectInSpace()?.height ?? 88
    let sourceHeight = max(96, max(liveCompH, controller.simulation.metrics.sourceRect.height) + 16)
    self.init(
      fixedListLayoutHeight: max(Self.layoutHeight(pose, controller: controller) - 84, 120),
      composerControlsClearance: 60 + max(0, sourceHeight - 60) * min(1, CGFloat(pose.composerOpacity) * 4.5),
      searchBarReveal: pose.searchBarReveal
    )
  }

  init(fixedListLayoutHeight: CGFloat?, composerControlsClearance: CGFloat, searchBarReveal: CGFloat) {
    self.fixedListLayoutHeight = fixedListLayoutHeight
    self.composerControlsClearance = composerControlsClearance
    self.searchBarReveal = searchBarReveal
  }
}

/// Reads the pose for the panel's interior in a leaf of its own, so only this
/// and what it draws re-run per frame, never `OnePickerPanelContent`'s body.
private struct OnePickerPanelMorphReader<Content: View>: View {
  let controller: OnePickerController
  let followsMorph: Bool
  @ViewBuilder let content: (OnePickerPanelMorph) -> Content

  var body: some View {
    content(followsMorph ? OnePickerPanelMorph(controller.motion.pose, controller: controller) : .still)
  }
}

// MARK: - Sheet Fallback Host (When Composer Is Covered by a Call or Request)

struct OnePickerSheetHost: View {
  @Bindable var store: StoreOf<SessionFeature>
  @State private var fallbackController = OnePickerController()

  var body: some View {
    OnePickerPanelContent(
      store: store,
      controller: fallbackController,
      isSheetFallback: true,
      onDismiss: { store.activePicker = nil },
      onPickModelAndClose: { model, level in
        store.send(.modelPickedWithLevel(model, level))
      }
    )
    .onAppear {
      fallbackController.open(
        sourceRect: CGRect(x: 0, y: 400, width: 390, height: 56),
        viewport: CGRect(x: 0, y: 0, width: 390, height: 844),
        ceiling: 80,
        recentModelIDs: store.recentModelIDs,
        hadKeyboard: false,
        initialDetent: .medium,
        reduceMotion: true,
        onLaunch: {},
        onOpened: {}
      )
    }
    .onDisappear {
      fallbackController.reset()
      store.send(.modelListClosed)
    }
    .modifier(SheetGlassBackground())
    .presentationDragIndicator(.hidden)
  }
}

// MARK: - Shared Panel Interior (Grabber + List + Bottom Search)

/// Holds the last catalog the panel built and the inputs it came from. Kept
/// by `OnePickerController`, so it outlives the panel: the next open reuses
/// it, or the copy `OnePickerCatalogPrewarm` built while the list was shut,
/// instead of building it on the opening's first frame. A class, so filling
/// it never invalidates a view.
@MainActor
final class OnePickerCatalogCache {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  struct Key: Equatable {
    var modelsRevision: Int
    var visibility: ModelVisibility?
    var showsHiddenModels: Bool
    var favorites: Set<String>
    var recents: [String]
    var currentModelID: String?
    var currentLevel: String?
    var modelVariants: [String: String]
    var filter: String
    var recentLimit: Int
    var showsAllModels: Bool
    var frozen: [ModelPickerSection]?
    var rowHeight: CGFloat
    var levelAlpha: CGFloat
    var rowShowsArc: Bool

    /// The catalog's inputs as they are now, listing `recents` as the
    /// picker's recent rows and `frozen` (closing) in place of the sections.
    init(store: StoreOf<SessionFeature>, recents: [String], frozen: [ModelPickerSection]?) {
      modelsRevision = store.modelsRevision
      visibility = store.modelVisibility
      showsHiddenModels = store.showsAllModels
      favorites = store.favoriteModelIDs
      self.recents = recents
      currentModelID = store.currentModelInfo?.id
      currentLevel = store.currentLevel
      modelVariants = store.modelVariants
      filter = store.modelFilter
      recentLimit = Int(OnePickerTunables.recents.value.rounded())
      showsAllModels = OnePickerTunables.showsAllModels.value
      self.frozen = frozen
      rowHeight = OnePickerTunables.rowHeight.value
      levelAlpha = OnePickerTunables.levelAlpha.value
      rowShowsArc = OnePickerTunables.rowShowsArc.value
    }

    /// The same inputs, except for the frozen sections.
    fileprivate func matches(ignoringFrozen other: Key) -> Bool {
      var other = other
      other.frozen = frozen
      return other == self
    }
  }

  struct Catalog {
    var sections: [ModelPickerSection]
    var snapshots: [OnePickerSectionSnapshot]
  }

  private var key: Key?
  private var value: Catalog?

  /// The sections last built, as the panel shows them: what a close freezes.
  var shownSections: [ModelPickerSection]? { value?.sections }

  func catalog(for next: Key, build: () -> Catalog) -> Catalog {
    if let value, let key {
      if key == next { return value }
      // Freezing the sections already on screen (a close) changes nothing
      // the rows show: the catalog and its snapshots stay as they are.
      if let frozen = next.frozen, key.matches(ignoringFrozen: next), frozen == value.sections {
        self.key = next
        return value
      }
    }
    #if DEBUG
    if OnePickerPerfProbe.isEnabled { OnePickerPerfProbe.lastCatalogMiss = Self.missReason(from: key, to: next) }
    #endif
    let built = build()
    key = next
    value = built
    return built
  }

  #if DEBUG
  /// Which inputs changed since the last build, for perf tests' messages.
  private static func missReason(from old: Key?, to new: Key) -> String {
    guard let old else { return "nothing built yet" }
    let before = Dictionary(uniqueKeysWithValues: Mirror(reflecting: old).children.map { ($0.label ?? "", String(describing: $0.value)) })
    return Mirror(reflecting: new).children.compactMap { child in
      let label = child.label ?? ""
      return before[label] == String(describing: child.value) ? nil : label
    }.joined(separator: ", ")
  }
  #endif

  /// The catalog and its row snapshots for `key`, from the store's models.
  static func build(_ key: Key, store: StoreOf<SessionFeature>) -> Catalog {
    let sections = key.frozen ?? {
      #if DEBUG
      OnePickerPerfProbe.count(&OnePickerPerfProbe.catalogBuilds)
      #endif
      return OnePickerCatalog.sections(
        models: store.pickerModels,
        favorites: key.favorites,
        recents: key.recents,
        currentModelID: key.currentModelID,
        filter: key.filter,
        recentLimit: key.recentLimit,
        showsAllModels: key.showsAllModels
      )
    }()
    return Catalog(sections: sections, snapshots: snapshots(of: sections, key: key, store: store))
  }

  private static func snapshots(
    of sections: [ModelPickerSection],
    key: Key,
    store: StoreOf<SessionFeature>
  ) -> [OnePickerSectionSnapshot] {
    let currentID = key.currentModelID
    let favorites = key.favorites
    let query = key.filter
    var highlightedCurrentYet = false

    return sections.map { section in
      let mixesProviders = switch section.kind {
      case .favorites, .recent, .allModels, .searchResults: true
      case .provider: false
      }
      let prefix = switch section.kind {
      case .favorites: "model-favorite"
      case .recent: "model-recent"
      default: "model-row"
      }
      let sectionDuplicateShortNames: Set<String> = {
        var counts: [String: Int] = [:]
        for m in section.models { counts[m.shortName, default: 0] += 1 }
        return Set(counts.filter { $0.value > 1 }.map(\.key))
      }()

      let rows = section.models.map { model -> OnePickerRowItem in
        let scale = ModelLevelScale(variants: model.variants)
        let parsed = OnePickerCatalog.parsedSearchLevel(query: query, for: model)
        let shown = parsed.matched ? parsed.level : store.rememberedLevel(for: model)
        let providerTitle = ModelProviderGroup.title(for: model.providerID)
        let needsSubtitle = mixesProviders || sectionDuplicateShortNames.contains(model.shortName)
        let isPrimaryCurrent: Bool = if model.id == currentID, !highlightedCurrentYet {
          { highlightedCurrentYet = true; return true }()
        } else {
          false
        }
        return OnePickerRowItem(
          sectionID: section.id,
          idPrefix: prefix,
          model: model,
          shortName: model.shortName,
          providerTitle: providerTitle,
          providerSubtitle: needsSubtitle ? (mixesProviders ? providerTitle : model.modelID) : nil,
          isCurrent: isPrimaryCurrent,
          isFavorite: favorites.contains(model.id),
          inFavoritesSection: section.kind == .favorites,
          isAdjustable: scale.isAdjustable,
          shownLevel: shown,
          levelLabel: ModelLevelScale.label(shown),
          hasParsedSearchLevel: parsed.matched,
          showsArc: key.rowShowsArc,
          rowHeight: key.rowHeight,
          levelAlpha: key.levelAlpha
        )
      }
      return OnePickerSectionSnapshot(id: section.id, title: section.title, rows: rows)
    }
  }
}

/// Builds the next opening's catalog while the list is shut, a moment after
/// the models, favorites, visibility or current model settle, so opening
/// finds it in `OnePickerController.catalogCache` instead of building it on
/// its first frame. A leaf of its own: only it observes those inputs here.
struct OnePickerCatalogPrewarm: View {
  let store: StoreOf<SessionFeature>
  let controller: OnePickerController
  @State private var pending = OnePickerPrewarmSchedule()

  var body: some View {
    let key = controller.isShown ? nil : OnePickerCatalogCache.Key(store: store, recents: store.recentModelIDs, frozen: nil)
    Color.clear
      .frame(width: 0, height: 0)
      .onChange(of: key, initial: true) { _, key in
        guard let key else { return pending.cancel() }
        // Off the frames of whatever changed it (a pick's close, the keyboard).
        pending.schedule(after: 0.5) { [store, controller] in
          guard !controller.isShown else { return }
          _ = controller.catalogCache.catalog(for: key) { OnePickerCatalogCache.build(key, store: store) }
        }
      }
      .onDisappear { pending.cancel() }
  }
}

/// The prewarm's one pending build: a newer change replaces it. A run loop
/// timer, so it also fires while a test spins the main run loop.
@MainActor
final class OnePickerPrewarmSchedule {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private var timer: Timer?

  func schedule(after seconds: TimeInterval, _ build: @escaping @MainActor () -> Void) {
    timer?.invalidate()
    let timer = Timer(timeInterval: seconds, repeats: false) { _ in MainActor.assumeIsolated { build() } }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  func cancel() {
    timer?.invalidate()
    timer = nil
  }
}

/// The panel's callbacks in one reference `OnePickerSurface` keeps in
/// `@State` and refreshes on every redraw, so an `.equatable()`-skipped panel
/// still calls the latest `SessionView` closures.
@MainActor
final class OnePickerPanelCallbacks {
  var onHideKeyboard: () -> Void = {}
  var onDismiss: () -> Void = {}
  var onPickModelAndClose: (_ model: OpenCodeModel, _ level: String?) -> Void = { _, _ in }

  func with(
    onHideKeyboard: @escaping () -> Void,
    onDismiss: @escaping () -> Void,
    onPickModelAndClose: @escaping (_ model: OpenCodeModel, _ level: String?) -> Void
  ) -> Self {
    self.onHideKeyboard = onHideKeyboard
    self.onDismiss = onDismiss
    self.onPickModelAndClose = onPickModelAndClose
    return self
  }
}

struct OnePickerPanelContent: View, Equatable {
  @Bindable var store: StoreOf<SessionFeature>
  let controller: OnePickerController
  var isSheetFallback: Bool
  var onHideKeyboard: () -> Void
  var onDismiss: () -> Void
  var onPickModelAndClose: (_ model: OpenCodeModel, _ level: String?) -> Void
  private let storeID: ObjectIdentifier

  init(
    store: StoreOf<SessionFeature>,
    controller: OnePickerController,
    isSheetFallback: Bool,
    onHideKeyboard: @escaping () -> Void = {},
    onDismiss: @escaping () -> Void,
    onPickModelAndClose: @escaping (_ model: OpenCodeModel, _ level: String?) -> Void
  ) {
    self.store = store
    self.controller = controller
    self.isSheetFallback = isSheetFallback
    self.onHideKeyboard = onHideKeyboard
    self.onDismiss = onDismiss
    self.onPickModelAndClose = onPickModelAndClose
    storeID = ObjectIdentifier(store)
  }

  /// Leaves the callbacks out: iOS 26's SwiftUI found them changed on each
  /// redraw, so this body re-ran every frame of the morph (iOS 27 didn't).
  /// What the body shows is observed, and the surface's callbacks forward
  /// through `OnePickerPanelCallbacks`.
  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.storeID == rhs.storeID
      && lhs.controller === rhs.controller
      && lhs.isSheetFallback == rhs.isSheetFallback
  }

  @FocusState private var searchFieldFocused: Bool
  @State private var scrollEdges = OnePickerScrollEdges()
  @State private var grabberDragActive = false
  @GestureState private var grabberGestureLive = false
  @GestureState private var searchGestureLive = false
  @State private var listActions = OnePickerListActions()

  /// The catalog and its row snapshots, rebuilt only when one of their inputs
  /// changes (the panel itself redraws every frame of the morph).
  private var catalog: OnePickerCatalogCache.Catalog {
    let frozen = !controller.isOpen && !isSheetFallback ? controller.frozenSections : nil
    let key = OnePickerCatalogCache.Key(store: store, recents: controller.recentsAtOpen, frozen: frozen)
    return controller.catalogCache.catalog(for: key) { OnePickerCatalogCache.build(key, store: store) }
  }

  var body: some View {
    #if DEBUG
    let _ = OnePickerPerfProbe.count(&OnePickerPerfProbe.panelEvaluations)
    #endif
    let catalog = catalog
    let sections = catalog.sections
    let snapshots = catalog.snapshots
    let edgeFade = OnePickerTunables.edgeFade.value
    let isSearching = !store.modelFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let hiddenModelCount = store.hiddenModelCount
    let footer: OnePickerListView.OnePickerFooterSnapshot? = hiddenModelCount > 0
      ? .init(hiddenCount: hiddenModelCount, showsAll: store.showsAllModels)
      : nil
    let showsSpinner = store.isLoadingModels && store.models.isEmpty
    let showsEmptyState = sections.isEmpty && !store.isLoadingModels && hiddenModelCount == 0

    // Built once per body, outside the morph's per-frame closure, which
    // only sizes it.
    let list = OnePickerListView(
      sections: snapshots,
      openGeneration: controller.openGeneration,
      isSearching: isSearching,
      scrollDisabled: false,
      bottomFooterRow: footer,
      actions: listActions.with(
        onPickModel: { item in
          controller.frozenSections = sections
          onPickModelAndClose(item.model, item.shownLevel)
        },
        onPickLevel: { model, nextLevel in
          store.send(.modelRowLevelChanged(model, nextLevel))
        },
        onToggleFavorite: { model in
          store.send(.toggleFavoriteModel(model))
        },
        onToggleShowAllModels: {
          store.send(.showAllModelsToggled)
        },
        onBeginSheetDrag: {
          if !isSheetFallback { controller.beginDrag() }
        },
        onUpdateSheetDrag: { dy in
          if !isSheetFallback { controller.updateDrag(translationY: dy) }
        },
        onEndSheetDrag: { dy, vy in
          guard !isSheetFallback else { return }
          finishInteractiveDrag(dy: dy, vy: vy)
        },
        onEdgesChanged: { edges in
          scrollEdges = edges
        }
      )
    )
    .equatable()

    OnePickerPanelMorphReader(controller: controller, followsMorph: !isSheetFallback) { morph in
      GeometryReader { panelProxy in
        let currentHeight = panelProxy.size.height
        let bottomReserved = max(60, morph.composerControlsClearance)
        let windowListHeight = max(0, currentHeight - 24 - bottomReserved)
        let layoutListHeight = morph.fixedListLayoutHeight ?? max(windowListHeight, 120)
        let morphCurtainActive = morph.fixedListLayoutHeight != nil && windowListHeight + 2 < layoutListHeight

        VStack(spacing: 0) {
          grabberHeader

          ZStack(alignment: .top) {
            if showsSpinner {
              ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
              list
                .frame(width: panelProxy.size.width, height: layoutListHeight)

              if showsEmptyState {
                ModelListEmptyState(store: store, includesLoadError: true)
                  .frame(width: panelProxy.size.width, height: windowListHeight)
              }
            }
          }
          .frame(width: panelProxy.size.width, height: windowListHeight, alignment: .top)
          .clipped()
          .mask {
            VStack(spacing: 0) {
              if scrollEdges.topOverflow, edgeFade > 0 {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                  .frame(height: min(edgeFade, windowListHeight / 2))
              }
              Color.black
              if (scrollEdges.bottomOverflow || morphCurtainActive), edgeFade > 0 {
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                  .frame(height: min(edgeFade, windowListHeight / 2))
              }
            }
          }

          Spacer(minLength: 0)

          bottomSearchBar(sections: sections)
            .opacity(morph.searchBarReveal <= 0.01 ? 0 : Double(morph.searchBarReveal)) // tap-target: ok gated by allowsHitTesting and accessibilityHidden below
            .allowsHitTesting(morph.searchBarReveal > 0.5)
            .accessibilityHidden(morph.searchBarReveal <= 0.5)
        }
        .frame(width: panelProxy.size.width, height: currentHeight, alignment: .top)
      }
    }
    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    .accessibilityElement(children: .contain)
    .accessibilityAddTraits(UIAccessibility.isVoiceOverRunning ? .isModal : [])
    .accessibilityAction(.escape) { onDismiss() }
    .accessibilityIdentifier("model-list")
    .haptic(.threshold, trigger: controller.thresholdHapticCount) { old, new in new > old }
    .onChange(of: searchFieldFocused) { _, focused in
      controller.searchFocused = focused
    }
    .onChange(of: controller.isOpen) { _, open in
      if !open, searchFieldFocused, !controller.handedKeyboardToComposer {
        searchFieldFocused = false
      }
    }
    .onChange(of: grabberGestureLive || searchGestureLive) { _, live in
      // A cancelled drag resets its gesture state without calling `onEnded`:
      // settle it at its detent so the display link comes to rest.
      guard !live, grabberDragActive else { return }
      grabberDragActive = false
      if !isSheetFallback { controller.cancelDrag() }
    }
  }

  // MARK: - Top Drag Handle (No Header Title or Cancel/Done Buttons)

  private var grabberHeader: some View {
    ZStack {
      Capsule()
        .fill(.tertiary)
        .frame(width: 36, height: 5)
        .padding(.top, 3)
    }
    .frame(maxWidth: .infinity)
    .frame(height: 24)
    .contentShape(.rect)
    .gesture(grabberDragGesture)
    .onTapGesture {
      if !isSheetFallback { controller.toggleDetent() }
    }
    .accessibilityElement()
    .accessibilityLabel("Sheet Grabber")
    .accessibilityValue(controller.detent.accessibilityValue)
    .accessibilityAddTraits(.isButton)
    .accessibilityHint(controller.detent == .large ? "Makes the picker compact" : "Expands the picker")
    .accessibilityAction {
      if !isSheetFallback { controller.toggleDetent() }
    }
    .accessibilityAdjustableAction { direction in
      if !isSheetFallback {
        controller.chooseDetent(controller.detent.adjusted(direction))
      }
    }
    .accessibilityIdentifier("model-list-grabber")
  }

  private var grabberDragGesture: some Gesture {
    DragGesture(minimumDistance: 4, coordinateSpace: .global)
      .updating($grabberGestureLive) { _, live, _ in live = true }
      .onChanged { value in
        guard !isSheetFallback else { return }
        if !grabberDragActive {
          grabberDragActive = true
          controller.beginDrag()
        }
        controller.updateDrag(translationY: value.translation.height)
      }
      .onEnded { value in
        guard !isSheetFallback, grabberDragActive else { return }
        grabberDragActive = false
        finishInteractiveDrag(dy: value.translation.height, vy: value.velocity.height)
      }
  }

  private func finishInteractiveDrag(dy: CGFloat, vy: CGFloat) {
    let dest = controller.restoresComposerFocus ? controller.openedFromComposer : controller.restingBottomComposer
    controller.endDrag(
      translationY: dy,
      velocityY: vy,
      destinationRect: dest == .zero ? controller.openedFromComposer : dest,
      keepsKeyboard: controller.restoresComposerFocus && controller.searchFocused
    ) { _ in
      onDismiss()
    }
  }

  // MARK: - Thumb-Reach Bottom Search Bar (Aligned on 12 / 22 / 54 Spines)

  private func bottomSearchBar(sections: [ModelPickerSection]) -> some View {
    let showsHideKeyboard = searchFieldFocused
    return HStack(spacing: 12) {
      Image(systemName: "magnifyingglass")
        .font(.body)
        .foregroundStyle(.secondary)
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)

      TextField("Search Models", text: $store.modelFilter)
        .focused($searchFieldFocused)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled(true)
        .submitLabel(.return)
        .onSubmit {
          if let resolved = ModelSearch.resolvePick(
            store.pickerModels,
            query: store.modelFilter,
            favorites: store.favoriteModelIDs,
            recents: controller.recentsAtOpen
          ) {
            let level = resolved.hasExplicitLevel ? resolved.variant : store.rememberedLevel(for: resolved.model)
            controller.frozenSections = sections
            onPickModelAndClose(resolved.model, level)
          }
        }
        .accessibilityIdentifier("model-search")

      if !store.modelFilter.isEmpty {
        Button {
          store.modelFilter = ""
        } label: {
          Image(systemName: "xmark.circle.fill")
            .foregroundStyle(.tertiary)
            .openCodeTapTarget()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear search")
        .accessibilityIdentifier("model-search-clear")
      } else if showsHideKeyboard {
        Button {
          searchFieldFocused = false
          controller.dismissDockedKeyboardTracking(rideDuration: Motion.keyboard.curve().duration)
        } label: {
          Image(systemName: "keyboard.chevron.compact.down")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .openCodeTapTarget()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Hide keyboard")
        .accessibilityIdentifier("model-search-hide-keyboard")
      }
    }
    .font(.body)
    .padding(.leading, 10)
    .padding(.trailing, store.modelFilter.isEmpty && !showsHideKeyboard ? 14 : 2)
    .frame(height: 44)
    .background(Color(.tertiarySystemFill), in: .capsule)
    .padding(.horizontal, 12)
    .padding(.top, 6)
    .padding(.bottom, 10)
    .frame(height: 60)
    .gesture(
      DragGesture(minimumDistance: 10, coordinateSpace: .global)
        .updating($searchGestureLive) { _, live, _ in live = true }
        .onChanged { value in
          guard !isSheetFallback else { return }
          if searchFieldFocused {
            if value.translation.height > 24 {
              searchFieldFocused = false
              controller.dismissDockedKeyboardTracking(rideDuration: Motion.keyboard.curve().duration)
            }
            return
          }
          if !grabberDragActive, value.translation.height > 4 {
            grabberDragActive = true
            controller.beginDrag()
          }
          if grabberDragActive {
            controller.updateDrag(translationY: value.translation.height)
          }
        }
        .onEnded { value in
          guard !isSheetFallback, grabberDragActive else { return }
          grabberDragActive = false
          finishInteractiveDrag(dy: value.translation.height, vy: value.velocity.height)
        }
    )
  }
}

private struct WindowSpaceProbe: UIViewRepresentable {
  var onWindow: (UIView, UIView?, UIWindow?) -> Void

  func makeUIView(context: Context) -> ProbeView {
    let view = ProbeView()
    view.onWindow = onWindow
    return view
  }

  func updateUIView(_ uiView: ProbeView, context: Context) {
    uiView.onWindow = onWindow
    uiView.report()
  }

  static func dismantleUIView(_ uiView: ProbeView, coordinator: ()) {
    uiView.detachMarker()
  }

  final class ProbeView: UIView {
    var onWindow: ((UIView, UIView?, UIWindow?) -> Void)?
    private var keyboardMarker: UIView?

    override func didMoveToWindow() {
      super.didMoveToWindow()
      detachMarker()
      if let window, let owner = window.rootViewController?.view {
        let marker = UIView()
        marker.isUserInteractionEnabled = false
        marker.accessibilityElementsHidden = true
        marker.translatesAutoresizingMaskIntoConstraints = false
        window.addSubview(marker)
        NSLayoutConstraint.activate([
          marker.leadingAnchor.constraint(equalTo: owner.leadingAnchor),
          marker.topAnchor.constraint(equalTo: owner.keyboardLayoutGuide.topAnchor),
          marker.widthAnchor.constraint(equalToConstant: 1),
          marker.heightAnchor.constraint(equalToConstant: 1),
        ])
        keyboardMarker = marker
      }
      report()
    }

    func detachMarker() {
      keyboardMarker?.removeFromSuperview()
      keyboardMarker = nil
    }

    func report() {
      onWindow?(self, keyboardMarker, window)
    }
  }
}

/// Fades the composer with the morph. Its own observation scope, so the 120 Hz
/// pose redraws only this modifier, never the composer or `SessionView`.
struct OnePickerComposerFade: ViewModifier {
  let motion: OnePickerMotion?

  func body(content: Content) -> some View {
    content.opacity(motion?.pose.composerOpacity ?? 1) // tap-target: ok modal scrim in OnePickerSurface intercepts touches; the composer hides from VoiceOver while open
  }
}

/// Zero-cost presentation-layer probe placed in `.background` of `composerCapsule`
/// so `OnePickerController` tracks UIKit's out-of-process keyboard animation at
/// 0.0 pt lag on every display-link tick.
struct OnePickerComposerProbe: UIViewRepresentable {
  let controller: OnePickerController

  func makeUIView(context: Context) -> UIView {
    let view = UIView()
    view.backgroundColor = .clear
    view.isUserInteractionEnabled = false
    controller.composerProbeView = view
    return view
  }

  func updateUIView(_ uiView: UIView, context: Context) {
    if controller.composerProbeView !== uiView {
      controller.composerProbeView = uiView
    }
  }
}

#if DEBUG
struct OnePickerGlassProbe: UIViewRepresentable {
  let controller: OnePickerController

  func makeUIView(context: Context) -> UIView {
    let view = UIView()
    view.backgroundColor = .clear
    view.isUserInteractionEnabled = false
    controller.glassProbeView = view
    return view
  }

  func updateUIView(_ uiView: UIView, context: Context) {
    if controller.glassProbeView !== uiView {
      controller.glassProbeView = uiView
    }
  }
}

struct OnePickerChipProbe: UIViewRepresentable {
  let controller: OnePickerController

  func makeUIView(context: Context) -> UIView {
    let view = UIView()
    view.backgroundColor = .clear
    view.isUserInteractionEnabled = false
    controller.chipProbeView = view
    return view
  }

  func updateUIView(_ uiView: UIView, context: Context) {
    if controller.chipProbeView !== uiView {
      controller.chipProbeView = uiView
    }
  }
}
#endif
