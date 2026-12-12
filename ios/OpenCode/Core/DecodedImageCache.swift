import CryptoKit
import Dependencies
import ImageIO
import Synchronization
import UIKit

/// A hard retained-pixel bound (NSCache.totalCostLimit is advisory). Originals
/// retain their resolution for zoom/export; an image larger than the budget is
/// returned to its visible owner but never retained by this cache.
nonisolated final class DecodedImageCache: Sendable {
  static let defaultByteLimit = 48 * 1024 * 1024
  let byteLimit: Int
  private struct Entry: Sendable {
    let image: UIImage
    let bytes: Int
  }
  private struct State {
    var entries: [String: Entry] = [:]
    var order: [String] = []
    var bytes = 0
  }
  private let state = Mutex(State())
  private let memoryWarning = Mutex<(any NSObjectProtocol)?>(nil)

  init(byteLimit: Int = defaultByteLimit) {
    self.byteLimit = max(0, byteLimit)
    memoryWarning.withLock { token in
      token = NotificationCenter.default.addObserver(
        forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
      ) { [weak self] _ in
        self?.state.withLock { $0 = State() }
      }
    }
  }

  deinit {
    memoryWarning.withLock { token in
      if let token { NotificationCenter.default.removeObserver(token) }
    }
  }
  var retainedBytes: Int { state.withLock { $0.bytes } }

  static func pixelBytes(_ image: UIImage) -> Int {
    guard let cg = image.cgImage else { return Int.max }
    let cost = cg.bytesPerRow.multipliedReportingOverflow(by: cg.height)
    return cost.overflow ? Int.max : cost.partialValue
  }

  private func key(_ source: String) -> String {
    // Data URLs must not become multi-megabyte dictionary keys.
    SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  func image(forKey source: String) -> UIImage? {
    let key = key(source)
    return state.withLock {
      guard let entry = $0.entries[key] else { return nil }
      $0.order.removeAll { $0 == key }
      $0.order.append(key)
      return entry.image
    }
  }

  func insert(_ image: UIImage, forKey source: String) {
    let key = key(source)
    let bytes = Self.pixelBytes(image)
    state.withLock {
      if let previous = $0.entries.removeValue(forKey: key) { $0.bytes -= previous.bytes }
      $0.order.removeAll { $0 == key }
      guard bytes > 0, bytes <= byteLimit else { return }
      while $0.bytes > byteLimit - bytes || $0.order.count >= 64 {
        let oldest = $0.order.removeFirst()
        if let old = $0.entries.removeValue(forKey: oldest) { $0.bytes -= old.bytes }
      }
      $0.entries[key] = Entry(image: image, bytes: bytes)
      $0.order.append(key)
      $0.bytes += bytes
    }
  }
}

/// ImageIO decodes that hand back bitmap-backed images, so Core Animation
/// never decompresses them on the main thread at commit, sized for where they
/// show instead of at full resolution.
nonisolated enum ImageDownsampling {
  /// An inline thumbnail is at most this many pixels on its long edge…
  static let thumbnailLongEdge = 1600
  /// …unless that leaves the short edge under this many, so a square
  /// fill crop of a tall or wide image stays sharp.
  static let thumbnailShortEdge = 800
  /// The full-screen file viewer decodes at most this many pixels (64 MB).
  static let viewerMaxPixels = 16_000_000

  /// A transcript or composer thumbnail. Its point size is the original's,
  /// so layouts, aspect ratios and zoom flights are unchanged; only the
  /// pixels behind it are fewer.
  static func thumbnail(_ data: Data) -> UIImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let (width, height) = pixelSize(source)
    else { return nil }
    let long = max(width, height), short = min(width, height)
    let keepsShortEdge = Int((Double(thumbnailShortEdge) * Double(long) / Double(short)).rounded(.up))
    let target = min(long, max(thumbnailLongEdge, keepsShortEdge))
    guard let image = decode(source, maxPixelSize: target) else { return nil }
    // Fewer pixels per point (a scale under 1) keeps the original's size.
    let scale = CGFloat(max(image.width, image.height)) / CGFloat(long)
    return UIImage(cgImage: image, scale: scale, orientation: .up)
  }

  /// A file for the full-screen viewer, at most `maxPixels` in area. Its
  /// pixels set how far it zooms, so only very large images change.
  static func viewerImage(contentsOf url: URL, maxPixels: Int = viewerMaxPixels) -> UIImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
          let (width, height) = pixelSize(source)
    else { return nil }
    let area = Double(width) * Double(height)
    let factor = min(1, (Double(maxPixels) / area).squareRoot())
    let target = max(1, Int((Double(max(width, height)) * factor).rounded(.down)))
    return decode(source, maxPixelSize: target).map { UIImage(cgImage: $0) }
  }

  /// The stored pixel size from the header, before EXIF orientation (a
  /// decoded original's `cgImage` size), without decoding.
  static func pixelSize(of data: Data) -> CGSize? {
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let (width, height) = pixelSize(source)
    else { return nil }
    return CGSize(width: width, height: height)
  }

  private static func pixelSize(_ source: CGImageSource) -> (Int, Int)? {
    guard CGImageSourceGetCount(source) > 0,
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int,
          width > 0, height > 0
    else { return nil }
    return (width, height)
  }

  private static func decode(_ source: CGImageSource, maxPixelSize: Int) -> CGImage? {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
  }
}

nonisolated private enum TranscriptImageCacheKey: DependencyKey {
  static let liveValue = DecodedImageCache()
  static var testValue: DecodedImageCache { DecodedImageCache() }
}

nonisolated extension DependencyValues {
  /// Markdown and attachment caches share one decoded-pixel budget.
  var transcriptImageCache: DecodedImageCache {
    get { self[TranscriptImageCacheKey.self] }
    set { self[TranscriptImageCacheKey.self] = newValue }
  }
}
