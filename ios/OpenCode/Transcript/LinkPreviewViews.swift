import ComposableArchitecture
import SwiftUI

/// Every link under a finished reply, in reading order, as one compact line
/// each (one line for a lone link). Past `LinkPreviewEntries.shown` the rest
/// wait behind “N more ⌄” at the right end of the Copy row (D-47 option 6,
/// Compact List). No nested scroller: the transcript is the only scrolling surface.
struct LinkPreviewReplyEnd<Actions: View>: View {
  let blocks: [OpenCodeMarkdownBlock]
  /// The row's list identity, reloaded when metadata arrives.
  let key: String
  let entryID: String
  let disclosure: TranscriptDisclosureState
  @ViewBuilder var actions: Actions
  @Environment(\.linkPreviewStore) private var store
  @Environment(\.linkPreviewRevision) private var revision
  @Environment(\.agentImageRowGrowth) private var growth
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    // Read so a reload after an arrival redraws the links.
    let _ = revision
    let targets = store?.targets(in: blocks, entryID: entryID) ?? []
    if let store, !targets.isEmpty {
      let previews = targets.map(store.preview(for:))
      VStack(alignment: .leading, spacing: TranscriptMetrics.clustered) {
        LinkPreviewEntries(previews: previews, isOpen: disclosure.linkLists.contains(key), presentation: store.presentation(for: key))
          .onAppear {
            for target in targets { store.appeared(target, row: key) }
          }
        HStack(spacing: 0) {
          actions
          Spacer(minLength: 0)
          if previews.count > LinkPreviewEntries.shown {
            LinkPreviewMoreButton(count: previews.count, key: key, entryID: entryID, disclosure: disclosure)
          }
        }
        .offset(y: reduceMotion ? 0 : -(growth?.lift(before: previews.count) ?? 0))
      }
      // Links stand apart from prose like other blocks (20), and the
      // reply-end row already sits 16 below it.
      .padding(.top, MarkdownStyle.blockGap - 2 * TranscriptMetrics.flowHalf)
    } else {
      actions
    }
  }
}

/// The links as compact lines between hairlines inset to the text column:
/// the first `shown`, then the rest when the Copy row's chevron opens them,
/// on the transcript's disclosure motion.
struct LinkPreviewEntries: View {
  static let shown = 3

  let previews: [LinkPreview]
  let isOpen: Bool
  var presentation: LinkPreviewRowPresentation? = nil
  @Environment(\.agentImageRowGrowth) private var growth
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @ScaledMetric(relativeTo: .subheadline) private var scaledIcon: CGFloat = LinkPreviewEntry.iconSide

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(Array(previews.prefix(Self.shown).enumerated()), id: \.element.id) { index, preview in
        if index > 0 { separator(before: index) }
        entry(preview, index: index)
      }
      if isOpen, previews.count > Self.shown {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(Array(previews.enumerated().dropFirst(Self.shown)), id: \.element.id) { index, preview in
            separator(before: index)
            entry(preview, index: index)
          }
        }
        .disclosedTransition()
      }
    }
  }

  @ViewBuilder private func entry(_ preview: LinkPreview, index: Int) -> some View {
    if let presentation {
      ArrivingLinkPreview(preview: preview, block: index, presentation: presentation)
    } else {
      LinkPreviewButton(preview: preview) { LinkPreviewEntry(preview: preview) }
    }
  }

  /// A hairline from the text column to the trailing edge.
  private func separator(before index: Int) -> some View {
    HairlineRule().padding(.leading, min(scaledIcon, LinkPreviewEntry.maximumIconSide) + LinkPreviewEntry.iconSpacing)
      .offset(y: reduceMotion ? 0 : -(growth?.lift(before: index) ?? 0))
  }
}

/// “4 more ⌄” at the right end of the Copy row; open, the chevron alone,
/// turned up. Its label and value say what it does and how many show.
struct LinkPreviewMoreButton: View {
  let count: Int
  let key: String
  let entryID: String
  let disclosure: TranscriptDisclosureState
  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  var body: some View {
    let open = disclosure.linkLists.contains(key)
    let toggle = { disclosure.toggle(\.linkLists, key, in: entryID, crossFades: true) }
    Button(action: toggle) {
      HStack(spacing: 4) {
        // As tall as the Copy glyph beside it, so both targets match.
        Image(systemName: "square.on.square").font(.subheadline).hidden().frame(width: 0)
        if !open {
          Text("\(count - LinkPreviewEntries.shown) more")
            .monospacedDigit()
            .transition(.opacity)
        }
        Image(systemName: reducedMotion && open ? "chevron.up" : "chevron.down")
          .font(.footnote.weight(.semibold))
          .rotationEffect(.degrees(!reducedMotion && open ? 180 : 0))
      }
      .font(.footnote)
      .foregroundStyle(.secondary)
      .frame(minWidth: 28, alignment: .trailing)
      .padding(.leading, 12)
      .rowHitTarget(top: TranscriptMetrics.flowHalf, bottom: ReplyCopyGlyph.targetBottom)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(open ? "Show Fewer Links" : "Show All Links")
    .accessibilityValue(open ? "\(count) of \(count) links shown" : "\(LinkPreviewEntries.shown) of \(count) links shown")
    .accessibilityIdentifier("link-preview-more")
  }
}

/// One link; a tap opens it (in the in-app browser when that's on), and a
/// hold previews its full card over the link menu.
struct LinkPreviewButton<Label: View>: View {
  let preview: LinkPreview
  @ViewBuilder var label: Label
  @Environment(\.openURL) private var openURL
  @Environment(\.linkMenu) private var linkMenu
  @Dependency(\.haptics) private var haptics
  @Dependency(\.pasteboard) private var pasteboard

  var body: some View {
    Button { openURL(preview.url) } label: { label }
      .openCodePressStyle()
      .transcriptDragSource(.url(preview.url), cornerRadius: 8)
      .contextMenu {
        menuItems
      } preview: {
        LinkPreviewCard(preview: preview).frame(width: 340)
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(preview.accessibilityLabel)
      .accessibilityAddTraits(.isLink)
      .accessibilityActions {
        if let linkMenu {
          ForEach(linkMenu.actions(for: preview.url), id: \.self) { action in
            Button(action.title.replacingOccurrences(of: "…", with: "")) { linkMenu.perform(action, preview.url) }
          }
        }
      }
      .accessibilityIdentifier("link-preview-card")
  }

  @ViewBuilder private var menuItems: some View {
    if let linkMenu {
      ForEach(linkMenu.actions(for: preview.url), id: \.self) { action in
        Button(action.title, systemImage: action.systemImage) { linkMenu.perform(action, preview.url) }
      }
    } else {
      Button("Copy Link", systemImage: "doc.on.doc") {
        haptics.play(.tap)
        let pasteboard = pasteboard
        let url = preview.url
        Task { await pasteboard.setURL(url) }
      }
      ShareLink(item: preview.url)
    }
  }
}

/// What a link shows, whatever it's drawn as: a site line, a title, one line
/// of facts, and a picture when the page has one. Before metadata arrives it
/// is what the URL already says, in tertiary grey; after a failure, the
/// domain and path.
struct LinkPreviewSummary {
  /// The bold name leading the site line (a post's author).
  var name: String?
  var site: String
  /// A reference after the site (`#1251`, a short SHA), quieter.
  var reference: String?
  var referenceIsCode = false
  var title: String?
  /// The title is the URL standing in for metadata on its way.
  var isPending = false
  /// The title is the path of a link without metadata.
  var isPlain = false
  /// One line of facts under the title.
  var facts: Text?
  /// A post's text, in place of a title.
  var text: String?
  var image: LinkPreviewBitmap?
  var isVideo = false

  init(_ preview: LinkPreview) {
    switch preview.display {
    case .pending:
      // What the URL says the link is; its title is on its way.
      isPending = true
      switch preview.richSource {
      case let .github(link)?:
        site = link.kind == .repository ? "github.com" : link.repository
        reference = link.reference.map { link.kind == .commit ? String($0.prefix(7)) : "#" + $0 }
        referenceIsCode = link.kind == .commit
        title = link.kind == .repository ? link.repository : LinkPreview.kindName(link.kind)
      case .youtube?:
        site = "YouTube"
        title = "Video"
        isVideo = true
      case nil:
        site = preview.handle.map { "@\($0)" } ?? preview.domain
        title = "Post"
      }
    case let .post(author, handle, text):
      name = author
      site = handle.map { "@\($0)" } ?? preview.domain
      self.text = text ?? preview.domain + preview.path
    case let .github(title, details, text):
      self.title = title
      switch details.kind {
      case .repository:
        site = "github.com"
        facts = (text ?? LinkPreview.repositoryFacts(details)).map { Text(verbatim: $0) }
      case .issue, .pullRequest, .commit:
        site = details.repository
        reference = details.reference.map { details.kind == .commit ? String($0.prefix(7)) : "#" + $0 }
        referenceIsCode = details.kind == .commit
        facts = Self.gitHubFacts(details)
      }
    case let .video(title, author, site):
      self.title = title
      self.site = site ?? preview.domain
      facts = author.map { Text(verbatim: $0) }
      image = preview.image
      isVideo = true
    case let .page(title, site, text):
      self.title = title
      self.site = site ?? preview.domain
      facts = text.map { Text(verbatim: $0) }
      image = preview.image
    case .plain:
      isPlain = true
      if preview.isXPost {
        site = preview.handle.map { "@\($0)" } ?? preview.domain
        title = "Post unavailable"
      } else {
        if let readable = LinkPreview.readableTitle(of: preview.url) {
          site = preview.domain
          title = readable
        } else {
          // Nothing readable in the path: the domain alone.
          site = ""
          title = preview.domain
        }
      }
    }
  }

  /// State in its colour, then the diff or the discussion. Quiet otherwise.
  private static func gitHubFacts(_ details: GitHubPreview) -> Text? {
    var parts: [Text] = []
    if let state = details.state {
      parts.append(Text(verbatim: state.rawValue).fontWeight(.semibold).foregroundStyle(stateColor(state)))
    }
    switch details.kind {
    case .pullRequest, .commit:
      if details.kind == .commit, let author = details.author { parts.append(Text(verbatim: author)) }
      if let additions = details.additions, let deletions = details.deletions {
        parts.append(Text(verbatim: "+\(additions) −\(deletions)").monospacedDigit())
      } else if details.kind == .pullRequest, let author = details.author {
        parts.append(Text(verbatim: author))
      }
    case .issue:
      if let comments = details.comments, comments > 0 {
        parts.append(Text(verbatim: comments == 1 ? "1 comment" : "\(comments.formatted()) comments"))
      }
      if let labels = details.labels, !labels.isEmpty {
        parts.append(Text(verbatim: labels.prefix(2).joined(separator: ", ")))
      }
    case .repository: break
    }
    return joined(parts)
  }

  private static func joined(_ parts: [Text]) -> Text? {
    guard var result = parts.first else { return nil }
    for part in parts.dropFirst() {
      result = Text("\(result)\(Text(verbatim: " · ").foregroundStyle(.tertiary))\(part)")
    }
    return result
  }

  static func stateColor(_ state: GitHubPreview.State) -> Color {
    switch state {
    case .open: .green
    case .merged, .completed: .purple
    case .closed: .red
    case .draft, .notPlanned: .secondary
    }
  }
}

/// The site line: its icon, the author or site, and a quieter reference.
/// Under the hold preview's picture: the site's icon and who made it.
private struct LinkPreviewSiteLine: View {
  let preview: LinkPreview
  let summary: LinkPreviewSummary

  var body: some View {
    HStack(spacing: 6) {
      SiteIconSlot(icon: preview.icon, side: 14)
      Text(summary.site).lineLimit(1).truncationMode(.middle)
    }
    .font(.footnote)
    .foregroundStyle(.secondary)
  }
}

/// A link as one compact line, a size below the reply's prose: its favicon
/// (GitHub's state glyph in its colour, X's mark, or the site's icon) in a
/// fixed leading column, the title, and one quiet fact at the trailing end
/// (the state in its colour, a diff, the site). At least 44 pt tall.
struct LinkPreviewEntry: View {
  static let iconSide: CGFloat = 20
  static let maximumIconSide: CGFloat = 28
  static let iconSpacing: CGFloat = 10

  let preview: LinkPreview
  var change: LinkPreviewRowPresentation.Change? = nil
  var progress: Double = 1
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @ScaledMetric(relativeTo: .subheadline) private var scaledIcon: CGFloat = LinkPreviewEntry.iconSide

  private var large: Bool { dynamicTypeSize.isAccessibilitySize }
  private var icon: CGFloat { min(scaledIcon, Self.maximumIconSide) }

  var body: some View {
    let summary = LinkPreviewSummary(preview)
    HStack(alignment: large ? .firstTextBaseline : .center, spacing: Self.iconSpacing) {
      // The first line supplies the baseline, so a wrapping title grows below
      // its icon rather than moving that shared glyph down to a new centre.
      Text(verbatim: " ").font(.subheadline).hidden()
        .frame(width: icon, height: icon)
        .overlay {
          LinkPreviewFavicon(preview: preview, side: icon, change: change, progress: progress)
        }
      LinkPreviewTextTransition(
        current: Self.title(preview, summary), previous: previousText(Self.title), progress: progress
      )
        .font(.subheadline)
        .lineLimit(large ? 3 : 1)
        .frame(maxWidth: .infinity, alignment: .leading)
      if Self.trailing(preview, summary) != nil || change?.previous.contains(where: { Self.trailing($0.preview, LinkPreviewSummary($0.preview)) != nil }) == true && progress < 1 {
        LinkPreviewTextTransition(
          current: Self.trailing(preview, summary), previous: previousText(Self.trailing),
          progress: progress, alignment: .topTrailing
        )
          .font(.footnote)
          .foregroundStyle(.secondary)
          .monospacedDigit()
          .lineLimit(1)
          .truncationMode(.middle)
          .fixedSize(horizontal: !large, vertical: false)
          .frame(maxWidth: large ? 120 : nil, alignment: .trailing)
      }
    }
    .padding(.vertical, 6)
    .frame(minHeight: 44)
    .foregroundStyle(.primary)
    .contentShape(.rect)
  }

  private func previousText(_ text: (LinkPreview, LinkPreviewSummary) -> Text?) -> [(text: Text?, opacity: Double)] {
    change?.previous.map { (text($0.preview, LinkPreviewSummary($0.preview)), $0.opacity) } ?? []
  }

  private static func title(_ preview: LinkPreview, _ summary: LinkPreviewSummary) -> Text {
    if summary.isPending {
      // What the URL says it is: `acme/widget #1240`, `@handle`, YouTube.
      if case let .github(link)? = preview.richSource, link.kind == .repository {
        return Text(verbatim: link.repository).foregroundStyle(.tertiary)
      }
      let name = [summary.site, summary.reference].compactMap { $0 }.joined(separator: " ")
      return Text(verbatim: name.isEmpty ? (summary.title ?? "") : name).foregroundStyle(.tertiary)
    }
    if let text = summary.text {
      return Text("\(Text(verbatim: summary.name ?? summary.site).fontWeight(.semibold)) \(Text(verbatim: text).foregroundStyle(.secondary))")
    }
    let title = Text(verbatim: summary.title ?? summary.site)
    return summary.isPlain ? title.foregroundStyle(.secondary) : title.fontWeight(.medium)
  }

  /// One quiet fact: GitHub's state in its colour, a commit's diff, a
  /// repository's stars, or where the link lives.
  private static func trailing(_ preview: LinkPreview, _ summary: LinkPreviewSummary) -> Text? {
    switch preview.display {
    case .pending:
      if case let .github(link)? = preview.richSource { return Text(verbatim: LinkPreview.kindName(link.kind)) }
      return summary.title.map { Text(verbatim: $0) }
    case let .github(_, details, _):
      if let state = details.state {
        return Text(verbatim: state.rawValue).fontWeight(.semibold).foregroundStyle(LinkPreviewSummary.stateColor(state))
      }
      switch details.kind {
      case .commit:
        if let additions = details.additions, let deletions = details.deletions { return Text(verbatim: "+\(additions) −\(deletions)") }
        return details.author.map { Text(verbatim: $0) }
      case .repository: return LinkPreview.repositoryFacts(details).map { Text(verbatim: $0) }
      default: return nil
      }
    case let .video(_, _, site): return Text(verbatim: site ?? preview.domain)
    case let .page(_, site, _): return Text(verbatim: site ?? preview.domain)
    case .post: return nil
    case .plain:
      return summary.site.isEmpty ? nil : Text(verbatim: summary.site)
    }
  }
}

/// The hold preview card's body for a link without a picture: its favicon,
/// a quiet site line, a title of up to two lines, and one line of facts.
private struct LinkPreviewDetail: View {
  let preview: LinkPreview
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @ScaledMetric(relativeTo: .subheadline) private var scaledIcon: CGFloat = LinkPreviewEntry.iconSide

  private var large: Bool { dynamicTypeSize.isAccessibilitySize }
  private var icon: CGFloat { min(scaledIcon, LinkPreviewEntry.maximumIconSide) }

  var body: some View {
    let summary = LinkPreviewSummary(preview)
    HStack(alignment: .center, spacing: TranscriptMetrics.standard) {
      LinkPreviewFavicon(preview: preview, side: icon)
        .frame(width: icon, height: icon)
      VStack(alignment: .leading, spacing: 1) {
        siteLine(summary)
        if let text = summary.text {
          Text(text)
            .font(.subheadline)
            .lineLimit(large ? 4 : 2)
        } else if let title = summary.title {
          Text(title)
            .font(summary.isPending || summary.isPlain ? .subheadline : .subheadline.weight(.semibold))
            .foregroundStyle(summary.isPending ? .tertiary : summary.isPlain ? .secondary : .primary)
            .lineLimit(large ? 3 : 2)
        }
        if let facts = summary.facts {
          facts
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(large ? 2 : 1)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.horizontal, TranscriptMetrics.standard)
    .padding(.vertical, 14)
    .foregroundStyle(.primary)
  }

  /// The author or site, and a quieter reference.
  private func siteLine(_ summary: LinkPreviewSummary) -> some View {
    HStack(spacing: 4) {
      if let name = summary.name {
        Text(name).fontWeight(.semibold).foregroundStyle(.primary).lineLimit(1).layoutPriority(1)
      }
      if !summary.site.isEmpty {
        Text(summary.site).lineLimit(1).truncationMode(.middle)
      }
      if let reference = summary.reference {
        // `.font(nil)` would reset the reference to body size: only a SHA
        // changes face, and it keeps the caption's size.
        Text(reference)
          .fontDesign(summary.referenceIsCode ? .monospaced : nil)
          .foregroundStyle(.tertiary)
          .lineLimit(1)
          .fixedSize()
      }
    }
    .font(.caption)
    .foregroundStyle(.secondary)
  }
}

/// A card row's leading mark: GitHub's state glyph in its colour, X's mark,
/// or the site's own icon (the globe until it arrives).
private struct LinkPreviewFavicon: View {
  let preview: LinkPreview
  let side: CGFloat
  var change: LinkPreviewRowPresentation.Change? = nil
  var progress: Double = 1

  var body: some View {
    Group {
      if let mark = Self.gitHubMark(preview) {
        Image(systemName: mark.symbol)
          .font(.system(size: side * 0.85, weight: .medium))
          .foregroundStyle(markColor(mark.color))
      } else if preview.isXPost {
        Text(verbatim: "𝕏")
          .font(.system(size: side * 0.8, weight: .bold))
          .foregroundStyle(.primary)
      } else {
        SiteIconSlot(icon: preview.icon, side: side, scales: false)
          .opacity(iconOpacity)
          .overlay {
            if progress < 1, let change {
              ForEach(Array(change.previous.enumerated()), id: \.offset) { _, layer in
                if layer.preview.icon != preview.icon {
                  SiteIconSlot(icon: layer.preview.icon, side: side, scales: false)
                    .opacity(layer.opacity * (1 - progress))
                }
              }
            }
          }
      }
    }
    .frame(width: side, height: side)
    .accessibilityHidden(true)
  }

  private var iconOpacity: Double {
    let shared = change?.previous.filter { $0.preview.icon == preview.icon }.reduce(0) { $0 + $1.opacity } ?? 0
    return progress + shared * (1 - progress)
  }

  private func markColor(_ target: Color) -> Color {
    guard let previous = change?.previous, !previous.isEmpty, progress < 1 else { return target }
    var color = target
    var weight = progress
    for layer in previous {
      let amount = layer.opacity * (1 - progress)
      guard amount > 0 else { continue }
      color = color.mix(with: Self.gitHubMark(layer.preview)?.color ?? .secondary, by: amount / (weight + amount))
      weight += amount
    }
    return color
  }

  private static func gitHubMark(_ preview: LinkPreview) -> (symbol: String, color: Color)? {
    if case let .github(_, details, _) = preview.display {
      return (symbol(details), details.state.map(LinkPreviewSummary.stateColor) ?? .secondary)
    }
    if case let .github(link)? = preview.richSource {
      return (symbol(GitHubPreview(repository: link.repository, kind: link.kind)), .secondary)
    }
    return nil
  }

  static func symbol(_ details: GitHubPreview) -> String {
    switch (details.kind, details.state) {
    case (.repository, _): "book.closed"
    case (.commit, _): "point.3.connected.trianglepath.dotted"
    case (.pullRequest, .merged?): "arrow.triangle.merge"
    case (.pullRequest, .closed?): "xmark.circle"
    case (.pullRequest, _): "arrow.triangle.pull"
    case (.issue, .completed?): "checkmark.circle"
    case (.issue, .notPlanned?): "slash.circle"
    case (.issue, _): "smallcircle.filled.circle"
    }
  }
}

/// A link's full card, shown over its hold menu: the picture above (a video
/// or a page with an image), the title and site below; or, without a
/// picture, its row with a two-line title.
struct LinkPreviewCard: View {
  let preview: LinkPreview
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  private var large: Bool { dynamicTypeSize.isAccessibilitySize }

  var body: some View {
    let summary = LinkPreviewSummary(preview)
    Group {
      if let image = summary.image {
        media(summary, image: image)
      } else {
        // Without a picture, the entry's row on the card's surface, as
        // Messages draws a link with only an icon.
        LinkPreviewDetail(preview: preview)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .foregroundStyle(.primary)
    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
    .clipShape(.rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
  }

  private func media(_ summary: LinkPreviewSummary, image: LinkPreviewBitmap) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      PictureBand(aspect: summary.isVideo ? 16.0 / 9.0 : 1.91, maxHeight: 240) {
        Color(.tertiarySystemFill)
          .overlay { Image(uiImage: image.image).resizable().scaledToFill() }
          .clipped()
      }
      .overlay {
        if summary.isVideo {
          Image(systemName: "play.fill")
            .font(.title3)
            .foregroundStyle(.white)
            .padding(14)
            .background(.black.opacity(0.4), in: .circle)
        }
      }
      .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        if let title = summary.title {
          Text(title)
            .font(.callout.weight(.semibold))
            .lineLimit(large ? 4 : 2)
        }
        LinkPreviewSiteLine(preview: preview, summary: siteLine(summary))
      }
      .padding(EdgeInsets(top: 10, leading: 14, bottom: 12, trailing: 14))
    }
  }

  /// Under a picture the site line names who made it: the channel, else the site.
  private func siteLine(_ summary: LinkPreviewSummary) -> LinkPreviewSummary {
    guard summary.isVideo, case let .video(_, author?, _) = preview.display else { return summary }
    var line = summary
    line.site = author
    return line
  }

}

/// A picture across the card's whole width at its aspect ratio, at most
/// `maxHeight` tall (cropped, never narrowed, on a wide column).
private struct PictureBand: Layout {
  let aspect: CGFloat
  let maxHeight: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? 320
    return CGSize(width: width, height: min(width / aspect, maxHeight))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for subview in subviews { subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
  }
}

/// A site's icon where the globe sits, in a slot of the same size whether
/// or not it has arrived, so an arrival moves nothing.
/// Rounded like the cards; a dark mark gets a light plate in dark mode, and
/// a light one a dark plate in light mode, so it never vanishes.
struct SiteIconSlot: View {
  let icon: SiteIcon?
  /// Points at the default text size; scales with the slot's font.
  @ScaledMetric private var scaled: CGFloat
  private let fixed: CGFloat?
  private var side: CGFloat { fixed ?? scaled }
  @Environment(\.colorScheme) private var colorScheme

  /// `scales: false` inside a favicon slot that has already scaled.
  init(icon: SiteIcon?, side: CGFloat, scales: Bool = true) {
    self.icon = icon
    _scaled = ScaledMetric(wrappedValue: side, relativeTo: .footnote)
    fixed = scales ? nil : side
  }

  var body: some View {
    ZStack {
      if let icon {
        Image(uiImage: icon.image)
          .resizable()
          .interpolation(.high)
          .background(plate(for: icon.tone))
          .clipShape(.rect(cornerRadius: side * 0.225, style: .continuous))
      } else {
        Image(systemName: "globe").resizable().scaledToFit().foregroundStyle(.secondary)
      }
    }
    .frame(width: side, height: side)
    .accessibilityHidden(true)
  }

  private func plate(for tone: SiteIcon.Tone?) -> Color {
    switch (tone, colorScheme) {
    case (.dark, .dark): Color(white: 0.92)
    case (.light, .light): Color(white: 0.2)
    default: .clear
    }
  }
}
