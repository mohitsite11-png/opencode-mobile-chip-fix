import AVFoundation
import ComposableArchitecture
import Photos
import Synchronization
import UIKit

/// How much of the photo library the app may read.
nonisolated enum PhotoLibraryAccess: Equatable, Sendable {
  case notDetermined
  /// Every photo.
  case full
  /// Only the photos the person picked (iOS's limited library).
  case limited
  case denied

  var canRead: Bool { self == .full || self == .limited }
}

/// One photo or video in the library, by its local identifier.
nonisolated struct LibraryPhoto: Hashable, Identifiable, Sendable {
  let id: String
  var created: Date?
  var modified: Date? = nil
  /// Non-nil for video assets (`PHAssetMediaType.video`); its duration in seconds.
  var videoDuration: TimeInterval? = nil

  var isVideo: Bool { videoDuration != nil }
  var formattedDuration: String? { videoDuration.map(Self.formatDuration) }

  static func formatDuration(_ seconds: TimeInterval) -> String {
    guard seconds.isFinite else { return "0:00" }
    let total = max(0, Int(seconds.rounded()))
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let secs = total % 60
    if hours > 0 {
      return String(format: "%d:%02d:%02d", hours, minutes, secs)
    }
    return String(format: "%d:%02d", minutes, secs)
  }
}

/// The photo library for the New Plus Menu's grid and recent strip
/// (OC-354): access, the newest photos, thumbnails, and the full image to
/// attach. The grid and strip read it; nothing else touches PhotoKit.
nonisolated struct PhotoLibraryClient: Sendable {
  var access: @Sendable () -> PhotoLibraryAccess
  /// Asks for read access if it was never asked; returns what it is now.
  var requestAccess: @Sendable () async -> PhotoLibraryAccess
  /// The newest photos, newest first.
  var recent: @Sendable (_ limit: Int) async -> [LibraryPhoto]
  /// A thumbnail at least `side` points square, or nil. `onDegraded` receives
  /// any opportunistic low-resolution preview before the full thumbnail lands.
  var thumbnail: @Sendable (_ id: String, _ side: CGFloat, _ scale: CGFloat, _ onDegraded: (@Sendable (UIImage) -> Void)?) async -> UIImage?
  /// Stops any active PhotoKit thumbnail preheating and drops cached assets.
  var stopCaching: @Sendable () -> Void = {}
  /// The image's data, as stored (HEIC or JPEG), for an attachment.
  var imageData: @Sendable (_ id: String) async -> Data?
  /// Resolves a selected video's original for local playback; unavailable assets keep their poster.
  var playerItem: @MainActor @Sendable (_ id: String) async -> AVPlayerItem? = { _ in nil }
  /// Ticks whenever the library changes (a limited selection edited too).
  var changes: @Sendable () -> AsyncStream<Void>
  /// Lets the person choose which photos a limited library shares.
  var manageLimitedSelection: @MainActor @Sendable () -> Void
}

/// Serializes PhotoKit asset cache state, preheat start/stop, and lifecycle
/// generation under a single lock so `stopCaching()` cannot race `fetchRecent`.
nonisolated final class PhotoCacheGate<Asset: Sendable>: Sendable {
  private struct State {
    var generation: UInt64 = 0
    var assets: [String: Asset] = [:]
  }

  private let state = Mutex(State())
  private let stopAll: @Sendable () -> Void
  private let startWarmup: @Sendable ([Asset], CGFloat) -> Void

  init(
    stopAll: @escaping @Sendable () -> Void,
    startWarmup: @escaping @Sendable ([Asset], CGFloat) -> Void
  ) {
    self.stopAll = stopAll
    self.startWarmup = startWarmup
  }

  func currentGeneration() -> UInt64 {
    state.withLock { $0.generation }
  }

  func isCurrent(_ expectedGeneration: UInt64) -> Bool {
    state.withLock { $0.generation == expectedGeneration }
  }

  func cachedAsset(_ id: String) -> Asset? {
    state.withLock { $0.assets[id] }
  }

  func commit(
    expectedGeneration: UInt64,
    assetsByID: [String: Asset],
    warmupAssets: [Asset],
    scale: CGFloat
  ) -> Bool {
    state.withLock { current in
      guard !Task.isCancelled, current.generation == expectedGeneration else { return false }
      current.assets = assetsByID
      stopAll()
      if !warmupAssets.isEmpty {
        startWarmup(warmupAssets, scale)
      }
      return true
    }
  }

  func stopCaching() {
    state.withLock { current in
      current.generation &+= 1
      current.assets.removeAll()
      stopAll()
    }
  }
}

/// A PhotoKit manager made on first use: until access is granted and a fetch
/// or thumbnail needs it, nothing touches PhotoKit (stopping is a no-op).
nonisolated final class LazyPhotoManager<Manager: AnyObject>: @unchecked Sendable {
  private let lock = NSLock()
  private var made: Manager?
  private let make: @Sendable () -> Manager

  init(_ make: @escaping @Sendable () -> Manager) {
    self.make = make
  }

  /// The manager if one was made, without making it.
  var existing: Manager? {
    lock.lock()
    defer { lock.unlock() }
    return made
  }

  /// The manager, made now if it wasn't yet.
  func ensure() -> Manager {
    lock.lock()
    defer { lock.unlock() }
    if let made { return made }
    let manager = make()
    made = manager
    return manager
  }
}

nonisolated private final class LivePhotoLibrary: @unchecked Sendable {
  static let maxCachedAssets = 300
  static let warmupCount = 36

  private let manager: LazyPhotoManager<PHCachingImageManager>
  private let cache: PhotoCacheGate<PHAsset>
  private let memoryObserver = Mutex<NSObjectProtocol?>(nil)

  init(makeManager: @escaping @Sendable () -> PHCachingImageManager) {
    let manager = LazyPhotoManager(makeManager)
    self.manager = manager
    self.cache = PhotoCacheGate(
      stopAll: {
        manager.existing?.stopCachingImagesForAllAssets()
      },
      startWarmup: { warmupAssets, scale in
        let cacheOptions = PHImageRequestOptions()
        cacheOptions.deliveryMode = .opportunistic
        cacheOptions.resizeMode = .fast
        let pixelSide = 140 * max(scale, 1)
        manager.ensure().startCachingImages(
          for: warmupAssets,
          targetSize: CGSize(width: pixelSide, height: pixelSide),
          contentMode: .aspectFill,
          options: cacheOptions
        )
      }
    )
  }

  deinit {
    if let observer = memoryObserver.withLock({ $0 }) {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  private func installMemoryObserverIfNeeded() {
    memoryObserver.withLock { observer in
      guard observer == nil else { return }
      observer = NotificationCenter.default.addObserver(
        forName: UIApplication.didReceiveMemoryWarningNotification,
        object: nil,
        queue: nil
      ) { [weak self] _ in
        self?.stopCaching()
      }
    }
  }

  func beginFetch() -> UInt64 {
    installMemoryObserverIfNeeded()
    return cache.currentGeneration()
  }

  func stopCaching() {
    cache.stopCaching()
    if let observer = memoryObserver.withLock({ current -> NSObjectProtocol? in
      defer { current = nil }
      return current
    }) {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  @concurrent func fetchRecent(limit: Int, scale: CGFloat, expectedGeneration: UInt64) async -> [LibraryPhoto] {
    guard !Task.isCancelled, cache.isCurrent(expectedGeneration) else { return [] }
    let boundedLimit = min(max(limit, 0), Self.maxCachedAssets)
    let options = PHFetchOptions()
    options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
    options.predicate = NSPredicate(
      format: "mediaType == %d || mediaType == %d",
      PHAssetMediaType.image.rawValue,
      PHAssetMediaType.video.rawValue
    )
    options.fetchLimit = boundedLimit
    let result = PHAsset.fetchAssets(with: options)
    var photos: [LibraryPhoto] = []
    var assetsByID: [String: PHAsset] = [:]
    var warmupAssets: [PHAsset] = []
    photos.reserveCapacity(result.count)
    assetsByID.reserveCapacity(result.count)
    result.enumerateObjects { asset, index, _ in
      let id = asset.localIdentifier
      let duration: TimeInterval? = asset.mediaType == .video ? max(asset.duration, 0) : nil
      photos.append(
        LibraryPhoto(
          id: id,
          created: asset.creationDate,
          modified: asset.modificationDate,
          videoDuration: duration
        )
      )
      assetsByID[id] = asset
      if index < Self.warmupCount { warmupAssets.append(asset) }
    }
    guard cache.commit(
      expectedGeneration: expectedGeneration,
      assetsByID: assetsByID,
      warmupAssets: warmupAssets,
      scale: scale
    ) else {
      return []
    }
    return photos
  }

  @concurrent func resolveAsset(_ id: String) async -> PHAsset? {
    if let cached = cache.cachedAsset(id) { return cached }
    return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
  }

  @concurrent func loadThumbnail(
    id: String,
    side: CGFloat,
    scale: CGFloat,
    onDegraded: (@Sendable (UIImage) -> Void)?
  ) async -> UIImage? {
    guard !Task.isCancelled, let asset = await resolveAsset(id), !Task.isCancelled else { return nil }
    let options = PHImageRequestOptions()
    options.deliveryMode = .opportunistic
    options.resizeMode = .fast
    options.isNetworkAccessAllowed = true
    let resolvedScale = max(scale, 1)
    let pixels = CGSize(width: side * resolvedScale, height: side * resolvedScale)
    let manager = self.manager.ensure()
    let gate = OneShotRequestGate<UIImage>()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard gate.arm(continuation) else { return }
        let reqID = manager.requestImage(for: asset, targetSize: pixels, contentMode: .aspectFill, options: options) { image, info in
          let cancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
          let hasError = info?[PHImageErrorKey] != nil
          let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
          if degraded {
            if let image, !cancelled, !hasError, !gate.isCancelled {
              onDegraded?(image)
            }
            return
          }
          gate.finish(image, failed: cancelled || hasError)
        }
        gate.started { manager.cancelImageRequest(reqID) }
      }
    } onCancel: {
      gate.cancel()
    }
  }

  @MainActor func loadPlayerItem(id: String) async -> AVPlayerItem? {
    let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    guard access == .authorized || access == .limited, !Task.isCancelled,
          let asset = await resolveAsset(id), asset.mediaType == .video, !Task.isCancelled else { return nil }
    let options = PHVideoRequestOptions()
    options.isNetworkAccessAllowed = true
    let manager = self.manager.ensure()
    let gate = OneShotRequestGate<PlaybackResult>()
    let result = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard gate.arm(continuation) else { return }
        let request = manager.requestPlayerItem(forVideo: asset, options: options) { @Sendable item, info in
          let failed = (info?[PHImageCancelledKey] as? Bool == true) || info?[PHImageErrorKey] != nil
          gate.finish(item.map { PlaybackResult(item: $0) }, failed: failed)
        }
        gate.started { manager.cancelImageRequest(request) }
      }
    } onCancel: {
      gate.cancel()
    }
    return Task.isCancelled ? nil : result?.item
  }

  /// PhotoKit delivers on an arbitrary queue. Hand the fresh item through the gate
  /// without touching its playback state; only the main-actor consumer uses it.
  nonisolated private struct PlaybackResult: @unchecked Sendable { let item: AVPlayerItem }

  @concurrent func loadImageData(id: String) async -> Data? {
    guard !Task.isCancelled, let asset = await resolveAsset(id), !Task.isCancelled else { return nil }
    let options = PHImageRequestOptions()
    options.isNetworkAccessAllowed = true
    options.deliveryMode = .highQualityFormat
    options.version = .current
    let gate = OneShotRequestGate<Data>()
    if asset.mediaType == .video {
      options.resizeMode = .exact
      return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          guard gate.arm(continuation) else { return }
          let reqID = PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: 1600, height: 1600),
            contentMode: .aspectFit,
            options: options
          ) { image, info in
            let cancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
            let hasError = info?[PHImageErrorKey] != nil
            let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
            if degraded, !cancelled, !hasError { return }
            gate.finish(image?.jpegData(compressionQuality: 0.85), failed: cancelled || hasError)
          }
          gate.started { PHImageManager.default().cancelImageRequest(reqID) }
        }
      } onCancel: {
        gate.cancel()
      }
    }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard gate.arm(continuation) else { return }
        let reqID = PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
          let cancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
          let hasError = info?[PHImageErrorKey] != nil
          gate.finish(data, failed: cancelled || hasError)
        }
        gate.started { PHImageManager.default().cancelImageRequest(reqID) }
      }
    } onCancel: {
      gate.cancel()
    }
  }
}

nonisolated extension PhotoLibraryClient: DependencyKey {
  static let liveValue: Self = {
    #if DEBUG || PERF
    if ProcessInfo.processInfo.arguments.contains("-lab-photo-fixture") {
      return .labFixture(limited: ProcessInfo.processInfo.arguments.contains("-lab-photo-limited"))
    }
    #endif
    return .live()
  }()

  /// The PhotoKit client. Building it, reading the status and stopping touch
  /// no PhotoKit manager: `makeManager` runs only once a fetch or thumbnail
  /// needs one (access already granted).
  static func live(
    makeManager: @escaping @Sendable () -> PHCachingImageManager = {
      let manager = PHCachingImageManager()
      manager.allowsCachingHighQualityImages = false
      return manager
    }
  ) -> Self {
    let live = LivePhotoLibrary(makeManager: makeManager)
    return Self(
      access: {
        let status = Self.access(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        // Never asked, nothing is cached, and PhotoKit stays untouched.
        if status == .denied { live.stopCaching() }
        return status
      },
      requestAccess: {
        let status = await Self.access(PHPhotoLibrary.requestAuthorization(for: .readWrite))
        if !status.canRead { live.stopCaching() }
        return status
      },
      recent: { limit in
        let expectedGeneration = live.beginFetch()
        let scale = await MainActor.run { PlusPhotoLibrary.defaultDisplayScale }
        return await live.fetchRecent(limit: limit, scale: scale > 0 ? scale : 3, expectedGeneration: expectedGeneration)
      },
      thumbnail: { id, side, scale, onDegraded in
        await live.loadThumbnail(id: id, side: side, scale: scale, onDegraded: onDegraded)
      },
      stopCaching: {
        live.stopCaching()
      },
      imageData: { id in
        await live.loadImageData(id: id)
      },
      playerItem: { id in await live.loadPlayerItem(id: id) },
      changes: {
        AsyncStream { continuation in
          let observer = LibraryObserver { continuation.yield() }
          PHPhotoLibrary.shared().register(observer)
          continuation.onTermination = { _ in PHPhotoLibrary.shared().unregisterChangeObserver(observer) }
        }
      },
      manageLimitedSelection: {
        guard let scene = ActiveScene.scene(UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
          .first(where: { $0.activationState == .foregroundActive })),
          var top = scene.keyWindow?.rootViewController
        else { return }
        while let presented = top.presentedViewController { top = presented }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: top)
      }
    )
  }

  static let testValue = Self(
    access: { .denied },
    requestAccess: { .denied },
    recent: { _ in [] },
    thumbnail: { _, _, _, _ in nil },
    stopCaching: {},
    imageData: { _ in nil },
    changes: { AsyncStream { $0.finish() } },
    manageLimitedSelection: {}
  )

  private static func access(_ status: PHAuthorizationStatus) -> PhotoLibraryAccess {
    switch status {
    case .authorized: .full
    case .limited: .limited
    case .notDetermined: .notDetermined
    default: .denied
    }
  }

  private final class LibraryObserver: NSObject, PHPhotoLibraryChangeObserver, Sendable {
    let changed: @Sendable () -> Void

    init(changed: @escaping @Sendable () -> Void) {
      self.changed = changed
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
      changed()
    }
  }
}

nonisolated extension PhotoLibraryClient {
  static func labVideoDuration(forIndex index: Int) -> TimeInterval? {
    switch index {
    case 1: 14
    case 4: 8
    case 7: 31
    default:
      index >= 10 && index % 4 == 1 ? TimeInterval((index * 7) % 95 + 5) : nil
    }
  }

  /// `-lab-photo-fixture`: a library of drawn swatches, so lab runs, playgrounds,
  /// and UI tests never wait on the simulator's photos or its access alert.
  /// `-lab-photo-limited` makes it a limited library.
  static func labFixture(limited: Bool) -> Self {
    let count = limited ? 7 : 48
    let photos = (0..<count).map { index in
      LibraryPhoto(
        id: "lab-photo-\(index)",
        created: Date(timeIntervalSince1970: 1_790_000_000 - Double(index) * 3_600),
        videoDuration: Self.labVideoDuration(forIndex: index)
      )
    }
    @Sendable func index(_ id: String) -> Int { Int(id.split(separator: "-").last ?? "0") ?? 0 }
    @Sendable func render(_ id: String, side: CGFloat) -> UIImage {
      let i = index(id)
      let hue = CGFloat((i * 37) % 360) / 360
      let format = UIGraphicsImageRendererFormat()
      format.scale = 1
      return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
        let top = UIColor(hue: hue, saturation: 0.55, brightness: 0.85, alpha: 1)
        let bottom = UIColor(hue: (hue + 0.12).truncatingRemainder(dividingBy: 1), saturation: 0.7, brightness: 0.45, alpha: 1)
        let gradient = CGGradient(colorsSpace: nil, colors: [top.cgColor, bottom.cgColor] as CFArray, locations: [0, 1])!
        context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: side, y: side), options: [])
        let label = "\(i + 1)" as NSString
        let font = UIFont.systemFont(ofSize: side * 0.28, weight: .bold)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white.withAlphaComponent(0.85)]
        let size = label.size(withAttributes: attributes)
        label.draw(at: CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2), withAttributes: attributes)
      }
    }
    @Sendable @concurrent func thumbnail(_ id: String, side: CGFloat) async -> UIImage {
      render(id, side: side)
    }
    @Sendable @concurrent func imageData(_ id: String) async -> Data? {
      render(id, side: 600).jpegData(compressionQuality: 0.8)
    }
    return Self(
      access: { limited ? .limited : .full },
      requestAccess: { limited ? .limited : .full },
      recent: { limit in Array(photos.prefix(limit)) },
      thumbnail: { id, side, scale, _ in await thumbnail(id, side: side * scale) },
      stopCaching: {},
      imageData: { id in await imageData(id) },
      changes: { AsyncStream { _ in } },
      manageLimitedSelection: {}
    )
  }
}

#if DEBUG || PERF
nonisolated extension PhotoLibraryClient {
  static let isLabFixture = ProcessInfo.processInfo.arguments.contains("-lab-photo-fixture")

  static func renderLabCameraCapture(side: CGFloat = 600) -> Data? {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
      let top = UIColor(red: 0.24, green: 0.30, blue: 0.38, alpha: 1)
      let bottom = UIColor(red: 0.09, green: 0.11, blue: 0.14, alpha: 1)
      let gradient = CGGradient(colorsSpace: nil, colors: [top.cgColor, bottom.cgColor] as CFArray, locations: [0, 1])!
      context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: side, y: side), options: [])
      let ringRect = CGRect(x: side * 0.26, y: side * 0.26, width: side * 0.48, height: side * 0.48)
      context.cgContext.setStrokeColor(UIColor.systemYellow.withAlphaComponent(0.82).cgColor)
      context.cgContext.setLineWidth(max(side * 0.015, 2))
      context.cgContext.strokeEllipse(in: ringRect)
      let label = "CAM" as NSString
      let font = UIFont.systemFont(ofSize: side * 0.16, weight: .bold)
      let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white.withAlphaComponent(0.9)]
      let size = label.size(withAttributes: attributes)
      label.draw(at: CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2), withAttributes: attributes)
    }
    return image.jpegData(compressionQuality: 0.85)
  }
}
#endif

nonisolated extension DependencyValues {
  var photoLibrary: PhotoLibraryClient {
    get { self[PhotoLibraryClient.self] }
    set { self[PhotoLibraryClient.self] = newValue }
  }
}
