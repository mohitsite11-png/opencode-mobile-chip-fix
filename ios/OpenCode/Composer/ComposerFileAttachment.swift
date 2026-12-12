import ComposableArchitecture
import Foundation
import UIKit

/// A file the model receives as a path on the server rather than inline
/// bytes. Same shape as desktop's `PromptAttachmentReference`, which travels
/// in a prompt's `metadata.attachments`.
nonisolated struct OpenCodeFileReference: Equatable, Hashable, Codable, Sendable {
  var name: String
  var mime: String
  var path: String
}

/// How desktop folds path attachments into a prompt
/// (packages/app/src/composer/request.ts, comment-note.ts): the model reads a
/// reference line per file, while clients render `displayText` and chips.
nonisolated enum OpenCodePromptPresentation {
  static func referenceLine(_ file: OpenCodeFileReference) -> String {
    "Attached file: `\(file.path)`"
  }

  /// The model-visible text: the typed text, then one reference line per file.
  static func modelText(_ text: String, files: [OpenCodeFileReference]) -> String {
    let typed = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [text]
    return (typed + files.map(referenceLine)).joined(separator: "\n")
  }

  /// Reads `metadata.attachments`, skipping malformed entries like desktop does.
  static func files(in metadata: [String: OpenCodeJSONValue]?) -> [OpenCodeFileReference] {
    guard case let .array(items)? = metadata?["attachments"] else { return [] }
    return items.compactMap { item in
      guard let object = item.object,
            let name = object["name"]?.string,
            let mime = object["mime"]?.string,
            let path = object["path"]?.string else { return nil }
      return OpenCodeFileReference(name: name, mime: mime, path: path)
    }
  }

  /// The text a client shows: the model text without its reference lines.
  /// Stripping the exact lines (rather than trusting `displayText`) keeps any
  /// other model-visible notes, such as desktop review comments, readable.
  static func displayText(_ text: String, files: [OpenCodeFileReference]) -> String {
    guard !files.isEmpty else { return text }
    let references = Set(files.map(referenceLine))
    return text.components(separatedBy: "\n")
      .filter { !references.contains($0) }
      .joined(separator: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// A file shown on a sent user message: a path reference, or an inline
/// non-image file such as a PDF the model reads natively.
nonisolated struct OpenCodeTranscriptFile: Equatable, Codable, Identifiable, Sendable {
  var id: String
  var name: String
  var mime: String
  var path: String?
  /// An inline plain-text file's contents: a Pasted Text card (`PastedText`).
  var text: String? = nil
  /// The card's summary, computed once with `text`.
  var pasted: PastedTextSummary? = nil
  var mediaHash: String? = nil
  var byteCount: Int64? = nil
  var isUnavailable: Bool = false

  init(
    id: String,
    name: String,
    mime: String,
    path: String? = nil,
    text: String? = nil,
    pasted: PastedTextSummary? = nil,
    mediaHash: String? = nil,
    byteCount: Int64? = nil,
    isUnavailable: Bool = false
  ) {
    self.id = id
    self.name = name
    self.mime = mime
    self.path = path
    self.text = text
    self.pasted = pasted ?? text.map(PastedTextSummary.init)
    self.mediaHash = mediaHash
    self.byteCount = byteCount
    self.isUnavailable = isUnavailable
  }

  /// A transcript cached before summaries existed gets its summary as it loads.
  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      id: try container.decode(String.self, forKey: .id),
      name: try container.decode(String.self, forKey: .name),
      mime: try container.decode(String.self, forKey: .mime),
      path: try container.decodeIfPresent(String.self, forKey: .path),
      text: try container.decodeIfPresent(String.self, forKey: .text),
      pasted: try container.decodeIfPresent(PastedTextSummary.self, forKey: .pasted),
      mediaHash: try container.decodeIfPresent(String.self, forKey: .mediaHash),
      byteCount: try container.decodeIfPresent(Int64.self, forKey: .byteCount),
      isUnavailable: try container.decodeIfPresent(Bool.self, forKey: .isUnavailable) ?? false
    )
  }

  var typeLabel: String {
    if isUnavailable { return "Media unavailable" }
    return AttachmentFileType.label(name: name, mime: mime)
  }
  var symbolName: String {
    if isUnavailable { return "exclamationmark.triangle" }
    return AttachmentFileType.symbolName(name: name, mime: mime)
  }
}

nonisolated enum OpenCodeUploadEvent: Equatable, Sendable {
  case progress(sent: Int64)
  /// The absolute path the server wrote.
  case finished(path: String)
}

/// One composer file chip. Images keep their inline path; everything else
/// uploads to the server and is sent as a path reference once it lands.
nonisolated struct ComposerFileAttachment: Equatable, Identifiable, Sendable {
  enum Status: Equatable, Sendable {
    case uploading(sent: Int64)
    case uploaded(path: String)
    case failed(String)
  }

  var id: UUID
  var name: String
  var mime: String
  var size: Int64
  var localURL: URL
  var status: Status

  init(_ file: ComposerStagedFile, status: Status = .uploading(sent: 0)) {
    id = file.id
    name = file.name
    mime = file.mime
    size = file.size
    localURL = file.url
    self.status = status
  }

  /// A file already on the server, as a sent message references it.
  init(uploaded reference: OpenCodeFileReference) {
    self.init(id: UUID(), uploaded: reference)
  }

  init(id: UUID, uploaded reference: OpenCodeFileReference) {
    self.id = id
    name = reference.name
    mime = reference.mime
    size = 0
    localURL = URL(fileURLWithPath: reference.path)
    status = .uploaded(path: reference.path)
  }

  var reference: OpenCodeFileReference? {
    guard case let .uploaded(path) = status else { return nil }
    return OpenCodeFileReference(name: name, mime: mime, path: path)
  }

  var isUploading: Bool {
    if case .uploading = status { return true }
    return false
  }

  var isFailed: Bool {
    if case .failed = status { return true }
    return false
  }

  /// 0…1, for the chip's progress bar.
  var progress: Double {
    switch status {
    case let .uploading(sent): size > 0 ? min(1, Double(sent) / Double(size)) : 0
    case .uploaded: 1
    case .failed: 0
    }
  }
}

@Reducer
struct ComposerAttachmentsFeature {
  @ObservableState
  struct State: Equatable {
    var pendingAttachments: [OpenCodeOutgoingAttachment] = []
    /// Non-image files staged for upload or already uploaded for the next send.
    var pendingFiles: [ComposerFileAttachment] = []
    /// A location from the + menu, waiting to go with the next message.
    var pendingLocation: SharedLocation?
    /// The + menu's Location is finding the phone.
    var isLocating = false
    /// Why the last Location couldn't be shared, until dismissed.
    var locationError: String?
    /// Send was tapped while files were still uploading; the message goes
    /// with this delivery once they land.
    var sendAfterUploads: OpenCodeDelivery?
    /// Shared files absorbed into this composer whose uploads haven't started.
    var unstartedUploadIDs: [UUID] = []
    /// The composer as an undo/revert left it, plus the pre-undo snapshot
    /// that Undo/Redo restores when the reverted draft is still untouched.
    var undoSnapshot: SessionFeature.State.UndoSnapshot?

    var isUploadingFiles: Bool { pendingFiles.contains(where: \.isUploading) }
    var isWaitingForUploads: Bool { sendAfterUploads != nil }
    var hasContent: Bool {
      !pendingAttachments.isEmpty || !pendingFiles.isEmpty || pendingLocation != nil
    }
  }

  enum Action: Equatable {
    case attachmentAdded(OpenCodeOutgoingAttachment)
    /// One the person already confirmed (Add answered the press), landing
    /// without a haptic of its own: one haptic per Add, not one per photo.
    case attachmentLanded(OpenCodeOutgoingAttachment)
    case attachmentRemoved(Int)
    /// Draw on Image's image, for the session whose viewer it came from
    /// (`from`). It lands like a pasted image, or not at all once that
    /// session's screen has gone.
    case drawingAdded(OpenCodeOutgoingAttachment, from: SessionFeature.State.TaskIdentity)
    case filesStaged([ComposerStagedFile])
    case fileUploadProgress(id: UUID, sent: Int64)
    case fileUploadFinished(id: UUID, Result<String, OpenCodeClientError>)
    case fileRetryTapped(UUID)
    case fileRemoved(UUID)
    /// The + menu's Location: find the phone and attach it to the composer.
    case locationTapped
    case locationResponse(Result<SharedLocation, LocationClientError>)
    case locationRemoved
    case locationErrorDismissed
    case locationSettingsTapped
    /// Starts uploads for shared files absorbed into the composer.
    case queuedUploadsStarted
  }

  nonisolated private enum CancelID: Hashable, Sendable {
    case location
    case upload(UUID)
  }

  @Dependency(\.location) var location
  @Dependency(\.openURL) var openURL
  @Dependency(\.haptics) var haptics

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case let .attachmentRemoved(index):
        guard state.pendingAttachments.indices.contains(index) else { return .none }
        state.pendingAttachments.remove(at: index)
        // Kit: “there should be haptics on closing these guys”.
        haptics.play(.lightTap)
        return .none

      case .locationTapped:
        guard !state.isLocating else { return .none }
        state.isLocating = true
        state.locationError = nil
        let location = location
        return .run { send in
          do {
            let found = try await location.current()
            await location.prefetchCompactSnapshot(found)
            await send(.locationResponse(.success(found)))
          } catch let error as LocationClientError {
            await send(.locationResponse(.failure(error)))
          } catch {
            await send(.locationResponse(.failure(.unavailable)))
          }
        }
        .cancellable(id: CancelID.location, cancelInFlight: true)

      case let .locationResponse(.success(found)):
        guard state.isLocating else { return .none }
        state.isLocating = false
        state.pendingLocation = found
        haptics.play(.success)
        return .none

      case let .locationResponse(.failure(error)):
        guard state.isLocating else { return .none }
        state.isLocating = false
        state.locationError = error.localizedDescription
        haptics.play(.error)
        return .none

      case .locationRemoved:
        state.isLocating = false
        state.pendingLocation = nil
        return .cancel(id: CancelID.location)

      case .locationErrorDismissed:
        state.locationError = nil
        return .none

      case .locationSettingsTapped:
        state.locationError = nil
        let openURL = openURL
        return .run { _ in
          guard let url = await MainActor.run(body: { URL(string: UIApplication.openSettingsURLString) }) else { return }
          await openURL(url)
        }

      case .attachmentAdded,
           .attachmentLanded,
           .drawingAdded,
           .filesStaged,
           .queuedUploadsStarted,
           .fileUploadProgress,
           .fileUploadFinished,
           .fileRetryTapped,
           .fileRemoved:
        return .none
      }
    }
  }

  static func readInlineFile(_ file: ComposerStagedFile) -> Effect<Action> {
    .run { send in
      if let data = await readStagedFile(file.url) {
        await send(.attachmentAdded(OpenCodeOutgoingAttachment(id: file.id, data: data, mime: file.mime, name: file.name)))
      }
      ComposerFileStaging.discard(file.url)
    }
  }

  static func upload(
    _ file: ComposerFileAttachment,
    server: OpenCodeServer,
    directory: String?,
    supportsFileUploads: Bool,
    openCodeClient: OpenCodeClient
  ) -> Effect<Action> {
    let id = file.id
    guard supportsFileUploads else {
      return .send(.fileUploadFinished(id: id, .failure(.uploadsUnsupported)))
    }
    let uploadFile = openCodeClient.uploadFile
    return .run { send in
      do {
        for try await event in uploadFile(server, directory, file.localURL, file.name) {
          switch event {
          case let .progress(sent):
            await send(.fileUploadProgress(id: id, sent: sent))
          case let .finished(path):
            // The server has its copy; drop ours even if the session changed.
            ComposerFileStaging.discard(file.localURL)
            await send(.fileUploadFinished(id: id, .success(path)))
            return
          }
        }
        guard !Task.isCancelled else { return }
        await send(.fileUploadFinished(id: id, .failure(OpenCodeClientError(message: "The upload ended early."))))
      } catch {
        guard !Task.isCancelled, !(error is CancellationError) else { return }
        let failure = error as? OpenCodeClientError ?? OpenCodeClientError(message: error.localizedDescription)
        await send(.fileUploadFinished(id: id, .failure(failure)))
      }
    }
    .cancellable(id: CancelID.upload(id), cancelInFlight: true)
  }

  static func cancelUpload(_ id: UUID, discardURL: URL) -> Effect<Action> {
    .merge(
      .cancel(id: CancelID.upload(id)),
      .run { _ in ComposerFileStaging.discard(discardURL) }
    )
  }

  @concurrent
  nonisolated private static func readStagedFile(_ url: URL) async -> Data? {
    try? Data(contentsOf: url)
  }
}
