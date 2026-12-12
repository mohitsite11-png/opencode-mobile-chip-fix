import Foundation
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Server and directory context for resolving agent file references dragged
/// out of a transcript row.
nonisolated struct TranscriptDragContext: Equatable, Sendable {
  var server: OpenCodeServer?
  var directory: String?
}

extension EnvironmentValues {
  @Entry var transcriptDragContext = TranscriptDragContext()
}

/// Visual framing used when capturing a lifted drag preview.
nonisolated enum TranscriptDragSurfaceStyle: Equatable, Sendable {
  /// A rounded card or image tile (`secondarySystemBackground`).
  case card
  /// A full-width code or equation band (`systemBackground`, rounded when lifted).
  case band
  /// A user message bubble (`systemBackground`, bubble corner radius).
  case bubble
  /// An inline file or web link inside prose (`UIPreviewParameters(textLineRects:)`).
  case inlineLink
}

/// What a transcript surface provides when dragged into another app or the composer.
nonisolated enum TranscriptDragPayload: Equatable, Sendable {
  /// A fenced code block (`source` without fences, plus optional fence `language`).
  case code(source: String, language: String?)
  /// An image attachment with raw bytes already in memory (`OpenCodeImageAttachment`).
  case imageAttachment(id: String, data: Data, name: String)
  /// A decoded `UIImage` already in memory (`MarkdownImage`, `MermaidDiagramCard`),
  /// optionally backed by an `AgentFileReference` on the server.
  case image(
    image: UIImage,
    name: String,
    file: AgentFileReference? = nil,
    server: OpenCodeServer? = nil,
    directory: String? = nil
  )
  /// A file or image named by the agent (`AgentFileReference`) or attached to a user message.
  case agentFile(
    file: AgentFileReference,
    server: OpenCodeServer? = nil,
    directory: String? = nil,
    mime: String? = nil,
    displayName: String? = nil,
    cachedImage: UIImage? = nil
  )
  /// A long paste card (`PastedTextCard`).
  case pastedText(text: String, name: String)
  /// A web or pairing URL (`LinkMenuView`, `LinkPreviewButton`, `.pullRequest`).
  case url(URL)
  /// Plain message or reply text (`TranscriptUserBubble`).
  case text(String)
  /// Reply blocks serialized lazily inside the item provider (`ReplyActions`).
  case markdownBlocks([OpenCodeMarkdownBlock])
  /// Inline `opencode-file://` file links inside a paragraph, list item, or quote (`ArrivingText`).
  case inlineFileLinks(text: AttributedString, textStyle: UIFont.TextStyle = .body, font: UIFont? = nil, lineSpacing: CGFloat)

  typealias FileTransfer = @Sendable (URLRequest, @escaping @Sendable (Int64, Int64?) -> Void) async throws -> (URL, URLResponse)

  /// Overrideable in unit tests so server file downloads can be verified deterministically.
  @TaskLocal static var fileTransfer: FileTransfer?

  /// Builds an `NSItemProvider` whose byte encoding and file/network reads run
  /// lazily off the main thread when the drop destination requests them.
  func makeItemProvider(context: TranscriptDragContext = .init()) -> NSItemProvider {
    let provider = NSItemProvider()
    switch self {
    case let .code(source, language):
      let ext = Self.fileExtension(forLanguage: language) ?? "txt"
      provider.suggestedName = "snippet.\(ext)"
      let codeType = Self.codeUTType(for: language)
      if let codeType, codeType != .utf8PlainText, codeType != .plainText {
        Self.registerUTF8Data(source, typeIdentifier: codeType.identifier, on: provider)
        if !codeType.conforms(to: .sourceCode) {
          Self.registerUTF8Data(source, typeIdentifier: UTType.sourceCode.identifier, on: provider)
        }
      } else if let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
        Self.registerUTF8Data(source, typeIdentifier: UTType.sourceCode.identifier, on: provider)
      }
      Self.registerPlainText(source, on: provider)

    case let .imageAttachment(_, data, name):
      let imageType = Self.imageUTType(for: data, fileName: name)
      provider.suggestedName = Self.sanitizedSuggestedName(name, defaultName: "image", utType: imageType)
      provider.registerDataRepresentation(forTypeIdentifier: imageType.identifier, visibility: .all) { completion in
        let progress = Progress(totalUnitCount: Int64(max(data.count, 1)))
        DispatchQueue.global(qos: .userInitiated).async {
          progress.completedUnitCount = progress.totalUnitCount
          completion(data, nil)
        }
        return progress
      }

    case let .image(image, name, file, server, directory):
      let resolvedServer = server ?? context.server
      let resolvedDirectory = directory ?? context.directory
      if let file, let resolvedServer, file.target(in: resolvedDirectory) != nil {
        return Self.agentFile(
          file: file,
          server: resolvedServer,
          directory: resolvedDirectory,
          displayName: name,
          cachedImage: image
        ).makeItemProvider(context: context)
      }
      provider.suggestedName = Self.sanitizedSuggestedName(name, defaultName: "image", utType: .png)
      provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
        let progress = Progress(totalUnitCount: 1)
        DispatchQueue.global(qos: .userInitiated).async {
          let png = image.pngData()
          progress.completedUnitCount = 1
          if let png {
            completion(png, nil)
          } else {
            completion(nil, AgentFileError.unreadable)
          }
        }
        return progress
      }

    case let .agentFile(file, server, directory, mime, displayName, cachedImage):
      let resolvedServer = server ?? context.server
      let resolvedDirectory = directory ?? context.directory
      let fileName = displayName ?? file.name
      let utType = Self.fileUTType(fileName: fileName, mime: mime ?? file.mime, kind: file.kind)
      provider.suggestedName = Self.sanitizedSuggestedName(fileName, defaultName: "file", utType: utType)

      if let resolvedServer, let target = file.target(in: resolvedDirectory), let request = resolvedServer.fileReadRequest(target) {
        let customTransfer = Self.fileTransfer
        provider.registerFileRepresentation(forTypeIdentifier: utType.identifier, fileOptions: [], visibility: .all) { completion in
          let progress = Progress(totalUnitCount: 100)
          let task = Task.detached(priority: .userInitiated) {
            do {
              let destination = AgentFileLoader.cacheURL(server: resolvedServer, absolutePath: target.absolutePath, name: fileName)
              let url: URL
              if let customTransfer {
                url = try await AgentFileLoader.download(request, to: destination, server: resolvedServer, transfer: customTransfer) { received, expected in
                  if let expected, expected > 0 {
                    progress.totalUnitCount = expected
                    progress.completedUnitCount = received
                  }
                }
              } else {
                url = try await AgentFileLoader.download(request, to: destination, server: resolvedServer) { received, expected in
                  if let expected, expected > 0 {
                    progress.totalUnitCount = expected
                    progress.completedUnitCount = received
                  }
                }
              }
              progress.completedUnitCount = progress.totalUnitCount
              completion(url, false, nil)
            } catch {
              if let cachedImage, utType.conforms(to: .image),
                 let (folder, fallbackURL) = Self.writeTemporaryPNG(cachedImage, name: fileName) {
                progress.completedUnitCount = progress.totalUnitCount
                completion(fallbackURL, false, nil)
                try? FileManager.default.removeItem(at: folder)
              } else {
                completion(nil, false, error)
              }
            }
          }
          progress.cancellationHandler = { task.cancel() }
          return progress
        }
        if file.kind == .text, !utType.conforms(to: .plainText) {
          provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { completion in
            let progress = Progress(totalUnitCount: 100)
            let task = Task.detached(priority: .userInitiated) {
              do {
                let destination = AgentFileLoader.cacheURL(server: resolvedServer, absolutePath: target.absolutePath, name: fileName)
                let url: URL
                if let customTransfer {
                  url = try await AgentFileLoader.download(request, to: destination, server: resolvedServer, transfer: customTransfer) { _, _ in }
                } else {
                  url = try await AgentFileLoader.download(request, to: destination, server: resolvedServer) { _, _ in }
                }
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                progress.completedUnitCount = 100
                completion(data, nil)
              } catch {
                completion(Data(target.absolutePath.utf8), nil)
              }
            }
            progress.cancellationHandler = { task.cancel() }
            return progress
          }
        }
        if !utType.conforms(to: .image) {
          provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .ownProcess) { completion in
            let progress = Progress(totalUnitCount: 100)
            let task = Task.detached(priority: .userInitiated) {
              do {
                let destination = AgentFileLoader.cacheURL(server: resolvedServer, absolutePath: target.absolutePath, name: fileName)
                let url: URL
                if let customTransfer {
                  url = try await AgentFileLoader.download(request, to: destination, server: resolvedServer, transfer: customTransfer) { _, _ in }
                } else {
                  url = try await AgentFileLoader.download(request, to: destination, server: resolvedServer) { _, _ in }
                }
                progress.completedUnitCount = 100
                completion(url.dataRepresentation, nil)
              } catch {
                completion(nil, error)
              }
            }
            progress.cancellationHandler = { task.cancel() }
            return progress
          }
        }
      } else if file.path.hasPrefix("/") {
        let path = file.path
        let localURL = URL(fileURLWithPath: path)
        provider.registerFileRepresentation(forTypeIdentifier: utType.identifier, fileOptions: [], visibility: .all) { completion in
          let progress = Progress(totalUnitCount: 1)
          DispatchQueue.global(qos: .userInitiated).async {
            progress.completedUnitCount = 1
            if FileManager.default.fileExists(atPath: path) {
              completion(localURL, true, nil)
            } else if let cachedImage, utType.conforms(to: .image),
                      let (folder, fallbackURL) = Self.writeTemporaryPNG(cachedImage, name: fileName) {
              completion(fallbackURL, false, nil)
              try? FileManager.default.removeItem(at: folder)
            } else {
              completion(nil, false, CocoaError(.fileNoSuchFile))
            }
          }
          return progress
        }
        if !utType.conforms(to: .image) {
          provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .ownProcess) { completion in
            let progress = Progress(totalUnitCount: 1)
            DispatchQueue.global(qos: .userInitiated).async {
              progress.completedUnitCount = 1
              if FileManager.default.fileExists(atPath: path) {
                completion(localURL.dataRepresentation, nil)
              } else {
                completion(nil, CocoaError(.fileNoSuchFile))
              }
            }
            return progress
          }
        }
        Self.registerPlainText(path, on: provider)
      } else if let cachedImage {
        provider.suggestedName = Self.sanitizedSuggestedName(fileName, defaultName: "image", utType: .png)
        provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
          let progress = Progress(totalUnitCount: 1)
          DispatchQueue.global(qos: .userInitiated).async {
            progress.completedUnitCount = 1
            completion(cachedImage.pngData(), nil)
          }
          return progress
        }
      } else {
        if utType != .utf8PlainText, utType != .plainText {
          Self.registerUTF8Data(file.path, typeIdentifier: utType.identifier, on: provider)
        }
        Self.registerPlainText(file.path, on: provider)
      }

    case let .pastedText(text, name):
      provider.suggestedName = Self.sanitizedSuggestedName(name, defaultName: "pasted-text", utType: .utf8PlainText)
      Self.registerPlainText(text, on: provider)

    case let .url(url):
      let shareURL = OpenCodePairingLink.shareableURL(for: url) ?? url
      provider.suggestedName = shareURL.host(percentEncoded: false) ?? "link"
      provider.registerObject(ofClass: NSURL.self, visibility: .all) { completion in
        let progress = Progress(totalUnitCount: 1)
        DispatchQueue.global(qos: .userInitiated).async {
          progress.completedUnitCount = 1
          completion(shareURL as NSURL, nil)
        }
        return progress
      }
      Self.registerPlainText(shareURL.absoluteString, on: provider)

    case let .text(text):
      provider.suggestedName = "message.txt"
      Self.registerPlainText(text, on: provider)

    case let .markdownBlocks(blocks):
      provider.suggestedName = "message.txt"
      provider.registerObject(ofClass: NSString.self, visibility: .all) { completion in
        let progress = Progress(totalUnitCount: 1)
        DispatchQueue.global(qos: .userInitiated).async {
          let markdown = OpenCodeMarkdownBlock.markdown(from: blocks)
          progress.completedUnitCount = 1
          completion(markdown as NSString, nil)
        }
        return progress
      }

    case let .inlineFileLinks(text, _, _, _):
      let plain = String(text.characters)
      Self.registerPlainText(plain, on: provider)
    }
    return provider
  }

  private static func registerUTF8Data(_ string: String, typeIdentifier: String, on provider: NSItemProvider) {
    provider.registerDataRepresentation(forTypeIdentifier: typeIdentifier, visibility: .all) { completion in
      let progress = Progress(totalUnitCount: 1)
      DispatchQueue.global(qos: .userInitiated).async {
        let data = Data(string.utf8)
        progress.completedUnitCount = 1
        completion(data, nil)
      }
      return progress
    }
  }

  private static func registerPlainText(_ string: String, on provider: NSItemProvider) {
    provider.registerObject(ofClass: NSString.self, visibility: .all) { completion in
      let progress = Progress(totalUnitCount: 1)
      DispatchQueue.global(qos: .userInitiated).async {
        progress.completedUnitCount = 1
        completion(string as NSString, nil)
      }
      return progress
    }
  }

  private static func writeTemporaryPNG(_ image: UIImage, name: String) -> (folder: URL, fileURL: URL)? {
    guard let data = image.pngData() else { return nil }
    let folder = FileManager.default.temporaryDirectory
      .appending(path: "TranscriptDrag-\(UUID().uuidString)", directoryHint: .isDirectory)
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let fileName = sanitizedSuggestedName(name, defaultName: "image", utType: .png)
      let url = folder.appending(path: fileName, directoryHint: .notDirectory)
      try data.write(to: url, options: .atomic)
      return (folder, url)
    } catch {
      try? FileManager.default.removeItem(at: folder)
      return nil
    }
  }

  // MARK: - Type Resolution

  /// Maps a Markdown code fence language tag to a file extension.
  static func fileExtension(forLanguage language: String?) -> String? {
    guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
          !raw.isEmpty else { return nil }
    let token = raw.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == ";" || $0 == "{" }).first.map(String.init) ?? raw
    let cleaned = token.hasPrefix(".") ? String(token.dropFirst()) : token
    guard !cleaned.isEmpty else { return nil }
    switch cleaned {
    case "javascript", "js", "node", "mjs", "cjs": return "js"
    case "jsx": return "jsx"
    case "typescript", "ts", "mts", "cts": return "ts"
    case "tsx": return "tsx"
    case "python", "py", "python3": return "py"
    case "swift": return "swift"
    case "rust", "rs": return "rs"
    case "golang", "go": return "go"
    case "ruby", "rb": return "rb"
    case "shell", "bash", "sh", "zsh", "fish", "console", "terminal": return "sh"
    case "markdown", "md", "mdx": return "md"
    case "objective-c", "objc", "obj-c": return "m"
    case "objective-cpp", "objcpp": return "mm"
    case "kotlin", "kt", "kts": return "kt"
    case "csharp", "c#", "cs": return "cs"
    case "cplusplus", "c++", "cpp", "cxx", "cc": return "cpp"
    case "c": return "c"
    case "header", "h": return "h"
    case "hpp": return "hpp"
    case "java": return "java"
    case "json", "jsonc", "jsonl": return "json"
    case "yaml", "yml": return "yaml"
    case "toml": return "toml"
    case "xml", "plist", "svg": return cleaned
    case "html", "htm": return "html"
    case "css", "scss", "sass", "less": return cleaned
    case "sql", "postgres", "postgresql", "mysql", "sqlite": return "sql"
    case "dockerfile", "docker": return "dockerfile"
    case "makefile", "make": return "makefile"
    case "tex", "latex", "math": return "tex"
    case "diff", "patch": return "diff"
    case "plaintext", "text", "txt", "plain": return "txt"
    default:
      return cleaned.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "+" }) ? cleaned : nil
    }
  }

  /// Resolves the `UTType` for a code block's fence language.
  static func codeUTType(for language: String?) -> UTType? {
    guard let ext = fileExtension(forLanguage: language) else { return nil }
    switch ext {
    case "swift": return .swiftSource
    case "py": return .pythonScript
    case "js", "jsx": return .javaScript
    case "sh": return .shellScript
    case "rb": return .rubyScript
    case "c": return .cSource
    case "cpp": return .cPlusPlusSource
    case "h", "hpp": return .cHeader
    case "m": return .objectiveCSource
    case "mm": return .objectiveCPlusPlusSource
    case "json": return .json
    case "yaml": return .yaml
    case "xml": return .xml
    case "svg": return .svg
    case "html": return .html
    case "plist": return .propertyList
    case "txt": return .utf8PlainText
    default:
      if let type = UTType(filenameExtension: ext), !type.isDynamic,
         type.conforms(to: .sourceCode) || type.conforms(to: .script) || type.conforms(to: .text) {
        return type
      }
      return .sourceCode
    }
  }

  /// Sniffs the `UTType` of image bytes from magic headers (or file extension) without decoding pixels.
  static func imageUTType(for data: Data, fileName: String? = nil) -> UTType {
    let bytes = [UInt8](data.prefix(12))
    if bytes.count >= 8, bytes[0...7] == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
      return .png
    }
    if bytes.count >= 3, bytes[0...2] == [0xFF, 0xD8, 0xFF] {
      return .jpeg
    }
    if bytes.count >= 4, bytes[0...3] == [0x47, 0x49, 0x46, 0x38] {
      return .gif
    }
    if bytes.count >= 12,
       bytes[0...3] == [0x52, 0x49, 0x46, 0x46],
       bytes[8...11] == [0x57, 0x45, 0x42, 0x50] {
      return .webP
    }
    if bytes.count >= 11,
       bytes[4...7] == [0x66, 0x74, 0x79, 0x70],
       bytes[8...10] == [0x68, 0x65, 0x69] {
      return .heic
    }
    if let prefix = String(data: data.prefix(64), encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
       prefix.hasPrefix("<svg") || prefix.contains("<svg") {
      return .svg
    }
    if let fileName {
      let ext = AttachmentFileType.fileExtension(fileName)
      if let type = UTType(filenameExtension: ext), type.conforms(to: .image) {
        return type
      }
    }
    return .png
  }

  /// Resolves the `UTType` for an `AgentFileReference` or attached file.
  static func fileUTType(fileName: String, mime: String?, kind: AgentFileReference.Kind) -> UTType {
    let ext = AttachmentFileType.fileExtension(fileName)
    if !ext.isEmpty {
      if let type = UTType(filenameExtension: ext), !type.isDynamic {
        return type
      }
      if let codeType = codeUTType(for: ext), codeType != .sourceCode || kind == .text {
        return codeType
      }
    }
    if let mime, mime != "application/octet-stream",
       let type = UTType(mimeType: mime), !type.isDynamic {
      return type
    }
    if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
      return type
    }
    switch kind {
    case .image: return .png
    case .pdf: return .pdf
    case .video: return .movie
    case .audio: return .audio
    case .text: return .utf8PlainText
    case .document: return .data
    }
  }

  static func sanitizedSuggestedName(_ name: String, defaultName: String, utType: UTType) -> String {
    let sanitized = AttachmentFileType.sanitizedName(name.isEmpty ? defaultName : name)
    let ext = AttachmentFileType.fileExtension(sanitized)
    if !ext.isEmpty { return sanitized }
    if let preferredExt = utType.preferredFilenameExtension ?? (utType.conforms(to: .plainText) ? "txt" : nil) {
      return "\(sanitized).\(preferredExt)"
    }
    return sanitized
  }

  /// Whether `text` contains any inline `opencode-file://` link.
  static func hasInlineFileLinks(in text: AttributedString) -> Bool {
    text.runs.contains { run in
      guard let url = run.link else { return false }
      return AgentFileReference(linkURL: url) != nil
    }
  }
}

// MARK: - Composer Drop Support

enum TranscriptComposerDrop {
  static let acceptedTypes: [UTType] = [.image, .fileURL, .plainText, .sourceCode, .url, .data, .item]

  /// Categorizes dropped item providers so images attach as photos, non-image
  /// files and `.agentFile` items stage through `ComposerFileImporter`, and
  /// plain text / code blocks insert into the draft (or as a Pasted Text card
  /// when long).
  static func hasImage(_ provider: NSItemProvider) -> Bool {
    provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
      || provider.canLoadObject(ofClass: UIImage.self)
  }

  static func hasFile(_ provider: NSItemProvider) -> Bool {
    guard !hasImage(provider) else { return false }
    if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
      return true
    }
    return !hasText(provider) && (
      provider.hasItemConformingToTypeIdentifier(UTType.data.identifier)
        || provider.hasItemConformingToTypeIdentifier(UTType.item.identifier)
    )
  }

  static func hasText(_ provider: NSItemProvider) -> Bool {
    guard !hasImage(provider),
          !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else {
      return false
    }
    return provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
      || provider.hasItemConformingToTypeIdentifier(UTType.sourceCode.identifier)
      || provider.canLoadObject(ofClass: NSString.self)
  }

  static func loadText(from provider: NSItemProvider, completion: @escaping @MainActor @Sendable (String?) -> Void) {
    if provider.canLoadObject(ofClass: NSString.self) {
      _ = provider.loadObject(ofClass: NSString.self) { object, _ in
        let string = (object as? NSString).map(String.init)
        Task { @MainActor in completion(string) }
      }
      return
    }
    let typeID = provider.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier)
      ? UTType.utf8PlainText.identifier
      : UTType.plainText.identifier
    _ = provider.loadDataRepresentation(forTypeIdentifier: typeID) { data, _ in
      let string = data.flatMap { String(data: $0, encoding: .utf8) }
      Task { @MainActor in completion(string) }
    }
  }
}

// MARK: - SwiftUI View Modifier & UIKit Anchor

extension View {
  /// Makes this transcript surface draggable into another app or the composer.
  @ViewBuilder
  func transcriptDragSource(
    _ payload: TranscriptDragPayload?,
    cornerRadius: CGFloat = TranscriptMetrics.cardCornerRadius,
    surface: TranscriptDragSurfaceStyle = .card
  ) -> some View {
    if let payload {
      modifier(TranscriptDragSourceModifier(payload: payload, cornerRadius: cornerRadius, surface: surface))
    } else {
      self
    }
  }
}

private struct TranscriptDragSourceModifier: ViewModifier {
  let payload: TranscriptDragPayload
  let cornerRadius: CGFloat
  let surface: TranscriptDragSurfaceStyle
  @Environment(\.transcriptDragContext) private var context

  func body(content: Content) -> some View {
    content.background(
      TranscriptDragAnchor(
        payload: payload,
        cornerRadius: cornerRadius,
        surfaceStyle: surface,
        context: context
      )
      .accessibilityHidden(true)
    )
  }
}

private struct TranscriptDragAnchor: UIViewRepresentable {
  let payload: TranscriptDragPayload
  let cornerRadius: CGFloat
  let surfaceStyle: TranscriptDragSurfaceStyle
  let context: TranscriptDragContext

  func makeUIView(context: Context) -> TranscriptDragAnchorView {
    TranscriptDragAnchorView()
  }

  func updateUIView(_ uiView: TranscriptDragAnchorView, context: Context) {
    uiView.payload = payload
    uiView.cornerRadius = cornerRadius
    uiView.surfaceStyle = surfaceStyle
    uiView.dragContext = self.context
    uiView.attachHostIfNeeded()
    DispatchQueue.main.async { [weak uiView] in
      uiView?.attachHostIfNeeded()
    }
  }

  static func dismantleUIView(_ uiView: TranscriptDragAnchorView, coordinator: ()) {
    uiView.detachFromHost()
  }
}

struct ResolvedTranscriptDrag {
  var itemProvider: NSItemProvider
  var rectInAnchor: CGRect
  var textLineRectsInAnchor: [CGRect]?
  var cornerRadius: CGFloat
  var surfaceStyle: TranscriptDragSurfaceStyle
}

final class TranscriptDragAnchorView: UIView {
  var payload: TranscriptDragPayload?
  var cornerRadius: CGFloat = TranscriptMetrics.cardCornerRadius
  var surfaceStyle: TranscriptDragSurfaceStyle = .card
  var dragContext = TranscriptDragContext()
  private var linkLayout: LinkHitLayout?
  private(set) var coordinator: TranscriptCellDragCoordinator?

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    backgroundColor = .clear
    isAccessibilityElement = false
    accessibilityElementsHidden = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var frame: CGRect {
    didSet {
      if superview != nil { attachHostIfNeeded() }
    }
  }

  override var bounds: CGRect {
    didSet {
      if superview != nil { attachHostIfNeeded() }
    }
  }

  override func didMoveToSuperview() {
    super.didMoveToSuperview()
    if superview != nil {
      attachHostIfNeeded()
      DispatchQueue.main.async { [weak self] in
        self?.attachHostIfNeeded()
      }
    } else {
      detachFromHost()
    }
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window != nil {
      attachHostIfNeeded()
      DispatchQueue.main.async { [weak self] in
        self?.attachHostIfNeeded()
      }
    } else if superview == nil {
      detachFromHost()
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    if superview != nil {
      attachHostIfNeeded()
    }
  }

  func attachHostIfNeeded() {
    guard superview != nil, let rootHost = Self.findRootHost(from: self) else { return }
    let hostCoordinator = TranscriptCellDragCoordinator.install(on: rootHost)
    hostCoordinator.register(self)
    if let immediateHost = Self.findImmediateInteractiveAncestor(from: self), immediateHost !== rootHost {
      _ = TranscriptCellDragCoordinator.install(on: immediateHost, root: hostCoordinator)
    }
    hostCoordinator.installOnNestedScrollHosts()
    coordinator = hostCoordinator
  }

  func detachFromHost() {
    coordinator?.unregister(self)
    coordinator = nil
  }

  func resolveDrag(at point: CGPoint) -> ResolvedTranscriptDrag? {
    guard let payload, bounds.width > 0, bounds.height > 0 else { return nil }
    switch payload {
    case let .inlineFileLinks(text, textStyle, font, lineSpacing):
      guard bounds.insetBy(dx: -6, dy: -5).contains(point) else { return nil }
      let layout = linkLayout ?? LinkHitLayout()
      linkLayout = layout
      layout.update(text: text, textStyle: textStyle, font: font, lineSpacing: lineSpacing, width: bounds.width, traits: traitCollection)
      guard let match = layout.fileLink(at: point), !match.rects.isEmpty else { return nil }
      let unionRect = match.rects.dropFirst().reduce(match.rects[0]) { $0.union($1) }
      let provider = TranscriptDragPayload.agentFile(file: match.file).makeItemProvider(context: dragContext)
      return ResolvedTranscriptDrag(
        itemProvider: provider,
        rectInAnchor: unionRect,
        textLineRectsInAnchor: match.rects,
        cornerRadius: 6,
        surfaceStyle: .inlineLink
      )

    default:
      guard bounds.contains(point) else { return nil }
      return ResolvedTranscriptDrag(
        itemProvider: payload.makeItemProvider(context: dragContext),
        rectInAnchor: bounds,
        textLineRectsInAnchor: nil,
        cornerRadius: cornerRadius,
        surfaceStyle: surfaceStyle
      )
    }
  }

  private static func findImmediateInteractiveAncestor(from view: UIView) -> UIView? {
    var candidate = view.superview
    while let current = candidate {
      if current.isUserInteractionEnabled { return current }
      candidate = current.superview
    }
    return nil
  }

  private static func findRootHost(from view: UIView) -> UIView? {
    var candidate = view.superview
    var lastInteractive: UIView?
    while let current = candidate {
      if let cell = current as? UICollectionViewCell {
        if cell.contentView.subviews.count == 1,
           let singleHost = cell.contentView.subviews.first,
           singleHost.isUserInteractionEnabled,
           !(singleHost is LinkMenuView) {
          return singleHost
        }
        return cell.contentView
      }
      if current is UICollectionView || current is UIWindow {
        break
      }
      if current.isUserInteractionEnabled, !(current is LinkMenuView) {
        lastInteractive = current
      }
      candidate = current.superview
    }
    return lastInteractive
  }
}

/// Coordinates `UIDragInteraction` across a transcript cell's hosting views
/// without intercepting hit-testing, scrolling, text selection, or menus.
final class TranscriptCellDragCoordinator: NSObject, UIDragInteractionDelegate {
  private final class ActiveDrag {
    weak var anchor: TranscriptDragAnchorView?
    let resolved: ResolvedTranscriptDrag

    init(anchor: TranscriptDragAnchorView, resolved: ResolvedTranscriptDrag) {
      self.anchor = anchor
      self.resolved = resolved
    }
  }

  weak var rootView: UIView?
  let anchors = NSHashTable<TranscriptDragAnchorView>.weakObjects()
  private let attachedInteractions = NSHashTable<UIDragInteraction>.weakObjects()
  private var liftView: UIImageView?
  private var pendingRelease: DispatchWorkItem?
  private static let allLiftViews = NSHashTable<UIView>.weakObjects()
  private static var associatedCoordinatorKey: UInt8 = 0
#if DEBUG || PERF
  static let isTraced = ProcessInfo.processInfo.arguments.contains("-lab-drag-trace")
#else
  static let isTraced = false
#endif

  init(rootView: UIView) {
    self.rootView = rootView
    super.init()
  }

  static func install(on view: UIView, root: TranscriptCellDragCoordinator? = nil) -> TranscriptCellDragCoordinator {
    if let existing = view.interactions.compactMap({ ($0 as? UIDragInteraction)?.delegate as? TranscriptCellDragCoordinator }).first {
      for case let drag as UIDragInteraction in view.interactions where drag.delegate === existing && !drag.isEnabled {
        drag.isEnabled = true
      }
      return existing
    }
    let coordinator = root ?? (objc_getAssociatedObject(view, &associatedCoordinatorKey) as? TranscriptCellDragCoordinator) ?? TranscriptCellDragCoordinator(rootView: view)
    objc_setAssociatedObject(view, &associatedCoordinatorKey, coordinator, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    let drag = UIDragInteraction(delegate: coordinator)
    drag.isEnabled = true
    view.addInteraction(drag)
    coordinator.attachedInteractions.add(drag)
    return coordinator
  }

  func register(_ anchor: TranscriptDragAnchorView) {
    anchors.add(anchor)
    updateEnabledState()
  }

  func unregister(_ anchor: TranscriptDragAnchorView) {
    anchors.remove(anchor)
    updateEnabledState()
  }

  /// Installs the same drag coordinator on interactive subviews inside the
  /// cell (such as `UIScrollView` and inner `_UIHostingView` instances for
  /// `MarkdownBand` or `AgentFileCards`), so `UIDragInteraction` and SwiftUI's
  /// `UIContextMenuInteraction` sit on the exact same `UIView`.
  func installOnNestedScrollHosts() {
    guard let rootView else { return }
    installInInteractiveSubtrees(of: rootView)
  }

  private func installInInteractiveSubtrees(of view: UIView) {
    for subview in view.subviews {
      guard !(subview is LinkMenuView), !(subview is UIImageView), !(subview is TranscriptDragAnchorView) else {
        continue
      }
      if subview.isUserInteractionEnabled {
        _ = Self.install(on: subview, root: self)
      }
      installInInteractiveSubtrees(of: subview)
    }
  }

  private func updateEnabledState() {
    let hasActiveAnchors = anchors.allObjects.contains { $0.superview != nil && $0.payload != nil }
    for drag in attachedInteractions.allObjects where drag.isEnabled != hasActiveAnchors {
      drag.isEnabled = hasActiveAnchors
    }
  }

  private func releaseLiftView() {
    pendingRelease?.cancel()
    pendingRelease = nil
    liftView?.removeFromSuperview()
    liftView = nil
  }

  private static func releaseAllLiftViews() {
    for view in allLiftViews.allObjects {
      view.removeFromSuperview()
    }
    allLiftViews.removeAllObjects()
  }

  // MARK: - UIDragInteractionDelegate

  func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: any UIDragSession) -> [UIDragItem] {
    installOnNestedScrollHosts()
    guard let interactionView = interaction.view else { return [] }
    let point = session.location(in: interactionView)

    // Let the deepest view with an active drag interaction handle the touch,
    // so an inner scroll host and outer cell host never duplicate items.
    if let hit = interactionView.hitTest(point, with: nil) {
      var current: UIView? = hit
      while let view = current, view !== interactionView {
        if view is LinkMenuView {
          return []
        }
        if view.interactions.contains(where: {
          guard let drag = $0 as? UIDragInteraction else { return false }
          return drag.delegate === self && drag.isEnabled
        }) {
          return []
        }
        current = view.superview
      }
    }

    guard let (anchor, resolved) = bestAnchor(at: point, in: interactionView),
          !Self.selectionOwnsHold(session, above: interactionView, over: anchor.payload)
    else {
      return []
    }
    let item = UIDragItem(itemProvider: resolved.itemProvider)
    item.localObject = ActiveDrag(anchor: anchor, resolved: resolved)
#if DEBUG
    LabMarks.mark("transcript_drag_begin")
#endif
    return [item]
  }

  func dragInteraction(
    _ interaction: UIDragInteraction,
    previewForLifting item: UIDragItem,
    session: any UIDragSession
  ) -> UITargetedDragPreview? {
    guard let active = item.localObject as? ActiveDrag,
          let anchor = active.anchor,
          let window = anchor.window
    else { return nil }

    let resolved = active.resolved
    if resolved.surfaceStyle == .inlineLink,
       let rects = resolved.textLineRectsInAnchor, !rects.isEmpty,
       let host = interaction.view {
      let hostRects = rects.map { anchor.convert($0, to: host).insetBy(dx: -4, dy: -2) }
      let parameters = UIPreviewParameters(textLineRects: hostRects.map(NSValue.init(cgRect:)))
      return UITargetedDragPreview(view: host, parameters: parameters)
    }

    releaseLiftView()
    let rectInAnchor = resolved.rectInAnchor
    let frameInWindow = anchor.convert(rectInAnchor, to: window)
    guard frameInWindow.width > 1, frameInWindow.height > 1 else { return nil }

    let source: UIView = Self.enclosingCellContentView(for: anchor) ?? rootView ?? anchor
    let originInSource = anchor.convert(rectInAnchor.origin, to: source)
    let radius: CGFloat = switch resolved.surfaceStyle {
    case .band: max(resolved.cornerRadius, 10)
    case .card, .bubble, .inlineLink: resolved.cornerRadius
    }
    let surfaceColor: UIColor = switch resolved.surfaceStyle {
    case .card:
      UIColor.secondarySystemBackground.resolvedColor(with: anchor.traitCollection)
    case .band, .bubble, .inlineLink:
      UIColor.systemBackground.resolvedColor(with: anchor.traitCollection)
    }

    let bounds = CGRect(origin: .zero, size: frameInWindow.size)
    let clipPath = UIBezierPath(roundedRect: bounds, cornerRadius: radius)
    let snapshot = UIGraphicsImageRenderer(bounds: bounds).image { rendererContext in
      clipPath.addClip()
      surfaceColor.setFill()
      clipPath.fill()
      let drawRect = CGRect(
        origin: CGPoint(x: -originInSource.x, y: -originInSource.y),
        size: source.bounds.size
      )
      if !source.drawHierarchy(in: drawRect, afterScreenUpdates: false) {
        rendererContext.cgContext.translateBy(x: -originInSource.x, y: -originInSource.y)
        source.layer.render(in: rendererContext.cgContext)
      }
    }

    let lift = UIImageView(image: snapshot)
    lift.frame = frameInWindow
    lift.isUserInteractionEnabled = false
    if Self.isTraced {
      lift.isAccessibilityElement = true
      lift.accessibilityIdentifier = "transcript-drag-lift-view"
    }
    window.addSubview(lift)
    Self.allLiftViews.add(lift)
    liftView = lift

    // Schedule a fallback cleanup in case a brief hold lifts the preview but
    // ends before `sessionWillBegin` is reached.
    let cleanup = DispatchWorkItem { [weak self] in
      self?.releaseLiftView()
    }
    pendingRelease = cleanup
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: cleanup)

    let parameters = UIPreviewParameters()
    parameters.backgroundColor = .clear
    parameters.visiblePath = UIBezierPath(roundedRect: lift.bounds, cornerRadius: radius)
    return UITargetedDragPreview(view: lift, parameters: parameters)
  }

  func dragInteraction(_ interaction: UIDragInteraction, sessionWillBegin session: any UIDragSession) {
    pendingRelease?.cancel()
    pendingRelease = nil
  }

  func dragInteraction(
    _ interaction: UIDragInteraction,
    session: any UIDragSession,
    didEndWith operation: UIDropOperation
  ) {
    releaseLiftView()
    Self.releaseAllLiftViews()
  }

  func dragInteraction(
    _ interaction: UIDragInteraction,
    item: UIDragItem,
    willAnimateCancelWith animator: any UIDragAnimating
  ) {
    animator.addCompletion { [weak self] _ in
      self?.releaseLiftView()
      Self.releaseAllLiftViews()
    }
  }

  // MARK: - Anchor Lookup

  /// A selection on the move owns its touch, and so does a hold that
  /// selects reply code or a formula: nothing lifts from under them.
  private static func selectionOwnsHold(_ session: any UIDragSession, above view: UIView, over payload: TranscriptDragPayload?) -> Bool {
    var cursor = view.superview
    while let current = cursor {
      if let list = current as? TranscriptCollectionView {
        if (list.selectionOverlay as? TranscriptReplySelectionView)?.isDragging == true { return true }
        guard case .code? = payload else { return false }
        return list.selectionOwnsHold(session.location(in: list))
      }
      cursor = current.superview
    }
    return false
  }

  private func bestAnchor(at point: CGPoint, in interactionView: UIView) -> (TranscriptDragAnchorView, ResolvedTranscriptDrag)? {
    var matches: [(anchor: TranscriptDragAnchorView, resolved: ResolvedTranscriptDrag, isInlineLink: Bool, area: CGFloat)] = []
    for anchor in anchors.allObjects {
      guard anchor.window != nil, !anchor.isHidden, anchor.alpha > 0.01,
            anchor.bounds.width > 0, anchor.bounds.height > 0,
            Self.isVisibleInEnclosingScrollViews(point: point, from: interactionView, anchor: anchor)
      else { continue }
      let localPoint = anchor.convert(point, from: interactionView)
      guard let resolved = anchor.resolveDrag(at: localPoint) else { continue }
      let isInline = if case .inlineFileLinks? = anchor.payload { true } else { false }
      let area = resolved.rectInAnchor.width * resolved.rectInAnchor.height
      matches.append((anchor, resolved, isInline, area))
    }
    matches.sort { lhs, rhs in
      if lhs.isInlineLink != rhs.isInlineLink { return lhs.isInlineLink }
      return lhs.area < rhs.area
    }
    return matches.first.map { ($0.anchor, $0.resolved) }
  }

  private static func isVisibleInEnclosingScrollViews(point: CGPoint, from interactionView: UIView, anchor: UIView) -> Bool {
    var candidate = anchor.superview
    while let current = candidate {
      if current is UICollectionViewCell || current is UICollectionView || current is UIWindow {
        break
      }
      if let scrollView = current as? UIScrollView {
        let scrollPoint = scrollView.convert(point, from: interactionView)
        if !scrollView.bounds.contains(scrollPoint) { return false }
      }
      candidate = current.superview
    }
    return true
  }

  private static func enclosingCellContentView(for view: UIView) -> UIView? {
    var candidate = view.superview
    while let current = candidate {
      if let cell = current as? UICollectionViewCell { return cell.contentView }
      candidate = current.superview
    }
    return nil
  }
}
