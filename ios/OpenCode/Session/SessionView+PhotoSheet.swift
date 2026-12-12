import ComposableArchitecture
#if DEBUG && canImport(HotReloadUI)
import HotReloadUI
#endif
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Moving menu and photo anchors invalidate only the overlay, not the session.
struct ComposerGeometryScope<Content: View>: View {
  @ViewBuilder var content: () -> Content
  var body: some View {
    #if DEBUG
    let _ = PhotoReturnTrace.bodyChanges(Self.self)
    #endif
    content()
  }
}

@MainActor @Observable
final class ComposerMeasuredGeometry {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  var height: CGFloat = 0
}

/// Photo-only geometry is observed by the overlay/composer scopes. Keeping
/// these as root @State made every close mutation rebuild SessionView, including
/// its transcript and header, during Observation's synchronous transaction flush.
@MainActor @Observable
final class PhotoSheetPresentation {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  var source = CGRect.zero
  var detent = PlusPhotoSheetDetent()
  var foldsToComposer = false
  var landsOn: CGRect?
  var restoresFocus = false
  var keepsMenu = false
  /// Back has landed: the menu's window is up again, in the commit that
  /// removes the sheet folded onto it.
  var menuTakesBack = false
  var restingComposer: CGRect?
  var focusReturn: SessionFeature.State.TaskIdentity?
  /// Opened with the keyboard up: the sheet takes the shape it has with the
  /// keyboard down, drawn over the keys, which stay up underneath.
  var coversKeys = false
}

extension SessionView {

  var photoSheetSource: CGRect {
    get { photoSheetPresentation.source }
    nonmutating set { photoSheetPresentation.source = newValue }
  }
  var photoSheetDetent: PlusPhotoSheetDetent {
    get { photoSheetPresentation.detent }
    nonmutating set { photoSheetPresentation.detent = newValue }
  }
  var photoSheetFoldsToComposer: Bool {
    get { photoSheetPresentation.foldsToComposer }
    nonmutating set { photoSheetPresentation.foldsToComposer = newValue }
  }
  var photoSheetLandsOn: CGRect? {
    get { photoSheetPresentation.landsOn }
    nonmutating set { photoSheetPresentation.landsOn = newValue }
  }
  var photoSheetRestoresFocus: Bool {
    get { photoSheetPresentation.restoresFocus }
    nonmutating set { photoSheetPresentation.restoresFocus = newValue }
  }
  var photoSheetKeepsMenu: Bool {
    get { photoSheetPresentation.keepsMenu }
    nonmutating set { photoSheetPresentation.keepsMenu = newValue }
  }
  var photoSheetMenuTakesBack: Bool {
    get { photoSheetPresentation.menuTakesBack }
    nonmutating set { photoSheetPresentation.menuTakesBack = newValue }
  }
  var photoSheetRestingComposer: CGRect? {
    get { photoSheetPresentation.restingComposer }
    nonmutating set { photoSheetPresentation.restingComposer = newValue }
  }
  var photoFocusReturn: SessionFeature.State.TaskIdentity? {
    get { photoSheetPresentation.focusReturn }
    nonmutating set { photoSheetPresentation.focusReturn = newValue }
  }
  var photoSheetCoversKeys: Bool {
    get { photoSheetPresentation.coversKeys }
    nonmutating set { photoSheetPresentation.coversKeys = newValue }
  }

  // MARK: Photo sheet (New Plus Menu)

  /// Photos as a sheet the menu's glass grows into (ChatGPT's), the same
  /// shape with the keyboard up, over its keys: the newest photos, the camera
  /// first, with Back and Add along its foot. The menu's rows blur out as its content blurs in.
  var photoSheetSurface: some View {
    Group {
      if photoSheetDrawsOnKeys {
        // Drawn on the keys' window (`photoSheetKeyboardBand`); outside
        // taps that reach the app still dismiss it.
        Color.clear
          .contentShape(.rect)
          .onTapGesture { if photoSheet.isOpen { closePhotoSheet(restoresFocus: false) } }
          .allowsHitTesting(photoSheet.isOpen)
          .excludedFromDrawerPan(isEnabled: photoSheet.isOpen)
          .accessibilityHidden(true)
          .ignoresSafeArea()
      } else {
        photoSheetMorph(inKeyboardBand: false) { photoSheetContent }
      }
    }
    .photosPicker(
      isPresented: $showsAllPhotos,
      selection: Binding(get: { allPhotosSelection }, set: receiveAllPhotos),
      maxSelectionCount: AttachmentPickerButton.maxPhotoSelection,
      selectionBehavior: .ordered,
      matching: store.supportsFileUploads ? .any(of: [.images, .videos]) : .images,
      photoLibrary: .shared()
    )
    // PhotoKit waits for a touch on + or the menu (`attachmentMenuOpened`), not the screen.
    .onAppear { plusPhotos.useClient(playgroundPhotoLibrary) }
    .onDisappear { plusPhotos.stop() }
    .onGeometryChange(for: CGSize.self) { $0.size } action: { oldSize, newSize in
      guard photoSheet.isOpening, oldSize != .zero, oldSize != newSize else { return }
      let compactTop = photoSheetCompactTop(composer: attachmentMenuAnchors.composer)
      let ceiling = headerHeight + ModelPickerTunables.headerGap.value
      photoSheetDetent.compactTop = compactTop
      photoSheetDetent.ceiling = ceiling
      photoSheetDetent.top = photoSheetDetent.isExpanded ? ceiling : compactTop
    }
    .onChange(of: photoSheet.isShown) { _, shown in
      // Folded away: the menu's place is its own again.
      if !shown {
        plusPhotos.clearPicks()
        plusPhotos.resetClosingPicks()
        photoSheetKeepsMenu = false
        photoSheetMenuTakesBack = false
        photoSheetFoldsToComposer = false
        photoSheetDetent.isExpanded = false
        finishPhotoFocusReturn()
      }
    }
    .onChange(of: showsAllPhotos) { _, shown in
      if !shown { finishPhotoFocusReturn() }
    }
  }

  private var photoSheetContent: some View {
    PlusPhotoSheetContent(
      library: plusPhotos,
      flights: photoFlights,
      camera: plusCamera,
      isExpanded: photoSheetDetent.isExpanded,
      onDrag: dragPhotoSheet,
      onDragEnded: { settlePhotoSheet(predicted: $0, velocity: $1) },
      onDragCancelled: { settlePhotoSheet(predicted: nil, velocity: 0) },
      onToggleExpand: togglePhotoSheetExpand,
      onCamera: {
        guard photoSheet.isOpen else { return }
        withAnimation(Motion.panelOpen.animation(reduceMotion: reducedMotion)) {
          plusCamera.expanded = true
        }
      },
      onDismiss: { closePhotoSheet(restoresFocus: false) }
    )
  }

  /// Kit: “It doesn't hide the keyboard, it draws over the keyboard.” Opened
  /// with the keyboard up, the sheet (and its camera) draws on the keys' own
  /// window, over the keys, which stay up untouched.
  var photoSheetDrawsOnKeys: Bool {
    photoSheetCoversKeys && photoSheet.isShown
  }

  /// No menu, sheet, camera or recent-photo peek up: nothing in the + menu's
  /// overlay is there to read.
  var plusMenuRests: Bool {
    attachmentMenu == .closed && !photoSheet.isShown && !recentPeek.isShown && !plusCamera.expanded
  }

  /// The sheet's morph where the keyboard covers it: the same springs on the
  /// keyboard's own surface, for the menu's rows and glass that cross into
  /// the keys as the sheet grows out of the menu and folds back onto it
  /// (Kit: “the menu is cut off and then it kind of appears”). Drawn over the
  /// keys, it's the whole sheet there instead.
  var photoSheetKeyboardBand: some View {
    KeyboardBandSurface(
      isActive: attachmentMenu == .menu || photoSheet.isShown, drawsWhole: photoSheetDrawsOnKeys,
      takesTouches: photoSheet.isOpen
    ) {
      if photoSheetDrawsOnKeys {
        ZStack {
          photoSheetMorph(inKeyboardBand: false) { photoSheetContent }
            .allowsHitTesting(!plusCamera.expanded)
            .accessibilityHidden(plusCamera.expanded)
          PlusCameraSurface(presentation: plusCamera, sheet: photoSheet) { data in
            captureCameraPhoto(data)
          }
        }
      } else {
        photoSheetMorph(inKeyboardBand: true) { EmptyView() }
      }
    }
    // Something took the keyboard (Apple's picker): the sheet goes back to
    // the app's window and rests on the keys if they return.
    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
      if photoSheetCoversKeys { photoSheetCoversKeys = false }
    }
  }

  private func photoSheetMorph<Content: View>(
    inKeyboardBand band: Bool, @ViewBuilder content: @escaping () -> Content
  ) -> ComposerMorphSurface<Content> {
    let shown = photoSheet.isShown
    let top = photoSheetDetent.top
    let ceiling = headerHeight + ModelPickerTunables.headerGap.value
    let tracksSource = shown || attachmentMenu != .closed
    let menuSource = !tracksSource ? .zero : (shown && photoSheetSource != .zero)
      ? photoSheetSource
      : (attachmentMenuAnchors.menu == .zero ? photoSheetSource : attachmentMenuAnchors.menu)
    let seed = tracksSource ? attachmentMenuAnchors.seed : .zero
    let column = attachmentMenuAnchors.composer
    // Kit: “fill to the edge of the screen following the corner radius.”
    // Over the keys it meets the screen's edges, its foot on the display's
    // corners; with the keyboard down it keeps its inset.
    let edgeToEdge = photoSheetCoversKeys
    let window = scrollEdgeBridge.sendTransition.input?.window
    let displayRadius = window.map {
      DrawerCorner.displayRadius(
        screen: $0.screen.bounds.size, hasHomeIndicator: $0.safeAreaInsets.bottom > 0, idiom: $0.traitCollection.userInterfaceIdiom
      )
    } ?? 0
    return ComposerMorphSurface(
      morph: photoSheet,
      source: menuSource,
      openedFrom: photoSheetSource == .zero ? nil : photoSheetSource,
      landsOn: photoSheetLandsOn,
      sourceRadius: AttachmentMenuMetrics.cornerRadius,
      bottomRadius: edgeToEdge && displayRadius > 0 ? displayRadius : nil,
      contentHasKeyboard: !photoSheetCoversKeys,
      keyboardStaysAsItFolds: true,
      target: { screen, keyboardTop in
        let wide = screen.width > 600
        return ComposerMorphGeometry.sheet(
          top: top, column: wide ? column : nil, screen: screen, keyboardTop: keyboardTop, ceiling: ceiling,
          edgeToEdge: edgeToEdge && !wide
        )
      },
      contentKey: AnyHashable(photoSheetDetent.isExpanded),
      traceName: band ? "photo-band" : "photo-sheet",
      foot: band ? nil : AnyView(PlusPhotoSheetFoot(
        library: plusPhotos,
        isExpanded: photoSheetDetent.isExpanded,
        onBack: backFromPhotoSheet,
        onAllPhotos: openAllPhotos,
        onAdd: { addLibraryPhotos(plusPhotos.takePicks()) }
      )),
      outgoing: photoSheetMenuRows,
      outgoingKey: AnyHashable(attachmentMenuItems),
      outgoingReturns: attachmentMenu == .menu && !photoSheetFoldsToComposer,
      outgoingAlignedToBottom: false,
      seed: seed,
      seedRadius: AttachmentMenuMetrics.seedSize / 2,
      continuousGlass: true,
      dismissesDown: photoSheetFoldsToComposer,
      stretchesUpward: true,
      translatesDownward: photoSheetDetent.dragOriginExpanded == false,
      backdropBlur: band || reduceTransparency ? 0 : ComposerMorphTunables.photoBackdropBlur.value,
      backdropDim: band ? 0 : ComposerMorphTunables.photoBackdropDim.value * (reduceTransparency ? 1.6 : 1),
      onDismiss: { closePhotoSheet(restoresFocus: false) },
      content: content
    )
  }

  private func openAllPhotos() {
    guard photoSheet.isOpen else { return }
    allPhotosSeedIDs = Set(plusPhotos.picks)
    allPhotosSelection = plusPhotos.picks.map { PhotosPickerItem(itemIdentifier: $0) }
    showsAllPhotos = true
  }

  /// Ordered selection publishes on Add, not on every tap. The sheet stays
  /// underneath Apple's modal, so Cancel/interactive dismissal preserves it.
  private func receiveAllPhotos(_ items: [PhotosPickerItem]) {
    allPhotosSelection = items
    guard !items.isEmpty, photoSheet.isOpen else { return }
    showsAllPhotos = false
    let library = plusPhotos
    let seeds = allPhotosSeedIDs
    let images = items.filter { !InlinePhotoSelection.isVideo($0) }
    let sources: [ComposerImageSource] = images.map { item in
      // Preselected identifiers have no representation. Load those through
      // PhotoKit; newly granted picker items must use their transferable so
      // limited-library access never blocks a user-authorized selection.
      if let id = item.itemIdentifier, seeds.contains(id), item.supportedContentTypes.isEmpty {
        return .loader({ await library.imageData(id) }, attachmentID: UUID())
      }
      return .photosPickerItem(item, attachmentID: UUID())
    }
    closePhotoSheet()
    if !sources.isEmpty { startImageImport(sources) }
    let videos = items.filter(InlinePhotoSelection.isVideo)
    if !videos.isEmpty { startFileImport(videos.map { .photosPickerItem($0, id: UUID()) }) }
    allPhotosSelection = []
    allPhotosSeedIDs = []
  }

  /// The sheet's resting top: the composer's (`composerSheetTop`), or
  /// higher for `pickers.photos.height`, never above the header.
  func photoSheetCompactTop(composer: CGRect) -> CGFloat {
    let base = photoSheetCoversKeys ? keyboardDownSheetTop(composer: composer) : composerSheetTop(composer: composer)
    let share = PickerTunables.photoHeight.value
    guard share > 0, let window = scrollEdgeBridge.sendTransition.input?.window else { return base }
    let ceiling = headerHeight + ModelPickerTunables.headerGap.value
    return max(min(base, window.bounds.height * (1 - share)), ceiling)
  }

  /// Where a sheet grown from the composer rests: the composer's top with
  /// the keyboard up; with it down, as high as the composer would stand over
  /// the keyboard or `mediumMax` (`470 pt`).
  private func composerSheetTop(composer: CGRect) -> CGFloat {
    let window = scrollEdgeBridge.sendTransition.input?.window
    let keyboard = DockedKeyboard.frameInScreen?.height ?? 0
    let software = keyboard > 120
    if messageFieldFocused, software { return composer.minY }
    let minLift = max(ComposerMorphTunables.leastLift.value, ModelPickerTunables.mediumMax.value - max(composer.height, 56))
    let lift = software ? keyboard - (window?.safeAreaInsets.bottom ?? 0) : minLift
    let bar = messageFieldFocused ? max(keyboard - (window?.safeAreaInsets.bottom ?? 0), 0) : 0
    return composer.minY - max(lift - bar, 0)
  }

  /// Where `composerSheetTop` puts it with the keyboard down, for a sheet over
  /// the keys: the composer as it rests at the bottom, lifted the same.
  private func keyboardDownSheetTop(composer: CGRect) -> CGFloat {
    let keyboard = DockedKeyboard.frameInScreen?.height ?? 0
    let safeBottom = scrollEdgeBridge.sendTransition.input?.window?.safeAreaInsets.bottom ?? 0
    let gap = ComposerTunables.keyboardGap.value - ComposerTunables.restingBottomGap(windowBottom: composerSafeBottom ?? safeBottom)
    let resting = composer.offsetBy(dx: 0, dy: max(keyboard - safeBottom + gap, 0))
    let lift = max(ComposerMorphTunables.leastLift.value, ModelPickerTunables.mediumMax.value - max(resting.height, 56))
    return resting.minY - lift
  }

  private var photoSheetMenuRows: AnyView {
    let unified = ComposerMorphGeometry.unifiedMenuState(
      menuShown: attachmentMenu == .menu,
      morph: photoSheet,
      dismissesDown: photoSheetFoldsToComposer
    )
    let isInteractive = unified.menuInteractive
    let buttonCenterX = attachmentMenuAnchors.buttonCenterXInMenu
    let highlighted = isInteractive ? attachmentMenuPress.highlighted : nil
    let entranceProgress = unified.entranceProgress
    return AnyView(
      PlusMenuRowsHost(
        items: attachmentMenuItems,
        buttonCenterX: buttonCenterX,
        highlighted: highlighted,
        isInteractive: isInteractive,
        entranceProgress: entranceProgress,
        menuWidth: attachmentMenuAnchors.menu.width,
        onChoose: tapAttachmentRow,
        onPaste: pasteAttachments
      )
      .equatable()
    )
  }

  func openPhotoSheet() {
    let menu = attachmentMenuAnchors.menu
    guard menu != .zero else { return }
    plusPhotos.resetClosingPicks()
    photoSheetMenuTakesBack = false
    photoFlights.cancelAll()
    let composer = attachmentMenuAnchors.composer
    let hadKeyboard = messageFieldFocused || attachmentMenuRestoresFocus || scrollEdgeBridge.sendTransition.input?.isFirstResponder == true
    if !photoSheet.isOpening {
      let window = scrollEdgeBridge.sendTransition.input?.window
      photoSheetCoversKeys = hadKeyboard && (DockedKeyboard.frameInScreen?.height ?? 0) > 120
        && KeyboardBandSurface<EmptyView>.canDrawWhole(on: window?.screen)
    }
    let compactTop = photoSheetCompactTop(composer: composer)
    let ceiling = headerHeight + ModelPickerTunables.headerGap.value
    var still = Transaction()
    still.disablesAnimations = true
    withTransaction(still) {
      if !photoSheet.isOpening {
        photoSheetSource = menu
      }
      photoSheetDetent.open(compactTop: compactTop, ceiling: ceiling)
      photoSheetFoldsToComposer = false
    }
    photoFocusReturn = nil
    photoSheetRestoresFocus = hadKeyboard
    // Where the composer rests with the keyboard up: photos added from the
    // sheet fly to their places in it as the keyboard comes back.
    photoSheetRestingComposer = hadKeyboard && scrollEdgeBridge.composerFrame != .zero ? scrollEdgeBridge.composerFrame : nil
    // The menu itself doesn't give the keyboard back: the sheet does.
    attachmentMenuRestoresFocus = false
    #if DEBUG
    ComposerMorphTrace.begin("photo-sheet", phase: "open")
    #endif
    // The keyboard stays up (Kit: “When the keyboard is up and you open the
    // photo picker, it puts the keyboard down. Why would it do that?”),
    // under the sheet, or the sheet rests on it where the keys can't fade.
    let openAnimation = Motion.panelOpen.animation(reduceMotion: reducedMotion)
    photoSheet.armThenOpen(
      openAnimation,
      contentDelay: ComposerMorphTunables.photoContentDelay.value
    ) {
      #if DEBUG
      ComposerMorphTrace.mark("photo-sheet", "prepared")
      #endif
    } launch: {
    } opened: {
      #if DEBUG
      ComposerMorphTrace.mark("photo-sheet", "spring")
      #endif
    }
  }

  private func dragPhotoSheet(_ translation: CGFloat) {
    guard photoSheet.isOpen else { return }
    photoSheetDetent.ceiling = headerHeight + ModelPickerTunables.headerGap.value
    if photoSheetDetent.compactTop <= 0 {
      photoSheetDetent.compactTop = photoSheetCompactTop(composer: attachmentMenuAnchors.composer)
    }
    var still = Transaction()
    still.disablesAnimations = true
    withTransaction(still) {
      photoSheet.drag = photoSheetDetent.dragChanged(translation)
    }
  }

  private func settlePhotoSheet(predicted: CGFloat?, velocity: CGFloat) {
    guard photoSheet.isOpen, photoSheet.drag != 0 else { return }
    photoSheetDetent.ceiling = headerHeight + ModelPickerTunables.headerGap.value
    if photoSheetDetent.compactTop <= 0 {
      photoSheetDetent.compactTop = photoSheetCompactTop(composer: attachmentMenuAnchors.composer)
    }
    photoSheetDetent.drag = photoSheet.drag
    var nextDetent = photoSheetDetent
    switch nextDetent.settle(predicted: predicted, velocity: velocity) {
    case .close:
      photoSheetDetent = nextDetent
      closePhotoSheet(velocity: velocity)
    case .stay(_, _, let initialVelocity):
      // Let go: it settles on the release spring, carrying the finger's speed.
      let spring = ComposerMorph.scaled(Motion.release.animation(initialVelocity: initialVelocity, reduceMotion: reducedMotion))
      withAnimation(spring) {
        photoSheetDetent = nextDetent
        photoSheet.drag = 0
      }
    }
  }

  private func togglePhotoSheetExpand() {
    guard photoSheet.isOpen else { return }
    photoSheetDetent.ceiling = headerHeight + ModelPickerTunables.headerGap.value
    if photoSheetDetent.compactTop <= 0 {
      photoSheetDetent.compactTop = photoSheetCompactTop(composer: attachmentMenuAnchors.composer)
    }
    var nextDetent = photoSheetDetent
    _ = nextDetent.toggle()
    withAnimation(ComposerMorph.scaled(Motion.layout.animation(nextDetent.isExpanded ? .enter : .exit, reduceMotion: reducedMotion))) {
      photoSheetDetent = nextDetent
      photoSheet.drag = 0
    }
  }

  /// Back to the menu: the sheet folds onto the menu's glass, which (and
  /// whose rows) come back as it lands, with the keyboard if it was up.
  func backFromPhotoSheet() {
    guard photoSheet.isOpening else { return }
    #if DEBUG
    ComposerMorphTrace.begin("photo-sheet", phase: "close")
    #endif
    plusPhotos.setAsidePicks()
    let restores = photoSheetRestoresFocus
    photoFocusReturn = restores ? store.taskIdentity : nil
    photoSheetRestoresFocus = false
    attachmentMenuRestoresFocus = restores
    photoSheetFoldsToComposer = false
    plusCamera.expanded = false
    let animation = Motion.panelClose.animation(reduceMotion: reducedMotion)
    photoSheetLandsOn = photoSheetSource == .zero ? nil : photoSheetSource
    guard restores else {
      // On the next turn, after the tap's commit: started in it, a busy frame
      // spent most of the spring before its first frame drew.
      photoSheet.launchThenFold(animation, reduceMotion: reducedMotion) {} edge: {
        nil
      } landed: {
        handMenuBackOnLanding()
      }
      return
    }
    // Usually the keyboard never left; its edge only rides the keyboard's
    // curve when it has to come back.
    let keyboardStayed = scrollEdgeBridge.sendTransition.input?.isFirstResponder == true
    var raised = false
    photoSheet.launchThenFold(animation, reduceMotion: reducedMotion) {
      raised = raiseMessageKeyboard()
      if !raised { photoSheetLandsOn = nil }
    } edge: {
      raised && !keyboardStayed ? DockedKeyboard.focusAnimation : nil
    } landed: {
      handMenuBackOnLanding()
    }
  }

  /// The menu takes its glass back as the fold lands, in that commit: until
  /// then its window stays retired and the card sits under the returning
  /// keyboard (Kit: “it's like not over the thing”).
  private func handMenuBackOnLanding() {
    guard !photoSheetFoldsToComposer else { return }
    // One commit: the menu's window comes up and draws in it
    // (`PlusMenuWindowBridge` lays out on resume) as the sheet goes. Kept
    // 50 ms longer, the sheet's glass stacked under the menu's and flashed
    // brighter (Kit, Oct 23: “a weird flash”).
    var still = Transaction()
    still.disablesAnimations = true
    withTransaction(still) {
      photoSheetMenuTakesBack = true
      photoSheet.reset()
    }
  }

  /// Dismisses the sheet and the menu (Add, the ×, a tap outside, or dragging
  /// down): the sheet scales into the + and fades, keeping its content sharp.
  func closePhotoSheet(restoresFocus: Bool = true, velocity: CGFloat = 0, keepsSelection: Bool = false, completion: @escaping () -> Void = {}) {
    guard photoSheet.isOpening else { return }
    #if DEBUG
    ComposerMorphTrace.begin("photo-sheet", phase: "close")
    #endif
    let restores = photoSheetRestoresFocus && restoresFocus
    var destination = attachmentMenuAnchors.seed
    if restores, let rest = photoSheetRestingComposer {
      // Fold toward the + above the returning keyboard, not its stale position
      // at the screen floor. Attachment growth changes the top, not this foot.
      destination = destination.offsetBy(
        dx: rest.minX - attachmentMenuAnchors.composer.minX,
        dy: rest.maxY - attachmentMenuAnchors.composer.maxY
      )
    }
    photoFocusReturn = restores ? store.taskIdentity : nil
    let initialVelocity = PlusPhotoSheetDetent.normalizedInitialVelocity(
      velocity: velocity,
      from: photoSheetDetent.top + photoSheet.drag,
      to: attachmentMenuAnchors.seed.minY
    )
    attachmentMenuRestoresFocus = false
    if !keepsSelection { plusPhotos.clearPicks() }
    var still = Transaction()
    still.disablesAnimations = true
    withTransaction(still) {
      photoSheetFoldsToComposer = true
      photoSheetLandsOn = destination
      plusCamera.expanded = false
    }
    withAnimation(AttachmentMenuMotion.close(reduceMotion: reducedMotion)) { attachmentMenu = .closed }
    // The sheet folds into the composer on the panel close, carrying the throw.
    let animation = Motion.panelClose.animation(initialVelocity: initialVelocity, reduceMotion: reducedMotion)
    if restores {
      let screen = store.taskIdentity
      #if DEBUG
      PhotoReturnTrace.mark("focus-before")
      #endif
      _ = restoreFocusAfterModelList(screen: screen)
      #if DEBUG
      PhotoReturnTrace.mark("focus-after")
      #endif
    }
    // Keep expansion owned by the photo sheet through UIKit's synchronous
    // layout. Clearing it before focus arrived collapsed the composer by
    // 44 pt, then expanded it again in the keyboard's first frame.
    photoSheetRestoresFocus = false
    photoSheet.fold(animation, reduceMotion: reducedMotion, contentFollowsFold: true, completion: completion)
    #if DEBUG
    PhotoReturnTrace.mark("fold-started")
    #endif
  }

  /// Dismisses the sheet downward where something else closed the menu.
  func foldPhotoSheet() {
    photoFocusReturn = nil
    photoSheetRestoresFocus = false
    plusPhotos.clearPicks()
    var still = Transaction()
    still.disablesAnimations = true
    withTransaction(still) {
      photoSheetFoldsToComposer = true
      photoSheetLandsOn = attachmentMenuAnchors.seed
      plusCamera.expanded = false
    }
    photoSheet.fold(
      Motion.panelClose.animation(reduceMotion: reducedMotion),
      reduceMotion: reducedMotion,
      contentFollowsFold: true
    )
  }

  func resetPhotoSheet() {
    photoFocusReturn = nil
    showsAllPhotos = false
    allPhotosSelection = []
    allPhotosSeedIDs = []
    var still = Transaction()
    still.disablesAnimations = true
    withTransaction(still) {
      photoSheet.reset()
      photoSheetDetent = PlusPhotoSheetDetent()
      photoSheetFoldsToComposer = false
      photoSheetCoversKeys = false
      plusCamera.expanded = false
      recentPeek.hide()
    }
    photoFlights.cancelAll()
    photoSheetRestoresFocus = false
    photoSheetKeepsMenu = false
    plusPhotos.clearPicks()
    plusPhotos.resetClosingPicks()
    plusPhotos.resetSavedScrollPosition()
  }

  /// The hidden composer can reject the first responder handoff during the
  /// fold. Retry once it is reachable, after both photo presentations finish.
  private func finishPhotoFocusReturn() {
    guard !photoSheet.isShown, !showsAllPhotos, let screen = photoFocusReturn else { return }
    photoFocusReturn = nil
    guard store.taskIdentity == screen, scenePhase == .active else { return }
    if attachmentMenu == .menu {
      _ = raiseMessageKeyboard()
    } else {
      _ = restoreFocusAfterModelList(screen: screen)
    }
  }

  /// The message field takes the keyboard back with the menu still up.
  private func raiseMessageKeyboard() -> Bool {
    guard let field = scrollEdgeBridge.sendTransition.input, field.window != nil, field.isReachable(ignoringFade: true)
    else { return false }
    photoSheetKeepsMenu = true
    field.becomeFirstResponder()
    messageFieldFocused = true
    return true
  }

  /// A hold on +: the newest photos over the composer, if the library is
  /// readable and the menu isn't up.
  func showRecentPhotos() -> Bool {
    guard attachmentMenu == .closed, plusPhotos.canRead, !plusPhotos.photos.isEmpty else { return false }
    recentPeek.show(plusPhotos.photos.map(\.id), above: attachmentMenuAnchors.composer)
    return recentPeek.isShown
  }

  func captureCameraPhoto(_ data: Data) {
    let batchID = UUID()
    let attachmentID = UUID()
    let photoID = "camera-\(attachmentID.uuidString)"
    let flies = !reducedMotion
    let rest = photoSheet.isOpening && photoSheetRestoresFocus ? photoSheetRestingComposer : nil
    let arrival: Animation = flies ? PhotoFlightTunables.rowAnimation : Motion.layout.animation(reduceMotion: reducedMotion)
    imageImporter.cancel()
    if flies {
      let sourceFrame = plusCamera.captureSourceFrame(fallback: scrollEdgeBridge.composerFrame ?? .zero)
      if sourceFrame != .zero {
        photoFlights.source(
          photoID,
          PhotoFlights.Source(
            frame: sourceFrame,
            radius: PlusCameraTunables.captureRadius.value,
            image: UIImage(data: data),
            isEphemeral: true
          )
        )
      }
    }
    withAnimation(arrival) {
      photoFlights.reserve([attachmentID], batch: batchID)
    }
    closePhotoSheet()
    if flies {
      photoFlights.anchor = scrollEdgeBridge.sendTransition.input
      photoFlights.launch([(photo: photoID, attachment: attachmentID)], batch: batchID, restingComposer: rest)
    }
    startImageImport(
      [.loader({ data }, attachmentID: attachmentID)],
      batch: batchID,
      arrival: arrival,
      onAdded: focusComposer
    )
  }

  /// Photos from the library, attached as images. Each flies from its tile
  /// into its thumbnail as the sheet folds away (a cross-fade under Reduce
  /// Motion); its attachment's ID is chosen now so the flight knows it.
  func addLibraryPhotos(_ ids: [String]) {
    let batchID = UUID()
    let picks = Array(ids.prefix(AttachmentPickerButton.maxPhotoSelection)).map { (photo: $0, attachment: UUID()) }
    let flies = !reducedMotion && !picks.isEmpty
    let rest = photoSheet.isOpening && photoSheetRestoresFocus ? photoSheetRestingComposer : nil
    let arrival: Animation = flies ? PhotoFlightTunables.rowAnimation : Motion.layout.animation(reduceMotion: reducedMotion)
    guard !picks.isEmpty else {
      if photoSheet.isOpening { closePhotoSheet() }
      return
    }
    imageImporter.cancel()
    // Responder acquisition synchronously lays out SwiftUI. Complete it before
    // changing attachment membership, otherwise UIKit consumes the row's new
    // height while its insertion transaction is still waiting to commit.
    if photoSheet.isOpening { closePhotoSheet() }
    // Reserve the 76×76 attachment slots on Frame 0 so the composer grows
    // immediately with the folding sheet instead of exploding upward after
    // async JPEG encoding finishes. A row that isn't showing yet mounts
    // collapsed and opens on the next frame, so its spring starts on a
    // drawn frame rather than inside the stall the mount causes.
    let holdsRow = flies && store.pendingAttachments.isEmpty && store.pendingFiles.isEmpty
      && photoFlights.reservedAttachments.isEmpty
    withAnimation(arrival) {
      photoFlights.reserve(picks.map(\.attachment), batch: batchID, holdingRow: holdsRow)
    }
    photoFlights.revealHeldRow(arrival)
    if flies {
      photoFlights.anchor = scrollEdgeBridge.sendTransition.input
      // From the sheet with the keyboard coming back: to where the
      // composer will rest, not where it waits under the sheet.
      photoFlights.launch(picks, batch: batchID, restingComposer: rest)
      #if DEBUG
      PhotoReturnTrace.mark("flights-started")
      #endif
    }
    // The overlay is above the keyboard: there is no need to wait for the
    // photos to clear it. Start the fold and focus handoff with the flights,
    // rather than interrupting their travel with a delayed keyboard stall.
    let library = plusPhotos
    var libraryVideos: [UUID: LibraryPhoto] = [:]
    for pick in picks {
      if let photo = library.photos.first(where: { $0.id == pick.photo }), photo.isVideo {
        libraryVideos[pick.attachment] = photo
      }
    }
    startImageImport(
      picks.map { pick in .loader({ await library.imageData(pick.photo) }, attachmentID: pick.attachment) },
      batch: batchID,
      arrival: arrival,
      quiet: true,
      libraryVideos: libraryVideos
    )
  }

  func pasteAttachments(_ providers: [NSItemProvider]) {
    attachmentMenuRestoresFocus = true
    startImageImport(providers.map(ComposerImageSource.itemProvider))
    closeAttachmentMenu()
  }

  /// Picker taps attach immediately: images on the inline image path,
  /// videos as uploads. Deselecting removes the attachment.
  func syncPickedPhotos() {
    let change = photoSelection.reconcile()
    change.removed.forEach(removeComposerAttachment)
    guard !change.added.isEmpty else { return }
    attachmentMenuRestoresFocus = true
    for video in change.added where video.isVideo {
      startFileImport([.photosPickerItem(video.item, id: video.id)], onFailed: {
        photoSelection.drop([video.id])
      })
    }
    guard change.added.contains(where: { !$0.isVideo }) else { return }
    // One import at a time: restart it with every selected image still loading.
    let present = composerAttachmentIDs
    let images = photoSelection.selectedImages.filter { !present.contains($0.id) }
    startImageImport(images.map { .photosPickerItem($0.item, attachmentID: $0.id) })
  }

  func removeComposerAttachment(_ id: UUID) {
    withAnimation(Motion.collapse.animation(reduceMotion: reducedMotion)) {
      if let index = store.pendingAttachments.firstIndex(where: { $0.id == id }) {
        _ = store.send(.attachmentRemoved(index))
      } else if store.pendingFiles.contains(where: { $0.id == id }) {
        _ = store.send(.fileRemoved(id))
      }
    }
  }

  /// Ends typing in the composer (or the answer it's become).
  func endTextFocus() {
    withAnimation(composerFocusAnimation) {
      messageFieldFocused = false
    }
  }

  /// Rides the keyboard's own curve; none under Reduce Motion or while the
  /// drawer holds the keyboard.
  var composerFocusAnimation: Animation? {
    DockedKeyboard.focusAnimation
  }

  /// `point`, in `AttachmentMenuAnchors.space`, in window coordinates.
  private func composerWindowPoint(_ point: CGPoint) -> CGPoint? {
    let rect = attachmentMenuAnchors.composer
    guard rect != .zero, let composerFrame = scrollEdgeBridge.composerFrame, composerFrame != .zero else { return nil }
    return CGPoint(x: point.x - rect.minX + composerFrame.minX, y: point.y - rect.maxY + composerFrame.maxY)
  }

  /// A drag on the composer that starts on or near its text selection is the
  /// selection's, even just outside the text view, where a handle hangs.
  func composerSelectionClaims(_ point: CGPoint) -> Bool {
    guard let textView = scrollEdgeBridge.sendTransition.input as? ImagePasteTextView, textView.window != nil,
          let windowPoint = composerWindowPoint(point) else { return false }
    return textView.selectionClaims(textView.convert(windowPoint, from: nil))
  }

  func composerSwipeUpBandContains(_ point: CGPoint) -> Bool {
    let rect = attachmentMenuAnchors.composer
    guard rect != .zero, rect.contains(point), !composerSwipeYields(from: point) else { return false }
    let textView = scrollEdgeBridge.sendTransition.input as? ImagePasteTextView
    if let textView, textView.window != nil, textView.bounds.width > 0,
       let globalPoint = composerWindowPoint(point) {
      let textFrame = textView.convert(textView.bounds, to: nil)
      if composerPresentation.expanded, store.requestBar == nil {
        return globalPoint.y >= textFrame.minY && globalPoint.y <= textFrame.maxY
      }
      return globalPoint.x >= textFrame.minX && globalPoint.x <= textFrame.maxX
    }
    if composerPresentation.expanded, store.requestBar == nil {
      let controlsHeight = ComposerTunables.innerVertical.value + ComposerLayout.configuredRowHeight + ComposerLayout.expandedRowGap
      let maxY = rect.maxY - controlsHeight
      let minY = textView.map { $0.bounds.height > 0 ? max(rect.minY, maxY - $0.bounds.height) : rect.minY } ?? rect.minY
      return point.y >= minY && point.y <= maxY
    }
    return false
  }

  @discardableResult
  static func performSwipeUpFocus(
    store: StoreOf<SessionFeature>,
    textView: ImagePasteTextView?,
    messageFieldFocused: Bool,
    isCatchUpCard: Bool = false,
    composerSwipeYields: Bool
  ) -> Bool {
    guard let textView,
          textView.window != nil,
          textView.isReachable(ignoringFade: false),
          !DrawerKeyboardHold.isHeld(textView),
          !messageFieldFocused, !isCatchUpCard,
          !textView.isSuppressingFocusAfterSwipe,
          !textView.isFocusingFromSwipe,
          !composerSwipeYields,
          !store.isPreparingDictation, !store.isDictating
    else { return false }
    textView.markFocusingFromSwipe()
    store.send(.composerSwipedUp)
    return true
  }

  func focusComposerFromSwipe() {
    Self.performSwipeUpFocus(
      store: store,
      textView: scrollEdgeBridge.sendTransition.input as? ImagePasteTextView,
      messageFieldFocused: messageFieldFocused,
      isCatchUpCard: onCatchUpOpen != nil,
      composerSwipeYields: composerSwipeYields
    )
  }

  func dismissComposerKeyboard() {
    photoFlights.clearRestingComposer()
    // With several windows (Multiple Windows), only the one in use.
    let scenes = ActiveScene.current.map { [$0] } ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
    for scene in scenes {
      for window in scene.windows { window.endEditing(true) }
    }
    UIApplication.shared.sendAction(
      #selector(UIResponder.resignFirstResponder),
      to: nil,
      from: nil,
      for: nil
    )
    endTextFocus()
  }

  func cancelImageImport() {
    imageImporter.cancel()
    attachmentError = nil
  }
}
