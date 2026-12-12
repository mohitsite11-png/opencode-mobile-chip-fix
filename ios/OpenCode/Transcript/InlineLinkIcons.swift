import SwiftUI
import UIKit

/// Link Icons (OC-348, D-68): how a web link in a reply's text shows.
/// Transcript → Link Icons in the Tuning Panel; `today` reads as links shipped.
nonisolated enum InlineLinkStyle: String, TunableChoice {
  /// The link's text alone, as shipped.
  case today
  /// The site's icon before every web link.
  case icon
  /// The icon; a bare URL folds to its domain and a short path, on one line.
  case chip
  /// The icon; a bare URL drops `https://` and keeps the rest of its address.
  case address

  /// What the transcript shows: Clean Address by default, or the tuned style.
  static func resolved(store: TuningStore = .shared) -> Self {
#if DEBUG
    if let launchOverride { return launchOverride }
#endif
    return store.value(of: InlineLinkTunables.style)
  }

#if DEBUG
  /// A lab run's style: `OPENCODE_LAB_LINK_ICONS=chip` or `-lab-link-icons chip`.
  private static let launchOverride: Self? = {
    if let env = ProcessInfo.processInfo.environment["OPENCODE_LAB_LINK_ICONS"], let style = Self(rawValue: env) {
      return style
    }
    let args = ProcessInfo.processInfo.arguments
    if let index = args.firstIndex(of: "-lab-link-icons"), index + 1 < args.count {
      return Self(rawValue: args[index + 1])
    }
    return nil
  }()
#endif
}

/// Developer Mode → Tuning → Transcript → Link Icons, numbered as on D-68.
/// Kit picked option 4, Clean Address, so `style` starts there.
nonisolated enum InlineLinkTunables {
  /// The Tuning Panel sections it registers (the key segment after the group), in order.
  /// TuningTests checks a group shows exactly its enums' sections.
  static let sectionTitles = ["Link Icons"]

  static let style = Tunable<InlineLinkStyle>("transcript.linkIcons.style", "Link icon style", default: .address)

  static let options = TuningPresets("transcript.linkIcons", "Link Icons", [
    TuningPreset("Today", style.preset(.today)),
    TuningPreset("Icon Before Links", style.preset(.icon)),
    TuningPreset("Compact Chip", style.preset(.chip)),
    TuningPreset("Clean Address", style.preset(.address)),
  ])

  /// With the session links' chips, the transcript's other inline links.
  static func register(in store: TuningStore = .shared) {
    store.register(options)
    store.register(style)
    SessionLinkTunables.register(in: store)
  }
}

/// A web link's icon slot, on the first character of the link's text.
nonisolated struct InlineLinkSlot: Hashable, Sendable {
  var url: URL
  /// The registrable domain the icon service may be asked about; nil for a
  /// private, tailnet or credentialed link, which keeps a neutral glyph.
  var domain: String?
  /// A link still streaming in at the reply's end: its domain may be
  /// unfinished, so it keeps the globe and asks for nothing yet.
  var isOpen: Bool
}

nonisolated enum InlineLinkSlotKey: AttributedStringKey {
  typealias Value = InlineLinkSlot
  static let name = "OpenCode.inlineLinkSlot"
}

/// The icon's size and place in a line of text: a little taller than the
/// capitals, optically centred on the cap height, and a small gap before the
/// link's text. It stays within the font's ascent and descent, so no line
/// it's on grows.
nonisolated struct InlineLinkIconMetrics: Equatable, Sendable {
  var side: CGFloat
  var gap: CGFloat
  var baselineOffset: CGFloat

  init(font: UIFont) {
    side = min((font.capHeight * 1.25).rounded(), font.ascender.rounded(.down))
    gap = max(3, (side * 0.27).rounded())
    baselineOffset = (font.capHeight - side) / 2
  }

  /// The slot's advance: the icon and its gap.
  var width: CGFloat { side + gap }
}

/// A reply text's web links with their icon slots, and bare URLs as the
/// style shows them. Offsets of streamed arrivals map through `edits`.
nonisolated struct InlineLinkText: Equatable, Sendable {
  struct Edit: Equatable, Sendable {
    /// In the original text's characters.
    var start: Int
    var removed: Int
    var inserted: Int
  }

  var text: AttributedString
  var edits: [Edit]
  var slots: [InlineLinkSlot]

  /// Where a character offset in the original text lands in `text`.
  func offset(_ original: Int) -> Int {
    var delta = 0
    for edit in edits {
      if original >= edit.start + edit.removed {
        delta += edit.inserted - edit.removed
      } else if original > edit.start {
        return edit.start + delta + min(original - edit.start, edit.inserted)
      } else {
        break
      }
    }
    return original + delta
  }

  /// Hosts in reading order, once each: VoiceOver's hint.
  var hosts: [String] {
    var seen = Set<String>()
    return slots.compactMap { slot in
      let host = LinkPreviewPolicy.displayHost(slot.url)
      return seen.insert(host).inserted ? host : nil
    }
  }

  /// Links whose icon may be fetched: finished, and allowed by `LinkPreviewPolicy`.
  var fetchable: [URL] {
    slots.filter { !$0.isOpen && $0.domain != nil }.map(\.url)
  }

  /// Nil when the style is Today or the text has no web link.
  static func decorate(_ text: AttributedString, style: InlineLinkStyle, isGrowing: Bool) -> Self? {
    guard style != .today else { return nil }
    var groups: [(range: Range<AttributedString.Index>, url: URL)] = []
    for (link, range) in text.runs[\.link] {
      guard let link, LinkMenuAction.offers(link), SessionLink.id(from: link) == nil, !range.isEmpty else { continue }
      groups.append((range, link))
    }
    guard !groups.isEmpty else { return nil }
    var result = AttributedString()
    var edits: [Edit] = []
    var slots: [InlineLinkSlot] = []
    var cursor = text.startIndex
    var offset = 0
    for group in groups {
      let before = text[cursor..<group.range.lowerBound]
      offset += before.characters.count
      result.append(before)
      var piece = AttributedString(text[group.range])
      let length = piece.characters.count
      let isOpen = isGrowing && group.range.upperBound == text.endIndex
      let isBare = String(piece.characters) == group.url.absoluteString
      if isBare, !isOpen, let shown = displayed(group.url, style: style), let attributes = piece.runs.first?.attributes {
        piece = AttributedString(shown, attributes: attributes)
        edits.append(Edit(start: offset, removed: length, inserted: piece.characters.count))
      }
      let slot = InlineLinkSlot(url: group.url, domain: SiteIconDomain.registrable(for: group.url), isOpen: isOpen)
      let first = piece.startIndex..<piece.characters.index(after: piece.startIndex)
      piece[first][InlineLinkSlotKey.self] = slot
      slots.append(slot)
      result.append(piece)
      offset += length
      cursor = group.range.upperBound
    }
    result.append(text[cursor...])
    return Self(text: result, edits: edits, slots: slots)
  }

  /// A bare URL as the style shows it, or nil to keep it as written.
  static func displayed(_ url: URL, style: InlineLinkStyle) -> String? {
    switch style {
    case .today, .icon:
      return nil
    case .address:
      // An insecure link keeps saying so.
      let written = url.absoluteString
      guard written.lowercased().hasPrefix("https://") else { return nil }
      var rest = String(written.dropFirst("https://".count))
      if rest.lowercased().hasPrefix("www.") { rest.removeFirst(4) }
      if rest.hasSuffix("/"), rest.firstIndex(of: "/") == rest.index(before: rest.endIndex) { rest.removeLast() }
      return rest.isEmpty ? nil : rest
    case .chip:
      guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false), components.host != nil else { return nil }
      var shown = LinkPreviewPolicy.displayHost(url) + (components.port.map { ":\($0)" } ?? "")
      var folded = components.query != nil || components.fragment != nil
      for (index, segment) in url.pathComponents.filter({ $0 != "/" }).enumerated() {
        if index >= 2 || shown.count + segment.count + 1 > chipLength {
          folded = true
          break
        }
        shown += "/" + segment
      }
      if folded { shown += "…" }
      // Word joiners between its characters: the chip never wraps.
      return shown.map(String.init).joined(separator: "\u{2060}")
    }
  }

  /// A chip's domain and path, before its ellipsis.
  static let chipLength = 30
}

/// Draws a link text's icon slots into the text itself: each slot's icon
/// (the site's, the globe until it arrives, or a neutral glyph), or a clear
/// one of the same size where the text is drawn clear, so every layer lays
/// out alike and an arriving icon moves nothing.
struct InlineLinkIconRenderer {
  let image: (InlineLinkSlot) -> Image
  let spacer: Image
  var baselineOffset: CGFloat = 0

  func text(_ attributed: AttributedString) -> Text {
    var parts: [Text] = []
    func add(_ text: Text) { parts.append(text) }
    var cursor = attributed.startIndex
    for (slot, range) in attributed.runs[InlineLinkSlotKey.self] {
      guard let slot else { continue }
      if cursor < range.lowerBound { add(Text(AttributedString(attributed[cursor..<range.lowerBound]))) }
      let drawn = attributed[range].foregroundColor != .clear
      // A 1 pt font on the image run keeps its lowered baseline from pushing
      // the surrounding font's descender below the line box.
      add(Text(drawn ? image(slot) : spacer).font(.system(size: 1)).baselineOffset(baselineOffset))
      // A word joiner keeps the icon on its link's line.
      add(Text(verbatim: "\u{2060}"))
      cursor = range.lowerBound
    }
    guard !parts.isEmpty else { return Text(attributed) }
    if cursor < attributed.endIndex { add(Text(AttributedString(attributed[cursor...]))) }
    return Text.concatenated(parts)
  }
}

/// Slot images, drawn once per icon, size, scale and appearance.
@MainActor
enum InlineLinkIconImages {
  enum Mark: Equatable {
    case site(domain: String, icon: SiteIcon)
    case globe
    /// A link the icon service is never asked about.
    case neutral
    case clear
  }

  private static let cache = NSCache<NSString, UIImage>()

  static func image(_ mark: Mark, metrics: InlineLinkIconMetrics, scale: CGFloat, dark: Bool) -> Image {
    let key: String = switch mark {
    case let .site(domain, icon): "site|\(domain)|\(icon.png.count)"
    case .globe: "globe"
    case .neutral: "neutral"
    case .clear: "clear"
    }
    let cacheKey = "\(key)|\(metrics.side)|\(metrics.gap)|\(scale)|\(dark)" as NSString
    let image = cache.object(forKey: cacheKey) ?? {
      let drawn = draw(mark, metrics: metrics, scale: scale, dark: dark)
      cache.setObject(drawn, forKey: cacheKey)
      return drawn
    }()
    // Decorative: VoiceOver reads the link's text, not its icon.
    guard let cgImage = image.cgImage else { return Image(uiImage: image) }
    return Image(decorative: cgImage, scale: scale)
  }

  static func mark(for slot: InlineLinkSlot, store: LinkPreviewStore?) -> Mark {
    guard let domain = slot.domain else { return .neutral }
    guard !slot.isOpen, let icon = store?.inlineIcon(for: slot.url) else { return .globe }
    return .site(domain: domain, icon: icon)
  }

  private static func draw(_ mark: Mark, metrics: InlineLinkIconMetrics, scale: CGFloat, dark: Bool) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = scale
    format.opaque = false
    let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
    let side = metrics.side
    let slot = CGRect(x: 0, y: 0, width: side, height: side)
    return UIGraphicsImageRenderer(size: CGSize(width: metrics.width, height: side), format: format).image { _ in
      switch mark {
      case .clear:
        break
      case let .site(_, icon):
        let path = UIBezierPath(roundedRect: slot, cornerRadius: side * 0.225)
        // As on the cards (`SiteIconSlot`): a mark that would vanish gets a plate.
        switch (icon.tone, dark) {
        case (.dark, true): UIColor(white: 0.92, alpha: 1).setFill(); path.fill()
        case (.light, false): UIColor(white: 0.2, alpha: 1).setFill(); path.fill()
        default: break
        }
        path.addClip()
        icon.image.draw(in: slot)
      case .globe, .neutral:
        let symbol = mark == .globe ? "globe" : "link"
        let configuration = UIImage.SymbolConfiguration(pointSize: side * 0.82, weight: .regular)
        guard let glyph = UIImage(systemName: symbol, withConfiguration: configuration)?
          .withTintColor(UIColor.secondaryLabel.resolvedColor(with: traits), renderingMode: .alwaysOriginal)
        else { return }
        let size = glyph.size
        let fit = min(side / size.width, side / size.height)
        let drawn = CGSize(width: size.width * fit, height: size.height * fit)
        glyph.draw(in: CGRect(x: (side - drawn.width) / 2, y: (side - drawn.height) / 2, width: drawn.width, height: drawn.height))
      }
    }
  }
}

/// A Markdown block's link text, decorated for the row's link style, with
/// its renderer and what the reveal needs mapped onto it.
struct InlineLinkPresentation {
  let decorated: InlineLinkText
  let renderer: InlineLinkIconRenderer

  var text: AttributedString { decorated.text }

  func arrivals(_ arrivals: [TranscriptTextReveal.Arrival]) -> [TranscriptTextReveal.Arrival] {
    guard !decorated.edits.isEmpty else { return arrivals }
    return arrivals.map { arrival in
      var mapped = arrival
      mapped.offset = decorated.offset(arrival.offset)
      return mapped
    }
  }

  /// The reveal's measured length holds only while no characters changed.
  func knownLength(_ length: Int?) -> Int? {
    decorated.edits.isEmpty ? length : nil
  }

  var hint: String? {
    let hosts = decorated.hosts
    guard !hosts.isEmpty else { return nil }
    return "Links to " + hosts.formatted(.list(type: .and))
  }
}

extension EnvironmentValues {
  /// The transcript row's list identity, which `LinkPreviewStore` reloads.
  @Entry var linkPreviewRow: String?
}

extension View {
  /// The block's link hint for VoiceOver and its icons' first fetch. Applied
  /// only while Link Icons is on, so Today's views are unchanged.
  @ViewBuilder
  func inlineLinkIcons(_ presentation: InlineLinkPresentation?, style: InlineLinkStyle, store: LinkPreviewStore?, row: String?) -> some View {
    if style == .today {
      self
    } else {
      let fetchable = presentation?.decorated.fetchable ?? []
      self
        .accessibilityHint(presentation?.hint ?? "")
        .task(id: fetchable) {
          guard let store, let row, !fetchable.isEmpty else { return }
          store.inlineLinksAppeared(fetchable, row: row)
        }
    }
  }
}
