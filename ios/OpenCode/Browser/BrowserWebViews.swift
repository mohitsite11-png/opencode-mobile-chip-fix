import Dependencies
import Foundation
import UIKit
import WebKit

/// The in-app browser's web views, for reducers: read the open page at send,
/// navigate, and discard a page's web content.
nonisolated struct PageReaderClient: Sendable {
  /// The page's URL, title, selection, visible text, and scroll position,
  /// read now. A page that was discarded (or failed to answer) still gives
  /// its URL and title.
  var read: @Sendable (PageShareRequest) async -> OpenCodePageContext
  var goBack: @Sendable (UUID) async -> Void
  var goForward: @Sendable (UUID) async -> Void
  var scrollToTop: @Sendable (UUID) async -> Void
  /// Opens `url` outside the in-app browser in the originating window's scene.
  var openExternal: @Sendable (URL, _ sceneID: String?) async -> Void
  /// Forgets the page entirely.
  var discard: @Sendable (UUID) async -> Void
}

nonisolated extension PageReaderClient: DependencyKey {
  static let liveValue = PageReaderClient(
    read: { request in await BrowserWebViews.shared.read(request) },
    goBack: { id in await BrowserWebViews.shared.goBack(id) },
    goForward: { id in await BrowserWebViews.shared.goForward(id) },
    scrollToTop: { id in await BrowserWebViews.shared.scrollToTop(id) },
    openExternal: { url, sceneID in _ = await ActiveScene.open(url, sceneID: sceneID) },
    discard: { id in await BrowserWebViews.shared.discard(id) }
  )

  static let testValue = PageReaderClient(
    read: { OpenCodePageContext(url: $0.url, title: $0.title) },
    goBack: { _ in },
    goForward: { _ in },
    scrollToTop: { _ in },
    openExternal: { _, _ in reportIssue("PageReaderClient.openExternal is unimplemented") },
    discard: { _ in }
  )
}

nonisolated extension DependencyValues {
  var pageReader: PageReaderClient {
    get { self[PageReaderClient.self] }
    set { self[PageReaderClient.self] = newValue }
  }
}

/// Owns each browser visit's `WKWebView`, so the page (and its scroll
/// position) outlives the SwiftUI view that shows it, which the session's
/// page stack may rebuild.
///
/// Privacy: every page shares one non-persistent data store for the app's
/// run. Cookies and logins last until the app quits and never touch Safari's
/// or reach disk, so pages open signed out and what the agent can read is
/// public by default. Only public `http(s)` pages load (`BrowserLinkPolicy`);
/// other links go to the system. Media waits for a tap.
@MainActor
final class BrowserWebViews {
  static let shared = BrowserWebViews()

  /// The page reader's own JavaScript world: page scripts can't see or
  /// tamper with it.
  static let readerWorld = WKContentWorld.world(name: "opencode-page-reader")

  private lazy var dataStore = WKWebsiteDataStore.nonPersistent()
  private var entries: [UUID: Entry] = [:]

  private final class Entry {
    let webView: WKWebView
    let delegate: Delegate
    var observations: [NSKeyValueObservation] = []

    init(webView: WKWebView, delegate: Delegate, observations: [NSKeyValueObservation]) {
      self.webView = webView
      self.delegate = delegate
      self.observations = observations
    }
  }

  /// The page's web view, made on first use.
  func webView(for id: UUID, url: URL) -> WKWebView {
    if let existing = entries[id] { return existing.webView }
    let entry = makeEntry()
    entries[id] = entry
    entry.webView.load(URLRequest(url: url))
    return entry.webView
  }

  /// Where the page's title, address, and loading state go while a view
  /// shows it. Nil detaches.
  func setEventHandler(_ id: UUID, _ handler: ((BrowserFeature.Action) -> Void)?) {
    entries[id]?.delegate.onEvent = handler
  }

  /// Remembers the scene hosting `id`'s web view so delayed navigation
  /// responses open beside the window that started them.
  func noteScene(_ id: UUID, sceneID: String?) {
    if let sceneID { entries[id]?.delegate.sceneID = sceneID }
  }

#if DEBUG
  /// Pages held now: zero once every session has let go.
  var entryCount: Int { entries.count }
  func hasEventHandler(_ id: UUID) -> Bool { entries[id]?.delegate.onEvent != nil }
#endif

  /// Off screen, nothing plays.
  func pauseMedia(_ id: UUID) {
    entries[id]?.webView.pauseAllMediaPlayback(completionHandler: nil)
  }

  func goBack(_ id: UUID) { entries[id]?.webView.goBack() }
  func goForward(_ id: UUID) { entries[id]?.webView.goForward() }
  func scrollToTop(_ id: UUID) {
    guard let scrollView = entries[id]?.webView.scrollView else { return }
    scrollView.setContentOffset(CGPoint(x: 0, y: -scrollView.adjustedContentInset.top), animated: true)
  }

  func discard(_ id: UUID) {
    guard let entry = entries.removeValue(forKey: id) else { return }
    tearDown(entry)
  }

  func read(_ request: PageShareRequest) async -> OpenCodePageContext {
    var context = OpenCodePageContext(url: request.url, title: request.title)
    guard let webView = entries[request.pageID]?.webView else { return context }
    if let result = try? await webView.callAsyncJavaScript(
      Self.readerScript,
      arguments: ["limit": OpenCodePageContext.visibleTextLimit],
      contentWorld: Self.readerWorld
    ) as? [String: Any] {
      if let href = result["url"] as? String, let url = URL(string: href), BrowserLinkPolicy.isPublicWebPage(url) { context.url = url }
      if let title = (result["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty { context.title = title }
      context.visibleText = result["visible"] as? String
      context.selection = (result["selection"] as? String)?.nonEmpty
      context.scroll = (result["scroll"] as? NSNumber)?.doubleValue
    }
    return context.bounded
  }

  // MARK: Web view

  private func makeEntry() -> Entry {
    let delegate = Delegate()
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = dataStore
    configuration.allowsInlineMediaPlayback = true
    configuration.mediaTypesRequiringUserActionForPlayback = .all
    configuration.defaultWebpagePreferences.preferredContentMode = .mobile
    let webView = WKWebView(frame: .zero, configuration: configuration)
    webView.navigationDelegate = delegate
    webView.uiDelegate = delegate
    // The back swipe is `BrowserPageContainer`'s: one gesture with the stack's rules.
    webView.allowsBackForwardNavigationGestures = false
    webView.allowsLinkPreview = true
    webView.scrollView.contentInsetAdjustmentBehavior = .never
    webView.accessibilityIdentifier = "browser-page"
#if DEBUG
    webView.isInspectable = true
#endif
    let observations = [
      webView.observe(\.title, options: [.new]) { [weak delegate] view, _ in
        MainActor.assumeIsolated { delegate?.onEvent?(.titleChanged(view.title ?? "")) }
      },
      webView.observe(\.url, options: [.new]) { [weak delegate] view, _ in
        MainActor.assumeIsolated {
          guard let url = view.url else { return }
          delegate?.onEvent?(.navigated(url: url, title: view.title ?? ""))
        }
      },
      webView.observe(\.canGoBack, options: [.new]) { [weak delegate] view, _ in
        MainActor.assumeIsolated { delegate?.onEvent?(.canGoBackChanged(view.canGoBack)) }
      },
      webView.observe(\.canGoForward, options: [.new]) { [weak delegate] view, _ in
        MainActor.assumeIsolated { delegate?.onEvent?(.canGoForwardChanged(view.canGoForward)) }
      },
      webView.observe(\.isLoading, options: [.new]) { [weak delegate] view, _ in
        MainActor.assumeIsolated { delegate?.onEvent?(.loadingChanged(view.isLoading)) }
      },
    ]
    return Entry(webView: webView, delegate: delegate, observations: observations)
  }

  private func tearDown(_ entry: Entry) {
    entry.observations = []
    entry.delegate.onEvent = nil
    let webView = entry.webView
    webView.pauseAllMediaPlayback(completionHandler: nil)
    webView.closeAllMediaPresentations(completionHandler: nil)
    webView.stopLoading()
    webView.navigationDelegate = nil
    webView.uiDelegate = nil
    // A page sliding off the stack keeps drawing until its view goes
    // (`BrowserWebViewHost.dismantleUIView` removes it then).
    if webView.window == nil { webView.removeFromSuperview() }
  }

  private final class Delegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    var onEvent: ((BrowserFeature.Action) -> Void)?
    var sceneID: String?

    private func currentSceneID(for webView: WKWebView?) -> String? {
      if let id = webView?.window?.windowScene?.session.persistentIdentifier {
        sceneID = id
        return id
      }
      return sceneID
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
      let originSceneID = currentSceneID(for: webView)
      let decision = BrowserNavigationPolicy.decide(
        action.request.url,
        isMainFrame: action.targetFrame?.isMainFrame ?? true,
        isUserTap: action.navigationType == .linkActivated
      )
      switch decision {
      case .allow: return .allow
      case .cancel: return .cancel
      case let .pair(url):
        onEvent?(.pairingLinkTapped(url))
        return .cancel
      case let .openInSystem(url):
        // A private host, a signed link, or another app's link the reader tapped.
        onEvent?(.externalURLRequested(url, sceneID: originSceneID))
        return .cancel
      }
    }

    /// Downloads and anything the page can't show go to the system.
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
      let originSceneID = currentSceneID(for: webView)
      let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
      guard response.isForMainFrame,
            BrowserNavigationPolicy.handsToSystem(canShow: response.canShowMIMEType, disposition: disposition),
            let url = response.response.url
      else { return .allow }
      if BrowserLinkPolicy.isPublicWebPage(url) {
        onEvent?(.externalURLRequested(url, sceneID: originSceneID))
      }
      return .cancel
    }

    /// Links that ask for a new window open in this one, if they may load at all.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
      if action.targetFrame == nil, let url = action.request.url, BrowserLinkPolicy.isPublicWebPage(url) {
        webView.load(action.request)
      }
      return nil
    }

    func webView(
      _ webView: WKWebView,
      contextMenuConfigurationFor elementInfo: WKContextMenuElementInfo
    ) async -> UIContextMenuConfiguration? {
      LinkMenuConfiguration.pairing(for: elementInfo.linkURL, from: webView) { [weak self] action, shareURL in
        self?.onEvent?(.linkMenu(action, shareURL))
      }
    }

    func webView(
      _ webView: WKWebView,
      contextMenuForElement elementInfo: WKContextMenuElementInfo,
      willCommitWithAnimator animator: any UIContextMenuInteractionCommitAnimating
    ) {
      guard let url = elementInfo.linkURL else { return }
      let originSceneID = currentSceneID(for: webView)
      animator.addCompletion { [weak self, weak webView] in
        switch BrowserNavigationPolicy.decide(url, isMainFrame: true, isUserTap: true) {
        case .allow:
          webView?.load(URLRequest(url: url))
        case .cancel:
          break
        case let .pair(target):
          self?.onEvent?(.pairingLinkTapped(target))
        case let .openInSystem(target):
          self?.onEvent?(.externalURLRequested(target, sceneID: self?.currentSceneID(for: webView) ?? originSceneID))
        }
      }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
      webView.reload()
    }
  }

  // MARK: Scripts

  /// Visible text (no form fields, hidden, or scripted content), the
  /// selection unless it's in a form field, and the scroll position.
  static let readerScript = """
  const skip = 'input,textarea,select,option,button,script,style,noscript,template,svg,canvas,iframe,[contenteditable=""],[contenteditable="true"],[aria-hidden="true"],[type="password"]';
  const top = 0, bottom = window.innerHeight;
  const walker = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_TEXT, {
    acceptNode(node) {
      const element = node.parentElement;
      if (!element || element.closest(skip) || !node.textContent.trim()) return NodeFilter.FILTER_REJECT;
      return NodeFilter.FILTER_ACCEPT;
    }
  });
  const range = document.createRange();
  const parts = [];
  let lastBlock = null, length = 0;
  while (walker.nextNode()) {
    const node = walker.currentNode;
    range.selectNodeContents(node);
    const rect = range.getBoundingClientRect();
    if (rect.width === 0 || rect.height === 0 || rect.bottom <= top || rect.top >= bottom) continue;
    const style = getComputedStyle(node.parentElement);
    if (style.visibility === 'hidden' || style.display === 'none' || Number(style.opacity) === 0) continue;
    const block = node.parentElement.closest('p,li,h1,h2,h3,h4,h5,h6,pre,blockquote,td,th,dd,dt,figcaption,caption,label,div,section,article,main');
    const text = node.textContent.replace(/\\s+/g, ' ').trim();
    if (parts.length) parts.push(block === lastBlock ? ' ' : '\\n');
    parts.push(text);
    lastBlock = block;
    length += text.length;
    if (length > limit * 2) break;
  }
  let selection = '';
  const picked = window.getSelection();
  if (picked && picked.rangeCount && !picked.isCollapsed) {
    const anchor = picked.anchorNode && (picked.anchorNode.nodeType === 1 ? picked.anchorNode : picked.anchorNode.parentElement);
    const active = document.activeElement;
    if (!(anchor && anchor.closest(skip)) && !(active && active.matches('input,textarea,[contenteditable]'))) selection = picked.toString();
  }
  const scrollable = Math.max(1, document.documentElement.scrollHeight - window.innerHeight);
  return { url: location.href, title: document.title, visible: parts.join(''), selection, scroll: Math.min(1, Math.max(0, window.scrollY / scrollable)) };
  """
}
