import ComposableArchitecture
import Testing
import UIKit
@testable import OpenCode

@MainActor struct DecodedImageCacheTests {
  private func image(size: Int, color: UIColor = .red) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).image { context in
      color.setFill()
      context.fill(CGRect(x: 0, y: 0, width: size, height: size))
    }
  }

  @Test func retainedPixelsPlateauAtTheSharedBudget() {
    let cache = DecodedImageCache()
    var unboundedBytes = 0
    for index in 0..<8 {
      let image = image(size: 2048, color: index.isMultiple(of: 2) ? .red : .blue)
      unboundedBytes += DecodedImageCache.pixelBytes(image)
      cache.insert(image, forKey: "\(index.isMultiple(of: 2) ? "markdown" : "attachment"):\(index)")
      #expect(cache.retainedBytes <= cache.byteLimit)
    }
    print("PERF_IMAGES unboundedBytes=\(unboundedBytes) retainedBytes=\(cache.retainedBytes) budget=\(cache.byteLimit)")
    #expect(cache.retainedBytes > 0)
    #expect(cache.retainedBytes < unboundedBytes)
    #expect(cache.image(forKey: "markdown:0") == nil)
    #expect(cache.image(forKey: "attachment:7") != nil)
  }

  @Test func replacesCostsAndEvictsLeastRecentlyUsed() {
    let small = image(size: 32)
    let cost = DecodedImageCache.pixelBytes(small)
    let cache = DecodedImageCache(byteLimit: cost * 2)
    cache.insert(small, forKey: "a")
    cache.insert(small, forKey: "b")
    _ = cache.image(forKey: "a")
    cache.insert(small, forKey: "c")
    #expect(cache.image(forKey: "b") == nil)
    #expect(cache.image(forKey: "a") === small)
    cache.insert(small, forKey: "a")
    #expect(cache.retainedBytes == cost * 2)
    cache.insert(image(size: 128), forKey: "a")
    #expect(cache.image(forKey: "a") == nil)
    #expect(cache.retainedBytes == cost)
  }

  @Test func memoryWarningPurgesEntriesAndPixelCost() {
    let cache = DecodedImageCache()
    cache.insert(image(size: 32), forKey: "markdown:a")
    cache.insert(image(size: 64), forKey: "attachment:b")
    #expect(cache.retainedBytes > 0)
    NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    #expect(cache.retainedBytes == 0)
    #expect(cache.image(forKey: "markdown:a") == nil)
    #expect(cache.image(forKey: "attachment:b") == nil)
    cache.insert(image(size: 32), forKey: "after-warning")
    #expect(cache.retainedBytes > 0)
  }

  @Test func attachmentAndMarkdownUseTheSameBudgetAndPreserveOriginalDimensions() async throws {
    let original = image(size: 128)
    let data = try #require(original.pngData())
    let cache = DecodedImageCache(byteLimit: DecodedImageCache.pixelBytes(original))
    try await withDependencies {
      $0.transcriptImageCache = cache
      $0.openCodeClient = .liveValue
    } operation: {
      let attachment = try #require(CachedImage.decoded(id: "a", data: data))
      #expect(attachment.size == original.size)
      @Dependency(\.openCodeClient) var client
      let markdown = try #require(await client.markdownImage(
        .init(url: "http://127.0.0.1:4096", username: "", password: ""), nil,
        "data:image/png;base64," + data.base64EncodedString(), nil
      ))
      #expect(markdown.size == original.size)
      #expect(cache.retainedBytes <= cache.byteLimit)
      #expect(cache.image(forKey: "attachment:a") == nil)
    }
  }
}
