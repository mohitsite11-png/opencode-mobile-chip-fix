import Foundation

/// Where a link tapped in a reply goes.
nonisolated enum BrowserLinkRoute: Equatable, Sendable {
  /// A file the agent named: the file viewer.
  case file(AgentFileReference)
  /// A public web page, with the in-app browser on.
  case inAppBrowser(URL)
  /// Everything else, as before: Safari or the app that owns the link.
  case system
}

/// Which links the in-app browser takes: public `http(s)` pages only. Local
/// and private-network hosts, links with credentials, and signed links (whose
/// query is a bearer secret) keep opening the way they always have, so the
/// browser, and the page context it sends, never touch them.
nonisolated enum BrowserLinkPolicy {
  static func route(_ url: URL, inAppBrowser: Bool) -> BrowserLinkRoute {
    if let file = AgentFileReference(linkURL: url) { return .file(file) }
#if APP_STORE
    // The App Store build has no in-app browser: links open in Safari or their app.
    return .system
#else
    guard inAppBrowser, isPublicWebPage(url) else { return .system }
    return .inAppBrowser(url)
#endif
  }

  /// Loopback pages the session lab serves count as public in DEBUG lab runs.
  static var allowsLoopbackForLab: Bool {
#if DEBUG
    ProcessInfo.processInfo.environment["OPENCODE_LAB_BROWSER_LOOPBACK"] == "1"
#else
    false
#endif
  }

  /// Public pages under the same host and credential rules as link previews
  /// (`LinkPreviewPolicy`: no IP literals, single-label, local, or tailnet
  /// hosts, trailing dots folded, no credentials or signed queries). Unlike a
  /// preview, any port may load.
  static func isPublicWebPage(_ url: URL, allowsLoopback: Bool = allowsLoopbackForLab) -> Bool {
    LinkPreviewPolicy.isPublicWebURL(url, allowsCustomPort: true, allowsLoopback: allowsLoopback)
  }

  /// Apple's store and over-the-air install links (every `itms…` scheme).
  /// The app never opens one: App Review rejects an app that can install
  /// another app (guideline 2.5.2).
  static func isInstallLink(_ url: URL) -> Bool {
    url.scheme?.lowercased().hasPrefix("itms") == true
  }

  static func isLoopback(_ host: String) -> Bool {
    ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.trimmingCharacters(in: CharacterSet(charactersIn: ".")))
  }

  static func displayHost(of url: URL) -> String? {
    guard let host = url.host(percentEncoded: false), !host.isEmpty else { return nil }
    return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
  }
}

/// What the page's own navigations may do: public pages load, and nothing
/// else ever loads in the browser, in the page or in its frames. A link the
/// reader taps to a private host or another app goes to the system; one a
/// script or a redirect follows is cancelled.
nonisolated enum BrowserNavigationPolicy {
  enum Decision: Equatable, Sendable {
    case allow
    case cancel
    case openInSystem(URL)
    case pair(URL)
  }

  static func decide(
    _ url: URL?,
    isMainFrame: Bool,
    isUserTap: Bool,
    allowsLoopback: Bool = BrowserLinkPolicy.allowsLoopbackForLab
  ) -> Decision {
    guard let url, let scheme = url.scheme?.lowercased(), !BrowserLinkPolicy.isInstallLink(url) else { return .cancel }
    if OpenCodePairingLink.shouldHandleOpenURL(url) {
      return isMainFrame && isUserTap ? .pair(url) : .cancel
    }
    switch scheme {
    case "about":
      return !isMainFrame || ["about:blank", "about:srcdoc"].contains(url.absoluteString) ? .allow : .cancel
    case "data", "blob":
      return isMainFrame ? .cancel : .allow
    case "http", "https":
      if BrowserLinkPolicy.isPublicWebPage(url, allowsLoopback: allowsLoopback) { return .allow }
      fallthrough
    default:
      return isMainFrame && isUserTap ? .openInSystem(url) : .cancel
    }
  }

  /// A response the page can't show, or a download, belongs to the system.
  static func handsToSystem(canShow: Bool, disposition: String?) -> Bool {
    !canShow || disposition?.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("attachment") == true
  }
}
