import ComposableArchitecture
import SwiftUI
import UIKit

/// Session Media's sheet: Media / Files / Links as pages side by side,
/// swiped between or chosen in the segmented control. Media switches from
/// the toolbar between tiles under month headers and a list (the same items,
/// same order); Files and Links are lists. Media opens the gallery above the
/// sheet, swiping through just the session's images, video and audio; a
/// file opens in the file viewer; a link closes the sheet and opens as a
/// reply's link does.
struct SessionMediaView: View {
  @Bindable var store: StoreOf<SessionMediaFeature>
  /// The session's media, newest first, and the one tapped.
  let onOpenMedia: (_ items: [SessionMediaItem], _ startID: String) -> Void
  let onOpenFile: (AgentFileReference) -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      content
        .safeAreaInset(edge: .top, spacing: 0) { filterBar }
        .navigationTitle("Media")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          // Shown only on Media, like the options button Settings › What’s
          // New puts in its bar; Close stays where QueuedMessagesSheet has it.
          if store.filter == .media {
            ToolbarItem(placement: .topBarLeading) { layoutToggle }
          }
          ToolbarItem(placement: .topBarTrailing) {
            Button(role: .close) { dismiss() }
              .accessibilityIdentifier("session-media-close")
          }
        }
    }
    .modifier(SheetGlassBackground())
    .presentationDetents([.large])
    .presentationDragIndicator(.visible)
    .accessibilityIdentifier("session-media")
    .screenName("Session Media")
    .task { store.send(.task) }
  }

  /// The three tabs as pages side by side, like the photo viewer's pages
  /// (`TranscriptImageViewer`): a swipe follows the finger to the next tab,
  /// and a tap in the segmented control swaps the content on the next frame
  /// (only the control's highlight moves).
  private var content: some View {
    TabView(selection: $store.filter) {
      ForEach(SessionMediaFilter.allCases, id: \.self) { filter in
        page(filter)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .tag(filter)
      }
    }
    .tabViewStyle(.page(indexDisplayMode: .never))
    .ignoresSafeArea(.container, edges: .bottom)
  }

  @ViewBuilder
  private func page(_ filter: SessionMediaFilter) -> some View {
    let items = store.items.filter(filter.includes)
    if items.isEmpty {
      emptyState(filter)
    } else if filter == .media {
      // Media as tiles under month headers or as a list: the same items in
      // the same order. Both stay mounted and the switch only shows one, so
      // it swaps on the next frame (a page swapping its view cross-faded).
      let tiles = store.mediaLayout == .tiles
      ZStack {
        SessionMediaGrid(
          months: store.mediaMonths,
          server: store.server,
          directory: store.directory,
          footer: footerText,
          onSelect: open
        )
        .opacity(tiles ? 1 : 0)
        .allowsHitTesting(tiles)
        .accessibilityHidden(!tiles)
        SessionMediaList(
          items: items,
          server: store.server,
          directory: store.directory,
          footer: footerText,
          isShown: !tiles,
          onSelect: open
        )
        .opacity(tiles ? 0 : 1)
        .allowsHitTesting(!tiles)
        .accessibilityHidden(tiles)
      }
      .animation(nil, value: tiles)
    } else {
      // Files and Links are always lists.
      SessionMediaList(
        items: items,
        server: store.server,
        directory: store.directory,
        footer: footerText,
        onSelect: open
      )
      .id(filter)
    }
  }

  private var filterBar: some View {
    VStack(spacing: 8) {
      Picker("Show", selection: $store.filter) {
        ForEach(SessionMediaFilter.allCases, id: \.self) { filter in
          Text(filter.title)
            .accessibilityValue(Self.countText(store.counts[filter] ?? 0))
            .tag(filter)
        }
      }
      .pickerStyle(.segmented)
      .accessibilityIdentifier("session-media-filter")
      historyStatus
    }
    .padding(.horizontal, 16)
    .padding(.top, 4)
    .padding(.bottom, 8)
  }

  /// Tiles or List for Media, as one bar button: it shows the layout a tap
  /// switches to and says so to VoiceOver. The layout changes at once.
  private var layoutToggle: some View {
    let next: SessionMediaLayout = store.mediaLayout == .tiles ? .list : .tiles
    return Button("Show as \(next.title)", systemImage: next.symbol) {
      // Switching views is instant: no fade between the layouts.
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) { store.mediaLayout = next }
    }
    .labelStyle(.iconOnly)
    .accessibilityValue(store.mediaLayout.title)
    .accessibilityIdentifier("session-media-layout")
  }

  @ViewBuilder
  private var historyStatus: some View {
    switch store.history {
    case .pending, .loading:
      HStack(spacing: 6) {
        ProgressView().controlSize(.mini)
        Text("Looking through earlier messages…")
      }
      .font(.footnote)
      .foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("session-media-loading")
    case .failed:
      HStack(spacing: 8) {
        Text("Couldn’t load earlier messages")
          .foregroundStyle(.secondary)
        Spacer(minLength: 0)
        Button("Try Again") { store.send(.retryTapped) }
          .font(.footnote.weight(.semibold))
          .frame(minHeight: 44)
      }
      .font(.footnote)
    case .truncated, .complete:
      EmptyView()
    }
  }

  private var footerText: String? {
    store.history == .truncated ? "Earlier messages weren’t searched" : nil
  }

  private func emptyState(_ filter: SessionMediaFilter) -> some View {
    let (title, symbol, detail): (String, String, String) = switch filter {
    case .media: ("No Media", "photo.on.rectangle", "Images, videos and audio shared in this session appear here.")
    case .files: ("No Files", "doc", "Documents and pasted text shared in this session appear here.")
    case .links: ("No Links", "link", "Web links shared in this session appear here.")
    }
    return ContentUnavailableView(title, systemImage: symbol, description: Text(detail))
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .accessibilityIdentifier("session-media-empty")
  }

  static func countText(_ count: Int) -> String {
    count == 1 ? "1 item" : "\(count) items"
  }

  // MARK: Opening

  private func open(_ item: SessionMediaItem) {
    if item.mediaPage != nil {
      onOpenMedia(store.mediaItems, item.id)
      return
    }
    switch item.content {
    case let .attachedFile(file):
      if let text = file.text, let summary = file.pasted {
        MediaPresenter.present(sourceID: SessionMediaCard.sourceID(item), isMedia: false, reducesMotion: reduceMotion, screenName: "Pasted Text Viewer") { _ in
          PastedTextViewer(text: text, summary: summary)
        }
      } else if let path = file.path {
        onOpenFile(AgentFileReference(path: path))
      }
    case let .agentFile(reference):
      onOpenFile(reference)
    case let .link(url, _):
      store.send(.linkTapped(url))
    case .image:
      break
    }
  }
}

// MARK: - List

/// A plain, full-width list: flat rows with the system's highlight and
/// separators inset to the text, as a native list draws them; diffable by
/// item, hosted row leaves, selection through the delegate.
private struct SessionMediaList: UIViewRepresentable {
  let items: [SessionMediaItem]
  let server: OpenCodeServer
  let directory: String?
  let footer: String?
  /// Shown, not kept mounted under the tiles: switched to, its rows redraw
  /// with the file pictures the tiles read meanwhile.
  var isShown = true
  let onSelect: (SessionMediaItem) -> Void

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeUIView(context: Context) -> UICollectionView {
    var configuration = UICollectionLayoutListConfiguration(appearance: .plain)
    configuration.showsSeparators = true
    configuration.backgroundColor = .clear
    configuration.footerMode = .supplementary
    // Separators start under the text, past the thumbnail.
    configuration.itemSeparatorHandler = { _, separator in
      var separator = separator
      separator.topSeparatorInsets.leading = SessionMediaCard.textInset
      separator.bottomSeparatorInsets.leading = SessionMediaCard.textInset
      return separator
    }
    let layout = UICollectionViewCompositionalLayout.list(using: configuration)
    let collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
    collectionView.backgroundColor = .clear
    collectionView.alwaysBounceVertical = true
    collectionView.contentInset.bottom = 16
    collectionView.accessibilityIdentifier = "session-media-list"
    collectionView.delegate = context.coordinator
    context.coordinator.configure(collectionView)
    context.coordinator.update(self, animated: false)
    return collectionView
  }

  func updateUIView(_ collectionView: UICollectionView, context: Context) {
    context.coordinator.update(self, animated: collectionView.window != nil)
  }

  @MainActor
  final class Coordinator: NSObject, UICollectionViewDelegate {
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>?
    private var itemsByID: [String: SessionMediaItem] = [:]
    private var order: [String] = []
    private var footer: String?
    private var server: OpenCodeServer?
    private var directory: String?
    private var isShown = true
    private var onSelect: (SessionMediaItem) -> Void = { _ in }

    func configure(_ collectionView: UICollectionView) {
      let cell = UICollectionView.CellRegistration<UICollectionViewListCell, String> { [weak self] cell, _, id in
        guard let self, let item = self.itemsByID[id], let server = self.server else { return }
        let directory = self.directory
        var background = UIBackgroundConfiguration.listCell()
        background.backgroundColor = .clear
        cell.backgroundConfiguration = background
        cell.contentConfiguration = UIHostingConfiguration {
          SessionMediaCard(item: item, server: server, directory: directory)
        }
        .margins(.horizontal, SessionMediaCard.horizontalMargin)
        .margins(.vertical, 8)
        cell.accessibilityIdentifier = "session-media-item"
      }
      let footer = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
        elementKind: UICollectionView.elementKindSectionFooter
      ) { [weak self] view, _, _ in
        var content = UIListContentConfiguration.footer()
        content.text = self?.footer
        content.textProperties.alignment = .center
        view.contentConfiguration = content
        view.backgroundConfiguration = .clear()
      }
      let dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collectionView) { collectionView, indexPath, id in
        collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
      }
      dataSource.supplementaryViewProvider = { collectionView, _, indexPath in
        collectionView.dequeueConfiguredReusableSupplementary(using: footer, for: indexPath)
      }
      self.dataSource = dataSource
    }

    func update(_ list: SessionMediaList, animated: Bool) {
      onSelect = list.onSelect
      server = list.server
      directory = list.directory
      let nextOrder = list.items.map(\.id)
      let next = Dictionary(list.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      var changed = nextOrder.filter { id in itemsByID[id].map { $0 != next[id] } ?? false }
      let revealed = list.isShown && !isShown
      isShown = list.isShown
      // Rows redraw from memory only; the tiles did any reading.
      if revealed { changed = nextOrder.filter { itemsByID[$0] != nil } }
      guard nextOrder != order || !changed.isEmpty || footer != list.footer else { return }
      let footerChanged = footer != list.footer
      itemsByID = next
      footer = list.footer
      var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
      snapshot.appendSections([0])
      snapshot.appendItems(nextOrder, toSection: 0)
      snapshot.reconfigureItems(changed)
      if footerChanged { snapshot.reloadSections([0]) }
      let structural = nextOrder != order
      order = nextOrder
      dataSource?.apply(snapshot, animatingDifferences: animated && structural)
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
      guard let id = dataSource?.itemIdentifier(for: indexPath), let item = itemsByID[id] else { return false }
      return SessionMediaCard.opens(item)
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
      collectionView.deselectItem(at: indexPath, animated: true)
      guard let id = dataSource?.itemIdentifier(for: indexPath), let item = itemsByID[id] else { return }
      onSelect(item)
    }
  }
}

// MARK: - Card

/// One shared thing as a flat list row: a thumbnail or glyph, its name, and
/// what it is and who shared it. Never glass (docs/media.md).
struct SessionMediaCard: View {
  let item: SessionMediaItem
  let server: OpenCodeServer
  /// The session's folder, which a file's relative path resolves in.
  var directory: String? = nil
  @ScaledMetric(relativeTo: .body) private var tileSide: CGFloat = 44

  static let horizontalMargin: CGFloat = 16
  static let spacing: CGFloat = 12
  /// Where the row's text starts at the default text size: the separator's inset.
  static var textInset: CGFloat {
    horizontalMargin + UIFontMetrics(forTextStyle: .body).scaledValue(for: 44) + spacing
  }

  /// What the viewer flies out of for items without a thumbnail of their own.
  static func sourceID(_ item: SessionMediaItem) -> String { "session-media:" + item.id }

  /// Whether a tap opens anything: a sent file with only its bytes on the
  /// server (not a path, not text) opens nowhere, as in the transcript.
  static func opens(_ item: SessionMediaItem) -> Bool {
    guard case let .attachedFile(file) = item.content else { return true }
    return !file.isUnavailable && (file.path != nil || file.text != nil)
  }

  var body: some View {
    HStack(spacing: Self.spacing) {
      leading
        .frame(width: tileSide, height: tileSide)
        .clipShape(.rect(cornerRadius: 8, style: .continuous))
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.body)
          .foregroundStyle(.primary)
          .lineLimit(2)
          .truncationMode(.middle)
        Text(subtitle)
          .font(.footnote)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      if Self.opens(item) {
        Image(systemName: trailingSymbol)
          .font(.footnote.weight(.semibold))
          .foregroundStyle(.tertiary)
          .accessibilityHidden(true)
      }
    }
    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    .contentShape(.rect)
    .mediaZoomSource(id: Self.sourceID(item), cornerRadius: 8)
    // A file page of the gallery flies home under the file viewer's own ID.
    .background {
      if case let .file(reference) = item.mediaPage {
        Color.clear.mediaZoomSource(id: reference.zoomSourceID, cornerRadius: 8)
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(title)
    .accessibilityValue(subtitle)
    .accessibilityAddTraits(Self.opens(item) ? (item.isLink ? .isLink : .isButton) : [])
  }

  @ViewBuilder
  private var leading: some View {
    switch item.content {
    case let .image(attachment):
      SessionMediaThumbnail(attachment: attachment, server: server)
    default:
      if let preview = Self.filePreview(of: item, server: server, directory: directory) {
        // The picture its tile already read: no read of its own.
        Image(uiImage: preview)
          .resizable()
          .scaledToFill()
          .accessibilityHidden(true)
      } else {
        fileGlyph
      }
    }
  }

  /// An image or video file's tile picture, from memory only (the tile reads
  /// it; `SessionMediaTileLoader`). Nil for audio, documents and links, and
  /// for a file whose tile hasn't read it.
  static func filePreview(of item: SessionMediaItem, server: OpenCodeServer, directory: String?) -> UIImage? {
    guard case let .file(reference) = item.mediaPage, reference.kind == .image || reference.kind == .video else { return nil }
    return SessionMediaTileLoader.cached(reference, server: server, directory: directory)?.image
  }

  private var fileGlyph: some View {
    ZStack {
      Color(.tertiarySystemFill)
      Image(systemName: symbol)
        .font(.title3)
        .foregroundStyle(.secondary)
    }
    .accessibilityHidden(true)
  }

  private var symbol: String { Self.symbol(of: item) }

  static func symbol(of item: SessionMediaItem) -> String {
    switch item.content {
    case .image: "photo"
    case let .attachedFile(file): file.text != nil ? "text.alignleft" : file.symbolName
    case let .agentFile(reference): reference.symbolName
    case .link: "link"
    }
  }

  private var trailingSymbol: String {
    switch item.content {
    case let .agentFile(reference) where reference.kind.isTimeBased: "play.fill"
    case .link: "arrow.up.right"
    default: "chevron.right"
    }
  }

  var title: String { Self.title(of: item) }

  static func title(of item: SessionMediaItem) -> String {
    switch item.content {
    case let .image(attachment):
      attachment.name?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? "Image"
    case let .attachedFile(file): file.name
    case let .agentFile(reference): reference.name
    case let .link(url, label): label ?? LinkPreview.readableTitle(of: url) ?? LinkPreviewPolicy.displayHost(url)
    }
  }

  var subtitle: String {
    let kind: String = switch item.content {
    case let .image(attachment): attachment.isUnavailable ? "Media unavailable" : "Image"
    case let .attachedFile(file): file.text != nil ? "Pasted text" : file.typeLabel
    case let .agentFile(reference): reference.typeLabel
    case let .link(url, _): LinkPreviewPolicy.displayHost(url)
    }
    let origin = switch item.origin {
    case .user: "You"
    case .agent: "Agent"
    case .tool: "Tool"
    }
    return "\(kind) · \(origin)"
  }
}

/// An image card's thumbnail, flown out of by the viewer: the shared
/// thumbnail cache at once, else the `media:` blob loaded off the main actor.
private struct SessionMediaThumbnail: View {
  let attachment: OpenCodeImageAttachment
  let server: OpenCodeServer
  @State private var loaded: UIImage?
  @State private var failed = false

  var body: some View {
    let image = loaded ?? MediaReferenceResolver.thumbnail(for: attachment)
    ZStack {
      Color(.tertiarySystemFill)
      if let image {
        MediaThumbnail(image: image, ids: [attachment.id], cornerRadius: 8)
      } else if failed || attachment.isUnavailable {
        Image(systemName: "exclamationmark.triangle")
          .foregroundStyle(.secondary)
      } else {
        ProgressView().controlSize(.small)
      }
    }
    .accessibilityHidden(true)
    .task(id: attachment.mediaHash ?? attachment.id) {
      guard loaded == nil, MediaReferenceResolver.thumbnail(for: attachment) == nil, !attachment.isUnavailable else { return }
      switch await MediaReferenceResolver.loadImage(server: server, attachment: attachment) {
      case let .success(image): loaded = image
      case .failure: failed = true
      }
    }
  }
}
