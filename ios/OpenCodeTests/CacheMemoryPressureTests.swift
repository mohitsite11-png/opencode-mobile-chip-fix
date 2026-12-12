import Foundation
import Synchronization
import Testing
import UIKit
@testable import OpenCode

/// The memoizing caches stay bounded and empty on a memory warning, and what
/// a row shows draws the same afterwards. Each test warns a private center:
/// another test's warning must not empty a cache mid-check.
struct CacheMemoryPressureTests {
  private func warn(_ center: NotificationCenter) {
    center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
  }

  private func directory() -> URL {
    FileManager.default.temporaryDirectory.appending(component: "cache-pressure-tests-\(UUID().uuidString)")
  }

  // MARK: Markdown

  @Test func parsedMessagesGoOnAMemoryWarning() {
    let center = NotificationCenter()
    let cache = ParsedMessageCache(notificationCenter: center)
    for index in 0..<10 {
      _ = cache.items(id: "m\(index)", key: index) { [.userText(id: "m\(index)", text: "Hello")] }
    }
    #expect(cache.count == 10)
    warn(center)
    #expect(cache.count == 0)
    var parsed = 0
    _ = cache.items(id: "m0", key: 0) { parsed += 1; return [.userText(id: "m0", text: "Hello")] }
    #expect(parsed == 1, "A purged message parses again")
  }

  @Test func inlineCacheEmptiesEveryTableOnAMemoryWarning() {
    let center = NotificationCenter()
    let cache = OpenCodeMarkdownBlock.InlineCache(notificationCenter: center)
    _ = cache.parse("Some **bold** text")
    _ = cache.parseCompletedSegment("A paragraph with `code`.\n\n")
    _ = cache.parseTableRow("| a | **b** |")
    #expect(cache.allEntryCount >= 3)
    warn(center)
    #expect(cache.allEntryCount == 0)
    #expect(cache.retainedSourceBytes == 0)
  }

  /// A part's text, `paragraphs` long: each paragraph commits once the next begins.
  private func text(part: Int, paragraphs: Int) -> String {
    (0..<paragraphs).map { "Paragraph \($0) of part \(part), with **bold** and `code`." }.joined(separator: "\n\n")
  }

  @Test func fortyStreamingPartsEachKeepTheirStream() {
    let parses = Locked(0)
    let store = MarkdownStreamStore(notificationCenter: NotificationCenter()) {
      MarkdownStream(inlineCache: nil) { segment in
        parses.withLock { $0 += 1 }
        return OpenCodeMarkdownBlock.parseTextSegment(from: segment, cache: nil)
      }
    }
    // Round-robin, as the batcher flushes 40 subagents.
    for round in 1...6 {
      for part in 0..<40 { _ = store.blocks(partID: "part-\(part)", text: text(part: part, paragraphs: round + 1), streaming: true) }
    }
    #expect(store.partCount == 40)
    for part in 0..<40 {
      #expect((store.cost(partID: "part-\(part)")?.reusedUTF8 ?? 0) > 0, "Each delta continues its part's stream")
    }
    // Committed paragraphs parse once each (6 per part); the 16 streams the
    // store used to keep re-parsed every paragraph on every round (~1,000 more).
    #expect(parses.withLock { $0 } <= 40 * 6 + 40 * 6, "parsed \(parses.withLock { $0 })")
  }

  @Test func finishedPartsAreBoundedAndGoBeforeStreamingOnes() {
    let store = MarkdownStreamStore(notificationCenter: NotificationCenter())
    _ = store.blocks(partID: "live", text: text(part: 0, paragraphs: 3), streaming: true)
    for part in 1...30 { _ = store.blocks(partID: "done-\(part)", text: text(part: part, paragraphs: 2), streaming: false) }
    #expect(store.partCount == 17, "16 finished parts and the streaming one")
    #expect(store.cost(partID: "live") != nil, "The least recently used streaming part outlives finished ones")
    #expect(store.cost(partID: "done-30") != nil)
    #expect(store.cost(partID: "done-1") == nil)
  }

  @Test func markdownStreamsGoOnAMemoryWarning() {
    let center = NotificationCenter()
    let store = MarkdownStreamStore(notificationCenter: center)
    let text = text(part: 0, paragraphs: 4)
    let blocks = store.blocks(partID: "part", text: text, streaming: true)
    #expect(store.partCount == 1)
    warn(center)
    #expect(store.partCount == 0)
    #expect(store.blocks(partID: "part", text: text, streaming: true) == blocks, "The next text parses the same from the start")
  }

  // MARK: Link previews and site icons

  @Test func diskHitsStayWithinTheMemoryLimit() async {
    let directory = directory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let posts = (0..<100).map { LinkPreviewTarget.xPost(handle: "example_dev", id: "\($0)") }
    let fetches = Locked(0)
    let fetch: LinkPreviewLoader.Fetch = { request in
      fetches.withLock { $0 += 1 }
      return (LinkPreviewTests.oEmbedFixture, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let first = LinkPreviewLoader(fetch: fetch, directory: directory, notificationCenter: NotificationCenter())
    for post in posts { _ = await first.load(post) }
    #expect(first.memoryCount == 64)
    let restarted = LinkPreviewLoader(fetch: fetch, directory: directory, notificationCenter: NotificationCenter())
    for post in posts { _ = await restarted.load(post) }
    #expect(fetches.withLock { $0 } == 100, "The restarted loader read every record from disk")
    #expect(restarted.memoryCount == 64, "Records read from disk keep the limit too")
  }

  @Test func aMemoryWarningEmptiesTheLoadersButNotTheDisk() async {
    let directory = directory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let center = NotificationCenter()
    let post = LinkPreviewTarget.xPost(handle: "example_dev", id: "1844")
    let fetches = Locked(0)
    let fetch: LinkPreviewLoader.Fetch = { request in
      fetches.withLock { $0 += 1 }
      return (LinkPreviewTests.oEmbedFixture, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let loader = LinkPreviewLoader(fetch: fetch, directory: directory, notificationCenter: center)
    let result = await loader.load(post)
    #expect(loader.cached(post) == result)
    let icons = SiteIconLoader(fetch: { request in
      (IconFixture.png(side: 64), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }, directory: nil, notificationCenter: center)
    _ = await icons.load("exe.dev")
    #expect(icons.memoryCount == 1)
    warn(center)
    #expect(loader.cached(post) == nil)
    #expect(icons.memoryCount == 0)
    #expect(await loader.load(post) == result)
    #expect(fetches.withLock { $0 } == 1, "Read back from disk, not fetched")
  }

  @Test func siteIconsKeepAtMost128InMemory() async {
    let icons = SiteIconLoader(fetch: { request in
      (IconFixture.png(side: 64), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }, directory: nil, notificationCenter: NotificationCenter())
    for index in 0..<150 { _ = await icons.load("site\(index).com") }
    #expect(icons.memoryCount == 128)
  }

  @Test func theSweepReadsNoRecord() throws {
    let directory = directory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = Locked(Date(timeIntervalSinceReferenceDate: 0))
    typealias Record = LinkPreviewLoader.Record
    let cache = CoalescedDiskCache<Record, Record>(directory: directory, memoryLimit: 64, now: { clock.withLock { $0 } }, notificationCenter: NotificationCenter())
    let metadata = LinkPreviewMetadata(kind: .video, title: "A talk", site: "YouTube", image: LinkPreviewFixtures.videoPoster)
    for index in 0..<20 {
      // Half expire in an hour, half in a week.
      let expires = Date(timeIntervalSinceReferenceDate: index.isMultiple(of: 2) ? 3600 : 7 * 24 * 3600)
      cache.writeDisk(Record(metadata: metadata, expires: expires), key: "link-\(index)")
    }
    // A record written before the retention attribute.
    let legacy = try #require(cache.file("legacy"))
    try JSONEncoder().encode(Record(metadata: metadata, expires: Date(timeIntervalSinceReferenceDate: 7 * 24 * 3600))).write(to: legacy)
    #expect(CoalescedDiskCache<Record, Record>.retention(of: legacy) == nil)

    clock.withLock { $0 = Date(timeIntervalSinceReferenceDate: 2 * 3600) }
    let reads = NewMessagesMark.Tally()
    CoalescedDiskCacheReads.$tally.withValue(reads) { cache.sweep(maxBytes: 50 << 20) }
    #expect(reads.count == 1, "Only the legacy record is read, once")
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path()).count == 11, "Ten live records and the legacy one")
    #expect(CoalescedDiskCache<Record, Record>.retention(of: legacy) != nil, "Tagged as it was read")

    let again = NewMessagesMark.Tally()
    CoalescedDiskCacheReads.$tally.withValue(again) { cache.sweep(maxBytes: 50 << 20) }
    #expect(again.count == 0)
    #expect(cache.readDisk("link-1") != nil)
    #expect(cache.readDisk("link-0") == nil)
  }
}

@MainActor
struct LinkPreviewStorePressureTests {
  private let video = LinkPreviewTarget(URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!)!
  private let metadata = LinkPreviewMetadata(kind: .video, title: "A talk", text: "Example Talks", site: "YouTube", image: LinkPreviewFixtures.videoPoster)

  @Test func aPictureDecodesOnlyWhenTheCardDrawsIt() throws {
    let metadata = metadata
    let store = LinkPreviewStore(client: LinkPreviewClient(cached: { _ in .loaded(metadata) }), notificationCenter: NotificationCenter())
    let decodes = NewMessagesMark.Tally()
    try LinkPreviewArtwork.$decodes.withValue(decodes) {
      let preview = store.preview(for: video)
      _ = store.preview(for: video)
      #expect(decodes.count == 0, "A row draws no picture")
      let image = try #require(preview.image)
      #expect(image.image.size.width > 0)
      _ = image.image
      _ = store.preview(for: video).image?.image
      #expect(decodes.count == 1, "Decoded once, when the card first draws it")
    }
  }

  @Test func aMemoryWarningKeepsWhatRowsShow() {
    let center = NotificationCenter()
    let metadata = metadata
    let store = LinkPreviewStore(client: LinkPreviewClient(cached: { _ in .loaded(metadata) }), notificationCenter: center)
    let blocks = OpenCodeMarkdownBlock.blocks(from: "Watch https://www.youtube.com/watch?v=dQw4w9WgXcQ", inlineCache: nil)
    let targets = store.targets(in: blocks, entryID: "reply")
    let before = store.preview(for: video)
    #expect(targets == [video])
    #expect(store.retainedCounts.bitmaps == 1 && store.retainedCounts.replies == 1)
    center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    #expect(store.retainedCounts.bitmaps == 0 && store.retainedCounts.replies == 0)
    #expect(store.preview(for: video) == before, "The row draws the same")
    #expect(store.targets(in: blocks, entryID: "reply") == targets)
  }

  @Test func rememberedRepliesAreBounded() {
    let store = LinkPreviewStore(client: LinkPreviewClient(), notificationCenter: NotificationCenter())
    let blocks = OpenCodeMarkdownBlock.blocks(from: "See https://example.com/docs", inlineCache: nil)
    for index in 0..<300 { _ = store.targets(in: blocks, entryID: "reply-\(index)") }
    #expect(store.retainedCounts.replies <= LinkPreviewStore.maximumRememberedReplies)
  }
}

private nonisolated final class Locked<Value: Sendable>: Sendable {
  private let mutex: Mutex<Value>
  init(_ value: Value) { mutex = Mutex(value) }
  func withLock<R>(_ body: (inout Value) -> R) -> R { mutex.withLock { body(&$0) } }
}
