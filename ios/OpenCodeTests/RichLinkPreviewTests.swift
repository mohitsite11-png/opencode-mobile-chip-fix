import Foundation
import Synchronization
import Testing
@testable import OpenCode

struct RichLinkPreviewTests {
  private nonisolated final class CacheProbe: Sendable {
    let time = Mutex(Date(timeIntervalSince1970: 0))
    let calls = Mutex(0)
    let status = Mutex(200)
  }
  private func source(_ text: String) -> RichLinkSource? { RichLinkSource(URL(string: text)!) }

  @Test func firstPartyRequestsCarryOnlyParsedIdentifiers() throws {
    let pr = try #require(source("https://github.com/acme/widget/pull/42?search=private-text#discussion"))
    #expect(pr.request.url?.absoluteString == "https://api.github.com/repos/acme/widget/pulls/42")
    #expect(pr.request.httpShouldHandleCookies == false)
    #expect(pr.request.value(forHTTPHeaderField: "Authorization") == nil)
    let video = try #require(source("https://www.youtube.com/watch?v=aBcD3fGh1jK&t=44&extra=private"))
    let query = URLComponents(url: video.request.url!, resolvingAgainstBaseURL: false)?.queryItems
    #expect(query?.first { $0.name == "url" }?.value == "https://www.youtube.com/watch?v=aBcD3fGh1jK")
    #expect(video.imageURL?.absoluteString == "https://i.ytimg.com/vi/aBcD3fGh1jK/hqdefault.jpg")
    #expect(source("https://youtu.be/aBcD3fGh1jK") == video)
    #expect(source("https://youtube.com/shorts/aBcD3fGh1jK") == video)
  }

  @Test func unsupportedShapesNeverBecomeRequests() {
    for text in [
      "https://github.com.evil.com/a/b/pull/1", "https://github.com/acme/widget/pull/1/extra",
      "https://github.com/acme/widget/pull/-2", "https://github.com/acme/widget/pull/0",
      "https://github.com/acme/widget/pull/%31", "https://github.com/a%2Fb/widget",
      "https://github.com/acme/widget/commit/not-a-sha", "https://github.com/acme/widget/blob/main/a.swift",
      "https://github.com/orgs/anomalyco", "https://github.com/topics/swift", "https://github.com/settings/tokens",
      "https://github.com/acme/widget?token=secret", "https://github.com:8443/acme/widget",
      "https://youtu.be/not-an-id", "https://youtube.com/watch?v=aBcD3fGh1jK&v=other",
      "https://youtube.com.evil.com/watch?v=aBcD3fGh1jK", "https://example.com/image.jpg",
    ] { #expect(source(text) == nil, "\(text)") }
  }

  @Test func githubUsesActualStateAndDiffRatherThanInferringFromURL() throws {
    let pr = try #require(source("https://github.com/acme/widget/pull/42"))
    let metadata = try #require(pr.metadata(from: Data(#"{"title":"Retry with jitter","state":"closed","merged":true,"draft":false,"user":{"login":"alex","id":12},"additions":84,"deletions":12,"head":{"ref":"retry"},"base":{"ref":"main"},"labels":[{"name":"networking"}]}"#.utf8)))
    #expect(metadata.github?.state == .merged)
    #expect(metadata.github?.additions == 84 && metadata.github?.deletions == 12)
    #expect(metadata.github?.caption == "acme/widget #42")
    #expect(metadata.github?.author == "alex")
    #expect(metadata.github?.labels == ["networking"])
    let issue = try #require(source("https://github.com/acme/widget/issues/5"))
    #expect(issue.metadata(from: Data(#"{"title":"Old report","state":"closed","state_reason":"not_planned"}"#.utf8))?.github?.state == .notPlanned)
    #expect(pr.metadata(from: Data(#"{"message":"Not Found"}"#.utf8)) == nil)
  }

  @Test func richResponseCannotSupplyAnArbitraryImageFetch() throws {
    let video = try #require(source("https://youtu.be/aBcD3fGh1jK"))
    let result = try #require(video.metadata(from: Data(#"{"title":"A talk","author_name":"Alex","thumbnail_url":"http://127.0.0.1/private"}"#.utf8)))
    #expect(result.title == "A talk" && result.image == nil)
    #expect(video.imageURL?.host() == "i.ytimg.com")
  }

  @Test func githubCacheExpiresInMinutesAndRateLimitsAreRetryable() async throws {
    let probe = CacheProbe()
    let target = try #require(LinkPreviewTarget(URL(string: "https://github.com/acme/widget")!))
    let loader = LinkPreviewLoader(fetch: { request in
      probe.calls.withLock { $0 += 1 }
      let code = probe.status.withLock { $0 }
      return (Data(#"{"full_name":"acme/widget","description":"Uploads","stargazers_count":42}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }, directory: nil, now: { probe.time.withLock { $0 } })
    let loaded = await loader.load(target)
    guard case let .loaded(metadata) = loaded else { Issue.record("Expected metadata"); return }
    _ = await loader.load(target)
    #expect(probe.calls.withLock { $0 } == 1)
    probe.time.withLock { $0 += 301 }
    _ = await loader.load(target)
    #expect(probe.calls.withLock { $0 } == 2)
    // When expired and rate-limited (403), loader reports .deferred for retry backoff while keeping stale metadata.
    probe.time.withLock { $0 += 301 }
    probe.status.withLock { $0 = 403 }
    #expect(loader.cached(target) == nil)
    #expect(loader.stale(target) == metadata)
    #expect(await loader.load(target) == .deferred)
    #expect(loader.stale(target) == metadata)
    #expect(probe.calls.withLock { $0 } == 3)
    let limited = LinkPreviewLoader(fetch: { request in
      (Data(), HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!)
    }, directory: nil)
    #expect(await limited.load(target) == .deferred)
    #expect(limited.cached(target) == nil)
    #expect(limited.stale(target) == nil)
  }

  @Test func aColdMissReadsTheDiskInsideTheLoadNotWhileDrawing() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(component: "link-previews-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let probe = CacheProbe()
    let target = try #require(LinkPreviewTarget(URL(string: "https://github.com/acme/widget")!))
    let writer = LinkPreviewLoader(fetch: { request in
      (Data(#"{"full_name":"acme/widget","description":"Uploads"}"#.utf8),
       HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }, directory: directory, now: { probe.time.withLock { $0 } })
    let first = await writer.load(target)
    guard case let .loaded(metadata) = first else { Issue.record("Expected metadata"); return }
    #expect(writer.stale(target) == metadata, "what was just read is in memory")

    // A fresh process: memory is empty and the record is on disk. Drawing asks
    // `stale` for it and must not read the file; the load brings it back.
    probe.time.withLock { $0 += 301 }
    let reader = LinkPreviewLoader(fetch: { _ in throw URLError(.notConnectedToInternet) },
                                   directory: directory, now: { probe.time.withLock { $0 } })
    #expect(reader.stale(target) == nil, "no disk read while a card draws")
    #expect(await reader.load(target) == .deferred)
    #expect(reader.stale(target) == metadata, "the record reached memory inside the load")
  }

  @Test func aPRIsOneCardEvenWithCachedAppendedBlocks() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "Read [the PR](https://github.com/acme/widget/pull/42), then [the repo](https://github.com/acme/widget).")
    #expect(LinkPreviewExtractor.targets(in: blocks).map(\.key) == ["https://github.com/acme/widget/pull/42", "https://github.com/acme/widget"])
    let signed = OpenCodeMarkdownBlock.blocks(from: "[Private link](https://github.com/acme/widget/pull/42?token=secret)")
    #expect(LinkPreviewExtractor.targets(in: signed).isEmpty, "A synthetic PR block must not bypass the original URL policy")
  }
}
