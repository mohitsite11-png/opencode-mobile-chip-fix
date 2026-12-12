import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

struct LowDataModeTests {
  @Test
  func networkPathSnapshotPreservesConstrainedAndExpensiveFlags() {
    let normal = NetworkPathMonitor.Snapshot(isSatisfied: true, primaryInterface: "wifi en0")
    #expect(!normal.isConstrained)
    #expect(!normal.isExpensive)
    #expect(!NetworkPathMonitor.shouldDeferLargePrefetch(snapshot: normal, isLowPowerModeEnabled: false))
    #expect(!NetworkPathMonitor.shouldDeferLargePrefetch(snapshot: normal, isLowPowerModeEnabled: true))

    let constrainedWiFi = NetworkPathMonitor.Snapshot(
      isSatisfied: true,
      primaryInterface: "wifi en0",
      isExpensive: false,
      isConstrained: true
    )
    #expect(constrainedWiFi.isConstrained)
    #expect(!constrainedWiFi.isExpensive)
    #expect(NetworkPathMonitor.shouldDeferLargePrefetch(snapshot: constrainedWiFi, isLowPowerModeEnabled: false))

    let cellular = NetworkPathMonitor.Snapshot(
      isSatisfied: true,
      primaryInterface: "cellular pdp_ip0",
      isExpensive: true,
      isConstrained: false
    )
    #expect(cellular.isExpensive)
    #expect(!cellular.isConstrained)
    #expect(!NetworkPathMonitor.shouldDeferLargePrefetch(snapshot: cellular, isLowPowerModeEnabled: false))
    #expect(NetworkPathMonitor.shouldDeferLargePrefetch(snapshot: cellular, isLowPowerModeEnabled: true))
  }

  @Test
  func constrainedNetworkRefusalIsNeverRetryableTransportFailure() {
    let offline = URLError(.notConnectedToInternet)
    #expect(TransportFailure(offline) == .notSent)

    let constrainedNSError = NSError(
      domain: NSURLErrorDomain,
      code: URLError.notConnectedToInternet.rawValue,
      userInfo: [
        NSURLErrorNetworkUnavailableReasonKey: URLError.NetworkUnavailableReason.constrained.rawValue,
      ]
    )
    let constrainedURLError = URLError(_nsError: constrainedNSError)
    #expect(constrainedURLError.networkUnavailableReason == .constrained)
    #expect(TransportFailure.isConstrainedNetworkRefusal(constrainedURLError))
    #expect(TransportFailure.isConstrainedNetworkRefusal(constrainedNSError))
    #expect(TransportFailure(constrainedURLError) == nil)
    #expect(TransportFailure(constrainedNSError as any Error) == nil)

    let wrappedCFNetwork = NSError(
      domain: "kCFErrorDomainCFNetwork",
      code: URLError.notConnectedToInternet.rawValue,
      userInfo: [
        NSUnderlyingErrorKey: constrainedNSError,
      ]
    )
    #expect(TransportFailure.isConstrainedNetworkRefusal(wrappedCFNetwork))
    #expect(TransportFailure(wrappedCFNetwork as any Error) == nil)

    let clientError = OpenCodeClientError(
      message: OpenCodeClientError.unreachableMessage,
      transport: TransportFailure(constrainedURLError)
    )
    #expect(clientError.retryVerdict(.idempotent) == .permanent)
  }

  @Test
  func linkPreviewsAndSiteIconsDisallowConstrainedNetworkAccessAndDeferWhenConstrained() async throws {
    let oEmbedReq = XOEmbed.request(handle: "example_dev", id: "1844")
    #expect(oEmbedReq.allowsConstrainedNetworkAccess == false)

    let githubReq = try #require(RichLinkSource(URL(string: "https://github.com/acme/widget/pull/42")!)?.request)
    #expect(githubReq.allowsConstrainedNetworkAccess == false)

    let iconReq = try #require(SiteIconService.request(domain: "example.com"))
    #expect(iconReq.allowsConstrainedNetworkAccess == false)

    let constrained = LockIsolated(true)
    let deferArtwork = LockIsolated(false)
    let requests = LockIsolated<[URL]>([])

    let loader = LinkPreviewLoader(
      fetch: { request in
        requests.withValue { $0.append(request.url!) }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        if request.url?.host() == "i.ytimg.com" {
          return (LinkPreviewFixtures.videoPoster, response)
        }
        let body = Data(#"{"title":"Demo Video","author_name":"Kit"}"#.utf8)
        return (body, response)
      },
      directory: nil,
      isConstrained: { constrained.value },
      shouldDeferArtwork: { deferArtwork.value }
    )

    let video = try #require(LinkPreviewTarget(URL(string: "https://www.youtube.com/watch?v=aBcD3fGh1jK")!))
    // While constrained, network fetch is skipped completely and returns .deferred.
    #expect(await loader.load(video) == .deferred)
    #expect(requests.value.isEmpty)

    // Unconstrained but expensive + Low Power Mode: metadata loads, 2 MB poster artwork is skipped.
    constrained.setValue(false)
    deferArtwork.setValue(true)
    let metadataOnly = await loader.load(video)
    guard case let .loaded(meta) = metadataOnly else {
      Issue.record("Expected loaded video metadata")
      return
    }
    #expect(meta.title == "Demo Video")
    #expect(meta.image == nil)
    #expect(requests.value.count == 1)

    // SiteIconLoader also defers while constrained without touching the network.
    let iconCalls = LockIsolated(0)
    let iconLoader = SiteIconLoader(
      fetch: { request in
        iconCalls.withValue { $0 += 1 }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (LinkPreviewFixtures.iconPNG(side: 64, letter: "E"), response)
      },
      directory: nil,
      isConstrained: { true }
    )
    #expect(await iconLoader.load("example.com") == .deferred)
    #expect(iconCalls.value == 0)
  }

  @MainActor
  @Test
  func linkPreviewStoreDoesNotPermanentlyCacheDeferredIconsAndRetriesWhenPathBecomesUnconstrained() async throws {
    let constrained = LockIsolated(true)
    let previewCalls = LockIsolated(0)
    let iconCalls = LockIsolated(0)
    let sampleIcon = try #require(SiteIcon(data: LinkPreviewFixtures.iconPNG(side: 64, letter: "E")))
    let sampleMeta = LinkPreviewMetadata(kind: .post, title: "Example Dev", handle: "example_dev", text: "Hello", site: "X")

    let (pathStream, pathContinuation) = AsyncStream<NetworkPathMonitor.Snapshot>.makeStream()
    defer { pathContinuation.finish() }

    let client = LinkPreviewClient(
      cached: { _ in nil },
      stale: { _ in nil },
      load: { _ in
        previewCalls.withValue { $0 += 1 }
        return constrained.value ? .deferred : .loaded(sampleMeta)
      },
      cachedIcon: { _ in nil },
      loadIcon: { _ in
        iconCalls.withValue { $0 += 1 }
        return constrained.value ? .deferred : .icon(sampleIcon)
      }
    )

    let store = LinkPreviewStore(client: client, pathUpdates: { pathStream })
    var arrivedRows: [[String]] = []
    store.onArrival = { arrivedRows.append($0) }

    let post = try #require(LinkPreviewTarget(URL(string: "https://x.com/example_dev/status/1")!))
    let web = try #require(LinkPreviewTarget(URL(string: "https://example.com/docs")!))

    pathContinuation.yield(.init(isSatisfied: true, primaryInterface: "wifi en0", isExpensive: false, isConstrained: true))
    store.appeared(post, row: "row-post")
    store.appeared(web, row: "row-web")

    for _ in 0..<50 where previewCalls.value < 1 || iconCalls.value < 1 {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(previewCalls.value == 1)
    #expect(iconCalls.value == 1)
    #expect(store.preview(for: web).icon == nil, "Deferred icon is not cached as an icon")

    // When the path transitions to unconstrained, both deferred preview and icon retry and reload their rows.
    constrained.setValue(false)
    pathContinuation.yield(.init(isSatisfied: true, primaryInterface: "wifi en0", isExpensive: false, isConstrained: false))

    for _ in 0..<100 where store.preview(for: web).icon == nil || store.preview(for: post).display == .pending {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(previewCalls.value == 2)
    #expect(iconCalls.value == 2)
    #expect(store.preview(for: web).icon == sampleIcon)
    #expect(store.preview(for: post).display == .post(author: "Example Dev", handle: "example_dev", text: "Hello"))
    #expect(arrivedRows.flatMap { $0 }.contains("row-web"))
    #expect(arrivedRows.flatMap { $0 }.contains("row-post"))
  }

  @MainActor
  @Test
  func agentImagePreviewsDeferInLowDataModeRecoverWhenUnconstrainedAndKeepRefusedRechecksUnconfirmed() async throws {
    let constrained = LockIsolated(true)
    let loadRequests = LockIsolated<[URLRequest]>([])
    let probeRequests = LockIsolated<[URLRequest]>([])
    let redPNG = AgentImagePreviewReadTests.red
    let bluePNG = AgentImagePreviewReadTests.blue

    let (pathStream, pathContinuation) = AsyncStream<NetworkPathMonitor.Snapshot>.makeStream()
    defer { pathContinuation.finish() }

    let previews = AgentImagePreviews(
      sizes: .inMemory,
      loader: { request, _, _ in
        loadRequests.withValue { $0.append(request) }
        if !request.allowsConstrainedNetworkAccess && constrained.value {
          throw AgentImageDownload.Failure.constrained
        }
        return .file(redPNG, .init(entityTag: "\"v1\""))
      },
      decoder: { UIImage(data: $0) },
      sleep: { _ in },
      prober: { request, _ in
        probeRequests.withValue { $0.append(request) }
        return .size(CGSize(width: 40, height: 30), entityTag: "\"v1\"")
      },
      shouldDeferPrefetch: { constrained.value },
      pathUpdates: { pathStream }
    )

    let key = AgentImagePreviews.Key(server: "s", path: "/game/hero.png")
    let sighting = AgentImageSighting(key: key, occurrence: "reply-1")
    let request = URLRequest(url: URL(string: "http://lab/api/fs/read/hero.png")!)

    // 1. Accessibility value distinguishes Low Data Mode deferral inside the project from outside-the-project files.
    #expect(AgentImagePlan.outsideAccessibilityValue(for: AgentFileReference(path: "hero.png"), in: "/game") == "Deferred for Low Data Mode")
    #expect(AgentImagePlan.outsideAccessibilityValue(for: AgentFileReference(path: "/etc/hosts.png"), in: "/game") == "Outside the project")

    // 2. In Low Data Mode, un-allowed images in the session folder are deferred to Tap to load (.outside).
    #expect(previews.isDeferredByNetwork(key))
    let deferredPlan = AgentImagePlan.make(
      files: [AgentFileReference(path: "hero.png")],
      directory: "/game",
      phase: { _, _ in previews.entry(key).phase },
      allowed: { previews.isAllowed(key) && $0.absolutePath == key.path },
      deferred: { _ in previews.isDeferredByNetwork(key) }
    )
    #expect(deferredPlan.outside.map(\.path) == ["hero.png"])
    #expect(deferredPlan.previews.isEmpty)

    // Probe and show both defer without hitting the network.
    previews.probe(key, request: request)
    previews.show(sighting, request: request)
    try await Task.sleep(for: .milliseconds(20))
    #expect(probeRequests.value.isEmpty)
    #expect(loadRequests.value.isEmpty)

    // 3. When the path becomes unconstrained while visible, the deferred image automatically probes and loads.
    constrained.setValue(false)
    pathContinuation.yield(.init(isSatisfied: true, primaryInterface: "wifi en0", isExpensive: false, isConstrained: false))
    for _ in 0..<100 where previews.entry(key).phase != .loaded {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(previews.entry(key).phase == .loaded)
    #expect(!previews.isDeferredByNetwork(key))
    #expect(previews.isFresh(sighting))

    // 4. A revalidation (second reply naming the same file) refused under Low Data Mode must NOT mark the new sighting fresh.
    let recheckPreviews = AgentImagePreviews(
      sizes: .inMemory,
      loader: { req, validators, _ in
        loadRequests.withValue { $0.append(req) }
        if validators != nil && !req.allowsConstrainedNetworkAccess {
          throw AgentImageDownload.Failure.constrained
        }
        return .file(bluePNG, .init(entityTag: "\"v1\""))
      },
      decoder: { UIImage(data: $0) },
      sleep: { _ in },
      shouldDeferPrefetch: { false }
    )
    loadRequests.withValue { $0.removeAll() }
    let firstSighting = AgentImageSighting(key: key, occurrence: "reply-a")
    let secondSighting = AgentImageSighting(key: key, occurrence: "reply-b")
    recheckPreviews.show(firstSighting, request: request)
    for _ in 0..<100 where recheckPreviews.entry(key).phase != .loaded {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(recheckPreviews.isFresh(firstSighting))

    recheckPreviews.show(secondSighting, request: request)
    for _ in 0..<100 where loadRequests.value.count < 2 || recheckPreviews.activeReads > 0 {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(recheckPreviews.entry(key).phase == .loaded)
    #expect(!recheckPreviews.entry(key).rechecking)
    #expect(!recheckPreviews.isFresh(secondSighting), "Refused revalidation must remain unconfirmed so tapping fetches the current file")
  }
}
