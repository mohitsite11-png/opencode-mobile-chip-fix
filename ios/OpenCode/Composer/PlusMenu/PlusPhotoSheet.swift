import ComposableArchitecture
import PhotosUI
import SwiftUI

/// The newest photos for the New Plus Menu (OC-354), shared by the photo
/// sheet and the recent strip a hold on + shows, and the photos picked in
/// the sheet, in tap order.
@MainActor @Observable
final class PlusPhotoLibrary {
  struct ThumbnailCacheKey: Hashable, Sendable {
    let id: String
    let pixelSide: Int
    let modified: Date?
  }

  private(set) var access: PhotoLibraryAccess = .notDetermined
  private(set) var photos: [LibraryPhoto] = []
  /// Picked in the sheet, in tap order; attached with Add.
  private(set) var picks: [String] = []
  /// The picks shown while the sheet folds away after Add or Back, so the Add
  /// pill and the order badges stay as they were and dissolve with the sheet
  /// instead of changing on the tap (Kit: “Back sort of has some weird shifting”).
  private var closingPicks: [String]?

  /// What the sheet shows: its picks, or the last set while it folds away.
  var shownPicks: [String] { closingPicks ?? picks }
  var shownPickCount: Int { shownPicks.count }
  /// Top visible photo ID when the user scrolled the library, so reopening the
  /// sheet in the same session returns to the same place.
  var savedScrollPhotoID: String?

  static let gridLimit = 300
  static let maxCachedThumbnails = 72
  static let gridThumbnailSide: CGFloat = 140

  @ObservationIgnored @Dependency(\.photoLibrary) private var dependencyClient
  @ObservationIgnored private var clientOverride: PhotoLibraryClient?
  private var client: PhotoLibraryClient { clientOverride ?? dependencyClient }
  @ObservationIgnored @Dependency(\.openURL) private var openURL
  @ObservationIgnored @Dependency(\.haptics) private var haptics
  @ObservationIgnored nonisolated(unsafe) private var watch: Task<Void, Never>?
  @ObservationIgnored nonisolated(unsafe) private var warmupTask: Task<Void, Never>?
  @ObservationIgnored nonisolated(unsafe) private var primeTask: Task<Void, Never>?
  @ObservationIgnored nonisolated(unsafe) private var memoryObserver: NSObjectProtocol?
  @ObservationIgnored private var generation: UInt64 = 0
  @ObservationIgnored private var contentGeneration: UInt64 = 0
  @ObservationIgnored private var reloadGeneration: UInt64 = 0
  private var photosByID: [String: LibraryPhoto] = [:]
  @ObservationIgnored private var thumbnails: [ThumbnailCacheKey: UIImage] = [:]
  @ObservationIgnored private var thumbnailOrder: [ThumbnailCacheKey] = []

  var canRead: Bool { access.canRead }

  init() {}

  // swiftlang/swift#88036; see ConnectionMonitor. Everything it touches is
  // nonisolated(unsafe).
  nonisolated deinit {
    watch?.cancel()
    warmupTask?.cancel()
    primeTask?.cancel()
    if let memoryObserver {
      NotificationCenter.default.removeObserver(memoryObserver)
    }
  }

  private func installMemoryObserverIfNeeded() {
    guard memoryObserver == nil else { return }
    memoryObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.didReceiveMemoryWarningNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.purgeCache()
      }
    }
  }

  static var defaultDisplayScale: CGFloat {
    let sceneScale = UIApplication.shared.connectedScenes
      .compactMap { ($0 as? UIWindowScene)?.screen.scale }
      .max()
    if let sceneScale, sceneScale > 0 { return sceneScale }
    let traitScale = UITraitCollection.current.displayScale
    return traitScale > 0 ? traitScale : 3
  }

  func cacheKey(for id: String, side: CGFloat, scale: CGFloat) -> ThumbnailCacheKey {
    let pixelSide = Int((side * max(scale, 1)).rounded())
    return ThumbnailCacheKey(id: id, pixelSide: pixelSide, modified: photosByID[id]?.modified)
  }

  func photo(_ id: String) -> LibraryPhoto? {
    photosByID[id]
  }

  func cachedThumbnail(_ id: String, side: CGFloat = PlusPhotoLibrary.gridThumbnailSide, scale: CGFloat? = nil) -> UIImage? {
    let resolvedScale = scale ?? Self.defaultDisplayScale
    return thumbnails[cacheKey(for: id, side: side, scale: max(resolvedScale, 1))]
  }

  private func clearCache() {
    contentGeneration &+= 1
    warmupTask?.cancel()
    warmupTask = nil
    thumbnails.removeAll()
    thumbnailOrder.removeAll()
    // Never asked: nothing was cached, and PhotoKit stays untouched.
    if access != .notDetermined { client.stopCaching() }
  }

  func purgeCache() {
    generation &+= 1
    clearCache()
  }

  func stop() {
    primeTask?.cancel()
    primeTask = nil
    watch?.cancel()
    watch = nil
    if let memoryObserver {
      NotificationCenter.default.removeObserver(memoryObserver)
      self.memoryObserver = nil
    }
    purgeCache()
  }

  private func storeThumbnail(_ image: UIImage, for key: ThumbnailCacheKey) {
    guard let current = photosByID[key.id], current.modified == key.modified else { return }
    if thumbnails[key] == nil {
      thumbnailOrder.append(key)
      while thumbnailOrder.count > Self.maxCachedThumbnails {
        let evicted = thumbnailOrder.removeFirst()
        thumbnails.removeValue(forKey: evicted)
      }
    }
    thumbnails[key] = image
  }

  /// A playground's library (its photo fixture): a view's state is made
  /// outside the playground's dependencies, so it would read the device's.
  func useClient(_ client: PhotoLibraryClient?) {
    clientOverride = client
  }

  /// Primes on the first sign of wanting a photo (a touch on +, the menu
  /// opening), once: from then on the change observer keeps the photos
  /// current. A screen whose + is never touched never fetches, warms
  /// thumbnails or watches the library. A hold's recent strip waits
  /// `composer.plusMenu.holdDuration` (0.18 s) after the touch, time enough
  /// to read the newest photos.
  func primeOnIntent() {
    guard primeTask == nil, watch == nil else { return }
    primeTask = Task { [weak self] in
      await self?.prime()
      guard !Task.isCancelled else { return }
      self?.primeTask = nil
    }
  }

  /// Reads what access there is without asking, and the newest photos if
  /// it can: the recent strip only ever shows what's already allowed.
  func prime() async {
    installMemoryObserverIfNeeded()
    let expectedGeneration = generation
    let now = client.access()
    if access != now { access = now }
    // Never asked: touching PhotoKit (its change observer) raises the
    // access alert over whatever screen is up. The sheet asks (`load`).
    guard now != .notDetermined else { return }
    await reload(expectedGeneration: expectedGeneration)
    guard !Task.isCancelled, generation == expectedGeneration else { return }
    startWatching(expectedGeneration: expectedGeneration)
  }

  /// Asks for access if it was never asked (the sheet is open: the alert
  /// is expected), then loads.
  func load() async {
    installMemoryObserverIfNeeded()
    let expectedGeneration = generation
    var now = client.access()
    if now == .notDetermined {
      now = await client.requestAccess()
      guard !Task.isCancelled, generation == expectedGeneration else { return }
    }
    if access != now { access = now }
    await reload(expectedGeneration: expectedGeneration)
    guard !Task.isCancelled, generation == expectedGeneration else { return }
    startWatching(expectedGeneration: expectedGeneration)
  }

  func toggle(_ id: String) {
    closingPicks = nil
    if let index = picks.firstIndex(of: id) {
      picks.remove(at: index)
      haptics.play(.selection)
    } else if picks.count < AttachmentPickerButton.maxPhotoSelection {
      picks.append(id)
      haptics.play(.selection)
    } else {
      haptics.play(.warning)
    }
  }

  /// Add answers the finger on the press; the photos land later.
  func addPressed() {
    haptics.play(.tap)
  }

  func order(of id: String) -> Int? {
    shownPicks.firstIndex(of: id).map { $0 + 1 }
  }

  /// Picks handed over to be attached; the sheet starts over next time.
  func takePicks() -> [String] {
    let taken = picks
    closingPicks = taken
    clearPicks()
    return taken
  }

  func clearPicks() {
    if !picks.isEmpty { picks = [] }
  }

  /// Back: the picks are dropped, but shown until the sheet has folded away.
  func setAsidePicks() {
    closingPicks = picks
    clearPicks()
  }

  func resetClosingPicks() {
    if closingPicks != nil { closingPicks = nil }
  }

  func resetSavedScrollPosition() {
    if savedScrollPhotoID != nil { savedScrollPhotoID = nil }
  }

  func thumbnail(
    _ id: String,
    side: CGFloat,
    scale: CGFloat,
    onDegraded: (@MainActor (UIImage) -> Void)? = nil
  ) async -> UIImage? {
    let key = cacheKey(for: id, side: side, scale: scale)
    if let cached = thumbnails[key] {
      return cached
    }
    let expectedGeneration = generation
    let expectedContentGeneration = contentGeneration
    let loaded = await client.thumbnail(id, side, scale) { [weak self] degraded in
      if Thread.isMainThread {
        MainActor.assumeIsolated {
          guard let self, self.generation == expectedGeneration, self.contentGeneration == expectedContentGeneration, self.access.canRead else { return }
          onDegraded?(degraded)
        }
      } else {
        Task { @MainActor [weak self] in
          guard let self, self.generation == expectedGeneration, self.contentGeneration == expectedContentGeneration, self.access.canRead else { return }
          onDegraded?(degraded)
        }
      }
    }
    guard !Task.isCancelled, generation == expectedGeneration, contentGeneration == expectedContentGeneration, access.canRead else { return nil }
    if let loaded {
      storeThumbnail(loaded, for: key)
      return loaded
    }
    return thumbnails[key]
  }

  func imageData(_ id: String) async -> Data? {
    await client.imageData(id)
  }

  func manageLimitedSelection() {
    client.manageLimitedSelection()
  }

  func openSettings() {
    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
    let openURL = openURL
    Task { await openURL(url) }
  }

  private func reload(expectedGeneration: UInt64? = nil) async {
    let expectedGeneration = expectedGeneration ?? generation
    reloadGeneration &+= 1
    let expectedReloadGeneration = reloadGeneration
    warmupTask?.cancel()
    warmupTask = nil
    guard access.canRead else {
      if !photos.isEmpty { photos = [] }
      if !photosByID.isEmpty { photosByID.removeAll() }
      clearCache()
      clearPicks()
      return
    }
    let expectedContentGeneration = contentGeneration
    let newest = await client.recent(Self.gridLimit)
    guard !Task.isCancelled,
          generation == expectedGeneration,
          contentGeneration == expectedContentGeneration,
          reloadGeneration == expectedReloadGeneration,
          access.canRead else { return }
    if newest != photos { photos = newest }
    var byID: [String: LibraryPhoto] = [:]
    byID.reserveCapacity(newest.count)
    for photo in newest { byID[photo.id] = photo }
    if byID != photosByID { photosByID = byID }
    thumbnails = thumbnails.filter { key, _ in
      guard let current = byID[key.id] else { return false }
      return current.modified == key.modified
    }
    thumbnailOrder.removeAll { thumbnails[$0] == nil }
    if picks.contains(where: { byID[$0] == nil }) { picks.removeAll { byID[$0] == nil } }
    let scale = Self.defaultDisplayScale
    let warmPhotos = Array(newest.prefix(18))
    warmupTask = Task { [weak self] in
      for photo in warmPhotos {
        guard !Task.isCancelled,
              let self,
              self.generation == expectedGeneration,
              self.contentGeneration == expectedContentGeneration,
              self.reloadGeneration == expectedReloadGeneration,
              self.access.canRead else { return }
        let key = self.cacheKey(for: photo.id, side: Self.gridThumbnailSide, scale: scale)
        if self.thumbnails[key] != nil { continue }
        _ = await self.thumbnail(photo.id, side: Self.gridThumbnailSide, scale: scale)
      }
    }
  }

  private func startWatching(expectedGeneration: UInt64) {
    guard generation == expectedGeneration, watch == nil else { return }
    let changes = client.changes()
    watch = Task { [weak self] in
      for await _ in changes {
        guard !Task.isCancelled, let self else { return }
        let currentGeneration = self.generation
        let now = self.client.access()
        if self.access != now { self.access = now }
        await self.reload(expectedGeneration: currentGeneration)
      }
    }
  }
}

/// Pure detent state and 1:1 finger-tracking geometry for the two-detent
/// photo sheet (compact over the keyboard's place, expanded up to the header
/// ceiling).
struct PlusPhotoSheetDetent: Equatable, Sendable {
  enum Settlement: Equatable, Sendable {
    case stay(expanded: Bool, top: CGFloat, initialVelocity: CGFloat)
    case close
  }

  var isExpanded = false
  var compactTop: CGFloat = 0
  var ceiling: CGFloat = 0
  var top: CGFloat = 0
  var drag: CGFloat = 0
  /// Captured at touch-down and kept through settlement so changing detents
  /// cannot switch drag geometry in the release frame.
  var dragOriginExpanded: Bool?

  init(
    isExpanded: Bool = false,
    compactTop: CGFloat = 0,
    ceiling: CGFloat = 0,
    top: CGFloat? = nil,
    drag: CGFloat = 0
  ) {
    self.isExpanded = isExpanded
    self.compactTop = compactTop
    self.ceiling = ceiling
    self.top = top ?? (isExpanded ? ceiling : compactTop)
    self.drag = drag
  }

  mutating func open(compactTop: CGFloat, ceiling: CGFloat) {
    self.isExpanded = false
    self.compactTop = compactTop
    self.ceiling = ceiling
    self.top = compactTop
    self.drag = 0
    self.dragOriginExpanded = nil
  }

  /// Maps raw global vertical finger translation to sheet `drag`, tracking
  /// 1:1 between detents and rubber-banding past the header ceiling (or past
  /// the compact detent when collapsing from expanded).
  mutating func dragChanged(_ translation: CGFloat) -> CGFloat {
    if drag == 0 { dragOriginExpanded = isExpanded }
    let maxUp = max(top - ceiling, 0)
    if translation < 0 {
      let up = -translation
      if up <= maxUp {
        drag = translation
      } else {
        let excess = up - maxUp
        drag = -(maxUp + Self.rubberBand(excess, limit: 28, factor: 0.22))
      }
    } else if isExpanded {
      let maxDown = max(compactTop - top, 0)
      if translation <= maxDown {
        drag = translation
      } else {
        let excess = translation - maxDown
        drag = maxDown + Self.rubberBand(excess, limit: 48, factor: 0.35)
      }
    } else {
      drag = translation
    }
    return drag
  }

  /// Resolves the target detent (or dismissal) when a drag ends, computing
  /// the normalized spring `initialVelocity` so the sheet's top edge continues
  /// at the finger's release velocity without a jump.
  mutating func settle(
    predicted: CGFloat?,
    velocity: CGFloat,
    expandDrag: CGFloat = ComposerMorphTunables.photoExpandDrag.value,
    expandVelocity: CGFloat = ComposerMorphTunables.photoExpandVelocity.value,
    collapseDrag: CGFloat = ComposerMorphTunables.photoCollapseDrag.value
  ) -> Settlement {
    let currentDrag = drag
    let end = predicted ?? currentDrag
    let currentTop = top + currentDrag

    if !isExpanded {
      if currentDrag < -expandDrag || (velocity < -expandVelocity && currentDrag < -12) || (end < -expandDrag && currentDrag < -16) {
        let targetTop = ceiling
        let v0 = Self.normalizedInitialVelocity(velocity: velocity, from: currentTop, to: targetTop)
        isExpanded = true
        top = targetTop
        drag = 0
        return .stay(expanded: true, top: targetTop, initialVelocity: v0)
      }
      if currentDrag > 0, ComposerMorph.closes(translation: currentDrag, predicted: end, velocity: velocity) {
        drag = 0
        return .close
      }
      let targetTop = compactTop
      let v0 = Self.normalizedInitialVelocity(velocity: velocity, from: currentTop, to: targetTop)
      isExpanded = false
      top = targetTop
      drag = 0
      return .stay(expanded: false, top: targetTop, initialVelocity: v0)
    } else {
      if currentDrag > collapseDrag || (velocity > expandVelocity && currentDrag > 12) || (end > collapseDrag && currentDrag > 16) {
        let targetTop = compactTop
        let v0 = Self.normalizedInitialVelocity(velocity: velocity, from: currentTop, to: targetTop)
        isExpanded = false
        top = targetTop
        drag = 0
        return .stay(expanded: false, top: targetTop, initialVelocity: v0)
      }
      let targetTop = ceiling
      let v0 = Self.normalizedInitialVelocity(velocity: velocity, from: currentTop, to: targetTop)
      isExpanded = true
      top = targetTop
      drag = 0
      return .stay(expanded: true, top: targetTop, initialVelocity: v0)
    }
  }

  mutating func toggle() -> Settlement {
    isExpanded.toggle()
    top = isExpanded ? ceiling : compactTop
    drag = 0
    return .stay(expanded: isExpanded, top: top, initialVelocity: 0)
  }

  /// UIKit's rubber band (`MotionRubberBand`), never more than `limit`.
  static func rubberBand(_ excess: CGFloat, limit: CGFloat, factor: CGFloat) -> CGFloat {
    guard excess > 0, limit > 0, factor > 0 else { return 0 }
    return MotionRubberBand(dimension: limit, coefficient: factor).stretch(excess)
  }

  static func normalizedInitialVelocity(velocity: CGFloat, from currentTop: CGFloat, to targetTop: CGFloat) -> CGFloat {
    let remaining = targetTop - currentTop
    guard abs(remaining) > 1 else { return 0 }
    let normalized = velocity / remaining
    guard normalized > 0 else { return 0 }
    return min(normalized, 18)
  }
}

/// Cancels tile and camera taps while a sheet drag is in flight and for 80 ms
/// after it ends, without sticking if a drag begins and ends within one frame
/// or clearing mid-drag if a second drag starts within 80 ms.
@MainActor @Observable
final class PlusPhotoSheetTapSuppression {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private(set) var isSuppressed = false
  @ObservationIgnored private var tapSuppressionTask: Task<Void, Never>?

  func beginDrag() {
    tapSuppressionTask?.cancel()
    tapSuppressionTask = nil
    isSuppressed = true
  }

  func scheduleReset(after delay: Duration = .milliseconds(80)) {
    tapSuppressionTask?.cancel()
    guard isSuppressed else {
      tapSuppressionTask = nil
      return
    }
    tapSuppressionTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled, let self else { return }
      self.isSuppressed = false
      self.tapSuppressionTask = nil
    }
  }

  func cancel() {
    tapSuppressionTask?.cancel()
    tapSuppressionTask = nil
    isSuppressed = false
  }
}

/// The photo sheet's content: the camera, then the newest photos, three
/// across, with Back and All Photos / Add along its foot. Tapping photos
/// picks them; Add attaches them and puts the sheet away. It's laid out
/// once where the sheet rests and revealed by the sheet's glass
/// (`ComposerMorphSurface`), so nothing reflows as it grows.
struct PlusPhotoSheetContent: View {
  let library: PlusPhotoLibrary
  /// Picked tiles tell it where they are; one in the air isn't drawn.
  let flights: PhotoFlights
  let camera: PlusCameraPresentation
  var isExpanded = false
  var onDrag: (CGFloat) -> Void = { _ in }
  var onDragEnded: (_ predictedTranslation: CGFloat, _ velocity: CGFloat) -> Void = { _, _ in }
  var onDragCancelled: () -> Void = {}
  var onToggleExpand: () -> Void = {}
  let onCamera: () -> Void
  let onDismiss: () -> Void

  @Environment(\.displayScale) private var displayScale
  @GestureState private var isDraggingGrabber = false
  @State private var grabberDragEnded = false
  @GestureState private var isDraggingSheet = false
  @State private var sheetDragEnded = false
  @State private var tapSuppression = PlusPhotoSheetTapSuppression()
  @State private var collapseBaseline: CGFloat?
  @State private var scrollOffset: CGFloat = 0
  /// A pull down from the top is folding the sheet: the grid holds still
  /// under the finger instead of rubber-banding, until it's back at the top.
  @State private var holdsOverscroll = false

  static let spacing: CGFloat = 2
  static let grabberHeight: CGFloat = 22

  var body: some View {
    #if DEBUG
    let _ = PhotoReturnTrace.bodyChanges(Self.self)
    #endif
    let gridInset = PlusMenuTunables.gridInset.value
    let gridTopRadius = max(ComposerMorphTunables.topRadius.value - gridInset, 14)
    let gridBottomRadius = max(ComposerMorphTunables.bottomRadius.value - gridInset, 20)
    let gridShape = UnevenRoundedRectangle(
      topLeadingRadius: gridTopRadius,
      bottomLeadingRadius: gridBottomRadius,
      bottomTrailingRadius: gridBottomRadius,
      topTrailingRadius: gridTopRadius,
      style: .continuous
    )
    let grabberOver = PickerTunables.photoGrabberOverGrid.value
    // Over the grid (Kit): the photos sit `gridInset` from the glass on every
    // side and the grabber floats on the top row. Otherwise in its own band.
    ZStack(alignment: .top) {
      ScrollViewReader { scrollProxy in
        ScrollView {
          VStack(spacing: 0) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing), count: 3), spacing: Self.spacing) {
              cameraTile
                .id("__camera__")
              ForEach(Array(library.photos.enumerated()), id: \.element.id) { index, photo in
                PlusPhotoTile(
                  photo: photo, isFirst: index == 0, order: library.order(of: photo.id),
                  canPickMore: library.picks.count < AttachmentPickerButton.maxPhotoSelection,
                  scale: displayScale,
                  inFlight: flights.hidesPhoto(photo.id), flights: flights,
                  cached: library.cachedThumbnail(photo.id, side: PlusPhotoLibrary.gridThumbnailSide, scale: displayScale),
                  load: { [library] id, side, scale, onDegraded in
                    await library.thumbnail(id, side: side, scale: scale, onDegraded: onDegraded)
                  }
                ) {
                  guard !isDraggingSheet, !tapSuppression.isSuppressed else { return }
                  library.toggle(photo.id)
                }
                .id(photo.id)
              }
            }
            if library.access == .denied { deniedNotice }
          }
          // Only while a pull folds the sheet: a flick back to the top
          // rubber-bands like any scroll view (Kit: “there always needs to
          // be rubber banding”).
          .offset(y: holdsOverscroll && scrollOffset < 0 ? scrollOffset : 0)
        }
        .contentMargins(.bottom, PlusPhotoSheetFoot.height + PlusPhotoSheetFoot.inset * 2, for: .scrollContent)
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.always, axes: .vertical)
        .scrollDisabled(!isExpanded)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, offset in
          scrollOffset = offset
          if holdsOverscroll, offset >= 0, collapseBaseline == nil { holdsOverscroll = false }
          guard isExpanded else { return }
          if offset <= 4 {
            library.savedScrollPhotoID = nil
          } else if !library.photos.isEmpty {
            let viewportWidth = max(flights.sheetViewport.width, 300)
            let rowStride = max((viewportWidth - Self.spacing * 2) / 3 + Self.spacing, 60)
            let row = max(Int(floor(offset / rowStride)), 1)
            let photoIndex = min(max(row * 3 - 1, 0), library.photos.count - 1)
            library.savedScrollPhotoID = library.photos[photoIndex].id
          }
        }
        .onAppear {
          if let savedID = library.savedScrollPhotoID {
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still) {
              scrollProxy.scrollTo(savedID, anchor: .top)
            }
          }
        }
        .clipShape(gridShape)
        .padding(.horizontal, gridInset)
        .padding(.bottom, gridInset)
        .padding(.top, grabberOver ? gridInset : Self.grabberHeight)
        .simultaneousGesture(sheetDragGesture)
        .accessibilityIdentifier("plus-photo-grid")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
          flights.sheetViewport = frame
          camera.viewport = frame
        }
      }
      grabber(over: grabberOver)
    }
    .onChange(of: isDraggingGrabber) { _, dragging in
      if dragging {
        grabberDragEnded = false
      } else if !grabberDragEnded {
        onDragCancelled()
      }
    }
    .onChange(of: isDraggingSheet) { _, dragging in
      if dragging {
        sheetDragEnded = false
        tapSuppression.beginDrag()
      } else {
        collapseBaseline = nil
        if !sheetDragEnded {
          onDragCancelled()
        }
        tapSuppression.scheduleReset()
      }
    }
    .onDisappear { tapSuppression.cancel() }
    .task { await library.load() }
    .accessibilityElement(children: .contain)
    .accessibilityAction(.escape, onDismiss)
  }

  private var sheetDragGesture: some Gesture {
    DragGesture(minimumDistance: 6, coordinateSpace: .global)
      .updating($isDraggingSheet) { _, dragging, _ in dragging = true }
      .onChanged { value in
        tapSuppression.beginDrag()
        let dy = value.translation.height
        if !isExpanded {
          onDrag(dy)
          return
        }
        if let baseline = collapseBaseline {
          onDrag(max(0, dy - baseline))
        } else if dy > 0, scrollOffset <= 2 {
          let baseline = scrollOffset <= 0.5 ? 0 : dy
          collapseBaseline = baseline
          holdsOverscroll = true
          onDrag(max(0, dy - baseline))
        }
      }
      .onEnded { value in
        sheetDragEnded = true
        tapSuppression.scheduleReset()
        let dy = value.translation.height
        let predicted = value.predictedEndTranslation.height
        let velocity = value.velocity.height
        if !isExpanded {
          collapseBaseline = nil
          onDragEnded(predicted, velocity)
          return
        }
        if let baseline = collapseBaseline {
          collapseBaseline = nil
          let pull = max(0, dy - baseline)
          let predictedPull = max(pull, predicted - baseline)
          onDragEnded(predictedPull, velocity)
        }
      }
  }

  private func grabber(over: Bool) -> some View {
    Capsule()
      .fill(over ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.tertiary))
      .frame(width: 36, height: 5)
      .shadow(color: .black.opacity(over ? 0.35 : 0), radius: 2)
      .padding(.top, over ? 7 + PlusMenuTunables.gridInset.value : 7)
      // Over the photos it takes only its own width, so the top row keeps its taps.
      .frame(width: over ? 88 : nil, height: over ? Self.grabberHeight + PlusMenuTunables.gridInset.value : nil, alignment: .top)
      .frame(maxWidth: over ? nil : .infinity, minHeight: Self.grabberHeight, alignment: .top)
      .contentShape(.rect)
      .gesture(
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
          .updating($isDraggingGrabber) { _, dragging, _ in dragging = true }
          .onChanged { value in onDrag(value.translation.height) }
          .onEnded { value in
            grabberDragEnded = true
            onDragEnded(value.predictedEndTranslation.height, value.velocity.height)
          }
      )
      .onTapGesture { onToggleExpand() }
      .accessibilityElement()
      .accessibilityLabel("Sheet Grabber")
      .accessibilityValue(isExpanded ? "Full" : "Half")
      .accessibilityAddTraits(.isButton)
      .accessibilityAction { onToggleExpand() }
      .accessibilityIdentifier("plus-photo-grabber")
      .frame(maxWidth: .infinity, alignment: .top)
  }

  private var cameraTile: some View {
    Button {
      guard !isDraggingSheet, !tapSuppression.isSuppressed else { return }
      onCamera()
    } label: {
      Color(.tertiarySystemFill)
        .aspectRatio(1, contentMode: .fit)
        .overlay {
          Image(systemName: "camera")
            .font(.title2)
            .foregroundStyle(.primary)
            .accessibilityHidden(true)
        }
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Camera")
    .accessibilityIdentifier("plus-photo-camera")
    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
      camera.tile = frame
    }
    .onAppear { camera.mounted = true }
    .onDisappear { camera.mounted = false }
  }

  private var deniedNotice: some View {
    VStack(spacing: 10) {
      Text("Photo access is off")
        .font(.headline)
      Text("Allow access in Settings to pick photos here.")
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      Button("Open Settings") { library.openSettings() }
      .openCodeSecondaryButton()
    }
    .padding(.horizontal, 24)
    .padding(.top, 24)
    .frame(maxWidth: .infinity)
  }

}

/// The single `AttachmentMenuRows` instance shared by the `+` menu and the
/// photo sheet morph (`ComposerMorphSurface`). Interactive while in `.menu`,
/// then dissolving out inside the same Liquid Glass surface as the photo grid
/// arrives, and dissolving back in on `‹` Back.
struct PlusMenuRowsHost: View, Equatable {
  let items: [AttachmentMenuItem]
  let buttonCenterX: CGFloat
  let highlighted: AttachmentMenuItem?
  let isInteractive: Bool
  var isDragging = false
  let entranceProgress: CGFloat
  var menuWidth: CGFloat? = nil
  let onChoose: (AttachmentMenuItem) -> Void
  let onPaste: ([NSItemProvider]) -> Void

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var pasteControlReady = false

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.items == rhs.items
      && lhs.buttonCenterX == rhs.buttonCenterX
      && lhs.highlighted == rhs.highlighted
      && lhs.isInteractive == rhs.isInteractive
      && lhs.isDragging == rhs.isDragging
      && lhs.entranceProgress == rhs.entranceProgress
      && lhs.menuWidth == rhs.menuWidth
  }

  var body: some View {
    let hasPaste = items.contains(.paste)
    AttachmentMenuRows(
      items: items,
      buttonCenterX: buttonCenterX,
      highlighted: isInteractive ? highlighted : nil,
      pasteControlReady: hasPaste && pasteControlReady && isInteractive,
      staggeredEntrance: true,
      entranceProgress: entranceProgress,
      entranceBlur: reduceMotion ? 0 : PlusMenuTunables.menuBlur.value,
      entranceScale: reduceMotion ? 1 : PlusMenuTunables.menuScale.value,
      largeMenu: true, menuWidth: menuWidth,
      onChoose: { item in
        guard isInteractive, !isDragging else { return }
        onChoose(item)
      },
      onPaste: onPaste
    )
    .task(id: hasPaste && isInteractive) {
      guard hasPaste, isInteractive else {
        if pasteControlReady { pasteControlReady = false }
        return
      }
      // motion-allow: sleep-visual-timer -- the system paste control is enabled once the menu's entrance has settled
      try? await Task.sleep(for: .seconds(ComposerMorph.wallSeconds(Motion.panelOpen.curve().duration)))
      guard !Task.isCancelled, isInteractive else { return }
      pasteControlReady = true
    }
  }
}

/// Back on the leading edge and the trailing All Photos / Add N Photos pill
/// along the photo sheet's foot. In compact mode with no picks, All Photos
/// sits at the bottom right and opens Apple's picker when tapped; picking photos
/// morphs that same bottom-right pill into Add N Photos. Drawn over the sheet,
/// not inside its content (`ComposerMorphSurface.foot`).
struct PlusPhotoSheetFoot: View {
  let library: PlusPhotoLibrary
  var isExpanded = false
  let onBack: () -> Void
  var onAllPhotos: () -> Void = {}
  let onAdd: () -> Void

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  static let height: CGFloat = 44
  /// Clear of the sheet's rounded foot.
  static let inset: CGFloat = 16

  private var pickCount: Int {
    library.shownPickCount
  }

  var body: some View {
    let count = pickCount
    GlassEffectContainer(spacing: 12) {
      HStack {
        Button(action: onBack) {
          Image(systemName: "chevron.left")
            .font(.body.weight(.semibold))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .foregroundStyle(.primary)
            .openCodeGlassCircle(Self.height)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Back")
        .accessibilityHint("Returns to attachment options")
        .accessibilityShowsLargeContentViewer {
          Label("Back", systemImage: "chevron.left")
        }
        .accessibilityIdentifier("plus-photo-back")
        .photoPillTrace("back")

        Spacer(minLength: 12)

        PlusPhotoPillControl(count: count, isLimited: library.access == .limited,
                             onAllPhotos: onAllPhotos, onSelectMore: library.manageLimitedSelection,
                             onAdd: { library.addPressed(); onAdd() })
      }
      // One layout spring for the row and the pill's own width
      // (`PlusPhotoPillUIKit`), so the two never drift apart.
      .animation(Motion.layout.animation(reduceMotion: reduceMotion), value: count)
      .animation(Motion.layout.animation(reduceMotion: reduceMotion), value: isExpanded)
    }
    .padding(.horizontal, Self.inset + 2)
    .padding(.bottom, Self.inset)
  }
}

/// One photo or video in the sheet: its thumbnail, square, a duration badge
/// for videos, and its place in the picks once tapped.
private struct PlusPhotoTile: View {
  let photo: LibraryPhoto
  var isFirst = false
  let order: Int?
  let canPickMore: Bool
  let scale: CGFloat
  /// Its photo is flying into the composer: gone from here at once, back
  /// with a fade once it has landed.
  let inFlight: Bool
  let flights: PhotoFlights
  let cached: UIImage?
  let load: @MainActor (String, CGFloat, CGFloat, @escaping @MainActor (UIImage) -> Void) async -> UIImage?
  let onTap: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  @State private var image: UIImage?
  /// Where it is, kept without redrawing it as the sheet moves.
  @State private var placed = PhotoTilePlace()

  private var resolvedImage: UIImage? { image ?? cached }

  private var thumbnail: some View {
    Color(.secondarySystemFill)
      .aspectRatio(1, contentMode: .fit)
      .overlay {
        if let resolvedImage {
          Image(uiImage: resolvedImage)
            .resizable()
            .scaledToFill()
        }
      }
      .clipped()
  }

  private var face: some View {
    return thumbnail
      .overlay(alignment: .bottomLeading) {
        if let duration = photo.formattedDuration {
          VideoDurationBadge(duration: duration)
        }
      }
      .contentShape(.rect)
  }

  /// Picked, it's where a flight would leave from.
  private func report() {
    let frame = placed.frame
    flights.source(photo.id, order == nil || frame == .zero ? nil : PhotoFlights.Source(frame: frame, radius: 0, image: resolvedImage, isSheet: true))
  }

  private var accessibilityValueDescription: String {
    let dateText = photo.created.map { $0.formatted(date: .abbreviated, time: .shortened) }
    return [photo.formattedDuration, dateText].compactMap { $0 }.joined(separator: ", ")
  }

  var body: some View {
    Button(action: onTap) { face }
    .buttonStyle(PhotoSelectionButtonStyle(order: order, canPickMore: canPickMore))
    .opacity(inFlight ? 0 : 1) // tap-target: ok its photo is in the air for one flight (~0.3 s); the slot comes back on landing
    // Gone at once as its photo takes off; back on the swap's fade once it lands.
    .animation(inFlight ? nil : Motion.swap.animation(reduceMotion: reduceMotion), value: inFlight)
    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
      placed.frame = frame
      if order != nil { report() }
    }
    .onChange(of: order) { report() }
    .onDisappear { flights.source(photo.id, nil) }
    .onChange(of: resolvedImage.map(ObjectIdentifier.init), initial: true) { _, imageID in
      if order != nil { report() }
      #if DEBUG
      if isFirst, imageID != nil { ComposerMorphTrace.mark("photo-sheet", "first-photo") }
      #endif
    }
    .task(id: PlusPhotoLibrary.ThumbnailCacheKey(
      id: photo.id,
      pixelSide: Int((PlusPhotoLibrary.gridThumbnailSide * max(scale, 1)).rounded()),
      modified: photo.modified
    )) {
      if let cached { image = cached }
      if let loaded = await load(photo.id, PlusPhotoLibrary.gridThumbnailSide, scale, { preview in
        if image == nil { image = preview }
      }) {
        image = loaded
      }
    }
    .accessibilityLabel(photo.isVideo ? "Video" : "Photo")
    .accessibilityIdentifier("plus-photo-\(photo.id)")
    .accessibilityValue(accessibilityValueDescription)
    .accessibilityAddTraits(order == nil ? [] : .isSelected)
    .accessibilityHint(order == nil && !canPickMore ? "\(AttachmentPickerButton.maxPhotoSelection) photos is the most you can add" : "")
  }
}

/// “▶ 0:50” in a video's corner, on the grid, its composer thumbnail, and the
/// hold-peek strip. Dark backdrop so it reads on light and dark frames;
/// decorative (the tile or thumbnail's label says it's a video).
struct VideoDurationBadge: View {
  enum Style {
    /// The photo sheet's grid and the composer's thumbnails.
    case standard
    /// The hold-peek strip's smaller tiles.
    case compact
  }

  let duration: String
  var style = Style.standard

  private var isCompact: Bool { style == .compact }

  var body: some View {
    HStack(spacing: isCompact ? 3 : 4) {
      Image(systemName: "play.fill")
        .font(.system(size: isCompact ? 7 : 8, weight: .bold))
      Text(duration)
        .font(isCompact
          ? .system(size: 10, weight: .semibold).monospacedDigit()
          : .caption2.weight(.semibold).monospacedDigit())
    }
    .foregroundStyle(.white)
    .padding(.horizontal, isCompact ? 5 : 6)
    .padding(.vertical, isCompact ? 2 : 3)
    .background(
      .black.opacity(PlusMenuTunables.videoBadgeOpacity.value),
      in: .rect(cornerRadius: PlusMenuTunables.videoBadgeRadius.value, style: .continuous)
    )
    .padding(isCompact ? 5 : PlusMenuTunables.videoBadgeInset.value)
    .accessibilityHidden(true)
  }
}

/// Press feedback changes only overlays, never the tile's layout transaction.
/// A cancelled scroll restores the committed badge; Button still owns selection.
private struct PhotoSelectionButtonStyle: ButtonStyle {
  let order: Int?
  let canPickMore: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func makeBody(configuration: Configuration) -> some View {
    // A press only dims: previewing the next number flashed a "1" on any tile
    // a sheet drag started on.
    let shownOrder = order
    // The limit is picked: the rest wash out, so a tap past it reads as
    // “full”, not broken (Kit: “it's actually not letting me add more”).
    let full = order == nil && !canPickMore
    let pressDim = configuration.isPressed && order == nil ? PlusMenuTunables.selectionDim.value * 0.5 : 0
    configuration.label
      .overlay { Color.black.opacity(shownOrder == nil ? pressDim : PlusMenuTunables.selectionDim.value) }
      .overlay {
        Color(.systemBackground)
          .opacity(full ? PlusMenuTunables.limitDim.value : 0)
          .animation(Motion.swap.animation(full ? .enter : .exit, reduceMotion: reduceMotion), value: full)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
      .overlay(alignment: .bottomTrailing) {
        Text(shownOrder.map(String.init) ?? "")
          .font(.caption.weight(.bold).monospacedDigit())
          .foregroundStyle(.white)
          .frame(width: PlusMenuTunables.selectionBadgeSize.value, height: PlusMenuTunables.selectionBadgeSize.value)
          .background(Color.accentColor, in: .circle)
          .overlay(Circle().stroke(.white, lineWidth: 1.5))
          .padding(PlusMenuTunables.selectionBadgeInset.value)
          .opacity(shownOrder == nil ? 0 : 1)
          .accessibilityHidden(true)
      }
      // Picked and unpicked at once, with the selection haptic, never on the
      // release's fade (Kit: “those icons should be immediate”).
      .animation(nil, value: shownOrder)
  }
}

/// A tile's frame on screen (window points), read when a flight leaves from
/// it; not observed, so the sheet moving never redraws its tiles.
final class PhotoTilePlace {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  var frame: CGRect = .zero
}
