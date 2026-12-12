import CoreTransferable
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Where a composer file comes from. Every source ends as a private staged
/// copy the upload streams from.
enum ComposerFileSource {
  /// From the Files picker (security scoped) or a dropped file.
  case url(URL)
  /// A dropped file or transcript `.agentFile` item provider.
  case itemProvider(NSItemProvider)
  /// A video picked in the system photo picker. The staged file takes `id`,
  /// so the picker can find its chip again when the video is deselected.
  case photosPickerItem(PhotosPickerItem, id: UUID = UUID())
}

/// Photos hands over movies as a temporary file; copy it before it goes away.
struct ComposerMovieFile: Transferable {
  let staged: ComposerStagedFile

  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(importedContentType: .movie) { received in
      Self(staged: try ComposerFileStaging.stage(received.file))
    }
  }
}

enum ComposerFileRouting {
  /// Image files from Files keep the inline image path (re-encoded like
  /// photos); everything else uploads.
  nonisolated static func isInlineImage(_ url: URL) -> Bool {
    guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
    return [.png, .jpeg, .gif, .webP, .heic, .heif].contains { type.conforms(to: $0) }
  }
}

/// Stages picked files off the main actor. Unlike image imports, file
/// imports don't supersede one another; each finishes on its own.
@MainActor @Observable
final class ComposerFileImporter {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private var active = 0

  var isLoading: Bool { active > 0 }

  func start(
    _ sources: [ComposerFileSource],
    onStaged: @escaping ([ComposerStagedFile]) -> Void,
    onFailure: @escaping (Int) -> Void
  ) {
    guard !sources.isEmpty else { return }
    active += 1
    Task { @MainActor [weak self] in
      var staged: [ComposerStagedFile] = []
      var failures = 0
      for source in sources {
        if let file = await Self.stage(source) { staged.append(file) } else { failures += 1 }
      }
      self?.active -= 1
      if !staged.isEmpty { onStaged(staged) }
      if failures > 0 { onFailure(failures) }
    }
  }

  private static func stage(_ source: ComposerFileSource) async -> ComposerStagedFile? {
    switch source {
    case let .url(url):
      return await stage(url: url)
    case let .itemProvider(provider):
      return await stage(provider: provider)
    case let .photosPickerItem(item, id):
      guard var staged = try? await item.loadTransferable(type: ComposerMovieFile.self)?.staged else { return nil }
      staged.id = id
      return staged
    }
  }

  @concurrent
  private static func stage(url: URL) async -> ComposerStagedFile? {
    try? ComposerFileStaging.stage(url)
  }

  private static func stage(provider: NSItemProvider) async -> ComposerStagedFile? {
    let preferredType = provider.registeredTypeIdentifiers.first {
      $0 != UTType.fileURL.identifier
        && (UTType($0)?.conforms(to: .data) == true || UTType($0)?.conforms(to: .item) == true)
    } ?? (provider.hasItemConformingToTypeIdentifier(UTType.data.identifier)
      ? UTType.data.identifier
      : UTType.item.identifier)
    let suggestedName = provider.suggestedName

    if provider.hasItemConformingToTypeIdentifier(preferredType) {
      let stagedFromFileRep: ComposerStagedFile? = await withCheckedContinuation { continuation in
        _ = provider.loadFileRepresentation(forTypeIdentifier: preferredType) { url, _ in
          guard let url else {
            continuation.resume(returning: nil)
            return
          }
          let urlName = url.lastPathComponent
          let name: String?
          if !urlName.isEmpty, urlName != "/", (!url.pathExtension.isEmpty || suggestedName == nil) {
            name = urlName
          } else {
            name = suggestedName
          }
          let staged = try? ComposerFileStaging.stage(url, name: name)
          continuation.resume(returning: staged)
        }
      }
      if let stagedFromFileRep {
        return stagedFromFileRep
      }
    }

    if provider.canLoadObject(ofClass: URL.self) {
      let url: URL? = await withCheckedContinuation { continuation in
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
          continuation.resume(returning: url)
        }
      }
      if let url, url.isFileURL {
        return await stage(url: url)
      }
    }

    return nil
  }
}
