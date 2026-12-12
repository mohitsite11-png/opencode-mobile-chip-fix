import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// The same downscale and re-encode the composer applies to imported images.
/// Rendering a fresh JPEG from decoded pixels drops EXIF, GPS, and other
/// metadata, and keeps prompts small.
nonisolated enum SharedImageEncoder {
  /// In-memory sources (and RAW files) past this are refused.
  static let maxSourceBytes = 20_000_000
  /// Files ImageIO can downsample from disk (JPEG, HEIC, PNG, TIFF). Measured
  /// on 48 MP files: PNG, TIFF and HEIC peak under 40 MB at any file size, a
  /// 50 MB JPEG about 85 MB. RAW stays at `maxSourceBytes`: developing it
  /// peaks at 120 MB for a ProRAW DNG and far more for camera RAW, past the
  /// share extension's memory limit.
  static let maxSourceFileBytes = 100_000_000
  static let maxPixelSize = 1568
  static let compressionQuality: CGFloat = 0.8
  static let mime = "image/jpeg"

  static func jpeg(from data: Data) -> Data? {
    guard data.count <= maxSourceBytes,
          let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return jpeg(from: source)
  }

  /// Decodes straight from the file so a large original is never held in
  /// memory as a whole, which matters under the extension's memory limit.
  static func jpeg(contentsOf url: URL) -> Data? {
    guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
          let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let isRAW = (CGImageSourceGetType(source) as String?).flatMap(UTType.init)?.conforms(to: .rawImage) == true
    guard size <= (isRAW ? maxSourceBytes : maxSourceFileBytes) else { return nil }
    return jpeg(from: source)
  }

  /// An image a host app hands over already in memory (the screenshot
  /// editor, some apps): drawn once at the size the composer sends, never
  /// re-encoded at full size first.
  static func jpeg(from image: UIImage) -> Data? {
    let width = image.size.width * image.scale
    let height = image.size.height * image.scale
    let longEdge = max(width, height)
    guard longEdge >= 1 else { return nil }
    let factor = min(1, CGFloat(maxPixelSize) / longEdge)
    let size = CGSize(width: max(1, (width * factor).rounded()), height: max(1, (height * factor).rounded()))
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    // A lazily decoded image decodes straight to the smaller size.
    let source = image.preparingThumbnail(of: size) ?? image
    return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: compressionQuality) { _ in
      source.draw(in: CGRect(origin: .zero, size: size))
    }
  }

  static func thumbnail(from data: Data, maxPixelSize: Int) -> UIImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return thumbnail(from: source, maxPixelSize: maxPixelSize)
  }

  private static func jpeg(from source: CGImageSource) -> Data? {
    thumbnail(from: source, maxPixelSize: maxPixelSize)?.jpegData(compressionQuality: compressionQuality)
  }

  private static func thumbnail(from source: CGImageSource, maxPixelSize: Int) -> UIImage? {
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ] as CFDictionary) else { return nil }
    return UIImage(cgImage: image)
  }
}
