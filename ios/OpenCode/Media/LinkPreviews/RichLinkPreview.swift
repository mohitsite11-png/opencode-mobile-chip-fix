import Foundation
import ImageIO
import Synchronization
import UIKit
import UniformTypeIdentifiers

/// Only service-owned identifiers leave the phone. No arbitrary OG fetches,
/// response-provided image URLs, credentials, query strings or redirects.
nonisolated enum RichLinkSource: Equatable, Sendable {
  case github(GitHubLink)
  case youtube(String)

  init?(_ url: URL) {
    guard LinkPreviewPolicy.isPreviewable(url) else { return nil }
    if let link = GitHubLink(url) { self = .github(link); return }
    let host = url.host()?.lowercased()
    let parts = url.path.split(separator: "/").map(String.init)
    let id: String?
    switch host {
    case "youtu.be" where parts.count == 1: id = parts[0]
    case "youtube.com", "www.youtube.com", "m.youtube.com":
      if parts == ["watch"] {
        let values = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "v" } ?? []
        id = values.count == 1 ? values[0].value : nil
      } else if parts.count == 2, ["shorts", "embed", "live"].contains(parts[0]) {
        id = parts[1]
      } else { id = nil }
    default: id = nil
    }
    guard let id, id.count == 11,
          id.utf8.allSatisfy({ Self.identifierByte($0) || $0 == 95 }) else { return nil }
    self = .youtube(id)
  }

  static func identifierByte(_ byte: UInt8) -> Bool {
    (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45
  }

  var request: URLRequest {
    switch self {
    case let .github(link):
      return Self.request(URL(string: "https://api.github.com/repos/\(link.repository)\(link.apiPath)")!)
    case let .youtube(id):
      var url = URLComponents(string: "https://www.youtube.com/oembed")!
      url.queryItems = [.init(name: "url", value: "https://www.youtube.com/watch?v=\(id)"), .init(name: "format", value: "json")]
      return Self.request(url.url!)
    }
  }

  static func request(_ url: URL) -> URLRequest {
    var request = URLRequest(url: url)
    request.timeoutInterval = 6
    request.httpShouldHandleCookies = false
    request.allowsConstrainedNetworkAccess = false
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("OpenCode-iOS-LinkPreview", forHTTPHeaderField: "User-Agent")
    return request
  }

  func metadata(from data: Data) -> LinkPreviewMetadata? {
    guard data.count <= 1 << 20 else { return nil }
    switch self {
    case let .github(link): return link.metadata(from: data)
    case .youtube:
      struct Video: Decodable { var title: String; var author_name: String? }
      guard let video = try? JSONDecoder().decode(Video.self, from: data), !video.title.isEmpty else { return nil }
      return LinkPreviewMetadata(kind: .video, title: String(video.title.prefix(300)), text: video.author_name.map { String($0.prefix(100)) }, site: "YouTube")
    }
  }

  var imageURL: URL? {
    guard case let .youtube(id) = self else { return nil }
    return URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")
  }
}

nonisolated struct GitHubLink: Equatable, Sendable {
  enum Kind: String, Codable, Sendable { case repository, issue, pullRequest, commit }
  var repository: String
  var kind: Kind
  var reference: String?

  private static let reservedOwners: Set<String> = [
    "about", "codespaces", "collections", "customer-stories", "discussions", "enterprise",
    "events", "explore", "features", "issues", "login", "marketplace", "new", "notifications",
    "orgs", "organizations", "pricing", "pulls", "readme", "search", "security", "settings",
    "signup", "site", "sponsors", "team", "topics", "trending", "users",
  ]

  init?(_ url: URL) {
    guard LinkPreviewPolicy.isPreviewable(url), url.host()?.lowercased() == "github.com",
          !url.path(percentEncoded: true).contains("%") else { return nil }
    let parts = url.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
    guard parts.count == 2 || parts.count == 4,
          (1...39).contains(parts[0].count), parts[0].utf8.allSatisfy(RichLinkSource.identifierByte),
          !Self.reservedOwners.contains(parts[0].lowercased()),
          (1...100).contains(parts[1].count), parts[1] != ".", parts[1] != "..",
          parts[1].utf8.allSatisfy({ RichLinkSource.identifierByte($0) || $0 == 95 || $0 == 46 }) else { return nil }
    repository = parts[0] + "/" + parts[1]
    if parts.count == 2 { kind = .repository; return }
    reference = parts[3]
    switch parts[2] {
    case "issues", "pull":
      guard (1...10).contains(parts[3].count), parts[3].utf8.allSatisfy({ (48...57).contains($0) }),
            let number = UInt64(parts[3]), number > 0 else { return nil }
      kind = parts[2] == "pull" ? .pullRequest : .issue
    case "commit":
      guard (7...40).contains(parts[3].count), parts[3].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }) else { return nil }
      kind = .commit
    default: return nil
    }
  }

  var apiPath: String {
    switch kind {
    case .repository: ""
    case .issue: "/issues/\(reference!)"
    case .pullRequest: "/pulls/\(reference!)"
    case .commit: "/commits/\(reference!)"
    }
  }

  /// What the URL alone says: `acme/widget #1251`, before any metadata.
  var caption: String { GitHubPreview(repository: repository, kind: kind, reference: reference).caption }

  func metadata(from data: Data) -> LinkPreviewMetadata? {
    guard let value = try? JSONDecoder().decode(Response.self, from: data) else { return nil }
    let title: String?
    switch kind {
    case .repository: title = value.full_name
    case .issue, .pullRequest: title = value.title
    case .commit: title = value.commit?.message.components(separatedBy: .newlines).first
    }
    guard let title, !title.isEmpty else { return nil }
    let state: GitHubPreview.State?
    switch kind {
    case .issue:
      state = value.state == "open" ? .open : value.state == "closed" ? (value.state_reason == "not_planned" ? .notPlanned : .completed) : nil
    case .pullRequest:
      state = value.merged == true ? .merged : value.state == "closed" ? .closed : value.draft == true ? .draft : value.state == "open" ? .open : nil
    default: state = nil
    }
    let user = value.user ?? value.author ?? value.owner
    let authorName = user?.login ?? value.commit?.author?.name
    let details = GitHubPreview(
      repository: repository, kind: kind, reference: reference, state: state,
      author: authorName,
      labels: value.labels?.prefix(3).map { String($0.name.prefix(40)) },
      additions: value.additions ?? value.stats?.additions, deletions: value.deletions ?? value.stats?.deletions,
      comments: value.comments, stars: value.stargazers_count, language: value.language
    )
    return LinkPreviewMetadata(kind: .github, title: String(title.prefix(300)), text: value.description.map { String($0.prefix(300)) }, site: "GitHub", github: details)
  }

  private struct Response: Decodable {
    struct User: Decodable { var login: String }
    struct Label: Decodable { var name: String }
    struct CommitAuthor: Decodable { var name: String? }
    struct Commit: Decodable { var message: String; var author: CommitAuthor? }
    struct Stats: Decodable { var additions: Int?; var deletions: Int? }
    var title: String?; var full_name: String?; var description: String?
    var state: String?; var state_reason: String?; var merged: Bool?; var draft: Bool?
    var user: User?; var owner: User?; var author: User?; var labels: [Label]?
    var additions: Int?; var deletions: Int?; var comments: Int?; var stargazers_count: Int?; var language: String?
    var commit: Commit?; var stats: Stats?
  }
}

nonisolated struct GitHubPreview: Codable, Equatable, Sendable {
  enum State: String, Codable, Sendable {
    case open = "Open", closed = "Closed", merged = "Merged", draft = "Draft", completed = "Completed", notPlanned = "Not planned"
  }
  var repository: String
  var kind: GitHubLink.Kind
  var reference: String? = nil
  var state: State? = nil
  var author: String? = nil
  var labels: [String]? = nil
  var additions: Int? = nil
  var deletions: Int? = nil
  var comments: Int? = nil
  var stars: Int? = nil
  var language: String? = nil

  var caption: String {
    guard let reference else { return repository }
    return repository + (kind == .commit ? " · " + String(reference.prefix(7)) : " #" + reference)
  }
}

/// A link's picture, decoded the first time it's drawn: only the card over a
/// link's hold menu shows it, so a transcript row never pays for its pixels.
/// Nil for data whose header names no image.
nonisolated struct LinkPreviewBitmap: Equatable, Sendable {
  private let data: Data
  private let decoded = Decoded()

  init?(_ data: Data) {
    guard LinkPreviewArtwork.isImage(data) else { return nil }
    self.data = data
  }

  var image: UIImage { decoded.image { LinkPreviewArtwork.decode(data, pixels: 960).map(UIImage.init(cgImage:)) } }

  static func == (lhs: Self, rhs: Self) -> Bool { lhs.data == rhs.data }

  private final class Decoded: Sendable {
    private let value = Mutex<UIImage?>(nil)

    func image(_ decode: () -> UIImage?) -> UIImage {
      value.withLock { value in
        if let value { return value }
        let image = decode() ?? UIImage()
        value = image
        return image
      }
    }
  }
}

/// ImageIO downsamples before decoding pixels; even a huge source image
/// never becomes a full-resolution UIKit bitmap. Caches keep the small JPEG.
nonisolated enum LinkPreviewArtwork {
  static func thumbnail(_ data: Data, pixels: Int = 960) -> Data? {
    guard let image = decode(data, pixels: pixels) else { return nil }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return output as Data
  }

  /// Whether the header names an image, without decoding its pixels.
  static func isImage(_ data: Data) -> Bool {
    guard data.count <= 2 << 20,
          let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    else { return false }
    return (properties[kCGImagePropertyPixelWidth] as? Int ?? 0) > 0 && (properties[kCGImagePropertyPixelHeight] as? Int ?? 0) > 0
  }

#if DEBUG
  /// Counts pixel decodes while a test holds it.
  @TaskLocal static var decodes: NewMessagesMark.Tally?
#endif

  fileprivate static func decode(_ data: Data, pixels: Int) -> CGImage? {
#if DEBUG
    decodes?.add(1)
#endif
    guard data.count <= 2 << 20,
          let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(source, 0, [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: pixels,
      kCGImageSourceShouldCacheImmediately: true,
    ] as CFDictionary)
  }
}
