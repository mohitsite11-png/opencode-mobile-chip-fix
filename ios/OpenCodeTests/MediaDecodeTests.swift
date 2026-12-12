import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// Media decode and memory work, counted: thumbnails decoded once at display
/// size, viewer pages that never compare pixels, file chips that fetch no
/// bytes they don't show, a bounded disk tier, and outside-folder Markdown
/// images that wait for a tap.
@MainActor
struct MediaDecodeTests {
  nonisolated private static let hashA = String(repeating: "a1", count: 32)
  nonisolated private static let hashB = String(repeating: "b2", count: 32)
  private static let server = OpenCodeServer(url: "https://example.invalid", username: "user", password: "secret")

  private static func png(width: Int, height: Int, color: UIColor = .systemBlue) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { context in
      color.setFill()
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
  }

  private static func pixels(_ image: UIImage) -> CGSize {
    CGSize(width: image.cgImage?.width ?? 0, height: image.cgImage?.height ?? 0)
  }

  // MARK: Thumbnails (MD-1)

  @Test
  func aFiveKThumbnailKeepsItsPointSizeDecodesOnceAndFitsTheCache() throws {
    let data = Self.png(width: 5120, height: 2880)
    let cache = DecodedImageCache()
    try withDependencies {
      $0.transcriptImageCache = cache
    } operation: {
      let first = try #require(MediaReferenceResolver.thumbnail(id: "shot", data: data, mediaHash: nil))
      #expect(first.size == CGSize(width: 5120, height: 2880), "same point size: layouts don't move")
      #expect(Self.pixels(first) == CGSize(width: 1600, height: 900))
      #expect(DecodedImageCache.pixelBytes(first) <= 6 * 1024 * 1024)
      // A second row showing it is a cache hit, not a second decode.
      let second = try #require(MediaReferenceResolver.thumbnail(id: "shot", data: data, mediaHash: nil))
      #expect(second === first)
      #expect(cache.retainedBytes == DecodedImageCache.pixelBytes(first))

      // The original (59 MB of pixels) is over the whole budget: never
      // retained, so every row decode used to start again.
      let original = try #require(CachedImage.decoded(id: "shot", data: data))
      #expect(DecodedImageCache.pixelBytes(original) > cache.byteLimit)
      #expect(try #require(CachedImage.decoded(id: "shot", data: data)) !== original)
    }
  }

  @Test
  func aTallThumbnailKeepsItsShortEdgeForASquareCrop() throws {
    let tall = try #require(ImageDownsampling.thumbnail(Self.png(width: 1000, height: 6000)))
    #expect(Self.pixels(tall) == CGSize(width: 800, height: 4800))
    #expect(tall.size == CGSize(width: 1000, height: 6000))
    // Small images keep every pixel, at scale 1.
    let small = try #require(ImageDownsampling.thumbnail(Self.png(width: 400, height: 300)))
    #expect(Self.pixels(small) == CGSize(width: 400, height: 300))
    #expect(small.scale == 1)
  }

  @Test
  func theFileViewerDecodesAtMostItsPixelBudget() throws {
    let url = FileManager.default.temporaryDirectory.appending(component: "viewer-cap-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: url) }
    try Self.png(width: 400, height: 200).write(to: url)
    let capped = try #require(ImageDownsampling.viewerImage(contentsOf: url, maxPixels: 20_000))
    let size = Self.pixels(capped)
    #expect(size.width * size.height <= 20_000)
    #expect(abs(size.width / size.height - 2) < 0.02)
    let whole = try #require(ImageDownsampling.viewerImage(contentsOf: url))
    #expect(Self.pixels(whole) == CGSize(width: 400, height: 200))
  }

  // MARK: Viewer pages (MD-8, MD-1)

  @Test
  func pagesCompareImagesByIdentityNeverByPixels() throws {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let render = { UIGraphicsImageRenderer(size: CGSize(width: 2048, height: 2048), format: format).image { _ in } }
    let a = render(), b = render()
    let page = { (image: UIImage) in TranscriptImagePreview.Page(id: "p", image: image, label: "Image") }
    let clock = ContinuousClock()
    let elapsed = clock.measure {
      for _ in 0..<1_000 { #expect(page(a) != page(b)) }
    }
    // PNG-encoding two 2048² images per comparison took ~100 ms each.
    #expect(elapsed < .seconds(1))
    #expect(page(a) == page(a))
    let sameBitmap = UIImage(cgImage: try #require(a.cgImage))
    #expect(page(a) == page(sameBitmap), "one bitmap is one picture")
  }

  @Test
  func theViewerOpensOnTheThumbnailAndTakesTheOriginalOffTheMainActor() async throws {
    let data = Self.png(width: 3200, height: 1800)
    let cache = DecodedImageCache()
    let attachment = OpenCodeImageAttachment(id: "img", data: data, mime: "image/png")
    let preview = try #require(withDependencies {
      $0.transcriptImageCache = cache
    } operation: {
      // The row shows the thumbnail first, as a tap would find it.
      _ = MediaReferenceResolver.thumbnail(for: attachment)
      return TranscriptImagePreview(attachments: [attachment], selectedID: "img", label: "Attached image")
    })
    let shown = try #require(preview.pages[0].image)
    #expect(shown.size == CGSize(width: 3200, height: 1800))
    #expect(Self.pixels(shown) == CGSize(width: 1600, height: 900))
    #expect(preview.pages[0].original == data)

    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.transcriptImageCache = cache
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.task)
    await store.receive(\.originalDecoded)
    let original = try #require(store.state.preview.pages[0].image)
    #expect(Self.pixels(original) == CGSize(width: 3200, height: 1800))
    #expect(original.size == shown.size, "the swap moves nothing")
    #expect(store.state.preview.pages[0].original == nil)
  }

  @Test
  func onlyDistantReloadablePixelsLeaveAndLateLoadsCannotBringThemBack() async throws {
    let bytes = Self.png(width: 80, height: 50), snapshot = UIImage()
    var failed = TranscriptImagePreview.Page(id: "failed", image: snapshot, label: "Thumbnail", reloadBytes: Data([0]))
    failed.originalFailed = true
    let pages: [TranscriptImagePreview.Page] = [
      .init(id: "bytes", image: nil, label: "Original", original: bytes),
      .init(id: "neighbor", image: snapshot, label: "Neighbor", reloadBytes: bytes),
      .init(id: "last", image: snapshot, label: "Image only"), failed,
    ]
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: .init(id: "bytes", pages: pages))) {
      FullscreenViewerFeature()
    }
    #expect(store.state.preview.pages[3].image === snapshot, "The failed original cannot replace its thumbnail")
    await store.send(.task)
    await store.withExhaustivity(.off(showSkippedAssertions: false)) { await store.receive(\.originalDecoded) }
    #expect(store.state.selectedPage?.image != nil)
    await store.send(.pageSelected("last")) {
      $0.selectedID = "last"
      $0.preview.pages[0].image = nil
      $0.preview.pages[0].original = bytes
    }
    #expect(store.state.preview.pages[1].image === snapshot)
    await store.send(.originalDecoded(pageID: "bytes", snapshot))
    await store.send(.mediaLoaded(pageID: "bytes", .unavailable))
    await store.send(.pageSelected("bytes")) { $0.selectedID = "bytes" }
    await store.withExhaustivity(.off(showSkippedAssertions: false)) { await store.receive(\.originalDecoded) }
    let image = try #require(store.state.selectedPage?.image)
    #expect(Self.pixels(image) == CGSize(width: 80, height: 50))
    #expect(store.state.preview.pages[2].image === snapshot)
    await store.finish()
  }

  // MARK: File chips (MD-9)

  @Test
  func aProbeAsksWithTheHashAsETagAndFetchesNoBytes() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appending(component: "media-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fetches = LockIsolated(0)
    let probes = LockIsolated<[String]>([])
    let client = MediaReferenceClient.live(
      directory: tempDir,
      fetch: { _, _ throws(OpenCodeClientError) in
        fetches.withValue { $0 += 1 }
        return .init(statusCode: 200, data: Data())
      },
      probe: { _, hash throws(OpenCodeClientError) in
        probes.withValue { $0.append(hash) }
        if hash == Self.hashB { throw OpenCodeClientError(message: "The server returned HTTP 404.", statusCode: 404) }
      },
      notificationCenter: NotificationCenter()
    )
    #expect(await client.probe(Self.server, Self.hashA) == .available)
    #expect(await client.probe(Self.server, Self.hashA) == .available)
    #expect(await client.probe(Self.server, Self.hashB) == .unavailable)
    #expect(await client.probe(Self.server, Self.hashB) == .unavailable)
    #expect(client.isUnavailable(Self.server, hash: Self.hashB))
    #expect(probes.value == [Self.hashA, Self.hashB], "each answer is remembered")
    #expect(fetches.value == 0)

    let fixture = WireFixture { request in
      request.path.hasSuffix(Self.hashB) ? .status(404) : .status(304)
    }
    defer { fixture.close() }
    try await MediaReferenceLoader.liveProbe(server: fixture.server, hash: Self.hashA)
    do {
      try await MediaReferenceLoader.liveProbe(server: fixture.server, hash: Self.hashB)
      Issue.record("Expected HTTP 404 to throw")
    } catch {
      #expect(error.statusCode == 404)
    }
    #expect(fixture.requests.map(\.route) == ["GET /api/experimental/media/\(Self.hashA)", "GET /api/experimental/media/\(Self.hashB)"])
    #expect(fixture.requests[0].headers["If-None-Match"] == "\"\(Self.hashA)\"")
  }

  @Test
  func aPDFChipProbesAndNeverDownloadsItsBytes() async throws {
    let loads = LockIsolated(0)
    let probes = LockIsolated(0)
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
    window.isHidden = false
    defer { window.isHidden = true }
    try await withDependencies {
      $0.mediaReferenceClient = MediaReferenceClient(
        cachedData: { _ in nil },
        isUnavailable: { _, _ in false },
        load: { _, _ in
          loads.withValue { $0 += 1 }
          return .loaded(Data(count: 1024))
        },
        probe: { _, _ in
          probes.withValue { $0 += 1 }
          return .unavailable
        }
      )
    } operation: {
      let chip = TranscriptMediaFileChip(
        file: OpenCodeTranscriptFile(id: "f", name: "report.pdf", mime: "application/pdf", mediaHash: Self.hashA),
        corners: .round
      )
      .environment(\.transcriptDragContext, TranscriptDragContext(server: Self.server))
      let host = UIHostingController(rootView: chip)
      host.view.frame = window.bounds
      window.addSubview(host.view)
      defer { host.view.removeFromSuperview() }
      host.view.layoutIfNeeded()
      for _ in 0..<200 where probes.value == 0 { try await Task.sleep(for: .milliseconds(10)) }
      #expect(probes.value == 1)
      #expect(loads.value == 0)
    }
  }

  @Test
  func plainTextIsReadOffTheMainActor() async throws {
    let text = String(repeating: "line\n", count: 40)
    let loaded = try #require(await MediaReferenceResolver.pastedText(mime: "text/plain", data: Data(text.utf8)))
    #expect(loaded.text == text)
    #expect(loaded.summary == PastedTextSummary(text))
    #expect(await MediaReferenceResolver.pastedText(mime: "application/pdf", data: Data(text.utf8)) == nil)
  }

  // MARK: Disk budget (IO-7)

  @Test
  func theDiskTierTrimsLeastRecentlyUsedBlobsPastItsBudget() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appending(component: "media-trim-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let hashes = ["c3", "d4", "e5", "f6"].map { String(repeating: $0, count: 32) }
    let fetches = LockIsolated(0)
    let loader = MediaReferenceLoader(
      directory: tempDir,
      maxDiskBytes: 3 * 1024,
      fetch: { _, _ throws(OpenCodeClientError) in
        fetches.withValue { $0 += 1 }
        return .init(statusCode: 200, data: Data(count: 1024))
      },
      notificationCenter: NotificationCenter()
    )
    let onDisk = { (hash: String) in FileManager.default.fileExists(atPath: tempDir.appending(component: "\(hash).blob").path) }

    for hash in hashes.prefix(3) { _ = await loader.load(server: Self.server, hash: hash) }
    #expect(hashes.prefix(3).allSatisfy(onDisk), "at the budget, nothing goes")
    // The oldest is read again from disk, which makes it the newest.
    loader.purgeMemory()
    try await Task.sleep(for: .milliseconds(20))
    _ = await loader.load(server: Self.server, hash: hashes[0])
    #expect(fetches.value == 3)

    _ = await loader.load(server: Self.server, hash: hashes[3])
    #expect(onDisk(hashes[0]) && onDisk(hashes[3]))
    #expect(!onDisk(hashes[1]) && !onDisk(hashes[2]))
    #expect(MediaReferenceLoader.trim(tempDir, to: .max, keeping: "") <= 3 * 1024 / 4 * 3)
  }

  // MARK: Markdown images outside the folder (SV-7)

  @Test
  func aMarkdownImageOutsideTheFolderWaitsForATap() {
    let directory = "/work/repo"
    let outside = "/tmp/shots/a.png"
    #expect(MarkdownImage.outsideFile(
      source: outside, file: AgentFileReference.fromLink(outside), server: Self.server, directory: directory
    )?.name == "a.png")
    for inside in ["/work/repo/docs/a.png", "docs/a.png"] {
      #expect(MarkdownImage.outsideFile(
        source: inside, file: AgentFileReference.fromLink(inside), server: Self.server, directory: directory
      ) == nil)
    }
    let remote = "https://example.com/a.png"
    #expect(MarkdownImage.outsideFile(
      source: remote, file: AgentFileReference.fromLink(remote), server: Self.server, directory: directory
    ) == nil)
  }

  @Test
  func anOutsideMarkdownImageReadsNothingUntilTapped() async throws {
    let reads = LockIsolated<[String]>([])
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
    window.isHidden = false
    defer { window.isHidden = true }
    try await withDependencies {
      $0.openCodeClient.cachedMarkdownImage = { _ in nil }
      $0.openCodeClient.markdownImage = { _, _, source, _ in
        reads.withValue { $0.append(source) }
        return nil
      }
    } operation: {
      let stack = VStack {
        ForEach(["/tmp/shots/a.png", "docs/b.png"], id: \.self) { source in
          MarkdownImage(
            source: source, alt: "", server: Self.server, directory: "/work/repo", onPreview: { _ in },
            fallbackFile: AgentFileReference.fromLink(source)
          )
        }
      }
      let host = UIHostingController(rootView: stack)
      host.view.frame = window.bounds
      window.addSubview(host.view)
      defer { host.view.removeFromSuperview() }
      host.view.layoutIfNeeded()
      for _ in 0..<200 where reads.value.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
      try await Task.sleep(for: .milliseconds(100))
      #expect(reads.value == ["docs/b.png"], "only the image in the session's folder loads by itself")
    }
  }
}
