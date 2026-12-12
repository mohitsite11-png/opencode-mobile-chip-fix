import ComposableArchitecture
import Foundation
import Synchronization
import Testing
import UIKit
@testable import OpenCode

struct LinkPreviewTests {
  private func target(_ string: String) -> LinkPreviewTarget? {
    LinkPreviewTarget(URL(string: string)!)
  }

  // MARK: Classification

  @Test func xPostsAreRecognisedInEveryShareForm() {
    #expect(target("https://x.com/example_dev/status/1844000000000000001") == .xPost(handle: "example_dev", id: "1844000000000000001"))
    #expect(target("https://twitter.com/labnotes_demo/status/3?s=46&t=AbCdEf") == .xPost(handle: "labnotes_demo", id: "3"))
    #expect(target("https://mobile.twitter.com/a_b/statuses/42/photo/1") == .xPost(handle: "a_b", id: "42"))
    #expect(target("https://x.com/i/status/20") == .xPost(handle: "i", id: "20"))
    #expect(target("https://x.com/example_dev/status/1")?.url.absoluteString == "https://x.com/example_dev/status/1")
  }

  @Test func otherLinksArePlainWebTargets() {
    #expect(target("https://x.com/example_dev") == .web(URL(string: "https://x.com/example_dev")!))
    #expect(target("https://x.com/example_dev/status/notanumber") == .web(URL(string: "https://x.com/example_dev/status/notanumber")!))
    #expect(target("https://x.com/way_too_long_a_handle/status/1") == .web(URL(string: "https://x.com/way_too_long_a_handle/status/1")!))
    #expect(target("https://blog.example.com/post/?utm_source=x") == .web(URL(string: "https://blog.example.com/post")!))
    #expect(target("https://example.com/x.com/a/status/1") == .web(URL(string: "https://example.com/x.com/a/status/1")!))
  }

  @Test func privateAndSignedLinksAreNeverPreviewed() {
    for url in [
      "http://localhost:5173", "http://app.localhost/", "https://printer.local/status", "http://intranet/wiki",
      "http://127.0.0.1/", "http://192.168.1.10/admin", "http://10.0.0.2", "http://[::1]:8080/", "https://100.101.102.103/",
      "https://kits-mac.tail1234.ts.net/", "https://example.com:8443/", "https://user:secret@example.com/",
      "https://bucket.s3.amazonaws.com/f.png?X-Amz-Signature=abc&X-Amz-Credential=def",
      "https://example.com/reset?token=abc", "https://example.com/oauth?code=xyz", "https://example.com/a?api_key=1",
      "https://opencode.abc123.opentunnel.xyz/auth/connect/Ab3_x-9Q",
      "https://opencode.abc123.opentunnel.xyz/auth/connect/Ab3_x-9Q#frag",
      "https://opencode.abc123.opentunnel.xyz/auth/connect/Ab3_x-9Q?utm_source=x",
      "https://opencode.abc123.opentunnel.xyz/auth/connect/bad!code",
      "opencode-ios://pair?code=Ab3_x-9Q&url=https://mini-trial.taila8e7c7.ts.net:4196",
      "file:///etc/hosts", "ftp://example.com/file",
    ] {
      #expect(target(url) == nil, "\(url)")
    }
  }

  @Test func normalisationFoldsXHostsAndDropsTracking() {
    func key(_ string: String) -> String? { LinkPreviewPolicy.normalized(URL(string: string)!)?.absoluteString }
    #expect(key("https://mobile.twitter.com/a/status/1#reply") == "https://x.com/a/status/1")
    #expect(key("HTTPS://Blog.Example.com/posts/scroll-physics/?utm_source=newsletter&fbclid=1") == "https://blog.example.com/posts/scroll-physics")
    // Meaningful parameters stay; `t` only means a share tracker on X.
    #expect(key("https://www.youtube.com/watch?v=abc&t=42") == "https://www.youtube.com/watch?v=abc&t=42")
  }

  @Test func extractionFindsLinksInOrderOnceAndSkipsPrivateOnes() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
      Read [this post](https://x.com/example_dev/status/1) and the [same one](https://twitter.com/example_dev/status/1?s=20).
      The dev server is at http://localhost:5173.

      - [A guide](https://blog.example.com/guide)
      - Bare: https://docs.example.org/springs.

      ```
      https://code.example.com/ignored
      ```

      See https://github.com/anomalyco/opencode/pull/12 too.
      """)
    #expect(LinkPreviewExtractor.targets(in: blocks).map(\.key) == [
      "https://x.com/example_dev/status/1",
      "https://blog.example.com/guide",
      "https://docs.example.org/springs",
      "https://github.com/anomalyco/opencode/pull/12",
    ])
    // Bare and Markdown links keep their reading order; a URL in inline code is code.
    let mixed = OpenCodeMarkdownBlock.blocks(from: """
      First https://one.example.com/a, then [two](https://two.example.com/b), and `https://code.example.com/c`, \
      then https://three.example.com/d.
      """)
    #expect(LinkPreviewExtractor.targets(in: mixed).map(\.key) == [
      "https://one.example.com/a", "https://two.example.com/b", "https://three.example.com/d",
    ])
    #expect(LinkPreviewExtractor.targets(in: OpenCodeMarkdownBlock.blocks(from: "Run `curl https://api.example.com/v1`")).isEmpty)
    let many = (1...10).map { "[\($0)](https://example.com/\($0))" }.joined(separator: " ")
    #expect(LinkPreviewExtractor.targets(in: OpenCodeMarkdownBlock.blocks(from: many), limit: 4).count == 4)
  }

  // MARK: oEmbed

  @Test func oEmbedRequestCarriesOnlyTheHandleAndPostID() {
    let request = XOEmbed.request(handle: "example_dev", id: "1844")
    let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
    #expect(components.host == "publish.x.com" && components.path == "/oembed")
    #expect(components.queryItems?.first { $0.name == "url" }?.value == "https://x.com/example_dev/status/1844")
    #expect(request.httpShouldHandleCookies == false)
    #expect(request.httpBody == nil)
  }

  nonisolated static let oEmbedFixture = Data(#"""
    {"url":"https:\/\/x.com\/example_dev\/status\/1844","author_name":"Example Dev","author_url":"https:\/\/x.com\/example_dev",
     "html":"<blockquote class=\"twitter-tweet\" data-dnt=\"true\"><p lang=\"en\" dir=\"ltr\">Springs &amp; friction: keep the velocity.<br>Never snap &#8212; it&#39;s jarring. <a href=\"https:\/\/t.co\/abc\">https:\/\/example.com\/demo<\/a> <a href=\"https:\/\/t.co\/xyz\">pic.twitter.com\/AbC123<\/a><\/p>&mdash; Example Dev (@example_dev) <a href=\"https:\/\/x.com\/example_dev\/status\/1844\">October 8, 2026<\/a><\/blockquote>\n",
     "width":550,"height":null,"type":"rich","cache_age":"3153600000","provider_name":"X","provider_url":"https:\/\/x.com","version":"1.0"}
    """#.utf8)

  @Test func oEmbedGivesAuthorHandleAndPlainText() {
    let metadata = XOEmbed.metadata(from: Self.oEmbedFixture, handle: "fallback")
    #expect(metadata == LinkPreviewMetadata(
      kind: .post,
      title: "Example Dev",
      handle: "example_dev",
      text: "Springs & friction: keep the velocity.\nNever snap — it's jarring. https://example.com/demo"
    ))
    #expect(XOEmbed.metadata(from: Data(#"{"html":"<p>x</p>"}"#.utf8), handle: "a") == nil, "No author, no card")
    #expect(XOEmbed.metadata(from: Data("not json".utf8), handle: "a") == nil)
  }

  // MARK: Display

  @Test func displayFollowsWhatIsKnown() {
    let post = LinkPreviewTarget.xPost(handle: "example_dev", id: "1")
    let loaded = LinkPreview(target: post, result: .loaded(LinkPreviewMetadata(kind: .post, title: "Example Dev", handle: "example_dev", text: "Springs.")))
    #expect(loaded.display == .post(author: "Example Dev", handle: "example_dev", text: "Springs."))
    #expect(loaded.accessibilityLabel == "Example Dev, Springs., x.com")
    #expect(LinkPreview(target: post, result: nil).display == .pending)
    #expect(LinkPreview(target: post, result: nil).accessibilityLabel == "@example_dev, Post, x.com")
    #expect(LinkPreview(target: post, result: .unavailable).display == .plain)
    // `x.com/i/status/…` names no one: no "@i" while loading, oEmbed's handle once loaded.
    let anonymous = LinkPreviewTarget.xPost(handle: "i", id: "20")
    #expect(LinkPreview(target: anonymous, result: nil).handle == nil)
    #expect(LinkPreview(target: anonymous, result: nil).accessibilityLabel == "Post, x.com")
    #expect(LinkPreview(target: anonymous, result: .loaded(LinkPreviewMetadata(kind: .post, title: "Example Dev", handle: "example_dev"))).handle == "example_dev")
    let web = LinkPreview(target: .web(URL(string: "https://docs.example.org/guides/springs")!), result: .unavailable)
    #expect(web.display == .plain && web.accessibilityLabel == "Springs, docs.example.org", "Read as it shows, not as a raw path")
  }

  /// Editorial entries: the site line, then the title. Before metadata the
  /// title is the URL (tertiary); a link without metadata shows its path.
  @Test func editorialSummaryShowsWhatTheURLAndMetadataSay() throws {
    let pr = try #require(LinkPreviewTarget(URL(string: "https://github.com/acme/widget/pull/1251")!))
    let pending = LinkPreviewSummary(LinkPreview(target: pr, result: nil))
    #expect(pending.site == "acme/widget" && pending.reference == "#1251")
    #expect(pending.isPending && pending.title == "Pull request", "What the URL says it is, not the raw URL")
    #expect(LinkPreview(target: pr, result: nil).accessibilityLabel == "acme/widget #1251, Pull request, github.com")
    let merged = LinkPreviewSummary(LinkPreview(target: pr, result: .loaded(LinkPreviewMetadata(
      kind: .github, title: "Add jittered backoff", site: "GitHub",
      github: GitHubPreview(repository: "acme/widget", kind: .pullRequest, reference: "1251", state: .merged, additions: 84, deletions: 12)
    ))))
    #expect(!merged.isPending && merged.title == "Add jittered backoff" && merged.facts != nil && merged.image == nil)

    let commit = try #require(LinkPreviewTarget(URL(string: "https://github.com/acme/widget/commit/a1b2c3d4e5f6")!))
    let sha = LinkPreviewSummary(LinkPreview(target: commit, result: nil))
    #expect(sha.reference == "a1b2c3d" && sha.referenceIsCode)

    let repo = try #require(LinkPreviewTarget(URL(string: "https://github.com/acme/widget")!))
    let described = LinkPreviewSummary(LinkPreview(target: repo, result: .loaded(LinkPreviewMetadata(
      kind: .github, title: "acme/widget", text: "A small upload client.", site: "GitHub",
      github: GitHubPreview(repository: "acme/widget", kind: .repository, stars: 4200, language: "Swift")
    ))))
    #expect(described.site == "github.com" && described.title == "acme/widget" && described.facts != nil)

    let video = try #require(LinkPreviewTarget(URL(string: "https://www.youtube.com/watch?v=aBcD3fGh1jK")!))
    #expect(LinkPreviewSummary(LinkPreview(target: video, result: nil)).isVideo, "A video holds its picture's place from the URL")
    #expect(LinkPreview(target: video, result: nil).accessibilityLabel == "YouTube, Video", "Read as the line shows it")

    let post = LinkPreviewSummary(LinkPreview(target: .xPost(handle: "example_dev", id: "1"), result: .loaded(
      LinkPreviewMetadata(kind: .post, title: "Example Dev", handle: "example_dev", text: "Springs.")
    )))
    #expect(post.name == "Example Dev" && post.site == "@example_dev" && post.text == "Springs." && post.title == nil)

    let plain = LinkPreviewSummary(LinkPreview(target: .web(URL(string: "https://docs.example.org/guides/springs")!), result: .unavailable))
    #expect(plain.isPlain && plain.site == "docs.example.org" && plain.title == "Springs")

    let gone = LinkPreviewSummary(LinkPreview(target: .xPost(handle: "deleted_post", id: "9"), result: .unavailable))
    #expect(gone.isPlain && gone.site == "@deleted_post" && gone.title == "Post unavailable")
    let bare = LinkPreviewSummary(LinkPreview(target: .web(URL(string: "https://example.com")!), result: .unavailable))
    #expect(bare.title == "example.com" && bare.site.isEmpty, "No eyebrow repeating the title")
  }

  @Test func plainLinksAreNamedFromTheirPathWhenItReads() {
    func title(_ string: String) -> String? { LinkPreview.readableTitle(of: URL(string: string)!) }
    #expect(title("https://docs.example.org/guides/background-transfers") == "Background transfers")
    #expect(title("https://status.example.net/incidents/42") == "Incidents 42")
    #expect(title("https://example.com/blog/how_we_ship.html") == "How we ship")
    #expect(title("https://example.com/") == nil)
    #expect(title("https://example.com/a1b2c3d4e5f6") == nil, "A hash isn't a name")
    #expect(title("https://example.com/42") == nil, "An ID alone isn't either")
    #expect(title("https://example.com/deadbeefcafe1234") == nil, "Nor a letter-heavy hash")
    #expect(title("https://example.com/guides/background-transfers/index.HTML") == "Background transfers", "An index page is its folder")
    #expect(title("https://example.com/guides/---") == "Guides")
    #expect(title("https://example.com/docs/%E5%85%A5%E9%96%80") == "入門", "Percent-encoded, non-Latin names read")
    #expect(title("https://example.com/?q=swift") == nil)
  }

  @Test func pendingLinksSayWhatTheyAre() throws {
    func pending(_ string: String) throws -> LinkPreviewSummary {
      LinkPreviewSummary(LinkPreview(target: try #require(LinkPreviewTarget(URL(string: string)!)), result: nil))
    }
    #expect(try pending("https://github.com/acme/widget/issues/5").title == "Issue")
    #expect(try pending("https://github.com/acme/widget/commit/a1b2c3d4").title == "Commit")
    #expect(try pending("https://github.com/acme/widget").title == "acme/widget")
    #expect(try pending("https://www.youtube.com/watch?v=aBcD3fGh1jK").title == "Video")
    #expect(try pending("https://x.com/example_dev/status/1").title == "Post")
    let issue = LinkPreview(target: try #require(LinkPreviewTarget(URL(string: "https://github.com/acme/widget/issues/5")!)), result: nil)
    #expect(issue.accessibilityLabel == "acme/widget #5, Issue, github.com", "Read as it shows")
    let bare = LinkPreview(target: .web(URL(string: "https://example.com/a1b2c3d4e5f6")!), result: .unavailable)
    #expect(LinkPreviewSummary(bare).title == "example.com" && LinkPreviewSummary(bare).site.isEmpty)
    #expect(bare.accessibilityLabel == "example.com")
  }
}

// MARK: Cache and de-duplication

private nonisolated final class Locked<Value: Sendable>: Sendable {
  private let mutex: Mutex<Value>
  init(_ value: Value) { mutex = Mutex(value) }
  func withLock<R>(_ body: (inout Value) -> R) -> R { mutex.withLock { body(&$0) } }
}

struct LinkPreviewLoaderTests {
  private nonisolated final class Server: Sendable {
    let requests = Mutex<[URL]>([])
    let status: Int
    let delay: Duration
    let fails: Bool

    init(status: Int = 200, delay: Duration = .zero, fails: Bool = false) {
      self.status = status
      self.delay = delay
      self.fails = fails
    }

    var count: Int { requests.withLock(\.count) }

    var fetch: LinkPreviewLoader.Fetch {
      { [self] request in
        requests.withLock { $0.append(request.url!) }
        try await Task.sleep(for: delay)
        if fails { throw URLError(.notConnectedToInternet) }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (LinkPreviewTests.oEmbedFixture, response)
      }
    }
  }

  private let post = LinkPreviewTarget.xPost(handle: "example_dev", id: "1844")

  private func directory() -> URL {
    FileManager.default.temporaryDirectory.appending(component: "link-preview-tests-\(UUID().uuidString)")
  }

  @Test func concurrentLoadsShareOneRequestAndThenHitMemory() async {
    let server = Server(delay: .milliseconds(50))
    let loader = LinkPreviewLoader(fetch: server.fetch, directory: nil)
    async let first = loader.load(post)
    async let second = loader.load(post)
    let results = await [first, second]
    #expect(server.count == 1)
    guard case .loaded(let metadata) = results[0] else { Issue.record("Expected a post"); return }
    #expect(metadata.title == "Example Dev")
    #expect(results[0] == results[1])
    #expect(loader.cached(post) == results[0])
    #expect(await loader.load(post) == results[0])
    #expect(server.count == 1, "Memory answers the next load")
  }

  @Test func diskOutlivesTheLoader() async {
    let directory = directory()
    let server = Server()
    let result = await LinkPreviewLoader(fetch: server.fetch, directory: directory).load(post)
    let offline = Server(fails: true)
    let next = LinkPreviewLoader(fetch: offline.fetch, directory: directory)
    #expect(next.cached(post) == nil, "Memory starts empty")
    #expect(await next.load(post) == result)
    #expect(offline.count == 0)
    try? FileManager.default.removeItem(at: directory)
  }

  @Test func expiredRecordsAreFetchedAgain() async {
    let clock = Locked(Date(timeIntervalSince1970: 0))
    let server = Server()
    let loader = LinkPreviewLoader(fetch: server.fetch, directory: nil, now: { clock.withLock { $0 } })
    _ = await loader.load(post)
    clock.withLock { $0 += LinkPreviewLoader.loadedLifetime + 1 }
    #expect(loader.cached(post) == nil)
    _ = await loader.load(post)
    #expect(server.count == 2)
  }

  @Test func aMissingPostIsRememberedButAFailureIsNot() async {
    let missing = Server(status: 404)
    let loader = LinkPreviewLoader(fetch: missing.fetch, directory: nil)
    #expect(await loader.load(post) == .unavailable)
    #expect(await loader.load(post) == .unavailable)
    #expect(missing.count == 1)

    let offline = Server(fails: true)
    let other = LinkPreviewLoader(fetch: offline.fetch, directory: nil)
    #expect(await other.load(post) == .deferred)
    #expect(other.cached(post) == nil)
    #expect(await other.load(post) == .deferred)
    #expect(offline.count == 2, "Offline or Low Data Mode: tried again next time")
  }

  @Test func sweepDeletesExpiredRecords() async throws {
    let directory = directory()
    let clock = Locked(Date(timeIntervalSince1970: 0))
    let loader = LinkPreviewLoader(fetch: Server().fetch, directory: directory, now: { clock.withLock { $0 } })
    _ = await loader.load(post)
    try Data("not a record".utf8).write(to: directory.appending(component: "junk.json"))
    loader.sweep()
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path()).count == 1, "A fresh record stays; junk goes")
    clock.withLock { $0 += LinkPreviewLoader.loadedLifetime + 1 }
    loader.sweep()
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path()).isEmpty)
    try? FileManager.default.removeItem(at: directory)
  }

  @Test func otherLinksAreNeverFetched() async {
    let server = Server()
    let loader = LinkPreviewLoader(fetch: server.fetch, directory: nil)
    #expect(await loader.load(.web(URL(string: "https://blog.example.com/post")!)) == .unavailable)
    #expect(server.count == 0)
  }
}

// MARK: Store, page, and disclosure state

@MainActor
struct LinkPreviewStoreTests {
  private let post = LinkPreviewTarget.xPost(handle: "example_dev", id: "1844")
  private let metadata = LinkPreviewMetadata(kind: .post, title: "Example Dev", handle: "example_dev", text: "Springs.")

  @Test func firstViewFetchesOnceAndReloadsEveryRowShowingIt() async throws {
    let loads = Locked(0)
    let gate = AsyncStream<Void>.makeStream()
    let metadata = metadata
    let store = LinkPreviewStore(client: LinkPreviewClient(
      cached: { _ in nil },
      load: { _ in
        loads.withLock { $0 += 1 }
        for await _ in gate.stream { break }
        return .loaded(metadata)
      }
    ))
    var reloaded: [[String]] = []
    store.onArrival = { reloaded.append($0) }
    #expect(store.preview(for: post).display == .pending)
    store.appeared(post, row: "reply-end-b")
    store.appeared(post, row: "reply-end-a")
    store.appeared(post, row: "reply-end-a")
    gate.continuation.yield()
    #expect(await eventually { !reloaded.isEmpty })
    #expect(loads.withLock { $0 } == 1)
    #expect(reloaded == [["reply-end-a", "reply-end-b"]])
    #expect(store.revision(of: "reply-end-a") == 1 && store.revision(of: "reply-end-b") == 1, "A reloaded row redraws")
    #expect(store.revision(of: "reply-end-c") == 0)
    #expect(store.preview(for: post).display == .post(author: "Example Dev", handle: "example_dev", text: "Springs."))
    store.appeared(post, row: "reply-end-c")
    try await Task.sleep(for: .milliseconds(20))
    #expect(loads.withLock { $0 } == 1, "Known metadata isn't fetched again")
  }

  @Test func cachedMetadataNeedsNoReloadAndWebLinksStayPlain() {
    let metadata = metadata
    let store = LinkPreviewStore(client: LinkPreviewClient(cached: { _ in .loaded(metadata) }, load: { _ in .unavailable }))
    var arrivals = 0
    store.onArrival = { _ in arrivals += 1 }
    #expect(store.preview(for: post).display == .post(author: "Example Dev", handle: "example_dev", text: "Springs."))
    store.appeared(post, row: "reply-end-a")
    let web = LinkPreviewTarget.web(URL(string: "https://docs.example.org/guides")!)
    store.appeared(web, row: "reply-end-a")
    #expect(store.preview(for: web).display == .plain)
    #expect(arrivals == 0)
  }

  @Test func aRowDrawnBeforeAnotherLoadedItRedrawsOnAppearance() {
    let metadata = metadata
    let cache = Locked<LinkPreviewResult?>(nil)
    let store = LinkPreviewStore(client: LinkPreviewClient(cached: { _ in cache.withLock { $0 } }, load: { _ in .unavailable }))
    var reloaded: [[String]] = []
    store.onArrival = { reloaded.append($0) }
    #expect(store.preview(for: post).display == .pending, "Drawn before the answer")
    cache.withLock { $0 = .loaded(metadata) }
    store.appeared(post, row: "reply-end-a")
    #expect(reloaded == [["reply-end-a"]], "The row drawn pending reloads")
    #expect(store.revision(of: "reply-end-a") == 1)
    store.appeared(post, row: "reply-end-a")
    #expect(reloaded.count == 1, "Once")
  }

  @Test func staleMetadataShowsWhileItRevalidates() async throws {
    let metadata = metadata
    let loads = Locked(0)
    let store = LinkPreviewStore(client: LinkPreviewClient(
      cached: { _ in nil },
      stale: { _ in metadata },
      load: { _ in loads.withLock { $0 += 1 }; return .deferred }
    ))
    var arrivals = 0
    store.onArrival = { _ in arrivals += 1 }
    #expect(store.preview(for: post).display == .post(author: "Example Dev", handle: "example_dev", text: "Springs."))
    store.appeared(post, row: "reply-end-a")
    try await Task.sleep(for: .milliseconds(30))
    #expect(loads.withLock { $0 } == 1, "Expired metadata is fetched again")
    #expect(arrivals == 0, "A failed refresh changes nothing on screen")
    #expect(store.preview(for: post).display == .post(author: "Example Dev", handle: "example_dev", text: "Springs."))
  }

  @Test func anExpiredFailureStaysPlainWhileItsRetried() async throws {
    let clock = Locked(Date(timeIntervalSince1970: 0))
    let loads = Locked(0)
    let store = LinkPreviewStore(
      client: LinkPreviewClient(cached: { _ in nil }, load: { _ in loads.withLock { $0 += 1 }; return .deferred }),
      now: { clock.withLock { $0 } }
    )
    var arrivals = 0
    store.onArrival = { _ in arrivals += 1 }
    store.appeared(post, row: "reply-end-a")
    try await Task.sleep(for: .milliseconds(30))
    #expect(store.preview(for: post).display == .plain)
    clock.withLock { $0 += 31 }
    #expect(store.preview(for: post).display == .plain, "Never back to pending")
    store.appeared(post, row: "reply-end-a")
    try await Task.sleep(for: .milliseconds(30))
    #expect(loads.withLock { $0 } == 2, "Retried after the backoff")
    #expect(arrivals == 1, "Only the first answer changed the row")
  }

  @Test func suppliedMetadataIsTheSeamForServerPages() {
    let store = LinkPreviewStore(client: LinkPreviewClient())
    let url = URL(string: "https://blog.example.com/posts/scroll-physics?utm_source=x")!
    store.supply(LinkPreviewMetadata(kind: .page, title: "Designing scroll physics", text: "Springs.", site: "Example Blog"), for: url)
    #expect(store.preview(for: LinkPreviewTarget(url)!).display == .page(title: "Designing scroll physics", site: "Example Blog", text: "Springs."))
  }

  @Test func targetsAreExtractedOncePerReply() {
    let store = LinkPreviewStore(client: LinkPreviewClient())
    let blocks = OpenCodeMarkdownBlock.blocks(from: "See https://x.com/example_dev/status/1844")
    #expect(store.targets(in: blocks, entryID: "reply-end-1") == [post])
    #expect(store.targets(in: blocks, entryID: "reply-end-1") == [post])
    #expect(store.targets(in: [], entryID: "reply-end-1").isEmpty, "Different blocks extract again")
  }

  @Test func expiredEntryKeepsLastGoodPreviewDuringAndAfterFailedRefresh() async throws {
    let clock = Locked(Date(timeIntervalSince1970: 0))
    let pr = try #require(LinkPreviewTarget(URL(string: "https://github.com/acme/widget/pull/42")!))
    let initial = LinkPreviewMetadata(
      kind: .github,
      title: "Add jittered backoff",
      site: "GitHub",
      github: GitHubPreview(repository: "acme/widget", kind: .pullRequest, reference: "42", state: .open, author: "alex")
    )
    let updated = LinkPreviewMetadata(
      kind: .github,
      title: "Add jittered backoff",
      site: "GitHub",
      github: GitHubPreview(repository: "acme/widget", kind: .pullRequest, reference: "42", state: .merged, author: "alex")
    )
    let calls = Locked(0)
    let refreshGate = AsyncStream<Void>.makeStream()
    let store = LinkPreviewStore(
      client: LinkPreviewClient(
        cached: { _ in nil },
        load: { _ in
          let call = calls.withLock { $0 += 1; return $0 }
          switch call {
          case 1:
            return .loaded(initial)
          case 2:
            for await _ in refreshGate.stream { break }
            return .deferred
          default:
            return .loaded(updated)
          }
        }
      ),
      now: { clock.withLock { $0 } }
    )
    var reloaded: [[String]] = []
    store.onArrival = { reloaded.append($0) }
    store.appeared(pr, row: "row-1")
    #expect(await eventually { calls.withLock { $0 } == 1 && !reloaded.isEmpty })
    #expect(store.preview(for: pr).display == .github(title: "Add jittered backoff", details: initial.github!, text: nil))

    // Expire the 5-minute TTL and trigger a refresh while offline/rate-limited.
    clock.withLock { $0 += 301 }
    #expect(store.preview(for: pr).display == .github(title: "Add jittered backoff", details: initial.github!, text: nil))
    store.appeared(pr, row: "row-1")
    // While the background refresh is in flight, the last good rich metadata stays visible.
    #expect(store.preview(for: pr).display == .github(title: "Add jittered backoff", details: initial.github!, text: nil))
    refreshGate.continuation.yield()
    try await Task.sleep(for: .milliseconds(30))
    #expect(calls.withLock { $0 } == 2)
    // After the refresh fails with .deferred, the rich card is still preserved.
    #expect(store.preview(for: pr).display == .github(title: "Add jittered backoff", details: initial.github!, text: nil))
    #expect(reloaded.count == 1)

    // After the 30s retry window, a successful refresh updates the card in place.
    clock.withLock { $0 += 31 }
    store.appeared(pr, row: "row-1")
    #expect(await eventually { reloaded.count == 2 })
    #expect(calls.withLock { $0 } == 3)
    #expect(store.preview(for: pr).display == .github(title: "Add jittered backoff", details: updated.github!, text: nil))
  }
}

@MainActor
struct LinkPreviewCellReuseTests {
  @Test func reusingLinkPreviewCellsAcrossRowFamiliesAndSessionsDoesNotCrash() async throws {
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "ses_links_1", title: "Links 1", projectID: "p", directory: "/p", updatedAt: .distantPast)
    let store = Store(initialState: SessionFeature.State(server: server, session: session)) {
      Reduce<SessionFeature.State, SessionFeature.Action> { _, _ in .none }
    }
    let linkBlocks = OpenCodeMarkdownBlock.blocks(from: """
      Read [one](https://blog.example.com/one) and [two](https://docs.example.org/two) and [three](https://example.com/three).
      """)
    let working = WorkingActivity(needsInput: true)
    let initial = TranscriptListViewController.Configuration(
      sessionID: session.id, historyGeneration: 0,
      entries: [],
      hasEarlierItems: true, isLoadingEarlier: false, earlierHistoryError: nil, isLoading: true,
      isRunning: true, hasPendingRequests: true, working: working, isDraft: false, queuedInputs: [], sentItemID: nil, sendGeneration: 0
    )
    weak var weakController: TranscriptListViewController?
    var messageCells: Set<ObjectIdentifier> = []
    var statusCells: Set<ObjectIdentifier> = []
    var reuseIdentifiersByFamily: [String: String] = [:]

    try autoreleasepool {
      // Recorded cells stay alive until the passes end: a freed cell's
      // address can come back as a later row's and read as the same cell.
      var heldCells: [UICollectionViewCell] = []
      func held(_ cell: UICollectionViewCell) -> ObjectIdentifier {
        heldCells.append(cell)
        return ObjectIdentifier(cell)
      }
      let controller = TranscriptListViewController(
        store: store, configuration: initial, composerHeight: 80,
        scrollEdgeBridge: SessionScrollEdgeBridge(), top: .init(), reduceMotion: false,
        setShowsJumpButton: { _ in }, dismissKeyboard: {}, onPreviewImage: { _ in }
      )
      weakController = controller
      let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
      window.addSubview(controller.view)
      controller.view.frame = window.bounds
      window.makeKeyAndVisible()
      controller.view.layoutIfNeeded()
      let collectionView = try #require(controller.view as? UICollectionView)

      for cell in collectionView.visibleCells {
        statusCells.insert(held(cell))
        if let cell = cell as? TranscriptHostingCell {
          reuseIdentifiersByFamily[cell.layoutProbe.rowKind] = cell.reuseIdentifier
        }
      }

      let tallBlocks = OpenCodeMarkdownBlock.blocks(from:
        (1...35).map { "Paragraph \($0): the transcript lands on the new end after laying out the top." }
          .joined(separator: "\n\n")
      )

      var loaded = initial
      loaded.isLoading = false
      loaded.entries = (0..<30).map { .replyEnd(id: "reply-end-\($0)", blocks: linkBlocks) }
        + [.single(.assistantMarkdown(id: "tall", blocks: tallBlocks))]
      loaded.newMessages = NewMessagesPlacement(entryID: "tall", generation: 1)
      controller.update(configuration: loaded, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
      collectionView.layoutIfNeeded()
      for cell in collectionView.visibleCells {
        guard let hosting = cell as? TranscriptHostingCell, hosting.layoutProbe.rowKind == "new" else { continue }
        statusCells.insert(held(cell))
        reuseIdentifiersByFamily["newDivider"] = cell.reuseIdentifier
      }

      collectionView.setContentOffset(CGPoint(x: 0, y: -collectionView.adjustedContentInset.top), animated: false)
      collectionView.layoutIfNeeded()
      for cell in collectionView.visibleCells {
        guard let hosting = cell as? TranscriptHostingCell else { continue }
        if hosting.layoutProbe.rowKind == "reply-end" {
          messageCells.insert(held(cell))
          reuseIdentifiersByFamily["message"] = cell.reuseIdentifier
        } else if hosting.layoutProbe.rowKind == "status" {
          statusCells.insert(held(cell))
          reuseIdentifiersByFamily["history"] = cell.reuseIdentifier
        }
      }

      // Jump back to the bottom onto `.working`.
      controller.update(configuration: loaded, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 1)
      collectionView.layoutIfNeeded()
      for cell in collectionView.visibleCells {
        guard let hosting = cell as? TranscriptHostingCell, hosting.layoutProbe.rowKind == "status" else { continue }
        statusCells.insert(held(cell))
        reuseIdentifiersByFamily["working"] = cell.reuseIdentifier
      }

      // Transition to an empty session (.empty).
      var empty = initial
      empty.sessionID = "ses_empty"
      empty.historyGeneration = 1
      empty.hasEarlierItems = false
      empty.isLoading = false
      empty.isRunning = false
      empty.entries = []
      controller.update(configuration: empty, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 1)
      collectionView.layoutIfNeeded()
      for cell in collectionView.visibleCells {
        statusCells.insert(held(cell))
        reuseIdentifiersByFamily["empty"] = cell.reuseIdentifier
        let expectedEmptyHeight = collectionView.bounds.height
          - collectionView.adjustedContentInset.top
          - collectionView.safeAreaInsets.bottom
          - 80
        #expect(abs(cell.frame.height - expectedEmptyHeight) <= 1)
      }

      controller.view.removeFromSuperview()
      window.isHidden = true
    }

    #expect(!messageCells.isEmpty)
    #expect(!statusCells.isEmpty)
    #expect(messageCells.isDisjoint(with: statusCells), "Message cells must never be reused as status rows")
    #expect(Set(reuseIdentifiersByFamily.values).count == 5, "Each row family has its own CellRegistration")
    try await Task.sleep(for: .milliseconds(50))
    #expect(weakController == nil, "CellRegistrations must not retain TranscriptListViewController")
  }
}
