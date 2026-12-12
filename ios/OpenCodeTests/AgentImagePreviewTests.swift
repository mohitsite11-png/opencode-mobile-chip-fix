import CryptoKit
import Foundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import OpenCode

/// Experimental → Image Previews: the shape read from an image's first
/// bytes, what each named file shows, and the lone image's cap.
struct AgentImagePreviewTests {
  fileprivate static func png(_ color: UIColor = .systemTeal, width: Int, height: Int) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { context in
      color.setFill()
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
  }

  private static func jpeg(width: Int, height: Int, orientation: Int) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
      UIColor.systemOrange.setFill()
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image.cgImage!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
    CGImageDestinationFinalize(destination)
    return data as Data
  }

  @Test func aPNGsShapeIsKnownFromItsFirstBytes() {
    let data = Self.png(width: 640, height: 360)
    #expect(AgentImageHeader.size(of: data.prefix(64)) == CGSize(width: 640, height: 360))
    #expect(AgentImageHeader.size(of: data.prefix(12)) == nil, "the header isn't there yet")
    #expect(AgentImageHeader.pngSize(data) == CGSize(width: 640, height: 360))
  }

  @Test func aJPEGsShapeTurnsWithItsOrientation() {
    let upright = Self.jpeg(width: 400, height: 300, orientation: 1)
    let turned = Self.jpeg(width: 400, height: 300, orientation: 6)
    #expect(AgentImageHeader.size(of: upright.prefix(4096)) == CGSize(width: 400, height: 300))
    #expect(AgentImageHeader.size(of: turned.prefix(4096)) == CGSize(width: 300, height: 400), "shown a quarter turn")
    #expect(AgentImageHeader.jpegSize(upright) == CGSize(width: 400, height: 300))
  }

  @Test func aStartOfFrameIsFoundPastOtherSegments() {
    // SOI, an APP0 of 16 bytes, then SOF0: 300 tall, 400 wide.
    var bytes: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10] + Array(repeating: 0, count: 14)
    bytes += [0xFF, 0xC0, 0x00, 0x11, 0x08, 0x01, 0x2C, 0x01, 0x90, 0x03, 0x01, 0x22, 0x00]
    #expect(AgentImageHeader.jpegSize(Data(bytes)) == CGSize(width: 400, height: 300))
    #expect(AgentImageHeader.jpegSize(Data([0x00, 0x01, 0x02, 0x03, 0x04])) == nil)
  }

  // MARK: The plan

  private let directory = "/Users/kit/game"

  private func plan(
    _ paths: [String],
    phases: [String: AgentImagePreviews.Phase] = [:],
    allowed: Set<String> = []
  ) -> AgentImagePlan {
    AgentImagePlan.make(
      files: paths.map { AgentFileReference(path: $0) },
      directory: directory,
      phase: { file, _ in phases[file.path] ?? .waiting },
      allowed: { allowed.contains($0.absolutePath) }
    )
  }

  @Test func imagesInTheSessionFolderPreviewInOrder() {
    let result = plan(["concept/hero.png", "docs/brief.pdf", "/Users/kit/game/shots/s003.jpg"])
    #expect(result.previews.map(\.path) == ["concept/hero.png", "/Users/kit/game/shots/s003.jpg"])
    #expect(result.cards.map(\.path) == ["docs/brief.pdf"], "other files keep today's card")
    #expect(result.notFound.isEmpty && result.outside.isEmpty)
  }

  @Test func anImageOutsideTheFolderWaitsForATap() {
    let outside = "~/Desktop/refs/mood.jpg"
    #expect(plan([outside]).outside.map(\.path) == [outside], "never read on its own")
    #expect(plan(["/tmp/x/mood.png"]).outside.count == 1)
    #expect(plan([outside], allowed: ["/Users/kit/Desktop/refs/mood.jpg"]).previews.map(\.path) == [outside])
  }

  @Test func aMissingFileSaysSoAndAnUnreadableOneKeepsItsCard() {
    let result = plan(["a.png", "b.png", "c.png"], phases: ["a.png": .missing, "b.png": .unavailable, "c.png": .loaded])
    #expect(result.notFound.map(\.path) == ["a.png"])
    #expect(result.cards.map(\.path) == ["b.png"])
    #expect(result.previews.map(\.path) == ["c.png"])
  }

  @Test func withoutASessionFolderAnImageKeepsItsCard() {
    let result = AgentImagePlan.make(files: [AgentFileReference(path: "hero.png")], directory: nil, phase: { _, _ in .waiting }, allowed: { _ in false })
    #expect(result.cards.count == 1)
  }

  @Test func aPreviewHoldsItsShapeOrThePlaceholders() {
    #expect(AgentImagePlan.aspect(of: CGSize(width: 1600, height: 900)) == 16.0 / 9)
    #expect(AgentImagePlan.aspect(of: nil) == AgentImagePlan.placeholderAspect)
    #expect(AgentImagePlan.aspect(of: .zero) == AgentImagePlan.placeholderAspect)
  }

  @Test func aLoneNamedImageStopsAt360Points() {
    let width: CGFloat = 408
    let square = JustifiedImageRows(aspects: [1], width: width, loneMaxHeight: AgentImagePlan.loneMaxHeight)
    #expect(square.frames[0].size == CGSize(width: 360, height: 360))
    #expect(square.frames[0].minX == 0, "leading, like a tall tool image")
    let wide = JustifiedImageRows(aspects: [16.0 / 9], width: width, loneMaxHeight: AgentImagePlan.loneMaxHeight)
    #expect(abs(wide.frames[0].width - width) < 0.01)
    // Several share rows exactly as tool images do.
    let several = JustifiedImageRows(aspects: [4.0 / 3, 16.0 / 9, 1.5], width: width, loneMaxHeight: AgentImagePlan.loneMaxHeight)
    #expect(several.frames == JustifiedImageRows(aspects: [4.0 / 3, 16.0 / 9, 1.5], width: width).frames)
  }

  @Test func shapesReadBeforeAreRemembered() {
    let cache = AgentImageSizeCache.inMemory
    let key = AgentImagePreviews.Key(server: "s", path: "/Users/kit/game/a.png")
    #expect(cache.size(for: key) == nil)
    cache.store(CGSize(width: 640, height: 360), for: key)
    #expect(cache.size(for: key) == CGSize(width: 640, height: 360))
    for index in 0...AgentImageSizeCache.limit {
      cache.store(CGSize(width: 10, height: 10), for: .init(server: "s", path: "/\(index).png"))
    }
    #expect(cache.size(for: key) == nil, "the oldest go first")
  }

  @Test func aRememberedShapeIsReadOnceOffTheMainActor() async throws {
    let url = FileManager.default.temporaryDirectory.appending(component: "agent-image-sizes-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let key = AgentImagePreviews.Key(server: "s", path: "/Users/kit/game/a.png")
    let cache = AgentImageSizeCache(url: url)
    await cache.warm()?.value
    #expect(cache.size(for: key) == nil)

    // A shape written straight to the file afterwards is never read while a
    // body draws: the cache read the file once, off the main actor.
    let hash = SHA256.hash(data: Data("\(key.server)|\(key.path)".utf8)).prefix(10)
      .map { String(format: "%02x", $0) }.joined()
    let stored = #"{"sizes":{"\#(hash)":[640,360]},"order":["\#(hash)"]}"#
    try Data(stored.utf8).write(to: url)
    #expect(cache.size(for: key) == nil, "no read while drawing")

    let next = AgentImageSizeCache(url: url)
    await next.warm()?.value
    #expect(next.size(for: key) == CGSize(width: 640, height: 360), "the warm reads it")
  }

  @Test func aReadLooksAtTheFirst256KBOnly() {
    nonisolated final class Sizes: @unchecked Sendable { var values: [CGSize] = [] }
    let session = AgentImageDownload.session

    // A header in the first bytes answers once, however many chunks arrive.
    let png = Self.png(width: 640, height: 360)
    let sizes = Sizes()
    let download = AgentImageDownload(maxBytes: 10 << 20) { sizes.values.append($0) }
    let task = session.dataTask(with: URL(string: "http://127.0.0.1:9/a.png")!)
    for start in stride(from: 0, to: png.count, by: 64) {
      download.urlSession(session, dataTask: task, didReceive: png.subdata(in: start..<min(start + 64, png.count)))
    }
    #expect(sizes.values == [CGSize(width: 640, height: 360)])

    // A header past the inspected window waits for the finished file: the
    // delegate stops looking at 256 KB rather than copying the whole buffer
    // out of its lock on every chunk.
    var late = Data([0xFF, 0xD8])
    while late.count < AgentImageDownload.headerInspectionBytes + 16 {
      late.append(contentsOf: [0xFF, 0xE0, 0xFF, 0xFF])  // APP0, length 65,535
      late.append(Data(count: 65_533))
    }
    late.append(contentsOf: [0xFF, 0xC0, 0x00, 0x0B, 0x08, 0x02, 0x58, 0x03, 0x20, 0x01])
    let lateSizes = Sizes()
    let lateDownload = AgentImageDownload(maxBytes: 10 << 20) { lateSizes.values.append($0) }
    let lateTask = session.dataTask(with: URL(string: "http://127.0.0.1:9/b.jpg")!)
    for start in stride(from: 0, to: late.count, by: 16 * 1_024) {
      lateDownload.urlSession(session, dataTask: lateTask,
                              didReceive: late.subdata(in: start..<min(start + 16 * 1_024, late.count)))
    }
    #expect(lateSizes.values.isEmpty)
    #expect(task.state == .suspended && lateTask.state == .suspended)
  }

  @MainActor @Test func aNewEntryStartsAtARememberedShape() {
    let cache = AgentImageSizeCache.inMemory
    let key = AgentImagePreviews.Key(server: "s", path: "/Users/kit/game/a.png")
    cache.store(CGSize(width: 300, height: 400), for: key)
    let previews = AgentImagePreviews(sizes: cache)
    #expect(previews.entry(key) == .init(phase: .waiting, size: CGSize(width: 300, height: 400)))
    #expect(!previews.isAllowed(key))
    previews.allow(key)
    #expect(previews.isAllowed(key))
  }
}

/// Lets the store's tasks run until `condition` holds.
@MainActor
func settle(_ condition: () -> Bool = { false }) async {
  for _ in 0..<200 {
    if condition() { return }
    await Task.yield()
    try? await Task.sleep(for: .milliseconds(1))
  }
}

/// The previews' reads: rechecks per place, retries, cancellation, limits.
@MainActor
struct AgentImagePreviewReadTests {
  /// A loader the test answers by hand, read by read.
  final class Loader: @unchecked Sendable {
    struct Call {
      var request: URLRequest
      var validators: AgentImageValidators?
      var onSize: @Sendable (CGSize) -> Void
      var continuation: CheckedContinuation<AgentImageResponse, any Error>
    }
    private let lock = NSLock()
    private var pending: [Call] = []
    private(set) var count = 0

    func load(_ request: URLRequest, _ validators: AgentImageValidators?, _ onSize: @escaping @Sendable (CGSize) -> Void) async throws -> AgentImageResponse {
      try await withCheckedThrowingContinuation { continuation in
        lock.withLock {
          count += 1
          names.append(request.url?.path ?? "")
          pending.append(Call(request: request, validators: validators, onSize: onSize, continuation: continuation))
        }
      }
    }

    var waiting: [Call] { lock.withLock { pending } }
    private var names: [String] = []

    /// How many reads of `name` were asked for.
    func calls(_ name: String) -> Int { lock.withLock { names.filter { $0.hasSuffix(name) }.count } }

    func take(_ path: String) -> Call? {
      lock.withLock {
        guard let index = pending.firstIndex(where: { $0.request.url?.path.hasSuffix(path) == true }) else { return nil }
        return pending.remove(at: index)
      }
    }
  }

  /// A sleep the test ends.
  actor Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    func wait() async {
      if isOpen { return }
      await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
      isOpen = true
      waiters.forEach { $0.resume() }
      waiters = []
    }
  }

  static let red = AgentImagePreviewTests.png(.red, width: 40, height: 30)
  static let blue = AgentImagePreviewTests.png(.blue, width: 30, height: 40)

  let loader = Loader()
  let previews: AgentImagePreviews

  static func makePreviews(
    sizes: AgentImageSizeCache = .inMemory,
    loader: Loader,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in },
    prober: (@Sendable (URLRequest, String?) async throws -> AgentImageProbeResult)? = nil
  ) -> AgentImagePreviews {
    if let prober {
      return AgentImagePreviews(sizes: sizes, loader: { try await loader.load($0, $1, $2) }, decoder: { UIImage(data: $0) }, sleep: sleep, prober: prober)
    }
    return AgentImagePreviews(sizes: sizes, loader: { try await loader.load($0, $1, $2) }, decoder: { UIImage(data: $0) }, sleep: sleep)
  }

  init() {
    previews = Self.makePreviews(loader: loader)
  }

  func sighting(_ path: String, _ occurrence: String = "reply-1") -> AgentImageSighting {
    AgentImageSighting(key: .init(server: "s", path: "/game/" + path), occurrence: occurrence)
  }

  func request(_ path: String) -> URLRequest { URLRequest(url: URL(string: "http://lab/api/fs/read/" + path)!) }

  func show(_ path: String, _ occurrence: String = "reply-1") {
    previews.show(sighting(path, occurrence), request: request(path))
  }

  func answer(_ path: String, _ result: Result<AgentImageResponse, any Error>) async throws {
    await settle { loader.waiting.contains { $0.request.url?.path.hasSuffix(path) == true } }
    let call = try #require(loader.take(path), "a read of \(path) is waiting")
    call.continuation.resume(with: result)
    await settle()
  }

  @Test func aNewPlaceRechecksWhileThePixelsStayUp() async throws {
    let key = sighting("render.png").key
    show("render.png")
    try await answer("render.png", .success(.file(Self.red, .init(entityTag: "\"v1\""))))
    #expect(previews.entry(key).phase == .loaded)
    #expect(previews.image(key)?.size == CGSize(width: 40, height: 30))
    #expect(loader.count == 1)

    // The same place scrolling away and back reads nothing.
    previews.hide(sighting("render.png"))
    show("render.png")
    await settle()
    #expect(loader.count == 1)

    // A later reply naming it rechecks with the validators, pixels kept meanwhile.
    show("render.png", "reply-2")
    await settle { loader.count == 2 }
    #expect(loader.waiting.first?.validators?.entityTag == "\"v1\"")
    #expect(previews.entry(key).rechecking)
    #expect(previews.entry(key).phase == .loaded)
    #expect(previews.image(key) != nil)
    #expect(!previews.isFresh(sighting("render.png", "reply-2")))

    // The file was overwritten: the new pixels and shape replace the old.
    try await answer("render.png", .success(.file(Self.blue, .init(entityTag: "\"v2\""))))
    #expect(previews.image(key)?.size == CGSize(width: 30, height: 40))
    #expect(previews.entry(key).size == CGSize(width: 30, height: 40))
    #expect(!previews.entry(key).rechecking)
    #expect(previews.isFresh(sighting("render.png", "reply-2")))

    // Unchanged: a 304 keeps them.
    show("render.png", "reply-3")
    try await answer("render.png", .success(.notModified))
    #expect(previews.image(key)?.size == CGSize(width: 30, height: 40))
    #expect(previews.entry(key).phase == .loaded)
  }

  @Test func aMissingFileIsTriedAgainWhereItsNamedNext() async throws {
    let key = sighting("later.png").key
    show("later.png")
    try await answer("later.png", .failure(AgentImageDownload.Failure.notFound))
    #expect(previews.entry(key).phase == .missing)
    show("later.png")
    await settle()
    #expect(loader.count == 1, "the same place doesn't ask again")
    show("later.png", "reply-2")
    try await answer("later.png", .success(.file(Self.red, .init())))
    #expect(previews.entry(key).phase == .loaded)
  }

  @Test func aReadThatFailedOnTheWayIsRetriedWhileOnScreen() async throws {
    let key = sighting("flaky.png").key
    show("flaky.png")
    try await answer("flaky.png", .failure(AgentImageDownload.Failure.failed))
    #expect(previews.entry(key).phase != .unavailable, "a retry is coming: still a preview, not a card")
    // The backoff (immediate here) asks again.
    try await answer("flaky.png", .success(.file(Self.red, .init())))
    #expect(previews.entry(key).phase == .loaded)
    #expect(loader.count == 2)
  }

  @Test func aRecheckThatFailsKeepsThePixelsButStaysUnconfirmed() async throws {
    let key = sighting("render.png").key
    show("render.png")
    try await answer("render.png", .success(.file(Self.red, .init(entityTag: "\"v1\""))))
    show("render.png", "reply-2")
    try await answer("render.png", .failure(AgentImageDownload.Failure.failed))
    #expect(previews.entry(key).phase == .loaded, "the pixels stay up")
    #expect(previews.image(key)?.size == CGSize(width: 40, height: 30))
    #expect(!previews.isFresh(sighting("render.png", "reply-2")), "never confirmed, so a tap reads the file itself")
    // The retry (immediate here) brings the overwritten render.
    try await answer("render.png", .success(.file(Self.blue, .init(entityTag: "\"v2\""))))
    #expect(previews.image(key)?.size == CGSize(width: 30, height: 40))
    #expect(previews.isFresh(sighting("render.png", "reply-2")))
  }

  @Test func aNotModifiedAnswerRestoresPixelsTheCacheLetGo() async throws {
    let key = sighting("render.png").key
    show("render.png")
    try await answer("render.png", .success(.file(Self.red, .init(entityTag: "\"v1\""))))
    show("render.png", "reply-2")
    await settle { loader.count == 2 }
    previews.evict(key)
    try await answer("render.png", .success(.notModified))
    #expect(previews.image(key)?.size == CGSize(width: 40, height: 30), "the recheck's own copy comes back")
    #expect(previews.entry(key).phase == .loaded)
  }

  @Test func pixelsOnScreenSurviveTheCacheLettingGo() async throws {
    let key = sighting("on.png").key
    show("on.png")
    try await answer("on.png", .success(.file(Self.red, .init())))
    #expect(previews.isPinned(key))
    previews.evict(key)
    #expect(previews.image(key) != nil, "still on screen, still drawn")
    previews.hide(sighting("on.png"))
    await settle { !previews.isPinned(key) }
    #expect(!previews.isPinned(key), "off screen, only the cache keeps it")
  }

  @Test func showingTheSameSightingAgainAsksOnce() async throws {
    // A loading card becoming a tile: one marker goes, another comes.
    show("slow.png")
    await settle { loader.count == 1 }
    previews.hide(sighting("slow.png"))
    show("slow.png")
    try await answer("slow.png", .success(.file(Self.red, .init())))
    await settle()
    #expect(loader.count == 1)
  }

  @Test func aReplacementMarkerWaitsForTheBackoff() async throws {
    let gate = Gate()
    let loader = Loader()
    let previews = Self.makePreviews(loader: loader, sleep: { _ in await gate.wait() })
    let flaky = AgentImageSighting(key: .init(server: "s", path: "/game/flaky.png"), occurrence: "reply-1")
    previews.show(flaky, request: request("flaky.png"))
    await settle { loader.count == 1 }
    loader.take("flaky.png")?.continuation.resume(throwing: AgentImageDownload.Failure.failed)
    await settle { previews.activeReads == 0 }
    // The row reloads: its marker is replaced while the retry waits.
    previews.hide(flaky)
    previews.show(flaky, request: request("flaky.png"))
    await settle()
    #expect(loader.count == 1, "no read before the backoff")
    await gate.open()
    await settle { loader.count == 2 }
    #expect(loader.count == 2)
  }

  @Test func fullScreenNeverShowsAFileSinceGone() async throws {
    let one = sighting("one.png"), two = sighting("two.png")
    show("one.png")
    show("two.png")
    try await answer("one.png", .success(.file(Self.red, .init())))
    try await answer("two.png", .success(.file(Self.blue, .init())))
    #expect(previews.isConfirmed(one) && previews.isConfirmed(two))
    // A later reply finds two.png deleted.
    show("two.png", "reply-2")
    try await answer("two.png", .failure(AgentImageDownload.Failure.notFound))
    #expect(previews.image(two.key) == nil, "its pixels are gone")
    #expect(!previews.isConfirmed(two))
    #expect(previews.isConfirmed(one))
  }

  @Test func pixelsOwedAfterEvictionSurviveACancelledRead() async throws {
    let one = sighting("e.png")
    show("e.png")
    try await answer("e.png", .success(.file(Self.red, .init())))
    // Off screen long enough to unpin, then the cache lets it go.
    previews.hide(one)
    await settle { !previews.isPinned(one.key) }
    previews.evict(one.key)
    // Back: a read for the pixels starts, then it scrolls away and is cancelled.
    show("e.png")
    await settle { loader.count == 2 }
    previews.hide(one)
    await settle { previews.activeReads == 1 && loader.waiting.count == 1 }
    loader.take("e.png")?.continuation.resume(throwing: CancellationError())
    await settle { previews.activeReads == 0 }
    // Back again: the pixels are still owed, so it reads.
    show("e.png")
    await settle { loader.count == 3 }
    #expect(loader.count == 3)
    try await answer("e.png", .success(.file(Self.red, .init())))
    #expect(previews.image(one.key) != nil)
  }

  @Test func pixelsOwedAfterEvictionSurviveLeavingTheQueue() async throws {
    let one = sighting("q.png")
    show("q.png")
    try await answer("q.png", .success(.file(Self.red, .init())))
    previews.hide(one)
    await settle { !previews.isPinned(one.key) }
    previews.evict(one.key)
    // Three reads hold every slot: its read waits in the queue.
    for name in ["x.png", "y.png", "z.png"] { show(name) }
    await settle { loader.count == 4 }
    show("q.png")
    previews.hide(one)
    await settle()
    try await answer("x.png", .success(.file(Self.red, .init())))
    await settle()
    #expect(loader.count == 4, "it left the queue with the screen, unread")
    // Back: still owed.
    show("q.png")
    try await answer("q.png", .success(.file(Self.red, .init())))
    #expect(previews.image(one.key) != nil)
  }

  @Test func aNewPlaceGetsItsOwnRetries() async throws {
    let key = sighting("down.png").key
    show("down.png")
    // An outage: the first read and all three retries fail; only then a card.
    for _ in 0..<4 { try await answer("down.png", .failure(AgentImageDownload.Failure.failed)) }
    await settle()
    #expect(loader.count == 4)
    #expect(previews.entry(key).phase == .unavailable)
    previews.hide(sighting("down.png"))
    // A later reply names it; its first read fails too, then the network's back.
    show("down.png", "reply-2")
    try await answer("down.png", .failure(AgentImageDownload.Failure.failed))
    try await answer("down.png", .success(.file(Self.red, .init())))
    #expect(previews.entry(key).phase == .loaded, "its own retry brought it")
  }

  @Test func aRemountedMarkerKeepsTheRetryBudget() async throws {
    let gate = Gate()
    let loader = Loader()
    let previews = Self.makePreviews(loader: loader, sleep: { _ in await gate.wait() })
    let flaky = sighting("flaky.png", "reply")
    previews.show(flaky, request: request("flaky.png"))
    await settle { loader.count == 1 }
    loader.take("flaky.png")?.continuation.resume(throwing: AgentImageDownload.Failure.failed)
    await settle { previews.activeReads == 0 }
    // Every slot fills; then its backoff ends and its retry waits in the queue.
    for name in ["x.png", "y.png", "z.png"] { previews.show(sighting(name, "reply"), request: request(name)) }
    await settle { loader.count == 4 }
    await gate.open()
    await settle()
    #expect(loader.calls("flaky.png") == 1, "queued behind the full slots")
    // The row reloads: its marker is replaced while the retry waits.
    previews.hide(flaky)
    previews.show(flaky, request: request("flaky.png"))
    // Slots free up; every try fails. The original three retries are the limit.
    for name in ["x.png", "y.png", "z.png"] { loader.take(name)?.continuation.resume(returning: .notModified) }
    for _ in 0..<6 {
      await settle { loader.waiting.contains { $0.request.url!.path.hasSuffix("flaky.png") } }
      loader.take("flaky.png")?.continuation.resume(throwing: AgentImageDownload.Failure.failed)
      await settle()
    }
    #expect(loader.calls("flaky.png") == 4, "one read and three retries, not a fresh budget")
  }

  @Test func aTooLargeImageIsNotRetried() async throws {
    show("huge.png")
    try await answer("huge.png", .failure(AgentImageDownload.Failure.tooLarge))
    await settle()
    #expect(previews.entry(sighting("huge.png").key).phase == .unavailable)
    #expect(loader.count == 1)
  }

  @Test func aCancelledReadNeverClearsItsReplacement() async throws {
    let key = sighting("a.png").key
    show("a.png")
    await settle { loader.count == 1 }
    let first = try #require(loader.take("a.png"))
    // Off screen: the read is cancelled but still counted until it ends.
    previews.hide(sighting("a.png"))
    await settle { previews.entry(key).phase == .waiting }
    #expect(previews.activeReads == 1)
    // Back on screen before it ended: no second read yet.
    show("a.png")
    await settle()
    #expect(loader.count == 1)
    // A late shape from the cancelled read is ignored.
    first.onSize(CGSize(width: 999, height: 1))
    await settle()
    #expect(previews.entry(key).size == nil)
    // It ends; the replacement starts and nothing clears it.
    first.continuation.resume(throwing: CancellationError())
    await settle { loader.count == 2 }
    #expect(previews.activeReads == 1)
    #expect(previews.entry(key).phase == .loading)
    let second = try #require(loader.take("a.png"))
    second.onSize(CGSize(width: 40, height: 30))
    await settle { previews.entry(key).size != nil }
    #expect(previews.entry(key).size == CGSize(width: 40, height: 30))
    second.continuation.resume(returning: .file(Self.red, .init()))
    await settle { previews.entry(key).phase == .loaded }
    #expect(previews.activeReads == 0)
  }

  @Test func neverMoreThanThreeReadsAtOnce() async throws {
    for name in ["1.png", "2.png", "3.png", "4.png", "5.png"] { show(name) }
    await settle { loader.count == 3 }
    await settle()
    #expect(loader.count == 3)
    #expect(previews.activeReads == 3)
    try await answer("1.png", .success(.file(Self.red, .init())))
    await settle { loader.count == 4 }
    #expect(loader.count == 4)
    #expect(previews.activeReads == 3)
  }

  @Test func readsInViewGoBeforeTheMargins() async throws {
    // Three slow reads from the margin fill the slots; then two in view queue.
    for name in ["m1.png", "m2.png", "m3.png", "m4.png"] {
      previews.show(sighting(name), request: request(name))
    }
    await settle { loader.count == 3 }
    previews.enterView(sighting("v.png").key)
    previews.show(sighting("v.png"), request: request("v.png"))
    try await answer("m1.png", .success(.file(Self.red, .init())))
    await settle { loader.count == 4 }
    #expect(loader.waiting.contains { $0.request.url!.path.hasSuffix("v.png") }, "in view goes ahead of the margin's m4")
    #expect(!loader.waiting.contains { $0.request.url!.path.hasSuffix("m4.png") })
  }

  @Test func onlyVisibleSightingsHoldPixels() async throws {
    let one = sighting("v.png"), two = sighting("v.png", "reply-2")
    show("v.png")
    #expect(previews.isVisible(one))
    #expect(!previews.isVisible(two))
    previews.hide(one)
    #expect(!previews.isVisible(one))
    #expect(one.mediaID != two.mediaID, "two replies naming one path fly from their own thumbnails")
  }

  @Test func aDownloadCancelledBeforeItStartsNeverStarts() async throws {
    let download = AgentImageDownload(maxBytes: 10, onSize: { _ in })
    download.finish(.failure(CancellationError()))
    let task = AgentImageDownload.session.dataTask(with: URL(string: "http://127.0.0.1:9/never")!)
    await #expect(throws: CancellationError.self) {
      _ = try await withCheckedThrowingContinuation { download.start(task, continuation: $0) }
    }
    #expect(task.state == .suspended, "the request never went out")

    let cancelled = Task { try await AgentImageDownload.load(URLRequest(url: URL(string: "http://127.0.0.1:9/never")!), validators: nil, maxBytes: 10) { _ in } }
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
  }

  @Test func theReadsSessionKeepsNothing() {
    let configuration = AgentImageDownload.session.configuration
    #expect(configuration.urlCache == nil)
    #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
  }

  @Test func onScreenMeansWithinHalfAScreenOfWhatsVisible() {
    let visible = CGRect(x: 0, y: 100, width: 400, height: 600)
    #expect(AgentImageVisibility.isOnScreen(CGRect(x: 0, y: 300, width: 400, height: 200), visible: visible))
    #expect(AgentImageVisibility.isOnScreen(CGRect(x: 0, y: 950, width: 400, height: 200), visible: visible), "just below: about to scroll in")
    #expect(!AgentImageVisibility.isOnScreen(CGRect(x: 0, y: 1500, width: 400, height: 200), visible: visible))
    #expect(!AgentImageVisibility.isOnScreen(CGRect(x: 0, y: -800, width: 400, height: 200), visible: visible))
    #expect(!AgentImageVisibility.isOnScreen(CGRect(x: 0, y: 300, width: 400, height: 200), visible: .zero))
  }

  @Test func theFadesTimelineEndsWithTheFade() {
    let start = Date(timeIntervalSinceReferenceDate: 1000)
    let end = start.addingTimeInterval(0.3)
    let dates = Array(FadeSchedule(end: end).entries(from: start, mode: .normal))
    #expect(dates.last == end)
    #expect(dates.count < 50, "finite")
    #expect(Array(FadeSchedule(end: end).entries(from: end.addingTimeInterval(1), mode: .normal)) == [end])
  }
}

/// What keeps a marker, and how a row's images share its growth.
@MainActor
struct AgentImageGrowthAndMarkerTests {
  @Test func filesKeepTheOrderTheyreNamedIn() {
    // The first image's shape isn't known yet: held out, the others draw in order.
    let items: [AgentImageItem] = [.preview(sized: false), .preview(sized: true), .preview(sized: true)]
    #expect(AgentImagePlan.segments(items) == [.run([1, 2])])
    #expect(AgentImagePlan.held(items) == [0])
    // Once it has one it joins the run ahead of them.
    #expect(AgentImagePlan.segments([.preview(sized: true), .preview(sized: true), .preview(sized: true)]) == [.run([0, 1, 2])])
    // One batch is one bento where its first image is named; a card named between follows it.
    #expect(AgentImagePlan.segments([.preview(sized: true), .notFound, .preview(sized: true)])
      == [.run([0, 2]), .notFound(1)])
    // Images named later, in a batch of their own, make a bento of their own.
    #expect(AgentImagePlan.segments([.preview(sized: true), .preview(sized: true), .preview(sized: true)]) { $0 < 2 ? 0 : 1 }
      == [.run([0, 1]), .run([2])])
    #expect(AgentImagePlan.segments([]) == [])
  }

  @Test func aFailingImageStaysWhereItsNamed() {
    let files = ["a.png", "b.png", "c.png", "d.pdf"].map { AgentFileReference(path: $0) }
    func segments(_ phases: [String: AgentImagePreviews.Phase]) -> [AgentImageSegment] {
      AgentImagePlan.segments(AgentImagePlan.make(
        files: files, directory: "/game",
        phase: { file, _ in phases[file.path] ?? .loaded }, allowed: { _ in false }, sized: { _ in true }
      ).items)
    }
    // A, first, answers 404 while B and C are up: its card stays first.
    #expect(segments(["a.png": .missing]) == [.notFound(0), .run([1, 2]), .cards([3])])
    // B fails on the way: it stays between A and C, a card among cards.
    #expect(segments(["b.png": .unavailable]) == [.run([0, 2]), .cards([1, 3])])
    // Recovered, all three are one bento again, in order.
    #expect(segments([:]) == [.run([0, 1, 2]), .cards([3])])
  }

  @Test func bentosArrangeByCountAndShape() {
    func bento(_ aspects: [CGFloat]) -> AgentImageBento { AgentImageBento(aspects: aspects, width: 361) }
    // One: full width up to 360 pt; a tall capture keeps its shape, leading.
    #expect(bento([4.0 / 3]).frames == [CGRect(x: 0, y: 0, width: 361, height: 361 * 0.75)])
    let phone = bento([0.46])
    #expect(phone.arrangement == .single && phone.height == 360 && abs(phone.frames[0].width - 360 * 0.46) < 0.01)
    // Two: side by side, or stacked when both are wide.
    #expect(bento([4.0 / 3, 0.75]).arrangement == .pair)
    #expect(bento([1, 1]).arrangement == .pair)
    #expect(bento([16.0 / 9, 1.9]).arrangement == .stack)
    // Three: a hero beside two stacked; a wide hero above them.
    #expect(bento([0.75, 4.0 / 3, 4.0 / 3]).arrangement == .heroLeading)
    #expect(bento([2.2, 1, 1]).arrangement == .heroTop)
    // Four and six: a grid.
    #expect(bento([4.0 / 3, 4.0 / 3, 4.0 / 3, 4.0 / 3]).arrangement == .rows)
    #expect(bento([1.5, 1.5, 1.5, 1.5, 1.5, 1.5]).arrangement == .rows)
  }

  @Test func aBentoKeepsShapesFillsItsWidthAndNeverOverlaps() {
    let shapes: [[CGFloat]] = [
      [4.0 / 3, 0.75], [1, 4.0 / 3, 16.0 / 9], [0.75, 4.0 / 3, 4.0 / 3], [4.0 / 3, 0.75, 1.5, 1], [0.66, 1.5, 1.5, 1.5],
      [4.0 / 3, 1.5, 16.0 / 9, 1, 0.75, 4.0 / 3], [1.5, 1.5, 1.5, 1.5, 1.5, 1.5], [0.46, 0.46], [3, 1, 1, 1, 1],
    ]
    for aspects in shapes {
      let bento = AgentImageBento(aspects: aspects, width: 361, spacing: 4)
      #expect(bento.tiles.count == aspects.count)
      // Every edge meets the width or a gutter, and nothing overlaps.
      #expect(abs((bento.frames.map(\.maxX).max() ?? 0) - 361) < 0.01, "\(aspects) fills the width")
      for (i, a) in bento.frames.enumerated() {
        #expect(a.minX >= -0.01 && a.maxX <= 361.01)
        for b in bento.frames[(i + 1)...] { #expect(!a.insetBy(dx: 1, dy: 1).intersects(b), "\(aspects): \(a) overlaps \(b)") }
      }
      // Gentle at worst: no tile crops past the point where it shows its image whole.
      for (frame, aspect) in zip(bento.frames, aspects) {
        #expect(AgentImageBento.crop(frame.size, aspect: aspect) <= 0.12, "\(aspects): \(frame) for \(aspect)")
        #expect(min(frame.width, frame.height) >= max(56, 361 * 0.2) - 0.01, "\(aspects): \(frame) under minTile")
      }
      #expect(bento.height <= 361 * 1.2 + 0.01)
      // Its outer corners, and only those, are rounded like a card.
      let rounded = bento.tiles.reduce(0) { $0 + [CACornerMask.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner].filter($1.corners.contains).count }
      #expect(rounded == 4, "\(aspects) rounds its four corners")
      // The same shapes always make the same bento.
      #expect(AgentImageBento(aspects: aspects, width: 361, spacing: 4) == bento)
    }
  }

  @Test func aPanoramaPairedWithATallScreenshotRespectsMinTile() {
    for width in [361, 408] as [CGFloat] {
      let minTile = max(56, width * 0.2)
      for aspects in [[3.0, 9.0 / 19.5], [9.0 / 19.5, 3.0]] as [[CGFloat]] {
        let bento = AgentImageBento(aspects: aspects, width: width, spacing: 4)
        #expect(bento.tiles.count == 2)
        for (frame, aspect) in zip(bento.frames, aspects) {
          #expect(min(frame.width, frame.height) >= minTile - 0.01, "width \(width), aspects \(aspects): \(frame) under \(minTile)")
          #expect(AgentImageBento.crop(frame.size, aspect: aspect) <= AgentImageBento.maxCrop, "width \(width), aspects \(aspects): \(frame) crops past \(AgentImageBento.maxCrop)")
        }
      }
    }
  }

  @Test func aDecidedBatchNeverChanges() {
    let previews = AgentImagePreviews(sizes: .inMemory)
    let a = AgentImagePreviews.Key(server: "s", path: "/game/a.png"), b = AgentImagePreviews.Key(server: "s", path: "/game/b.png")
    let c = AgentImagePreviews.Key(server: "s", path: "/game/c.png")
    // A shape still unknown holds the whole batch.
    #expect(previews.settleBento("p", pending: [(a, 1.5), (b, nil)], gathering: false, now: 10).isEmpty)
    // Still streaming: it gathers a moment after the first was seen, then decides.
    #expect(previews.settleBento("p", pending: [(a, 1.5), (b, 0.75)], gathering: true, now: 10.2).isEmpty)
    let decided = previews.settleBento("p", pending: [(a, 1.5), (b, 0.75)], gathering: true, now: 10.8)
    #expect(decided.map(\.paths) == [[a.path, b.path]] && decided[0].aspects == [1.5, 0.75])
    // Named later: a batch of its own; the first keeps its shapes.
    let later = previews.settleBento("p", pending: [(c, 1)], gathering: false, now: 12)
    #expect(later.map(\.paths) == [[a.path, b.path], [c.path]])
    #expect(previews.bentoBatches("p")[0] == decided[0])
    // Pixels fade in staggered from when the batch was decided.
    #expect(AgentImagePreviews.pixelsNotBefore(decided[0], index: 1) > AgentImagePreviews.pixelsNotBefore(decided[0], index: 0))
  }

  @Test func aPlaceholdersShapeIsGuessedFromItsName() {
    #expect(AgentImagePlan.guessedAspect(AgentFileReference(path: "shots/simulator-home.png")) < 0.5)
    #expect(AgentImagePlan.guessedAspect(AgentFileReference(path: "concept/title-banner.png")) == 3)
    #expect(AgentImagePlan.guessedAspect(AgentFileReference(path: "assets/app-icon.png")) == 1)
    #expect(AgentImagePlan.guessedAspect(AgentFileReference(path: "renders/atrium.png")) == AgentImagePlan.placeholderAspect)
    // A known shape always wins.
    #expect(AgentImagePlan.aspect(of: CGSize(width: 16, height: 9), guessing: AgentFileReference(path: "app-icon.png")) == 16.0 / 9)
  }

  @Test func aStrangeShapeIsShownWholeInItsTile() {
    // Its tile stops at the rows' range, so filling it would crop.
    let rows = JustifiedImageRows(aspects: [0.1], width: 400, loneMaxHeight: AgentImagePlan.loneMaxHeight)
    #expect(abs(rows.frames[0].width / rows.frames[0].height - JustifiedImageRows.aspects.lowerBound) < 0.001)
  }

  @Test func failedImagesKeepTheirMarkers() {
    let plan = AgentImagePlan.make(
      files: ["a.png", "b.png", "c.png", "d.pdf"].map { AgentFileReference(path: $0) },
      directory: "/game",
      phase: { file, _ in ["a.png": .missing, "b.png": .unavailable][file.path] ?? .loaded },
      allowed: { _ in false }
    )
    #expect(plan.watched.map(\.path).sorted() == ["a.png", "b.png", "c.png"], "missing and unreadable images are still watched")
    #expect(plan.cards.map(\.path) == ["b.png", "d.pdf"])
  }

  @Test func eachImageHoldsOnlyTheTextBelowIt() {
    let growth = AgentImageRowGrowth()
    // Image A in block 1 grew 100, image B in block 3 grew 50.
    growth.add(block: 1, delta: 100)
    growth.add(block: 3, delta: 50)
    #expect(growth.lift(before: 2) == 100, "text between the images: A's growth only")
    #expect(growth.lift(before: 4) == 150, "text below both")
    #expect(growth.lift(before: 1) == 0)
    #expect(growth.cut(in: [1]) == 100)
    // The row starts growing all of it, then has eased half: both halve together.
    growth.beginGrowth()
    growth.update(remaining: 150)
    growth.update(remaining: 75)
    #expect(growth.lift(before: 2) == 50)
    #expect(growth.lift(before: 4) == 75)
    // B grows again mid-growth: A's share is kept.
    growth.add(block: 3, delta: 20)
    growth.update(remaining: 95)
    #expect(growth.lift(before: 2) == 50)
    growth.update(remaining: 0)
    #expect(growth.pending.isEmpty)
  }

  @Test func anEarlierGrowthEndingNeverLetsGoOfANewChange() async throws {
    let growth = AgentImageRowGrowth()
    // The row is still finishing an earlier growth when an image reports 100 more.
    try await Task.sleep(for: .milliseconds(150))
    growth.add(block: 2, delta: 100)
    #expect(growth.isAwaitingGrowth)
    growth.update(remaining: 3)
    growth.growthFinished()
    growth.measuredUnchanged()
    #expect(growth.lift(before: 3) == 100, "held whole until its own growth starts")
    // Its own growth starts, then eases.
    growth.beginGrowth()
    growth.update(remaining: 100)
    growth.update(remaining: 40)
    #expect(growth.lift(before: 3) == 40)
    growth.update(remaining: 0)
    #expect(growth.pending.isEmpty)
  }

  @Test func aChangeReportedJustAfterItsGrowthBeganJoinsIt() {
    let growth = AgentImageRowGrowth()
    growth.beginGrowth()
    growth.add(block: 1, delta: 80)
    #expect(!growth.isAwaitingGrowth, "the list measured first")
    growth.update(remaining: 80)
    growth.update(remaining: 20)
    #expect(growth.lift(before: 2) == 20)
  }

  @Test func cancellingChangesDuringAGrowthNeverFreezeIt() async throws {
    let growth = AgentImageRowGrowth()
    growth.add(block: 1, delta: 60)
    growth.beginGrowth()
    growth.update(remaining: 60)
    growth.update(remaining: 30)
    #expect(growth.lift(before: 2) == 30)
    // Past the join window, two other galleries change by +40 and −40.
    try await Task.sleep(for: .milliseconds(150))
    growth.add(block: 3, delta: 40)
    growth.add(block: 5, delta: -40)
    // The row's target holds: they cancel and let go; the first still eases.
    growth.measuredUnchanged()
    #expect(!growth.isAwaitingGrowth)
    growth.update(remaining: 15)
    #expect(growth.lift(before: 2) == 15)
    growth.growthFinished()
    #expect(growth.pending.isEmpty, "every hold clears")
  }

  @Test func aReportAfterAGrowthEndedNeverJoinsIt() async throws {
    for end in ["settle", "finished"] {
      let growth = AgentImageRowGrowth()
      growth.beginGrowth()
      if end == "settle" { growth.settle() } else { growth.growthFinished() }
      // Within the join window, but the growth is over: it waits for its own.
      growth.add(block: 1, delta: 80)
      #expect(growth.isAwaitingGrowth, "\(end): not part of a finished growth")
      growth.measuredUnchanged()
      try await Task.sleep(for: .seconds(AgentImageRowGrowth.unmeasuredLifetime + 0.2))
      #expect(growth.pending.isEmpty, "\(end): every hold clears")
    }
  }

  @Test func anUnmeasuredChangeExpiresOnItsOwn() async throws {
    let growth = AgentImageRowGrowth()
    try await Task.sleep(for: .milliseconds(150))
    growth.add(block: 2, delta: 50)
    // Frame updates of an unrelated growth don't keep it alive.
    for _ in 0..<5 { growth.update(remaining: 10) }
    try await Task.sleep(for: .seconds(AgentImageRowGrowth.unmeasuredLifetime + 0.2))
    #expect(growth.pending.isEmpty)
  }

  @Test func aReloadedTileNeverReplaysItsFade() {
    let previews = AgentImagePreviews(sizes: .inMemory)
    let landed: TimeInterval = 1000
    // First drawn 0.2 s after landing: the fade starts then.
    #expect(previews.fadeStart("m", loadedAt: landed, now: 1000.2, fresh: 1) == 1000.2)
    // The cell reloads 0.5 s later, still within a second of landing: same clock, fade done.
    #expect(previews.fadeStart("m", loadedAt: landed, now: 1000.7, fresh: 1) == 1000.2)
    // New pixels for the same tile get their own fade.
    #expect(previews.fadeStart("m", loadedAt: 2000, now: 2000.1, fresh: 1) == 2000.1)
    // Pixels first drawn long after landing were already there: no fade.
    #expect(previews.fadeStart("n", loadedAt: landed, now: 1005, fresh: 1) == landed)
  }

  @Test func absorbingANeighbourKeepsTheHoldContinuous() {
    for absorbed: CGFloat in [40, 120] {
      let growth = AgentImageRowGrowth()
      growth.add(block: 1, delta: 100)
      growth.beginGrowth()
      growth.update(remaining: 100)
      growth.update(remaining: 60)
      #expect(growth.lift(before: 2) == 60)
      // The row absorbs a removed neighbour: its remaining distance jumps.
      growth.beginGrowth()
      growth.update(remaining: 60 + absorbed)
      #expect(growth.lift(before: 2) == 60, "\(absorbed): no step at the absorption")
      growth.update(remaining: (60 + absorbed) / 2)
      #expect(growth.lift(before: 2) == 30, "\(absorbed): eases with the row")
      growth.update(remaining: 0)
      #expect(growth.pending.isEmpty)
    }
  }

  @Test func aGrowthDroppedOffScreenLetsGoOfItsHold() {
    let growth = AgentImageRowGrowth()
    growth.add(block: 1, delta: 60)
    growth.beginGrowth()
    growth.update(remaining: 60)
    growth.update(remaining: 30)
    #expect(growth.lift(before: 2) == 30)
    // The list drops the growth off screen (its cell recycled) and settles the hold.
    growth.settle()
    growth.measuredUnchanged()
    #expect(growth.pending.isEmpty)
  }

  @Test func aGalleryThatShowedKeepsShowingAcrossReloads() {
    let previews = AgentImagePreviews(sizes: .inMemory)
    #expect(!previews.isPresented("s|reply#3"))
    previews.markPresented("s|reply#3")
    #expect(previews.isPresented("s|reply#3"), "kept by the store, not the cell")
  }

  @Test func imagesGrowingAndShrinkingTogetherNeverFreeze() {
    let growth = AgentImageRowGrowth()
    // Equal and opposite: the row doesn't grow, so it lands and lets go.
    growth.add(block: 1, delta: 100)
    growth.add(block: 3, delta: -100)
    growth.measuredUnchanged()
    #expect(growth.pending.isEmpty, "nothing left held")
    // Unequal: each share eases with the row's progress.
    growth.add(block: 1, delta: 100)
    growth.add(block: 3, delta: -60)
    growth.beginGrowth()
    growth.update(remaining: 40)
    growth.update(remaining: 20)
    #expect(growth.pending[1] == 50)
    #expect(growth.pending[3] == -30)
    #expect(growth.lift(before: 2) == 50)
    #expect(growth.lift(before: 4) == 20)
  }

  @Test func aShrinkHoldsTheTextBelowDown() {
    let growth = AgentImageRowGrowth()
    growth.add(block: 2, delta: -40)
    growth.beginGrowth()
    growth.update(remaining: -40)
    #expect(growth.lift(before: 5) == -40, "drawn down while the row closes")
    #expect(growth.cut(in: [2]) == 0)
    growth.settle()
    #expect(growth.lift(before: 5) == 0)
  }

  final class Viewport: AgentImageViewport {
    let imageViewportView = UIView()
    var imageViewportVisibleRect: CGRect = .zero
    var imageViewportIsSettling = true
    func imageContentRevised(in view: UIView) {}
  }

  private func makeWindow() -> UIWindow {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
    window.isHidden = false
    return window
  }

  private func makeVisibilityHarness(settled: Bool = false) -> (
    loader: AgentImagePreviewReadTests.Loader, previews: AgentImagePreviews, visibility: AgentImageVisibility, window: UIWindow, viewport: Viewport
  ) {
    let loader = AgentImagePreviewReadTests.Loader()
    let previews = AgentImagePreviewReadTests.makePreviews(loader: loader)
    let visibility = AgentImageVisibility(previews: previews)
    let window = makeWindow(), viewport = Viewport()
    if settled {
      viewport.imageViewportView.frame = window.bounds
      viewport.imageViewportVisibleRect = CGRect(x: 0, y: 0, width: 400, height: 600)
      viewport.imageViewportIsSettling = false
    }
    window.addSubview(viewport.imageViewportView)
    return (loader, previews, visibility, window, viewport)
  }

  @discardableResult
  private func addMarker(
    _ name: String,
    frame: CGRect,
    previews: AgentImagePreviews,
    visibility: AgentImageVisibility,
    viewport: Viewport
  ) -> AgentImageMarkerView {
    let marker = AgentImageMarkerView(previews: previews, visibility: visibility)
    marker.frame = frame
    viewport.imageViewportView.addSubview(marker)
    marker.configure(
      AgentImageSighting(key: .init(server: "s", path: "/game/" + name), occurrence: "reply"),
      request: URLRequest(url: URL(string: "http://lab/api/fs/read/" + name)!)
    )
    return marker
  }

  @Test func hiddenAndImagelessViewportsDoNotBlockEntrances() {
    let previews = AgentImagePreviews(sizes: .inMemory)
    let visibility = AgentImageVisibility(previews: previews)
    let window = makeWindow()
    defer { window.isHidden = true }
    let coveredRoot = UIView(frame: window.bounds)
    window.addSubview(coveredRoot)
    let viewport = Viewport()
    coveredRoot.addSubview(viewport.imageViewportView)
    visibility.register(viewport)
    visibility.update()
    #expect(!previews.holdsEntrances, "A mounted text-only session never blocks a gallery elsewhere")
    #expect(visibility.settleChecks == 0)

    let marker = AgentImageMarkerView(previews: previews, visibility: visibility)
    viewport.imageViewportView.addSubview(marker)
    visibility.update()
    #expect(previews.holdsEntrances, "An opening image viewport holds its entrance")
    coveredRoot.isHidden = true
    #expect(!previews.holdsEntrances, "A covered root is ignored even before its next visibility pass")
    visibility.update()
    coveredRoot.isHidden = false
    visibility.update()
    #expect(previews.holdsEntrances)
    viewport.imageViewportIsSettling = false
    visibility.update()
    #expect(!previews.holdsEntrances, "Settling releases the hold")
  }

  @Test func deallocatedEntranceHoldersAreNotRetained() {
    let previews = AgentImagePreviews(sizes: .inMemory)
    let window = makeWindow()
    defer { window.isHidden = true }
    weak var released: Viewport?
    autoreleasepool {
      let viewport = Viewport()
      released = viewport
      window.addSubview(viewport.imageViewportView)
      previews.holdEntrances(viewport, true)
      #expect(previews.holdsEntrances)
    }
    #expect(released == nil)
    #expect(!previews.holdsEntrances, "A vanished controller cannot strand another gallery")
    previews.refreshEntranceHolds()
  }

  @Test func removingTheLastMarkerReleasesAnOpeningHold() {
    let (_, previews, visibility, window, viewport) = makeVisibilityHarness()
    defer { window.isHidden = true }
    visibility.register(viewport)
    let marker = AgentImageMarkerView(previews: previews, visibility: visibility)
    viewport.imageViewportView.addSubview(marker)
    visibility.update()
    #expect(previews.holdsEntrances)
    marker.removeFromSuperview()
    visibility.update()
    #expect(!previews.holdsEntrances, "A now text-only viewport releases without a visible-rect callback")
    visibility.unregister(viewport)
    #expect(visibility.viewportCount == 0)
  }

  /// A dismantled marker hides on the next main-queue turn, never during
  /// the SwiftUI update that dismantled it, and still hides.
  @Test func dismantlingAMarkerHidesItOnTheNextTurn() async {
    let (_, previews, visibility, window, viewport) = makeVisibilityHarness(settled: true)
    defer { window.isHidden = true }
    let marker = addMarker(
      "d.png", frame: CGRect(x: 0, y: 100, width: 100, height: 100),
      previews: previews, visibility: visibility, viewport: viewport
    )
    visibility.register(viewport)
    visibility.update()
    #expect(!previews.visible.isEmpty, "On screen, the marker shows its sighting")
    marker.dismantle()
    #expect(!previews.visible.isEmpty, "Nothing observed changes inside the dismantling update")
    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    #expect(previews.visible.isEmpty, "Dismantled, it hides")
  }

  @Test func previewsInViewReadBeforeTheMarginsOnTheFirstPass() async {
    let (loader, previews, visibility, window, viewport) = makeVisibilityHarness(settled: true)
    defer { window.isHidden = true }
    // Four in the margin below, one in view.
    for (index, name) in ["m1.png", "m2.png", "m3.png", "m4.png", "v.png"].enumerated() {
      addMarker(
        name,
        frame: CGRect(x: 0, y: name == "v.png" ? 100 : 650 + CGFloat(index) * 10, width: 100, height: 100),
        previews: previews, visibility: visibility, viewport: viewport
      )
    }
    visibility.register(viewport)
    visibility.update()
    await eventually(timeout: .milliseconds(250), step: .milliseconds(5)) { loader.count >= 3 }
    #expect(loader.waiting.contains { $0.request.url!.path.hasSuffix("v.png") }, "the one in view reads first")
  }

  @Test func aPreviewScrolledBackToTheMarginLosesItsPlace() async {
    let (loader, previews, visibility, window, viewport) = makeVisibilityHarness(settled: true)
    defer { window.isHidden = true }
    func marker(_ name: String, y: CGFloat) -> AgentImageMarkerView {
      addMarker(name, frame: CGRect(x: 0, y: y, width: 50, height: 50), previews: previews, visibility: visibility, viewport: viewport)
    }
    visibility.register(viewport)
    // Three slow reads in view fill the slots; q1 and q2 wait in view too.
    for (index, name) in ["s1.png", "s2.png", "s3.png"].enumerated() { _ = marker(name, y: CGFloat(index) * 60) }
    visibility.update()
    await eventually(timeout: .milliseconds(250), step: .milliseconds(5)) { loader.count >= 3 }
    let q1 = marker("q1.png", y: 200), q2 = marker("q2.png", y: 260)
    _ = marker("q1.png", y: 320) // q1 is also shown again, still in view
    visibility.update()
    // Scrolling: q1's first marker and q2 drop into the margin; c comes into view.
    q1.frame.origin.y = 650
    q2.frame.origin.y = 700
    _ = marker("c.png", y: 400)
    visibility.update()
    for name in ["s1.png", "s2.png"] {
      loader.take(name)?.continuation.resume(returning: .notModified)
      for _ in 0..<50 { try? await Task.sleep(for: .milliseconds(5)) }
    }
    let started = Set(loader.waiting.compactMap { $0.request.url?.lastPathComponent })
    #expect(started.contains("q1.png"), "still in view through its other marker")
    #expect(started.contains("c.png"), "in view goes ahead of q2, now in the margin")
    #expect(!started.contains("q2.png"))
  }

  @Test func anOpeningViewportWithoutPreviewsIsNotPolled() async {
    let visibility = AgentImageVisibility(previews: AgentImagePreviews(sizes: .inMemory))
    let viewport = Viewport()
    visibility.register(viewport)
    visibility.update()
    #expect(visibility.settleChecks == 0, "an empty draft is left alone")
    visibility.unregister(viewport)
    #expect(visibility.viewportCount == 0, "unregistering lets go of the list")
  }
}
