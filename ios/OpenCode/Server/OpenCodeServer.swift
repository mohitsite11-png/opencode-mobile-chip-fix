import Foundation

/// A saved server: where it is, and how to authorize. Foundation only, so the
/// share extension compiles it too (it sends with the credentials the app
/// shares through `ShareCredentials`).
nonisolated struct OpenCodeServer: Equatable, Codable, Sendable, Identifiable {
  /// The address currently in use; every request goes here.
  var url: String
  var username: String
  var password: String
  /// Other addresses the same server answers on — a pairing code reports its
  /// loopback, LAN and tailnet URLs at once, and which one works depends on
  /// where the phone is. Probed in parallel when connecting.
  var alternateURLs: [String] = []
  /// The name the user gave this server on this iPhone; nil shows `defaultName`.
  var name: String?
  /// Sent with every request to this server (a proxy in front of it, such as
  /// Cloudflare Access, may need them). Kept in the keychain with the password.
  var headers: [Header] = []

  nonisolated struct Header: Equatable, Hashable, Codable, Sendable {
    var name: String
    var value: String

    /// An HTTP field name: one or more token characters (RFC 9110 §5.6.2).
    var hasValidName: Bool {
      !name.isEmpty && name.unicodeScalars.allSatisfy { Self.tokenCharacters.contains($0) }
    }

    /// A field value can't carry a line break, which would start another header.
    var hasValidValue: Bool {
      !value.contains(where: \.isNewline)
    }

    private static let tokenCharacters = CharacterSet(
      charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
    )
  }

  init(
    url: String,
    username: String,
    password: String,
    alternateURLs: [String] = [],
    name: String? = nil,
    headers: [Header] = []
  ) {
    self.url = url
    self.username = username
    self.password = password
    self.alternateURLs = alternateURLs
    self.name = name
    self.headers = headers
  }

  /// `alternateURLs`, `name` and `headers` post-date the first saved servers,
  /// so they must decode as absent rather than failing the whole record.
  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    url = try container.decode(String.self, forKey: .url)
    username = try container.decode(String.self, forKey: .username)
    password = try container.decode(String.self, forKey: .password)
    alternateURLs = try container.decodeIfPresent([String].self, forKey: .alternateURLs) ?? []
    name = try container.decodeIfPresent(String.self, forKey: .name)
    headers = try container.decodeIfPresent([Header].self, forKey: .headers) ?? []
  }

  /// The address currently in use. Saved entries are deduplicated by
  /// `persistenceID`, which survives a change of winning address.
  var id: String { url }

  /// Stable across whichever LAN/tailnet address won the latest connection.
  var persistenceID: String { ([username] + candidateURLs.sorted()).joined(separator: "|") }

  /// The same server under a changed address set or username still replaces
  /// its old entry rather than listing twice.
  func supersedes(_ saved: OpenCodeServer) -> Bool {
    saved.persistenceID == persistenceID || saved.url == url
  }

  /// Every address to try, primary first, deduplicated.
  var candidateURLs: [String] {
    var seen: Set<String> = []
    return ([url] + alternateURLs).filter { seen.insert($0).inserted }
  }

  /// "http://100.64.0.3:4096": scheme, host and port, lowercased, with the
  /// scheme's default port filled in, so two spellings of one address match.
  static func origin(_ url: String) -> String? {
    guard let components = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
          let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
          let host = components.host?.lowercased(), !host.isEmpty
    else { return nil }
    return "\(scheme)://\(host):\(components.port ?? (scheme == "https" ? 443 : 80))"
  }

  /// This server with `preferred`'s address order, when both list the same
  /// addresses. Pairing or the person set that order; which address answered
  /// last is runtime state (`ServerLinkClient`) and never reorders it.
  func keepingAddressOrder(of preferred: OpenCodeServer?) -> Self {
    guard let preferred, preferred.persistenceID == persistenceID else { return self }
    var server = self
    server.url = preferred.url
    server.alternateURLs = preferred.alternateURLs
    return server
  }

  func at(url: String) -> Self {
    Self(
      url: url,
      username: username,
      password: password,
      alternateURLs: candidateURLs.filter { $0 != url },
      name: name,
      headers: headers
    )
  }

  /// "127.0.0.1:4096" — the address in use, without its scheme.
  var host: String {
    guard let components = URLComponents(string: url), let host = components.host else { return url }
    guard let port = components.port else { return host }
    return "\(host):\(port)"
  }

  /// What the app calls this server: the user's name for it, else `defaultName`.
  var displayName: String {
    let chosen = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return chosen.isEmpty ? defaultName : chosen
  }

  /// The machine's name when an address carries one: the first label of a
  /// tailnet (`basebook.tail1234.ts.net`) or Bonjour (`basebook.local`) name,
  /// which a pairing code lists beside the address in use. Otherwise the
  /// address in use, shortened the same way.
  var defaultName: String {
    let named = candidateURLs.lazy
      .compactMap { URLComponents(string: $0)?.host?.lowercased() }
      .first { $0.hasSuffix(".ts.net") || $0.hasSuffix(".local") }
    return Self.machineName(named ?? host)
  }

  /// A host name's first label ("basebook" of basebook.tail1234.ts.net:4443),
  /// or the whole address for an IP.
  static func machineName(_ host: String) -> String {
    let address = host.split(separator: ":", maxSplits: 1).first.map(String.init) ?? host
    let labels = address.split(separator: ".")
    guard labels.count > 1, let first = labels.first,
          !address.allSatisfy({ $0.isNumber || $0 == "." })
    else { return host }
    return String(first)
  }

  /// Adds this server's custom headers, then its credentials: the password,
  /// when there is one, always supplies `Authorization`.
  func authorize(_ request: inout URLRequest) {
    for header in headers where header.hasValidName && header.hasValidValue {
      request.setValue(header.value, forHTTPHeaderField: header.name)
    }
    if let basicAuthorization {
      request.setValue(basicAuthorization, forHTTPHeaderField: "Authorization")
    }
  }

  /// Whether `url` shares scheme, host, and effective port with any of this
  /// server's candidate addresses.
  func matchesOrigin(of url: URL) -> Bool {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let target = HTTPOrigin(components: components)
    else { return false }
    return candidateURLs.contains { candidate in
      guard let candidateComponents = URLComponents(string: candidate.trimmingCharacters(in: .whitespacesAndNewlines))
      else { return false }
      return HTTPOrigin(components: candidateComponents) == target
    }
  }

  private struct HTTPOrigin: Equatable {
    var scheme: String
    var host: String
    var zone: String?
    var port: Int

    init?(components: URLComponents) {
      guard let scheme = components.scheme?.lowercased(),
            ["http", "https"].contains(scheme),
            let rawHost = components.host,
            let address = HostAddress(host: rawHost)
      else { return nil }
      let trimmedHost = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
      let zone: String?
      if address.hasZone {
        guard let percent = trimmedHost.firstIndex(of: "%") else { return nil }
        let suffix = String(trimmedHost[trimmedHost.index(after: percent)...])
        guard !suffix.isEmpty else { return nil }
        zone = suffix
      } else {
        zone = nil
      }
      self.scheme = scheme
      self.host = address.host
      self.zone = zone
      self.port = components.port ?? (scheme == "https" ? 443 : 80)
    }
  }

  /// A re-paired server keeps the name and headers its saved entry had, since
  /// a pairing code carries neither.
  func keepingLocalSettings(of saved: [OpenCodeServer]) -> Self {
    guard let old = saved.first(where: supersedes) else { return self }
    var server = self
    // A name the user gave wins over the one the computer reports.
    server.name = old.name ?? server.name
    if server.headers.isEmpty { server.headers = old.headers }
    return server
  }

  /// No saved entry is this server or shares one of its addresses: pairing
  /// it adds a computer rather than re-pairing one.
  func isNewComputer(among saved: [OpenCodeServer]) -> Bool {
    let addresses = Set(candidateURLs)
    return !saved.contains { supersedes($0) || !addresses.isDisjoint(with: $0.candidateURLs) }
  }

  var isSecure: Bool { url.lowercased().hasPrefix("https") }

  /// Paired via a V2 `opencode pair` link: the password is a signed session
  /// token (`<expiry>.<signature>`), not something the user typed.
  var usesPairingToken: Bool {
    password.range(of: #"^[0-9]{10,}\.[A-Za-z0-9_-]{20,}$"#, options: .regularExpression) != nil
  }

  /// `path` on this server, replacing any query or fragment in the saved
  /// address. Nil unless the trimmed address is HTTP(S) with a host.
  func endpoint(path: String, query: [URLQueryItem] = []) -> URL? {
    guard var components = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
          ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
          components.host?.isEmpty == false
    else { return nil }
    components.path = path
    components.queryItems = query.isEmpty ? nil : query
    components.fragment = nil
    return components.url
  }

  /// The `Authorization` header value, or nil when no password is set.
  var basicAuthorization: String? {
    guard !password.isEmpty else { return nil }
    return "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
  }

  /// The request for an image a transcript references: an HTTP(S) URL as is,
  /// or a project file (`file://`, `sandbox:`, absolute under `directory`, or
  /// relative) through this server's authenticated file reader.
  func imageRequest(for source: String, in directory: String?) -> URLRequest? {
    if let url = URL(string: source), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
      return URLRequest(url: url)
    }
    guard let directory else { return nil }
    let path: String
    if source.hasPrefix("file://"), let url = URL(string: source) { path = url.path }
    else if source.hasPrefix("sandbox:") { path = String(source.dropFirst("sandbox:".count)) }
    else { path = source }
    let relativePath: String
    if path.hasPrefix(directory + "/") { relativePath = String(path.dropFirst(directory.count + 1)) }
    else if path.hasPrefix("/") { return nil }
    else { relativePath = path }
    // Only the open session's own directory is read, so this boots no extra locations.
    return fileReadRequest(location: directory, relativePath: relativePath)
  }

  /// `GET /api/fs/read/<relative>?location[directory]=<location>`, authenticated.
  /// V2 scopes reads with `location[directory]` and ignores a bare `directory`.
  func fileReadRequest(location: String, relativePath: String) -> URLRequest? {
    guard let url = endpoint(path: "/api/fs/read/" + relativePath, query: [URLQueryItem(name: "location[directory]", value: location)])
    else { return nil }
    var request = URLRequest(url: url)
    authorize(&request)
    return request
  }

  /// A server only reachable from the machine running it — the phone can never
  /// connect, so this is worth diagnosing before wasting a probe on it.
  static func isLoopback(_ url: String) -> Bool {
    HostAddress(url: url)?.isLoopback ?? false
  }

  /// Prefer addresses that remain reachable away from the server's local network.
  static func reachabilityRank(_ url: String) -> Int {
    guard let components = URLComponents(string: url),
          components.host?.isEmpty == false
    else { return 8 }

    let scope = switch ConnectionRoute(url: url) {
    case .internet: 0
    case .tailscale: 1
    case .localNetwork: 2
    case .loopback: 3
    }

    return scope * 2 + (components.scheme?.lowercased() == "https" ? 0 : 1)
  }
}

/// How the phone reaches the server, from the address in use.
nonisolated enum ConnectionRoute: String, Equatable, Sendable {
  case tailscale = "Tailscale"
  case localNetwork = "Local Network"
  case loopback = "Loopback"
  case internet = "Internet"

  init(url: String) {
    self = HostAddress(url: url)?.route ?? .internet
  }
}

/// A URL's host, classified once: an IPv4 or IPv6 literal (parsed, never
/// guessed from its spelling, so `fd.example.com` is a name) or a name.
/// The one place routes, loopback and reverse lookups read an address from.
nonisolated struct HostAddress: Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    case ipv4([UInt8])
    case ipv6([UInt8])
    case name
  }

  /// Lowercased, without IPv6 brackets or zone (`fe80::1%en0` → `fe80::1`).
  let host: String
  let kind: Kind
  /// An IPv6 literal scoped to an interface (`%en0`).
  let hasZone: Bool

  init?(url: String) {
    guard let host = URLComponents(string: url)?.host else { return nil }
    self.init(host: host)
  }

  init?(host raw: String) {
    var host = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    guard !host.isEmpty else { return nil }
    var zoned = false
    if host.contains(":"), let percent = host.firstIndex(of: "%") {
      host = String(host[..<percent])
      zoned = true
    }
    self.host = host
    hasZone = zoned
    if let bytes = Self.parse(host, family: AF_INET, count: 4) {
      kind = .ipv4(bytes)
    } else if let bytes = Self.parse(host, family: AF_INET6, count: 16) {
      // An IPv4-mapped address (::ffff:0:0/96) is its IPv4 address.
      let mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
      kind = mapped ? .ipv4(Array(bytes[12..<16])) : .ipv6(bytes)
    } else {
      kind = .name
    }
  }

  var isIP: Bool { kind != .name }

  var isLoopback: Bool {
    switch kind {
    case let .ipv4(b): b[0] == 127  // 127.0.0.0/8
    case let .ipv6(b): b == [UInt8](repeating: 0, count: 15) + [1]
    case .name: host == "localhost"
    }
  }

  var route: ConnectionRoute {
    if isLoopback { return .loopback }
    switch kind {
    case let .ipv4(b):
      if b[0] == 100, (64...127).contains(b[1]) { return .tailscale }  // Tailscale's CGNAT range
      let isPrivate = b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1]))
        || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
      return isPrivate ? .localNetwork : .internet
    case let .ipv6(b):
      if b[0...5] == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] { return .tailscale }  // fd7a:115c:a1e0::/48
      let uniqueLocal = b[0] & 0xfe == 0xfc  // fc00::/7
      let linkLocal = b[0] == 0xfe && b[1] & 0xc0 == 0x80  // fe80::/10
      return uniqueLocal || linkLocal ? .localNetwork : .internet
    case .name:
      if host.hasSuffix(".ts.net") { return .tailscale }
      return host.hasSuffix(".local") ? .localNetwork : .internet
    }
  }

  private static func parse(_ host: String, family: Int32, count: Int) -> [UInt8]? {
    var bytes = [UInt8](repeating: 0, count: 16)
    let parsed = bytes.withUnsafeMutableBytes { inet_pton(family, host, $0.baseAddress) == 1 }
    return parsed ? Array(bytes.prefix(count)) : nil
  }
}
