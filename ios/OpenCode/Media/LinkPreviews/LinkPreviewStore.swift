import ComposableArchitecture
import Foundation
import SwiftUI

/// A link as a card shows it right now.
nonisolated struct LinkPreview: Identifiable, Equatable, Sendable {
  enum Display: Equatable, Sendable {
    /// Rich metadata (X, GitHub, YouTube) is on its way.
    case pending
    case post(author: String, handle: String?, text: String?)
    case page(title: String, site: String?, text: String?)
    case github(title: String, details: GitHubPreview, text: String?)
    case video(title: String, author: String?, site: String?)
    /// The domain and path alone.
    case plain
  }

  var target: LinkPreviewTarget
  var display: Display
  /// The site's icon for a plain or page card; the globe until it arrives,
  /// and when there is none.
  var icon: SiteIcon? = nil
  var image: LinkPreviewBitmap? = nil

  var id: String { target.key }
  var url: URL { target.url }
  var domain: String { LinkPreviewPolicy.displayHost(url) }
  var path: String { url.path.count > 1 ? url.path : "" }
  var loadsMetadata: Bool { target.loadsMetadata }
  var richSource: RichLinkSource? { RichLinkSource(url) }

  var isXPost: Bool {
    if case .xPost = target { true } else { false }
  }

  /// The author's handle: oEmbed's once loaded, else the URL's, except for
  /// `x.com/i/status/…`, whose `i` is no one's.
  var handle: String? {
    if case let .post(_, handle?, _) = display { return handle }
    if case let .xPost(handle, _) = target, handle != "i" { return handle }
    return nil
  }

  /// What the link shows, in reading order: VoiceOver reads it as seen.
  var accessibilityLabel: String {
    let parts: [String?]
    switch display {
    case let .post(author, _, text): parts = [author, text, domain]
    case let .page(title, site, _): parts = [title, site ?? domain]
    case let .github(title, details, text):
      switch details.kind {
      case .repository:
        // Its title is its caption: say it once, then its stars and language.
        parts = [details.caption, Self.repositoryFacts(details)]
      case .issue, .pullRequest:
        parts = [details.caption, details.state?.rawValue, title]
      case .commit:
        parts = [details.caption, title, details.additions.flatMap { a in details.deletions.map { "+\(a) −\($0)" } } ?? details.author]
      }
    case let .video(title, _, site): parts = [title, site ?? domain, "Video"]
    case .pending:
      switch richSource {
      case let .github(link)?: parts = [link.caption, Self.kindName(link.kind), domain]
      case .youtube?: parts = ["YouTube", "Video"]
      case nil: parts = [handle.map { "@\($0)" }, "Post", domain]
      }
    case .plain:
      if isXPost { parts = ["Post unavailable", handle.map { "@\($0)" }, domain] }
      else if let title = Self.readableTitle(of: url) { parts = [title, domain] }
      else { parts = [domain] }
    }
    return parts.compactMap { $0 }.joined(separator: ", ")
  }

  /// What a GitHub link is, before its metadata arrives.
  nonisolated static func kindName(_ kind: GitHubLink.Kind) -> String {
    switch kind {
    case .repository: "Repository"
    case .issue: "Issue"
    case .pullRequest: "Pull request"
    case .commit: "Commit"
    }
  }

  /// A repository's stars and language, as its facts read.
  nonisolated static func repositoryFacts(_ details: GitHubPreview) -> String? {
    let parts = [details.stars.map { "★ \($0.formatted(.number.notation(.compactName)))" }, details.language].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  /// A link without metadata, named from its path: `/guides/background-transfers`
  /// reads “Background transfers”, `/incidents/42` “Incidents 42”, an index
  /// page its folder. Nil when the path names nothing readable (a hash, an ID).
  nonisolated static func readableTitle(of url: URL) -> String? {
    var parts = url.pathComponents.filter { $0 != "/" }.map { $0.removingPercentEncoding ?? $0 }
    func words(_ part: String) -> String {
      part.replacing(/\.(html?|php|aspx?|md)$/.ignoresCase(), with: "")
        .replacing(/[-_+.]+/, with: " ")
        .trimmingCharacters(in: .whitespaces)
    }
    while let last = parts.last, ["index", "readme", ""].contains(words(last).lowercased()) { parts.removeLast() }
    guard let last = parts.last else { return nil }
    var title = words(last)
    if title.allSatisfy(\.isNumber), parts.count > 1 {
      title = (words(parts[parts.count - 2]) + " " + title).trimmingCharacters(in: .whitespaces)
    }
    let letters = title.filter(\.isLetter).count
    let ideographic = title.unicodeScalars.contains { $0.properties.isIdeographic }
    // A single token mixing letters and digits is a hash or an ID, not a name.
    let isToken = !title.contains(" ") && title.contains(where: \.isNumber)
    guard letters >= (ideographic ? 1 : 3), title.count <= 80, !isToken else { return nil }
    return title.prefix(1).uppercased() + title.dropFirst()
  }

  init(target: LinkPreviewTarget, result: LinkPreviewResult?, icon: SiteIcon? = nil) {
    self.target = target
    self.icon = icon
    switch (target, result) {
    case let (_, .loaded(metadata)) where metadata.kind == .github && metadata.github != nil:
      display = .github(title: metadata.title, details: metadata.github!, text: metadata.text)
    case let (_, .loaded(metadata)) where metadata.kind == .video:
      display = .video(title: metadata.title, author: metadata.text, site: metadata.site)
    case let (_, .loaded(metadata)) where metadata.kind == .post:
      display = .post(author: metadata.title, handle: metadata.handle, text: metadata.text)
    case let (_, .loaded(metadata)):
      display = .page(title: metadata.title, site: metadata.site, text: metadata.text)
    case (_, nil) where target.loadsMetadata:
      display = .pending
    default:
      display = .plain
    }
  }
}

/// Work the network path set aside: the rows waiting on each key, its retry budget when the path
/// comes back, and the most recent `limit` keys only.
nonisolated struct DeferredRetries<Payload> {
  struct Entry {
    var payload: Payload
    var rows: Set<String>
  }

  let limit: Int
  let retryLimit: Int
  private var entries: [String: Entry] = [:]
  private var order: [String] = []
  private var retries: [String: Int] = [:]

  /// A snapshot, safe to walk while retrying.
  var all: [String: Entry] { entries }

  func contains(_ key: String) -> Bool { entries[key] != nil }

  /// Sets `key` aside for a later retry, with every row waiting on it.
  mutating func record(_ key: String, payload: Payload, rows: Set<String>) {
    guard !rows.isEmpty else { return }
    if entries[key] == nil {
      order.append(key)
      while order.count > limit { entries.removeValue(forKey: order.removeFirst()) }
    }
    var entry = entries[key] ?? Entry(payload: payload, rows: [])
    entry.payload = payload
    entry.rows.formUnion(rows)
    entries[key] = entry
  }

  /// The key answered: nothing left to retry for it.
  mutating func clear(_ key: String) {
    retries.removeValue(forKey: key)
    guard entries.removeValue(forKey: key) != nil else { return }
    order.removeAll { $0 == key }
  }

  /// Another try when the path comes back, unless its retries are spent: then it is forgotten.
  mutating func retry(_ key: String) -> Bool {
    let attempts = retries[key, default: 0]
    guard attempts < retryLimit else {
      entries.removeValue(forKey: key)
      return false
    }
    retries[key] = attempts + 1
    return true
  }
}

nonisolated extension DeferredRetries where Payload == Void {
  /// A key with nothing to carry: only its rows.
  mutating func record(_ key: String, rows: Set<String>) {
    record(key, payload: (), rows: rows)
  }
}

/// The transcript list's link previews: which links each finished reply
/// names, what is known about them, and which rows to reload when an
/// answer arrives. Not observed: a row redraws by being reloaded, as a
/// reconfigured hosting cell can keep painting its old surface.
@MainActor
final class LinkPreviewStore {
  static let maximumDeferredEntries = 64
  static let maximumPathRetries = 3
  /// Replies whose links are remembered; past it, they're found again.
  static let maximumRememberedReplies = 256

  /// Reloads rows (their list identities) once their metadata arrives.
  var onArrival: (([String]) -> Void)?

  private let client: LinkPreviewClient
  private let now: @Sendable () -> Date
  private var results: [String: LinkPreviewResult] = [:]
  private var resultExpires: [String: Date] = [:]
  /// Pictures by link, each decoded only once a card draws it.
  private var bitmaps: [String: LinkPreviewBitmap?] = [:]
  /// Metadata the server supplied with a reply (not sent yet: the seam).
  private var supplied: [String: LinkPreviewMetadata] = [:]
  /// Icons that came with supplied metadata, decoded once.
  private var suppliedIcons: [String: SiteIcon] = [:]
  private var waiting: [String: Set<String>] = [:]
  /// Site icons by registrable domain, and the rows waiting for each.
  private var icons: [String: SiteIconResult] = [:]
  private var waitingIcons: [String: Set<String>] = [:]
  /// Links and icons set aside by the network path, each with the rows waiting on it.
  private var deferredLinks = DeferredRetries<LinkPreviewTarget>(
    limit: LinkPreviewStore.maximumDeferredEntries, retryLimit: LinkPreviewStore.maximumPathRetries
  )
  private var deferredIcons = DeferredRetries<Void>(
    limit: LinkPreviewStore.maximumDeferredEntries, retryLimit: LinkPreviewStore.maximumPathRetries
  )
  private var iconRetryExpires: [String: Date] = [:]
  private var pathTask: Task<Void, Never>?
  /// Bumped for a row when its metadata arrives. A reloaded row's view
  /// values are otherwise unchanged, so SwiftUI would keep its old body.
  private var revisions: [String: Int] = [:]
  private var targetsByEntry: [String: (blocks: [OpenCodeMarkdownBlock], targets: [LinkPreviewTarget])] = [:]
  private var presentations: [String: LinkPreviewRowPresentation] = [:]
  private let memoryWarning = MemoryWarningObserver()

  func presentation(for row: String) -> LinkPreviewRowPresentation {
    if let existing = presentations[row] { return existing }
    let presentation = LinkPreviewRowPresentation()
    presentations[row] = presentation
    return presentation
  }

  init(
    client: LinkPreviewClient? = nil,
    now: @escaping @Sendable () -> Date = Date.init,
    pathUpdates: @escaping @Sendable () -> AsyncStream<NetworkPathMonitor.Snapshot> = { NetworkPathMonitor.shared.updates() },
    notificationCenter: NotificationCenter = .default
  ) {
    @Dependency(\.linkPreviewClient) var live
    self.client = client ?? live
    self.now = now
    memoryWarning.start(center: notificationCenter) { [weak self] in
      MainActor.assumeIsolated { self?.purgeMemory() }
    }
    self.pathTask = Task { @MainActor [weak self] in
      var wasConstrained = false
      for await snapshot in pathUpdates() {
        guard !Task.isCancelled, let self else { return }
        let constrained = !snapshot.isSatisfied || snapshot.isConstrained
        if !constrained, wasConstrained {
          self.retryDeferredOnUnconstrainedPath()
        }
        wasConstrained = constrained
      }
    }
  }

  deinit {
    pathTask?.cancel()
  }

  private func isLoaded(_ result: LinkPreviewResult?) -> Bool {
    if case .loaded = result { true } else { false }
  }

  /// The reply's links, extracted once per finished reply.
  func targets(in blocks: [OpenCodeMarkdownBlock], entryID: String) -> [LinkPreviewTarget] {
    if let cached = targetsByEntry[entryID], cached.blocks == blocks { return cached.targets }
    let targets = LinkPreviewExtractor.targets(in: blocks)
    if targetsByEntry.count >= Self.maximumRememberedReplies { targetsByEntry.removeAll() }
    targetsByEntry[entryID] = (blocks, targets)
    return targets
  }

  /// What a row redraws the same without: decoded pictures and the replies'
  /// remembered links. What rows show (answers, icons, motion) stays.
  func purgeMemory() {
    bitmaps.removeAll()
    targetsByEntry.removeAll()
  }

#if DEBUG
  var retainedCounts: (bitmaps: Int, replies: Int) { (bitmaps.count, targetsByEntry.count) }
#endif

  func preview(for target: LinkPreviewTarget) -> LinkPreview {
    if let metadata = supplied[target.key] {
      return render(target, result: .loaded(metadata), icon: suppliedIcons[target.key] ?? icon(for: target))
    }
    let key = target.key
    let result: LinkPreviewResult?
    if target.loadsMetadata {
      if let cached = client.cached(target) {
        if results[key] != cached { bitmaps[key] = nil }
        results[key] = cached
        result = cached
      } else if let existing = results[key] {
        result = existing
      } else if let stale = client.stale(target) {
        let loaded = LinkPreviewResult.loaded(stale)
        results[key] = loaded
        result = loaded
      } else {
        result = nil
      }
    } else {
      result = .unavailable
    }
    return render(target, result: result, icon: icon(for: target))
  }

  private func render(_ target: LinkPreviewTarget, result: LinkPreviewResult?, icon: SiteIcon?) -> LinkPreview {
    if bitmaps[target.key] == nil, case let .loaded(metadata) = result {
      bitmaps[target.key] = .some(metadata.image.flatMap(LinkPreviewBitmap.init))
    }
    var preview = LinkPreview(target: target, result: result, icon: icon)
    if case .loaded = result {
      preview.image = bitmaps[target.key] ?? nil
    }
    return preview
  }

  /// A web link's icon, if one is known for its registrable domain.
  /// Remembered once drawn, so `appeared` reloads only a row drawn without it.
  private func icon(for target: LinkPreviewTarget) -> SiteIcon? {
    guard case .web = target, let domain = SiteIconDomain.registrable(for: target.url) else { return nil }
    return icon(domain: domain)
  }

  private func icon(domain: String) -> SiteIcon? {
    if icons[domain] == nil, let cached = client.cachedIcon(domain), cached != .deferred {
      icons[domain] = cached
    }
    guard case let .icon(icon)? = icons[domain] else { return nil }
    return icon
  }

  /// A link's site icon in reply text (Link Icons), from the same caches as
  /// the cards: nil for a link `LinkPreviewPolicy` refuses, and until it arrives.
  func inlineIcon(for url: URL) -> SiteIcon? {
    guard let target = LinkPreviewTarget(url) else { return nil }
    if let supplied = suppliedIcons[target.key] { return supplied }
    guard let domain = SiteIconDomain.registrable(for: target.url) else { return nil }
    return icon(domain: domain)
  }

  /// Links drawn in `row`'s text: each domain's icon is asked for once, as
  /// for the cards, and its arrival reloads the row.
  func inlineLinksAppeared(_ urls: [URL], row: String) {
    for url in urls {
      guard let target = LinkPreviewTarget(url) else { continue }
      appearedIcon(for: target, row: row)
    }
  }

  /// A link came into view in `row`: the first view of a rich link fetches
  /// it, and of a web link its site's icon. A post draws X's mark itself.
  func appeared(_ target: LinkPreviewTarget, row: String) {
    let key = target.key
    let currentTime = now()
    // An expired failure keeps showing as plain while it's retried below;
    // only an answer that changes something reloads the row.
    if case .web = target {
      appearedIcon(for: target, row: row)
    }
    guard target.loadsMetadata, supplied[key] == nil else { return }
    if let cached = client.cached(target) {
      let changed = results[key] != cached
      results[key] = cached
      // Another row loaded it after this one was drawn: redraw this one.
      if changed { bitmaps[key] = nil; arrived([row]) }
      // Keep the loader's expiry authoritative rather than pinning this
      // cached value for the lifetime of an open transcript.
      return
    }
    if results[key] == nil, let stale = client.stale(target) {
      results[key] = .loaded(stale)
    }
    if results[key] != nil, let expiry = resultExpires[key], expiry > currentTime {
      if results[key] == .deferred || deferredLinks.contains(key) {
        deferredLinks.record(key, payload: target, rows: [row])
      }
      return
    }
    let isLoading = waiting[key] != nil
    waiting[key, default: []].insert(row)
    guard !isLoading else { return }
    Task { [client, now] in
      let result = await client.load(target)
      let rows = self.waiting.removeValue(forKey: key) ?? []
      if result == .deferred {
        self.deferredLinks.record(key, payload: target, rows: rows)
      } else {
        self.deferredLinks.clear(key)
      }
      // A record kept on disk reaches memory inside the load: show it while it
      // revalidates, rather than dropping a rich card back to a plain link.
      if self.results[key] == nil, let stale = client.stale(target) {
        self.results[key] = .loaded(stale)
        self.bitmaps[key] = nil
        self.arrived(rows)
      }
      if result == .deferred, self.isLoaded(self.results[key]) {
        // Stale-while-revalidate: keep the last good rich metadata when a
        // refresh fails while offline, rate-limited, or on a 5xx response.
        self.resultExpires[key] = now() + 30
        return
      }
      let changed = self.results[key] != result
      self.results[key] = result
      if changed { self.bitmaps[key] = nil }
      // A new appearance may retry a transient failure. Never schedule a
      // retry from the arrival reload itself or poll an offscreen card.
      let lifetime: TimeInterval = result == .deferred
        ? 30
        : LinkPreviewLoader.freshLifetime(source: RichLinkSource(target.url))
      self.resultExpires[key] = now() + lifetime
      guard changed else { return }
      self.arrived(rows)
    }
  }

  /// Reloads rows whose links changed; the bumped revision redraws them.
  private func arrived(_ rows: Set<String>) {
    for row in rows { revisions[row, default: 0] += 1 }
    onArrival?(rows.sorted())
  }

  /// One request per domain however many cards show it. Only an icon that
  /// arrives reloads its rows; a missing one leaves the globe in place.
  private func appearedIcon(for target: LinkPreviewTarget, row: String) {
    guard suppliedIcons[target.key] == nil, let domain = SiteIconDomain.registrable(for: target.url),
          icons[domain] == nil
    else { return }
    if let cached = client.cachedIcon(domain), cached != .deferred {
      icons[domain] = cached
      deferredIcons.clear(domain)
      iconRetryExpires.removeValue(forKey: domain)
      // Cached since this row was drawn: show it.
      if case .icon = cached { arrived([row]) }
      return
    }
    if let expiry = iconRetryExpires[domain], expiry > now() {
      deferredIcons.record(domain, rows: [row])
      return
    }
    loadIcon(domain: domain, rows: [row])
  }

  private func loadIcon(domain: String, rows: Set<String>) {
    let isLoading = waitingIcons[domain] != nil
    waitingIcons[domain, default: []].formUnion(rows)
    guard !isLoading else { return }
    Task { [client, now] in
      let result = await client.loadIcon(domain)
      let waitingRows = self.waitingIcons.removeValue(forKey: domain) ?? []
      if result == .deferred {
        self.iconRetryExpires[domain] = now() + 30
        self.deferredIcons.record(domain, rows: waitingRows)
        return
      }
      self.deferredIcons.clear(domain)
      self.iconRetryExpires.removeValue(forKey: domain)
      self.icons[domain] = result
      guard case .icon = result else { return }
      self.arrived(waitingRows)
    }
  }

  /// Retries visible/appeared deferred previews and site icons (bounded by
  /// `maximumPathRetries`) when the network path becomes unconstrained.
  func retryDeferredOnUnconstrainedPath() {
    for (key, entry) in deferredLinks.all {
      guard deferredLinks.retry(key) else { continue }
      resultExpires.removeValue(forKey: key)
      for row in entry.rows {
        appeared(entry.payload, row: row)
      }
    }

    for (domain, entry) in deferredIcons.all {
      guard deferredIcons.retry(domain) else { continue }
      iconRetryExpires.removeValue(forKey: domain)
      loadIcon(domain: domain, rows: entry.rows)
    }
  }

  func revision(of row: String) -> Int { revisions[row] ?? 0 }

  /// Metadata the server sent with a reply (`metadata.links`, proposed):
  /// shown without any fetch from the phone. Its icon, if usable, is the
  /// card's, and the icon service isn't asked.
  func supply(_ metadata: LinkPreviewMetadata, for url: URL) {
    guard let target = LinkPreviewTarget(url) else { return }
    supplied[target.key] = metadata
    bitmaps[target.key] = nil
    suppliedIcons[target.key] = metadata.icon.flatMap(SiteIcon.init(dataURL:))
  }
}

extension EnvironmentValues {
  @Entry var linkPreviewStore: LinkPreviewStore?
  /// The row's `LinkPreviewStore.revision(of:)`, set when it's configured.
  @Entry var linkPreviewRevision = 0
}
