import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct SessionVisualMediaTests {
  let server = OpenCodeServer(url: "https://fixture.invalid", username: "", password: "")
  let dir = "/project"

  @Test func collectsAcrossRowsPreservingTappedPixelsAndFileAliases() async throws {
    let shot = AgentFileReference(path: "img/shot.png")
    let movie = AgentFileReference(path: "demo.mov")
    let hash = String(repeating: "b", count: 64)
    let items: [OpenCodeTranscriptItem] = [
      .userImages(id: "user", images: [.init(id: "att", data: Data([1, 2]))]),
      .userFiles(id: "files", files: [.init(id: "1", name: "shot.png", mime: "image/png", path: "/project/img/shot.png")]),
      .assistantMarkdown(id: "reply", blocks: [.init(id: 0, kind: .files([shot, movie, .init(path: "readme.md")]))]),
      .tool(id: "tool", call: .init(callID: "1", name: "read", status: .completed, input: .object(["path": .string("./demo.mov")]),
                                    output: [], error: nil, metadata: [:], images: [.init(id: "result", mediaHash: hash)]))
    ]
    let selected = AgentImageSighting(key: .init(server: server.persistenceID, path: "/project/img/shot.png"), occurrence: "reply").mediaID
    let shown = UIImage()
    let preview = SessionVisualMedia(items: items, server: server, directory: dir)
      .preview(opening: .init(id: selected, image: shown, label: shot.name))
    #expect(preview.pages.map(\.id) == ["att", selected, movie.zoomSourceID, "result"])
    #expect(preview.pages[1].image === shown)
    #expect(preview.pages[0].image == nil && preview.pages[0].original == Data([1, 2]))
    #expect(preview.pages[2].isVideo)
    #expect(preview.pages[3].mediaHash == hash)
    #expect(preview.pages[1].file == nil)
    let shared = LockIsolated<[UIImage]>([])
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.imageShare.share = { image, _ in shared.withValue { $0.append(image) } }
    }
    await store.send(.shareTapped)
    await store.finish()
    #expect(shared.value.first === shown)
  }

  @Test func outsideFilesRequireTheirOwnTapNotSelectionOfANeighbor() throws {
    let inside = AgentFileReference(path: "clip.mov")
    let outside = AgentFileReference(path: "../other/picture.png")
    let items: [OpenCodeTranscriptItem] = [.assistantMarkdown(id: "reply", blocks: [
      .init(id: 0, kind: .files([outside, inside])),
      .init(id: 1, kind: .image(alt: "", source: "/other/movie.mp4")),
      .init(id: 2, kind: .image(alt: "", source: "/other/no-extension")),
    ])]
    func open(_ ref: AgentFileReference) throws -> TranscriptImagePreview {
      try #require(SessionVisualMedia(items: items, server: server, directory: dir).preview(file: .init(reference: ref, directory: dir)))
    }
    let movie = try open(inside)
    #expect(movie.pages.map(\.id) == [inside.zoomSourceID])
    let tapped = try open(outside)
    #expect(tapped.pages.map(\.id) == [outside.zoomSourceID, inside.zoomSourceID])
    #expect(tapped.pages.first?.file?.reference == outside)

    let key = AgentImagePreviews.Key(server: server.persistenceID, path: "/other/picture.png")
    let sibling = AgentImageSighting(key: key, occurrence: "reply").mediaID
    let shown = UIImage()
    let opening = TranscriptImagePreview(id: "photo", pages: [
      .init(id: "photo", image: UIImage(), label: "Photo"), .init(id: sibling, image: shown, label: outside.name),
    ])
    let confirmed = SessionVisualMedia(items: items, server: server, directory: dir).preview(opening: opening)
    #expect(confirmed.pages.map(\.id) == [sibling, inside.zoomSourceID, "photo"])
    #expect(confirmed.pages.first?.image === shown)
    #expect(confirmed.pages.first?.file == nil)
  }

  @Test func transcriptMovieChipsOpenTheBlobNotTheNamedWorkspaceFile() async throws {
    let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
    let large = AgentFileLoader.confirmationBytes + 1
    let fixture = WireFixture { _ in .json(status: 200, body: "", headers: ["Content-Length": "0"]) }
    defer { fixture.close() }
    let items = try OpenCodeClient.decodeTranscript(Data("""
      {"data":[{"type":"assistant","id":"reply","content":[{"type":"tool","id":"render","name":"render","state":{
        "status":"completed","content":[
          {"type":"file","mime":"video/mp4","name":"out/demo","uri":"media:\(b)","bytes":\(large)},
          {"type":"file","mime":"video/mp4","name":"duplicate","uri":"media:\(b)"},
          {"type":"file","mime":"video/mp4","uri":"file:///workspace/unrelated.mp4"},
          {"type":"text","text":"[media unavailable: old.mov (video/quicktime)]"}]}}]},
       {"type":"user","id":"prompt","text":"Review","files":[
         {"mime":"video/quicktime","name":"demo","uri":"media:\(a)"}]}]}
      """.utf8))
    let entry = try #require(TranscriptEntry.build(from: items).first { !$0.toolMovies.isEmpty })
    #expect(entry.toolImageAttachments.isEmpty)
    #expect(entry.toolMovies.map(\.name) == ["demo", "old.mov"])
    let user = try #require(items.compactMap { item -> OpenCodeTranscriptFile? in
      if case let .userFiles(_, files) = item { return files.first }
      return nil
    }.first)
    let userRef = try #require(user.movieReference), toolRef = try #require(entry.toolMovies[0].movieReference)
    #expect(userRef.zoomSourceID != toolRef.zoomSourceID)
    #expect(entry.toolMovies[1].movieReference == nil)
    for reference in [userRef, toolRef] {
      let preview = try #require(SessionVisualMedia(items: items, server: fixture.server, directory: dir).preview(file: .init(reference: reference, directory: dir)))
      #expect(preview.id == reference.zoomSourceID)
      #expect(preview.pages.count == 3)
      #expect(preview.pages.filter(\.isUnavailable).map(\.name) == ["old.mov"])
      let moviesOnly = preview.pages.allSatisfy(\.isVideo)
      #expect(moviesOnly)
    }
    #expect(fixture.requests.isEmpty)
    let file = ViewerFile(reference: toolRef, directory: dir)
    #expect(file.target == nil)
    var phases: [ViewerFile.Phase] = []
    for await phase in file.phases(server: fixture.server, confirmedSize: nil) { phases.append(phase) }
    #expect(phases == [.confirmLarge(size: large)])
    let request = try #require(fixture.requests.first)
    #expect(fixture.requests.count == 1)
    #expect(request.route == "GET /api/experimental/media/\(b)" && request.query == nil)
    #expect(request.headers["Authorization"] == fixture.server.basicAuthorization)
    #expect(request.headers["Range"] == "bytes=0-1")
  }

  @Test func aMovieReleasedAfterOpeningShowsUnavailableWithoutRetryingIt() async throws {
    let fixture = WireFixture { _ in .status(404) }
    defer { fixture.close() }
    let movie = OpenCodeTranscriptFile(id: "movie", name: "gone.mp4", mime: "video/mp4", mediaHash: String(repeating: "a", count: 64))
    let reference = try #require(movie.movieReference)
    let preview = TranscriptImagePreview(file: reference, server: fixture.server, directory: dir)
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview, allowsDrawing: true)) {
      FullscreenViewerFeature()
    }
    await store.send(.task)
    await store.receive(\.fileUpdated) {
      $0.preview.pages[0].phase = .failed(.notFound)
      $0.preview.pages[0].isUnavailable = true
    }
    await store.send(.task)
    await store.send(.drawTapped)
    await store.finish()
    #expect(fixture.requests.count == 1)
  }

  @Test func aKnownMissingMovieIsNotReopenedFromItsChipOrAsAPoster() throws {
    let hash = String(repeating: "b", count: 64)
    let file = OpenCodeTranscriptFile(id: "movie", name: "demo.mov", mime: "video/quicktime", mediaHash: hash)
    let ref = try #require(file.movieReference)
    try withDependencies {
      $0.mediaReferenceClient.isUnavailable = { _, key in key == hash }
    } operation: {
      let preview = try #require(SessionVisualMedia(items: [.userFiles(id: "files", files: [file])], server: server, directory: dir).preview(file: .init(reference: ref, directory: dir)))
      let page = try #require(preview.pages.first)
      #expect(page.isUnavailable && page.isVideo && page.file == nil && page.image == nil)
    }
  }

  @Test func resolvesLinksAgainstTheDocumentWithoutRedirectingSiblingFiles() throws {
    let ref = AgentFileReference(path: "clip.mp4")
    let items: [OpenCodeTranscriptItem] = [.assistantMarkdown(id: "reply", blocks: [.init(id: 0, kind: .files([ref]))])]
    func open(_ path: String) -> TranscriptImagePreview? {
      SessionVisualMedia(items: items, server: server, directory: dir)
        .preview(file: .init(reference: .init(path: path), directory: dir + "/docs"))
    }
    let inside = try #require(open("../clip.mp4"))
    #expect(inside.id == ref.zoomSourceID && inside.pages.count == 1)
    let local = try #require(open("clip.mp4"))
    #expect(local.pages.count == 2 && local.id != ref.zoomSourceID)
    #expect(local.pages.last?.file?.directory == "/project/docs")
    #expect(open("report.pdf") == nil)
    #expect(open("sound.m4a") == nil)
  }

  @Test func documentLinkPagesThroughSessionVisualsAndBackThroughDocuments() async {
    // No valid endpoint: each selected file fails immediately without network I/O.
    let offline = OpenCodeServer(url: "", username: "", password: "")
    let root = TranscriptImagePreview(file: .init(path: "docs/index.md"), server: offline, directory: dir)
    let guide = AgentFileReference(path: "guide.md")
    let guidePage = TranscriptImagePreview.Page(file: guide, directory: dir + "/docs")
    let clip = AgentFileReference(path: "clip.mov"), photo = AgentFileReference(path: "shot.png")
    let media = SessionVisualMedia(items: [.userFiles(id: "files", files: [
      .init(id: "m", name: clip.name, mime: "video/quicktime", path: clip.path),
      .init(id: "i", name: photo.name, mime: "image/png", path: photo.path),
      .init(id: "d", name: guide.name, mime: "text/markdown", path: guide.path),
    ])], server: offline, directory: dir)
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: root)) {
      FullscreenViewerFeature(sessionMedia: media)
    }
    await store.send(.openFile(guide)) {
      $0.documents = root.pages
      $0.preview = .init(id: guidePage.id, pages: [guidePage], server: offline)
      $0.selectedID = guidePage.id
    }
    await store.receive(.fileUpdated(guidePage.id, .failed(.unreadable), export: false)) { $0.selectedPage?.phase = .failed(.unreadable) }
    let savedGuide = store.state.preview
    await store.send(.openFile(.init(path: "../clip.mov"))) {
      $0.documents.append(savedGuide.pages[0])
      $0.preview = .init(id: clip.zoomSourceID, pages: [.init(file: clip, directory: self.dir), .init(file: photo, directory: self.dir)], server: offline)
      $0.selectedID = clip.zoomSourceID
    }
    await store.receive(.fileUpdated(clip.zoomSourceID, .failed(.unreadable), export: false)) { $0.selectedPage?.phase = .failed(.unreadable) }
    await store.send(.pageSelected(photo.zoomSourceID)) {
      $0.selectedPage?.phase = .opening
      $0.selectedID = photo.zoomSourceID
    }
    await store.receive(.fileUpdated(photo.zoomSourceID, .failed(.unreadable), export: false)) { $0.selectedPage?.phase = .failed(.unreadable) }
    await store.send(.popToDepth(1)) {
      $0.documents = root.pages
      $0.preview = savedGuide
      $0.selectedID = guidePage.id
    }
    await store.send(.pageSelected(clip.zoomSourceID)) // The document is not a gallery page.
    await store.send(.popToDepth(0)) {
      $0.documents = []
      $0.preview = root
      $0.selectedID = root.id
    }
  }

  @Test func confirmedOutsideMarkdownPixelsCannotTurnBackIntoAFileRead() throws {
    let source = "/other/no-extension", image = UIImage()
    let media = SessionVisualMedia(items: [.assistantMarkdown(id: "reply", blocks: [
      .init(id: 0, kind: .image(alt: "", source: source)),
    ])], server: server, directory: dir)
    try withDependencies {
      $0.openCodeClient.cachedMarkdownImage = { _ in image }
    } operation: {
      let preview = media.preview(opening: .init(id: "photo", image: UIImage(), label: "Photo"))
      let sibling = try #require(preview.pages.first)
      #expect(sibling.image === image)
      #expect(sibling.imageSource == nil)
    }
  }

  @Test func collectingMarkdownImagesDoesNotLoadTheirPixels() async throws {
    let reads = LockIsolated<[String]>([])
    let sources = ["https://example.com/a.png", "https://example.com/b.png"]
    let blocks = sources.enumerated().map { OpenCodeMarkdownBlock(id: $0.offset, kind: .image(alt: "", source: $0.element)) }
    try await withDependencies {
      $0.openCodeClient.cachedMarkdownImage = { _ in nil }
      $0.openCodeClient.markdownImage = { _, _, source, _ in
        reads.withValue { $0.append(source) }
        return nil
      }
    } operation: {
      let preview = try #require(SessionVisualMedia(items: [.assistantMarkdown(id: "reply", blocks: blocks)], server: server, directory: dir)
        .preview(file: .init(reference: .init(path: "demo.mov"), directory: dir)))
      #expect(reads.value.isEmpty)
      #expect(preview.pages.count == 3)
      let selected = try #require(preview.pages[1].imageSource)
      _ = await selected.load(server: server)
      #expect(reads.value == [sources[1]])
    }
  }

  @Test func pendingPostersLocalVideosAndUploadedVideosKeepDistinctSources() throws {
    let poster = OpenCodeOutgoingAttachment(data: UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { _ in }, mime: "image/png", videoDuration: 4, localVideoAssetIdentifier: "library-clip")
    let bytes = Data([1, 2, 3])
    let staged = try ComposerFileStaging.stage(bytes, name: "clip.mov")
    defer { ComposerFileStaging.discard(staged.url) }
    let local = ComposerFileAttachment(staged)
    let uploaded = ComposerFileAttachment(uploaded: .init(name: "sent.mp4", mime: "video/mp4", path: "/server/sent.mp4"))
    let document = ComposerFileAttachment(uploaded: .init(name: "doc.pdf", mime: "application/pdf", path: "/server/doc.pdf"))
    let preview = try #require(ComposerPhotoViewer.preview(attachments: [poster], files: [local, document, uploaded], selected: uploaded.id, server: server, directory: dir))
    #expect(preview.pages.map(\.id) == [poster.id, local.id, uploaded.id].map(ComposerPhotoViewer.mediaID))
    let onlyVideos = preview.pages.allSatisfy { $0.isVideo }
    #expect(onlyVideos)
    #expect(preview.pages[0].videoURL == nil && preview.pages[0].image != nil)
    #expect(preview.pages[0].videoAssetID == "library-clip")
    #expect(preview.id == ComposerPhotoViewer.mediaID(uploaded.id))
    ComposerFileStaging.discard(staged.url)
    let leased = try #require(preview.pages[1].videoURL)
    #expect(leased != staged.url)
    #expect(try Data(contentsOf: leased) == bytes)
    #expect(preview.pages[2].file?.reference.path == "/server/sent.mp4" && preview.pages[2].videoURL == nil)
  }

  @Test func droppingTheLastMovieLeaseRemovesOnlyItsViewerLink() throws {
    let staged = try ComposerFileStaging.stage(Data([1]), name: "clip.mov")
    defer { ComposerFileStaging.discard(staged.url) }
    var lease = ComposerMovieLease(staged.url)
    let url = try #require(lease?.url)
    lease = nil
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(FileManager.default.fileExists(atPath: staged.url.path))
  }
}
