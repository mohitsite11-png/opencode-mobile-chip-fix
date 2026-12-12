import Foundation

nonisolated struct OpenCodePairingLink: Equatable, Sendable {
  /// Scheme, host and port only; the server API lives at its root. The
  /// first listed address.
  var origin: String
  var code: String
  /// The other addresses a QR payload listed, redeemed concurrently with `origin`.
  var alternateOrigins: [String] = []
  /// The name the link suggests for the server it pairs (`name` in the QR
  /// payload or deep link), such as “Anomaly Box”.
  var name: String?

  /// Every address to redeem at, in listed order, deduplicated.
  var candidateOrigins: [String] {
    var seen: Set<String> = []
    return ([origin] + alternateOrigins).filter { seen.insert($0).inserted }
  }

  /// A custom-scheme deep link that opens OpenCode directly without
  /// triggering a Safari or Messages webpage preview (`GET /auth/connect/<code>`).
  var deepLinkURL: URL? {
    var components = URLComponents()
    components.scheme = "opencode-ios"
    components.host = "pair"
    components.queryItems = [URLQueryItem(name: "code", value: code)]
      + candidateOrigins.map { URLQueryItem(name: "url", value: $0) }
      + (name.map { [URLQueryItem(name: "name", value: $0)] } ?? [])
    return components.url
  }

  /// The deduplicated candidate origins that redemption will contact, omitting
  /// loopback addresses whenever at least one non-loopback origin is present.
  /// Deduplicated by `(scheme, hostname, effective port)` so `http://box` (80)
  /// and `https://box` (443) both remain in the redemption set while `http://box`
  /// and `http://BOX:80` collapse.
  var redeemOrigins: [String] {
    let reachable = candidateOrigins.filter { !OpenCodeServer.isLoopback($0) }
    let candidates = reachable.isEmpty ? candidateOrigins : reachable
    var seenKeys: Set<String> = []
    return candidates.filter { origin in
      seenKeys.insert(Self.originDedupKey(origin)).inserted
    }
  }

  private static func originDedupKey(_ origin: String) -> String {
    guard let components = URLComponents(string: origin.trimmingCharacters(in: .whitespacesAndNewlines)),
          let scheme = components.scheme?.lowercased(),
          let host = components.host?.lowercased(), !host.isEmpty
    else { return origin.lowercased() }
    let effectivePort = components.port ?? (scheme == "https" ? 443 : 80)
    return "\(scheme)://\(host):\(effectivePort)"
  }

  /// A copy whose candidate origins are restricted to `redeemOrigins`, so the
  /// confirmation alert and redemption use the exact same origin list.
  var normalizedForRedemption: Self {
    let origins = redeemOrigins
    guard let first = origins.first else { return self }
    return Self(
      origin: first,
      code: code,
      alternateOrigins: Array(origins.dropFirst()),
      name: name
    )
  }

  /// The unauthenticated server descriptor representing this pairing link's
  /// reachable candidate addresses.
  var server: OpenCodeServer {
    let candidates = redeemOrigins
    return OpenCodeServer(
      url: candidates[0],
      username: "opencode",
      password: "",
      alternateURLs: Array(candidates.dropFirst()),
      name: name
    )
  }

  /// Every saved server entry this pairing link would replace.
  func replacedServers(in savedServers: [OpenCodeServer]) -> [OpenCodeServer] {
    let candidate = server
    let origins = redeemOrigins
    var seen: Set<String> = []
    return savedServers.filter { saved in
      let matches = candidate.supersedes(saved)
        || origins.contains { origin in
          saved.url == origin
            || saved.candidateURLs.contains(origin)
            || URL(string: origin).map(saved.matchesOrigin(of:)) == true
        }
      return matches && seen.insert(saved.persistenceID).inserted
    }
  }

  static func decode(_ text: String) -> Self? {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.hasPrefix("{") { return decodePayload(text) }
    return decodeDeepLink(text) ?? decodePairPage(text) ?? decodeLink(text)
  }

  /// Whether `text` is `https://opencode.ai/pair`, the page a pairing QR opens, even when its
  /// fragment is malformed, so the app shows a pairing error instead of ignoring it.
  static func isPairPage(_ text: String) -> Bool {
    guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
          components.scheme?.lowercased() == "https",
          components.host?.lowercased() == "opencode.ai"
    else { return false }
    return components.path == "/pair" || components.path == "/pair/"
  }

  /// `https://opencode.ai/pair#<payload>`: the payload is base64url JSON `{"code","urls"}`, in the
  /// fragment so it never reaches a server. Never log the fragment.
  private static func decodePairPage(_ text: String) -> Self? {
    guard isPairPage(text),
          let components = URLComponents(string: text),
          components.user == nil, components.password == nil, components.port == nil, components.query == nil,
          let fragment = components.percentEncodedFragment, !fragment.isEmpty,
          let json = base64URLDecoded(fragment)
    else { return nil }
    return decodePayload(json)
  }

  /// Base64url with or without padding; nil for anything else.
  private static func base64URLDecoded(_ text: String) -> String? {
    guard text.unicodeScalars.allSatisfy({
      $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == "=")
    }) else { return nil }
    var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    base64 = base64.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
    guard let data = Data(base64Encoded: base64) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  /// Whether `text` uses the app's pairing deep-link scheme and host
  /// (`opencode://pair`, `opencode-ios://pair`, `opencode://connect`,
  /// `opencode-ios://connect`), even when its query or code is malformed so the
  /// caller can show a pairing error rather than ignoring the tap or treating
  /// it as an HTTP server address.
  static func isPairingScheme(_ text: String) -> Bool {
    guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
          let scheme = components.scheme?.lowercased(),
          scheme == "opencode" || scheme == "opencode-ios",
          let host = components.host?.lowercased()
    else { return false }
    return host == "pair" || host == "connect"
  }

  /// Whether `text` is an HTTP(S) URL targeting the reserved `/auth/connect`
  /// pairing route, even when it carries a query, fragment, or malformed code.
  static func isPairingHTTPPath(_ text: String) -> Bool {
    guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
          let scheme = components.scheme?.lowercased(),
          scheme == "http" || scheme == "https",
          components.host?.isEmpty == false
    else { return false }
    let parts = components.path.split(separator: "/", omittingEmptySubsequences: true)
    return parts.count >= 2 && parts[0] == "auth" && parts[1] == "connect"
  }

  /// Whether `text` targets a pairing deep link or the reserved `/auth/connect`
  /// HTTP(S) endpoint, regardless of whether its payload decodes cleanly.
  static func isPairingEndpoint(_ text: String) -> Bool {
    isPairingScheme(text) || isPairingHTTPPath(text) || isPairPage(text)
  }

  static func shouldHandleOpenURL(_ url: URL) -> Bool {
    let text = url.absoluteString
    return decode(text) != nil || isPairingEndpoint(text)
  }

  /// The URL to copy or share: for a valid pairing link, its non-fetching
  /// `opencode-ios://pair` deep link so Safari or Messages previews cannot
  /// consume the single-use code; `nil` for a malformed pairing link; the URL
  /// itself for everything else.
  static func shareableURL(for url: URL) -> URL? {
    guard shouldHandleOpenURL(url) else { return url }
    return decode(url.absoluteString)?.deepLinkURL
  }

  /// No candidate is reachable from another device.
  var isLoopback: Bool { candidateOrigins.allSatisfy(OpenCodeServer.isLoopback) }

  nonisolated private struct Payload: Decodable {
    var code: String
    var urls: [String]
    var name: String?
  }

  /// One malformed address rejects the whole code.
  private static func decodePayload(_ text: String) -> Self? {
    guard let payload = try? JSONDecoder().decode(Payload.self, from: Data(text.utf8)),
          isCode(payload.code)
    else { return nil }
    return validatedLink(code: payload.code, rawURLs: payload.urls, name: payload.name)
  }

  private static func decodeDeepLink(_ text: String) -> Self? {
    guard isPairingScheme(text),
          let link = URLComponents(string: text),
          link.user == nil, link.password == nil, link.port == nil, link.fragment == nil,
          let queryItems = link.queryItems, !queryItems.isEmpty
    else { return nil }
    let pathCode: String?
    if link.path.isEmpty || link.path == "/" {
      pathCode = nil
    } else {
      let parts = link.path.split(separator: "/", omittingEmptySubsequences: false)
      guard parts.count == 2, parts[0].isEmpty, !parts[1].isEmpty else { return nil }
      pathCode = String(parts[1])
    }
    var queryCode: String?
    var rawURLs: [String] = []
    var name: String?
    for item in queryItems {
      switch item.name.lowercased() {
      case "code":
        guard queryCode == nil, let value = item.value, !value.isEmpty else { return nil }
        queryCode = value
      case "url":
        guard let value = item.value, !value.isEmpty else { return nil }
        rawURLs.append(value)
      case "urls":
        guard let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if value.hasPrefix("[") {
          guard let decoded = try? JSONDecoder().decode([String].self, from: Data(value.utf8)),
                !decoded.isEmpty
          else { return nil }
          rawURLs.append(contentsOf: decoded)
        } else {
          rawURLs.append(value)
        }
      case "name":
        guard name == nil else { return nil }
        name = item.value
      default:
        // Reject credential-bearing (`username`, `password`, `token`) or unknown parameters.
        return nil
      }
    }
    if let pathCode, let queryCode, pathCode != queryCode { return nil }
    guard let code = queryCode ?? pathCode, isCode(code) else { return nil }
    return validatedLink(code: code, rawURLs: rawURLs, name: name)
  }

  /// A blank `name` counts as none.
  private static func validatedLink(code: String, rawURLs: [String], name: String?) -> Self? {
    let addresses = rawURLs.map(normalizedOrigin)
    guard !addresses.isEmpty, !addresses.contains(nil) else { return nil }
    var seen: Set<String> = []
    let origins = addresses.compactMap { $0 }.filter { seen.insert($0).inserted }
    let name = name?.trimmingCharacters(in: .whitespacesAndNewlines)
    return Self(
      origin: origins[0], code: code, alternateOrigins: Array(origins.dropFirst()), name: name?.isEmpty == false ? name : nil
    )
  }

  private static func decodeLink(_ text: String) -> Self? {
    guard var link = URLComponents(string: text) else { return nil }
    let parts = link.path.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 4, parts[0].isEmpty, parts[1] == "auth", parts[2] == "connect",
          isCode(String(parts[3]))
    else { return nil }
    link.path = ""
    guard let address = link.string.flatMap(normalizedOrigin) else { return nil }
    return Self(origin: address, code: String(parts[3]))
  }

  /// A server base URL normalized to its origin: HTTP(S), a host, no
  /// credentials, query, fragment or path beyond `/`.
  private static func normalizedOrigin(_ address: String) -> String? {
    guard var components = URLComponents(string: address),
          components.hasValidServerOrigin,
          components.path.isEmpty || components.path == "/",
          let scheme = components.scheme?.lowercased()
    else { return nil }
    components.scheme = scheme
    components.path = ""
    return components.url?.absoluteString
  }

  /// Base64url, as the server mints them.
  private static func isCode(_ code: String) -> Bool {
    !code.isEmpty && code.unicodeScalars.allSatisfy {
      $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_")
    }
  }
}

nonisolated private extension URLComponents {
  var hasValidServerOrigin: Bool {
    guard let scheme = scheme?.lowercased(), ["http", "https"].contains(scheme),
          let host, !host.isEmpty,
          url != nil, user == nil, password == nil,
          query == nil, fragment == nil
    else { return false }
    return port.map { (1...65535).contains($0) } ?? true
  }
}
