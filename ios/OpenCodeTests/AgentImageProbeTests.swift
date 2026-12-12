import Foundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import OpenCode

/// Shapes first: a header probe as soon as a reply names an image.
@MainActor
struct AgentImageProbeTests {
  final class Prober: @unchecked Sendable {
    struct Call {
      var request: URLRequest
      var entityTag: String?
      var continuation: CheckedContinuation<AgentImageProbeResult, any Error>
    }
    private let lock = NSLock()
    private var pending: [Call] = []
    private(set) var count = 0

    func probe(_ request: URLRequest, _ tag: String?) async throws -> AgentImageProbeResult {
      try await withCheckedThrowingContinuation { continuation in
        lock.withLock {
          count += 1
          pending.append(Call(request: request, entityTag: tag, continuation: continuation))
        }
      }
    }

    func take() -> Call? { lock.withLock { pending.isEmpty ? nil : pending.removeFirst() } }
  }

  let prober = Prober()
  let gate = AgentImagePreviewReadTests.Gate()
  let sizes = AgentImageSizeCache.inMemory
  let previews: AgentImagePreviews
  let key = AgentImagePreviews.Key(server: "s", path: "/game/render.png")
  let request = URLRequest(url: URL(string: "http://lab/api/fs/read/render.png")!)

  init() {
    let prober = prober, gate = gate
    previews = AgentImagePreviews(
      sizes: sizes,
      loader: { _, _, _ in try await Task.sleep(for: .seconds(60)); throw CancellationError() },
      decoder: { UIImage(data: $0) },
      sleep: { _ in await gate.wait() },
      prober: { try await prober.probe($0, $1) }
    )
  }

  @Test func theProbesShapeArrivesBeforeAnyPixels() async throws {
    var revised = 0
    previews.onLayoutChange = { _ in revised += 1 }
    previews.probe(key, request: request)
    await settle { prober.count == 1 }
    #expect(previews.entry(key).size == nil, "held: no shape yet")
    try #require(prober.take()).continuation.resume(returning: .size(CGSize(width: 640, height: 360), entityTag: "\"v1\""))
    await settle { previews.entry(key).size != nil }
    #expect(previews.entry(key).size == CGSize(width: 640, height: 360))
    #expect(previews.entry(key).phase == .waiting, "pixels are read separately")
    #expect(!previews.entry(key).overdue)
    #expect(revised == 1, "one layout change: the image enters")
    #expect(sizes.size(for: key) == CGSize(width: 640, height: 360))
    #expect(sizes.entityTag(for: key) == "\"v1\"")
  }

  @Test func eachImageIsProbedOncePerRun() async {
    previews.probe(key, request: request)
    previews.probe(key, request: request)
    await settle { prober.count == 1 }
    await settle()
    #expect(prober.count == 1)
  }

  @Test func aSilentServerGetsAPlaceholderAfterTheDeadline() async throws {
    var revised = 0
    previews.onLayoutChange = { _ in revised += 1 }
    previews.probe(key, request: request)
    await settle { prober.count == 1 }
    #expect(!previews.entry(key).overdue)
    await gate.open()
    await settle { previews.entry(key).overdue }
    #expect(previews.entry(key).overdue, "a placeholder stands in")
    #expect(revised == 1)
    // The shape lands late: one more change, the placeholder takes it.
    try #require(prober.take()).continuation.resume(returning: .size(CGSize(width: 300, height: 600), entityTag: nil))
    await settle { previews.entry(key).size != nil }
    #expect(previews.entry(key).size == CGSize(width: 300, height: 600))
    #expect(revised == 2)
  }

  @Test func aShapeInTimeNeverShowsAPlaceholder() async throws {
    previews.probe(key, request: request)
    await settle { prober.count == 1 }
    try #require(prober.take()).continuation.resume(returning: .size(CGSize(width: 4, height: 3), entityTag: nil))
    await settle { previews.entry(key).size != nil }
    await gate.open()
    await settle()
    #expect(!previews.entry(key).overdue)
  }

  @Test func aMissingFileIsNotFoundFromItsProbe() async throws {
    previews.probe(key, request: request)
    await settle { prober.count == 1 }
    try #require(prober.take()).continuation.resume(returning: .notFound)
    await settle { previews.entry(key).phase == .missing }
    #expect(previews.entry(key).phase == .missing)
  }

  @Test func aRememberedShapeIsRevalidatedByItsETag() async throws {
    sizes.store(CGSize(width: 640, height: 360), for: key)
    sizes.store(entityTag: "\"v1\"", for: key)
    previews.probe(key, request: request)
    await settle { prober.count == 1 }
    let call = try #require(prober.take())
    #expect(call.entityTag == "\"v1\"")
    #expect(previews.entry(key).size == CGSize(width: 640, height: 360), "shown at once at its remembered shape")
    // The file changed shape since: the new one replaces it.
    call.continuation.resume(returning: .size(CGSize(width: 360, height: 640), entityTag: "\"v2\""))
    await settle { previews.entry(key).size?.width == 360 }
    #expect(previews.entry(key).size == CGSize(width: 360, height: 640))
    #expect(sizes.entityTag(for: key) == "\"v2\"")
  }

  private func makeProbeHarness(
    sizes: AgentImageSizeCache = .inMemory,
    gate: AgentImagePreviewReadTests.Gate? = nil
  ) -> (loader: AgentImagePreviewReadTests.Loader, prober: Prober, previews: AgentImagePreviews) {
    let loader = AgentImagePreviewReadTests.Loader(), prober = Prober()
    let previews = AgentImagePreviewReadTests.makePreviews(
      sizes: sizes,
      loader: loader,
      sleep: { _ in
        if let gate { await gate.wait() } else { try await Task.sleep(for: .seconds(60)) }
      },
      prober: { try await prober.probe($0, $1) }
    )
    return (loader, prober, previews)
  }

  @Test func aLateProbeNeverOverridesANewerRead() async throws {
    let sizes = AgentImageSizeCache.inMemory
    let (loader, prober, previews) = makeProbeHarness(sizes: sizes)
    let sighting = AgentImageSighting(key: key, occurrence: "reply-1")
    previews.probe(key, request: request)
    previews.show(sighting, request: request)
    await settle { prober.count == 1 && loader.count == 1 }
    // The file was overwritten: the read's header (version B) arrives first.
    let read = try #require(loader.take("render.png"))
    read.onSize(CGSize(width: 30, height: 40))
    await settle { previews.entry(key).size != nil }
    // The probe that started earlier answers with version A, then a 404.
    try #require(prober.take()).continuation.resume(returning: .size(CGSize(width: 40, height: 30), entityTag: "\"a\""))
    await settle()
    #expect(previews.entry(key).size == CGSize(width: 30, height: 40), "the newer read's shape stays")
    #expect(sizes.entityTag(for: key) == nil, "no old validator paired with the new shape")
    read.continuation.resume(returning: .file(AgentImagePreviewReadTests.blue, .init(entityTag: "\"b\"")))
    await settle { previews.entry(key).phase == .loaded }
    #expect(sizes.size(for: key) == CGSize(width: 30, height: 40))
    #expect(sizes.entityTag(for: key) == "\"b\"")
  }

  @Test func aProbe404AfterANewerReadIsIgnored() async throws {
    let (loader, prober, previews) = makeProbeHarness()
    previews.probe(key, request: request)
    previews.show(AgentImageSighting(key: key, occurrence: "reply-1"), request: request)
    await settle { prober.count == 1 && loader.count == 1 }
    try #require(loader.take("render.png")).onSize(CGSize(width: 30, height: 40))
    await settle { previews.entry(key).size != nil }
    try #require(prober.take()).continuation.resume(returning: .notFound)
    await settle()
    #expect(previews.entry(key).phase == .loading, "the file the read is getting exists")
  }

  @Test func aNewerReadsHeaderOverridesAProbes404() async throws {
    let (loader, prober, previews) = makeProbeHarness()
    previews.probe(key, request: request)
    previews.show(AgentImageSighting(key: key, occurrence: "reply-1"), request: request)
    await settle { prober.count == 1 && loader.count == 1 }
    // The probe found nothing; the file appears, and the read's header says so.
    try #require(prober.take()).continuation.resume(returning: .notFound)
    await settle { previews.entry(key).phase == .missing }
    let read = try #require(loader.take("render.png"))
    read.onSize(CGSize(width: 30, height: 40))
    await settle { previews.entry(key).phase != .missing }
    #expect(previews.entry(key).phase == .loading)
    #expect(previews.entry(key).size == CGSize(width: 30, height: 40))
    read.continuation.resume(returning: .file(AgentImagePreviewReadTests.blue, .init()))
    await settle { previews.entry(key).phase == .loaded }
    #expect(previews.entry(key).phase == .loaded)
  }

  @Test func anImageHeldAgainGetsANewDeadline() async throws {
    let gate = AgentImagePreviewReadTests.Gate()
    let (loader, prober, previews) = makeProbeHarness(gate: gate)
    let sighting = AgentImageSighting(key: key, occurrence: "reply-1")
    previews.probe(key, request: request)
    previews.show(sighting, request: request)
    await settle { prober.count == 1 && loader.count == 1 }
    try #require(prober.take()).continuation.resume(returning: .unknown)
    // The deadline passes, and every read fails: a card, still overdue.
    await gate.open()
    await settle { previews.entry(key).overdue }
    for _ in 0..<4 {
      await settle { loader.waiting.count == 1 }
      loader.take("render.png")?.continuation.resume(throwing: AgentImageDownload.Failure.failed)
      await settle()
    }
    #expect(previews.entry(key).phase == .unavailable)
    #expect(previews.entry(key).overdue, "the placeholder's deadline isn't forgotten")
    #expect(!AgentImagePreviews.isHeld(previews.entry(key)))
    // A later reply names it; its read fails on the way again: never held.
    previews.hide(sighting)
    previews.show(AgentImageSighting(key: key, occurrence: "reply-2"), request: request)
    await settle { loader.waiting.count == 1 }
    loader.take("render.png")?.continuation.resume(throwing: AgentImageDownload.Failure.failed)
    await settle()
    #expect(!AgentImagePreviews.isHeld(previews.entry(key)), "a placeholder stands in, not nothing")
  }

  @Test func aProbeAsksForTheFirstBytesOnly() async throws {
    // The live probe's request, built but never sent.
    var request = request
    request.setValue("bytes=0-\(AgentImageProbe.bytes - 1)", forHTTPHeaderField: "Range")
    #expect(request.value(forHTTPHeaderField: "Range") == "bytes=0-131071")
    #expect(AgentImageProbe.session.configuration.urlCache == nil)
    #expect(AgentImageProbe.session !== AgentImageDownload.session, "never waits behind pixel reads")
  }
}
