import Foundation

/// A normalised public link. First-party metadata sources are selected by
/// strict URL shapes in `RichLinkSource`; arbitrary web pages aren't fetched.
nonisolated enum LinkPreviewTarget: Hashable, Sendable {
  case xPost(handle: String, id: String)
  case web(URL)

  /// A previewable link, normalised; nil for anything private.
  init?(_ url: URL) {
    guard LinkPreviewPolicy.isPreviewable(url), let url = LinkPreviewPolicy.normalized(url) else { return nil }
    if url.host() == "x.com", let post = Self.xPost(path: url.path) {
      self = .xPost(handle: post.handle, id: post.id)
    } else {
      self = .web(url)
    }
  }

  /// The normalised URL: the cache key and what a tap opens.
  var url: URL {
    switch self {
    case let .xPost(handle, id): URL(string: "https://x.com/\(handle)/status/\(id)")!
    case let .web(url): url
    }
  }

  var key: String { url.absoluteString }

  var loadsMetadata: Bool {
    if case .xPost = self { return true }
    return RichLinkSource(url) != nil
  }

  /// `/<handle>/status/<id>`, optionally followed by `/photo/1` and the like.
  private static func xPost(path: String) -> (handle: String, id: String)? {
    let parts = path.split(separator: "/", omittingEmptySubsequences: true)
    guard parts.count >= 3, parts[1] == "status" || parts[1] == "statuses" else { return nil }
    let handle = parts[0], id = parts[2]
    guard (1...15).contains(handle.count), handle.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }),
          (1...25).contains(id.count), id.allSatisfy({ $0.isASCII && $0.isNumber })
    else { return nil }
    return (String(handle), String(id))
  }
}

/// Which links may ever be previewed, and the one form each is keyed by.
nonisolated enum LinkPreviewPolicy {
  /// Public web pages only: never loopback, private or tailnet hosts, IP
  /// literals, custom ports, embedded credentials, or URLs that carry a token
  /// or signature in their query.
  static func isPreviewable(_ url: URL) -> Bool {
    isPublicWebURL(url)
  }

  static func isPublicWebURL(
    _ url: URL,
    allowsCustomPort: Bool = false,
    allowsLoopback: Bool = false,
    allowsTailnetImages: Bool = false
  ) -> Bool {
    guard !OpenCodePairingLink.shouldHandleOpenURL(url),
          let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
          components.user == nil, components.password == nil,
          let host = components.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
          !host.isEmpty
    else { return false }
    if allowsLoopback, BrowserLinkPolicy.isLoopback(host) { return true }
    if allowsTailnetImages, scheme == "https", host.hasSuffix(".ts.net"), host.split(separator: ".").count == 4 {
      return !(components.queryItems ?? []).contains { isCredential($0.name) }
    }
    if !allowsCustomPort, let port = components.port, port != 443, port != 80 { return false }
    if isIPLiteral(host) { return false }
    // A single label (`intranet`, `nas`) is a local name.
    guard host.contains(".") else { return false }
    if privateSuffixes.contains(where: { host == String($0.dropFirst()) || host.hasSuffix($0) }) { return false }
    return !(components.queryItems ?? []).contains { isCredential($0.name) }
  }

  /// Lowercased scheme and host, X's other hosts folded into x.com, without
  /// the fragment, trailing slash, or tracking and share parameters.
  static func normalized(_ url: URL) -> URL? {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let scheme = components.scheme?.lowercased(),
          var host = components.host?.lowercased()
    else { return nil }
    if host.hasSuffix(".") { host.removeLast() }
    if xHosts.contains(host) { host = "x.com" }
    components.scheme = scheme
    components.host = host
    components.fragment = nil
    let items = (components.queryItems ?? []).filter { item in
      let name = item.name.lowercased()
      if name.hasPrefix("utm_") || trackingParameters.contains(name) { return false }
      // X's share links add `s` (the platform) and `t` (a per-share tracker).
      return !(host == "x.com" && (name == "s" || name == "t"))
    }
    components.queryItems = items.isEmpty ? nil : items
    if components.path.count > 1, components.path.hasSuffix("/") { components.path.removeLast() }
    return components.url
  }

  static func displayHost(_ url: URL) -> String {
    let host = url.host()?.lowercased() ?? url.absoluteString
    return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
  }

  private static let xHosts: Set<String> = ["twitter.com", "www.twitter.com", "mobile.twitter.com", "www.x.com", "mobile.x.com"]
  private static let trackingParameters: Set<String> = ["fbclid", "gclid", "dclid", "igshid", "mc_cid", "mc_eid", "ref_src", "ref_url", "si"]
  private static let privateSuffixes = [
    ".localhost", ".local", ".internal", ".intranet", ".lan", ".home", ".corp", ".home.arpa",
    ".test", ".invalid", ".ts.net", ".onion",
  ]

  private static func isIPLiteral(_ host: String) -> Bool {
    if host.contains(":") || host.hasPrefix("[") { return true }
    let labels = host.split(separator: ".")
    return !labels.isEmpty && labels.allSatisfy { $0.allSatisfy(\.isNumber) }
  }

  private static func isCredential(_ name: String) -> Bool {
    let name = name.lowercased()
    let exact: Set<String> = [
      "key", "apikey", "api_key", "auth", "authorization", "code", "sig", "sid", "session", "sessionid",
      "jwt", "otp", "ticket", "pass", "pwd", "credential", "credentials", "x-amz-credential", "x-goog-credential",
    ]
    return exact.contains(name) || ["token", "signature", "secret", "password"].contains { name.contains($0) }
  }
}

/// The links a reply names, in order, once each.
nonisolated enum LinkPreviewExtractor {
  private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

  static func targets(in blocks: [OpenCodeMarkdownBlock], limit: Int = 6) -> [LinkPreviewTarget] {
    labeledTargets(in: blocks, limit: limit).map(\.target)
  }

  /// The same links, each with the text a Markdown link gave it (`[Docs](…)`
  /// is “Docs”); nil for a bare URL or a label that only repeats the URL.
  static func labeledTargets(in blocks: [OpenCodeMarkdownBlock], limit: Int = 6) -> [(target: LinkPreviewTarget, label: String?)] {
    var seen = Set<String>()
    var result: [(target: LinkPreviewTarget, label: String?)] = []
    func add(_ url: URL, label: String? = nil) {
      guard result.count < limit, let target = LinkPreviewTarget(url),
             seen.insert(target.key).inserted
      else { return }
      let label = label?.trimmingCharacters(in: .whitespacesAndNewlines)
      let readable = label.flatMap { $0.isEmpty || $0.contains("://") || $0 == url.host() ? nil : $0 }
      result.append((target, readable))
    }
    for block in blocks {
      // Appended PR blocks are derived by an older prefix matcher. Read the
      // original prose URL only: a derived block may have lost a credential
      // query or matched just a prefix of a longer URL.
      for text in texts(in: block.kind) {
        // A label styled in parts (`[**Docs** page](…)`) is several runs.
        var labels: [URL: String] = [:]
        for (link, range) in text.runs[\.link] {
          if let link, labels[link] == nil { labels[link] = String(text[range].characters) }
        }
        // In reading order: a run's link, or bare URLs the Markdown left as
        // its text. A URL in inline code is code, not a link.
        for run in text.runs {
          if let link = run.link {
            add(link, label: labels[link])
            continue
          }
          if run.inlinePresentationIntent?.contains(.code) == true { continue }
          let plain = String(text[run.range].characters)
          guard plain.contains("://") else { continue }
          for match in detector?.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) ?? [] {
            if let url = match.url { add(url) }
          }
        }
      }
    }
    return result
  }

  private static func texts(in kind: OpenCodeMarkdownBlock.Kind) -> [AttributedString] {
    switch kind {
    case let .paragraph(text), let .numberedItem(_, text), let .listItem(_, _, text),
         let .blockquote(text), let .heading(_, text):
      [text]
    case let .table(header, rows): header + rows.flatMap { $0 }
    case .code, .image, .pullRequest, .divider, .files, .math, .mermaid: []
    }
  }
}

/// What is known about a link beyond its URL. Posts come from X's oEmbed;
/// pages are the seam for metadata the server supplies with a reply.
nonisolated struct LinkPreviewMetadata: Codable, Equatable, Sendable {
  enum Kind: String, Codable, Sendable { case post, page, github, video }
  var kind: Kind
  /// A post's author, or a page's title.
  var title: String
  /// A post's handle, without the @.
  var handle: String? = nil
  /// A post's text, or a page's description.
  var text: String? = nil
  /// A page's site name.
  var site: String? = nil
  /// The site's icon as a `data:image/…;base64,` URL; it takes the place of
  /// the one from the icon service.
  var icon: String? = nil
  var github: GitHubPreview? = nil
  /// Bounded, downsampled image bytes, never a URL a view fetches itself.
  var image: Data? = nil
}

nonisolated enum LinkPreviewResult: Equatable, Sendable {
  case loaded(LinkPreviewMetadata)
  /// Nothing to show beyond the URL (a deleted or protected post).
  case unavailable
  /// Not fetched now (offline, Low Data Mode); a later view tries again.
  case deferred
}

/// X's oEmbed endpoint: a request carrying only the handle and post ID, and
/// the author and text from its answer.
nonisolated enum XOEmbed {
  static func request(handle: String, id: String) -> URLRequest {
    var components = URLComponents(string: "https://publish.x.com/oembed")!
    components.queryItems = [
      URLQueryItem(name: "url", value: "https://x.com/\(handle)/status/\(id)"),
      URLQueryItem(name: "omit_script", value: "1"),
      URLQueryItem(name: "dnt", value: "true"),
    ]
    var request = URLRequest(url: components.url!)
    request.timeoutInterval = 10
    request.httpShouldHandleCookies = false
    request.allowsConstrainedNetworkAccess = false
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    return request
  }

  private struct Response: Decodable {
    let author_name: String?
    let author_url: String?
    let html: String?
  }

  static func metadata(from data: Data, handle: String) -> LinkPreviewMetadata? {
    guard let response = try? JSONDecoder().decode(Response.self, from: data),
          let author = response.author_name?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    else { return nil }
    let authorHandle = response.author_url.flatMap(URL.init(string:))?.lastPathComponent
    return LinkPreviewMetadata(
      kind: .post,
      title: author,
      handle: authorHandle.flatMap { $0.isEmpty || $0 == "/" ? nil : $0 } ?? handle,
      text: response.html.flatMap(postText(fromHTML:))
    )
  }

  /// The text of the embed's first paragraph, as plain text: tags removed,
  /// line breaks kept, entities decoded, and a trailing media link dropped.
  static func postText(fromHTML html: String) -> String? {
    guard let open = html.range(of: "<p"),
          let start = html[open.upperBound...].firstIndex(of: ">"),
          let close = html.range(of: "</p>", range: start..<html.endIndex)
    else { return nil }
    var text = String(html[html.index(after: start)..<close.lowerBound])
    text = text.replacing(/<br\s*\/?>/.ignoresCase(), with: "\n")
    text = text.replacing(/<[^>]+>/, with: "")
    text = decodeEntities(text)
    text = text.replacing(/\s*(pic\.(twitter|x)\.com\/\w+|https:\/\/t\.co\/\w+)\s*$/, with: "")
    return text.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
  }

  private static let named: [String: String] = [
    "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
    "mdash": "—", "ndash": "–", "hellip": "…", "rsquo": "’", "lsquo": "‘", "rdquo": "”", "ldquo": "“",
  ]

  private static func decodeEntities(_ text: String) -> String {
    text.replacing(/&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);/) { match in
      let name = String(match.output.1)
      if name.hasPrefix("#x"), let value = UInt32(name.dropFirst(2), radix: 16), let scalar = Unicode.Scalar(value) {
        return String(Character(scalar))
      }
      if name.hasPrefix("#"), let value = UInt32(name.dropFirst()), let scalar = Unicode.Scalar(value) {
        return String(Character(scalar))
      }
      return named[name] ?? String(match.output.0)
    }
  }
}
