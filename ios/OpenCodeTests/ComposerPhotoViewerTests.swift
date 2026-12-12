import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct ComposerPhotoViewerTests {
  private static func jpeg(width: Int, height: Int, color: UIColor = .systemBlue) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).jpegData(withCompressionQuality: 0.8) { context in
      color.setFill()
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
  }

  private static func photo(_ id: Int, width: Int = 40, height: Int = 30) -> OpenCodeOutgoingAttachment {
    OpenCodeOutgoingAttachment(
      id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", id))!,
      data: jpeg(width: width, height: height),
      mime: "image/jpeg"
    )
  }

  @Test
  func mediaIDsNeverMatchTheAttachmentAndRoundTrip() {
    let id = UUID()
    let mediaID = ComposerPhotoViewer.mediaID(id)
    #expect(mediaID != id.uuidString)
    #expect(ComposerPhotoViewer.attachmentID(mediaID: mediaID) == id)
    #expect(ComposerPhotoViewer.attachmentID(mediaID: id.uuidString) == nil)
  }

  @Test
  func previewPagesThroughEveryPendingPhotoOpenedOnTheTappedOne() throws {
    let first = Self.photo(1, width: 40, height: 30)
    let paste = PastedText.attachment(String(repeating: "line\n", count: 400))
    let second = Self.photo(2, width: 20, height: 50)
    let preview = try #require(ComposerPhotoViewer.preview(attachments: [first, paste, second], selected: second.id))

    #expect(preview.id == ComposerPhotoViewer.mediaID(second.id))
    #expect(preview.pages.map(\.id) == [first, second].map { ComposerPhotoViewer.mediaID($0.id) })
    #expect(preview.pages.map(\.label) == ["Image attachment 1 of 2", "Image attachment 2 of 2"])
    #expect(preview.pages[0].image == nil && preview.pages[0].original == first.data)
    #expect(preview.pages[1].image != nil)
    #expect(preview.pages.allSatisfy { $0.displayTitle == nil }, "Generic labels show no title")
    let size = ByteCountFormatter.string(fromByteCount: Int64(second.data.count), countStyle: .file)
    #expect(preview.pages[1].detail == "JPEG · 20 × 50 · \(size)")
    #expect(ComposerPhotoViewer.preview(attachments: [first], selected: second.id) == nil)
  }

  @Test
  func coldHashDraftJoinsTheGalleryAndLoadsOnlyWhenSelected() async throws {
    let hash = String(repeating: "a", count: 64)
    let server = OpenCodeServer(url: "https://fixture.invalid", username: "", password: "")
    let first = Self.photo(1), cold = OpenCodeOutgoingAttachment(data: Data(), mime: "image/jpeg", mediaHash: hash)
    let preview = try #require(ComposerPhotoViewer.preview(attachments: [first, cold], selected: first.id, server: server))
    #expect(preview.pages.count == 2)
    #expect(preview.pages[1].image == nil && preview.pages[1].mediaHash == hash)
    let reads = LockIsolated<[String]>([])
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.mediaReferenceClient.load = { _, hash in
        reads.withValue { $0.append(hash) }
        return .loaded(first.data)
      }
    }
    await store.send(.task)
    #expect(reads.value.isEmpty)
    let id = ComposerPhotoViewer.mediaID(cold.id)
    await store.send(.pageSelected(id)) { $0.selectedID = id }
    await store.withExhaustivity(.off(showSkippedAssertions: false)) { await store.receive(\.mediaLoaded) }
    #expect(reads.value == [hash] && store.state.selectedPage?.image != nil)
    await store.finish()
  }

  @Test
  func removeHandsThePhotoBackAndPagesOnThenDiscardsTheLast() async throws {
    let photos = [Self.photo(1), Self.photo(2), Self.photo(3)]
    let preview = try #require(ComposerPhotoViewer.preview(attachments: photos, selected: photos[1].id))
    let removed = LockIsolated<[UUID]>([])
    let haptics = LockIsolated<[String]>([])
    let store = TestStore(
      initialState: FullscreenViewerFeature.State(preview: preview, isShowingControls: true, allowsRemove: true)
    ) {
      ComposerPhotoViewerFeature { id in removed.withValue { $0.append(id) } }
    } withDependencies: {
      $0.haptics = .recording(haptics)
    }
    let ids = photos.map { ComposerPhotoViewer.mediaID($0.id) }

    // The middle photo goes; the next one takes its place.
    await store.send(.removeTapped) {
      $0.preview = TranscriptImagePreview(id: ids[1], pages: [preview.pages[0], preview.pages[2]])
      $0.selectedID = ids[2]
    }
    await store.receive(\.delegate, .removed(ids[1]))
    await store.withExhaustivity(.off(showSkippedAssertions: false)) { await store.receive(\.originalDecoded) }
    #expect(store.state.selectedPage?.image != nil)
    #expect(removed.value == [photos[1].id])

    // The last page steps back to the one before it.
    await store.send(.removeTapped) {
      $0.preview = TranscriptImagePreview(id: ids[1], pages: [preview.pages[0]])
      $0.selectedID = ids[0]
    }
    await store.receive(\.delegate, .removed(ids[2]))

    await store.withExhaustivity(.off(showSkippedAssertions: false)) { await store.receive(\.originalDecoded) }
    #expect(store.state.selectedPage?.image != nil)

    // The only photo left: the viewer goes without flying home.
    await store.send(.removeTapped) {
      $0.isDiscarded = true
    }
    await store.receive(\.delegate, .removed(ids[0]))
    await store.send(.removeTapped)
    #expect(removed.value == [photos[1].id, photos[2].id, photos[0].id])
    #expect(haptics.value.isEmpty)
  }

  @Test
  func transcriptViewersCannotRemove() async {
    let preview = TranscriptImagePreview(id: "img-1", image: UIImage(), label: "shot.png")
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) {
      FullscreenViewerFeature()
    }
    #expect(!store.state.allowsRemove)
    await store.send(.removeTapped)
  }
}
