import ComposableArchitecture
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// What holding a web link in a reply offers (Markdown links, bare URLs, and
/// link cards): Open in Safari, Open in App, Copy Link, and Share…; a tap still
/// opens it as before. With the In-App Browser on, a public page also offers
/// Open in App Browser first, since a tap tries the app that claims the link
/// before the browser. VoiceOver gets the same as custom actions.
nonisolated enum LinkMenuAction: String, CaseIterable, Equatable, Sendable {
  case openInAppBrowser
  case openInSafari
  case openInApp
  case copy
  case share
  /// A session ID in a reply (`SessionLink`): VoiceOver's open action.
  case openSession
  case copySessionID

  var title: String {
    switch self {
    case .openInAppBrowser: "Open in App Browser"
    case .openInSafari: "Open in Safari"
    case .openInApp: "Open in App"
    case .copy: "Copy Link"
    case .share: "Share…"
    case .openSession: "Open Session"
    case .copySessionID: "Copy ID"
    }
  }

  var systemImage: String {
    switch self {
    case .openInAppBrowser: "globe"
    case .openInSafari: "safari"
    case .openInApp: "arrow.up.forward.app"
    case .copy: "doc.on.doc"
    case .share: "square.and.arrow.up"
    case .openSession: "arrow.up.right.square"
    case .copySessionID: "doc.on.doc"
    }
  }

  /// Only web links and valid pairing links get the menu; file links keep opening the viewer.
  static func offers(_ url: URL) -> Bool {
    if SessionLink.id(from: url) != nil { return true }
    if OpenCodePairingLink.shouldHandleOpenURL(url) {
      return OpenCodePairingLink.shareableURL(for: url) != nil
    }
    return ["http", "https"].contains(url.scheme?.lowercased() ?? "")
  }

  /// What holding `url` offers, in order.
  static func actions(for url: URL, experimental: ExperimentalFeatures) -> [LinkMenuAction] {
    if SessionLink.id(from: url) != nil { return [.copySessionID] }
    if OpenCodePairingLink.shouldHandleOpenURL(url) {
      // Never offer Open in Safari, Open in App, or Open in App Browser for a single-use pairing URL.
      return OpenCodePairingLink.shareableURL(for: url) != nil ? [.copy, .share] : []
    }
    let publicWebPage = BrowserLinkPolicy.isPublicWebPage(url)
    let appBrowser = experimental(.inAppBrowser) && publicWebPage
    return allCases.filter { action in
      switch action {
      case .openInAppBrowser: appBrowser
      case .openInApp: publicWebPage
      case .openInSafari, .copy, .share: true
      case .openSession, .copySessionID: false
      }
    }
  }
}

/// A link tap asking the system whether an app claims it: one tap, from one
/// session. Its answer opens the fallback only while it is still the latest.
nonisolated struct LinkProbe: Equatable, Sendable {
  var id: UUID
  var url: URL
  var sessionID: String?
}

/// Hands a web link to the installed app that claims it as a universal link
/// (GitHub, X, YouTube…), for Open Links in Apps. Opens nothing when no app
/// claims it, so the caller falls back to the browser.
nonisolated struct UniversalLinkClient: Sendable {
  /// Whether an app took the link.
  var open: @Sendable (URL) async -> Bool
}

nonisolated extension UniversalLinkClient: DependencyKey {
  static let liveValue = UniversalLinkClient { url in
#if DEBUG
    // Lab runs stand in for an installed app: `all` claims every link,
    // `none` none (a simulator has no third-party apps to claim one).
    switch ProcessInfo.processInfo.environment["OPENCODE_LAB_UNIVERSAL_LINKS"] {
    case "all": return true
    case "none": return false
    default: break
    }
#endif
    return await Task { @MainActor in
      await ActiveScene.open(url, options: [.universalLinksOnly: true])
    }.value
  }

  static let testValue = UniversalLinkClient { _ in
    reportIssue("UniversalLinkClient.open is unimplemented")
    return false
  }
}

nonisolated extension DependencyValues {
  var universalLinks: UniversalLinkClient {
    get { self[UniversalLinkClient.self] }
    set { self[UniversalLinkClient.self] = newValue }
  }
}

/// The system pasteboard, for reducers and views.
nonisolated struct PasteboardClient: Sendable {
  var setURL: @Sendable (URL) async -> Void
  var setString: @Sendable (String) async -> Void = { _ in }
  var string: @MainActor @Sendable () -> String? = { nil }
  var hasImages: @MainActor @Sendable () -> Bool = { false }
  /// Whether it holds an image: now, then again each time it changes or the
  /// app comes back to the front (another app may have copied one).
  var imageAvailability: @MainActor @Sendable () -> AsyncStream<Bool> = { AsyncStream { $0.finish() } }
}

nonisolated extension PasteboardClient: DependencyKey {
  static let liveValue = PasteboardClient(
    setURL: { url in
      await MainActor.run {
        UIPasteboard.general.items = [[
          UTType.url.identifier: url,
          UTType.utf8PlainText.identifier: url.absoluteString,
        ]]
      }
    },
    setString: { string in await MainActor.run { UIPasteboard.general.string = string } },
    string: {
      if let string = UIPasteboard.general.string,
         !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return string
      }
      return UIPasteboard.general.url?.absoluteString
    },
    hasImages: { UIPasteboard.general.hasImages },
    imageAvailability: {
      AsyncStream { continuation in
        continuation.yield(UIPasteboard.general.hasImages)
        let center = NotificationCenter.default
        let observers = PasteboardObservers()
        for name in [UIPasteboard.changedNotification, UIApplication.didBecomeActiveNotification] {
          observers.tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { _ = continuation.yield(UIPasteboard.general.hasImages) }
          })
        }
        continuation.onTermination = { _ in
          for token in observers.tokens { center.removeObserver(token) }
        }
      }
    }
  )
  static let testValue = PasteboardClient(
    setURL: { _ in reportIssue("PasteboardClient.setURL is unimplemented") },
    setString: { _ in },
    string: { nil },
    hasImages: { false }
  )
}

/// The notification observers behind `imageAvailability`, removed when its
/// stream ends.
private nonisolated final class PasteboardObservers: @unchecked Sendable {
  var tokens: [any NSObjectProtocol] = []
}

nonisolated extension DependencyValues {
  var pasteboard: PasteboardClient {
    get { self[PasteboardClient.self] }
    set { self[PasteboardClient.self] = newValue }
  }
}

/// How a row's links run their menu: set by the transcript row, read by the
/// text overlay and the link cards.
struct LinkMenuHandler {
  var perform: (LinkMenuAction, URL) -> Void

  /// Read as the menu opens, so it follows the Experimental switches.
  func actions(for url: URL) -> [LinkMenuAction] {
    @Dependency(\.experimentalFeatures) var experimental
    return LinkMenuAction.actions(for: url, experimental: experimental)
  }

  /// A session link also opens from VoiceOver's actions, named for its session.
  func accessibilityActions(for url: URL) -> [LinkMenuAction] {
    (SessionLink.id(from: url) != nil ? [.openSession] : []) + actions(for: url)
  }
}

extension EnvironmentValues {
  @Entry var linkMenu: LinkMenuHandler?
}

/// Presents the share sheet for a link over whatever is frontmost.
@MainActor
enum LinkShareSheet {
  /// Waits out the context menu's dismissal (a sheet presented while it's
  /// leaving never appears), trying again for up to a second.
  static func present(_ url: URL, from source: UIView? = nil, attempt: Int = 0) {
    guard let window = source?.window ?? ActiveScene.window(UIApplication.shared.connectedScenes
      .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first),
      let top = ActiveScene.presenter(in: window)
    else { return }
    if top.isBeingDismissed || top.isBeingPresented || top.transitionCoordinator != nil {
      guard attempt < 10 else { return }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { present(url, from: source, attempt: attempt + 1) }
      return
    }
    guard let shareURL = OpenCodePairingLink.shareableURL(for: url) else { return }
    let sheet = UIActivityViewController(activityItems: [shareURL], applicationActivities: nil)
    if let popover = sheet.popoverPresentationController {
      popover.sourceView = source ?? window
      popover.sourceRect = source?.bounds ?? CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 1, height: 1)
    }
    top.present(sheet, animated: true)
  }
}

// MARK: Links in text

extension View {
  /// Holding a web link in `text` opens the link menu with a preview of the
  /// link; tapping it still opens it as before. Touches anywhere else go to
  /// the text underneath (selection included). VoiceOver gets the menu's
  /// actions on the text.
  @ViewBuilder
  func linkMenu(for text: AttributedString, textStyle: UIFont.TextStyle = .body, font: UIFont? = nil, lineSpacing: CGFloat) -> some View {
    let links = LinkMenuText.webLinks(in: text)
    if links.isEmpty {
      self
    } else {
      modifier(LinkMenuModifier(text: text, links: links, textStyle: textStyle, font: font, lineSpacing: lineSpacing))
    }
  }
}

private struct LinkMenuModifier: ViewModifier {
  let text: AttributedString
  let links: [URL]
  let textStyle: UIFont.TextStyle
  let font: UIFont?
  let lineSpacing: CGFloat
  @Environment(\.linkMenu) private var handler

  func body(content: Content) -> some View {
    if let handler {
      content
        .overlay {
          LinkMenuOverlay(text: text, textStyle: textStyle, font: font, lineSpacing: lineSpacing, handler: handler)
            .accessibilityHidden(true)
        }
        .accessibilityActions {
          ForEach(Array(links.enumerated()), id: \.offset) { _, url in
            ForEach(handler.accessibilityActions(for: url), id: \.self) { action in
              Button(LinkMenuText.accessibilityName(action, url: url, among: links)) { handler.perform(action, url) }
            }
          }
        }
    } else {
      content
    }
  }
}

nonisolated enum LinkMenuText {
  /// The text's web links, once each, in order.
  static func webLinks(in text: AttributedString) -> [URL] {
    var seen = Set<URL>()
    return text.runs.compactMap { run in
      guard let url = run.link, LinkMenuAction.offers(url), seen.insert(url).inserted else { return nil }
      return url
    }
  }

  static func displayHost(for url: URL) -> String {
    OpenCodePairingLink.decode(url.absoluteString)?.server.host
      ?? BrowserLinkPolicy.displayHost(of: url)
      ?? url.absoluteString
  }

  /// One link: the menu's own titles. Several: each names its host.
  static func accessibilityName(_ action: LinkMenuAction, url: URL, among links: [URL]) -> String {
    if let id = SessionLink.id(from: url) {
      let name = SessionLink.title(from: url) ?? SessionLink.shortID(id)
      switch action {
      case .copySessionID: return links.count > 1 ? "Copy ID of \(name)" : "Copy ID"
      default: return "Open session \(name)"
      }
    }
    guard links.count > 1 else { return action.title.replacingOccurrences(of: "…", with: "") }
    let host = displayHost(for: url)
    switch action {
    case .openInAppBrowser: return "Open \(host) in App Browser"
    case .openInSafari: return "Open \(host) in Safari"
    case .openInApp: return "Open \(host) in App"
    case .copy: return "Copy Link to \(host)"
    case .share: return "Share Link to \(host)"
    case .openSession, .copySessionID: return action.title
    }
  }
}

/// Lays the text out like SwiftUI does (TextKit and SwiftUI share Core
/// Text's typesetter) to find which link, if any, is under a point.
@MainActor
final class LinkHitLayout {
  private let storage = NSTextStorage()
  private let layoutManager = NSLayoutManager()
  private let container = NSTextContainer()
  private var links: [(NSRange, URL)] = []
  private var fileLinks: [(NSRange, AgentFileReference)] = []
  private var key: (AttributedString, UIFont, UIFont, CGFloat, CGFloat)?

  init() {
    container.lineFragmentPadding = 0
    container.maximumNumberOfLines = 0
    layoutManager.addTextContainer(container)
    storage.addLayoutManager(layoutManager)
  }

  func update(
    text: AttributedString,
    textStyle: UIFont.TextStyle = .body,
    font: UIFont? = nil,
    lineSpacing: CGFloat,
    width: CGFloat,
    traits: UITraitCollection
  ) {
    let base = font ?? UIFont.preferredFont(forTextStyle: textStyle, compatibleWith: traits)
    let subheadline = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traits)
    let subheadlineCode = UIFont.monospacedSystemFont(ofSize: subheadline.pointSize, weight: .regular)
    // Raw AttributedString(markdown:) runs without an explicit `.subheadline`
    // code font fall back to the base size, monospaced.
    let baseCode = UIFont.monospacedSystemFont(ofSize: base.pointSize, weight: .regular)
    if let key, key.0 == text, key.1 == base, key.2 == subheadlineCode, key.3 == lineSpacing, key.4 == width { return }
    key = (text, base, subheadlineCode, lineSpacing, width)
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = lineSpacing
    paragraph.lineBreakStrategy = .standard
    let result = NSMutableAttributedString()
    links = []
    fileLinks = []
    // Link Icons' slots take the icon's advance, as `InlineLinkIconRenderer` draws them.
    let icon = InlineLinkIconMetrics(font: base)
    var afterSlot = false
    for run in text.runs {
      let string = String(text[run.range].characters)
      let intent = run.inlinePresentationIntent ?? []
      let code = run.font == .system(.subheadline, design: .monospaced) ? subheadlineCode : baseCode
      var font = intent.contains(.code) ? code : base
      var traitsMask: UIFontDescriptor.SymbolicTraits = []
      if intent.contains(.stronglyEmphasized) { traitsMask.insert(.traitBold) }
      if intent.contains(.emphasized) { traitsMask.insert(.traitItalic) }
      if !traitsMask.isEmpty, let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traitsMask)) {
        font = UIFont(descriptor: descriptor, size: font.pointSize)
      }
      let start = result.length
      let isSlot = run[InlineLinkSlotKey.self] != nil
      if isSlot {
        let attachment = NSTextAttachment()
        attachment.bounds = CGRect(x: 0, y: icon.baselineOffset, width: icon.width, height: icon.side)
        let slot = NSMutableAttributedString(attachment: attachment)
        slot.append(NSAttributedString(string: "\u{2060}"))
        slot.addAttributes([.font: font, .paragraphStyle: paragraph], range: NSRange(location: 0, length: slot.length))
        result.append(slot)
      }
      result.append(NSAttributedString(string: string, attributes: [.font: font, .paragraphStyle: paragraph]))
      if let url = run.link, LinkMenuAction.offers(url) {
        // The rest of a link whose first character carries its icon is the same link.
        if afterSlot, let last = links.last, last.1 == url, NSMaxRange(last.0) == start {
          links[links.count - 1].0.length = result.length - last.0.location
        } else {
          links.append((NSRange(location: start, length: result.length - start), url))
        }
      } else if let url = run.link, let file = AgentFileReference(linkURL: url) {
        if let last = fileLinks.last, last.1 == file, NSMaxRange(last.0) == start {
          fileLinks[fileLinks.count - 1].0.length = result.length - last.0.location
        } else {
          fileLinks.append((NSRange(location: start, length: result.length - start), file))
        }
      }
      afterSlot = isSlot || (afterSlot && run.link != nil)
    }
    storage.setAttributedString(result)
    container.size = CGSize(width: width, height: .greatestFiniteMagnitude)
    layoutManager.ensureLayout(for: container)
  }

  /// The link under `point`, with the rects it covers, allowing a little slop.
  func link(at point: CGPoint) -> (url: URL, rects: [CGRect])? {
    hit(links, at: point)
  }

  /// The em session chips are sized by: the text's base font.
  var sessionChipEm: CGFloat {
    key.map { ($0.1.ascender - $0.1.descender) / SessionChipMetrics.lineEms } ?? 17
  }

  /// The session chip under `point`: its box on each line it covers, as
  /// `SessionChipRenderer` draws it, for the pressed highlight.
  func sessionChipRects(at point: CGPoint) -> [CGRect]? {
    guard let (_, rects) = hit(links, at: point, where: { SessionLink.id(from: $0) != nil }) else { return nil }
    let em = sessionChipEm
    return rects.map { rect in
      let glyph = layoutManager.glyphIndex(for: CGPoint(x: rect.midX, y: rect.midY), in: container)
      let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
      let baseline = line.minY + layoutManager.location(forGlyphAt: glyph).y
      return SessionChipMetrics.box(minX: rect.minX, maxX: rect.maxX, baseline: baseline, em: em)
    }
  }

#if DEBUG
  /// Every web link in the laid-out text and the line rects it covers.
  var laidOutLinks: [(url: URL, rects: [CGRect])] {
    links.map { (range, url) in (url, rects(for: range)) }
  }
#endif

  /// The inline `opencode-file://` link under `point`, with the rects it covers.
  func fileLink(at point: CGPoint) -> (file: AgentFileReference, rects: [CGRect])? {
    hit(fileLinks, at: point)
  }

  private func hit<Value>(
    _ items: [(NSRange, Value)],
    at point: CGPoint,
    where predicate: (Value) -> Bool = { _ in true }
  ) -> (Value, [CGRect])? {
    for (range, value) in items where predicate(value) {
      let rects = self.rects(for: range)
      if rects.contains(where: { $0.insetBy(dx: -6, dy: -5).contains(point) }) {
        return (value, rects)
      }
    }
    return nil
  }

  private func rects(for range: NSRange) -> [CGRect] {
    let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
    var rects: [CGRect] = []
    layoutManager.enumerateEnclosingRects(
      forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container
    ) { rect, _ in rects.append(rect) }
    return rects
  }
}

/// A transparent view over the text that takes only touches on its web
/// links: a tap opens the link (through the row's `openURL`, as SwiftUI's
/// own link tap would), and holding opens the menu.
private struct LinkMenuOverlay: UIViewRepresentable {
  let text: AttributedString
  let textStyle: UIFont.TextStyle
  let font: UIFont?
  let lineSpacing: CGFloat
  let handler: LinkMenuHandler

  func makeUIView(context: Context) -> LinkMenuView {
    LinkMenuView()
  }

  func updateUIView(_ view: LinkMenuView, context: Context) {
    view.text = text
    view.textStyle = textStyle
    view.font = font
    view.lineSpacing = lineSpacing
    view.handler = handler
    let openURL = context.environment.openURL
    view.open = { openURL($0) }
    view.setNeedsLayout()
  }
}

@MainActor
final class LinkMenuView: UIView, UIContextMenuInteractionDelegate, UIDragInteractionDelegate {
  var text = AttributedString()
  var textStyle: UIFont.TextStyle = .body
  var font: UIFont?
  var lineSpacing: CGFloat = 0
  var handler: LinkMenuHandler?
  var open: (URL) -> Void = { _ in }
  private let layout = LinkHitLayout()
  private var pressed: (url: URL, rects: [CGRect])?
  private let pressLayer = CAShapeLayer()

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    isAccessibilityElement = false
    accessibilityElementsHidden = true
    addInteraction(UIContextMenuInteraction(delegate: self))
    // Off by default on iPhone.
    let drag = UIDragInteraction(delegate: self)
    drag.isEnabled = true
    addInteraction(drag)
    addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
    pressLayer.opacity = 0
    layer.addSublayer(pressLayer)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private func currentLayout() -> LinkHitLayout {
    layout.update(text: text, textStyle: textStyle, font: font, lineSpacing: lineSpacing, width: bounds.width, traits: traitCollection)
    return layout
  }

  /// Only a link's own touches; everything else reaches the text.
  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    guard isUserInteractionEnabled, !isHidden, bounds.contains(point), handler != nil,
          currentLayout().link(at: point) != nil
    else { return nil }
    return self
  }

  /// A session chip darkens while a finger is on it.
  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
    super.touchesBegan(touches, with: event)
    guard let point = touches.first?.location(in: self), let rects = currentLayout().sessionChipRects(at: point) else { return }
    let path = UIBezierPath()
    let em = currentLayout().sessionChipEm
    for rect in rects { path.append(UIBezierPath(cgPath: SessionChipMetrics.shape(rect, em: em).cgPath)) }
    pressLayer.path = path.cgPath
    pressLayer.fillColor = ThemePalette.uiText.withAlphaComponent(traitCollection.userInterfaceStyle == .dark ? 0.16 : 0.1)
      .resolvedColor(with: traitCollection).cgColor
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    pressLayer.opacity = 1
    CATransaction.commit()
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
    super.touchesEnded(touches, with: event)
    releasePress()
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
    super.touchesCancelled(touches, with: event)
    releasePress()
  }

  private func releasePress() {
    guard pressLayer.opacity > 0 else { return }
    // The highlight leaves on the swap's exit, from wherever it had drawn to.
    let fade = Motion.swap.caFade(
      from: pressLayer.presentation()?.opacity ?? pressLayer.opacity,
      to: 0,
      .exit,
      reduceMotion: MotionReduce.isEnabled
    )
    pressLayer.opacity = 0
    pressLayer.add(fade, forKey: "release")
  }

  @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
    guard let link = currentLayout().link(at: recognizer.location(in: self)) else { return }
    open(link.url)
  }

  func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
    guard let handler, let link = currentLayout().link(at: location) else { return nil }
    pressed = link
    let url = link.url
    return LinkMenuConfiguration.make(identifier: url, previewURL: url, actions: handler.actions(for: url)) { action in
      handler.perform(action, url)
    }
  }

  /// The menu rises out of the link itself.
  func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration, highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
    previewParameters(for: pressed?.rects).map { UITargetedPreview(view: self, parameters: $0) }
  }

  func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration, animator: any UIContextMenuInteractionCommitAnimating) {
    guard let url = pressed?.url else { return }
    animator.addCompletion { [weak self] in self?.open(url) }
  }

  func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: any UIDragSession) -> [UIDragItem] {
    guard let link = currentLayout().link(at: session.location(in: self)), SessionLink.id(from: link.url) == nil else { return [] }
    pressed = link
    let item = UIDragItem(itemProvider: TranscriptDragPayload.url(link.url).makeItemProvider())
    item.localObject = link.rects
#if DEBUG
    LabMarks.mark("transcript_drag_begin")
#endif
    return [item]
  }

  func dragInteraction(_ interaction: UIDragInteraction, previewForLifting item: UIDragItem, session: any UIDragSession) -> UITargetedDragPreview? {
    previewParameters(for: (item.localObject as? [CGRect]) ?? pressed?.rects).map {
      UITargetedDragPreview(view: self, parameters: $0)
    }
  }

  private func previewParameters(for rects: [CGRect]?) -> UIPreviewParameters? {
    guard let rects, !rects.isEmpty else { return nil }
    return UIPreviewParameters(textLineRects: rects.map { NSValue(cgRect: $0.insetBy(dx: -4, dy: -2)) })
  }
}

/// Shared context-menu builder for transcript links and browser pairing links.
@MainActor
enum LinkMenuConfiguration {
  static func make(
    identifier: URL,
    previewURL: URL,
    actions: [LinkMenuAction],
    onSelect: @escaping (LinkMenuAction) -> Void
  ) -> UIContextMenuConfiguration {
    UIContextMenuConfiguration(
      identifier: identifier as NSURL,
      previewProvider: { LinkPreviewCardController(url: previewURL) },
      actionProvider: { _ in
        UIMenu(children: actions.map { action in
          UIAction(title: action.title, image: UIImage(systemName: action.systemImage)) { _ in
            onSelect(action)
          }
        })
      }
    )
  }

  /// Ordinary web-view links return nil so WebKit builds its default menu and
  /// webpage preview. Every pairing endpoint (valid or malformed) returns a
  /// non-nil configuration with a static preview card so WebKit never live-fetches
  /// the single-use redeem route.
  static func pairing(
    for url: URL?,
    from source: UIView? = nil,
    onAction: @escaping (LinkMenuAction, URL) -> Void
  ) -> UIContextMenuConfiguration? {
    guard let url, OpenCodePairingLink.shouldHandleOpenURL(url) else { return nil }
    let shareURL = OpenCodePairingLink.shareableURL(for: url)
    let previewURL = shareURL ?? url
    let actions: [LinkMenuAction] = shareURL != nil
      ? LinkMenuAction.actions(for: url, experimental: ExperimentalFeatures { _ in false })
      : []
    return make(identifier: previewURL, previewURL: previewURL, actions: actions) { action in
      guard let shareURL else { return }
      if action == .share {
        LinkShareSheet.present(shareURL, from: source)
      }
      onAction(action, shareURL)
    }
  }
}

/// The menu's preview: the site and the address, like Safari's link preview
/// without loading the page.
final class LinkPreviewCardController: UIHostingController<LinkPreviewCardContent> {
  init(url: URL) {
    super.init(rootView: LinkPreviewCardContent(url: url))
    let size = sizeThatFits(in: CGSize(width: 320, height: 200))
    preferredContentSize = CGSize(width: 320, height: size.height)
  }

  @available(*, unavailable)
  @MainActor required dynamic init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

struct LinkPreviewCardContent: View {
  let url: URL

  var body: some View {
    let sessionID = SessionLink.id(from: url)
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: sessionID == nil ? "globe" : "bubble.left.and.text.bubble.right")
        .font(.title2)
        .foregroundStyle(.secondary)
        .frame(width: 32, height: 32)
      VStack(alignment: .leading, spacing: 3) {
        if let sessionID {
          Text(SessionLink.title(from: url) ?? "Session").font(.headline).lineLimit(2)
          Text(sessionID).font(.footnote.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        } else {
          Text(LinkMenuText.displayHost(for: url)).font(.headline).lineLimit(1)
          Text(url.absoluteString).font(.footnote).foregroundStyle(.secondary).lineLimit(3).truncationMode(.middle)
        }
      }
      Spacer(minLength: 0)
    }
    .padding(16)
    .frame(width: 320, alignment: .leading)
    .background(Color(.secondarySystemBackground))
  }
}
