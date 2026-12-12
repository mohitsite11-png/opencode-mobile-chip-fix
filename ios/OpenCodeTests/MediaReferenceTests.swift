import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct MediaReferenceTests {
  nonisolated private static let hashA = String(repeating: "a1", count: 32)
  nonisolated private static let hashB = String(repeating: "b2", count: 32)

  private static func samplePNGData(color: UIColor = .systemBlue) -> Data {
    let image = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 8)).image { context in
      color.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 12, height: 8))
    }
    return image.pngData() ?? Data([0x89, 0x50, 0x4E, 0x47])
  }

  @Test
  func capabilityHeaderIsAlwaysSent() async throws {
    let fixture = WireFixture { _ in
      .json(status: 200, body: #"{"data":[]}"#)
    }
    defer { fixture.close() }

    _ = try await OpenCodeClient.liveValue.transcript(fixture.server, "ses_1", 30)

    let requests = fixture.requests
    #expect(requests.count == 1)
    #expect(requests[0].headers["X-OpenCode-Capabilities"] == "experimental-media-uri")
  }

  @Test
  func decodesInlineAndMediaReferenceShapesInMessagesAndToolItems() throws {
    let inlinePNG = Self.samplePNGData()
    let inlineBase64 = inlinePNG.base64EncodedString()
    let payload = Data(
      """
      {
        "data": [
          {
            "id": "msg_assistant",
            "type": "assistant",
            "content": [
              {
                "id": "item_tool",
                "type": "tool",
                "name": "screenshot",
                "state": {
                  "status": "completed",
                  "content": [
                    {
                      "type": "file",
                      "mime": "image/png",
                      "uri": "data:image/png;base64,\(inlineBase64)"
                    },
                    {
                      "type": "file",
                      "mime": "image/png",
                      "name": "render.png",
                      "uri": "media:\(Self.hashA)",
                      "bytes": 2048,
                      "width": 400,
                      "height": 300
                    }
                  ]
                }
              }
            ]
          },
          {
            "id": "msg_user",
            "type": "user",
            "text": "Compare these",
            "files": [
              {
                "data": "\(inlineBase64)",
                "mime": "image/png",
                "name": "inline.png",
                "bytes": \(inlinePNG.count),
                "width": 12,
                "height": 8,
                "source": { "type": "inline" }
              },
              {
                "uri": "media:\(Self.hashA)",
                "mime": "image/png",
                "name": "diagram.png",
                "bytes": 4096,
                "width": 800,
                "height": 600,
                "source": { "type": "inline", "uri": "media:\(Self.hashA)" }
              },
              {
                "uri": "media:\(Self.hashB)",
                "mime": "application/pdf",
                "name": "spec.pdf",
                "bytes": 12345,
                "source": { "type": "inline", "uri": "media:\(Self.hashB)" }
              }
            ]
          }
        ]
      }
      """.utf8
    )

    let items = try OpenCodeClient.decodeTranscript(payload)
    let userImages = try #require(
      items.compactMap { item -> [OpenCodeImageAttachment]? in
        if case let .userImages(_, images) = item { return images }
        return nil
      }.first
    )
    #expect(userImages.count == 2)
    #expect(userImages[0].data == inlinePNG)
    #expect(userImages[0].mediaHash == nil)
    #expect(userImages[0].name == "inline.png")
    #expect(userImages[1].data.isEmpty)
    #expect(userImages[1].mediaHash == Self.hashA)
    #expect(userImages[1].name == "diagram.png")
    #expect(userImages[1].mime == "image/png")
    #expect(userImages[1].byteCount == 4096)
    #expect(userImages[1].pixelWidth == 800)
    #expect(userImages[1].pixelHeight == 600)
    #expect(userImages[1].aspectRatio == CGFloat(800.0 / 600.0))

    let userFiles = try #require(
      items.compactMap { item -> [OpenCodeTranscriptFile]? in
        if case let .userFiles(_, files) = item { return files }
        return nil
      }.first
    )
    #expect(userFiles.count == 1)
    #expect(userFiles[0].name == "spec.pdf")
    #expect(userFiles[0].mediaHash == Self.hashB)
    #expect(userFiles[0].byteCount == 12345)
    #expect(!userFiles[0].isUnavailable)

    let toolImages = try #require(
      items.compactMap { item -> [OpenCodeImageAttachment]? in
        if case let .tool(_, call) = item { return call.images }
        return nil
      }.first
    )
    #expect(toolImages.count == 2)
    #expect(toolImages[0].data == inlinePNG)
    #expect(toolImages[0].mediaHash == nil)
    #expect(toolImages[1].mediaHash == Self.hashA)
    #expect(toolImages[1].name == "render.png")
    #expect(toolImages[1].byteCount == 2048)
    #expect(toolImages[1].pixelWidth == 400)
    #expect(toolImages[1].pixelHeight == 300)
  }

  @Test
  func decodesUnavailablePlaceholders() async throws {
    let missingImageText = "[media unavailable: chart.png (image/png)]"
    let missingImagePlaceholder = Data(missingImageText.utf8).base64EncodedString()
    let missingPDFPlaceholder = Data("[media unavailable: report.pdf (application/pdf)]".utf8).base64EncodedString()

    let messagePayload = Data(
      """
      {
        "data": [
          {
            "id": "msg_tool_missing",
            "type": "assistant",
            "content": [
              {
                "id": "tool_1",
                "type": "tool",
                "name": "screenshot",
                "state": {
                  "status": "completed",
                  "content": [
                    {
                      "type": "text",
                      "text": "[media unavailable: image/png]"
                    }
                  ]
                }
              }
            ]
          },
          {
            "id": "msg_missing",
            "type": "user",
            "text": "Check the attachments",
            "files": [
              {
                "data": "\(missingImagePlaceholder)",
                "mime": "text/plain",
                "name": "chart.png",
                "source": { "type": "inline" }
              },
              {
                "data": "\(missingPDFPlaceholder)",
                "mime": "text/plain",
                "name": "report.pdf",
                "source": { "type": "inline" }
              }
            ]
          }
        ]
      }
      """.utf8
    )

    // Decodes placeholders into unavailable images and files.
    let items = try OpenCodeClient.decodeTranscript(messagePayload)
    let userImages = try #require(
      items.compactMap { item -> [OpenCodeImageAttachment]? in
        if case let .userImages(_, images) = item { return images }
        return nil
      }.first
    )
    #expect(userImages == [
      OpenCodeImageAttachment(
        id: "msg_missing-img-0",
        data: Data(),
        name: "chart.png",
        mime: "image/png",
        isUnavailable: true
      )
    ])

    let userFiles = try #require(
      items.compactMap { item -> [OpenCodeTranscriptFile]? in
        if case let .userFiles(_, files) = item { return files }
        return nil
      }.first
    )
    #expect(userFiles.count == 1)
    #expect(userFiles[0].name == "report.pdf")
    #expect(userFiles[0].mime == "application/pdf")
    #expect(userFiles[0].isUnavailable)
    #expect(userFiles[0].typeLabel == "Media unavailable")

    let toolImages = try #require(
      items.compactMap { item -> [OpenCodeImageAttachment]? in
        if case let .tool(_, call) = item { return call.images }
        return nil
      }.first
    )
    #expect(toolImages.count == 1)
    #expect(toolImages[0].isUnavailable)
    #expect(toolImages[0].mime == "image/png")

    let inboxFixture = WireFixture { _ in
      .json(
        status: 200,
        body: """
        {
          "data": [
            {
              "id": "in_1",
              "type": "user",
              "delivery": "queue",
              "payload": {
                "text": "Queued with media",
                "files": [
                  {
                    "uri": "media:\(Self.hashA)",
                    "mime": "image/jpeg",
                    "name": "photo.jpg",
                    "bytes": 1024,
                    "source": { "type": "inline", "uri": "media:\(Self.hashA)" }
                  },
                  {
                    "data": "\(missingImagePlaceholder)",
                    "mime": "text/plain",
                    "name": "chart.png",
                    "source": { "type": "inline" }
                  }
                ]
              }
            }
          ]
        }
        """
      )
    }
    defer { inboxFixture.close() }

    let inputs = try await try await OpenCodeClient.liveValue.pendingInputs(inboxFixture.server, "ses_1")
    #expect(inputs.count == 1)
    #expect(inputs[0].images.count == 2)
    #expect(inputs[0].images[0].mediaHash == Self.hashA)
    #expect(inputs[0].images[0].name == "photo.jpg")
    #expect(!inputs[0].images[0].isUnavailable)
    #expect(inputs[0].images[1].name == "chart.png")
    #expect(inputs[0].images[1].isUnavailable)
  }

  @Test
  func placeholderCheckSkipsInlineImagesAndLargePayloads() throws {
    typealias FilePayload = OpenCodeClient.FilePayload
    var largeImage = Self.samplePNGData()
    largeImage.append(Data(repeating: 0x7F, count: 16_384))
    let placeholderText = "[media unavailable: chart.png (image/png)]"
    let longText = "[media unavailable: " + String(repeating: "x", count: 8_000) + " (image/png)]"
    let files = try JSONDecoder().decode(
      [FilePayload].self,
      from: Data(
        """
        [
          { "data": "\(largeImage.base64EncodedString())", "mime": "image/png", "name": "big.png", "source": { "type": "inline" } },
          { "data": "\(Data(placeholderText.utf8).base64EncodedString())", "mime": "image/png", "name": "shot.png", "source": { "type": "inline" } },
          { "data": "\(Data(placeholderText.utf8).base64EncodedString())", "mime": "text/plain", "name": "chart.png", "source": { "type": "inline" } },
          { "data": "\(Data(longText.utf8).base64EncodedString())", "mime": "text/plain", "name": "notes.txt", "source": { "type": "inline" } }
        ]
        """.utf8
      )
    )

    // Image payloads and payloads over the cap are never decoded as placeholders.
    #expect(files[0].unavailablePlaceholder == nil)
    #expect(files[1].unavailablePlaceholder == nil)
    #expect(files[3].unavailablePlaceholder == nil)
    #expect(files[2].unavailablePlaceholder == .init(name: "chart.png", mime: "image/png"))

    // Old servers' inline images still decode, once, at their own bytes.
    let images = FilePayload.attachedImages(files, messageID: "msg")
    #expect(images.map(\.id) == ["msg-img-0", "msg-img-1", "msg-img-2"])
    #expect(images[0].data == largeImage)
    #expect(!images[0].isUnavailable)
    #expect(images[1].data == Data(placeholderText.utf8))
    #expect(images[2].isUnavailable)
    #expect(images[2].name == "chart.png")

    // A long paste that merely looks like a placeholder stays a Pasted Text card.
    let attached = FilePayload.attachedFiles(files, messageID: "msg")
    #expect(attached.count == 1)
    #expect(attached[0].id == "msg-file-inline-3")
    #expect(!attached[0].isUnavailable)
    #expect(attached[0].text == longText)
  }

  @Test
  func loaderKeepsCachedDataInMemoryOnlyAndScopes404PerServerInMemory() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appending(component: "media-ref-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let server1 = OpenCodeServer(url: "https://server-one.invalid", username: "user", password: "secret")
    let server2 = OpenCodeServer(url: "https://server-two.invalid", username: "user", password: "secret")
    let blobData = Self.samplePNGData()
    let calls = LockIsolated<[(serverURL: String, hash: String)]>([])

    let fetch: MediaReferenceLoader.Fetch = { server, hash throws(OpenCodeClientError) in
      calls.withValue { $0.append((server.url, hash)) }
      if hash == Self.hashB, server.url == server1.url {
        throw OpenCodeClientError(message: "The server returned HTTP 404.", statusCode: 404)
      }
      return .init(statusCode: 200, data: blobData)
    }

    // A private center: another test's memory warning would purge the memory tier mid-check.
    let center = NotificationCenter()
    let client = MediaReferenceClient.live(directory: tempDir, fetch: fetch, notificationCenter: center)

    // 1. Cold miss -> 200 fetch, stores in memory and disk
    let first = await client.load(server1, hash: Self.hashA)
    #expect(first == .loaded(blobData))
    #expect(calls.value.count == 1)
    #expect(client.cachedData(Self.hashA) == blobData)

    // 2. Warm memory hit -> no network request, shared across servers by hash
    let second = await client.load(server2, hash: Self.hashA)
    #expect(second == .loaded(blobData))
    #expect(calls.value.count == 1)

    // 3. Fresh loader backed by the same disk directory:
    //    `cachedData` is synchronous memory-only (returns nil before async load),
    //    and `await diskClient.load` reads disk off the main thread without network.
    let diskClient = MediaReferenceClient.live(directory: tempDir, fetch: fetch, notificationCenter: center)
    #expect(diskClient.cachedData(Self.hashA) == nil)
    let fromDisk = await diskClient.load(server1, hash: Self.hashA)
    #expect(fromDisk == .loaded(blobData))
    #expect(diskClient.cachedData(Self.hashA) == blobData)
    #expect(calls.value.count == 1)

    // 4. HTTP 404 on server1 -> cached in memory for server1 only, not server2 and not on disk
    let missingOnServer1 = await client.load(server1, hash: Self.hashB)
    #expect(missingOnServer1 == .unavailable)
    #expect(client.isUnavailable(server1, hash: Self.hashB))
    #expect(!client.isUnavailable(server2, hash: Self.hashB))
    #expect(calls.value.count == 2)

    // Repeat on server1 hits per-server in-memory 404 cache
    let missingAgainOnServer1 = await client.load(server1, hash: Self.hashB)
    #expect(missingAgainOnServer1 == .unavailable)
    #expect(calls.value.count == 2)

    // Fresh loader (simulating relaunch) does not retain 404 across launches
    let relaunchedClient = MediaReferenceClient.live(directory: tempDir, fetch: fetch, notificationCenter: center)
    #expect(!relaunchedClient.isUnavailable(server1, hash: Self.hashB))

    // Loading hashB from server2 succeeds and stores positive content-addressed bytes
    let loadedOnServer2 = await client.load(server2, hash: Self.hashB)
    #expect(loadedOnServer2 == .loaded(blobData))
    #expect(calls.value.count == 3)
    #expect(!client.isUnavailable(server1, hash: Self.hashB))
    #expect(client.cachedData(Self.hashB) == blobData)
  }

  @Test
  func memoryWarningPurgesTheMemoryTierAndKeepsDiskAnd404s() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appending(component: "media-ref-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let server = OpenCodeServer(url: "https://server-one.invalid", username: "user", password: "secret")
    let blobData = Self.samplePNGData()
    let calls = LockIsolated(0)
    let fetch: MediaReferenceLoader.Fetch = { _, hash throws(OpenCodeClientError) in
      calls.withValue { $0 += 1 }
      if hash == Self.hashB { throw OpenCodeClientError(message: "The server returned HTTP 404.", statusCode: 404) }
      return .init(statusCode: 200, data: blobData)
    }
    // A private center, so other tests' warnings never purge this loader mid-test.
    let center = NotificationCenter()
    let client = MediaReferenceClient.live(directory: tempDir, fetch: fetch, notificationCenter: center)

    #expect(await client.load(server, hash: Self.hashA) == .loaded(blobData))
    #expect(await client.load(server, hash: Self.hashB) == .unavailable)
    #expect(client.cachedData(Self.hashA) == blobData)
    #expect(calls.value == 2)

    center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    #expect(client.cachedData(Self.hashA) == nil)
    #expect(client.isUnavailable(server, hash: Self.hashB))

    // The disk tier answers without the network and refills memory.
    #expect(await client.load(server, hash: Self.hashA) == .loaded(blobData))
    #expect(client.cachedData(Self.hashA) == blobData)
    #expect(await client.load(server, hash: Self.hashB) == .unavailable)
    #expect(calls.value == 2)
  }

  private final class RevisionViewport: AgentImageViewport {
    let imageViewportView = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
    var imageViewportVisibleRect: CGRect { imageViewportView.bounds }
    var imageViewportIsSettling: Bool { false }
    var revisions = 0
    func imageContentRevised(in view: UIView) { revisions += 1 }
  }

  /// Polls the main actor until `condition` holds, for at most two seconds.
  private func eventually(_ condition: () -> Bool) async {
    for _ in 0..<200 where !condition() {
      try? await Task.sleep(for: .milliseconds(10))
    }
  }

  /// A fresh configuration each call, as a reconfigured cell gets: the
  /// captured `configuration` makes SwiftUI evaluate the mosaic again.
  private func mosaic(_ hash: String, server: OpenCodeServer) -> AnyView {
    let attachment = OpenCodeImageAttachment(id: "tool-\(hash.prefix(4))", mediaHash: hash, mime: "image/png")
    let configuration = UUID()
    return AnyView(
      ToolImageMosaic(images: [attachment]) { _ in _ = configuration }
        .environment(\.transcriptDragContext, TranscriptDragContext(server: server))
    )
  }

  private func mosaicHost(_ hash: String, server: OpenCodeServer, in parent: UIView) -> UIHostingController<AnyView> {
    let host = UIHostingController(rootView: mosaic(hash, server: server))
    host.view.frame = parent.bounds
    parent.addSubview(host.view)
    host.view.layoutIfNeeded()
    return host
  }

  private func mosaicHeight(_ host: UIHostingController<AnyView>) -> CGFloat {
    host.view.layoutIfNeeded()
    return host.sizeThatFits(in: CGSize(width: 400, height: CGFloat.infinity)).height
  }

  @Test
  func toolMosaicTakesALoadedShapeRevisesItsRowAndKeepsItThroughAPurge() async throws {
    let wide = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 18)).image { context in
      UIColor.systemTeal.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 32, height: 18))
    }.pngData() ?? Data()
    let server = OpenCodeServer(url: "https://example.invalid", username: "user", password: "secret")
    let warm = LockIsolated<Set<String>>([])
    let loads = LockIsolated(0)
    let viewport = RevisionViewport()
    let window = UIWindow(frame: viewport.imageViewportView.frame)
    window.isHidden = false
    window.addSubview(viewport.imageViewportView)
    AgentImageVisibility.shared.register(viewport)
    defer {
      AgentImageVisibility.shared.unregister(viewport)
      window.isHidden = true
    }

    try await withDependencies {
      // Never retains decoded pixels: what's warm is only what `cachedData` holds.
      $0.transcriptImageCache = DecodedImageCache(byteLimit: 0)
      $0.mediaReferenceClient = MediaReferenceClient(
        cachedData: { warm.value.contains($0) ? wide : nil },
        isUnavailable: { _, _ in false },
        load: { _, hash in
          loads.withValue { $0 += 1 }
          warm.withValue { _ = $0.insert(hash) }
          return .loaded(wide)
        }
      )
    } operation: {
      // Cold, with no server dimensions: square, then its shape once loaded,
      // with the row marked revised first.
      let cold = mosaicHost(Self.hashA, server: server, in: viewport.imageViewportView)
      defer { cold.view.removeFromSuperview() }
      #expect(abs(mosaicHeight(cold) - 400) < 0.5)
      await eventually { abs(mosaicHeight(cold) - 225) < 0.5 }
      #expect(abs(mosaicHeight(cold) - 225) < 0.5)
      #expect(loads.value == 1)
      #expect(viewport.revisions == 1)

      // Warm on mount: no load and nothing revised.
      warm.withValue { _ = $0.insert(Self.hashB) }
      let shown = mosaicHost(Self.hashB, server: server, in: viewport.imageViewportView)
      defer { shown.view.removeFromSuperview() }
      #expect(abs(mosaicHeight(shown) - 225) < 0.5)
      try await Task.sleep(for: .milliseconds(100))
      #expect(loads.value == 1)

      // A memory warning empties the caches; the cell's next configuration
      // keeps the shape instead of going square. (The reload it starts isn't
      // awaited here: `loadKeyChangesWhenTheImageGoes` pins that it starts.)
      warm.setValue([])
      shown.rootView = mosaic(Self.hashB, server: server)
      #expect(abs(mosaicHeight(shown) - 225) < 0.5)
      #expect(viewport.revisions == 1)
    }
  }

  @Test
  func loadKeyChangesWhenTheImageGoes() {
    let server = OpenCodeServer(url: "https://example.invalid", username: "user", password: "secret")
    let shown = ToolImageMosaicTile.loadKey(server: server, hash: Self.hashA, attempt: 0, hasImage: true)
    let purged = ToolImageMosaicTile.loadKey(server: server, hash: Self.hashA, attempt: 0, hasImage: false)
    let retried = ToolImageMosaicTile.loadKey(server: server, hash: Self.hashA, attempt: 1, hasImage: false)
    #expect(shown != purged, "a purge under a warm tile starts its load again")
    #expect(purged != retried)
  }

  @Test
  func liveFetchUsesUncachedMediaSessionAndReloadIgnoringLocalCacheData() async throws {
    let mediaSession = OpenCodeTransport.liveValue.media
    #expect(mediaSession.configuration.urlCache == nil)
    #expect(mediaSession.configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)

    let fixture = WireFixture { request in
      if request.path.hasSuffix(Self.hashB) {
        return .status(404)
      }
      return .json(status: 200, body: "raw-bytes", headers: ["Cache-Control": "private, max-age=31536000, immutable"])
    }
    defer { fixture.close() }

    let response200 = try await try await MediaReferenceLoader.liveFetch(server: fixture.server, hash: Self.hashA)
    #expect(response200.statusCode == 200)
    #expect(response200.data == Data("raw-bytes".utf8))

    do {
      _ = try await MediaReferenceLoader.liveFetch(server: fixture.server, hash: Self.hashB)
      Issue.record("Expected HTTP 404 to throw OpenCodeClientError")
    } catch {
      #expect(error.statusCode == 404)
    }

    let requests = fixture.requests
    #expect(requests.count == 2)
    #expect(requests[0].route == "GET /api/experimental/media/\(Self.hashA)")
    #expect(requests[0].headers["X-OpenCode-Capabilities"] == "experimental-media-uri")
    #expect(requests[0].headers["If-None-Match"] == nil)
    #expect(requests[0].cachePolicy == .reloadIgnoringLocalCacheData)
    #expect(requests[1].route == "GET /api/experimental/media/\(Self.hashB)")
    #expect(requests[1].cachePolicy == .reloadIgnoringLocalCacheData)
  }

  @Test
  func retryStateClearsTransientFailureAndImageViewerRetriesFailedPage() async throws {
    var retryState = MediaAttachmentRetryState(failure: .failed, attempt: 0)
    #expect(retryState.isTransientFailure)
    retryState.retry()
    #expect(retryState.failure == nil)
    #expect(!retryState.isTransientFailure)
    #expect(retryState.attempt == 1)

    let pngData = Self.samplePNGData()
    let server = OpenCodeServer(url: "https://example.invalid", username: "user", password: "secret")
    let attachments = [
      OpenCodeImageAttachment(
        id: "img-1",
        data: Data(),
        mediaHash: Self.hashA,
        name: "diagram.png",
        mime: "image/png"
      ),
      OpenCodeImageAttachment(
        id: "img-2",
        data: Data(),
        mediaHash: Self.hashB,
        name: "missing.png",
        mime: "image/png"
      ),
    ]
    let preview = try #require(
      TranscriptImagePreview(
        attachments: attachments,
        selectedID: "img-1",
        label: "Attached image",
        server: server
      )
    )
    let decodedCache = DecodedImageCache()
    let shouldFailFirst = LockIsolated(true)

    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.transcriptImageCache = decodedCache
      $0.mediaReferenceClient = MediaReferenceClient(
        cachedData: { _ in nil },
        isUnavailable: { _, _ in false },
        load: { _, hash in
          if hash == Self.hashA {
            if shouldFailFirst.withValue({ let v = $0; $0 = false; return v }) {
              return .failed("Couldn’t load image")
            }
            return .loaded(pngData)
          }
          return .unavailable
        }
      )
    }

    await store.send(.task)
    await store.receive(\.mediaLoaded) {
      $0.preview.pages[0].loadFailed = true
    }

    let expectedImage = try #require(
      withDependencies {
        $0.transcriptImageCache = decodedCache
      } operation: {
        CachedImage.decoded(id: "img-1", data: pngData, mediaHash: Self.hashA)
      }
    )

    await store.send(.retryPageTapped("img-1")) {
      $0.preview.pages[0].loadFailed = false
    }
    await store.receive(\.mediaLoaded) {
      $0.preview.pages[0].image = expectedImage
      $0.preview.pages[0].loadFailed = false
    }

    await store.send(.pageSelected("img-2")) {
      $0.selectedID = "img-2"
    }
    await store.receive(\.mediaLoaded) {
      $0.preview.pages[1].isUnavailable = true
    }

    // Saving an unavailable page is a no-op.
    await store.send(.saveTapped)
  }

  @Test
  func restoringAndResendingMediaReferenceHydratesAsyncOnRevert() async throws {
    let pngData = Self.samplePNGData()
    let items: [OpenCodeTranscriptItem] = [
      .userImages(
        id: "msg_1-images",
        images: [
          OpenCodeImageAttachment(
            id: "msg_1-img-0",
            data: Data(),
            mediaHash: Self.hashA,
            name: "diagram.png",
            mime: "image/png",
            byteCount: Int64(pngData.count)
          )
        ]
      ),
      .userText(id: "msg_1", text: "Resend this", source: nil),
    ]

    let fixture = WireFixture { _ in
      .json(status: 202, body: #"{"admitted":true,"id":"msg_2"}"#)
    }
    defer { fixture.close() }

    let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "p", directory: "/project", updatedAt: .now)
    let sessionState = SessionFeature.State(server: fixture.server, session: session, cachedItems: items)

    let restored = try #require(
      withDependencies {
        $0.mediaReferenceClient = .testValue
      } operation: {
        sessionState.restoredPrompt(for: "msg_1", uuid: .incrementing)
      }
    )
    #expect(restored.text == "Resend this")
    #expect(restored.attachments.count == 1)
    #expect(restored.attachments[0].data.isEmpty)
    #expect(restored.attachments[0].mediaHash == Self.hashA)

    // `promptURI` and `sendPrompt` send `media:<hash>` without re-uploading.
    try await withDependencies {
      $0.mediaReferenceClient = .testValue
    } operation: {
      #expect(restored.attachments[0].promptURI == "media:\(Self.hashA)")
      try await OpenCodeClient.liveValue.sendPrompt(
        fixture.server,
        "ses_1",
        restored.text,
        restored.attachments,
        [],
        "msg_2",
        .steer
      )
    }

    let requests = fixture.requests
    #expect(requests.count == 1)
    #expect(requests[0].headers["X-OpenCode-Capabilities"] == "experimental-media-uri")
    let jsonOn = try requests[0].json()
    let filesOn = try #require(jsonOn["files"] as? [[String: String]])
    #expect(filesOn == [["name": "diagram.png", "uri": "media:\(Self.hashA)"]])

    // 3. `revertToHereTapped` checks only in-memory `cachedData` synchronously,
    //    then `stageRevert` loads the blob asynchronously off the main thread
    //    and publishes the hydrated attachment in `.messageReverted`.
    let revertStore = TestStore(initialState: sessionState) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.stageRevert = { _, _, _ in }
      $0.mediaReferenceClient = MediaReferenceClient(
        cachedData: { _ in nil },
        isUnavailable: { _, _ in false },
        load: { _, hash in
          hash == Self.hashA ? .loaded(pngData) : .unavailable
        }
      )
    }

    await revertStore.send(.revertToHereTapped("msg_1")) {
      $0.isUndoingLastMessage = true
    }
    await revertStore.receive(\.messageReverted) {
      $0.isUndoingLastMessage = false
      $0.setRevertMessageID("msg_1")
      $0.draft = "Resend this"
      $0.pendingAttachments = [
        OpenCodeOutgoingAttachment(
          id: UUID(0),
          data: pngData,
          mime: "image/png",
          name: "diagram.png",
          mediaHash: Self.hashA,
          byteCount: Int64(pngData.count)
        )
      ]
      $0.undoSnapshot = SessionFeature.State.UndoSnapshot(
        restoredDraft: "Resend this",
        priorDraft: "",
        attachmentIDs: [UUID(0)]
      )
      $0.composerFocusRequest = 1
    }
    await revertStore.receive(\.acceptedTranscriptUpdated)
  }
}
