import Foundation
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import OpenCode

@MainActor
struct ComposerItemProviderLoaderTests {
  private func attachment(_ data: Data, id: UUID) -> OpenCodeOutgoingAttachment {
    OpenCodeOutgoingAttachment(id: id, data: data, mime: "image/test")
  }

  private func waitForImport(_ importer: ComposerImageImporter) async {
    while importer.isLoading { await Task.yield() }
  }

  @Test
  func textViewRoutesImagePasteWithoutChangingText() {
    let view = ImagePasteTextView()
    view.text = "Keep this draft"
    let image = UIGraphicsImageRenderer(size: .init(width: 2, height: 2)).image { context in
      UIColor.blue.setFill()
      context.fill(.init(x: 0, y: 0, width: 2, height: 2))
    }
    let provider = NSItemProvider(object: image)
    var pasted: [NSItemProvider] = []
    view.imagePasteHandler = { pasted = $0 }

    view.paste(itemProviders: [provider])

    #expect(pasted.count == 1)
    #expect(view.text == "Keep this draft")
  }

  @Test
  func loadsFileBackedAndUIImageProviders() async throws {
    let renderer = UIGraphicsImageRenderer(size: .init(width: 4, height: 4))
    let image = renderer.image { context in
      UIColor.orange.setFill()
      context.fill(.init(x: 0, y: 0, width: 4, height: 4))
    }
    let jpeg = try #require(image.jpegData(compressionQuality: 1))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("jpg")
    try jpeg.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let fileProvider = try #require(NSItemProvider(contentsOf: url))
    let fileURLProvider = NSItemProvider(item: url as NSURL, typeIdentifier: UTType.fileURL.identifier)
    let objectProvider = NSItemProvider(object: image)

    var loaded: [Data] = []
    for provider in [fileProvider, fileURLProvider, objectProvider] {
      if let data = await ComposerItemProviderLoader.load(provider) { loaded.append(data) }
    }

    #expect(loaded.count == 3)
    #expect(loaded.allSatisfy { UIImage(data: $0) != nil })
  }

  @Test
  func imageImportPreservesMixedSourceOrder() async {
    let provider = NSItemProvider(item: Data([2]) as NSData, typeIdentifier: UTType.png.identifier)
    let importer = ComposerImageImporter()
    var imported: [UInt8] = []

    importer.start(
      [
        .data(Data([1])),
        .itemProvider(provider),
        .loader { Data([3]) },
      ],
      process: { [self] data, id in attachment(data, id: id) },
      onAttachment: { imported.append($0.data[0]) }
    )
    await waitForImport(importer)

    #expect(imported == [1, 2, 3])
  }

  /// The importer's own default (pastes, shares, quotes) is 4; the + menu
  /// and photo sheet pass 8.
  @Test(arguments: [4, 8])
  func imageImportEnforcesSelectionLimitOnce(limit: Int) async {
    let importer = ComposerImageImporter()
    var imported: [UInt8] = []

    if limit == 8 { #expect(AttachmentPickerButton.maxPhotoSelection == 8) }
    importer.start(
      (1...(limit + 2)).map { .data(Data([UInt8($0)])) },
      process: { [self] data, id in attachment(data, id: id) },
      onAttachment: { imported.append($0.data[0]) },
      limit: limit
    )
    await waitForImport(importer)

    #expect(imported == (1...limit).map { UInt8($0) })
  }

  @Test
  func secondImageImportCancelsFirst() async {
    let importer = ComposerImageImporter()
    var imported: [UInt8] = []

    importer.start(
      [.loader {
        try? await Task.sleep(for: .seconds(10))
        return Data([1])
      }],
      process: { [self] data, id in attachment(data, id: id) },
      onAttachment: { imported.append($0.data[0]) }
    )
    await Task.yield()
    importer.start(
      [.data(Data([2]))],
      process: { [self] data, id in attachment(data, id: id) },
      onAttachment: { imported.append($0.data[0]) }
    )
    await waitForImport(importer)

    #expect(imported == [2])
  }

  @Test
  func partialImageImportFailureKeepsSuccessfulImages() async {
    let importer = ComposerImageImporter()
    var imported: [UInt8] = []

    importer.start(
      [.data(Data([1])), .loader { nil }, .data(Data([3]))],
      process: { [self] data, id in attachment(data, id: id) },
      onAttachment: { imported.append($0.data[0]) }
    )
    await waitForImport(importer)

    #expect(imported == [1, 3])
  }

  @Test
  func failedImportSettlesSoTheNextImportCanStart() async {
    let importer = ComposerImageImporter()
    var results: [ComposerImageImporter.Result] = []
    var imported: [UInt8] = []

    importer.start([.loader { nil }], onAttachment: { _ in }, onCompletion: { results.append($0) })
    #expect(importer.isLoading)
    await waitForImport(importer)
    #expect(results.map(\.addedCount) == [0])

    importer.start(
      [.data(Data([7]))],
      process: { [self] data, id in attachment(data, id: id) },
      onAttachment: { imported.append($0.data[0]) },
      onCompletion: { results.append($0) }
    )
    await waitForImport(importer)
    #expect(imported == [7])
    #expect(results.map(\.addedCount) == [0, 1])
  }

  @Test
  func cancelledImportStopsLoadingAndNeverCompletes() async {
    let importer = ComposerImageImporter()
    let gate = AsyncStream<Void>.makeStream()
    var completions = 0

    importer.start(
      [.loader {
        for await _ in gate.stream { break }
        return Data([1])
      }],
      process: { [self] data, id in attachment(data, id: id) },
      onAttachment: { _ in Issue.record("A cancelled import must not attach") },
      onCompletion: { _ in completions += 1 }
    )
    await Task.yield()
    importer.cancel()
    #expect(!importer.isLoading)
    gate.continuation.yield()
    gate.continuation.finish()
    for _ in 0..<10 { await Task.yield() }
    #expect(completions == 0)
  }

  @Test(arguments: [false, true])
  func attachmentCallbackCanEndTheImport(supersede: Bool) async {
    let importer = ComposerImageImporter()
    var loads = 0
    var completions = 0
    var imported: [UInt8] = []

    importer.start(
      [.data(Data([1])), .loader { loads += 1; return Data([2]) }],
      process: { [self] data, id in attachment(data, id: id) },
      onAttachment: { attachment in
        imported.append(attachment.data[0])
        guard attachment.data[0] == 1 else { return }
        if supersede {
          importer.start([.data(Data([9]))], process: { [self] data, id in self.attachment(data, id: id) }, onAttachment: { imported.append($0.data[0]) })
        } else {
          importer.cancel()
        }
      },
      onCompletion: { _ in completions += 1 }
    )
    await waitForImport(importer)
    for _ in 0..<10 { await Task.yield() }

    #expect(loads == 0)
    #expect(completions == 0)
    #expect(imported == (supersede ? [1, 9] : [1]))
  }

  /// What the session passes (`keepsSendVisible`): the composer never
  /// offers a call, Voice set up or not; calls start from the drawer's Call
  /// button. Empty and idle, a dimmed Send keeps its place with dictation
  /// beside it; typing lights the same Send; a run puts Stop there.
  @Test(arguments: [
    (false, false, false, false, false, ComposerControls(trailing: .send(enabled: false), secondaryMic: .trailing, dictation: nil)),
    (false, false, false, false, true, ComposerControls(trailing: .send(enabled: false), secondaryMic: .leading, dictation: nil)),
    (false, false, false, true, true, ComposerControls(trailing: .send(enabled: true), secondaryMic: .leading, dictation: nil)),
    (true, false, false, false, true, ComposerControls(trailing: .mic, secondaryMic: .none, dictation: .init(isFinishing: false))),
    // Mid-run and empty: mic · Stop, nothing between them.
    (false, false, true, false, false, ComposerControls(trailing: .stop, secondaryMic: .trailing, dictation: nil)),
    (false, false, true, false, true, ComposerControls(trailing: .stop, secondaryMic: .leading, dictation: nil)),
    // Mid-run and typing: Send replaces Stop.
    (false, false, true, true, false, ComposerControls(trailing: .send(enabled: true), secondaryMic: .trailing, dictation: nil)),
    (false, false, true, true, true, ComposerControls(trailing: .send(enabled: true), secondaryMic: .leading, dictation: nil)),
    // Mid-run and dictating: the recording's controls.
    (true, false, true, false, true, ComposerControls(trailing: .stop, secondaryMic: .none, dictation: .init(isFinishing: false))),
    (false, true, true, false, true, ComposerControls(trailing: .stop, secondaryMic: .none, dictation: .init(isFinishing: true))),
  ])
  func composerKeepsDictationAndNeverACall(
    isDictating: Bool,
    isFinishing: Bool,
    isRunning: Bool,
    canSend: Bool,
    expanded: Bool,
    expected: ComposerControls
  ) {
    #expect(ComposerControls.make(
      isDictating: isDictating,
      isFinishing: isFinishing,
      isRunning: isRunning,
      canSend: canSend,
      expanded: expanded,
      keepsSendVisible: true
    ) == expected)
  }

  @Test(arguments: [
    (false, false, false, false, false, ComposerControls(trailing: .mic, secondaryMic: .none, dictation: nil)),
    (false, false, true, false, false, ComposerControls(trailing: .stop, secondaryMic: .trailing, dictation: nil)),
    (false, false, false, true, true, ComposerControls(trailing: .send(enabled: true), secondaryMic: .leading, dictation: nil)),
    (true, false, true, true, true, ComposerControls(trailing: .send(enabled: true), secondaryMic: .none, dictation: .init(isFinishing: false))),
    (false, true, true, true, true, ComposerControls(trailing: .send(enabled: true), secondaryMic: .none, dictation: .init(isFinishing: true))),
  ])
  func composerControlPresentation(
    isDictating: Bool,
    isFinishing: Bool,
    isRunning: Bool,
    canSend: Bool,
    expanded: Bool,
    expected: ComposerControls
  ) {
    #expect(ComposerControls.make(
      isDictating: isDictating,
      isFinishing: isFinishing,
      isRunning: isRunning,
      canSend: canSend,
      expanded: expanded
    ) == expected)
  }
}
