import Dependencies
import Foundation
import Synchronization
import Testing
import UIKit
@testable import OpenCode

struct ImageLinkPreviewTests {
  private func links(_ source: String, growing: Bool = false) -> [URL] {
    let blocks = OpenCodeMarkdownBlock.blocks(from: source)
    let plan = ImageLinkPolicy.plan(blocks, growing: growing)
    return blocks.flatMap { plan[$0.id] ?? [] }
  }

  @Test func detectsBareMarkdownQueryAndUppercaseImages() {
    for suffix in ["png", "jpg", "jpeg", "gif", "webp", "PNG", "JpEg"] {
      let url = "https://example.com/photo.\(suffix)?width=800#detail"
      #expect(links(url).map(\.absoluteString) == [url])
      #expect(links("[screenshot](\(url))").map(\.absoluteString) == [url])
    }
    #expect(links("https://example.com/movie.mp4 https://example.com/page.html https://example.com/readme.pdf").isEmpty)
    #expect(links("`https://example.com/photo.png`").isEmpty)
    #expect(links("![image](https://example.com/photo.png)").isEmpty)
  }

  @Test func optInAllowsTailnetHTTPSButKeepsMetadataPolicyUnchanged() {
    let url = URL(string: "https://studio.tail1234.ts.net:8444/shot.png?width=800")!
    #expect(ImageLinkPolicy.allows(url))
    #expect(!LinkPreviewPolicy.isPreviewable(url))
    for source in ["http://studio.tail1234.ts.net/shot.png", "https://127.0.0.1/a.png", "https://nas.local/a.png", "https://user:pass@example.com/a.png", "https://example.com/a.png?token=secret", "https://studio.tail1234.ts.net/a.png?signature=secret"] {
      #expect(!ImageLinkPolicy.allows(URL(string: source)!))
    }
  }

  @Test func completedLinkAndBlockIdentitySurviveEveryLaterDelta() throws {
    var stream = MarkdownStream(inlineCache: nil)
    let source = "Here is [screenshot](https://example.com/shot.png).\n\nMore text follows."
    var first: (Int, URL)?
    for end in source.indices {
      let blocks = stream.update(String(source[...end]), streaming: true)
      let images = blocks.flatMap { block in
        ImageLinkPolicy.links(in: block.kind, growing: block.id == blocks.last?.id).map { (block.id, $0) }
      }
      if let image = images.first {
        if let first { #expect(first.0 == image.0 && first.1 == image.1) }
        else { first = image }
      } else { #expect(first == nil, "A completed preview never disappears on a later delta") }
    }
    #expect(first != nil)
    #expect(links("https://example.com/shot.png", growing: true).isEmpty)
    #expect(links("https://example.com/shot.png?width=1", growing: true).isEmpty)
    #expect(links("https://example.com/shot.png done", growing: true).count == 1)
  }

  @Test func boundsAndDeduplicatesLinksAcrossTheMessage() {
    let source = (0..<8).map { "[image](https://example.com/\($0).png)" }.joined(separator: " ")
    #expect(links(source).count == 3)
    #expect(links("[a](https://example.com/a.png) [b](https://example.com/a.png)").count == 1)
    #expect(links(source.replacingOccurrences(of: ") ", with: ")\n\n")).count == 3)
    #expect(links("[a](https://example.com/a.png)\n\n## [same](https://example.com/a.png)\n\nhttps://example.com/b.png").map(\.lastPathComponent) == ["a.png", "b.png"])
    #expect(links("example.com/a.png").isEmpty)
    #expect(links("example.com/a.png and https://example.com/b.png").map(\.lastPathComponent) == ["b.png"])
  }

  @Test func rejectsMissingOrNonImageMIMEBeforeReceivingTheBody() {
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let url = URL(string: "https://example.com/shot.png")!
    let task = session.dataTask(with: url)
    for mime in [nil, "text/html", "application/octet-stream", "image/png", "IMAGE/JPEG"] as [String?] {
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: mime.map { ["Content-Type": $0] })!
      let allowed = Mutex(false)
      let download = AgentImageDownload(maxBytes: 1024, requiresImageContentType: true, onSize: { _ in })
      download.urlSession(session, dataTask: task, didReceive: response) { disposition in allowed.withLock { $0 = disposition == .allow } }
      #expect(allowed.withLock { $0 } == (mime?.lowercased().hasPrefix("image/") == true))
    }
  }

  @Test func cachesCoalescesAndKeepsFailuresFromRefetchingOnDeltas() async {
    let image = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12)).pngData { context in
      UIColor.red.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 12, height: 12))
    }
    let reads = Mutex(0)
    let loader = ImageLinkLoader(cache: DecodedImageCache(), fetch: { request, _ in
      reads.withLock { $0 += 1 }
      #expect(request.allowsConstrainedNetworkAccess == false)
      #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
      if request.url!.lastPathComponent == "bad.png" { throw AgentImageDownload.Failure.notImage }
      return .file(image, .init())
    })
    let url = URL(string: "https://example.com/shot.png")!
    async let one = loader.load(url)
    async let two = loader.load(url)
    let pair = await (one, two)
    #expect(pair.0 != nil && pair.1 != nil)
    #expect(await loader.load(url) != nil)
    #expect(reads.withLock { $0 } == 1)
    let bad = URL(string: "https://example.com/bad.png")!
    for _ in 0..<10 { #expect(await loader.load(bad) == nil) }
    #expect(reads.withLock { $0 } == 2)
  }

  private var imageData: Data { LinkPreviewFixtures.iconPNG(side: 16, letter: "I") }

  @Test(.timeLimit(.minutes(1))) func offscreenCancellationStopsTransportAndUnblocksNextURL() async {
    let started = AsyncStream<Void>.makeStream()
    let cancelled = Mutex(false)
    let reads = Mutex(0)
    let image = imageData
    let loader = ImageLinkLoader(cache: DecodedImageCache(), fetch: { request, _ in
      let attempt = reads.withLock { $0 += 1; return $0 }
      if request.url!.lastPathComponent == "slow.png", attempt == 1 {
        return try await withTaskCancellationHandler {
          started.continuation.yield(())
          try await Task.sleep(for: .seconds(30))
          Issue.record("Off-screen image transport was not cancelled")
          return .file(image, .init())
        } onCancel: { cancelled.withLock { $0 = true } }
      }
      return .file(image, .init())
    })
    let slow = URL(string: "https://example.com/slow.png")!
    let first = Task { await loader.load(slow) }
    for await _ in started.stream { break }
    let next = Task { await loader.load(URL(string: "https://other.example.com/next.png")!) }
    first.cancel() // Same cancellation SwiftUI's visibility-keyed task receives.
    #expect(await first.value == nil)
    #expect(await next.value != nil)
    #expect(cancelled.withLock { $0 })
    #expect(await loader.load(slow) != nil, "Cancellation must not enter the failure cache")
    #expect(reads.withLock { $0 } == 3)
  }

  @Test(.timeLimit(.minutes(1))) func cancellingOneCoalescedWaiterKeepsTheOtherAndReplaysHeader() async {
    let header = CGSize(width: 640, height: 480)
    let firstHeader = AsyncStream<CGSize>.makeStream()
    let secondHeader = AsyncStream<CGSize>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let cancelled = Mutex(false)
    let reads = Mutex(0)
    let image = imageData
    let loader = ImageLinkLoader(cache: DecodedImageCache(), fetch: { _, report in
      reads.withLock { $0 += 1 }
      return await withTaskCancellationHandler {
        report(header)
        for await _ in release.stream { break }
        return .file(image, .init())
      } onCancel: { cancelled.withLock { $0 = true } }
    })
    let url = URL(string: "https://example.com/shared.png")!
    let first = Task { await loader.load(url, onSize: { firstHeader.continuation.yield($0) }) }
    for await size in firstHeader.stream { #expect(size == header); break }
    let second = Task { await loader.load(url, onSize: { secondHeader.continuation.yield($0) }) }
    for await size in secondHeader.stream { #expect(size == header); break }
    first.cancel()
    #expect(await first.value == nil)
    #expect(!cancelled.withLock { $0 })
    release.continuation.yield(())
    #expect(await second.value != nil)
    #expect(reads.withLock { $0 } == 1)
  }

  @Test(.timeLimit(.minutes(1))) func cancellingAQueuedReadReturnsBeforeTheActiveReadFinishes() async throws {
    let queue = CoalescedReadQueue<Int, Int>()
    let started = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let first = Task {
      try await queue.load("first", report: { _ in }) { _ in
        started.continuation.yield(())
        for await _ in release.stream { break }
        return 1
      }
    }
    for await _ in started.stream { break }
    let second = Task {
      try await queue.load("second", report: { _ in }) { _ in
        Issue.record("Cancelled queued read reached the transport")
        return 2
      }
    }
    second.cancel()
    do { _ = try await second.value; Issue.record("Expected cancellation") }
    catch { #expect(error is CancellationError) }
    release.continuation.yield(())
    #expect(try await first.value == 1)
  }

  @Test func constrainedRefusalRetriesOnTheNextAppearance() async {
    let reads = Mutex(0)
    let image = imageData
    let loader = ImageLinkLoader(cache: DecodedImageCache(), fetch: { _, _ in
      if reads.withLock({ $0 += 1; return $0 }) == 1 { throw AgentImageDownload.Failure.constrained }
      return .file(image, .init())
    })
    let url = URL(string: "https://example.com/retry.png")!
    #expect(await loader.load(url) == nil)
    #expect(await loader.load(url) != nil)
    #expect(reads.withLock { $0 } == 2)
  }

  @Test(.timeLimit(.minutes(1))) func deferralWhileQueuedDoesNotCacheAFailure() async {
    let checks = Mutex(0)
    let shouldDefer = Mutex(false)
    let started = AsyncStream<Void>.makeStream()
    let queued = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let image = imageData
    let reads = Mutex(0)
    let loader = ImageLinkLoader(cache: DecodedImageCache(), deferred: {
      let count = checks.withLock { $0 += 1; return $0 }
      // First load checks before enqueuing and before transport. Second load
      // enters normally, but the path becomes constrained while it queues.
      if count == 3 {
        shouldDefer.withLock { $0 = true }
        queued.continuation.yield(())
        return false
      }
      return shouldDefer.withLock { $0 }
    }, fetch: { request, _ in
      reads.withLock { $0 += 1 }
      if request.url!.lastPathComponent == "first.png" {
        started.continuation.yield(())
        for await _ in release.stream { break }
      }
      return .file(image, .init())
    })
    let first = Task { await loader.load(URL(string: "https://example.com/first.png")!) }
    for await _ in started.stream { break }
    let url = URL(string: "https://example.com/queued.png")!
    let second = Task { await loader.load(url) }
    for await _ in queued.stream { break }
    release.continuation.yield(())
    #expect(await first.value != nil)
    #expect(await second.value == nil)
    shouldDefer.withLock { $0 = false }
    #expect(await loader.load(url) != nil)
    #expect(reads.withLock { $0 } == 2)
  }

  @Test func downsamplesBeforePuttingLargeImagesInTheCache() async throws {
    let data = LinkPreviewFixtures.iconPNG(side: 3000, letter: "I")
    let cache = DecodedImageCache()
    let loader = ImageLinkLoader(cache: cache, fetch: { _, _ in .file(data, .init()) })
    let url = URL(string: "https://example.com/large.png")!
    let image = try #require(await loader.load(url))
    #expect(image.cgImage!.width <= ImageLinkLoader.maxPixelSize)
    #expect(image.cgImage!.height <= ImageLinkLoader.maxPixelSize)
    #expect(cache.image(forKey: ImageLinkLoader.key(url)) === image)
  }

  @Test @MainActor func imageLinkBlocksParticipateInTheRowGrowthHold() throws {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "https://example.com/a.png\n\nFollowing paragraph")
    let plan = ImageLinkPolicy.plan(blocks, growing: false)
    #expect(MarkdownBlocksView.holdsImages(blocks[0], imageLinks: plan[blocks[0].id] ?? []))
    #expect(!MarkdownBlocksView.holdsImages(blocks[1]))
    let growth = AgentImageRowGrowth()
    growth.add(block: blocks[0].id, delta: 232)
    #expect(growth.cut(in: [blocks[0].id]) == 232)
    #expect(growth.lift(before: blocks[1].id) == 232)
    growth.settle()

    // Wiring guard: without both the geometry report and clipping eligibility,
    // a late thumbnail pushes the following prose into the row's reveal clip.
    let root = try SessionHeaderStyleTests.resolveRepoRoot()
    let source = try String(contentsOf: root.appending(path: "OpenCode/Transcript/ImageLinkPreviews.swift"), encoding: .utf8)
    #expect(source.contains("rowGrowth?.add(block: block, delta: height - laidOut.height)"))
    #expect(!source.contains("@Shared"))
    #expect(!source.contains("linkMaxHeight.value"))
  }

  @Test @MainActor func imageLinkSettingsArePartOfTheEquatableLayoutSnapshot() {
    let enabled = TranscriptTunables.layoutSnapshot()
    var taller = enabled
    taller.linkMaxHeight += 10
    #expect(enabled != taller)
  }
}
