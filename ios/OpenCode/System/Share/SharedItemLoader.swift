import Foundation
import UIKit
import UniformTypeIdentifiers

/// Classifies and stages `NSItemProvider` attachments for the share sheet while
/// each provider's callback-scoped temporary URL or security scope is live.
///
/// Note on peak memory: when a host app only supplies an in-memory `Data`
/// representation (`loadDataRepresentation` / `loadItem`), Foundation
/// materializes that `Data` buffer before invoking our completion handler.
/// Enforcing `maximumFileBytes` here prevents disk staging, archive decoding,
/// and fallback retries on oversized items, though it cannot prevent the
/// provider's own initial `Data` allocation.
nonisolated enum SharedItemLoader {
  private static let maximumEncodedURLBytes = 64 * 1_024

  struct Image: Sendable {
    let jpeg: Data
    let preview: UIImage
  }

  enum LoadedItem: Sendable {
    case image(Image?)
    case file(ComposerStagedFile?)
    case text(String?)
  }

  private typealias RepresentationOutcome = ComposerFileStaging.BoundedStageResult

  private enum URLDecodeOutcome: Sendable {
    case url(URL)
    case rejected
    case cancelled
    case unavailable
  }

  private final class CancellationGate<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var progress: Progress?
    private var continuation: CheckedContinuation<Value, Never>?
    private let cancelledValue: Value
    private let cleanup: (@Sendable (Value) -> Void)?

    init(
      cancelledValue: Value,
      cleanup: (@Sendable (Value) -> Void)? = nil
    ) {
      self.cancelledValue = cancelledValue
      self.cleanup = cleanup
    }

    var isCancelled: Bool {
      lock.withLock { cancelled }
    }

    func start(
      continuation: CheckedContinuation<Value, Never>,
      register: () -> Progress?
    ) {
      let alreadyCancelled = lock.withLock { () -> Bool in
        if cancelled { return true }
        self.continuation = continuation
        return false
      }
      if alreadyCancelled {
        continuation.resume(returning: cancelledValue)
        return
      }
      let registered = register()
      let cancelNow = lock.withLock { () -> Progress? in
        if cancelled { return registered }
        self.progress = registered
        return nil
      }
      cancelNow?.cancel()
    }

    func cancel() {
      let (cont, prog) = lock.withLock { () -> (CheckedContinuation<Value, Never>?, Progress?) in
        cancelled = true
        let c = continuation
        let p = progress
        continuation = nil
        progress = nil
        return (c, p)
      }
      prog?.cancel()
      cont?.resume(returning: cancelledValue)
    }

    func complete(_ value: Value) {
      let (cont, wasCancelled) = lock.withLock { () -> (CheckedContinuation<Value, Never>?, Bool) in
        let c = continuation
        continuation = nil
        progress = nil
        return (c, cancelled)
      }
      if wasCancelled {
        cleanup?(value)
        cont?.resume(returning: cancelledValue)
      } else if let cont {
        cont.resume(returning: value)
      } else {
        cleanup?(value)
      }
    }
  }

  private static func runCancellable<Value: Sendable>(
    cancelledValue: Value,
    cleanup: (@Sendable (Value) -> Void)? = nil,
    start: (CancellationGate<Value>) -> Progress?
  ) async -> Value {
    if Task.isCancelled { return cancelledValue }
    let gate = CancellationGate(cancelledValue: cancelledValue, cleanup: cleanup)
    let value = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        gate.start(continuation: continuation) {
          start(gate)
        }
      }
    } onCancel: {
      gate.cancel()
    }
    if Task.isCancelled {
      cleanup?(value)
      return cancelledValue
    }
    return value
  }

  private static let discardStagedOutcome: @Sendable (RepresentationOutcome) -> Void = { outcome in
    if case let .staged(staged) = outcome {
      ComposerFileStaging.discard(staged.url)
    }
  }

  static func load(
    _ provider: NSItemProvider,
    canAddImage: Bool = true,
    canAddFile: Bool = true,
    maximumFileBytes: Int64 = ShareSender.maximumFileBytes
  ) async -> LoadedItem? {
    if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
      guard canAddImage else { return .image(nil) }
      return .image(await image(from: provider))
    }
    if let type = fileType(of: provider) {
      guard canAddFile else { return .file(nil) }
      return .file(await file(from: provider, type: type, maximumFileBytes: maximumFileBytes))
    }
    if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
      return await urlOrFile(from: provider, canAddFile: canAddFile, maximumFileBytes: maximumFileBytes)
    }
    if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
      return .text(await text(from: provider))
    }
    return nil
  }

  /// Re-encodes inside the provider's callback, while its temporary file is
  /// still valid, so only the small JPEG ever crosses back.
  static func image(from provider: NSItemProvider) async -> Image? {
    let type = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
      ?? UTType.image.identifier
    let fromFile: Data? = await runCancellable(cancelledValue: nil) { gate in
      provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
        if gate.isCancelled || isCancellationError(error) {
          return gate.complete(nil)
        }
        gate.complete(url.flatMap(SharedImageEncoder.jpeg(contentsOf:)))
      }
    }
    if Task.isCancelled { return nil }
    // The screenshot editor and some apps hand over an in-memory image.
    let jpeg: Data? = if let fromFile { fromFile } else {
      await runCancellable(cancelledValue: nil) { gate in
        provider.loadItem(forTypeIdentifier: type, options: nil) { item, error in
          if gate.isCancelled || isCancellationError(error) {
            return gate.complete(nil)
          }
          let encoded: Data? = switch item {
          case let url as URL: SharedImageEncoder.jpeg(contentsOf: url)
          case let data as Data: SharedImageEncoder.jpeg(from: data)
          case let image as UIImage: SharedImageEncoder.jpeg(from: image)
          default: nil
          }
          gate.complete(encoded)
        }
        return nil
      }
    }
    guard let jpeg, let preview = SharedImageEncoder.thumbnail(from: jpeg, maxPixelSize: 900) else { return nil }
    return Image(jpeg: jpeg, preview: preview)
  }

  /// PDFs, JSON, documents, video, audio, and other data. Explicit `.json`
  /// representations take priority over generic `.data` so unnamed JSON shares
  /// keep their `.json` extension and type. Links and typed text stay text
  /// unless the item is a file URL or a named file (a `.md` from Files).
  static func fileType(of provider: NSItemProvider) -> String? {
    let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
    if let jsonType = types.first(where: { $0.conforms(to: .json) }) {
      return jsonType.identifier
    }
    if let dataType = types.first(where: {
      $0.conforms(to: .data) && !$0.conforms(to: .url) && !$0.conforms(to: .text)
    }) {
      return dataType.identifier
    }
    let hasFileURL = types.contains { $0.conforms(to: .fileURL) }
    let hasWebURL = !hasFileURL && types.contains { $0.conforms(to: .url) }
    if !hasWebURL,
       let textType = types.first(where: { $0.conforms(to: .text) }),
       hasFileURL || provider.suggestedName.map({ !($0 as NSString).pathExtension.isEmpty }) == true {
      return textType.identifier
    }
    return nil
  }

  /// Copies the provider's regular file while its temporary URL or callback
  /// scope is still valid, falling back to file-URL or in-memory data
  /// representations without reformatting bytes. Rejection (oversize or
  /// non-regular file) and cancellation outcomes are terminal and stop all
  /// fallback representations immediately.
  static func file(
    from provider: NSItemProvider,
    type: String,
    maximumFileBytes: Int64 = ShareSender.maximumFileBytes
  ) async -> ComposerStagedFile? {
    let suggested = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
    func stageFile(_ url: URL, gate: CancellationGate<RepresentationOutcome>) -> RepresentationOutcome {
      ComposerFileStaging.stageBoundedRegularFile(
        url,
        name: resolvedFileName(suggested: suggested, fallbackName: url.lastPathComponent, type: type),
        maximumBytes: maximumFileBytes,
        isCancelled: { gate.isCancelled }
      )
    }
    func stageData(_ data: Data) -> RepresentationOutcome {
      guard Int64(data.count) <= maximumFileBytes else { return .rejected }
      let name = resolvedFileName(suggested: suggested, fallbackName: nil, type: type)
      guard let staged = try? ComposerFileStaging.stage(data, name: name, maximumBytes: maximumFileBytes) else {
        return .unavailable
      }
      return .staged(staged)
    }
    let fromFile: RepresentationOutcome = await runCancellable(
      cancelledValue: .cancelled,
      cleanup: discardStagedOutcome
    ) { gate in
      provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
        if gate.isCancelled || isCancellationError(error) {
          return gate.complete(.cancelled)
        }
        guard let url else { return gate.complete(.unavailable) }
        gate.complete(stageFile(url, gate: gate))
      }
    }
    switch fromFile {
    case let .staged(staged):
      if (suggested == nil || suggested?.isEmpty == true),
         isJSONType(type),
         isGenericJSONPlaceholderName(staged.name) {
        let metadataTypeID = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
          ? UTType.fileURL.identifier
          : type
        switch await recoveredJSONFileURL(
          of: provider,
          typeIdentifier: metadataTypeID,
          maximumBytes: maximumFileBytes
        ) {
        case let .url(fileURL):
          let refined = resolvedFileName(
            suggested: fileURL.lastPathComponent,
            fallbackName: staged.name,
            type: type
          )
          return ComposerFileStaging.rename(staged, to: refined)
        case .rejected, .cancelled:
          ComposerFileStaging.discard(staged.url)
          return nil
        case .unavailable:
          return staged
        }
      }
      return staged
    case .rejected, .cancelled:
      return nil
    case .unavailable:
      break
    }

    if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
      let fromFileURL: RepresentationOutcome = await runCancellable(
        cancelledValue: .cancelled,
        cleanup: discardStagedOutcome
      ) { gate in
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
          if gate.isCancelled || isCancellationError(error) {
            return gate.complete(.cancelled)
          }
          switch decodedURLOutcome(
            from: item,
            error: error,
            typeIdentifier: UTType.fileURL.identifier,
            requireFileURLBounds: true,
            maximumBytes: maximumFileBytes
          ) {
          case let .url(url) where url.isFileURL:
            gate.complete(stageFile(url, gate: gate))
          case .url, .unavailable:
            gate.complete(.unavailable)
          case .rejected:
            gate.complete(.rejected)
          case .cancelled:
            gate.complete(.cancelled)
          }
        }
        return nil
      }
      switch fromFileURL {
      case let .staged(staged):
        return staged
      case .rejected, .cancelled:
        return nil
      case .unavailable:
        break
      }
    }

    let fromData: RepresentationOutcome = await runCancellable(
      cancelledValue: .cancelled,
      cleanup: discardStagedOutcome
    ) { gate in
      provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
        if gate.isCancelled || isCancellationError(error) {
          return gate.complete(.cancelled)
        }
        guard let data else { return gate.complete(.unavailable) }
        gate.complete(stageData(data))
      }
    }
    switch fromData {
    case let .staged(staged):
      return staged
    case .rejected, .cancelled:
      return nil
    case .unavailable:
      break
    }

    let fromItem: RepresentationOutcome = await runCancellable(
      cancelledValue: .cancelled,
      cleanup: discardStagedOutcome
    ) { gate in
      provider.loadItem(forTypeIdentifier: type, options: nil) { item, error in
        if gate.isCancelled || isCancellationError(error) {
          return gate.complete(.cancelled)
        }
        switch item {
        case let url as URL where url.isFileURL:
          gate.complete(stageFile(url, gate: gate))
        case let nsurl as NSURL where (nsurl as URL).isFileURL:
          gate.complete(stageFile(nsurl as URL, gate: gate))
        case let data as Data:
          gate.complete(stageData(data))
        case let string as String:
          gate.complete(stageData(Data(string.utf8)))
        default:
          gate.complete(.unavailable)
        }
      }
      return nil
    }
    switch fromItem {
    case let .staged(staged):
      return staged
    case .rejected, .cancelled, .unavailable:
      return nil
    }
  }

  /// For `.json` shares, appends `.json` when `suggested` lacks a `.json`
  /// suffix so compound names like `opencode-diagnostics.txt.json` keep `.json`.
  /// For all other file types, preserves existing `ShareModel` filename rules
  /// without generic UTType extension reconciliation.
  static func resolvedFileName(suggested: String?, fallbackName: String?, type: String?) -> String {
    let trimmedSuggested = suggested?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let trimmedFallback = fallbackName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let fallbackExt = (trimmedFallback as NSString).pathExtension
    let preferredExt = type.flatMap { UTType($0)?.preferredFilenameExtension } ?? ""
    if isJSONType(type) || fallbackExt.caseInsensitiveCompare("json") == .orderedSame {
      for candidate in [trimmedSuggested, trimmedFallback] where !candidate.isEmpty {
        return (candidate as NSString).pathExtension.caseInsensitiveCompare("json") == .orderedSame
          ? candidate
          : "\(candidate).json"
      }
      return "file.json"
    }
    if !trimmedSuggested.isEmpty {
      if (trimmedSuggested as NSString).pathExtension.isEmpty, !fallbackExt.isEmpty {
        return "\(trimmedSuggested).\(fallbackExt)"
      }
      if (trimmedSuggested as NSString).pathExtension.isEmpty, !preferredExt.isEmpty {
        return "\(trimmedSuggested).\(preferredExt)"
      }
      return trimmedSuggested
    }
    if !trimmedFallback.isEmpty {
      return trimmedFallback
    }
    return preferredExt.isEmpty ? "file" : "file.\(preferredExt)"
  }

  static func urlOrFile(
    from provider: NSItemProvider,
    canAddFile: Bool = true,
    maximumFileBytes: Int64 = ShareSender.maximumFileBytes
  ) async -> LoadedItem? {
    let isFileProvider = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
    if isFileProvider, !canAddFile {
      return .file(nil)
    }
    let suggested = provider.suggestedName
    let typeID = isFileProvider ? UTType.fileURL.identifier : UTType.url.identifier
    return await runCancellable(
      cancelledValue: isFileProvider ? .file(nil) : nil,
      cleanup: { loaded in
        if case let .file(staged?) = loaded {
          ComposerFileStaging.discard(staged.url)
        }
      }
    ) { gate in
      provider.loadItem(forTypeIdentifier: typeID, options: nil) { item, error in
        if gate.isCancelled || isCancellationError(error) {
          return gate.complete(isFileProvider ? .file(nil) : nil)
        }
        switch decodedURLOutcome(
          from: item,
          error: error,
          typeIdentifier: typeID,
          requireFileURLBounds: isFileProvider,
          maximumBytes: maximumFileBytes
        ) {
        case let .url(url):
          if url.isFileURL {
            guard canAddFile else { return gate.complete(.file(nil)) }
            let name = resolvedFileName(suggested: suggested, fallbackName: url.lastPathComponent, type: nil)
            switch ComposerFileStaging.stageBoundedRegularFile(
              url,
              name: name,
              maximumBytes: maximumFileBytes,
              isCancelled: { gate.isCancelled }
            ) {
            case let .staged(staged):
              gate.complete(.file(staged))
            case .rejected, .cancelled, .unavailable:
              gate.complete(.file(nil))
            }
          } else {
            gate.complete(.text(url.absoluteString))
          }
        case .rejected, .cancelled, .unavailable:
          gate.complete(isFileProvider ? .file(nil) : nil)
        }
      }
      return nil
    }
  }

  static func text(from provider: NSItemProvider) async -> String? {
    await runCancellable(cancelledValue: nil) { gate in
      provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, error in
        if gate.isCancelled || isCancellationError(error) {
          return gate.complete(nil)
        }
        let text: String? = switch item {
        case let string as String: string
        case let attributed as NSAttributedString: attributed.string
        case let data as Data: String(data: data, encoding: .utf8)
        default: nil
        }
        gate.complete(text)
      }
      return nil
    }
  }

  private static func recoveredJSONFileURL(
    of provider: NSItemProvider,
    typeIdentifier: String,
    maximumBytes: Int64
  ) async -> URLDecodeOutcome {
    await runCancellable(cancelledValue: .cancelled) { gate in
      provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, error in
        if gate.isCancelled || isCancellationError(error) {
          return gate.complete(.cancelled)
        }
        let outcome = decodedURLOutcome(
          from: item,
          error: error,
          typeIdentifier: typeIdentifier,
          requireFileURLBounds: true,
          maximumBytes: maximumBytes
        )
        guard case let .url(url) = outcome, url.isFileURL else {
          return gate.complete(outcome)
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd >= 0 {
          defer { _ = Darwin.close(fd) }
          guard let size = ComposerFileStaging.regularFileSize(of: fd), size <= maximumBytes else {
            return gate.complete(.rejected)
          }
        } else if errno == ELOOP || errno == EISDIR {
          return gate.complete(.rejected)
        }
        let name = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        gate.complete(name.isEmpty ? .unavailable : .url(url))
      }
      return nil
    }
  }

  private static func decodedURLOutcome(
    from item: NSSecureCoding?,
    error: (any Error)? = nil,
    typeIdentifier: String = UTType.url.identifier,
    requireFileURLBounds: Bool = false,
    maximumBytes: Int64 = ShareSender.maximumFileBytes
  ) -> URLDecodeOutcome {
    if isCancellationError(error) {
      return .cancelled
    }
    switch item {
    case let url as URL:
      return .url(url)
    case let nsurl as NSURL:
      return .url(nsurl as URL)
    case let data as Data:
      if requireFileURLBounds, Int64(data.count) > maximumBytes {
        return .rejected
      }
      guard UTType(typeIdentifier)?.conforms(to: .url) == true else {
        return .unavailable
      }
      if data.count <= maximumEncodedURLBytes {
        if let nsurl = try? NSURL.object(withItemProviderData: data, typeIdentifier: typeIdentifier) {
          return .url(nsurl as URL)
        }
        if let nsurl = try? NSURL.object(withItemProviderData: data, typeIdentifier: UTType.url.identifier) {
          return .url(nsurl as URL)
        }
        if let unarchived = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSURL.self, from: data) {
          return .url(unarchived as URL)
        }
      }
      if !data.starts(with: Data("bplist00".utf8)),
         let url = URL(dataRepresentation: data, relativeTo: nil),
         (!requireFileURLBounds || url.scheme != nil) {
        return .url(url)
      }
      return .unavailable
    case let string as String:
      if requireFileURLBounds, Int64(string.utf8.count) > maximumBytes {
        return .rejected
      }
      guard let url = URL(string: string),
            (!requireFileURLBounds || url.scheme != nil) else { return .unavailable }
      return .url(url)
    default:
      return .unavailable
    }
  }

  private static func isJSONType(_ type: String?) -> Bool {
    guard let type else { return false }
    return UTType(type)?.conforms(to: .json) == true
  }

  private static func isGenericJSONPlaceholderName(_ name: String) -> Bool {
    let base = (name as NSString).deletingPathExtension
    let localized = UTType.json.localizedDescription ?? "JSON"
    return base.caseInsensitiveCompare("json") == .orderedSame
      || base.caseInsensitiveCompare(localized) == .orderedSame
      || base.caseInsensitiveCompare("file") == .orderedSame
  }

  private static func isCancellationError(_ error: (any Error)?) -> Bool {
    guard let error else { return false }
    if error is CancellationError { return true }
    if (error as? URLError)?.code == .cancelled { return true }
    let nsError = error as NSError
    return nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError
  }
}
