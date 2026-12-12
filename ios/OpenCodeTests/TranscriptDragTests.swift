import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import OpenCode

@Suite("Transcript Drag Sources")
struct TranscriptDragTests {
  @Test func codePayloadRegistersLanguageUTTypeAndPlainTextOffMainThread() async throws {
    let source = "struct Greeting {\n  let message = \"Hello\"\n}"
    let payload = TranscriptDragPayload.code(source: source, language: "swift")
    let provider = payload.makeItemProvider()

    #expect(provider.suggestedName == "snippet.swift")
    #expect(provider.hasItemConformingToTypeIdentifier(UTType.swiftSource.identifier))
    #expect(provider.hasItemConformingToTypeIdentifier(UTType.sourceCode.identifier))
    #expect(provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier))

    let (swiftData, ranOffMain) = try await loadDataAndThread(
      from: provider,
      typeIdentifier: UTType.swiftSource.identifier
    )
    #expect(String(data: swiftData, encoding: .utf8) == source)
    #expect(ranOffMain, "Code representation should be encoded off the main thread")

    let loadedString = try await loadString(from: provider)
    #expect(loadedString == source)
  }

  @Test func codeLanguageMappingCoversCommonFenceTags() {
    #expect(TranscriptDragPayload.codeUTType(for: "swift") == .swiftSource)
    #expect(TranscriptDragPayload.codeUTType(for: "ts")?.conforms(to: .sourceCode) == true)
    #expect(TranscriptDragPayload.codeUTType(for: "tsx")?.conforms(to: .sourceCode) == true)
    #expect(TranscriptDragPayload.codeUTType(for: "js") == .javaScript)
    #expect(TranscriptDragPayload.codeUTType(for: "json") == .json)
    #expect(TranscriptDragPayload.codeUTType(for: "py") == .pythonScript)
    #expect(TranscriptDragPayload.codeUTType(for: "sh") == .shellScript)
    #expect(TranscriptDragPayload.codeUTType(for: "yaml") == .yaml)
    #expect(TranscriptDragPayload.codeUTType(for: "html") == .html)
    #expect(TranscriptDragPayload.codeUTType(for: "xml") == .xml)
    #expect(TranscriptDragPayload.codeUTType(for: "c") == .cSource)
    #expect(TranscriptDragPayload.codeUTType(for: "cpp") == .cPlusPlusSource)
    #expect(TranscriptDragPayload.codeUTType(for: "objc") == .objectiveCSource)
    #expect(TranscriptDragPayload.codeUTType(for: nil) == nil)

    let untagged = TranscriptDragPayload.code(source: "echo hi", language: nil).makeItemProvider()
    #expect(untagged.suggestedName == "snippet.txt")
    #expect(untagged.hasItemConformingToTypeIdentifier(UTType.plainText.identifier))
  }

  @Test func imageAttachmentSniffsMagicBytesAndLoadsOffMainThread() async throws {
    let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01])
    let jpegHeader = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46])
    let gifHeader = Data("GIF89a\0\0".utf8)
    let webpHeader = Data("RIFF\0\0\0\0WEBP".utf8)

    #expect(TranscriptDragPayload.imageUTType(for: pngHeader, fileName: "capture") == .png)
    #expect(TranscriptDragPayload.imageUTType(for: jpegHeader, fileName: "photo.png") == .jpeg)
    #expect(TranscriptDragPayload.imageUTType(for: gifHeader, fileName: "anim") == .gif)
    #expect(TranscriptDragPayload.imageUTType(for: webpHeader, fileName: "frame") == .webP)

    let provider = TranscriptDragPayload.imageAttachment(
      id: "img-1",
      data: jpegHeader,
      name: "camera-roll"
    ).makeItemProvider()

    #expect(provider.suggestedName == "camera-roll.jpeg" || provider.suggestedName == "camera-roll.jpg")
    #expect(provider.hasItemConformingToTypeIdentifier(UTType.jpeg.identifier))

    let (loaded, ranOffMain) = try await loadDataAndThread(
      from: provider,
      typeIdentifier: UTType.jpeg.identifier
    )
    #expect(loaded == jpegHeader)
    #expect(ranOffMain, "Image attachment bytes should be provided off the main thread")
  }

  @Test func decodedUIImagePayloadEncodesPNGOffMainThread() async throws {
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12))
    let image = renderer.image { context in
      UIColor.systemBlue.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 12, height: 12))
    }

    let provider = TranscriptDragPayload.image(image: image, name: "diagram").makeItemProvider()
    #expect(provider.suggestedName == "diagram.png")
    #expect(provider.hasItemConformingToTypeIdentifier(UTType.png.identifier))

    let (pngData, ranOffMain) = try await loadDataAndThread(
      from: provider,
      typeIdentifier: UTType.png.identifier
    )
    #expect(pngData.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    #expect(ranOffMain)
  }

  @Test func agentFilePayloadServesLocalFileAndRemoteServerFile() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appending(path: "TranscriptDragTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let localURL = tempDir.appending(path: "Sample.swift", directoryHint: .notDirectory)
    let localContents = "import Foundation\nlet answer = 42\n"
    try Data(localContents.utf8).write(to: localURL, options: .atomic)

    let localRef = AgentFileReference(path: localURL.path(percentEncoded: false))
    let localProvider = TranscriptDragPayload.agentFile(file: localRef).makeItemProvider()
    #expect(localProvider.suggestedName == "Sample.swift")
    #expect(localProvider.hasItemConformingToTypeIdentifier(UTType.swiftSource.identifier))

    let loadedLocalData = try await loadFileData(
      from: localProvider,
      typeIdentifier: UTType.swiftSource.identifier
    )
    #expect(String(data: loadedLocalData, encoding: .utf8) == localContents)

    // Remote server file via AgentFileLoader (`TranscriptDragPayload.fileTransfer`).
    let server = OpenCodeServer(
      url: "http://127.0.0.1:4096",
      username: "opencode",
      password: "pw"
    )
    let remoteRef = AgentFileReference(path: "docs/notes.md")
    let remotePayload = Data("# Drag Notes\nHello from server".utf8)

    let requestedURLBox = LockIsolated<URL?>(nil)
    let remoteData = try await TranscriptDragPayload.$fileTransfer.withValue({ request, progress in
      requestedURLBox.setValue(request.url)
      progress(Int64(remotePayload.count), Int64(remotePayload.count))
      let fileURL = tempDir.appending(path: "response-\(UUID().uuidString).md")
      try remotePayload.write(to: fileURL, options: .atomic)
      let response = HTTPURLResponse(
        url: request.url ?? URL(string: "http://127.0.0.1:4096")!,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "text/markdown"]
      )!
      return (fileURL, response)
    }) {
      let provider = TranscriptDragPayload.agentFile(
        file: remoteRef,
        server: server,
        directory: "/workspace/app"
      ).makeItemProvider()
      return try await loadFileData(from: provider, typeIdentifier: UTType.item.identifier)
    }

    #expect(String(data: remoteData, encoding: .utf8) == "# Drag Notes\nHello from server")
    let requestedURL = try #require(requestedURLBox.value)
    #expect(requestedURL.path.contains("/api/fs/read/docs/notes.md"))
    #expect(requestedURL.query()?.contains("/workspace/app") == true)
  }

  @Test func pastedTextURLAndMessagePayloadsProvideExpectedRepresentations() async throws {
    let pasteProvider = TranscriptDragPayload.pastedText(
      text: "line 1\nline 2",
      name: "Pasted Text"
    ).makeItemProvider()
    #expect(pasteProvider.suggestedName == "Pasted Text.txt")
    #expect(pasteProvider.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier))
    #expect(try await loadString(from: pasteProvider) == "line 1\nline 2")

    let url = try #require(URL(string: "https://opencode.ai/docs"))
    let urlProvider = TranscriptDragPayload.url(url).makeItemProvider()
    #expect(urlProvider.suggestedName == "opencode.ai")
    #expect(urlProvider.canLoadObject(ofClass: NSURL.self))
    #expect(try await loadString(from: urlProvider) == "https://opencode.ai/docs")

    let textProvider = TranscriptDragPayload.text("Whole assistant reply").makeItemProvider()
    #expect(textProvider.suggestedName == "message.txt")
    #expect(try await loadString(from: textProvider) == "Whole assistant reply")

    let blocks = OpenCodeMarkdownBlock.blocks(from: "Paragraph one.\n\n```swift\nlet y = 2\n```")
    let blocksProvider = TranscriptDragPayload.markdownBlocks(blocks).makeItemProvider()
    #expect(blocksProvider.suggestedName == "message.txt")
    let (loadedMarkdown, markdownOffMain) = try await loadStringAndThread(from: blocksProvider)
    #expect(loadedMarkdown == OpenCodeMarkdownBlock.markdown(from: blocks))
    #expect(markdownOffMain, "Reply markdown blocks should serialize off the main thread")
  }

  @Test func fallbackCachedImageCleansUpTemporaryDirectory() async throws {
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
    let cachedImage = renderer.image { context in
      UIColor.systemGreen.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    }
    let missingPath = "/tmp/nonexistent-transcript-drag-\(UUID().uuidString).png"
    let provider = TranscriptDragPayload.agentFile(
      file: AgentFileReference(path: missingPath),
      cachedImage: cachedImage
    ).makeItemProvider()

    let (copiedData, tempFolderURL) = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URL), Error>) in
      _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.png.identifier) { url, error in
        if let url, let data = try? Data(contentsOf: url) {
          continuation.resume(returning: (data, url.deletingLastPathComponent()))
        } else {
          continuation.resume(throwing: error ?? CocoaError(.fileNoSuchFile))
        }
      }
    }
    #expect(copiedData.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    // Give the completion callback's post-call cleanup line a brief moment to finish.
    try await Task.sleep(for: .milliseconds(50))
    let matchingDirs = (try? FileManager.default.contentsOfDirectory(
      at: FileManager.default.temporaryDirectory,
      includingPropertiesForKeys: nil
    ))?.filter { $0.lastPathComponent == tempFolderURL.lastPathComponent } ?? []
    #expect(matchingDirs.isEmpty, "Temporary TranscriptDrag-<UUID> folder should be removed after completion")
  }

  @Test @MainActor func inlineFileLinkDetectionAndHitLayout() throws {
    let fileRef = AgentFileReference(path: "OpenCode/App.swift")
    var attributed = AttributedString("See ")
    var linked = AttributedString("OpenCode/App.swift")
    linked.link = fileRef.linkURL
    attributed.append(linked)
    attributed.append(AttributedString(" for details."))

    #expect(TranscriptDragPayload.hasInlineFileLinks(in: attributed))

    var webOnly = AttributedString("Visit opencode.ai")
    webOnly.link = URL(string: "https://opencode.ai")
    #expect(!TranscriptDragPayload.hasInlineFileLinks(in: webOnly))

    let layout = LinkHitLayout()
    layout.update(
      text: attributed,
      textStyle: .body,
      lineSpacing: 3,
      width: 320,
      traits: UITraitCollection(preferredContentSizeCategory: .large)
    )
    // A point over the linked filename resolves `fileLink(at:)` and not `link(at:)`.
    let hitPoint = CGPoint(x: 80, y: 10)
    let fileMatch = try #require(layout.fileLink(at: hitPoint))
    #expect(fileMatch.file == fileRef)
    #expect(!fileMatch.rects.isEmpty)
    #expect(layout.link(at: hitPoint) == nil)
  }

  @Test @MainActor func composerDropCategorizesImageFileAndTextProviders() async throws {
    #expect(TranscriptComposerDrop.acceptedTypes.starts(with: [.image, .fileURL]))
    #expect(TranscriptComposerDrop.acceptedTypes.contains(.plainText))
    #expect(TranscriptComposerDrop.acceptedTypes.contains(.sourceCode))
    #expect(TranscriptComposerDrop.acceptedTypes.contains(.data))
    #expect(TranscriptComposerDrop.acceptedTypes.contains(.item))

    let codeProvider = TranscriptDragPayload.code(source: "let x = 1", language: "swift").makeItemProvider()
    #expect(!TranscriptComposerDrop.hasImage(codeProvider))
    #expect(!TranscriptComposerDrop.hasFile(codeProvider))
    #expect(TranscriptComposerDrop.hasText(codeProvider))

    let loadedCode = await withCheckedContinuation { continuation in
      TranscriptComposerDrop.loadText(from: codeProvider) { text in
        continuation.resume(returning: text)
      }
    }
    #expect(loadedCode == "let x = 1")

    // Both PDF and Swift `.agentFile` payloads are recognized as file drops and
    // stage through `ComposerFileImporter`.
    let tempDir = FileManager.default.temporaryDirectory
      .appending(path: "TranscriptComposerFileDrop-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let pdfURL = tempDir.appending(path: "report.pdf", directoryHint: .notDirectory)
    let pdfBytes = Data("%PDF-1.7 sample".utf8)
    try pdfBytes.write(to: pdfURL, options: .atomic)
    let pdfProvider = TranscriptDragPayload.agentFile(
      file: AgentFileReference(path: pdfURL.path(percentEncoded: false))
    ).makeItemProvider()
    #expect(!TranscriptComposerDrop.hasImage(pdfProvider))
    #expect(TranscriptComposerDrop.hasFile(pdfProvider))
    #expect(!TranscriptComposerDrop.hasText(pdfProvider))

    let swiftURL = tempDir.appending(path: "Agent.swift", directoryHint: .notDirectory)
    let swiftBytes = Data("struct Agent {}\n".utf8)
    try swiftBytes.write(to: swiftURL, options: .atomic)
    let swiftFileProvider = TranscriptDragPayload.agentFile(
      file: AgentFileReference(path: swiftURL.path(percentEncoded: false))
    ).makeItemProvider()
    #expect(!TranscriptComposerDrop.hasImage(swiftFileProvider))
    #expect(TranscriptComposerDrop.hasFile(swiftFileProvider))
    #expect(!TranscriptComposerDrop.hasText(swiftFileProvider))

    let importer = ComposerFileImporter()
    let stagedFiles = await withCheckedContinuation { (continuation: CheckedContinuation<[ComposerStagedFile], Never>) in
      importer.start(
        [.itemProvider(pdfProvider), .itemProvider(swiftFileProvider)],
        onStaged: { continuation.resume(returning: $0) },
        onFailure: { _ in continuation.resume(returning: []) }
      )
    }
    defer { stagedFiles.forEach { ComposerFileStaging.discard($0.url) } }
    #expect(stagedFiles.count == 2)
    #expect(stagedFiles.map(\.name) == ["report.pdf", "Agent.swift"])
    #expect(stagedFiles.map(\.size) == [Int64(pdfBytes.count), Int64(swiftBytes.count)])
  }

  @Test @MainActor func linkMenuViewAlwaysTakesDrags() {
    let linkView = LinkMenuView()
    #expect(linkView.interactions.contains { ($0 as? UIDragInteraction)?.isEnabled == true })
  }

  @Test @MainActor func codeBlockInstallsDragCoordinator() async throws {
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
    let block = try #require(OpenCodeMarkdownBlock.blocks(from: "```swift\nprint(1)\n```").first)

    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let onHost = UIHostingController(
      rootView: MarkdownBlockView(block: block, server: server, directory: "/workspace")
    )
    onHost.view.frame = CGRect(x: 0, y: 0, width: 390, height: 400)
    window.addSubview(onHost.view)
    window.makeKeyAndVisible()
    defer {
      onHost.view.removeFromSuperview()
      window.isHidden = true
    }
    onHost.view.setNeedsLayout()
    onHost.view.layoutIfNeeded()
    await Task.yield()

    let coordinators = findDragCoordinators(in: onHost.view)
    #expect(!coordinators.isEmpty)
    let anchors = findDragAnchors(in: onHost.view)
    #expect(!anchors.isEmpty)
    for anchor in anchors {
      #expect(anchor.isUserInteractionEnabled == false)
    }
    let resolved = try #require(anchors.first?.resolveDrag(at: CGPoint(x: 20, y: 20)))
    #expect(resolved.itemProvider.hasItemConformingToTypeIdentifier(UTType.swiftSource.identifier))
  }
}

// MARK: - Helpers

private func loadDataAndThread(
  from provider: NSItemProvider,
  typeIdentifier: String
) async throws -> (Data, Bool) {
  try await withCheckedThrowingContinuation { continuation in
    _ = provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, error in
      let offMain = !Thread.isMainThread
      if let data {
        continuation.resume(returning: (data, offMain))
      } else {
        continuation.resume(throwing: error ?? CocoaError(.coderReadCorrupt))
      }
    }
  }
}

private func loadFileData(
  from provider: NSItemProvider,
  typeIdentifier: String
) async throws -> Data {
  try await withCheckedThrowingContinuation { continuation in
    _ = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
      if let url, let data = try? Data(contentsOf: url) {
        continuation.resume(returning: data)
      } else {
        continuation.resume(throwing: error ?? CocoaError(.fileNoSuchFile))
      }
    }
  }
}

private func loadString(from provider: NSItemProvider) async throws -> String {
  try await loadStringAndThread(from: provider).0
}

private func loadStringAndThread(from provider: NSItemProvider) async throws -> (String, Bool) {
  try await withCheckedThrowingContinuation { continuation in
    _ = provider.loadObject(ofClass: NSString.self) { object, error in
      let offMain = !Thread.isMainThread
      if let string = object as? NSString {
        continuation.resume(returning: (String(string), offMain))
      } else {
        continuation.resume(throwing: error ?? CocoaError(.coderReadCorrupt))
      }
    }
  }
}

@MainActor
private func findDragCoordinators(in view: UIView) -> [TranscriptCellDragCoordinator] {
  var result: [TranscriptCellDragCoordinator] = view.interactions.compactMap {
    ($0 as? UIDragInteraction)?.delegate as? TranscriptCellDragCoordinator
  }
  for subview in view.subviews {
    result.append(contentsOf: findDragCoordinators(in: subview))
  }
  return result
}

@MainActor
private func findDragAnchors(in view: UIView) -> [TranscriptDragAnchorView] {
  var result: [TranscriptDragAnchorView] = []
  if let anchor = view as? TranscriptDragAnchorView {
    result.append(anchor)
  }
  for subview in view.subviews {
    result.append(contentsOf: findDragAnchors(in: subview))
  }
  return result
}
