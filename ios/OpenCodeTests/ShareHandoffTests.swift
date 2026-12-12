import ComposableArchitecture
import Foundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import OpenCode

struct ShareHandoffStoreTests {
  private let root = FileManager.default.temporaryDirectory
    .appending(component: "share-handoff-\(UUID().uuidString)", directoryHint: .isDirectory)
  private var store: ShareHandoffStore { ShareHandoffStore(root: root) }
  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  private func handoff(
    _ id: UUID = UUID(),
    createdAt: Date,
    target: ShareHandoff.Target = .session(id: "ses_1", projectID: "proj_1"),
    images: [ShareHandoff.Image] = []
  ) -> ShareHandoff {
    ShareHandoff(id: id, createdAt: createdAt, serverID: "server", target: target, text: "Look at this", images: images)
  }

  private func entries() -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).sorted()
  }

  @Test func savedSharesRoundTripOldestFirstAndAreConsumedOnce() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let imageID = UUID()
    let newer = handoff(createdAt: now.addingTimeInterval(-10), target: .newSession(projectID: "proj_2"), images: [
      .init(id: imageID, fileName: "image-0.jpg", mime: "image/jpeg"),
    ])
    let older = handoff(createdAt: now.addingTimeInterval(-60))
    try store.save(newer, images: [Data([0xFF, 0xD8, 0x01])])
    try store.save(older, images: [])

    let received = store.consumeAll(now: now)
    #expect(received.map(\.handoff) == [older, newer])
    #expect(received[1].images == [.init(id: imageID, data: Data([0xFF, 0xD8, 0x01]), mime: "image/jpeg")])
    #expect(store.consumeAll(now: now).isEmpty)
    #expect(entries().isEmpty)
  }

  @Test func expiredUnreadableAndAbandonedEntriesAreDiscarded() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    try store.save(handoff(createdAt: now.addingTimeInterval(-ShareHandoffStore.maximumAge - 1)), images: [])
    let corrupt = root.appending(component: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: true)
    try Data("not json".utf8).write(to: corrupt.appending(component: "share.json"))
    let abandoned = root.appending(component: ".staging-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-2 * 60 * 60)], ofItemAtPath: abandoned.path)
    let inProgress = root.appending(component: ".staging-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: inProgress, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: inProgress.path)

    #expect(store.consumeAll(now: now).isEmpty)
    // Only the extension's still-fresh write survives.
    #expect(entries() == [inProgress.lastPathComponent])
  }

  @Test func imageNamesCannotEscapeTheirShare() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data([1]).write(to: root.appending(component: "outside.jpg"))
    var share = handoff(createdAt: now, images: [.init(id: UUID(), fileName: "inside.jpg", mime: "image/jpeg")])
    try store.save(share, images: [Data([2])])
    // Rewrite the manifest as a hostile writer would.
    share.images.append(.init(id: UUID(), fileName: "../outside.jpg", mime: "image/jpeg"))
    try JSONEncoder().encode(share).write(to: root.appending(component: share.id.uuidString).appending(component: "share.json"))

    let received = try #require(store.consumeAll(now: now).first)
    #expect(received.images.map(\.data) == [Data([2])])
  }
}

struct SharedImageEncoderTests {
  /// A 3000×2000 JPEG tagged as rotated, with camera and GPS metadata.
  private func cameraPhoto() throws -> Data {
    let context = try #require(CGContext(
      data: nil, width: 3000, height: 2000, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000))
    let image = try #require(context.makeImage())
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, [
      kCGImagePropertyOrientation: 6,
      kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "TestCam", kCGImagePropertyTIFFModel: "Lens 1"],
      kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 37.33, kCGImagePropertyGPSLatitudeRef: "N"],
    ] as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
  }

  private func properties(_ data: Data) throws -> [CFString: Any] {
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
  }

  @Test func shareReencodingMatchesTheComposerAndStripsMetadata() async throws {
    let original = try cameraPhoto()
    #expect(try properties(original)[kCGImagePropertyGPSDictionary] != nil)

    let shared = try #require(SharedImageEncoder.jpeg(from: original))
    let composer = try #require(await ImageAttachmentImporter.process(original))
    #expect(composer.data == shared)
    #expect(composer.mime == SharedImageEncoder.mime)

    let file = FileManager.default.temporaryDirectory.appending(component: "\(UUID().uuidString).jpg")
    defer { try? FileManager.default.removeItem(at: file) }
    try original.write(to: file)
    #expect(SharedImageEncoder.jpeg(contentsOf: file) == shared)

    let encoded = try properties(shared)
    #expect(encoded[kCGImagePropertyGPSDictionary] == nil)
    let tiff = encoded[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
    #expect(tiff?[kCGImagePropertyTIFFMake] == nil)
    #expect((encoded[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
    // The rotation is applied to the pixels, and the long edge is capped.
    #expect(encoded[kCGImagePropertyPixelWidth] as? Int == 1045)
    #expect(encoded[kCGImagePropertyPixelHeight] as? Int == SharedImageEncoder.maxPixelSize)
  }

  @Test func oversizedSourcesAreRejected() throws {
    #expect(SharedImageEncoder.jpeg(from: Data(count: SharedImageEncoder.maxSourceBytes + 1)) == nil)
    #expect(SharedImageEncoder.jpeg(from: Data("not an image".utf8)) == nil)
  }

  private func context(width: Int, height: Int) throws -> CGContext {
    try #require(CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
  }

  /// Random pixels: JPEG can't squeeze them, so a full-size encode is large.
  private func noise(width: Int, height: Int) throws -> CGImage {
    let context = try context(width: width, height: height)
    let count = context.bytesPerRow / 4 * height
    let pixels = try #require(context.data).bindMemory(to: UInt32.self, capacity: count)
    var seed: UInt32 = 1
    for index in 0..<count {
      seed = seed &* 1_664_525 &+ 1_013_904_223
      pixels[index] = seed
    }
    return try #require(context.makeImage())
  }

  private func encode(_ image: CGImage, as type: UTType, orientation: Int = 1) throws -> Data {
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
  }

  private func pixelSize(_ jpeg: Data) throws -> [Int] {
    let encoded = try properties(jpeg)
    return [encoded[kCGImagePropertyPixelWidth] as? Int ?? 0, encoded[kCGImagePropertyPixelHeight] as? Int ?? 0]
  }

  /// Whether the pixel at `x`, `y` (top-left origin) is mostly red.
  private func isRed(_ jpeg: Data, x: Int, y: Int) throws -> Bool {
    let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let pixel = try #require(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
    let context = try context(width: 1, height: 1)
    context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let rgba = try #require(context.data).bindMemory(to: UInt8.self, capacity: 4)
    return rgba[0] > 200 && rgba[2] < 60
  }

  /// A 24 MP in-memory image used to be re-encoded at full size first: that
  /// alone overran the source cap (and, on a phone, the extension's memory).
  @Test func inMemoryImagesAreDrawnAtTheSentSizeWithoutAFullSizeEncode() throws {
    let pixels = try noise(width: 5600, height: 4200)
    let image = UIImage(cgImage: pixels, scale: 3, orientation: .up)
    let fullSize = try #require(image.jpegData(compressionQuality: 0.95)).count
    #expect(fullSize > SharedImageEncoder.maxSourceBytes, "full-size encode: \(fullSize) bytes")

    let jpeg = try #require(SharedImageEncoder.jpeg(from: image))
    #expect(try pixelSize(jpeg) == [SharedImageEncoder.maxPixelSize, 1176])
  }

  /// An in-memory image comes out as the composer sends the same photo:
  /// rotation applied, same size.
  @Test func inMemoryImagesMatchTheComposer() throws {
    // Red top half, blue bottom half, stored rotated (EXIF 6).
    let context = try context(width: 3000, height: 2000)
    context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 3000, height: 1000))
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 1000, width: 3000, height: 1000))
    let original = try encode(try #require(context.makeImage()), as: .jpeg, orientation: 6)
    let image = try #require(UIImage(data: original))
    #expect(image.imageOrientation == .right)

    let composer = try #require(SharedImageEncoder.jpeg(from: original))
    let shared = try #require(SharedImageEncoder.jpeg(from: image))
    #expect(try pixelSize(shared) == pixelSize(composer))
    #expect(try pixelSize(shared) == [1045, SharedImageEncoder.maxPixelSize])
    for (x, y) in [(10, 784), (1035, 784)] {
      #expect(try isRed(shared, x: x, y: y) == isRed(composer, x: x, y: y))
    }
    #expect(try isRed(composer, x: 10, y: 784) != isRed(composer, x: 1035, y: 784))
  }

  /// Files past the in-memory cap (ProRAW-sized PNGs and TIFFs) downsample
  /// from disk instead of being refused.
  @Test func largeImageFilesDownsampleFromDisk() throws {
    let file = FileManager.default.temporaryDirectory.appending(component: "\(UUID().uuidString).tiff")
    defer { try? FileManager.default.removeItem(at: file) }
    let context = try context(width: 3200, height: 2400)
    context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 3200, height: 2400))
    try encode(try #require(context.makeImage()), as: .tiff).write(to: file)
    #expect(try #require(file.resourceValues(forKeys: [.fileSizeKey]).fileSize) > SharedImageEncoder.maxSourceBytes)

    let jpeg = try #require(SharedImageEncoder.jpeg(contentsOf: file))
    #expect(try pixelSize(jpeg) == [SharedImageEncoder.maxPixelSize, 1176])
  }

  @Test func imageFilesPastTheFileCapAreRefused() throws {
    let file = FileManager.default.temporaryDirectory.appending(component: "\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: file) }
    try encode(try noise(width: 64, height: 48), as: .png).write(to: file)
    let handle = try FileHandle(forWritingTo: file)
    defer { try? handle.close() }
    // Sparse: grows the reported size without writing the bytes.
    // A fresh URL each time: a URL caches the size it read.
    try handle.truncate(atOffset: UInt64(SharedImageEncoder.maxSourceFileBytes))
    #expect(SharedImageEncoder.jpeg(contentsOf: URL(filePath: file.path())) != nil)
    try handle.truncate(atOffset: UInt64(SharedImageEncoder.maxSourceFileBytes + 1))
    #expect(SharedImageEncoder.jpeg(contentsOf: URL(filePath: file.path())) == nil)
  }
}

@MainActor
struct ShareInboxFeatureTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "kit", password: "secret")
  private let project = OpenCodeProject(id: "proj", name: "Work", directory: "/work")
  private let other = OpenCodeProject(id: "proj_other", name: "Other", directory: "/other")
  private let current = OpenCodeSession(
    id: "ses_current", title: "Current", projectID: "proj", directory: "/work", updatedAt: Date(timeIntervalSince1970: 30)
  )
  private let target = OpenCodeSession(
    id: "ses_target", title: "Target", projectID: "proj_other", directory: "/other", updatedAt: Date(timeIntervalSince1970: 20)
  )
  private let screenshot = ReceivedShare.Image(id: UUID(1), data: Data([0xFF, 0xD8]), mime: "image/jpeg")

  private func share(
    _ target: ShareHandoff.Target, text: String, images: [ReceivedShare.Image] = [], at seconds: TimeInterval
  ) -> ReceivedShare {
    ReceivedShare(
      handoff: .init(
        id: UUID(), createdAt: Date(timeIntervalSince1970: seconds), serverID: server.persistenceID,
        target: target, text: text,
        images: images.map { .init(id: $0.id, fileName: "x.jpg", mime: $0.mime) }
      ),
      images: images
    )
  }

  private func home() -> HomeFeature.State {
    var state = HomeFeature.State(server: server, snapshot: .init(
      projects: [project, other], sessions: [current, target], activeSessionIDs: []
    ))
    state.transcriptCache = [current.id: [], target.id: []]
    state.sessionDetail = state.makeDetail(for: current, cachedItems: [])
    state.sessionDetail?.draft = "Typed already"
    return state
  }

  private func makeStore(_ state: HomeFeature.State) -> TestStoreOf<HomeFeature> {
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in }
      $0.openCodeClient.uploadFile = { _, _, fileURL, _ in
        AsyncThrowingStream { continuation in
          continuation.yield(.finished(path: "/tmp/\(fileURL.lastPathComponent)"))
          continuation.finish()
        }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  @Test func shareOpensItsSessionWithTheItemsInTheComposer() async {
    let store = makeStore(home())
    await store.send(.sharesReceived([
      share(.session(id: target.id, projectID: other.id), text: "What’s wrong here?", images: [screenshot], at: 100),
    ]))
    await store.receive(\.sessionTapped)
    #expect(store.state.sessionDetail?.session?.id == target.id)
    #expect(store.state.sessionDetail?.draft == "What’s wrong here?")
    #expect(store.state.sessionDetail?.pendingAttachments == [
      OpenCodeOutgoingAttachment(id: screenshot.id, data: screenshot.data, mime: "image/jpeg"),
    ])
    #expect(store.state.sharedDrafts.isEmpty)
    await store.finish()
  }

  @Test func shareForTheOpenSessionKeepsWhatWasTyped() async {
    let store = makeStore(home())
    let navigationID = store.state.sessionDetail?.navigationID
    await store.send(.sharesReceived([share(.session(id: current.id, projectID: project.id), text: "https://example.com", at: 100)]))
    await store.receive(\.sessionTapped)
    #expect(store.state.sessionDetail?.navigationID == navigationID)
    #expect(store.state.sessionDetail?.draft == "Typed already\n\nhttps://example.com")
    await store.finish()
  }

  @Test func multipleSharesOpenTheNewestAndHoldTheRestForTheirSessions() async {
    let store = makeStore(home())
    await store.send(.sharesReceived([
      share(.session(id: target.id, projectID: other.id), text: "first", images: [screenshot], at: 100),
      share(.newSession(projectID: other.id), text: "second", at: 110),
      share(.newSession(projectID: other.id), text: "third", at: 120),
    ]))
    #expect(store.state.sessionDetail?.isDraft == true)
    #expect(store.state.sessionDetail?.draftProject == other)
    #expect(store.state.sessionDetail?.draft == "second\n\nthird")
    #expect(store.state.sharedDrafts.keys.map { $0 } == [.session(target.id)])

    await store.send(.sessionTapped(target.id))
    #expect(store.state.sessionDetail?.draft == "first")
    #expect(store.state.sessionDetail?.pendingAttachments.map(\.id) == [screenshot.id])
    #expect(store.state.sharedDrafts.isEmpty)
    await store.finish()
  }

  @Test func shareForADeletedSessionStartsANewSessionInItsProject() async {
    let store = makeStore(home())
    await store.send(.sharesReceived([share(.session(id: "ses_gone", projectID: other.id), text: "still useful", at: 100)]))
    #expect(store.state.sessionDetail?.isDraft == true)
    #expect(store.state.sessionDetail?.draftProject == other)
    #expect(store.state.sessionDetail?.draft == "still useful")
    await store.finish()
  }

  @Test func publishedTargetsFollowTheDrawerWithoutSecrets() throws {
    var state = home()
    state.$pinnedSessionKeys.withLock { $0 = [state.sessionKey(target.id)] }
    defer { state.$pinnedSessionKeys.withLock { $0 = [] } }
    state.search = "no match"
    let targets = state.shareTargetsPublication.targets()
    #expect(targets.serverID == server.persistenceID)
    #expect(targets.serverName == "localhost:4096")
    #expect(targets.lastViewedSessionID == current.id)
    #expect(targets.pinned.map(\.id) == [target.id])
    #expect(targets.pinned.first?.projectName == "Other")
    #expect(targets.recents.map(\.id) == [current.id])
    #expect(targets.newSessionProject == .init(id: project.id, name: "Work", directory: "/work"))
    #expect(targets.projects?.map(\.id) == [project.id, other.id])
    #expect(targets.pinned.first?.directory == "/other")
    let encoded = String(decoding: try JSONEncoder().encode(targets), as: UTF8.self)
    #expect(!encoded.contains(server.password))
  }

  @Test func appConsumesSharesOnActivationAndRoutesThemToTheOpenServer() async {
    let persisted = AppFeature.State()
    persisted.$savedServer.withLock { $0 = server }
    persisted.$savedServers.withLock { $0 = [server] }
    persisted.$cachedHomeSnapshots.withLock {
      $0[server.persistenceID] = CachedHomeSnapshot(serverID: server.persistenceID, snapshot: .init(
        projects: [project, other], sessions: [current, target], activeSessionIDs: []
      ))
    }
    let pending = share(.newSession(projectID: project.id), text: "from Photos", images: [screenshot], at: 100)
    var foreign = share(.newSession(projectID: nil), text: "elsewhere", at: 90)
    foreign.handoff.serverID = "forgotten-server"
    let shares = [foreign, pending]
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.shareInbox.consume = { shares }
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { _ in
        .init(projects: [self.project, self.other], sessions: [self.current, self.target], activeSessionIDs: [])
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.events = { _ in AsyncThrowingStream { $0.finish() } }
    }
    defer {
      persisted.$savedServer.withLock { $0 = nil }
      persisted.$savedServers.withLock { $0 = [] }
      persisted.$cachedHomeSnapshots.withLock { $0 = [:] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.pendingSharesRequested)
    await store.receive(\.sharesReceived)
    await store.receive(\.home.sharesReceived)
    #expect(store.state.shareError != nil)
    #expect(store.state.pendingShares.isEmpty)
    #expect(store.state.home?.sessionDetail?.isDraft == true)
    #expect(store.state.home?.sessionDetail?.draft == "from Photos")
    #expect(store.state.home?.sessionDetail?.pendingAttachments.map(\.id) == [screenshot.id])
    await store.finish()
  }

  @Test func shareWithJSONFilePreservesExistingDraftAndAttachmentsWithoutAutoSending() async {
    var initial = home()
    let existingAttachment = OpenCodeOutgoingAttachment(id: UUID(9), data: Data([0x89, 0x50]), mime: "image/png", name: "existing.png")
    initial.sessionDetail?.pendingAttachments = [existingAttachment]
    let jsonFile = ComposerStagedFile(
      id: UUID(2),
      name: "opencode-diagnostics.txt.json",
      mime: "text/plain",
      size: 27,
      url: URL(filePath: "/nonexistent/ComposerFiles/\(UUID(2).uuidString)/opencode-diagnostics.txt.json")
    )
    let continued = ReceivedShare(
      handoff: .init(
        id: UUID(),
        createdAt: Date(timeIntervalSince1970: 100),
        serverID: server.persistenceID,
        target: .session(id: current.id, projectID: project.id),
        text: "Check this trace",
        files: [.init(id: jsonFile.id, fileName: "file-0", name: jsonFile.name, mime: jsonFile.mime)],
        delivery: .openInComposer
      ),
      images: [],
      files: [jsonFile]
    )
    let store = makeStore(initial)
    await store.send(.sharesReceived([continued]))
    await store.receive(\.sessionTapped)
    #expect(store.state.sessionDetail?.session?.id == current.id)
    #expect(store.state.sessionDetail?.draft == "Typed already\n\nCheck this trace")
    #expect(store.state.sessionDetail?.pendingAttachments == [existingAttachment])
    #expect(store.state.sessionDetail?.pendingFiles == [ComposerFileAttachment(jsonFile)])
    #expect(store.state.sessionDetail?.unstartedUploadIDs == [jsonFile.id])
    #expect(store.state.sessionDetail?.composerFocusRequest == 1)
    #expect(store.state.sessionDetail?.sharedSend == nil)
    #expect(store.state.sessionDetail?.sendAfterUploads == nil)
    await store.finish()
  }
}

@Suite(.serialized)
struct SharedItemLoaderAndActivationTests {
  /// Evaluates the embedded share extension's `NSExtensionActivationRule`
  /// against synthetic `extensionItems` attachment representations.
  private func activationRulePredicate() throws -> NSPredicate {
    let appex = try #require(Bundle.main.builtInPlugInsURL?.appending(component: "OpenCodeShare.appex"))
    let attributes = try #require(Bundle(url: appex)?.object(forInfoDictionaryKey: "NSExtension") as? [String: Any])
    let rule = try #require((attributes["NSExtensionAttributes"] as? [String: Any])?["NSExtensionActivationRule"] as? String)
    #expect(rule != "TRUEPREDICATE")
    return NSPredicate(format: rule)
  }

  private func matches(_ predicate: NSPredicate, attachments: [[String]]) -> Bool {
    let representation: [String: Any] = [
      "extensionItems": [[
        "attachments": attachments.map { ["registeredTypeIdentifiers": $0] },
      ]],
    ]
    return predicate.evaluate(with: representation)
  }

  @Test func extensionActivationRuleAcceptsJSONAndFilesWithinBoundsAndRejectsUnsupportedTypes() throws {
    let predicate = try activationRulePredicate()
    // Direct JSON data representation (e.g. ShareLink / Transferable .json without public.file-url).
    #expect(matches(predicate, attachments: [[UTType.json.identifier]]))
    // File-backed JSON from Files / UIActivityViewController.
    #expect(matches(predicate, attachments: [[UTType.json.identifier, UTType.fileURL.identifier, UTType.url.identifier]]))
    // Up to 10 JSON/file attachments are accepted; 11 are rejected.
    #expect(matches(predicate, attachments: Array(repeating: [UTType.json.identifier], count: 10)))
    #expect(!matches(predicate, attachments: Array(repeating: [UTType.json.identifier], count: 11)))
    #expect(!matches(predicate, attachments: Array(repeating: [UTType.fileURL.identifier], count: 11)))
    // Existing image, movie, plain-text, and single web-URL rules hold.
    #expect(matches(predicate, attachments: [[UTType.jpeg.identifier]]))
    #expect(!matches(predicate, attachments: Array(repeating: [UTType.jpeg.identifier], count: 11)))
    #expect(matches(predicate, attachments: [[UTType.quickTimeMovie.identifier]]))
    #expect(matches(predicate, attachments: [[UTType.plainText.identifier]]))
    #expect(matches(predicate, attachments: [[UTType.url.identifier], [UTType.plainText.identifier]]))
    #expect(!matches(predicate, attachments: [[UTType.url.identifier], [UTType.url.identifier]]))
    // Unrelated types and empty items are rejected (never blanket TRUEPREDICATE).
    #expect(!matches(predicate, attachments: [[UTType.vCard.identifier]]))
    #expect(!matches(predicate, attachments: [[UTType.propertyList.identifier]]))
    #expect(!matches(predicate, attachments: []))
  }

  @Test func stagesJSONAcrossFileURLTransferableAndInMemoryRepresentationsWithoutRewritingBytes() async throws {
    // Exact whitespace and key ordering must survive byte-for-byte without decoding/re-encoding.
    let rawJSON = Data("[\n  { \"seq\": 1, \"event\": \"synthetic_probe\" },\n  { \"seq\": 2, \"event\": \"done\" }\n]\n".utf8)
    let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    // 1a. Real Foundation NSItemProvider(contentsOf:) for opencode-diagnostics.txt.json,
    //     where suggestedName is nil, registeredTypeIdentifiers is ["public.json"],
    //     loadFileRepresentation names its temporary copy "JSON.json", and JSON loadItem
    //     exposes the original file NSURL.
    let compoundURL = directory.appending(component: "opencode-diagnostics.txt.json")
    try rawJSON.write(to: compoundURL)
    let contentsProvider = try #require(NSItemProvider(contentsOf: compoundURL))
    #expect(SharedItemLoader.fileType(of: contentsProvider) == UTType.json.identifier)
    guard case let .file(stagedFromContents?) = await SharedItemLoader.load(contentsProvider) else {
      Issue.record("Expected file from contentsOf provider")
      return
    }
    defer { ComposerFileStaging.discard(stagedFromContents.url) }
    #expect(stagedFromContents.name == "opencode-diagnostics.txt.json")
    #expect(stagedFromContents.mime == "text/plain")
    #expect(AttachmentFileType.label(name: stagedFromContents.name, mime: stagedFromContents.mime) == "JSON")
    #expect(try Data(contentsOf: stagedFromContents.url) == rawJSON)

    // 1b. Synthetic file+fileURL provider with explicit public.file-url metadata and nil suggestedName:
    //     content is loaded once via loadFileRepresentation and refined from public.file-url.
    let fileRepCalls = LockIsolated(0)
    let fileAndURLProvider = NSItemProvider()
    fileAndURLProvider.registerFileRepresentation(
      forTypeIdentifier: UTType.json.identifier, fileOptions: [], visibility: .all
    ) { completion in
      fileRepCalls.withValue { $0 += 1 }
      completion(compoundURL, false, nil)
      return nil
    }
    fileAndURLProvider.registerObject(compoundURL as NSURL, visibility: .all)
    #expect(SharedItemLoader.fileType(of: fileAndURLProvider) == UTType.json.identifier)
    guard case let .file(stagedFromFileAndURL?) = await SharedItemLoader.load(fileAndURLProvider) else {
      Issue.record("Expected file from file+fileURL provider")
      return
    }
    defer { ComposerFileStaging.discard(stagedFromFileAndURL.url) }
    #expect(fileRepCalls.value == 1)
    #expect(stagedFromFileAndURL.name == "opencode-diagnostics.txt.json")
    #expect(try Data(contentsOf: stagedFromFileAndURL.url) == rawJSON)

    // 2. Metadata failure on public.file-url must keep the already-staged file without
    //    reloading the JSON content a second time.
    let metadataFailContentCalls = LockIsolated(0)
    let metadataFailProvider = ScriptedItemProvider(
      types: [UTType.json.identifier, UTType.fileURL.identifier],
      fileHandler: { typeID, completion in
        #expect(typeID == UTType.json.identifier)
        metadataFailContentCalls.withValue { $0 += 1 }
        let tempGeneric = directory.appending(component: "JSON.json")
        try? rawJSON.write(to: tempGeneric)
        completion(tempGeneric, nil)
      },
      itemHandler: { typeID, completion in
        #expect(typeID == UTType.fileURL.identifier)
        completion(nil, NSError(domain: NSItemProvider.errorDomain, code: -1))
      }
    )
    guard case let .file(stagedAfterMetadataFailure?) = await SharedItemLoader.load(metadataFailProvider) else {
      Issue.record("Expected staged file even when file-URL metadata fails")
      return
    }
    defer { ComposerFileStaging.discard(stagedAfterMetadataFailure.url) }
    #expect(metadataFailContentCalls.value == 1)
    #expect(stagedAfterMetadataFailure.name == "JSON.json")
    #expect(try Data(contentsOf: stagedAfterMetadataFailure.url) == rawJSON)

    // 3. Provider whose suggestedName has a .txt suffix ("opencode-diagnostics.txt") while exporting
    //    a .json file representation (reproducing the multi-representation Transferable quirk).
    let mismatchedSuggestedProvider = NSItemProvider()
    mismatchedSuggestedProvider.suggestedName = "opencode-diagnostics.txt"
    mismatchedSuggestedProvider.registerFileRepresentation(
      forTypeIdentifier: UTType.json.identifier, fileOptions: [], visibility: .all
    ) { completion in
      completion(compoundURL, false, nil)
      return nil
    }
    guard case let .file(stagedFromMismatched?) = await SharedItemLoader.load(mismatchedSuggestedProvider) else {
      Issue.record("Expected file from mismatched suggestedName provider")
      return
    }
    defer { ComposerFileStaging.discard(stagedFromMismatched.url) }
    #expect(stagedFromMismatched.name == "opencode-diagnostics.txt.json")
    #expect(try Data(contentsOf: stagedFromMismatched.url) == rawJSON)
    // Non-JSON types keep their existing suggestedName without generic UTType extension reconciliation.
    #expect(
      SharedItemLoader.resolvedFileName(
        suggested: "clip.mov",
        fallbackName: "temp.mp4",
        type: UTType.quickTimeMovie.identifier
      ) == "clip.mov"
    )

    // 4. In-memory Data-only provider that also registers plain text: JSON must attach as a file,
    //    never inline into sharedText.
    let dataOnlyProvider = NSItemProvider()
    dataOnlyProvider.suggestedName = "synthetic-events.json"
    dataOnlyProvider.registerDataRepresentation(forTypeIdentifier: UTType.json.identifier, visibility: .all) { completion in
      completion(rawJSON, nil)
      return nil
    }
    dataOnlyProvider.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .all) { completion in
      completion(rawJSON, nil)
      return nil
    }
    guard case let .file(stagedFromData?) = await SharedItemLoader.load(dataOnlyProvider) else {
      Issue.record("Expected file from data-only JSON provider")
      return
    }
    defer { ComposerFileStaging.discard(stagedFromData.url) }
    #expect(stagedFromData.name == "synthetic-events.json")
    #expect(stagedFromData.size == Int64(rawJSON.count))
    #expect(try Data(contentsOf: stagedFromData.url) == rawJSON)

    // 5. Unnamed provider registering [public.data, public.json] in that order: explicit JSON
    //    must win over generic public.data so unnamed Data fallback keeps .json and JSON identity.
    let genericDataCalls = LockIsolated(0)
    let jsonDataCalls = LockIsolated(0)
    let dataThenJSONProvider = ScriptedItemProvider(
      types: [UTType.data.identifier, UTType.json.identifier],
      fileHandler: { _, completion in
        completion(nil, NSError(domain: NSItemProvider.errorDomain, code: -1))
      },
      dataHandler: { typeID, completion in
        if typeID == UTType.data.identifier {
          genericDataCalls.withValue { $0 += 1 }
        } else if typeID == UTType.json.identifier {
          jsonDataCalls.withValue { $0 += 1 }
        }
        completion(rawJSON, nil)
      }
    )
    #expect(dataThenJSONProvider.registeredTypeIdentifiers == [UTType.data.identifier, UTType.json.identifier])
    #expect(SharedItemLoader.fileType(of: dataThenJSONProvider) == UTType.json.identifier)
    guard case let .file(stagedFromDataThenJSON?) = await SharedItemLoader.load(dataThenJSONProvider) else {
      Issue.record("Expected file from [public.data, public.json] provider")
      return
    }
    defer { ComposerFileStaging.discard(stagedFromDataThenJSON.url) }
    #expect(genericDataCalls.value == 0)
    #expect(jsonDataCalls.value == 1)
    #expect(stagedFromDataThenJSON.name == "file.json")
    #expect(AttachmentFileType.label(name: stagedFromDataThenJSON.name, mime: stagedFromDataThenJSON.mime) == "JSON")
    #expect(stagedFromDataThenJSON.size == Int64(rawJSON.count))
    #expect(try Data(contentsOf: stagedFromDataThenJSON.url) == rawJSON)

    // 6. Bare file-URL provider (public.file-url + public.url only, as NSURL object registration produces).
    let bareURLProvider = NSItemProvider(object: compoundURL as NSURL)
    guard case let .file(stagedFromBareURL?) = await SharedItemLoader.load(bareURLProvider) else {
      Issue.record("Expected file from bare file-URL provider")
      return
    }
    defer { ComposerFileStaging.discard(stagedFromBareURL.url) }
    #expect(stagedFromBareURL.name == "opencode-diagnostics.txt.json")
    #expect(try Data(contentsOf: stagedFromBareURL.url) == rawJSON)
  }

  @Test func rejectsOversizedAndNonRegularFilesTerminallyWithoutFallbackOrResidualStagedFiles() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let baselineFolders = Set((try? FileManager.default.contentsOfDirectory(atPath: ComposerFileStaging.directory.path)) ?? [])

    // Create a sparse file of ShareSender.maximumFileBytes + 1 bytes (zero physical blocks on APFS).
    let oversizedURL = directory.appending(component: "oversized.json")
    FileManager.default.createFile(atPath: oversizedURL.path, contents: nil)
    let handle = try FileHandle(forWritingTo: oversizedURL)
    try handle.truncate(atOffset: UInt64(ShareSender.maximumFileBytes) + 1)
    try handle.close()
    #expect(ComposerFileStaging.regularFileSize(of: oversizedURL) == ShareSender.maximumFileBytes + 1)

    // 1. Oversized file representation stops immediately without calling fileURL, data, or item fallbacks.
    let fileRepCalls = LockIsolated(0)
    let fallbackCalls = LockIsolated(0)
    let oversizedFileRepProvider = ScriptedItemProvider(
      types: [UTType.json.identifier, UTType.fileURL.identifier],
      fileHandler: { _, completion in
        fileRepCalls.withValue { $0 += 1 }
        completion(oversizedURL, nil)
      },
      dataHandler: { _, completion in
        fallbackCalls.withValue { $0 += 1 }
        completion(Data("{}".utf8), nil)
      },
      itemHandler: { _, completion in
        fallbackCalls.withValue { $0 += 1 }
        completion(oversizedURL as NSURL, nil)
      }
    )
    guard case .file(nil) = await SharedItemLoader.load(oversizedFileRepProvider) else {
      Issue.record("Expected .file(nil) for oversized file representation")
      return
    }
    #expect(fileRepCalls.value == 1)
    #expect(fallbackCalls.value == 0)
    #expect(FileManager.default.fileExists(atPath: oversizedURL.path))

    // 2. Oversized file-URL fallback (when file representation is unavailable) stops immediately
    //    without calling data or item fallbacks.
    let fileURLCalls = LockIsolated(0)
    let afterFileURLFallbackCalls = LockIsolated(0)
    let oversizedFileURLFallbackProvider = ScriptedItemProvider(
      types: [UTType.json.identifier, UTType.fileURL.identifier],
      fileHandler: { _, completion in
        completion(nil, NSError(domain: NSItemProvider.errorDomain, code: -1))
      },
      dataHandler: { _, completion in
        afterFileURLFallbackCalls.withValue { $0 += 1 }
        completion(Data("{}".utf8), nil)
      },
      itemHandler: { typeID, completion in
        if typeID == UTType.fileURL.identifier {
          fileURLCalls.withValue { $0 += 1 }
          completion(oversizedURL as NSURL, nil)
        } else {
          afterFileURLFallbackCalls.withValue { $0 += 1 }
          completion(Data("{}".utf8) as NSData, nil)
        }
      }
    )
    guard case .file(nil) = await SharedItemLoader.load(oversizedFileURLFallbackProvider) else {
      Issue.record("Expected .file(nil) for oversized file-URL fallback")
      return
    }
    #expect(fileURLCalls.value == 1)
    #expect(afterFileURLFallbackCalls.value == 0)

    // 3. Oversized Data representation stops immediately without falling back to loadItem.
    let oversizedData = Data(count: Int(ShareSender.maximumFileBytes) + 1)
    let dataRepCalls = LockIsolated(0)
    let itemAfterDataCalls = LockIsolated(0)
    let oversizedDataProvider = ScriptedItemProvider(
      types: [UTType.json.identifier],
      fileHandler: { _, completion in
        completion(nil, NSError(domain: NSItemProvider.errorDomain, code: -1))
      },
      dataHandler: { _, completion in
        dataRepCalls.withValue { $0 += 1 }
        completion(oversizedData, nil)
      },
      itemHandler: { _, completion in
        itemAfterDataCalls.withValue { $0 += 1 }
        completion(oversizedData as NSData, nil)
      }
    )
    guard case .file(nil) = await SharedItemLoader.load(oversizedDataProvider) else {
      Issue.record("Expected .file(nil) for oversized Data representation")
      return
    }
    #expect(dataRepCalls.value == 1)
    #expect(itemAfterDataCalls.value == 0)

    // 4. Oversized loadItem Data is rejected before any URL/archive decode or disk write.
    let itemOnlyCalls = LockIsolated(0)
    let oversizedItemProvider = ScriptedItemProvider(
      types: [UTType.json.identifier],
      fileHandler: { _, completion in
        completion(nil, NSError(domain: NSItemProvider.errorDomain, code: -1))
      },
      dataHandler: { _, completion in
        completion(nil, NSError(domain: NSItemProvider.errorDomain, code: -1))
      },
      itemHandler: { _, completion in
        itemOnlyCalls.withValue { $0 += 1 }
        completion(oversizedData as NSData, nil)
      }
    )
    guard case .file(nil) = await SharedItemLoader.load(oversizedItemProvider) else {
      Issue.record("Expected .file(nil) for oversized loadItem Data")
      return
    }
    #expect(itemOnlyCalls.value == 1)

    // 5. Bare file-URL provider (urlOrFile) rejects an oversized file with .file(nil) skipped semantics.
    let bareOversizedProvider = NSItemProvider(object: oversizedURL as NSURL)
    guard case .file(nil) = await SharedItemLoader.load(bareOversizedProvider) else {
      Issue.record("Expected .file(nil) for bare oversized file URL")
      return
    }
    #expect(FileManager.default.fileExists(atPath: oversizedURL.path))

    // 6. Symlink to oversized target and symlink to small target are both rejected terminally
    //    before copying (regular files only), without fallback or mutating source/target.
    let smallSourceURL = directory.appending(component: "small.json")
    try Data("{}".utf8).write(to: smallSourceURL)
    let oversizedSymlinkURL = directory.appending(component: "oversized-link.json")
    let smallSymlinkURL = directory.appending(component: "small-link.json")
    try FileManager.default.createSymbolicLink(at: oversizedSymlinkURL, withDestinationURL: oversizedURL)
    try FileManager.default.createSymbolicLink(at: smallSymlinkURL, withDestinationURL: smallSourceURL)
    #expect(ComposerFileStaging.regularFileSize(of: oversizedSymlinkURL) == nil)
    #expect(ComposerFileStaging.regularFileSize(of: smallSymlinkURL) == nil)

    for symlinkURL in [oversizedSymlinkURL, smallSymlinkURL] {
      let symlinkFallbackCalls = LockIsolated(0)
      let symlinkProvider = ScriptedItemProvider(
        types: [UTType.json.identifier, UTType.fileURL.identifier],
        fileHandler: { _, completion in
          completion(symlinkURL, nil)
        },
        dataHandler: { _, completion in
          symlinkFallbackCalls.withValue { $0 += 1 }
          completion(Data("{}".utf8), nil)
        },
        itemHandler: { _, completion in
          symlinkFallbackCalls.withValue { $0 += 1 }
          completion(symlinkURL as NSURL, nil)
        }
      )
      guard case .file(nil) = await SharedItemLoader.load(symlinkProvider) else {
        Issue.record("Expected .file(nil) for symlink \(symlinkURL.lastPathComponent)")
        return
      }
      #expect(symlinkFallbackCalls.value == 0)

      let bareSymlinkProvider = NSItemProvider(object: symlinkURL as NSURL)
      guard case .file(nil) = await SharedItemLoader.load(bareSymlinkProvider) else {
        Issue.record("Expected .file(nil) for bare symlink \(symlinkURL.lastPathComponent)")
        return
      }
    }
    #expect(FileManager.default.fileExists(atPath: oversizedSymlinkURL.path))
    #expect(FileManager.default.fileExists(atPath: smallSymlinkURL.path))
    #expect(FileManager.default.fileExists(atPath: oversizedURL.path))
    #expect(FileManager.default.fileExists(atPath: smallSourceURL.path))

    // 7. Directory with nested content is rejected terminally without recursive copy or fallback.
    let directoryAttachmentURL = directory.appending(component: "folder.json", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directoryAttachmentURL, withIntermediateDirectories: true)
    let nestedFileURL = directoryAttachmentURL.appending(component: "nested.json")
    try Data("{\"nested\":true}".utf8).write(to: nestedFileURL)
    #expect(ComposerFileStaging.regularFileSize(of: directoryAttachmentURL) == nil)

    let dirFallbackCalls = LockIsolated(0)
    let dirProvider = ScriptedItemProvider(
      types: [UTType.json.identifier, UTType.fileURL.identifier],
      fileHandler: { _, completion in
        completion(directoryAttachmentURL, nil)
      },
      dataHandler: { _, completion in
        dirFallbackCalls.withValue { $0 += 1 }
        completion(Data("{}".utf8), nil)
      },
      itemHandler: { _, completion in
        dirFallbackCalls.withValue { $0 += 1 }
        completion(directoryAttachmentURL as NSURL, nil)
      }
    )
    guard case .file(nil) = await SharedItemLoader.load(dirProvider) else {
      Issue.record("Expected .file(nil) for directory attachment")
      return
    }
    #expect(dirFallbackCalls.value == 0)
    let bareDirProvider = NSItemProvider(object: directoryAttachmentURL as NSURL)
    guard case .file(nil) = await SharedItemLoader.load(bareDirProvider) else {
      Issue.record("Expected .file(nil) for bare directory URL")
      return
    }
    #expect(FileManager.default.fileExists(atPath: nestedFileURL.path))

    let remainingFolders = Set((try? FileManager.default.contentsOfDirectory(atPath: ComposerFileStaging.directory.path)) ?? [])
    #expect(remainingFolders.subtracting(baselineFolders).isEmpty)
  }

  @Test func cancellingTaskDuringDelayedProviderCallbackCleansUpWithoutStagingOrFallback() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let baselineFolders = Set((try? FileManager.default.contentsOfDirectory(atPath: ComposerFileStaging.directory.path)) ?? [])

    let sourceURL = directory.appending(component: "delayed.json")
    let payload = Data("{\"delayed\":true}\n".utf8)
    try payload.write(to: sourceURL)

    let (startedStream, startedContinuation) = AsyncStream<Void>.makeStream()
    let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()
    let (finishedStream, finishedContinuation) = AsyncStream<Void>.makeStream()
    let fallbackCalls = LockIsolated(0)
    let progressBox = LockIsolated<Progress?>(nil)

    let delayedProvider = ScriptedItemProvider(
      types: [UTType.json.identifier, UTType.fileURL.identifier],
      fileHandler: { _, completion in
        startedContinuation.yield()
        Task.detached {
          var iterator = releaseStream.makeAsyncIterator()
          _ = await iterator.next()
          completion(sourceURL, nil)
          finishedContinuation.yield()
        }
      },
      dataHandler: { _, completion in
        fallbackCalls.withValue { $0 += 1 }
        completion(payload, nil)
      },
      itemHandler: { _, completion in
        fallbackCalls.withValue { $0 += 1 }
        completion(sourceURL as NSURL, nil)
      },
      onProgressCreated: { progress in
        progressBox.setValue(progress)
      }
    )

    let loadTask = Task {
      await SharedItemLoader.load(delayedProvider)
    }

    var startedIterator = startedStream.makeAsyncIterator()
    _ = await startedIterator.next()

    // Cancel the actual caller Task while the provider callback is still in flight.
    loadTask.cancel()
    let loaded = await loadTask.value
    guard case .file(nil) = loaded else {
      Issue.record("Expected cancelled loadTask to return .file(nil)")
      return
    }
    #expect(progressBox.value?.isCancelled == true)

    // Now release the delayed provider callback after the caller Task has already cancelled and returned.
    releaseContinuation.yield()
    var finishedIterator = finishedStream.makeAsyncIterator()
    _ = await finishedIterator.next()

    #expect(fallbackCalls.value == 0)
    #expect(FileManager.default.fileExists(atPath: sourceURL.path))
    #expect(try Data(contentsOf: sourceURL) == payload)
    let remainingFolders = Set((try? FileManager.default.contentsOfDirectory(atPath: ComposerFileStaging.directory.path)) ?? [])
    #expect(remainingFolders.subtracting(baselineFolders).isEmpty)
  }

  @Test func preservesImageMovieWebURLAndPlainTextPrecedenceAndFileBounds() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    // Unnamed movie loads via loadFileRepresentation only, never calling loadItem to probe for a filename.
    let movieURL = directory.appending(component: "clip.mov")
    try Data([0x00, 0x00, 0x00, 0x14]).write(to: movieURL)
    let movieFileCalls = LockIsolated(0)
    let movieItemCalls = LockIsolated(0)
    let movieProvider = ScriptedItemProvider(
      types: [UTType.quickTimeMovie.identifier],
      fileHandler: { _, completion in
        movieFileCalls.withValue { $0 += 1 }
        completion(movieURL, nil)
      },
      itemHandler: { _, completion in
        movieItemCalls.withValue { $0 += 1 }
        completion(movieURL as NSURL, nil)
      }
    )
    guard case let .file(stagedMovie?) = await SharedItemLoader.load(movieProvider) else {
      Issue.record("Expected movie to stage as file")
      return
    }
    defer { ComposerFileStaging.discard(stagedMovie.url) }
    #expect(movieFileCalls.value == 1)
    #expect(movieItemCalls.value == 0)
    #expect(stagedMovie.name == "clip.mov")

    let webProvider = NSItemProvider(object: URL(string: "https://opencode.ai/docs")! as NSURL)
    #expect(SharedItemLoader.fileType(of: webProvider) == nil)
    guard case let .text(webText?) = await SharedItemLoader.load(webProvider) else {
      Issue.record("Expected web URL to load as text")
      return
    }
    #expect(webText == "https://opencode.ai/docs")

    // Direct String/Data web URLs over 64 KiB are not capped by the file-URL archive metadata bound.
    let longWebURLString = "https://opencode.ai/docs?q=" + String(repeating: "a", count: 70_000)
    let longWebStringProvider = ScriptedItemProvider(
      types: [UTType.url.identifier],
      itemHandler: { _, completion in
        completion(longWebURLString as NSString, nil)
      }
    )
    guard case let .text(longWebText?) = await SharedItemLoader.load(longWebStringProvider) else {
      Issue.record("Expected long direct web URL to load as text")
      return
    }
    #expect(longWebText == longWebURLString)

    let plainProvider = NSItemProvider(object: "Plain note without file extension" as NSString)
    #expect(SharedItemLoader.fileType(of: plainProvider) == nil)
    guard case let .text(plainText?) = await SharedItemLoader.load(plainProvider) else {
      Issue.record("Expected plain text to stay text")
      return
    }
    #expect(plainText == "Plain note without file extension")

    // When the file limit is reached (canAddFile: false), JSON/file providers report .file(nil)
    // so ShareModel increments skippedFileCount without staging.
    let jsonProvider = NSItemProvider()
    jsonProvider.registerDataRepresentation(forTypeIdentifier: UTType.json.identifier, visibility: .all) { completion in
      completion(Data("{}".utf8), nil)
      return nil
    }
    guard case .file(nil) = await SharedItemLoader.load(jsonProvider, canAddFile: false) else {
      Issue.record("Expected .file(nil) when file limit is reached")
      return
    }
  }
}

nonisolated private final class ScriptedItemProvider: NSItemProvider, @unchecked Sendable {
  private let types: [String]
  private let fileHandler: (@Sendable (String, @escaping @Sendable (URL?, (any Error)?) -> Void) -> Void)?
  private let dataHandler: (@Sendable (String, @escaping @Sendable (Data?, (any Error)?) -> Void) -> Void)?
  private let itemHandler: (@Sendable (String, @escaping NSItemProvider.CompletionHandler) -> Void)?
  private let onProgressCreated: (@Sendable (Progress) -> Void)?

  init(
    types: [String],
    fileHandler: (@Sendable (String, @escaping @Sendable (URL?, (any Error)?) -> Void) -> Void)? = nil,
    dataHandler: (@Sendable (String, @escaping @Sendable (Data?, (any Error)?) -> Void) -> Void)? = nil,
    itemHandler: (@Sendable (String, @escaping NSItemProvider.CompletionHandler) -> Void)? = nil,
    onProgressCreated: (@Sendable (Progress) -> Void)? = nil
  ) {
    self.types = types
    self.fileHandler = fileHandler
    self.dataHandler = dataHandler
    self.itemHandler = itemHandler
    self.onProgressCreated = onProgressCreated
    super.init()
  }

  override var registeredTypeIdentifiers: [String] { types }

  override func hasItemConformingToTypeIdentifier(_ typeIdentifier: String) -> Bool {
    guard let target = UTType(typeIdentifier) else { return types.contains(typeIdentifier) }
    return types.contains { UTType($0)?.conforms(to: target) == true }
  }

  override func loadFileRepresentation(
    forTypeIdentifier typeIdentifier: String,
    completionHandler: @escaping @Sendable (URL?, (any Error)?) -> Void
  ) -> Progress {
    let progress = Progress(totalUnitCount: 1)
    onProgressCreated?(progress)
    if let fileHandler {
      fileHandler(typeIdentifier, completionHandler)
    } else {
      completionHandler(nil, NSError(domain: NSItemProvider.errorDomain, code: -1))
    }
    return progress
  }

  override func loadDataRepresentation(
    forTypeIdentifier typeIdentifier: String,
    completionHandler: @escaping @Sendable (Data?, (any Error)?) -> Void
  ) -> Progress {
    let progress = Progress(totalUnitCount: 1)
    onProgressCreated?(progress)
    if let dataHandler {
      dataHandler(typeIdentifier, completionHandler)
    } else {
      completionHandler(nil, NSError(domain: NSItemProvider.errorDomain, code: -1))
    }
    return progress
  }

  override func loadItem(
    forTypeIdentifier typeIdentifier: String,
    options: [AnyHashable: Any]? = nil,
    completionHandler: NSItemProvider.CompletionHandler? = nil
  ) {
    guard let completionHandler else { return }
    if let itemHandler {
      itemHandler(typeIdentifier, completionHandler)
    } else {
      completionHandler(nil, NSError(domain: NSItemProvider.errorDomain, code: -1))
    }
  }
}
