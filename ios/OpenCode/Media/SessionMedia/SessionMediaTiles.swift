import AVFoundation
import Synchronization
import SwiftUI
import UIKit

// MARK: - Months

/// The Media tab's months, newest first: each item goes under the month its
/// message was sent in (OpenCode IDs carry their time). An item with no time
/// of its own (an app-made ID) joins the month of the item before it.
nonisolated struct SessionMediaMonth: Equatable, Sendable, Identifiable {
  /// `yyyy-MM`, or `undated` when nothing before it had a time either.
  var id: String
  var title: String
  var items: [SessionMediaItem]

  static func group(_ items: [SessionMediaItem], now: Date, calendar: Calendar = .current) -> [SessionMediaMonth] {
    var months: [SessionMediaMonth] = []
    var last: (id: String, title: String)?
    for item in items {
      let key: (id: String, title: String)
      if let date = TranscriptTimeStamps.date(ofID: item.rowID, now: now) {
        key = (identifier(date, calendar: calendar), title(date, now: now, calendar: calendar))
      } else {
        key = last ?? ("undated", "Earlier")
      }
      last = key
      if months.last?.id == key.id {
        months[months.count - 1].items.append(item)
      } else {
        months.append(SessionMediaMonth(id: key.id, title: key.title, items: [item]))
      }
    }
    return months
  }

  private static func identifier(_ date: Date, calendar: Calendar) -> String {
    let parts = calendar.dateComponents([.year, .month], from: date)
    return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
  }

  /// “This Month”, a month this year by name (“September”), else with its
  /// year (“December 2025”).
  static func title(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
    if calendar.isDate(date, equalTo: now, toGranularity: .month) { return "This Month" }
    let style: Date.FormatStyle = calendar.isDate(date, equalTo: now, toGranularity: .year)
      ? .dateTime.month(.wide)
      : .dateTime.month(.wide).year()
    return date.formatted(style.locale(calendar.locale ?? .current))
  }
}

// MARK: - Tile previews

/// A tile's picture and length: an image file's own pixels, a video's first
/// frame, and a video's or voice note's duration.
nonisolated struct SessionMediaTilePreview: Sendable {
  var image: UIImage?
  var duration: TimeInterval?
}

/// Reads tile previews for media files, one file at a time (a video's frame
/// and length come from the video itself), each once per run. Only files in
/// the session's folder are read: an outside path boots another server
/// location, so it's read only when opened. Nothing is read on a constrained
/// path (Low Data Mode).
nonisolated enum SessionMediaTileLoader {
  /// Long-edge pixels of a tile picture: three columns at 3× is about 400.
  static let tilePixels = 480
  /// An image or a video that can't stream is downloaded whole only up to this.
  static let downloadLimit: Int64 = 25 * 1024 * 1024

  private static let queue = CoalescedReadQueue<SessionMediaTilePreview, Never>()
  private static let cache = Mutex<[String: SessionMediaTilePreview]>([:])

  /// By the file itself: two sessions in different folders can both name
  /// `docs/render.png`.
  static func key(_ reference: AgentFileReference, server: OpenCodeServer, directory: String?) -> String {
    server.persistenceID + "|" + (reference.target(in: directory)?.absolutePath ?? reference.path)
  }

  /// What's been read, from memory only.
  static func cached(_ reference: AgentFileReference, server: OpenCodeServer, directory: String?) -> SessionMediaTilePreview? {
    cache.withLock { $0[key(reference, server: server, directory: directory)] }
  }

  /// Keeps `preview` for `reference` as if it had been read (tests).
  static func remember(_ preview: SessionMediaTilePreview?, for reference: AgentFileReference, server: OpenCodeServer, directory: String?) {
    cache.withLock { $0[key(reference, server: server, directory: directory)] = preview }
  }

  /// Whether a tile may read `reference` at all.
  static func reads(_ reference: AgentFileReference, directory: String?) -> Bool {
    guard reference.kind.isMedia, let target = reference.target(in: directory),
          let folder = directory.flatMap(AgentFileReference.normalized) else { return false }
    return target.location == folder
  }

  static func load(_ reference: AgentFileReference, server: OpenCodeServer, directory: String?) async -> SessionMediaTilePreview? {
    let key = key(reference, server: server, directory: directory)
    if let hit = cache.withLock({ $0[key] }) { return hit }
    guard reads(reference, directory: directory), !NetworkPathMonitor.shared.isConstrained,
          let target = reference.target(in: directory), let request = server.fileReadRequest(target)
    else { return nil }
    let preview = try? await queue.load(key, report: { _ in }) { _ in
      await read(reference, target: target, request: request, server: server)
    }
    guard let preview, !Task.isCancelled else { return nil }
    cache.withLock { $0[key] = preview }
    return preview
  }

  private static func read(
    _ reference: AgentFileReference,
    target: AgentFileReference.Target,
    request: URLRequest,
    server: OpenCodeServer
  ) async -> SessionMediaTilePreview {
    guard let probe = try? await AgentFileLoader.probe(request, server: server) else { return SessionMediaTilePreview() }
    let small = (probe.size ?? .max) <= downloadLimit
    if reference.kind == .image {
      guard small else { return SessionMediaTilePreview() }
      let destination = AgentFileLoader.cacheURL(server: server, absolutePath: target.absolutePath, name: reference.name)
      guard let url = try? await AgentFileLoader.download(request, to: destination, server: server, progress: { _, _ in }) else {
        return SessionMediaTilePreview()
      }
      return SessionMediaTilePreview(image: ImageDownsampling.viewerImage(contentsOf: url, maxPixels: tilePixels * tilePixels))
    }
    // Video and audio: a streamed asset reads only the bytes it needs.
    var loader: StreamingFileLoader?
    defer { loader?.invalidate() }
    let asset: AVURLAsset
    if probe.supportsRanges {
      loader = StreamingFileLoader(request: request, server: server, mime: probe.mime, fileName: reference.name)
      guard let streamed = loader?.makeAsset() else { return SessionMediaTilePreview() }
      asset = streamed
    } else {
      guard small else { return SessionMediaTilePreview() }
      let destination = AgentFileLoader.cacheURL(server: server, absolutePath: target.absolutePath, name: reference.name)
      guard let url = try? await AgentFileLoader.download(request, to: destination, server: server, progress: { _, _ in }) else {
        return SessionMediaTilePreview()
      }
      asset = AVURLAsset(url: url)
    }
    let seconds = (try? await asset.load(.duration)).map(CMTimeGetSeconds).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    guard reference.kind == .video else { return SessionMediaTilePreview(duration: seconds) }
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: tilePixels, height: tilePixels)
    let frame = try? await generator.image(at: CMTime(seconds: min(1, (seconds ?? 0) / 2), preferredTimescale: 600)).image
    return SessionMediaTilePreview(image: frame.map { UIImage(cgImage: $0) }, duration: seconds)
  }

  /// “0:08”, “12:04”, “1:02:03”.
  static func durationText(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds.rounded()))
    let (hours, minutes, rest) = (total / 3600, total / 60 % 60, total % 60)
    return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
  }
}

// MARK: - Tile

/// One square of the Media grid: the picture where there is one (a held
/// image's thumbnail, an image file's pixels, a video's frame), a video's
/// play badge and length, and for audio its own tile: a waveform drawn from
/// its name over a tint, with a note badge and length. Never glass.
struct SessionMediaTile: View {
  let item: SessionMediaItem
  let server: OpenCodeServer
  let directory: String?
  var isPressed = false
  @State private var preview: SessionMediaTilePreview?
  @State private var loadedThumbnail: UIImage?

  static let cornerRadius: CGFloat = 4

  private var reference: AgentFileReference? {
    if case let .file(reference) = item.mediaPage { return reference }
    return nil
  }

  private var kind: AgentFileReference.Kind {
    reference?.kind ?? .image
  }

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
    let shown = preview ?? reference.flatMap { SessionMediaTileLoader.cached($0, server: server, directory: directory) }
    Color.clear
      .aspectRatio(1, contentMode: .fit)
      .overlay { picture(shown) }
      .overlay(alignment: .bottomLeading) { badge(shown) }
      .overlay { if isPressed { Color.black.opacity(0.18) } }
      .background(Color(.secondarySystemFill))
      .clipShape(shape)
      .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
      .contentShape(shape)
      .background {
        if let reference { Color.clear.mediaZoomSource(id: reference.zoomSourceID, cornerRadius: Self.cornerRadius) }
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(SessionMediaCard.title(of: item))
      .accessibilityValue(accessibilityValue(shown))
      .accessibilityAddTraits(kind == .audio ? .isButton : [.isButton, .isImage])
      .task(id: item.id) { await load() }
  }

  @ViewBuilder
  private func picture(_ shown: SessionMediaTilePreview?) -> some View {
    switch item.mediaPage {
    case let .image(attachment):
      if let image = loadedThumbnail ?? MediaReferenceResolver.thumbnail(for: attachment) {
        // The viewer flies out of this view and back into it.
        MediaThumbnail(image: image, ids: [attachment.id], cornerRadius: Self.cornerRadius)
      } else if attachment.isUnavailable {
        glyph("exclamationmark.triangle")
      } else {
        ProgressView().controlSize(.small)
      }
    case .file:
      if kind == .audio {
        SessionMediaAudioArt(seed: item.id)
      } else if let image = shown?.image {
        Image(uiImage: image).resizable().scaledToFill()
      } else {
        glyph(kind == .video ? "play.fill" : "photo")
      }
    case nil:
      EmptyView()
    }
  }

  @ViewBuilder
  private func badge(_ shown: SessionMediaTilePreview?) -> some View {
    if kind == .video || kind == .audio {
      HStack(spacing: 3) {
        Image(systemName: kind == .audio ? "music.note" : "play.fill")
          .font(.system(size: 9, weight: .bold))
        if let duration = shown?.duration {
          Text(SessionMediaTileLoader.durationText(duration)).monospacedDigit()
        }
      }
      .font(.caption2.weight(.semibold))
      .dynamicTypeSize(...DynamicTypeSize.xLarge)
      .foregroundStyle(.white)
      .padding(.horizontal, 5)
      .frame(height: 18)
      .background(.black.opacity(0.6), in: .rect(cornerRadius: Self.cornerRadius))
      .padding(5)
    }
  }

  private func glyph(_ name: String) -> some View {
    Image(systemName: name)
      .font(.title2)
      .foregroundStyle(.secondary)
  }

  private func accessibilityValue(_ shown: SessionMediaTilePreview?) -> String {
    let what = switch kind {
    case .video: "Video"
    case .audio: "Audio"
    default: "Image"
    }
    return [what, shown?.duration.map(SessionMediaTileLoader.durationText)].compactMap { $0 }.joined(separator: ", ")
  }

  private func load() async {
    switch item.mediaPage {
    case let .image(attachment):
      guard MediaReferenceResolver.thumbnail(for: attachment) == nil, !attachment.isUnavailable,
            case let .success(image) = await MediaReferenceResolver.loadImage(server: server, attachment: attachment)
      else { return }
      loadedThumbnail = image
    case let .file(reference):
      guard preview == nil else { return }
      preview = await SessionMediaTileLoader.load(reference, server: server, directory: directory)
    case nil:
      break
    }
  }
}

/// An audio tile's own art: bars of a still waveform over a deep tint, both
/// drawn the same for the same file.
private struct SessionMediaAudioArt: View {
  let seed: String

  private var hash: UInt64 { UInt64(truncatingIfNeeded: seed.utf8.reduce(5381) { ($0 &* 33) &+ Int($1) }) }

  /// One of a few deep tints, the same for the same file.
  private var tint: (Color, Color) {
    let tints: [(Color, Color)] = [
      (Color(red: 0.36, green: 0.27, blue: 0.75), Color(red: 0.18, green: 0.13, blue: 0.42)),
      (Color(red: 0.12, green: 0.45, blue: 0.55), Color(red: 0.05, green: 0.22, blue: 0.30)),
      (Color(red: 0.62, green: 0.25, blue: 0.42), Color(red: 0.32, green: 0.11, blue: 0.22)),
      (Color(red: 0.55, green: 0.38, blue: 0.14), Color(red: 0.28, green: 0.18, blue: 0.06)),
    ]
    return tints[Int(hash % UInt64(tints.count))]
  }

  private var heights: [CGFloat] {
    var state = hash
    return (0..<11).map { index in
      state = state &* 6364136223846793005 &+ 1442695040888963407
      let noise = CGFloat((state >> 33) % 1000) / 1000
      let envelope = sin(CGFloat(index + 1) / 12 * .pi)
      return 0.18 + 0.82 * envelope * (0.45 + 0.55 * noise)
    }
  }

  var body: some View {
    GeometryReader { box in
      let width = box.size.width * 0.66
      let bar = width / 11 * 0.55
      HStack(alignment: .center, spacing: width / 11 * 0.45) {
        ForEach(Array(heights.enumerated()), id: \.offset) { _, height in
          Capsule()
            .fill(.white.opacity(0.9))
            .frame(width: bar, height: box.size.height * 0.46 * height)
        }
      }
      .frame(width: box.size.width, height: box.size.height)
    }
    .background(
      LinearGradient(colors: [tint.0, tint.1], startPoint: .topLeading, endPoint: .bottomTrailing)
    )
    .accessibilityHidden(true)
  }
}

// MARK: - Grid

/// The Media tab as a collection view: a section per month under a pinned
/// header, adaptive square columns at least `minimumTile` wide with tight
/// gutters, hosted tiles, selection through the delegate.
struct SessionMediaGrid: UIViewRepresentable {
  let months: [SessionMediaMonth]
  let server: OpenCodeServer
  let directory: String?
  let footer: String?
  let onSelect: (SessionMediaItem) -> Void

  static let minimumTile: CGFloat = 104
  static let gutter: CGFloat = 3
  static let inset: CGFloat = 8

  /// How many columns fit: as many tiles at least `minimumTile` wide as the
  /// width takes, with gutters between and the insets either side.
  static func columns(width: CGFloat) -> Int {
    max(1, Int((width - 2 * inset + gutter) / (minimumTile + gutter)))
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeUIView(context: Context) -> UICollectionView {
    let coordinator = context.coordinator
    let layout = UICollectionViewCompositionalLayout { _, environment in
      let columns = Self.columns(width: environment.container.effectiveContentSize.width)
      let fraction = 1 / CGFloat(columns)
      let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(fraction), heightDimension: .fractionalHeight(1)))
      let row = NSCollectionLayoutGroup.horizontal(
        layoutSize: .init(
          widthDimension: .fractionalWidth(1),
          heightDimension: .absolute(((environment.container.effectiveContentSize.width - 2 * Self.inset - CGFloat(columns - 1) * Self.gutter) / CGFloat(columns)).rounded(.down))
        ),
        repeatingSubitem: item,
        count: columns
      )
      row.interItemSpacing = .fixed(Self.gutter)
      let section = NSCollectionLayoutSection(group: row)
      section.interGroupSpacing = Self.gutter
      section.contentInsets = .init(top: 0, leading: Self.inset, bottom: 12, trailing: Self.inset)
      let header = NSCollectionLayoutBoundarySupplementaryItem(
        layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(34)),
        elementKind: UICollectionView.elementKindSectionHeader,
        alignment: .top
      )
      header.pinToVisibleBounds = true
      header.zIndex = 2
      section.boundarySupplementaryItems = [header]
      return section
    }
    let configuration = UICollectionViewCompositionalLayoutConfiguration()
    let footer = NSCollectionLayoutBoundarySupplementaryItem(
      layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(44)),
      elementKind: UICollectionView.elementKindSectionFooter,
      alignment: .bottom
    )
    configuration.boundarySupplementaryItems = [footer]
    layout.configuration = configuration
    let collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
    collectionView.backgroundColor = .clear
    collectionView.alwaysBounceVertical = true
    collectionView.contentInset.bottom = 16
    collectionView.accessibilityIdentifier = "session-media-grid"
    collectionView.delegate = coordinator
    coordinator.configure(collectionView)
    coordinator.update(self, animated: false)
    return collectionView
  }

  func updateUIView(_ collectionView: UICollectionView, context: Context) {
    context.coordinator.update(self, animated: collectionView.window != nil)
  }

  @MainActor
  final class Coordinator: NSObject, UICollectionViewDelegate {
    private var dataSource: UICollectionViewDiffableDataSource<String, String>?
    private var months: [SessionMediaMonth] = []
    private var itemsByID: [String: SessionMediaItem] = [:]
    private var footer: String?
    private var server: OpenCodeServer?
    private var directory: String?
    private var onSelect: (SessionMediaItem) -> Void = { _ in }

    func configure(_ collectionView: UICollectionView) {
      let cell = UICollectionView.CellRegistration<UICollectionViewCell, String> { [weak self] cell, _, id in
        guard let self, let item = self.itemsByID[id], let server = self.server else { return }
        let directory = self.directory
        cell.configurationUpdateHandler = { cell, state in
          cell.contentConfiguration = UIHostingConfiguration {
            SessionMediaTile(item: item, server: server, directory: directory, isPressed: state.isHighlighted)
          }
          .margins(.all, 0)
        }
        cell.isAccessibilityElement = false
        cell.accessibilityIdentifier = "session-media-tile"
      }
      let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
        elementKind: UICollectionView.elementKindSectionHeader
      ) { [weak self] view, _, indexPath in
        var content = UIListContentConfiguration.header()
        content.text = self?.months[safe: indexPath.section]?.title
        // Quiet, like the model picker's section headers: footnote, secondary.
        content.textProperties.font = .preferredFont(forTextStyle: .footnote).withWeight(.medium)
        content.textProperties.adjustsFontForContentSizeCategory = true
        content.textProperties.color = .secondaryLabel
        content.directionalLayoutMargins = .init(top: 10, leading: 10, bottom: 6, trailing: 10)
        view.contentConfiguration = content
        // Pinned, it covers the tiles scrolling under it.
        var background = UIBackgroundConfiguration.clear()
        background.backgroundColor = .systemBackground.withAlphaComponent(0.92)
        view.backgroundConfiguration = background
        view.accessibilityTraits.insert(.header)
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
      let dataSource = UICollectionViewDiffableDataSource<String, String>(collectionView: collectionView) { collectionView, indexPath, id in
        collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
      }
      dataSource.supplementaryViewProvider = { collectionView, kind, indexPath in
        kind == UICollectionView.elementKindSectionHeader
          ? collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
          : collectionView.dequeueConfiguredReusableSupplementary(using: footer, for: indexPath)
      }
      self.dataSource = dataSource
    }

    func update(_ grid: SessionMediaGrid, animated: Bool) {
      onSelect = grid.onSelect
      server = grid.server
      directory = grid.directory
      let items = grid.months.flatMap(\.items)
      let next = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      let changed = items.map(\.id).filter { id in itemsByID[id].map { $0 != next[id] } ?? false }
      guard grid.months != months || footer != grid.footer else { return }
      let structural = Self.shape(grid.months) != Self.shape(months)
      months = grid.months
      itemsByID = next
      footer = grid.footer
      var snapshot = NSDiffableDataSourceSnapshot<String, String>()
      for month in grid.months {
        snapshot.appendSections([month.id])
        snapshot.appendItems(month.items.map(\.id), toSection: month.id)
      }
      snapshot.reconfigureItems(changed)
      dataSource?.apply(snapshot, animatingDifferences: animated && structural)
    }

    /// The sections and their items' order, without the items' content.
    private static func shape(_ months: [SessionMediaMonth]) -> [String] {
      months.map { month in ([month.id] + month.items.map(\.id)).joined(separator: "|") }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
      collectionView.deselectItem(at: indexPath, animated: true)
      guard let id = dataSource?.itemIdentifier(for: indexPath), let item = itemsByID[id] else { return }
      onSelect(item)
    }
  }
}

private extension UIFont {
  func withWeight(_ weight: UIFont.Weight) -> UIFont {
    let descriptor = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
    return UIFont(descriptor: descriptor, size: pointSize)
  }
}
