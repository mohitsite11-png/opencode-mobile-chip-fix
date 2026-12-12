import AVFoundation
import ComposableArchitecture
import Photos
import SwiftUI
import UIKit

nonisolated enum PhotoSaveClientError: Error, Equatable, Sendable {
  case denied
}

nonisolated struct PhotoSaveClient: Sendable {
  var saveImage: @Sendable (UIImage) async throws -> Void = { _ in }
}

nonisolated extension PhotoSaveClient: DependencyKey {
  static let liveValue = Self(
    saveImage: { image in
      #if DEBUG
      let args = ProcessInfo.processInfo.arguments
      if let flagIndex = args.firstIndex(of: "-lab-photo-save"), flagIndex + 1 < args.count {
        if args[flagIndex + 1] == "deny" { throw PhotoSaveClientError.denied }
        return
      }
      #endif
      let current = PHPhotoLibrary.authorizationStatus(for: .addOnly)
      let status = current == .notDetermined ? await PHPhotoLibrary.requestAuthorization(for: .addOnly) : current
      guard status == .authorized || status == .limited else {
        throw PhotoSaveClientError.denied
      }
      try await PHPhotoLibrary.shared().performChanges {
        PHAssetChangeRequest.creationRequestForAsset(from: image)
      }
    }
  )

  static let testValue = Self()
}

nonisolated extension DependencyValues {
  var photoSave: PhotoSaveClient {
    get { self[PhotoSaveClient.self] }
    set { self[PhotoSaveClient.self] = newValue }
  }
}

nonisolated struct ImageShareClient: Sendable {
  var share: @MainActor @Sendable (UIImage, String) -> Void = { _, _ in }
}

nonisolated extension ImageShareClient: DependencyKey {
  static let liveValue = Self(
    share: { image, _ in
      guard let window = ActiveScene.window(UIApplication.shared.connectedScenes
        .compactMap({ $0 as? UIWindowScene })
        .filter({ $0.activationState == .foregroundActive })
        .flatMap(\.windows)
        .first(where: \.isKeyWindow)),
        var presenter = window.rootViewController
      else { return }
      while let presented = presenter.presentedViewController {
        presenter = presented
      }
      guard !(presenter is UIActivityViewController) else { return }
      let activity = UIActivityViewController(activityItems: [image], applicationActivities: nil)
      activity.popoverPresentationController?.sourceView = presenter.view
      activity.popoverPresentationController?.sourceRect = CGRect(
        x: presenter.view.bounds.maxX - 48,
        y: presenter.view.bounds.maxY - 48,
        width: 1,
        height: 1
      )
      presenter.present(activity, animated: true)
    }
  )

  static let testValue = Self()
}

nonisolated extension DependencyValues {
  var imageShare: ImageShareClient {
    get { self[ImageShareClient.self] }
    set { self[ImageShareClient.self] = newValue }
  }
}

/// Images to show full screen, opened on `id`.
struct TranscriptImagePreview: Identifiable {
  struct Page: Identifiable {
    let id: String
    var file: ViewerFile?
    var phase: ViewerFile.Phase = .opening
    var showsSource = false
    var image: UIImage?
    let label: String
    /// A line under the title, such as dimensions and size.
    var detail: String? = nil
    var mediaHash: String? = nil
    var name: String? = nil
    var isUnavailable: Bool = false
    /// A poster may be the flight image, never the source for movie markup.
    var isVideo = false
    var movieLease: ComposerMovieLease?
    var videoURL: URL?
    var videoAssetID: String?
    var imageSource: SessionVisualImageSource?
    var playback: FilePlayback? {
      if case let .ready(.player(playback), _) = phase { playback } else { nil }
    }
    var loadFailed: Bool = false
    /// The original didn't decode: `image` stays the row's thumbnail, which
    /// Draw on Image doesn't mark up.
    var originalFailed = false
    /// Set while `image` is its row's thumbnail: the bytes its original
    /// decodes from off the main actor (empty for a `media:` hash).
    var original: Data? = nil

    /// Keep immutable inline bytes after a successful decode; a distant page
    /// can then drop its UIImage without losing the original.
    private let reloadBytes: Data?

    fileprivate mutating func evictImage(server: OpenCodeServer?) {
      // A file path is not the snapshot the bento showed. Nor is a failed
      // original a replacement for the thumbnail we can still display.
      guard image != nil, file == nil, !isVideo, !isUnavailable, !originalFailed,
            original == nil, reloadBytes != nil || (mediaHash != nil && server != nil) || imageSource != nil else { return }
      image = nil
      original = reloadBytes
    }

    init(file: AgentFileReference, directory: String?) {
      self.init(id: file.zoomSourceID, image: nil, label: file.name, name: file.name)
      self.file = ViewerFile(reference: file, directory: directory)
      detail = self.file?.locationLabel
      isVideo = file.kind == .video
    }

    var canShareMovie: Bool {
      if case let .ready(_, url) = phase { file != nil || url != nil || playback != nil && videoAssetID != nil } else { false }
    }

    var isText: Bool { if case .ready(.text, _) = phase { true } else { false } }
    var isReady: Bool { if case .ready = phase { true } else { false } }
    var kind: AgentFileReference.Kind { isVideo ? .video : file?.reference.kind ?? .image }

    init(
      id: String,
      image: UIImage?,
      label: String,
      detail: String? = nil,
      mediaHash: String? = nil,
      name: String? = nil,
      isUnavailable: Bool = false,
      loadFailed: Bool = false,
      original: Data? = nil,
      reloadBytes: Data? = nil
    ) {
      self.id = id
      self.image = image
      self.label = label
      self.detail = detail
      self.mediaHash = mediaHash
      self.name = name
      self.isUnavailable = isUnavailable
      self.loadFailed = loadFailed
      self.reloadBytes = reloadBytes ?? original.flatMap { $0.isEmpty ? nil : $0 }
      self.original = original
    }
  }

  let id: String
  var pages: [Page]
  var server: OpenCodeServer? = nil

  init(file: AgentFileReference, server: OpenCodeServer, directory: String?) {
    self.init(id: file.zoomSourceID, pages: [Page(file: file, directory: directory)], server: server)
  }

  init(id: String, image: UIImage, label: String, server: OpenCodeServer? = nil) {
    self.id = id
    pages = [.init(id: id, image: image, label: label)]
    self.server = server
  }

  init(id: String, pages: [Page], server: OpenCodeServer? = nil) {
    self.id = id
    self.pages = pages
    self.server = server
  }

  init?(
    attachments: [OpenCodeImageAttachment],
    selectedID: String,
    label: String,
    server: OpenCodeServer? = nil
  ) {
    let items = attachments.compactMap { attachment -> (attachment: OpenCodeImageAttachment, image: UIImage?, original: Data?)? in
      let needsSnapshot = attachment.data.isEmpty && (server == nil || MediaReferenceResolver.isUnavailable(attachment, server: server))
      if let page = MediaReferenceResolver.viewerPage(id: attachment.id, data: attachment.data, mediaHash: attachment.mediaHash,
                                                     needsPixels: attachment.id == selectedID || needsSnapshot) {
        return (attachment, page.image, page.original)
      }
      if attachment.mediaHash != nil || attachment.isUnavailable {
        return (attachment, nil, nil)
      }
      return nil
    }
    guard items.contains(where: { $0.attachment.id == selectedID }) else { return nil }
    id = selectedID
    self.server = server
    pages = items.enumerated().map { index, item in
      let pageLabel = item.attachment.name ?? "\(label) \(index + 1) of \(items.count)"
      return .init(
        id: item.attachment.id,
        image: item.image,
        label: pageLabel,
        mediaHash: item.attachment.mediaHash,
        name: item.attachment.name,
        isUnavailable: item.attachment.isUnavailable || MediaReferenceResolver.isUnavailable(item.attachment, server: server),
        original: item.original, reloadBytes: item.attachment.data.isEmpty ? nil : item.attachment.data
      )
    }
  }
}

nonisolated extension TranscriptImagePreview.Page: Equatable {
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id
      && lhs.label == rhs.label
      && lhs.file == rhs.file && lhs.phase == rhs.phase && lhs.showsSource == rhs.showsSource
      && lhs.detail == rhs.detail
      && lhs.mediaHash == rhs.mediaHash
      && lhs.name == rhs.name
      && lhs.isUnavailable == rhs.isUnavailable
      && lhs.videoURL == rhs.videoURL && lhs.videoAssetID == rhs.videoAssetID && lhs.imageSource == rhs.imageSource
      && lhs.isVideo == rhs.isVideo
      && lhs.originalFailed == rhs.originalFailed
      && lhs.loadFailed == rhs.loadFailed
      && (lhs.original == nil) == (rhs.original == nil)
      // Identity, never pixels: encoding two images to compare them would
      // block the main actor. A new image is new pixels for the page to show.
      && (lhs.image === rhs.image || (lhs.image?.cgImage).map { $0 === rhs.image?.cgImage } == true)
  }

  /// A real file or attachment name to show at the top centre when controls
  /// are visible, or `nil` when `label` is a generic accessibility placeholder.
  var displayTitle: String? {
    if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
      return name
    }
    let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let lower = trimmed.lowercased()
    let placeholders: Set<String> = [
      "image",
      "photo",
      "attachment",
      "attached image",
      "tool image",
      "agent image preview",
      "diagram",
    ]
    if placeholders.contains(lower)
      || lower.hasPrefix("tool image ")
      || lower.hasPrefix("attached image ")
      || lower.hasPrefix("image ")
      || lower.hasPrefix("photo ")
      || lower.hasPrefix("attachment ")
      || lower.hasPrefix("diagram, ")
    {
      return nil
    }
    return trimmed
  }
}

nonisolated extension TranscriptImagePreview: Equatable {
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id && lhs.pages == rhs.pages && lhs.server == rhs.server
  }
}

@Reducer
struct FullscreenViewerFeature {
  nonisolated private enum CancelID: Hashable, Sendable {
    case pageLoad(String)
    case original(String)
    case file(String), export, frame
  }

  @ObservableState
  struct State: Equatable {
    var preview: TranscriptImagePreview
    var selectedID: String
    // Documents stay on the Back stack; only the active preview can be paged.
    var documents: [TranscriptImagePreview.Page] = []
    @Shared(.fileViewerWrapsLines) var wrapsLines = false
    var sharedMovie: SharedMovie?
    var shareURL: URL?
    var frameCaptureFailed = false
    var shareError: AgentFileError?
    var shareProgress: String?
    var isShowingControls = false
    var isSaving = false
    var isDismissed = false
    /// Pages can be taken out (a composer's pending photos).
    var allowsRemove = false
    /// The last page was removed: the viewer goes without flying home.
    var isDiscarded = false
    /// Draw on Image hands a marked-up copy to the opener's prompt
    /// (`addDrawing`).
    var allowsDrawing = false
    @Presents var drawing: ImageDrawingFeature.State?
    /// Add to Prompt landed: the viewer goes once the editor has.
    var closesAfterDrawing = false

    init(preview: TranscriptImagePreview, isShowingControls: Bool = false, allowsRemove: Bool = false, allowsDrawing: Bool = false) {
      self.preview = preview
      self.selectedID = preview.id
      let opening = preview.pages.first { $0.id == preview.id }
      self.isShowingControls = isShowingControls || opening?.isVideo == true || (opening?.file != nil && opening?.image == nil)
      self.allowsRemove = allowsRemove
      self.allowsDrawing = allowsDrawing
      evictDistantImages()
    }

    fileprivate mutating func evictDistantImages() {
      guard let selected = preview.pages.firstIndex(where: { $0.id == selectedID }) else { return }
      let server = preview.server
      for index in preview.pages.indices where abs(index - selected) > 1 && preview.pages[index].image != nil {
        preview.pages[index].evictImage(server: server)
      }
    }

    fileprivate func activeImageIndex(_ id: String) -> Int? {
      guard id == selectedID, !isDiscarded, !isDismissed else { return nil }
      return preview.pages.firstIndex { $0.id == id }
    }

    func filePage(at depth: Int) -> TranscriptImagePreview.Page? {
      if documents.indices.contains(depth) { return documents[depth] }
      return depth == documents.count ? selectedPage : nil
    }

    var selectedPage: TranscriptImagePreview.Page? {
      get { preview.pages.first { $0.id == selectedID } ?? preview.pages.first }
      set {
        guard let newValue else { return }
        guard let index = preview.pages.firstIndex(where: { $0.id == selectedID }) else { return }
        preview.pages[index] = newValue
      }
    }
  }

  enum Action: Equatable {
    case task
    case pageSelected(String)
    case openFile(AgentFileReference)
    case popToDepth(Int)
    case loadFile(confirmed: Bool)
    case fileUpdated(String, ViewerFile.Phase, export: Bool)
    case movieExported(String, SharedMovie?)
    case frameCaptured(String, UIImage?)
    case frameCaptureErrorDismissed
    case toggleSource, toggleWrap, shareDismissed, disappeared
    case retryPageTapped(String)
    case mediaLoaded(pageID: String, MediaReferenceLoadResult)
    case originalDecoded(pageID: String, UIImage?)
    case imageTapped
    case closeTapped
    case saveTapped
    case saveFinished(Bool)
    case shareTapped
    case removeTapped
    case drawTapped
    case drawing(PresentationAction<ImageDrawingFeature.Action>)
    case delegate(Delegate)

    enum Delegate: Equatable {
      /// The page's media is no longer wanted.
      case removed(String)
    }
  }

  @Dependency(\.photoLibrary) private var photos
  @Dependency(\.photoSave) private var photoSave
  @Dependency(\.imageShare) private var imageShare
  @Dependency(\.mediaReferenceClient) private var mediaReferences
  @Dependency(\.haptics) private var haptics

  private let sessionMedia: SessionVisualMedia?
  private let addDrawing: ImageDrawingFeature.Add

  /// `addDrawing` is the opener's prompt, for a viewer that `allowsDrawing`.
  init(addDrawing: ImageDrawingFeature.Add? = nil, sessionMedia: SessionVisualMedia? = nil) {
    self.sessionMedia = sessionMedia
    self.addDrawing = addDrawing ?? { _ in false }
  }

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .openFile(let reference):
        guard let document = state.selectedPage, let file = document.file, document.kind == .text else { return .none }
        let target = ViewerFile(reference: reference, directory: file.fileDirectory)
        let page = TranscriptImagePreview.Page(file: target)
        let next = sessionMedia?.preview(file: target) ?? .init(id: page.id, pages: [page], server: state.preview.server)
        state.documents.append(document)
        state.preview = next
        state.selectedID = next.id
        state.isShowingControls = true
        return loadSelected(in: &state)

      case .popToDepth(let depth):
        guard state.documents.indices.contains(depth) else { return .none }
        let leaving = leavePage(in: &state)
        let document = state.documents[depth]
        state.documents.removeLast(state.documents.count - depth)
        state.preview = .init(id: document.id, pages: [document], server: state.preview.server)
        state.selectedID = document.id
        state.isShowingControls = true
        return leaving

      case .loadFile(let confirmed):
        return loadFile(state: &state, confirmed: confirmed)

      case let .fileUpdated(id, phase, export):
        guard let page = state.selectedPage, page.id == id, !state.isDiscarded else { return .none }
        if export {
          switch phase {
          case let .downloading(received, expected): state.shareProgress = ViewerFile.progressText(received: received, expected: expected)
          case let .ready(_, url):
            if case let .ready(content, _) = page.phase { state.selectedPage?.phase = .ready(content, localURL: url) }
            state.shareURL = url
            state.shareProgress = nil
          case .failed(let error):
            state.shareError = error
            state.shareProgress = nil
          default: break
          }
        } else {
          if page.file?.reference.movieBlob != nil, phase == .failed(.notFound) { state.selectedPage?.isUnavailable = true }
          state.selectedPage?.phase = phase
          if case let .ready(.image(image), _) = phase { state.selectedPage?.image = image }
        }
        return .none

      case .toggleSource:
        state.selectedPage?.showsSource.toggle()
        return .none
      case .toggleWrap:
        state.$wrapsLines.withLock { $0.toggle() }
        return .none
      case .shareDismissed:
        state.sharedMovie = nil
        state.shareURL = nil
        state.shareError = nil
        return .none
      case .disappeared:
        // A cover can also make the viewer disappear. It must keep the
        // original alive until the editor returns.
        guard state.drawing == nil, let id = state.selectedPage?.id else { return .none }
        if case .ready(.player, _) = state.selectedPage?.phase { state.selectedPage?.phase = .opening }
        return .merge(.cancel(id: CancelID.file(id)), .cancel(id: CancelID.export), .cancel(id: CancelID.frame))

      case .task:
        return loadSelected(in: &state)

      case let .pageSelected(id):
        guard id != state.selectedID, state.preview.pages.contains(where: { $0.id == id }) else { return .none }
        let leaving = leavePage(in: &state)
        state.selectedID = id
        state.evictDistantImages()
        if state.selectedPage?.isVideo == true { state.isShowingControls = true }
        return .merge(leaving, loadSelected(in: &state))

      case let .retryPageTapped(id):
        guard state.selectedID == id else { return .none }
        state.selectedPage?.loadFailed = false
        return loadSelected(in: &state)

      case let .mediaLoaded(pageID, result):
        guard let index = state.activeImageIndex(pageID) else { return .none }
        switch result {
        case let .loaded(data):
          let hash = state.preview.pages[index].mediaHash
          if let image = CachedImage.decoded(id: pageID, data: data, mediaHash: hash) ?? UIImage(data: data) {
            state.preview.pages[index].image = image
            state.preview.pages[index].isUnavailable = false
            state.preview.pages[index].loadFailed = false
          } else {
            state.preview.pages[index].loadFailed = true
          }
        case .unavailable:
          state.preview.pages[index].isUnavailable = true
          state.preview.pages[index].loadFailed = false
        case .failed:
          state.preview.pages[index].loadFailed = true
        }
        return .none

      case let .originalDecoded(pageID, image):
        guard let index = state.activeImageIndex(pageID) else { return .none }
        // Same point size as the thumbnail it replaces, so nothing moves.
        if let image {
          state.preview.pages[index].image = image
          state.preview.pages[index].originalFailed = false
        } else {
          state.preview.pages[index].originalFailed = true
        }
        if image == nil && state.preview.pages[index].image == nil { state.preview.pages[index].loadFailed = true }
        if image != nil || state.preview.pages[index].image != nil { state.preview.pages[index].original = nil }
        return .none

      case .imageTapped:
        state.isShowingControls.toggle()
        return .none

      case .closeTapped:
        state.isDismissed = true
        return .none

      case .saveTapped:
        guard !state.isSaving, let page = state.selectedPage, !page.isVideo, let shown = page.image else { return .none }
        state.isSaving = true
        let server = state.preview.server
        return .run { [photoSave] send in
          do {
            try await photoSave.saveImage(await Self.exported(page, shown: shown, server: server))
            await send(.saveFinished(true))
          } catch {
            let nsError = error as NSError
            AppLog.app.error("Photo save failed: \(nsError.domain) code=\(nsError.code)")
            await send(.saveFinished(false))
          }
        }

      case let .saveFinished(saved):
        state.isSaving = false
        haptics.play(saved ? .success : .error)
        return .none

      case .shareTapped:
        if let page = state.selectedPage, page.file != nil || page.isVideo {
          guard state.shareProgress == nil else { return .none }
          if case let .ready(_, url?) = page.phase {
            state.shareURL = url
            return .none
          }
          if page.file == nil, page.videoAssetID != nil, let playback = page.playback {
            state.shareProgress = "Preparing movie…"
            return .run { @MainActor [id = page.id] send in
              guard let item = playback.player.currentItem else { await send(.movieExported(id, nil)); return }
              let movie = try? await SharedMovie.export(item)
              try Task.checkCancellation()
              await send(.movieExported(id, movie))
            }.cancellable(id: CancelID.export, cancelInFlight: true)
          }
          guard page.file != nil, page.isReady || page.image != nil else { return .none }
          return loadFile(state: &state, export: true)
        }
        guard let page = state.selectedPage, !page.isVideo, let shown = page.image else { return .none }
        let server = state.preview.server
        return .run { [imageShare] _ in
          await imageShare.share(await Self.exported(page, shown: shown, server: server), page.label)
        }

      case let .movieExported(id, movie):
        guard state.selectedID == id, !state.isDiscarded else { return .none }
        state.shareProgress = nil
        state.sharedMovie = movie
        state.shareURL = movie?.url
        if movie == nil { state.shareError = .unreadable }
        return .none

      case .removeTapped:
        guard state.allowsRemove, !state.isDiscarded,
              let index = state.preview.pages.firstIndex(where: { $0.id == state.selectedID })
        else { return .none }
        let leaving = leavePage(in: &state)
        var pages = state.preview.pages
        let removed = pages.remove(at: index)
        if pages.isEmpty {
          state.isDiscarded = true
        } else {
          state.preview = TranscriptImagePreview(id: state.preview.id, pages: pages, server: state.preview.server)
          state.selectedID = pages[min(index, pages.count - 1)].id
          state.evictDistantImages()
        }
        let load = state.isDiscarded ? Effect<Action>.none : loadSelected(in: &state)
        return .merge(leaving, .concatenate(.send(.delegate(.removed(removed.id))), load))

      case .drawTapped:
        if let page = state.selectedPage, page.isVideo {
          guard state.allowsDrawing, let playback = page.playback,
                playback.player.currentItem?.status == .readyToPlay else { return .none }
          return .run { [id = page.id] send in
            let image: UIImage?
            do { image = try await VideoFrameCapture.capture(from: playback.player) }
            catch is CancellationError { return }
            catch { image = nil }
            try Task.checkCancellation()
            await send(.frameCaptured(id, image))
          }.cancellable(id: CancelID.frame, cancelInFlight: true)
        }
        // On the decoded original, never the row's thumbnail.
        guard state.allowsDrawing, let page = state.selectedPage, page.kind == .image, page.original == nil,
              !page.originalFailed, let image = page.image
        else { return .none }
        state.drawing = ImageDrawingFeature.State(image: image)
        return .none

      case let .frameCaptured(id, image):
        guard state.selectedPage?.id == id, state.selectedPage?.playback != nil, !state.isDismissed else { return .none }
        if let image {
          state.drawing = .init(image: image)
        } else {
          state.frameCaptureFailed = true
          haptics.play(.error)
        }
        return .none

      case .frameCaptureErrorDismissed:
        state.frameCaptureFailed = false
        return .none

      case .drawing(.presented(.delegate(.added))):
        state.closesAfterDrawing = true
        return .none

      case .drawing, .delegate:
        return .none
      }
    }
    .ifLet(\.$drawing, action: \.drawing) {
      ImageDrawingFeature(add: addDrawing)
    }
  }

  private func leavePage(in state: inout State) -> Effect<Action> {
    let id = state.selectedID
    if state.selectedPage?.playback != nil || state.selectedPage?.isReady == false {
      state.selectedPage?.phase = .opening
    }
    state.shareProgress = nil
    return .merge(.cancel(id: CancelID.file(id)), .cancel(id: CancelID.export), .cancel(id: CancelID.frame),
                  .cancel(id: CancelID.original(id)), .cancel(id: CancelID.pageLoad(id)))
  }

  private func loadSelected(in state: inout State) -> Effect<Action> {
    guard let page = state.selectedPage, !page.isUnavailable else { return .none }
    if page.file != nil, page.image == nil || page.isVideo {
      return page.phase == .opening ? loadFile(state: &state) : .none
    }
    if page.isVideo {
      guard page.playback == nil, !page.loadFailed else { return .none }
      return .run { @MainActor [photos] send in
        let item: AVPlayerItem?
        if let url = page.videoURL { item = AVPlayerItem(url: url) }
        else if let asset = page.videoAssetID { item = await photos.playerItem(asset) }
        else { item = nil }
        try Task.checkCancellation()
        guard let item else { await send(.fileUpdated(page.id, .failed(.unreadable), export: false)); return }
        let source = (item.asset as? AVURLAsset)?.url
        let url = page.videoURL ?? (source?.isFileURL == true && item.videoComposition == nil ? source : nil)
        await send(.fileUpdated(page.id, .ready(.player(FilePlayback(player: AVPlayer(playerItem: item))), localURL: url), export: false))
      }.cancellable(id: CancelID.file(page.id), cancelInFlight: true)
    }
    if let source = page.imageSource, page.image == nil, !page.loadFailed {
      return .run { [server = state.preview.server] send in
        let image = await source.load(server: server)
        try Task.checkCancellation()
        await send(.originalDecoded(pageID: page.id, image))
      }.cancellable(id: CancelID.original(page.id), cancelInFlight: true)
    }
    if page.original != nil { return page.loadFailed ? .none : decodeOriginal(id: page.id, in: state) }
    return loadPageIfNeeded(id: page.id, in: &state)
  }

  private func loadFile(state: inout State, confirmed: Bool = false, export: Bool = false) -> Effect<Action> {
    guard let page = state.selectedPage, let file = page.file, let server = state.preview.server else { return .none }
    let confirmedSize: Int64?
    if confirmed {
      guard case let .confirmLarge(size) = page.phase else { return .none }
      confirmedSize = size
    } else { confirmedSize = nil }
    if export { state.shareProgress = "Downloading…" } else { state.selectedPage?.phase = .opening }
    return .run { send in
      for await phase in file.phases(server: server, confirmedSize: confirmedSize, export: export) {
        await send(.fileUpdated(page.id, phase, export: export))
      }
    }
    .cancellable(id: export ? CancelID.export : CancelID.file(page.id), cancelInFlight: true)
  }

  /// A page opened on its row's thumbnail takes its original once decoded.
  private func decodeOriginal(id: String, in state: State) -> Effect<Action> {
    guard let page = state.preview.pages.first(where: { $0.id == id }), let data = page.original else { return .none }
    let server = state.preview.server
    return .run { send in
      let image = await MediaReferenceResolver.original(data: data, mediaHash: page.mediaHash, server: server)
      try Task.checkCancellation()
      await send(.originalDecoded(pageID: id, image))
    }
    .cancellable(id: CancelID.original(id), cancelInFlight: true)
  }

  /// Save and Share take the original, even before the page shows it.
  private static func exported(_ page: TranscriptImagePreview.Page, shown: UIImage, server: OpenCodeServer?) async -> UIImage {
    guard let data = page.original else { return shown }
    return await MediaReferenceResolver.original(data: data, mediaHash: page.mediaHash, server: server) ?? shown
  }

  private func loadPageIfNeeded(id: String, in state: inout State) -> Effect<Action> {
    guard let index = state.preview.pages.firstIndex(where: { $0.id == id }) else { return .none }
    let page = state.preview.pages[index]
    guard page.image == nil, !page.isUnavailable, !page.loadFailed, let hash = page.mediaHash else {
      return .none
    }
    state.preview.pages[index].loadFailed = false
    guard let server = state.preview.server else {
      if let data = mediaReferences.cachedData(hash),
         let image = CachedImage.decoded(id: id, data: data, mediaHash: hash) ?? UIImage(data: data) {
        state.preview.pages[index].image = image
      } else {
        state.preview.pages[index].isUnavailable = true
      }
      return .none
    }
    return .run { [mediaReferences] send in
      let result = await mediaReferences.load(server, hash: hash)
      try Task.checkCancellation()
      await send(.mediaLoaded(pageID: id, result))
    }
    .cancellable(id: CancelID.pageLoad(id), cancelInFlight: true)
  }
}

/// Transcript images, full screen: swipe between them, pinch or double-tap
/// to zoom, single-tap to toggle controls, drag down to put them back.
struct FullscreenViewer: View {
  let viewer: MediaViewerState
  @Bindable private var store: StoreOf<FullscreenViewerFeature>
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  init(store: StoreOf<FullscreenViewerFeature>, viewer: MediaViewerState) {
    self.viewer = viewer
    self.store = store
    viewer.statusBarHidden = !(store.isShowingControls || UIAccessibility.isVoiceOverRunning)
    let source = store.documents.first ?? store.selectedPage
    viewer.show(sourceID: source?.id, image: source?.image)
  }

  static func controlsAreVisible(isShowingControls: Bool, voiceOver: Bool, chromeHidden: Bool) -> Bool {
    (isShowingControls || voiceOver) && !chromeHidden
  }

  private var controlsVisible: Bool {
    Self.controlsAreVisible(isShowingControls: store.isShowingControls, voiceOver: voiceOver, chromeHidden: viewer.chromeHidden)
  }

  var body: some View {
    Group {
      if !store.allowsRemove, !store.documents.isEmpty || store.preview.pages.count == 1,
         let root = store.state.filePage(at: 0), root.file?.reference.zoomSourceID == root.id {
        NavigationStack(path: Binding(
          get: { Array(store.documents.indices) },
          set: { store.send(.popToDepth($0.count)) }
        )) {
          filePage(root, isRoot: true)
            .navigationDestination(for: Int.self) { index in
              if let page = store.state.filePage(at: index + 1) {
                filePage(page, isRoot: false, pagesVisuals: index + 1 == store.documents.count && store.preview.pages.count > 1)
              }
            }
        }
        .accessibilityIdentifier("agent-file-viewer")
      } else {
        gallery
      }
    }
    .task { await store.send(.task).finish() }
    .onDisappear { store.send(.disappeared) }
    .background(ActivitySharePresenter(file: store.shareURL) { store.send(.shareDismissed) })
    .alert("Couldn’t Share File", isPresented: Binding(
      get: { store.shareError != nil }, set: { if !$0 { store.send(.shareDismissed) } }
    )) { Button("OK", role: .cancel) {} } message: { Text(store.shareError?.detail ?? "") }
    .alert("Couldn’t capture frame", isPresented: Binding(
      get: { store.frameCaptureFailed }, set: { if !$0 { store.send(.frameCaptureErrorDismissed) } }
    )) { Button("OK", role: .cancel) {} }
    // The image flies home from the viewer, never from under the editor.
    .fullScreenCover(item: $store.scope(\.drawing, action: \.drawing), onDismiss: {
      if store.closesAfterDrawing { viewer.dismiss() }
    }) { drawing in
      ImageDrawingEditor(store: drawing)
    }
    .onChange(of: store.selectedID) { _, id in
      if let root = store.documents.first { viewer.show(sourceID: root.id, image: root.image) }
      else { viewer.show(sourceID: id, image: store.selectedPage?.image) }
    }
    .onChange(of: store.selectedPage?.image.map(ObjectIdentifier.init)) { _, _ in
      if store.documents.isEmpty { viewer.show(sourceID: store.selectedID, image: store.selectedPage?.image) }
    }
    .onChange(of: store.isShowingControls || voiceOver, initial: true) { _, showing in
      viewer.setStatusBarHidden(!showing)
    }
    .onChange(of: store.isDismissed) { _, dismissed in
      if dismissed { viewer.dismiss() }
    }
    .onChange(of: store.isDiscarded) { _, discarded in
      if discarded { viewer.discard() }
    }
  }

  private typealias Page = TranscriptImagePreview.Page

  private func filePage(_ page: Page, isRoot: Bool, pagesVisuals: Bool = false) -> some View {
    let background: Color = page.kind.isMedia ? (isRoot ? .clear : .black) : ThemePalette.canvas
    return Group {
      if pagesVisuals {
        pager(tracksFlight: false)
      } else if page.isUnavailable {
        MediaAttachmentUnavailableView(name: page.name)
      } else if let image = page.image {
        zoom(image, page: page, tracksFlight: isRoot)
          .ignoresSafeArea()
          .accessibilityIdentifier("agent-file-image")
      } else if let file = page.file, let server = store.preview.server {
        fileContent(page, file: file, server: server)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(background)
    .containerBackground(background, for: .navigation)
    .transformEnvironment(\.colorScheme) { if page.kind.isMedia { $0 = .dark } }
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .principal) { title(page) }
      if isRoot { ToolbarItem(placement: .cancellationAction) { close(isFile: true) } }
      ToolbarItemGroup(placement: .primaryAction) { actions(page) }
    }
    .toolbar(controlsVisible ? .visible : .hidden, for: .navigationBar)
  }

  private func fileContent(_ page: Page, file: ViewerFile, server: OpenCodeServer) -> some View {
    FileContent(file: file, server: server, phase: page.phase, showsSource: page.showsSource, wrapsLines: store.wrapsLines,
                retry: { store.send(.loadFile(confirmed: false)) }, confirm: { store.send(.loadFile(confirmed: true)) },
                open: { store.send(.openFile($0)) }, onZoomChange: { if store.selectedPage?.id == page.id { viewer.isZoomed = $0 } })
  }

  private func pager(tracksFlight: Bool) -> some View {
    TabView(selection: $store.selectedID.sending(\.pageSelected)) {
      ForEach(store.preview.pages) { page in
        // Tag a stable page, not the conditional child that changes from
        // a loading indicator to the image during the swipe.
        ZStack {
          if !page.isUnavailable, let file = page.file, let server = store.preview.server, page.isVideo || page.image == nil {
            fileContent(page, file: file, server: server)
          } else if let playback = page.playback {
            VideoPage(player: playback.player, onZoomChange: { if store.selectedID == page.id { viewer.isZoomed = $0 } })
          } else if let image = page.image {
            zoom(image, page: page, tracksFlight: tracksFlight)
          } else {
            Group {
              if page.isUnavailable || page.loadFailed || page.phase == .failed(.unreadable) {
                MediaAttachmentUnavailableView(name: page.name ?? page.displayTitle,
                  onRetry: page.loadFailed ? { store.send(.retryPageTapped(page.id)) } : nil, isTransientFailure: page.loadFailed)
              } else {
                ProgressView().tint(.white)
              }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(.rect)
            .onTapGesture { store.send(.imageTapped) }
          }
        }
        .tag(page.id)
      }
    }
    .tabViewStyle(.page(indexDisplayMode: .never))
    .ignoresSafeArea()
    .accessibilityIdentifier("image-gallery")
  }

  private var gallery: some View {
    pager(tracksFlight: true)
    .overlay(alignment: .topLeading) {
      if controlsVisible {
        close(isFile: store.selectedPage.map { !store.allowsRemove && $0.id == $0.file?.reference.zoomSourceID } ?? false)
          .buttonStyle(.glass)
          .buttonBorderShape(.circle)
          .controlSize(.large)
          .padding(.leading, 16)
          .padding(.top, 8)
      }
    }
    .overlay(alignment: .top) {
      if controlsVisible, let page = store.selectedPage {
        title(page).frame(minHeight: 44).padding(.horizontal, 76).padding(.top, 8).allowsHitTesting(false)
      }
    }
    .overlay(alignment: .bottomTrailing) {
      if controlsVisible, let page = store.selectedPage {
        HStack(spacing: 4) { actions(page) }
          .foregroundStyle(.white)
          .buttonStyle(.plain)
          .padding(.horizontal, 6)
          .frame(height: 48)
          .openCodeGlass(in: .capsule, interactive: true) // tap-target: ok individual 44 pt controls
          .padding([.bottom, .trailing], 16)
      }
    }
    .overlay(alignment: .bottomLeading) {
      if controlsVisible, store.allowsRemove {
        Button("Remove", systemImage: "trash", role: .destructive) { store.send(.removeTapped) }
          .labelStyle(.iconOnly)
          .foregroundStyle(.red)
          .buttonStyle(.glass)
          .buttonBorderShape(.circle)
          .controlSize(.large)
          .disabled(store.isDiscarded)
          .accessibilityIdentifier("image-gallery-remove")
          .padding([.bottom, .leading], 16)
      }
    }
    .animation(Motion.swap.animation(controlsVisible ? .enter : .exit, reduceMotion: reduceMotion), value: controlsVisible)
    .environment(\.colorScheme, .dark)
  }

  private func zoom(_ image: UIImage, page: Page, tracksFlight: Bool) -> some View {
    let selected = page.id == store.selectedPage?.id
    return ZoomableImagePage(image: image, label: page.label, isSelected: selected,
      isHidden: selected && tracksFlight && viewer.mediaHidden,
      onSingleTap: { store.send(.imageTapped) },
      onZoomChange: { if selected { viewer.isZoomed = $0 } },
      onFrame: { if tracksFlight { viewer.mediaFrames[page.id] = $0 } })
  }

  private func title(_ page: Page) -> some View {
    VStack(spacing: 1) {
      if let title = page.displayTitle {
        Text(title).font(page.file == nil ? .subheadline.weight(.medium) : .headline)
          .truncationMode(.middle).accessibilityIdentifier("image-gallery-title")
      }
      if let detail = page.detail {
        Text(detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
          .accessibilityIdentifier("image-gallery-detail")
      }
    }
    .lineLimit(1)
    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    .accessibilityElement(children: .contain)
  }

  private func close(isFile: Bool) -> some View {
    Button { store.send(.closeTapped) } label: {
      if isFile { Text("Done") } else { Label("Close", systemImage: "xmark").labelStyle(.iconOnly) }
    }
    .accessibilityIdentifier(isFile ? "agent-file-done" : "image-gallery-close")
  }

  @ViewBuilder private func actions(_ page: Page) -> some View {
    let file = page.file != nil
    if case .ready(.markdown, _) = page.phase {
      button(page.showsSource ? "Show Preview" : "Show Source", page.showsSource ? "doc.richtext" : "chevron.left.forwardslash.chevron.right", .toggleSource)
        .accessibilityIdentifier("agent-file-source-toggle")
    }
    if page.showsSource || page.isText {
      button(store.wrapsLines ? "Don’t Wrap Lines" : "Wrap Lines", store.wrapsLines ? "arrow.left.and.right.text.vertical" : "text.word.spacing", .toggleWrap)
    }
    if store.allowsDrawing, (page.kind == .image && (!file || page.image != nil)) || page.playback != nil && page.isVideo {
      button("Draw on Image", "pencil.tip.crop.circle", .drawTapped)
        .disabled(page.isVideo ? page.playback?.isItemReady != true : page.original != nil || page.originalFailed || page.image == nil)
        .accessibilityIdentifier("image-gallery-draw")
    }
    if !page.isVideo && (!file || page.kind == .image && page.id != page.file?.reference.zoomSourceID) {
      button("Save to Photos", "square.and.arrow.down", .saveTapped)
        .disabled(store.isSaving || page.image == nil)
        .accessibilityIdentifier("image-gallery-save")
    }
    if let progress = store.shareProgress {
      ProgressView().accessibilityLabel("Downloading to share").accessibilityValue(progress)
        .accessibilityIdentifier("agent-file-share-progress")
    } else if !file || page.isReady || page.image != nil {
      button("Share", "square.and.arrow.up", .shareTapped)
        .disabled(page.isVideo ? !page.canShareMovie : !file && page.image == nil)
        .accessibilityIdentifier(file ? "agent-file-share" : "image-gallery-share")
    }
  }

  private func button(_ label: String, _ symbol: String, _ action: FullscreenViewerFeature.Action) -> some View {
    Button { store.send(action) } label: {
      Image(systemName: symbol).font(.body.weight(.medium)).openCodeTapTarget()
    }
    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    .accessibilityLabel(label)
    .accessibilityShowsLargeContentViewer { Label(label, systemImage: symbol) }
  }
}
