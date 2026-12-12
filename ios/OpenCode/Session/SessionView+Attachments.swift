import ComposableArchitecture
#if DEBUG && canImport(HotReloadUI)
import HotReloadUI
#endif
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Recompute aspect-fill from the interpolated height, rather than tweening
/// between two differently cropped images. Width and identity never change.
private struct GrowingAttachmentImage: View, Animatable {
  let id: String
  let data: Data
  var mediaHash: String? = nil
  var server: OpenCodeServer? = nil
  var height: CGFloat
  @State private var loadedImage: UIImage?

  var animatableData: CGFloat {
    get { height }
    set { height = newValue }
  }

  var body: some View {
    let width = PhotoFlights.slotSide
    Color.clear
      .frame(width: width, height: height)
      .overlay {
        if let image = loadedImage ?? MediaReferenceResolver.thumbnail(id: id, data: data, mediaHash: mediaHash) {
          let scale = max(width / max(image.size.width, 1), height / max(image.size.height, 1))
          Image(uiImage: image)
            .resizable()
            .frame(width: image.size.width * scale, height: image.size.height * scale)
        } else if let mediaHash, let server {
          Color(.secondarySystemFill)
            .task(id: "\(server.persistenceID)|\(mediaHash)") {
              let attachment = OpenCodeImageAttachment(id: id, data: data, mediaHash: mediaHash)
              if case let .success(image) = await MediaReferenceResolver.loadImage(server: server, attachment: attachment) {
                loadedImage = image
              }
            }
        }
      }
      .clipped()
      // Aspect-fill pixels extend beyond the narrow tile before clipping.
      // They are decorative, and must not steal a neighbouring remove tap.
      .allowsHitTesting(false)
      .transaction { $0.animation = nil }
  }
}

extension SessionView {

  /// The tiles sit `attachmentInset` from the glass's top and leading edges:
  /// the composer pads its content `innerHorizontal` at the sides, and at the
  /// top only when collapsed.
  func pendingAttachmentsRow(composerExpanded: Bool) -> some View {
    let inset = ComposerTunables.attachmentInset.value
    let inner = ComposerTunables.innerHorizontal.value
    let parentTop = composerExpanded ? 0 : ComposerTunables.innerVertical.value
    return ScrollView(.horizontal) {
      HStack(alignment: .bottom, spacing: 8) {
        ForEach(Array(store.pendingAttachments.enumerated()), id: \.element.id) { index, attachment in
          if attachment.isImage {
            attachmentThumbnail(attachment, index: index)
          } else if let text = attachment.pastedText, let summary = attachment.pasted {
            pastedTextChip(text, summary: summary, attachment: attachment, index: index)
          } else {
            inlineFileChip(attachment, index: index)
          }
        }
        ForEach(reservedAttachmentSlots, id: \.self) { id in
          Color.clear
            .frame(width: PhotoFlights.slotSide, height: attachmentRowHeight)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { [photoFlights] frame in
              photoFlights.slot(id, frame)
            }
            .accessibilityHidden(true)
        }
        ForEach(store.pendingFiles) { file in
          pendingFileChip(file)
        }
        if locationGate.isMounted {
          pendingLocationCard
            .frame(height: attachmentRowHeight, alignment: .bottom)
        }
      }
      .padding(.top, max(inset - parentTop, 0))
      .padding(.leading, max(inset, inner))
      // Room for the remove buttons, which sit over the top trailing corner.
      .padding(.trailing, 8 + inner)
    }
    .scrollIndicators(.hidden)
    // Edge to edge in the card, fading where photos run under its edges
    // (Kit: “a fade near the very edge that's edge to edge”).
    .modifier(HorizontalScrollEdgeFade(isEnabled: true))
    .padding(.horizontal, -inner)
  }

  /// Attachments whose photo is still being decoded: their slots are held.
  private var reservedAttachmentSlots: [UUID] {
    let present = Set(store.pendingAttachments.map(\.id))
    return photoFlights.reservedAttachments.filter { !present.contains($0) }
  }

  /// The photos stand as tall as the row's location or file.
  private var attachmentRowHeight: CGFloat {
    max(PhotoFlights.slotSide, ComposerFileChip.height,
        locationGate.isPresented ? SharedLocationCard.compactMapHeight + locationFooterHeight : 0)
  }

  private var attachmentRadius: CGFloat { ComposerTunables.attachmentRadius }

  private var pendingLocationCard: some View {
    ComposerLocationAttachment(
      location: store.pendingLocation,
      isLocating: store.isLocating,
      gateProgress: locationGate.isPresented ? 1 : 0,
      onAppear: { animateLocationGate(to: locationGate.wantsOpen) },
      onRemove: { _ = store.send(.locationRemoved) }
    )
  }

  func resetLocationPresentation() {
    keepingLocationRowWhileMenuCloses = false
    var still = Transaction(animation: nil)
    still.disablesAnimations = true
    withTransaction(still) {
      locationGate = PresenceGate(isOpen: wantsLocationAttachment)
    }
  }

  private func presentLocationAttachment(_ open: Bool) {
    guard open != locationGate.wantsOpen else { return }
    #if DEBUG
    if open { LocationAttachmentTrace.beginShared() }
    #endif
    if open, !locationGate.isMounted {
      _ = locationGate.request(true)
    } else {
      animateLocationGate(to: open)
    }
  }

  private func animateLocationGate(to open: Bool) {
    let animation = Motion.layout.animation(open ? .enter : .exit, reduceMotion: reducedMotion)
    var generation: Int?
    withAnimation(animation, completionCriteria: .removed) {
      generation = locationGate.beginAnimation(to: open)
    } completion: {
      if let generation {
        // Retiring the last attachment also collapses the expanded composer,
        // on the resize.
        withAnimation(animation) {
          if open { keepingLocationRowWhileMenuCloses = false }
          _ = locationGate.complete(generation: generation)
        }
      }
    }
  }

  /// `arriving`: a photo flying into it hasn't landed. Its remove button
  /// scales and fades in on the flight (`PhotoFlightCanvas`) and hands off
  /// in the landing frame without a pop.
  private func removableAttachment(
    label: String,
    identifier: String,
    arriving: Bool = false,
    viewing: Bool = false,
    onRemove: @escaping () -> Void,
    @ViewBuilder content: () -> some View
  ) -> some View {
    ZStack(alignment: .topTrailing) {
      content()
      Button {
        withAnimation(AttachmentRemoval.animation(reduceMotion: reducedMotion)) { onRemove() }
      } label: {
        ComposerPhotoViewer.RemoveBadge()
          .openCodeTapTarget()
      }
      .buttonStyle(.plain)
      .accessibilityLabel(label)
      .accessibilityShowsLargeContentViewer {
        Label(label, systemImage: "xmark.circle.fill")
      }
      .accessibilityIdentifier(identifier)
      .offset(x: ComposerPhotoViewer.removeBadgeOffset.dx, y: ComposerPhotoViewer.removeBadgeOffset.dy)
      // Full screen, the viewer's flight carries the × on the photo's corner
      // (`ComposerPhotoViewer.flightAccessories`), so the tile's own copy
      // stands aside with the tile.
      .opacity(arriving || viewing ? 0 : 1) // tap-target: ok touches and VoiceOver stop below while arriving or viewing
      .accessibilityHidden(arriving || viewing)
      .animation(nil, value: arriving)
      .allowsHitTesting(!(arriving || viewing))
    }
    .accessibilityElement(children: .contain)
    .transition(
      .asymmetric(
        insertion: arriving ? .identity : reducedMotion ? .opacity : .scale(scale: 0.72).combined(with: .opacity),
        removal: scrollEdgeBridge.sendTransition.images.isActive ? .identity
          : AttachmentRemoval.transition(reduceMotion: reducedMotion)
      )
    )
  }

  private func pendingFileChip(_ file: ComposerFileAttachment) -> some View {
    removableAttachment(
      label: file.isUploading ? "Cancel upload of \(file.name)" : "Remove \(file.name)",
      identifier: "remove-pending-file-\(file.name)",
      onRemove: { _ = store.send(.fileRemoved(file.id)) }
    ) {
      let chip = ComposerFileChip(file: file, canRetry: store.supportsFileUploads, cornerRadius: attachmentRadius) {
        store.send(.fileRetryTapped(file.id))
      }
      if ComposerPhotoViewer.isVisualFile(file), !file.isFailed {
        Button { presentComposerPhoto(file.id) } label: {
          chip.mediaZoomSource(id: ComposerPhotoViewer.mediaID(file.id), cornerRadius: attachmentRadius)
        }.buttonStyle(ComposerPhotoViewer.TileButtonStyle())
      } else { chip }
    }
  }

  /// A long paste, sent as a text file; a tap reads it.
  private func pastedTextChip(_ text: String, summary: PastedTextSummary, attachment: OpenCodeOutgoingAttachment, index: Int) -> some View {
    removableAttachment(
      label: "Remove \(PastedText.name)",
      identifier: "remove-pasted-text-\(index)",
      onRemove: { _ = store.send(.attachmentRemoved(index)) }
    ) {
      PastedTextCard(
        text: text,
        summary: summary,
        id: "composer-paste-\(attachment.id.uuidString)",
        width: ComposerFileChip.width,
        height: ComposerFileChip.height,
        fill: Color(.secondarySystemFill),
        cornerRadius: attachmentRadius,
        headerTrailingInset: 14
      )
    }
  }

  /// A PDF the selected model reads natively: sent inline, no upload.
  private func inlineFileChip(_ attachment: OpenCodeOutgoingAttachment, index: Int) -> some View {
    let name = attachment.name ?? "File"
    return removableAttachment(
      label: "Remove \(name)",
      identifier: "remove-pending-file-\(name)",
      onRemove: { _ = store.send(.attachmentRemoved(index)) }
    ) {
      FileAttachmentCard(
        name: name,
        symbolName: AttachmentFileType.symbolName(name: name, mime: attachment.mime),
        width: ComposerFileChip.width,
        height: ComposerFileChip.height
      ) {
        Text(AttachmentFileType.subtitle(name: name, mime: attachment.mime, size: attachment.byteCount ?? Int64(attachment.data.count)))
      }
      .background(Color(.secondarySystemFill), in: .rect(cornerRadius: attachmentRadius, style: .continuous))
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("File attachment \(name)")
      .accessibilityIdentifier("pending-file-\(name)")
    }
  }

  private func attachmentThumbnail(_ attachment: OpenCodeOutgoingAttachment, index: Int) -> some View {
    // A photo flying in draws itself here until it lands (`PhotoFlights`).
    let arriving = photoFlights.hidesAttachment(attachment.id)
    let mediaID = ComposerPhotoViewer.mediaID(attachment.id)
    // Out of the composer while it's up full screen, like a transcript image.
    let viewing = ComposerPhotoViewer.isShowing(attachment.id)
    return removableAttachment(
      label: "Remove image attachment \(index + 1)",
      identifier: "remove-pending-attachment-\(index)",
      arriving: arriving,
      viewing: viewing,
      onRemove: { _ = store.send(.attachmentRemoved(index)) }
    ) {
      Button {
        presentComposerPhoto(attachment.id)
      } label: {
        GrowingAttachmentImage(
          id: attachment.id.uuidString,
          data: attachment.data,
          mediaHash: attachment.mediaHash,
          server: store.server,
          height: attachmentRowHeight
        )
          .overlay(alignment: .bottomLeading) {
            if let duration = attachment.videoDuration {
              VideoDurationBadge(duration: LibraryPhoto.formatDuration(duration))
            }
          }
          .clipShape(.rect(cornerRadius: attachmentRadius, style: .continuous))
          .mediaZoomSource(id: mediaID, cornerRadius: attachmentRadius)
          .background(SentImageSource(id: attachment.id, flight: scrollEdgeBridge.sendTransition.images).accessibilityHidden(true))
          .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { [photoFlights] frame in
            photoFlights.slot(attachment.id, frame)
          }
          .contentShape(.rect)
      }
      // No press dimming: the photo flies out of the tile exactly as drawn.
      .buttonStyle(ComposerPhotoViewer.TileButtonStyle())
      .disabled(arriving)
      .opacity(arriving || viewing ? 0 : 1) // tap-target: ok the image waits for its flight to land (~0.3 s), or shows full screen; its remove button hides from VoiceOver meanwhile
      .accessibilityLabel(attachment.videoDuration == nil ? "Image attachment \(index + 1)" : "Video attachment \(index + 1)")
      .accessibilityValue(attachment.videoDuration.map { LibraryPhoto.formatDuration($0) } ?? "")
      .accessibilityHint("Opens the photo full screen")
      .accessibilityIdentifier("pending-attachment-\(index)")
    }
  }

  /// A pending photo, full screen in the transcript's viewer. The keyboard
  /// goes while it's up and comes back once it's put away.
  func presentComposerPhoto(_ id: UUID) {
    guard let preview = ComposerPhotoViewer.preview(attachments: store.pendingAttachments, files: store.pendingFiles, selected: id, server: store.server, directory: store.session?.directory) else { return }
    let restoresFocus = messageFieldFocused
    if restoresFocus { dismissComposerKeyboard() }
    let viewerStore = ComposerPhotoViewer.store(preview: preview, addDrawing: drawingHandler()) { [store, reducedMotion] id in
      withAnimation(AttachmentRemoval.animation(reduceMotion: reducedMotion)) {
        if let index = store.pendingAttachments.firstIndex(where: { $0.id == id }) { _ = store.send(.attachmentRemoved(index)) }
        else if store.pendingFiles.contains(where: { $0.id == id }) { _ = store.send(.fileRemoved(id)) }
      }
    }
    let identity = store.taskIdentity
    FullscreenViewer.present(
      viewerStore,
      reducesMotion: reducedMotion,
      flightAccessories: { [store] mediaID in
        ComposerPhotoViewer.flightAccessories(mediaID: mediaID, attachments: store.pendingAttachments)
      },
      onDismiss: {
        guard restoresFocus, sameComposer(since: identity), !store.hasPendingRequests else { return }
        focusComposer()
      }
    )
  }

  /// Draw on Image's Add to Prompt for a viewer opened from this session, or
  /// nil (no Draw button) while it takes no pasted attachments. The image
  /// lands like a paste, in this session only (`drawingAdded`).
  func drawingHandler() -> ImageDrawingFeature.Add? {
    guard store.takesPasteAttachments else { return nil }
    let identity = store.taskIdentity
    return { [store] attachment in
      store.send(.composerAttachments(.drawingAdded(attachment, from: identity)))
      return store.pendingAttachments.contains { $0.id == attachment.id }
    }
  }

  /// The composer an import started in is still the one on screen: the same
  /// session, or a draft that has since become its session.
  private func sameComposer(since identity: SessionFeature.State.TaskIdentity) -> Bool {
    store.taskIdentity == identity
  }

  func handleComposerDrop(_ providers: [NSItemProvider]) -> Bool {
    isImageDropTargeted = false
    let canAttach = store.takesPasteAttachments
    let images = canAttach ? providers.filter(TranscriptComposerDrop.hasImage) : []
    let files = canAttach ? providers.filter(TranscriptComposerDrop.hasFile) : []
    let texts = providers.filter(TranscriptComposerDrop.hasText)

    guard !images.isEmpty || !files.isEmpty || !texts.isEmpty else { return false }

    if !images.isEmpty {
      startImageImport(images.map(ComposerImageSource.itemProvider))
    }
    if !files.isEmpty {
      startFileImport(files.map(ComposerFileSource.itemProvider))
    }
    for provider in texts {
      let identity = store.taskIdentity
      TranscriptComposerDrop.loadText(from: provider) { text in
        guard let text, !text.isEmpty, sameComposer(since: identity) else { return }
        if PastedText.isLong(text), store.takesPasteAttachments {
          withAnimation(Motion.layout.animation(reduceMotion: reducedMotion)) {
            _ = store.send(.attachmentAdded(PastedText.attachment(text)))
          }
        } else if store.draft.isEmpty {
          store.draft = text
        } else {
          let separator = store.draft.hasSuffix("\n") || store.draft.hasSuffix(" ") ? "" : "\n"
          store.draft += separator + text
        }
      }
    }
    return true
  }

  /// `arrival`: each attachment lands on it (the composer grows to take it).
  /// `quiet`: the press that started it already played its haptic.
  /// `videoDurations`: attachments that are a library video's frame.
  func startImageImport(
    _ sources: [ComposerImageSource],
    batch batchID: UUID = UUID(),
    arrival: Animation? = nil,
    quiet: Bool = false,
    libraryVideos: [UUID: LibraryPhoto] = [:],
    onAdded: (() -> Void)? = nil
  ) {
    let identity = store.taskIdentity
    attachmentError = nil
    imageImporter.start(
      sources,
      onAttachment: { attachment in
        guard sameComposer(since: identity) else { return }
        var attachment = attachment
        if let video = libraryVideos[attachment.id] {
          attachment.videoDuration = video.videoDuration
          attachment.localVideoAssetIdentifier = video.id
        }
        withAnimation(arrival) {
          _ = store.send(quiet ? .composerAttachments(.attachmentLanded(attachment)) : .attachmentAdded(attachment))
          photoFlights.attachmentsChanged(store.pendingAttachments.map(\.id))
        }
      },
      onFailure: { failedID in
        if let failedID, sameComposer(since: identity) {
          withAnimation(arrival) { photoFlights.dropReservation(failedID) }
        }
      },
      onCancel: {
        photoFlights.importFinished(batch: batchID)
      },
      onCompletion: { result in
        if sameComposer(since: identity) {
          photoFlights.attachmentsChanged(store.pendingAttachments.map(\.id))
        }
        photoFlights.importFinished(batch: batchID)
        guard sameComposer(since: identity) else { return }
        if result.addedCount > 0 {
          onAdded?()
        } else {
          attachmentError = result.sawOversizedSource
            ? "Choose an image smaller than 20 MB."
            : "This image couldn’t be loaded. Try another photo."
        }
      },
      limit: AttachmentPickerButton.maxPhotoSelection
    )
  }

  func importPickedFiles(_ urls: [URL]) {
    let images = urls.filter(ComposerFileRouting.isInlineImage)
    let files = urls.filter { !ComposerFileRouting.isInlineImage($0) }
    if !images.isEmpty {
      startImageImport(images.map { url in
        .loader {
          let scoped = url.startAccessingSecurityScopedResource()
          defer { if scoped { url.stopAccessingSecurityScopedResource() } }
          return try? Data(contentsOf: url)
        }
      }, onAdded: focusComposer)
    }
    if !files.isEmpty {
      startFileImport(files.map(ComposerFileSource.url), onStaged: focusComposer)
    }
  }

  static let largeUploadBytes: Int64 = 200 * 1024 * 1024

  struct LargeUpload {
    var files: [ComposerStagedFile]
    var onStaged: (() -> Void)?

    var title: String {
      let total = files.reduce(Int64(0)) { $0 + $1.size }
      return "Upload \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))?"
    }

    var message: String {
      let large = files.filter { $0.size > SessionView.largeUploadBytes }
      let subject = large.count == 1 ? "“\(large[0].name)” is a large file" : "\(large.count) files are large"
      return "\(subject). The message sends once the upload to your server finishes."
    }
  }

  func startFileImport(
    _ sources: [ComposerFileSource],
    onStaged: (() -> Void)? = nil,
    onFailed: (() -> Void)? = nil
  ) {
    let identity = store.taskIdentity
    attachmentError = nil
    fileImporter.start(
      sources,
      onStaged: { files in
        guard sameComposer(since: identity) else {
          files.forEach { ComposerFileStaging.discard($0.url) }
          return
        }
        // The server holds an upload in memory, so very large files ask first.
        if files.contains(where: { $0.size > Self.largeUploadBytes }) {
          largeUpload = LargeUpload(files: files, onStaged: onStaged)
          return
        }
        store.send(.filesStaged(files))
        onStaged?()
      },
      onFailure: { count in
        guard sameComposer(since: identity) else { return }
        onFailed?()
        attachmentError = count == 1 ? "This file couldn’t be added. Try another file." : "\(count) files couldn’t be added."
      }
    )
  }

  func focusComposer() {
    // Under the Living Orb's card the field is hidden: it waits for the orb.
    guard !floatingCallCovers else { return }
    if !messageFieldFocused {
      withAnimation(composerFocusAnimation) {
        messageFieldFocused = true
      }
    }
    Task { @MainActor in
      let textView = scrollEdgeBridge.sendTransition.input as? ImagePasteTextView
      if let textView, textView.window != nil, textView.isReachable(ignoringFade: false), !textView.isFirstResponder {
        _ = textView.becomeFirstResponder()
        return
      }
      await Task.yield()
      let retryView = scrollEdgeBridge.sendTransition.input as? ImagePasteTextView
      if let retryView, retryView.window != nil, retryView.isReachable(ignoringFade: false), !retryView.isFirstResponder {
        _ = retryView.becomeFirstResponder()
      }
      if !messageFieldFocused {
        withAnimation(composerFocusAnimation) {
          messageFieldFocused = true
        }
      }
    }
  }

  // MARK: Attachment menu

  var attachmentMenuOverlay: some View {
    AttachmentMenuMeasure(
      anchors: attachmentMenuAnchors,
      items: attachmentMenuItems
    )
    // Paste shows in the menu while the pasteboard holds an image.
    .task { await attachmentMenuPress.watchPasteboard() }
    .onChange(of: attachmentMenu) { _, phase in
      // Closed some other way (a request, dictation, typing): the sheet goes too.
      if phase == .closed {
        if photoSheet.isOpening {
          foldPhotoSheet()
        } else if photoSheet.isShown, !photoSheetFoldsToComposer {
          var still = Transaction()
          still.disablesAnimations = true
          withTransaction(still) {
            photoSheet.reset()
            photoSheetLandsOn = nil
          }
        }
        photoSheetKeepsMenu = false
      }
      guard phase == .closed, attachmentMenuRestoresFocus else { return }
      attachmentMenuRestoresFocus = false
      focusComposer()
    }
    .onChange(of: messageFieldFocused) { _, focused in
      // Typing comes before most holds on +: the recent strip's photos are
      // warm by then (first focus on this screen only).
      if focused { plusPhotos.primeOnIntent() }
      // Back from the photo sheet hands the keyboard back under the menu.
      if photoSheetKeepsMenu { return }
      // Typing takes the picker's place, like the keyboard replacing it.
      guard focused, attachmentMenu != .closed else { return }
      attachmentMenuRestoresFocus = false
      closeAttachmentMenu()
    }
    .onChange(of: store.hasPendingRequests) { _, pending in
      // A pending request dock takes the composer's place.
      if pending { attachmentMenu = .closed }
    }
    .onChange(of: store.isPreparingDictation || store.isDictating || store.dictationHold != nil) { _, dictating in
      // Dictation takes the composer: the menu gets out of its way.
      if dictating { closeModelPanels() }
      guard dictating, attachmentMenu != .closed else { return }
      attachmentMenuRestoresFocus = false
      closeAttachmentMenu()
    }
    .onChange(of: photoSelection.items) { _, _ in syncPickedPhotos() }
    .onChange(of: composerAttachmentIDs) { _, present in
      photoFlights.attachmentsChanged(store.pendingAttachments.map(\.id))
      for orphan in photoSelection.attachmentsChanged(present: present) {
        removeComposerAttachment(orphan)
      }
    }
    .onChange(of: imageImporter.isLoading) { _, loading in
      guard !loading else { return }
      // Whatever didn't land failed or was cancelled: deselect it.
      let unlanded = Set(photoSelection.selectedImages.map(\.id)).subtracting(composerAttachmentIDs)
      photoSelection.drop(unlanded)
    }
    .onChange(of: wantsLocationAttachment) { _, open in
      presentLocationAttachment(open)
    }
  }

  var composerAttachmentIDs: Set<UUID> {
    Set(store.pendingAttachments.map(\.id)).union(store.pendingFiles.map(\.id))
  }

  /// Camera, Photos, Files (when the server takes uploads), Location (one at a time), and Paste (when
  /// the pasteboard has an image).
  var attachmentMenuItems: [AttachmentMenuItem] {
    var items: [AttachmentMenuItem] = []
    if AttachmentMenuItem.cameraAvailable { items.append(.camera) }
    items.append(.photos)
    if store.supportsFileUploads { items.append(.files) }
    if !wantsLocationAttachment || keepingLocationRowWhileMenuCloses { items.append(.location) }
    if attachmentMenuPress.pasteboardHasImages { items.append(.paste) }
    return items
  }

  /// However the menu opened: its haptic and Paste row, and the newest
  /// photos for the sheet's first frame (first time on this screen only).
  func attachmentMenuOpened() {
    attachmentMenuPress.menuOpened()
    plusPhotos.primeOnIntent()
  }

  /// + opens the menu; the same button, now a ×, closes it (or the card).
  func toggleAttachmentMenu() {
    switch attachmentMenu {
    case .closed:
      if !photoSheet.isOpening {
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) {
          if photoSheet.isShown { photoSheet.reset() }
          photoSheetFoldsToComposer = false
        }
      }
      keepingLocationRowWhileMenuCloses = false
      modelListFocusRestore.cancel()
      attachmentMenuRestoresFocus = messageFieldFocused
      // This panel floats above the bar. Keep the field's responder and
      // expansion, so the keyboard and every control stay where they were.
      withAnimation(AttachmentMenuMotion.open(reduceMotion: reducedMotion)) { attachmentMenu = .menu }
      attachmentMenuOpened()
    case .menu, .photos:
      closeAttachmentMenu()
    }
  }

  func closeAttachmentMenu() {
    if photoSheet.isOpening { return closePhotoSheet() }
    if photoSheet.isShown, !photoSheetFoldsToComposer {
      var still = Transaction()
      still.disablesAnimations = true
      withTransaction(still) {
        photoSheet.reset()
        photoSheetLandsOn = nil
      }
    }
    withAnimation(AttachmentMenuMotion.close(reduceMotion: reducedMotion)) { attachmentMenu = .closed }
  }

  /// A + menu row tapped: tick on the tap (a slide-release ticks in the press).
  func tapAttachmentRow(_ item: AttachmentMenuItem) {
    attachmentMenuPress.rowTapped()
    chooseAttachment(item)
  }

  /// A row tapped, or released on after sliding a finger from +.
  func chooseAttachment(_ item: AttachmentMenuItem) {
    guard attachmentMenu == .menu, !photoSheet.isOpening else { return }
    switch item {
    case .camera:
      attachmentMenuRestoresFocus = false
      showsAttachmentCamera = true
      closeAttachmentMenu()
    case .files:
      attachmentMenuRestoresFocus = false
      showsFileImporter = true
      closeAttachmentMenu()
    case .photos:
      openPhotoSheet()
    case .location:
      attachmentMenuRestoresFocus = false
      keepingLocationRowWhileMenuCloses = true
      withAnimation(Motion.layout.animation(reduceMotion: reducedMotion)) {
        presentLocationAttachment(true)
        store.send(.locationTapped)
      }
      closeAttachmentMenu()
    case .paste:
      break
    }
  }
}
