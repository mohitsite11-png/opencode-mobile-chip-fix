import ComposableArchitecture
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import SwiftUI
import Synchronization
import UIKit
import UniformTypeIdentifiers

/// A project's icon metadata from `GET /api/project` or `project.updated`.
/// V2 discovery stores a data URL in `url`; image and color overrides are separate.
nonisolated struct OpenCodeProjectIcon: Equatable, Codable, Sendable {
  var url: String? = nil
  var override: String? = nil
  var color: String? = nil

  init(
    url: String? = nil,
    override: String? = nil,
    color: String? = nil
  ) {
    self.url = Self.nonEmpty(url)
    self.override = Self.nonEmpty(override)
    self.color = Self.nonEmpty(color)
  }

  /// Matches the desktop client (`getProjectAvatarSource` in `@opencode/ui/project-avatar`):
  /// user `override` first, then a chosen `color` tile (`nil`), then the built-in
  /// OpenCode icon, then the server-discovered `url`.
  var resolvedSource: String? {
    ProjectMark.avatarSource(projectID: nil, icon: self)
  }

  var isEmpty: Bool {
    url == nil && override == nil && color == nil
  }

  private enum CodingKeys: String, CodingKey {
    case url, override, color
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let url = try? container.decodeIfPresent(String.self, forKey: .url)
    let override = try? container.decodeIfPresent(String.self, forKey: .override)
    let color = try? container.decodeIfPresent(String.self, forKey: .color)
    self.init(
      url: url,
      override: override,
      color: color
    )
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encodeIfPresent(url, forKey: .url)
    try container.encodeIfPresent(override, forKey: .override)
    try container.encodeIfPresent(color, forKey: .color)
  }

  private static func nonEmpty(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
      return nil
    }
    return trimmed
  }
}

/// Deterministic project name, initial, source precedence, and hash derivation
/// shared with the desktop specification (`@opencode/ui/project-avatar`).
nonisolated enum ProjectMark {
  /// Project IDs for the OpenCode repository (`git-remote:github.com/anomalyco/opencode`,
  /// `git-remote:github.com/sst/opencode`, and the V1 root-commit ID).
  static let openCodeProjectIDs: Set<String> = [
    "012780c4098d08caa4ea8c479ed0a4690489f38d",
    "476fbfe6befa9e63ddd7f9ae71655999a0104256",
    "4b0ea68d7af9a6031a7ffda7ad66e0cb83315750",
  ]

  static let openCodeFaviconURL = "https://opencode.ai/favicon.svg"
  static let openCodeFaviconSVG = Data("""
  <svg width="512" height="512" viewBox="0 0 512 512" fill="none" xmlns="http://www.w3.org/2000/svg">
  <rect width="512" height="512" fill="#131010"/>
  <path d="M320 224V352H192V224H320Z" fill="#5A5858"/>
  <path fill-rule="evenodd" clip-rule="evenodd" d="M384 416H128V96H384V416ZM320 160H192V352H320V160Z" fill="white"/>
  </svg>
  """.utf8)

  /// Matches `getProjectAvatarSource` in `@opencode/ui/project-avatar`:
  /// 1. User override (`icon.override`)
  /// 2. Chosen color (`icon.color` -> `nil` so the color initial tile shows)
  /// 3. Built-in OpenCode icon (`openCodeProjectIDs`)
  /// 4. Server-discovered icon (`icon.url`)
  static func avatarSource(
    projectID: String? = nil,
    icon: OpenCodeProjectIcon?
  ) -> String? {
    if let override = icon?.override, !override.isEmpty { return override }
    if let color = icon?.color, !color.isEmpty { return nil }
    if let projectID, openCodeProjectIDs.contains(projectID) {
      return openCodeFaviconURL
    }
    return icon?.url
  }

  /// Extracts a clean repository name from a git remote URL or plain repository
  /// name (`git@github.com:anomalyco/hex.git` → `hex`). Matches the server's
  /// `repositoryName(origin)` rules: `file:` URLs and `host:path` remotes
  /// without `user@` return `nil` so the caller falls back to the folder name.
  static func repositorySlug(from raw: String?) -> String? {
    guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
      return nil
    }
    // Plain repository name from `/api/project` (`"team-board"`, `"hex"`).
    if !value.contains("/") && !value.contains(":") {
      return value
    }
    if value.lowercased().hasPrefix("file:") {
      return nil
    }
    if value.contains("://") {
      guard let url = URL(string: value),
            let host = url.host, !host.isEmpty
      else { return nil }
      return lastPathSegment(of: url.path)
    }
    // SCP syntax: `user@host:path`. `host:path` without `user@` is rejected by
    // the server's URL.parse check and falls back to the folder name.
    if let colon = value.firstIndex(of: ":") {
      let head = value[..<colon]
      let path = String(value[value.index(after: colon)...])
      guard let at = head.firstIndex(of: "@"),
            at > head.startIndex,
            head.index(after: at) < head.endIndex,
            !head.contains("/")
      else { return nil }
      return lastPathSegment(of: path)
    }
    return lastPathSegment(of: value)
  }

  private static func lastPathSegment(of rawPath: String) -> String? {
    var cleaned = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    while cleaned.hasPrefix("/") { cleaned.removeFirst() }
    while cleaned.hasSuffix("/") { cleaned.removeLast() }
    if cleaned.lowercased().hasSuffix(".git") {
      cleaned.removeLast(4)
      while cleaned.hasSuffix("/") { cleaned.removeLast() }
    }
    guard !cleaned.isEmpty else { return nil }
    let tail = cleaned.split(separator: "/").last.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return (tail?.isEmpty == false) ? tail : nil
  }

  /// Derives the folder basename from a path (`displayName` in `@opencode/ui/project-avatar`).
  static func folderName(fromPath path: String) -> String {
    var trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    while trimmed.count > 1 && (trimmed.hasSuffix("/") || trimmed.hasSuffix("\\")) {
      trimmed.removeLast()
    }
    let parts = trimmed.split(whereSeparator: { $0 == "/" || $0 == "\\" })
    guard let last = parts.last, !last.isEmpty else { return path }
    return String(last)
  }

  /// Resolves a project's display name in priority order: explicit `name`,
  /// git `repository` name, or the folder basename.
  static func displayName(name: String?, repository: String?, canonical: String) -> String {
    if let explicit = name?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
      return explicit
    }
    if let repo = repositorySlug(from: repository) {
      return repo
    }
    let folder = folderName(fromPath: canonical)
    return folder.isEmpty ? canonical : folder
  }

  /// Derives the single-letter fallback initial for a project slug or name.
  /// Strips shared org/product prefixes (`opencode-`, `anomaly-`) when followed
  /// by a disambiguating suffix so `opencode-console` → `C`, `opencode-ios` → `I`,
  /// and `opencode-slack` → `S` while standalone `opencode` stays `O`.
  static func initial(for slugOrName: String) -> String {
    let raw = slugOrName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else { return "?" }
    let base = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? raw
    let stripped = stripOrgPrefix(from: base)
    for scalar in stripped.unicodeScalars {
      if ("A"..."Z").contains(scalar) || ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) {
        return String(scalar).uppercased()
      }
    }
    guard let first = stripped.first else { return "?" }
    return String(first).uppercased()
  }

  private static func stripOrgPrefix(from text: String) -> String {
    let lower = text.lowercased()
    for prefix in ["opencode-", "opencode_", "opencode ", "anomaly-", "anomaly_", "anomaly "] {
      if lower.hasPrefix(prefix), text.count > prefix.count {
        let remainder = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if remainder.unicodeScalars.contains(where: {
          ("A"..."Z").contains($0) || ("a"..."z").contains($0) || ("0"..."9").contains($0)
        }) {
          return remainder
        }
      }
    }
    return text
  }
}

nonisolated extension OpenCodeProject {
  /// The uppercase fallback initial for this project's tile, following display
  /// name priority (`name`, then `repository`, then the folder basename).
  var initial: String {
    let display = ProjectMark.displayName(name: name, repository: repository, canonical: directory)
    return ProjectMark.initial(for: display)
  }

  /// The resolved icon source following desktop precedence (`override`, `color`,
  /// built-in OpenCode project IDs, then the server-discovered `url`).
  var avatarSource: String? {
    ProjectMark.avatarSource(projectID: id, icon: icon)
  }

  /// The request to load this project's icon on `server`, or nil when the
  /// project uses its fallback initial tile.
  func iconRequest(on server: OpenCodeServer) -> ProjectIconRequest? {
    guard let source = avatarSource else { return nil }
    return ProjectIconRequest(
      server: server,
      projectID: id,
      source: source
    )
  }

  /// Resolves the project for a drawer session row, falling back to a folder
  /// project derived from `session.directory` so every row has a stable tile
  /// from its first frame.
  static func resolved(for session: OpenCodeSession, in projects: [OpenCodeProject]) -> OpenCodeProject {
    if session.projectID != "global",
       let match = projects.first(where: { $0.id == session.projectID })
    {
      return match
    }
    if let byDirectory = projects.first(where: { $0.directory == session.directory }) {
      return byDirectory
    }
    return unlisted(session)
  }

  /// `resolved(for:in:)` for many sessions: the projects indexed once.
  nonisolated struct Lookup {
    private var byID: [String: OpenCodeProject] = [:]
    private var byDirectory: [String: OpenCodeProject] = [:]

    init(_ projects: [OpenCodeProject]) {
      // The first of each, as `resolved(for:in:)` finds it.
      for project in projects {
        if byID[project.id] == nil { byID[project.id] = project }
        if byDirectory[project.directory] == nil { byDirectory[project.directory] = project }
      }
    }

    func resolved(for session: OpenCodeSession) -> OpenCodeProject {
      if session.projectID != "global", let match = byID[session.projectID] { return match }
      return byDirectory[session.directory] ?? OpenCodeProject.unlisted(session)
    }
  }

  /// A project for a session in no known project, from its folder.
  private static func unlisted(_ session: OpenCodeSession) -> OpenCodeProject {
    let name = ProjectMark.folderName(fromPath: session.directory)
    let id = session.projectID.isEmpty || session.projectID == "global"
      ? "folder:" + session.directory
      : session.projectID
    return OpenCodeProject(
      id: id,
      name: name.isEmpty ? session.directory : name,
      directory: session.directory
    )
  }
}

/// Desktop V2 project avatar surface and border colors (`packages/ui/src/theme/v2/avatar.ts`),
/// defaulting to Muted Monochrome (`#5c5c5c` with `#aeaeae` dark / `#3a3a3a` light border).
nonisolated struct ProjectAvatarPalette: Equatable, Sendable {
  var background: UIColor
  var border: UIColor
  var foreground: UIColor

  static func resolve(colorKey: String?, isDark: Bool) -> Self {
    let key = colorKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let normalized: String? = switch key {
    case "mint": "cyan"
    case "lime": "green"
    default: key
    }
    switch normalized {
    case "orange":
      return isDark
        ? Self(background: hex(0x723d22), border: hex(0xff8648), foreground: .white)
        : Self(background: hex(0xee7330), border: hex(0xd16427), foreground: .white)
    case "yellow":
      return isDark
        ? Self(background: hex(0x68552b), border: hex(0xe7af36), foreground: .white)
        : Self(background: hex(0xe7af36), border: hex(0xcb9f34), foreground: .white)
    case "cyan":
      return isDark
        ? Self(background: hex(0x005a6e), border: hex(0x0096b8), foreground: .white)
        : Self(background: hex(0x0096b8), border: hex(0x007d9b), foreground: .white)
    case "green":
      return isDark
        ? Self(background: hex(0x196130), border: hex(0x49c970), foreground: .white)
        : Self(background: hex(0x2eaf5a), border: hex(0x198b43), foreground: .white)
    case "red":
      return isDark
        ? Self(background: hex(0x7a1f23), border: hex(0xd92e3c), foreground: .white)
        : Self(background: hex(0xd92e3c), border: hex(0xb82d35), foreground: .white)
    case "pink":
      return isDark
        ? Self(background: hex(0x8c2d61), border: hex(0xe4429e), foreground: .white)
        : Self(background: hex(0xe4429e), border: hex(0xc83d8b), foreground: .white)
    case "blue":
      return isDark
        ? Self(background: hex(0x263fa9), border: hex(0x7698fd), foreground: .white)
        : Self(background: hex(0x3250df), border: hex(0x2c47c8), foreground: .white)
    case "purple":
      return isDark
        ? Self(background: hex(0x361f83), border: hex(0x7152f4), foreground: .white)
        : Self(background: hex(0x623be2), border: hex(0x5230c2), foreground: .white)
    default:
      // Muted Monochrome (`DESKTOP_GRAY`): #5c5c5c background, #aeaeae (dark) / #3a3a3a (light) inner border.
      return isDark
        ? Self(background: hex(0x5c5c5c), border: hex(0xaeaeae), foreground: .white)
        : Self(background: hex(0x5c5c5c), border: hex(0x3a3a3a), foreground: .white)
    }
  }

  static func hex(_ rgb: UInt32, alpha: CGFloat = 1) -> UIColor {
    UIColor(
      red: CGFloat((rgb >> 16) & 0xff) / 255,
      green: CGFloat((rgb >> 8) & 0xff) / 255,
      blue: CGFloat(rgb & 0xff) / 255,
      alpha: alpha
    )
  }
}

/// Identifies one project icon fetch and its cache entry.
nonisolated struct ProjectIconRequest: Equatable, Sendable {
  let server: OpenCodeServer
  let projectID: String
  let source: String
  /// Scoped by server and the full resolved URL so an updated `?v=<hash>` or
  /// override fetches a fresh entry while identical versioned URLs share one
  /// entry. Hashed once, here: the drawer asks for it on every cell.
  let cacheKey: String

  init(server: OpenCodeServer, projectID: String, source: String) {
    self.server = server
    self.projectID = projectID
    self.source = source
    cacheKey = Self.makeCacheKey(server: server, resolvedURL: Self.resolveURL(source: source, server: server))
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.cacheKey == rhs.cacheKey && lhs.projectID == rhs.projectID && lhs.source == rhs.source && lhs.server == rhs.server
  }

  /// Full resolved URL (or data URI) for caching: a new content hash `?v=<hash>`
  /// produces a new URL and therefore a distinct cache entry without revalidation.
  var resolvedURLString: String { Self.resolveURL(source: source, server: server) }

  private static func resolveURL(source: String, server: OpenCodeServer) -> String {
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("/"),
       !trimmed.hasPrefix("//"),
       let components = URLComponents(string: trimmed),
       components.scheme == nil,
       components.host == nil,
       !components.path.isEmpty,
       let endpoint = server.endpoint(path: components.path, query: components.queryItems ?? [])
    {
      return endpoint.absoluteString
    }
    return trimmed
  }

  /// True when the icon URL is versioned by content hash (`?v=<hash>`), a `data:`
  /// URI, or the built-in OpenCode icon, so a cached hit never needs revalidation.
  var isVersioned: Bool {
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("//") { return false }
    if trimmed.lowercased().hasPrefix("data:") || trimmed == ProjectMark.openCodeFaviconURL {
      return true
    }
    if let components = URLComponents(string: trimmed),
       components.queryItems?.contains(where: { $0.name == "v" && !($0.value ?? "").isEmpty }) == true
    {
      return true
    }
    return false
  }

  private static func makeCacheKey(server: OpenCodeServer, resolvedURL: String) -> String {
    // Decoder version prevents old background-only Composer renders surviving on disk.
    let raw = "svg-v2|\(server.persistenceID)|\(resolvedURL)"
    let digest = SHA256.hash(data: Data(raw.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    return "\(server.persistenceID)|\(digest)"
  }
}

/// A decoded, downsampled project icon ready to draw in a 20×20 pt drawer tile.
nonisolated struct ProjectIcon: Equatable, @unchecked Sendable {
  /// How the tile frames the decoded image.
  enum Backing: String, Codable, Equatable, Sendable {
    /// Opaque or full-bleed icon (or pre-cropped squircle): fills the tile edge-to-edge.
    case fullBleed
    /// Transparent glyph with light or medium strokes: padded on a dark neutral surface.
    case paddedDark
    /// Transparent glyph with dark strokes: padded on a light neutral surface.
    case paddedLight
  }

  static let minimumPixels = 16
  static let maximumPixels = 96
  static let maximumSourceDimension = 4096
  static let maxInputBytes = 2 * 1024 * 1024

  let image: UIImage
  let png: Data
  let backing: Backing

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.png == rhs.png && lhs.backing == rhs.backing
  }

  init?(data: Data, precomputedBacking: Backing? = nil) {
    guard !data.isEmpty, data.count <= Self.maxInputBytes else { return nil }
    let cgImage: CGImage
    let isSVG = Self.looksLikeSVG(data)
    if isSVG {
      guard let rendered = ProjectSVGRasterizer.rasterize(data: data, side: Self.maximumPixels) else { return nil }
      cgImage = rendered
    } else {
      guard let decoded = Self.decodeRaster(data: data) else { return nil }
      cgImage = decoded
    }

    if let precomputedBacking {
      guard let png = Self.encodePNG(cgImage) else { return nil }
      self.image = UIImage(cgImage: cgImage)
      self.png = png
      self.backing = precomputedBacking
      return
    }

    let side = min(max(cgImage.width, cgImage.height), Self.maximumPixels)
    guard let fitted = Self.renderSquare(cgImage, side: side),
          let prepared = Self.prepare(fitted, side: side),
          let png = Self.encodePNG(prepared.image)
    else { return nil }
    self.image = UIImage(cgImage: prepared.image)
    self.png = png
    self.backing = prepared.backing
  }

  /// Decodes a `data:image/...` URI (either `;base64,` or UTF-8 / URL-encoded SVG).
  init?(dataURL: String) {
    guard let data = Self.decodeDataURL(dataURL) else { return nil }
    self.init(data: data)
  }

  static func decodeDataURL(_ raw: String) -> Data? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.lowercased().hasPrefix("data:image/"),
          let comma = trimmed.firstIndex(of: ",")
    else { return nil }
    let header = trimmed[..<comma].lowercased()
    let body = String(trimmed[trimmed.index(after: comma)...])
    if header.contains(";base64") {
      return Data(base64Encoded: body, options: .ignoreUnknownCharacters)
    }
    if let unescaped = body.removingPercentEncoding {
      return Data(unescaped.utf8)
    }
    return Data(body.utf8)
  }

  static func looksLikeSVG(_ data: Data) -> Bool {
    let prefix = String(decoding: data.prefix(512), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    return prefix.hasPrefix("<svg") || (prefix.hasPrefix("<?xml") && prefix.contains("<svg")) || prefix.contains("<svg ")
  }

  static func decodeRaster(data: Data) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let count = CGImageSourceGetCount(source)
    guard count > 0 else { return nil }
    var bestIndex = -1
    var bestArea = 0
    var bestWidth = 0
    var bestHeight = 0
    for index in 0..<count {
      guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
            let w = props[kCGImagePropertyPixelWidth] as? Int,
            let h = props[kCGImagePropertyPixelHeight] as? Int,
            w > 0, h > 0,
            w <= Self.maximumSourceDimension,
            h <= Self.maximumSourceDimension
      else { continue }
      let area = w * h
      if area > bestArea {
        bestArea = area
        bestIndex = index
        bestWidth = w
        bestHeight = h
      }
    }
    guard bestIndex >= 0,
          min(bestWidth, bestHeight) >= Self.minimumPixels,
          max(bestWidth, bestHeight) <= Self.maximumSourceDimension
    else { return nil }
    if max(bestWidth, bestHeight) > Self.maximumPixels {
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: Self.maximumPixels,
      ]
      return CGImageSourceCreateThumbnailAtIndex(source, bestIndex, options as CFDictionary)
    }
    return CGImageSourceCreateImageAtIndex(source, bestIndex, nil)
  }

  private static func renderSquare(_ image: CGImage, side: Int, cropRect: CGRect? = nil) -> CGImage? {
    let sourceImage: CGImage
    if let cropRect, let cropped = image.cropping(to: cropRect) {
      sourceImage = cropped
    } else {
      sourceImage = image
    }
    guard let context = CGContext(
      data: nil,
      width: side,
      height: side,
      bitsPerComponent: 8,
      bytesPerRow: side * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    ) else { return nil }
    context.interpolationQuality = .high
    let scale = CGFloat(side) / CGFloat(max(sourceImage.width, sourceImage.height))
    let width = CGFloat(sourceImage.width) * scale
    let height = CGFloat(sourceImage.height) * scale
    let rect = CGRect(
      x: (CGFloat(side) - width) / 2,
      y: (CGFloat(side) - height) / 2,
      width: width,
      height: height
    )
    context.draw(sourceImage, in: rect)
    return context.makeImage()
  }

  /// Inspects alpha and luminance:
  /// - Rejects blank or flat single-pixel-value images.
  /// - Crops macOS/iOS squircle transparent gutters when the interior is opaque.
  /// - Flags transparent glyphs for neutral backing + padding.
  private static func prepare(_ square: CGImage, side: Int) -> (image: CGImage, backing: Backing)? {
    guard let data = square.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return nil }
    let w = square.width
    let h = square.height
    let stride = square.bytesPerRow
    guard w > 0, h > 0 else { return nil }

    var minX = w, minY = h, maxX = -1, maxY = -1
    var maxAlpha = 0
    var transparentCount = 0
    var visibleCount = 0
    var luminanceSum = 0.0

    let firstR = Int(bytes[0]), firstG = Int(bytes[1]), firstB = Int(bytes[2]), firstA = Int(bytes[3])
    var allFlat = true

    let centerMinX = Int(Double(w) * 0.22)
    let centerMaxX = Int(Double(w) * 0.78)
    let centerMinY = Int(Double(h) * 0.22)
    let centerMaxY = Int(Double(h) * 0.78)
    var centerTotal = 0
    var centerOpaque = 0

    for y in 0..<h {
      for x in 0..<w {
        let offset = y * stride + x * 4
        let r = Int(bytes[offset])
        let g = Int(bytes[offset + 1])
        let b = Int(bytes[offset + 2])
        let a = Int(bytes[offset + 3])
        if a > maxAlpha { maxAlpha = a }
        if allFlat,
           abs(r - firstR) > 4 || abs(g - firstG) > 4 || abs(b - firstB) > 4 || abs(a - firstA) > 4
        {
          allFlat = false
        }
        if a < 32 {
          transparentCount += 1
        } else {
          if x < minX { minX = x }
          if x > maxX { maxX = x }
          if y < minY { minY = y }
          if y > maxY { maxY = y }
        }
        if a >= 128 {
          visibleCount += 1
          let alphaNorm = Double(a)
          luminanceSum += (0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)) / alphaNorm
        }
        if x >= centerMinX && x < centerMaxX && y >= centerMinY && y < centerMaxY {
          centerTotal += 1
          if a >= 235 { centerOpaque += 1 }
        }
      }
    }

    guard maxAlpha >= 16, !allFlat, maxX >= minX, maxY >= minY else { return nil }
    let totalPixels = w * h
    let transparentFraction = Double(transparentCount) / Double(totalPixels)
    let centerOpaqueFraction = centerTotal > 0 ? Double(centerOpaque) / Double(centerTotal) : 0

    // A pre-masked squircle app icon (such as a macOS 1024px icon with a ~9% transparent outer gutter)
    // has a solid opaque center (`centerOpaqueFraction >= 0.92`) and a symmetric outer margin.
    // Cropping to its inner bounds lets it fill the rounded tile cleanly without a double-border gap.
    if transparentFraction > 0.04, centerOpaqueFraction >= 0.92 {
      let boxW = maxX - minX + 1
      let boxH = maxY - minY + 1
      let insetX = max(minX, w - 1 - maxX)
      let insetY = max(minY, h - 1 - maxY)
      let cornerClear = max(insetX, insetY) + max(1, Int(Double(min(boxW, boxH)) * 0.03))
      if cornerClear * 2 < min(w, h) {
        let crop = CGRect(
          x: CGFloat(cornerClear),
          y: CGFloat(cornerClear),
          width: CGFloat(w - cornerClear * 2),
          height: CGFloat(h - cornerClear * 2)
        )
        if let cropped = renderSquare(square, side: side, cropRect: crop) {
          return (cropped, .fullBleed)
        }
      }
      return (square, .fullBleed)
    }

    // Transparent glyph or logo mark: pad on a contrasting neutral backing.
    if transparentFraction >= 0.18, centerOpaqueFraction < 0.90, visibleCount > 0 {
      let meanLuminance = luminanceSum / Double(visibleCount)
      let backing: Backing = meanLuminance < 0.25 ? .paddedLight : .paddedDark
      return (square, backing)
    }

    return (square, .fullBleed)
  }

  private static func encodePNG(_ image: CGImage) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
      return nil
    }
    CGImageDestinationAddImage(destination, image, nil)
    return CGImageDestinationFinalize(destination) ? data as Data : nil
  }
}
