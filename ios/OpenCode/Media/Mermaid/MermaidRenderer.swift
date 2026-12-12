import UIKit
import WebKit

/// A Mermaid diagram drawn once per source and theme: vector PDF from the
/// web view, at its natural size in points (padding included).
struct MermaidDiagram: Sendable {
  let pdf: Data
  let size: CGSize
}

nonisolated enum MermaidRenderError: Error, Equatable {
  /// Mermaid rejected the source (a syntax error): the same every time, so
  /// it's the only failure that's cached.
  case invalidDiagram
  /// The page went away mid-render (a timeout, or the web content process
  /// ending under memory pressure or in the background): worth a retry.
  case interrupted
  case unavailable, invalidResult, imageFailed
}

/// Renders Mermaid from Pele's SVG (`MermaidLayout`, off the main actor),
/// capturing a vector PDF in one shared offscreen `WKWebView`, rasterised at
/// whatever size a view asks for. The page is offline (a strict Content
/// Security Policy, no navigation) and has no script message handlers:
/// nothing in it can reach the app. The web view goes `idleTimeout` after
/// the last render, and on a memory warning with the rasters.
@MainActor
final class MermaidRenderer: NSObject, WKNavigationDelegate {
  static let shared = MermaidRenderer()

  /// How long the web view outlives the last render.
  var idleTimeout: Duration = .seconds(30)

  /// Diagrams by source and theme. Small: PDFs of a few kilobytes.
  private var diagrams: [MermaidCacheKey: Result<MermaidDiagram, Error>] = [:]
  private var diagramOrder: [MermaidCacheKey] = []
  private var running: [MermaidCacheKey: Task<MermaidDiagram, Error>] = [:]
  /// The last render queued: each waits for the one before it.
  private var tail: Task<Void, Never>?
  private let images: NSCache<NSString, UIImage> = {
    let cache = NSCache<NSString, UIImage>()
    cache.totalCostLimit = 64 * 1024 * 1024
    return cache
  }()

  private var webView: WKWebView?
  private var pageLoad: Task<Void, Error>?
  private var loadContinuation: CheckedContinuation<Void, Error>?
  private var idle: Task<Void, Never>?
  /// Renders queued or under way.
  private var pending = 0

  /// Whether the offscreen web view (and its web content process) is up.
  var hasWebView: Bool { webView != nil }

  override init() {
    super.init()
    // The center keeps the observer; the renderer lives as long as the app.
    _ = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.purge() }
    }
  }

  /// Rasters and the JS heap go; drawn PDFs (a few kilobytes each) and laid
  /// out sizes stay, so cards keep their height and redraw from the PDF.
  func purge() {
    images.removeAllObjects()
    MermaidLayout.purge()
    if pending == 0 { reset() }
  }

  // MARK: Cache

  func cachedDiagram(source: String, theme: MermaidTheme) -> MermaidDiagram? {
    try? diagrams[MermaidCacheKey(source: source, theme: theme)]?.get()
  }

  /// Natural size in points (including 16 pt card padding), so a diagram
  /// card lays out at its final aspect height on the first frame without a
  /// 180 pt placeholder jump. A lookup: the Markdown parse laid the source
  /// out off the main actor (`MermaidLayout.warm`); nil until then.
  func naturalSize(source: String, theme: MermaidTheme) -> CGSize? {
    if let diagram = cachedDiagram(source: source, theme: theme) { return diagram.size }
    return try? MermaidLayout.cached(source)?.get().size
  }

  /// Only a diagram Pele rejected; an interrupted render is tried again.
  func cachedFailure(source: String, theme: MermaidTheme) -> Bool {
    if case .failure = diagrams[MermaidCacheKey(source: source, theme: theme)] { return true }
    if case .failure(.invalidDiagram) = MermaidLayout.cached(source) { return true }
    return false
  }

  func cachedImage(_ key: MermaidCacheKey) -> UIImage? {
    images.object(forKey: key.string as NSString)
  }

  /// The diagram drawn `size` points big (its natural aspect), cached by
  /// source, theme, and width.
  func image(source: String, theme: MermaidTheme, size: CGSize, scale: CGFloat) async throws -> UIImage {
    let key = MermaidCacheKey(source: source, theme: theme, width: size.width)
    if let cached = cachedImage(key) { return cached }
    let diagram = try await diagram(source: source, theme: theme)
    let image = try await rasterized(diagram, theme: theme, size: size, scale: scale)
    images.setObject(image, forKey: key.string as NSString, cost: Int(size.width * size.height * scale * scale * 4))
    return image
  }

  /// Sharp when zoomed: as many pixels as the viewer can use, within a
  /// 4096-pixel side and 16 megapixels.
  func viewerImage(source: String, theme: MermaidTheme, scale: CGFloat, screen: CGSize) async throws -> UIImage {
    let diagram = try await diagram(source: source, theme: theme)
    let natural = diagram.size
    let longest = max(natural.width, natural.height) * scale
    let wanted = max(longest * 3, max(screen.width, screen.height) * scale * 2)
    var factor = min(wanted, 4096) / longest
    let area = natural.width * natural.height * scale * scale * factor * factor
    if area > 16_000_000 { factor *= (16_000_000 / area).squareRoot() }
    let size = CGSize(width: (natural.width * factor).rounded(), height: (natural.height * factor).rounded())
    return try await rasterized(diagram, theme: theme, size: size, scale: scale)
  }

  private func rasterized(_ diagram: MermaidDiagram, theme: MermaidTheme, size: CGSize, scale: CGFloat) async throws -> UIImage {
    let background = Self.background(theme)
    let image = await Task.detached(priority: .userInitiated) {
      Self.rasterize(pdf: diagram.pdf, size: size, scale: scale, background: background)
    }.value
    guard let image else { throw MermaidRenderError.imageFailed }
    return image
  }

  // MARK: Rendering

  func diagram(source: String, theme: MermaidTheme) async throws -> MermaidDiagram {
    let key = MermaidCacheKey(source: source, theme: theme)
    if let done = diagrams[key] { return try done.get() }
    if let task = running[key] { return try await task.value }
    let previous = tail
    pending += 1
    idle?.cancel()
    let task = Task { () async throws -> MermaidDiagram in
      await previous?.value
      return try await self.render(source: source, theme: theme)
    }
    tail = Task { _ = try? await task.value }
    running[key] = task
    let result = await task.result
    running[key] = nil
    pending -= 1
    if pending == 0 { scheduleIdle() }
    if Self.caches(result) { remember(result, for: key) }
    return try result.get()
  }

  /// A drawn diagram, or one Mermaid rejected. Interruptions, timeouts and
  /// a page that wouldn't load are tried again on the next appearance.
  nonisolated static func caches(_ result: Result<MermaidDiagram, Error>) -> Bool {
    switch result {
    case .success: true
    case let .failure(error): (error as? MermaidRenderError) == .invalidDiagram
    }
  }

  private func remember(_ result: Result<MermaidDiagram, Error>, for key: MermaidCacheKey) {
    if diagrams[key] == nil { diagramOrder.append(key) }
    diagrams[key] = result
    while diagramOrder.count > 64 {
      diagrams[diagramOrder.removeFirst()] = nil
    }
  }

  /// The web view goes once nothing has rendered for `idleTimeout`.
  private func scheduleIdle() {
    idle?.cancel()
    idle = Task { [weak self] in
      try? await Task.sleep(for: self?.idleTimeout ?? .zero)
      guard !Task.isCancelled, let self, self.pending == 0 else { return }
      self.reset()
    }
  }

  private func render(source: String, theme: MermaidTheme) async throws -> MermaidDiagram {
    let preparedDiagram = try await MermaidLayout.layout(source).get()
    let webView = try await readyWebView()
    let background = Self.cssColor(Self.background(theme))
    // A render stuck in the page takes the page with it, which fails the
    // call below rather than leaving the queue waiting.
    let timeout = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(15))
      guard !Task.isCancelled, let self, self.webView === webView else { return }
      webView.stopLoading()
      self.reset()
    }
    defer { timeout.cancel() }
    let result: Any?
    do {
      result = try await webView.callAsyncJavaScript(
        "return await window.renderPeleSvg(svg, theme, background)",
        arguments: ["svg": preparedDiagram.svg, "theme": theme == .dark ? "dark" : "light", "background": background],
        in: nil, contentWorld: .page
      )
    } catch {
      guard self.webView === webView, (error as? WKError)?.code == .javaScriptExceptionOccurred else {
        throw MermaidRenderError.interrupted
      }
      await tidy(webView)
      throw MermaidRenderError.invalidDiagram
    }
    guard self.webView === webView else { throw MermaidRenderError.interrupted }
    guard let values = result as? [String: Any],
          let width = (values["width"] as? NSNumber)?.doubleValue,
          let height = (values["height"] as? NSNumber)?.doubleValue,
          width > 0, height > 0
    else {
      await tidy(webView)
      throw MermaidRenderError.invalidResult
    }
    let measured = preparedDiagram.size
    // The capture covers the diagram, so the view must too.
    webView.frame.size = CGSize(width: max(measured.width, Self.restingSize), height: max(measured.height, Self.restingSize))
    _ = try? await webView.evaluateJavaScript("0")
    let configuration = WKPDFConfiguration()
    configuration.rect = CGRect(origin: .zero, size: measured)
    let pdf: Data
    do {
      pdf = try await webView.pdf(configuration: configuration)
    } catch {
      await tidy(webView)
      throw self.webView === webView ? error : MermaidRenderError.interrupted
    }
    await tidy(webView)
    return MermaidDiagram(pdf: pdf, size: measured)
  }

  private static let restingSize: CGFloat = 320

  /// Empties the page and shrinks the view between diagrams, so neither the
  /// last diagram's DOM nor a large backing store outlives its render.
  private func tidy(_ webView: WKWebView) async {
    guard self.webView === webView else { return }
    _ = try? await webView.evaluateJavaScript("document.getElementById('diagram').innerHTML = ''")
    webView.frame.size = CGSize(width: Self.restingSize, height: Self.restingSize)
  }

  private func readyWebView() async throws -> WKWebView {
    if let webView, let pageLoad {
      try await pageLoad.value
      return webView
    }
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.dataDetectorTypes = []
    configuration.suppressesIncrementalRendering = true
    configuration.userContentController.addUserScript(WKUserScript(source: Self.renderScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    let webView = WKWebView(frame: CGRect(x: -20_000, y: 0, width: Self.restingSize, height: Self.restingSize), configuration: configuration)
    webView.navigationDelegate = self
    webView.isUserInteractionEnabled = false
    webView.accessibilityElementsHidden = true
    webView.isInspectable = false
    // In a window but off screen: a web view in no window can have its web
    // content process suspended mid-render.
    if let window = Self.hostWindow() {
      window.insertSubview(webView, at: 0)
    }
    self.webView = webView
    let load = Task { @MainActor in
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        self.loadContinuation = continuation
        webView.loadHTMLString(Self.page, baseURL: nil)
      }
    }
    pageLoad = load
    do {
      try await load.value
    } catch {
      reset()
      throw error
    }
    return webView
  }

  private func reset() {
    webView?.navigationDelegate = nil
    webView?.removeFromSuperview()
    webView = nil
    pageLoad = nil
    loadContinuation?.resume(throwing: MermaidRenderError.unavailable)
    loadContinuation = nil
  }

  private static func hostWindow() -> UIWindow? {
    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap(\.windows)
    return ActiveScene.window(windows.first(where: \.isKeyWindow) ?? windows.first)
  }

  // MARK: WKNavigationDelegate

  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
    // Only the page itself, which is loaded from a string.
    navigationAction.request.url?.absoluteString == "about:blank" ? .allow : .cancel
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    finishLoad()
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    finishLoad(throwing: error)
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    finishLoad(throwing: error)
  }

  private func finishLoad(throwing error: Error? = nil) {
    if let error { loadContinuation?.resume(throwing: error) } else { loadContinuation?.resume() }
    loadContinuation = nil
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    reset()
  }

  // MARK: Drawing

  /// The card's colour, drawn into the image so the image is the card.
  static func background(_ theme: MermaidTheme) -> UIColor {
    UIColor.secondarySystemBackground.resolvedColor(with: UITraitCollection(userInterfaceStyle: theme == .dark ? .dark : .light))
  }

  private static func cssColor(_ color: UIColor) -> String {
    var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
    color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
    return String(format: "#%02x%02x%02x", Int(red * 255), Int(green * 255), Int(blue * 255))
  }

  nonisolated static func rasterize(pdf: Data, size: CGSize, scale: CGFloat, background: UIColor) -> UIImage? {
    guard size.width >= 1, size.height >= 1,
          let provider = CGDataProvider(data: pdf as CFData),
          let document = CGPDFDocument(provider),
          let page = document.page(at: 1)
    else { return nil }
    let box = page.getBoxRect(.mediaBox)
    guard box.width > 0, box.height > 0 else { return nil }
    let format = UIGraphicsImageRendererFormat()
    format.scale = scale
    format.opaque = true
    return UIGraphicsImageRenderer(size: size, format: format).image { context in
      background.setFill()
      context.fill(CGRect(origin: .zero, size: size))
      let cg = context.cgContext
      cg.translateBy(x: 0, y: size.height)
      cg.scaleBy(x: size.width / box.width, y: -size.height / box.height)
      cg.translateBy(x: -box.minX, y: -box.minY)
      cg.drawPDFPage(page)
    }
  }

  // MARK: Scripts & Page

  private static let page = """
    <!doctype html>
    <html><head><meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval'; style-src 'unsafe-inline'; img-src data:; font-src data:">
    <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
    <style>
      html, body { margin: 0; padding: 0; }
      #diagram {
        display: inline-block;
        padding: 16px;
        line-height: 0;
        --pele-font: -apple-system, "SF Pro Text", "Helvetica Neue", sans-serif;
        --pele-font-mono: "SF Mono", Menlo, monospace;
        --pele-radius: 6px;
      }
      #diagram[data-theme="light"] {
        --pele-bg: #f2f2f7;
        --pele-fg: #1c1c1e;
        --pele-muted: #636366;
        --pele-line: #636366;
        --pele-surface: #ffffff;
        --pele-surface-alt: #e5e5ea;
        --pele-border: #c7c7cc;
        --pele-accent: #007aff;
        --pele-critical: #ff3b30;
        --pele-error: #ff3b30;
      }
      #diagram[data-theme="dark"] {
        --pele-bg: #1c1c1e;
        --pele-fg: #f2f2f7;
        --pele-muted: #98989d;
        --pele-line: #8e8e93;
        --pele-surface: #2c2c2e;
        --pele-surface-alt: #242426;
        --pele-border: #48484a;
        --pele-accent: #0a84ff;
        --pele-critical: #ff453a;
        --pele-error: #ff453a;
      }
      #diagram > svg { display: block; }
    </style>
    </head><body><div id="diagram"></div></body></html>
    """

  /// Draws one diagram into the page at its natural size, at most 4000
  /// points a side, and returns that size.
  private static let renderScript = """
    (() => {
      window.renderPeleSvg = async (svg, theme, background) => {
        const host = document.getElementById('diagram');
        host.dataset.theme = theme === 'dark' ? 'dark' : 'light';
        host.style.setProperty('--pele-bg', background);
        document.documentElement.style.background = background;
        document.body.style.background = background;
        host.innerHTML = svg;
        const element = host.querySelector('svg');
        if (!element) throw new Error('No diagram');
        const box = element.viewBox && element.viewBox.baseVal;
        if (box && box.width > 0 && box.height > 0) {
          const fit = Math.min(1, 4000 / box.width, 4000 / box.height);
          element.setAttribute('width', box.width * fit);
          element.setAttribute('height', box.height * fit);
        }
        element.style.maxWidth = 'none';
        const rect = host.getBoundingClientRect();
        return { width: rect.width, height: rect.height };
      };
    })();
    """
}
