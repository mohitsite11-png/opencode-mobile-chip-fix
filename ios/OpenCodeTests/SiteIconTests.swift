import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import OpenCode

private nonisolated final class Box<Value: Sendable>: Sendable {
  private let mutex: Mutex<Value>
  init(_ value: Value) { mutex = Mutex(value) }
  func withLock<R>(_ body: (inout Value) -> R) -> R { mutex.withLock { body(&$0) } }
}

/// Test images: a side × side square, transparent outside an inset mark.
nonisolated enum IconFixture {
  static func image(side: Int, mark: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) = (1, 0.42, 0.1, 1), fill: Bool = false, inset: Bool = true) -> CGImage {
    let context = CGContext(
      data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(CGColor(srgbRed: mark.r, green: mark.g, blue: mark.b, alpha: mark.a))
    if fill {
      context.fill(CGRect(x: 0, y: 0, width: side, height: side))
    } else {
      let s = CGFloat(side)
      context.fillEllipse(in: CGRect(x: s * 0.2, y: s * 0.2, width: s * 0.6, height: s * 0.6))
      if !inset { context.fill(CGRect(x: 0, y: 0, width: s, height: s * 0.1)) }
    }
    return context.makeImage()!
  }

  static func encode(_ images: [CGImage], type: UTType = .png) -> Data {
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, images.count, nil)!
    for image in images { CGImageDestinationAddImage(destination, image, nil) }
    precondition(CGImageDestinationFinalize(destination))
    return data as Data
  }

  static func png(side: Int) -> Data { encode([image(side: side)]) }
}

struct SiteIconDomainTests {
  private func domain(_ string: String) -> String? {
    SiteIconDomain.registrable(for: URL(string: string)!)
  }

  @Test func onlyTheRegistrableDomainRemains() {
    #expect(domain("https://docs.exe.dev/regions?tab=eu#top") == "exe.dev")
    #expect(domain("https://secret.evil.com/") == "evil.com")
    #expect(domain("https://aGVsbG8.c2VjcmV0.evil.com/x") == "evil.com")
    #expect(domain("https://exe.dev") == "exe.dev")
    #expect(domain("https://WWW.Example.COM/Path") == "example.com")
    #expect(domain("http://a_b.example.com/") == "example.com", "Dropped labels needn't be hostnames")
  }

  @Test func multiPartSuffixesKeepOneMoreLabel() {
    #expect(domain("https://www.bbc.co.uk/news") == "bbc.co.uk")
    #expect(domain("https://news.bbc.co.uk") == "bbc.co.uk")
    #expect(domain("https://shop.example.com.au/") == "example.com.au")
    #expect(domain("https://a.b.example.co.jp/") == "example.co.jp")
    #expect(SiteIconDomain.registrable(host: "co.uk") == nil, "A public suffix has no registrable domain")
    #expect(SiteIconDomain.registrable(host: "com") == nil)
    // A suffix the list lacks sends fewer labels, never more.
    #expect(SiteIconDomain.registrable(host: "secret.example.blogspot.com") == "blogspot.com")
    #expect(SiteIconDomain.registrable(host: "secret.user.github.io") == "github.io")
  }

  @Test func trailingDotsAndMalformedHosts() {
    #expect(domain("https://docs.exe.dev./regions") == "exe.dev")
    #expect(SiteIconDomain.registrable(host: "exe.dev..") == "exe.dev")
    #expect(SiteIconDomain.registrable(host: "a..exe.dev") == nil)
    #expect(SiteIconDomain.registrable(host: "ex_e.dev") == nil, "A kept label must be a hostname")
    #expect(SiteIconDomain.registrable(host: "-exe.dev") == nil)
    #expect(SiteIconDomain.registrable(host: "exe.dev/x") == nil)
    #expect(SiteIconDomain.registrable(host: "exe.123") == nil)
  }

  @Test func internationalNamesAreSentAsPunycode() {
    #expect(domain("https://shop.bücher.de/x") == "xn--bcher-kva.de")
    #expect(domain("https://shop.xn--bcher-kva.de/x") == "xn--bcher-kva.de")
    #expect(domain("https://www.例え.jp/") == "xn--r8jz45g.jp")
    #expect(SiteIconDomain.registrable(host: "bücher.de") == nil, "Unencoded Unicode is never sent")
  }

  @Test func onlyPreviewableLinksHaveOne() {
    for link in [
      "http://localhost:5173/", "http://127.0.0.1/", "http://192.168.1.4/admin", "https://[::1]/",
      "https://nas.local/", "https://box.tail1234.ts.net/", "https://intranet/", "https://example.com:8443/",
      "https://user:pass@example.com/", "https://example.com/file?X-Amz-Signature=abc", "https://example.com/?token=abc",
      "ftp://example.com/", "file:///etc/hosts",
    ] {
      #expect(domain(link) == nil, "\(link)")
    }
  }

  @Test func theRequestCarriesOnlyTheDomain() throws {
    let request = try #require(SiteIconService.request(domain: "exe.dev"))
    #expect(request.url?.absoluteString == "https://icons.duckduckgo.com/ip3/exe.dev.ico")
    #expect(request.httpShouldHandleCookies == false)
    #expect(SiteIconService.request(domain: "docs.exe.dev") == nil, "Never a subdomain")
    #expect(SiteIconService.request(domain: "evil.com/secret") == nil)
    #expect(SiteIconService.request(domain: "bbc.co.uk")?.url?.absoluteString == "https://icons.duckduckgo.com/ip3/bbc.co.uk.ico")
  }
}

struct SiteIconImageTests {
  @Test func aLargeEnoughMarkIsKept() throws {
    let icon = try #require(SiteIcon(data: IconFixture.png(side: 64)))
    #expect(icon.image.size == CGSize(width: 64, height: 64))
    #expect(SiteIcon(data: icon.png) == icon, "The cached PNG reads back the same")
    let large = try #require(SiteIcon(data: IconFixture.png(side: 256)))
    #expect(large.image.size.width == CGFloat(SiteIcon.maximumPixels))
  }

  @Test func tinyBlankAndFlatIconsAreRefused() {
    #expect(SiteIcon(data: IconFixture.png(side: 16)) == nil, "16 px is blurry at the card's size")
    #expect(SiteIcon(data: IconFixture.png(side: 31)) == nil)
    #expect(SiteIcon(data: IconFixture.png(side: SiteIcon.minimumPixels)) != nil)
    #expect(SiteIcon(data: IconFixture.encode([IconFixture.image(side: 64, mark: (0, 0, 0, 0))])) == nil, "Fully transparent")
    #expect(SiteIcon(data: IconFixture.encode([IconFixture.image(side: 64, mark: (1, 1, 1, 1), fill: true)])) == nil, "One flat colour")
    #expect(SiteIcon(data: Data("<html>not an icon</html>".utf8)) == nil)
  }

  @Test func theLargestFrameOfAnICOIsUsed() throws {
    let ico = IconFixture.encode([IconFixture.image(side: 16), IconFixture.image(side: 48)], type: .ico)
    let icon = try #require(SiteIcon(data: ico))
    #expect(icon.image.size.width == 48)
    #expect(SiteIcon(data: IconFixture.encode([IconFixture.image(side: 16)], type: .ico)) == nil)
  }

  @Test func marksThatWouldVanishGetATone() throws {
    let dark = try #require(SiteIcon(data: IconFixture.encode([IconFixture.image(side: 64, mark: (0.05, 0.05, 0.05, 1))])))
    #expect(dark.tone == .dark)
    let light = try #require(SiteIcon(data: IconFixture.encode([IconFixture.image(side: 64, mark: (1, 1, 1, 1))])))
    #expect(light.tone == .light)
    #expect(try #require(SiteIcon(data: IconFixture.png(side: 64))).tone == nil)
  }

  @Test func dataURLsDecode() {
    let base64 = IconFixture.png(side: 64).base64EncodedString()
    #expect(SiteIcon(dataURL: "data:image/png;base64,\(base64)") != nil)
    #expect(SiteIcon(dataURL: "data:text/html;base64,\(base64)") == nil)
    #expect(SiteIcon(dataURL: "https://example.com/favicon.ico") == nil, "Never a URL to fetch")
    #expect(SiteIcon(dataURL: "data:image/png;base64,\(IconFixture.png(side: 16).base64EncodedString())") == nil)
  }
}

struct SiteIconLoaderTests {
  private nonisolated final class Service: Sendable {
    let requests = Mutex<[URL]>([])
    let status: Int
    let body: Data
    let delay: Duration
    let fails: Bool

    init(status: Int = 200, body: Data = IconFixture.png(side: 64), delay: Duration = .zero, fails: Bool = false) {
      self.status = status
      self.body = body
      self.delay = delay
      self.fails = fails
    }

    var count: Int { requests.withLock(\.count) }

    var fetch: SiteIconLoader.Fetch {
      { [self] request in
        requests.withLock { $0.append(request.url!) }
        try await Task.sleep(for: delay)
        if fails { throw URLError(.notConnectedToInternet) }
        return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
      }
    }
  }

  private func directory() -> URL {
    FileManager.default.temporaryDirectory.appending(component: "site-icon-tests-\(UUID().uuidString)")
  }

  @Test func oneRequestPerDomainThenMemory() async {
    let service = Service(delay: .milliseconds(50))
    let loader = SiteIconLoader(fetch: service.fetch, directory: nil)
    async let first = loader.load("exe.dev")
    async let second = loader.load("exe.dev")
    let results = await [first, second]
    guard case .icon = results[0] else { Issue.record("Expected an icon"); return }
    #expect(results[0] == results[1])
    #expect(service.count == 1)
    #expect(loader.cached("exe.dev") == results[0])
    #expect(await loader.load("exe.dev") == results[0])
    #expect(service.count == 1)
    #expect(service.requests.withLock { $0 } == [URL(string: "https://icons.duckduckgo.com/ip3/exe.dev.ico")!])
  }

  @Test func onlyRegistrableDomainsAreRequested() async {
    let service = Service()
    let loader = SiteIconLoader(fetch: service.fetch, directory: nil)
    #expect(await loader.load("docs.exe.dev") == .missing)
    #expect(await loader.load("localhost") == .missing)
    #expect(service.count == 0)
  }

  @Test func missingAndUnusableIconsAreRemembered() async {
    let directory = directory()
    let missing = Service(status: 404)
    let loader = SiteIconLoader(fetch: missing.fetch, directory: directory)
    #expect(await loader.load("example.com") == .missing)
    #expect(await loader.load("example.com") == .missing)
    #expect(missing.count == 1)
    let restarted = SiteIconLoader(fetch: missing.fetch, directory: directory)
    #expect(await restarted.load("example.com") == .missing)
    #expect(missing.count == 1, "The disk remembers it too")

    let tiny = Service(body: IconFixture.png(side: 16))
    let other = SiteIconLoader(fetch: tiny.fetch, directory: nil)
    #expect(await other.load("example.org") == .missing)
    #expect(await other.load("example.org") == .missing)
    #expect(tiny.count == 1, "A 16 px icon isn't fetched again either")
    try? FileManager.default.removeItem(at: directory)
  }

  @Test func failuresToReachTheServiceAreNotRemembered() async {
    for service in [Service(fails: true), Service(status: 503)] {
      let loader = SiteIconLoader(fetch: service.fetch, directory: nil)
      #expect(await loader.load("exe.dev") == .deferred)
      #expect(loader.cached("exe.dev") == nil)
      #expect(await loader.load("exe.dev") == .deferred)
      #expect(service.count == 2)
    }
  }

  @Test func diskOutlivesTheLoaderAndExpires() async {
    let directory = directory()
    let clock = Box(Date(timeIntervalSince1970: 0))
    let service = Service()
    let result = await SiteIconLoader(fetch: service.fetch, directory: directory, now: { clock.withLock { $0 } }).load("exe.dev")
    let offline = Service(fails: true)
    let next = SiteIconLoader(fetch: offline.fetch, directory: directory, now: { clock.withLock { $0 } })
    #expect(next.cached("exe.dev") == nil, "Memory starts empty")
    #expect(await next.load("exe.dev") == result)
    #expect(offline.count == 0)
    clock.withLock { $0 += SiteIconLoader.iconLifetime + 1 }
    #expect(next.cached("exe.dev") == nil)
    #expect(await next.load("exe.dev") == .deferred)
    #expect(offline.count == 1)
    await next.sweep()
    #expect((try? FileManager.default.contentsOfDirectory(atPath: directory.path()))?.isEmpty == true)
    try? FileManager.default.removeItem(at: directory)
  }

  @Test func linkPreviewSessionReusesNoRedirectTransport() {
    #expect(LinkPreviewTransport.live.delegate === LinkPreviewTransport.delegate)
  }
}

@MainActor
struct SiteIconStoreTests {
  private func store(result: SiteIconResult, loads: Box<[String]>) -> LinkPreviewStore {
    LinkPreviewStore(client: LinkPreviewClient(
      cachedIcon: { _ in nil },
      loadIcon: { domain in
        loads.withLock { $0.append(domain) }
        try? await Task.sleep(for: .milliseconds(20))
        return result
      }
    ))
  }

  private let blog = LinkPreviewTarget(URL(string: "https://blog.example.com/posts/1")!)!
  private let docs = LinkPreviewTarget(URL(string: "https://docs.example.com/guide")!)!

  @Test func anArrivingIconReloadsEveryRowShowingItsDomain() async throws {
    let icon = try #require(SiteIcon(data: IconFixture.png(side: 64)))
    let loads = Box<[String]>([])
    let store = store(result: .icon(icon), loads: loads)
    var reloaded: [[String]] = []
    store.onArrival = { reloaded.append($0) }
    #expect(store.preview(for: blog).icon == nil, "The globe until it arrives")
    store.appeared(blog, row: "reply-end-b")
    store.appeared(docs, row: "reply-end-a")
    store.appeared(blog, row: "reply-end-a")
    #expect(await eventually { !reloaded.isEmpty })
    #expect(loads.withLock { $0 } == ["example.com"], "One request for the domain")
    #expect(reloaded == [["reply-end-a", "reply-end-b"]])
    #expect(store.revision(of: "reply-end-a") == 1)
    #expect(store.preview(for: blog).icon == icon)
    #expect(store.preview(for: docs).icon == icon)
    #expect(store.preview(for: blog).display == .plain)
    store.appeared(blog, row: "reply-end-c")
    try await Task.sleep(for: .milliseconds(40))
    #expect(loads.withLock { $0 }.count == 1)
  }

  @Test func aMissingIconLeavesTheGlobeWithoutAReload() async throws {
    let loads = Box<[String]>([])
    let store = store(result: .missing, loads: loads)
    var arrivals = 0
    store.onArrival = { _ in arrivals += 1 }
    store.appeared(blog, row: "reply-end-a")
    #expect(await eventually { loads.withLock(\.count) == 1 })
    try await Task.sleep(for: .milliseconds(60))
    store.appeared(blog, row: "reply-end-b")
    #expect(arrivals == 0)
    #expect(store.preview(for: blog).icon == nil)
    #expect(loads.withLock(\.count) == 1, "Remembered for the session")
  }

  @Test func postsAndPrivateLinksAskForNoIcon() async throws {
    let loads = Box<[String]>([])
    let store = store(result: .missing, loads: loads)
    store.appeared(.xPost(handle: "example_dev", id: "1844"), row: "reply-end-a")
    store.appeared(.web(URL(string: "http://localhost:5173/secret")!), row: "reply-end-a")
    store.appeared(.web(URL(string: "https://example.com/?token=abc")!), row: "reply-end-a")
    try await Task.sleep(for: .milliseconds(60))
    #expect(loads.withLock { $0 }.isEmpty)
  }

  @Test func aSuppliedIconWins() async throws {
    let loads = Box<[String]>([])
    let store = store(result: .missing, loads: loads)
    let supplied = try #require(SiteIcon(data: IconFixture.png(side: 48)))
    let url = URL(string: "https://blog.example.com/posts/1")!
    store.supply(
      LinkPreviewMetadata(kind: .page, title: "Scroll physics", site: "Example Blog", icon: "data:image/png;base64,\(supplied.png.base64EncodedString())"),
      for: url
    )
    store.appeared(blog, row: "reply-end-a")
    try await Task.sleep(for: .milliseconds(60))
    #expect(loads.withLock { $0 }.isEmpty, "The icon service isn't asked")
    #expect(store.preview(for: blog).icon == supplied)
  }

  @Test func inlineLinksAskOnceByRegistrableDomainAndPrivateOnesNever() async throws {
    let icon = try #require(SiteIcon(data: IconFixture.png(side: 64)))
    let loads = Box<[String]>([])
    let store = store(result: .icon(icon), loads: loads)
    var reloaded: [[String]] = []
    store.onArrival = { reloaded.append($0) }
    let device = URL(string: "https://vercel.com/oauth/device?user_code=SPTL-FFCD")!
    #expect(store.inlineIcon(for: device) == nil, "The globe until it arrives")
    store.inlineLinksAppeared([
      device,
      URL(string: "https://docs.vercel.com/cli")!,
      URL(string: "http://devbox.tail1234.ts.net:3000/preview")!,
      URL(string: "http://localhost:5173/")!,
      URL(string: "https://example.com/?token=abc")!,
    ], row: "reply")
    #expect(await eventually { !reloaded.isEmpty })
    #expect(loads.withLock { $0 } == ["vercel.com"], "Only the registrable domain, once; never a private or credentialed link")
    #expect(reloaded == [["reply"]])
    #expect(store.inlineIcon(for: device) == icon)
    #expect(store.inlineIcon(for: URL(string: "http://devbox.tail1234.ts.net:3000/preview")!) == nil)
  }

  @Test func aCachedIconDrawsAtOnce() throws {
    let icon = try #require(SiteIcon(data: IconFixture.png(side: 64)))
    let store = LinkPreviewStore(client: LinkPreviewClient(cachedIcon: { $0 == "example.com" ? .icon(icon) : nil }))
    #expect(store.preview(for: blog).icon == icon)
    #expect(store.preview(for: LinkPreviewTarget(URL(string: "https://exe.dev/")!)!).icon == nil)
  }
}
