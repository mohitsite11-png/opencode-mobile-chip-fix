import AVFoundation
import CoreTransferable
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ComposerImageTransfer: Transferable {
  let data: Data

  static var transferRepresentation: some TransferRepresentation {
    DataRepresentation(importedContentType: .image) { data in
      Self(data: data)
    }
  }
}

enum ImageAttachmentImporter {
  nonisolated static let maxSourceBytes = SharedImageEncoder.maxSourceBytes

  /// Downscale and re-encode imported images so prompts stay small. The
  /// share extension uses the same encoder, so shared and picked images match.
  /// `@concurrent` keeps the decode/re-render off the main actor now that
  /// the module defaults to MainActor isolation.
  @concurrent static func process(_ data: Data, id: UUID = UUID()) async -> OpenCodeOutgoingAttachment? {
    guard let jpeg = SharedImageEncoder.jpeg(from: data) else { return nil }
    return OpenCodeOutgoingAttachment(id: id, data: jpeg, mime: SharedImageEncoder.mime)
  }
}

enum ComposerItemProviderLoader {
  /// Loads a provider-backed image while its temporary file is valid.
  static func load(_ provider: NSItemProvider) async -> Data? {
    let imageType = provider.registeredTypeIdentifiers.first {
      UTType($0)?.conforms(to: .image) == true
    }
    if let imageType {
      let data = await withCheckedContinuation { continuation in
        provider.loadDataRepresentation(forTypeIdentifier: imageType) { data, _ in
          continuation.resume(returning: data)
        }
      }
      if let data { return data }
      return await withCheckedContinuation { continuation in
        provider.loadFileRepresentation(forTypeIdentifier: imageType) { url, _ in
          continuation.resume(returning: url.flatMap { try? Data(contentsOf: $0) })
        }
      }
    }
    let movieType = provider.registeredTypeIdentifiers.first {
      UTType($0)?.conforms(to: .movie) == true
    }
    if let movieType {
      let data: Data? = await withCheckedContinuation { continuation in
        provider.loadFileRepresentation(forTypeIdentifier: movieType) { url, _ in
          guard let url else {
            continuation.resume(returning: nil)
            return
          }
          let ext = url.pathExtension.isEmpty ? "mov" : url.pathExtension
          let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("plus-video-\(UUID().uuidString).\(ext)")
          do {
            try FileManager.default.copyItem(at: url, to: tempURL)
          } catch {
            continuation.resume(returning: nil)
            return
          }
          Task {
            defer { try? FileManager.default.removeItem(at: tempURL) }
            let asset = AVURLAsset(url: tempURL)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 1600, height: 1600)
            let cgImage = try? await generator.image(at: .zero).image
            let jpeg = cgImage.flatMap { UIImage(cgImage: $0).jpegData(compressionQuality: 0.85) }
            continuation.resume(returning: jpeg)
          }
        }
      }
      if let data { return data }
    }
    if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
      return await withCheckedContinuation { continuation in
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
          let url = (item as? URL) ?? (item as? NSURL).map { $0 as URL }
          continuation.resume(returning: url.flatMap { try? Data(contentsOf: $0) })
        }
      }
    }
    guard provider.canLoadObject(ofClass: UIImage.self) else { return nil }
    return await withCheckedContinuation { continuation in
      provider.loadObject(ofClass: UIImage.self) { object, _ in
        continuation.resume(returning: (object as? UIImage)?.jpegData(compressionQuality: 0.95))
      }
    }
  }
}

enum ComposerImageSource {
  case itemProvider(NSItemProvider)
  case photosPickerItem(PhotosPickerItem, attachmentID: UUID? = nil)
  case data(Data)
  case transferable(ComposerImageTransfer)
  /// `attachmentID`: chosen up front, so what it becomes is known before it
  /// loads (a photo flying into its thumbnail).
  case loader(@MainActor () async -> Data?, attachmentID: UUID? = nil)

  var attachmentID: UUID? {
    switch self {
    case let .photosPickerItem(_, attachmentID), let .loader(_, attachmentID): attachmentID
    default: nil
    }
  }

  @MainActor
  func load() async -> Data? {
    switch self {
    case let .itemProvider(provider): await ComposerItemProviderLoader.load(provider)
    case let .photosPickerItem(item, _): try? await item.loadTransferable(type: Data.self)
    case let .data(data): data
    case let .transferable(image): image.data
    case let .loader(load, _): await load()
    }
  }
}

/// Runs one image import at a time; starting another or cancelling
/// supersedes the current one, whose late results are discarded.
@MainActor @Observable
final class ComposerImageImporter {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  struct Result {
    var addedCount = 0
    var sawOversizedSource = false
  }

  private var task: Task<Void, Never>?
  private var cancelHandler: (() -> Void)?

  var isLoading: Bool { task != nil }

  func start(
    _ sources: [ComposerImageSource],
    process: @escaping (Data, UUID) async -> OpenCodeOutgoingAttachment? = { data, id in
      await ImageAttachmentImporter.process(data, id: id)
    },
    onAttachment: @escaping (OpenCodeOutgoingAttachment) -> Void,
    onFailure: @escaping (UUID?) -> Void = { _ in },
    onCancel: @escaping () -> Void = {},
    onCompletion: @escaping (Result) -> Void = { _ in },
    /// Pastes, shares and quotes: four images at a time.
    limit: Int = 4
  ) {
    cancel()
    for dropped in sources.dropFirst(limit) {
      onFailure(dropped.attachmentID)
    }
    let sources = Array(sources.prefix(limit))
    guard !sources.isEmpty else {
      onCancel()
      return
    }
    cancelHandler = onCancel

    // Supersession always cancels on the main actor first, so cancellation
    // alone identifies a stale import. Check it after every suspension and
    // callback: `onAttachment` itself may cancel or start another import.
    task = Task { @MainActor [weak self] in
      var result = Result()
      defer {
        if !Task.isCancelled {
          self?.cancelHandler = nil
          self?.task = nil
        }
      }
      for source in sources {
        guard !Task.isCancelled else { return }
        let data = await source.load()
        guard !Task.isCancelled else { return }
        guard let data else {
          onFailure(source.attachmentID)
          continue
        }
        guard data.count <= ImageAttachmentImporter.maxSourceBytes else {
          result.sawOversizedSource = true
          onFailure(source.attachmentID)
          continue
        }
        let attachment = await process(data, source.attachmentID ?? UUID())
        guard !Task.isCancelled else { return }
        guard let attachment else {
          onFailure(source.attachmentID)
          continue
        }
        onAttachment(attachment)
        result.addedCount += 1
      }
      guard !Task.isCancelled else { return }
      self?.cancelHandler = nil
      onCompletion(result)
    }
  }

  func cancel() {
    task?.cancel()
    task = nil
    let handler = cancelHandler
    cancelHandler = nil
    handler?()
  }
}
