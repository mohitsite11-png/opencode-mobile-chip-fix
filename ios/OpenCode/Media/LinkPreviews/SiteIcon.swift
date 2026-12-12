import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// The only part of a link a site icon request ever carries: its registrable
/// domain (eTLD+1), so `docs.exe.dev/regions` asks for `exe.dev` and
/// `secret.evil.com` for `evil.com`. Path, query, port, and subdomains never
/// leave the phone.
nonisolated enum SiteIconDomain {
  /// The registrable domain of a previewable link, as lowercase ASCII
  /// (IDNs in their `xn--` form); nil for anything `LinkPreviewPolicy`
  /// refuses or a host that isn't a plain DNS name.
  static func registrable(for url: URL) -> String? {
    guard LinkPreviewPolicy.isPreviewable(url), let host = url.host(percentEncoded: false) else { return nil }
    return registrable(host: host)
  }

  static func registrable(host: String) -> String? {
    var host = host.lowercased()
    while host.hasSuffix(".") { host.removeLast() }
    let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    guard labels.count >= 2, !labels.contains(where: \.isEmpty), let tld = labels.last,
          tld.contains(where: \.isLetter)
    else { return nil }
    let suffixLength = secondLevelSuffixes[tld]?.contains(labels[labels.count - 2]) == true ? 2 : 1
    // A public suffix itself (`co.uk`) has no registrable domain.
    guard labels.count > suffixLength else { return nil }
    let kept = labels.suffix(suffixLength + 1)
    guard kept.allSatisfy(isHostname) else { return nil }
    let domain = kept.joined(separator: ".")
    return domain.count <= 253 ? domain : nil
  }

  /// Letters, digits, and inner hyphens, at most 63 of them: nothing that
  /// could reach past the request's path segment.
  private static func isHostname(_ label: String) -> Bool {
    (1...63).contains(label.count) && !label.hasPrefix("-") && !label.hasSuffix("-")
      && label.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
  }

  /// The ICANN second-level suffixes under which sites commonly register,
  /// by top-level domain. iOS has no public suffix API, and the full list's
  /// private section (`github.io`, `ngrok.app`, wildcards) would hand anyone
  /// with a shared host a label of their choosing. A suffix missing here only
  /// ever sends fewer labels (`co.za`, not `example.co.za`): the wrong icon
  /// or none, never more of the link.
  static let secondLevelSuffixes: [String: Set<String>] = [
    "ae": ["ac", "co", "gov", "net", "org"],
    "ar": ["com", "edu", "gob", "gov", "net", "org"],
    "au": ["asn", "com", "edu", "gov", "id", "net", "org"],
    "br": ["com", "edu", "gov", "net", "org"],
    "cn": ["ac", "com", "edu", "gov", "net", "org"],
    "co": ["com", "edu", "gov", "net", "org"],
    "eg": ["com", "edu", "gov", "net", "org"],
    "es": ["com", "edu", "gob", "nom", "org"],
    "gr": ["com", "edu", "gov", "net", "org"],
    "hk": ["com", "edu", "gov", "idv", "net", "org"],
    "id": ["ac", "co", "go", "net", "or", "sch", "web"],
    "il": ["ac", "co", "gov", "muni", "net", "org"],
    "in": ["ac", "co", "edu", "firm", "gen", "gov", "ind", "net", "org", "res"],
    "jp": ["ac", "ad", "co", "ed", "go", "gr", "lg", "ne", "or"],
    "ke": ["ac", "co", "go", "ne", "or"],
    "kr": ["ac", "co", "go", "ne", "or", "re"],
    "mx": ["com", "edu", "gob", "net", "org"],
    "my": ["com", "edu", "gov", "name", "net", "org"],
    "ng": ["com", "edu", "gov", "net", "org"],
    "nz": ["ac", "co", "geek", "gen", "govt", "net", "org", "school"],
    "pe": ["com", "edu", "gob", "net", "org"],
    "ph": ["com", "edu", "gov", "net", "org"],
    "pk": ["com", "edu", "gov", "net", "org"],
    "pl": ["com", "net", "org"],
    "pt": ["com", "edu", "gov", "org"],
    "qa": ["com", "edu", "gov", "net", "org"],
    "sa": ["com", "edu", "gov", "net", "org"],
    "sg": ["com", "edu", "gov", "net", "org", "per"],
    "th": ["ac", "co", "go", "in", "net", "or"],
    "tr": ["av", "bel", "biz", "com", "edu", "gen", "gov", "info", "net", "org"],
    "tw": ["com", "edu", "gov", "idv", "net", "org"],
    "ua": ["com", "edu", "gov", "in", "net", "org"],
    "uk": ["ac", "co", "gov", "ltd", "me", "mod", "net", "nhs", "org", "plc", "police", "sch"],
    "vn": ["com", "edu", "gov", "net", "org"],
    "za": ["ac", "co", "gov", "net", "org", "web"],
  ]
}

/// DuckDuckGo's icon service: it fetches the icon, so the site never sees
/// the phone, and it is told only the registrable domain. It serves the
/// site's own favicon at the site's sizes; there is no size to ask for.
nonisolated enum SiteIconService {
  static let host = "icons.duckduckgo.com"

  static func request(domain: String) -> URLRequest? {
    guard SiteIconDomain.registrable(host: domain) == domain,
          let url = URL(string: "https://\(host)/ip3/\(domain).ico")
    else { return nil }
    var request = URLRequest(url: url)
    request.timeoutInterval = 10
    request.httpShouldHandleCookies = false
    request.allowsConstrainedNetworkAccess = false
    request.setValue("image/*", forHTTPHeaderField: "Accept")
    return request
  }
}

/// A site's icon, ready to draw: square, at most `maximumPixels` a side, and
/// never smaller than `minimumPixels`, blank, or a single flat colour.
nonisolated struct SiteIcon: Equatable, @unchecked Sendable {
  /// A mark that would vanish on one appearance's card: a dark glyph on
  /// transparency (GitHub's) in dark mode, or a light one in light mode.
  enum Tone: Equatable, Sendable { case dark, light }

  /// Smaller icons (a 16 px favicon) are blurry at the card's size.
  static let minimumPixels = 32
  /// The slot is 28 pt at most, at 3x.
  static let maximumPixels = 96

  let image: UIImage
  /// What the disk cache keeps.
  let png: Data
  let tone: Tone?

  static func == (lhs: Self, rhs: Self) -> Bool { lhs.png == rhs.png }

  /// The largest frame of an ICO, PNG, or other image ImageIO reads, or nil
  /// when it is too small, blank, or one flat colour.
  init?(data: Data) {
    guard data.count <= 1 << 20, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    // Sized from each frame's header; only the largest is decoded.
    func area(_ index: Int) -> Int {
      let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
      return (properties?[kCGImagePropertyPixelWidth] as? Int ?? 0) * (properties?[kCGImagePropertyPixelHeight] as? Int ?? 0)
    }
    guard let index = (0..<CGImageSourceGetCount(source)).max(by: { area($0) < area($1) }),
          let best = CGImageSourceCreateImageAtIndex(source, index, nil),
          min(best.width, best.height) >= Self.minimumPixels
    else { return nil }
    let side = min(max(best.width, best.height), Self.maximumPixels)
    guard let square = Self.render(best, side: side), let sample = Self.render(best, side: 16),
          case let .mark(tone) = Self.inspect(sample), let png = Self.png(square)
    else { return nil }
    self.image = UIImage(cgImage: square)
    self.png = png
    self.tone = tone
  }

  /// A `data:image/…;base64,` URL from server-supplied metadata.
  init?(dataURL: String) {
    guard dataURL.hasPrefix("data:image/"), let comma = dataURL.firstIndex(of: ","),
          dataURL[..<comma].hasSuffix(";base64"),
          let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...]))
    else { return nil }
    self.init(data: data)
  }

  /// Aspect-fitted into a transparent square.
  private static func render(_ image: CGImage, side: Int) -> CGImage? {
    guard let context = CGContext(
      data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    ) else { return nil }
    context.interpolationQuality = .high
    let scale = CGFloat(side) / CGFloat(max(image.width, image.height))
    let width = CGFloat(image.width) * scale, height = CGFloat(image.height) * scale
    context.draw(image, in: CGRect(x: (CGFloat(side) - width) / 2, y: (CGFloat(side) - height) / 2, width: width, height: height))
    return context.makeImage()
  }

  private enum Inspection {
    case blank
    /// A mark, with the tone that needs a plate, if any.
    case mark(Tone?)
  }

  private static func inspect(_ sample: CGImage) -> Inspection {
    guard let data = sample.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return .blank }
    let count = sample.width * sample.height, stride = sample.bytesPerRow
    var pixels: [(r: Int, g: Int, b: Int, a: Int)] = []
    pixels.reserveCapacity(count)
    for y in 0..<sample.height {
      for x in 0..<sample.width {
        let offset = y * stride + x * 4
        pixels.append((Int(bytes[offset]), Int(bytes[offset + 1]), Int(bytes[offset + 2]), Int(bytes[offset + 3])))
      }
    }
    guard let maxAlpha = pixels.map(\.a).max(), maxAlpha >= 16 else { return .blank }
    let first = pixels[0]
    let flat = pixels.allSatisfy {
      abs($0.r - first.r) <= 4 && abs($0.g - first.g) <= 4 && abs($0.b - first.b) <= 4 && abs($0.a - first.a) <= 4
    }
    guard !flat else { return .blank }
    let transparent = Double(pixels.count { $0.a < 32 }) / Double(count)
    let visible = pixels.filter { $0.a >= 128 }
    guard transparent >= 0.25, !visible.isEmpty else { return .mark(nil) }
    let luminance = visible.reduce(0.0) { sum, pixel in
      let a = Double(pixel.a)
      return sum + (0.2126 * Double(pixel.r) + 0.7152 * Double(pixel.g) + 0.0722 * Double(pixel.b)) / a
    } / Double(visible.count)
    return .mark(luminance < 0.25 ? .dark : luminance > 0.85 ? .light : nil)
  }

  private static func png(_ image: CGImage) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, nil)
    return CGImageDestinationFinalize(destination) ? data as Data : nil
  }
}

nonisolated enum SiteIconResult: Equatable, Sendable {
  case icon(SiteIcon)
  /// No usable icon (none, too small, blank): remembered, not asked again.
  case missing
  /// Not fetched now (offline, Low Data Mode); a later view tries again.
  case deferred
}

/// Memory and disk caches keyed by registrable domain, with one request in
/// flight per domain however many cards ask. Missing icons are remembered
/// too.
actor SiteIconLoader: CoalescedLoaderActor {
  typealias Fetch = LinkPreviewLoader.Fetch
  typealias Output = SiteIconResult

  static let shared: SiteIconLoader = {
    let loader = SiteIconLoader(
      fetch: { try await LinkPreviewTransport.fetch($0) },
      directory: URL.cachesDirectory.appending(component: "site-icons", directoryHint: .isDirectory),
      isConstrained: { NetworkPathMonitor.shared.isConstrained }
    )
    Task.detached(priority: .background) { loader.sweep() }
    return loader
  }()

  static let iconLifetime: TimeInterval = 14 * 24 * 3600
  static let missingLifetime: TimeInterval = 3 * 24 * 3600

  nonisolated struct Record: ExpiringCacheEntry, Codable, Equatable {
    var png: Data?
    var expires: Date
  }

  nonisolated struct Entry: ExpiringCacheEntry {
    var icon: SiteIcon?
    var expires: Date
    var result: SiteIconResult { icon.map(SiteIconResult.icon) ?? .missing }
  }

  private let fetch: Fetch
  nonisolated private let cache: CoalescedDiskCache<Entry, Record>
  private let isConstrained: @Sendable () -> Bool
  var inFlight: [String: Task<SiteIconResult, Never>] = [:]

  init(
    fetch: @escaping Fetch,
    directory: URL?,
    now: @escaping @Sendable () -> Date = Date.init,
    isConstrained: @escaping @Sendable () -> Bool = { false },
    notificationCenter: NotificationCenter = .default
  ) {
    self.fetch = fetch
    self.cache = CoalescedDiskCache(directory: directory, memoryLimit: 128, now: now, notificationCenter: notificationCenter)
    self.isConstrained = isConstrained
  }

#if DEBUG
  nonisolated var memoryCount: Int { cache.memory.withLock { $0.count } }
#endif

  nonisolated func cached(_ domain: String) -> SiteIconResult? {
    cache.freshMemory(domain)?.result
  }

  func load(_ domain: String) async -> SiteIconResult {
    guard let request = SiteIconService.request(domain: domain) else { return .missing }
    if let cached = cached(domain) { return cached }
    return await coalesce(domain) { await self.resolve(domain: domain, request: request) }
  }

  private func resolve(domain: String, request: URLRequest) async -> SiteIconResult {
    if let record = cache.readDisk(domain), record.expires > cache.now() {
      let entry = Entry(icon: record.png.flatMap(SiteIcon.init(data:)), expires: record.expires)
      cache.remember(entry, key: domain)
      return entry.result
    }
    guard !isConstrained() else { return .deferred }
    let response: (Data, URLResponse)
    do {
      response = try await fetch(request)
    } catch {
      return .deferred
    }
    let icon: SiteIcon?
    switch (response.1 as? HTTPURLResponse)?.statusCode ?? 0 {
    // The service answers a missing icon with a 404 and a placeholder.
    case 200: icon = SiteIcon(data: response.0)
    case 403, 404, 410: icon = nil
    default: return .deferred
    }
    let entry = Entry(icon: icon, expires: cache.now() + (icon == nil ? Self.missingLifetime : Self.iconLifetime))
    cache.store(entry, disk: Record(png: icon?.png, expires: entry.expires), key: domain)
    return entry.result
  }

  /// Off the actor, reading file metadata only.
  nonisolated func sweep() {
    cache.sweep()
  }
}
