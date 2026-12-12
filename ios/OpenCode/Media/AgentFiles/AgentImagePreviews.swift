import CryptoKit
import Foundation
import ImageIO
import Observation
import Synchronization
import UIKit

/// Where an image is named: one reply (or one place) that shows it. Each new
/// one rechecks the file, since agents overwrite renders in place.
nonisolated struct AgentImageSighting: Hashable, Sendable {
  var key: AgentImagePreviews.Key
  var occurrence: String

  /// The media ID this thumbnail and its full-screen page share.
  var mediaID: String { "agent-image:\(occurrence)|\(key.path)" }
}

/// The previews of images a reply names (Image Previews, for everyone):
/// each file's shape, then its pixels, shared by every place that shows it.
/// Reads only what's on screen (`AgentImageVisibility`), a few at a time,
/// and lets go of a read nobody is waiting on. Each new place an image is
/// named rechecks it (with the server's validators when it sent any) while
/// the pixels already read stay up; a missing or unreadable image is tried
/// again there too, and a read that failed on the way is retried with
/// backoff while it's on screen.
@MainActor
@Observable
final class AgentImagePreviews {
  static let shared = AgentImagePreviews(
    shouldDeferPrefetch: { NetworkPathMonitor.shared.shouldDeferLargePrefetch }
  )

  /// Above this, the image keeps its file card; the viewer still opens it.
  static let maxBytes = 25 * 1024 * 1024
  /// Reads at once; the rest wait their turn.
  static let concurrentReads = 3
  /// Decoded at most this many pixels on the long side: sharp full screen.
  static let maxPixelSize = 2048
  /// A read nobody waits on stops this long after, so a cell reused
  /// mid-scroll doesn't restart it.
  static let releaseDelay: Duration = .milliseconds(500)
  /// Waits before another try at a read that failed on the way.
  static let retryDelays: [Duration] = [.seconds(2), .seconds(8), .seconds(30)]

  typealias Loader = @Sendable (URLRequest, AgentImageValidators?, @escaping @Sendable (CGSize) -> Void) async throws -> AgentImageResponse
  typealias Decoder = @Sendable (Data) async -> UIImage?
  typealias Sleep = @Sendable (Duration) async throws -> Void
  typealias Prober = @Sendable (URLRequest, String?) async throws -> AgentImageProbeResult

  /// How long an image whose shape isn't known stays out of the layout
  /// before a placeholder stands in. This bounds the blank wait even when
  /// the server sends no header. `testNamedImagesOnASlowLink` measures the
  /// actual probe latency separately from the fixture's response delay.
  static let shapeDeadline: Duration = {
#if DEBUG
    // Lab tests that watch a held image for longer stretch it.
    let arguments = ProcessInfo.processInfo.arguments
    if let index = arguments.firstIndex(of: "-lab-image-shape-deadline-ms"), index + 1 < arguments.count,
       let ms = Int(arguments[index + 1]) {
      return .milliseconds(ms)
    }
#endif
    return .milliseconds(700)
  }()

  nonisolated struct Key: Hashable, Sendable {
    var server: String
    var path: String
  }

  nonisolated enum Phase: Equatable, Sendable {
    /// Not read yet: on screen it waits its turn.
    case waiting
    case loading
    case loaded
    case missing
    /// Too large, or the server couldn't read it: today's card.
    case unavailable
  }

  nonisolated struct Entry: Equatable, Sendable {
    var phase: Phase = .waiting
    /// Display pixels, known from the header, a past read, or the image.
    var size: CGSize?
    /// When the pixels landed, so only an arrival fades in.
    var loadedAt: TimeInterval?
    /// A recheck is under way while what was read before stays up.
    var rechecking = false
    /// The shape is still unknown past `shapeDeadline`: a placeholder at a
    /// guessed shape stands in rather than nothing.
    var overdue = false
  }

  private struct Read {
    var id: Int
    var task: Task<Void, Never>
    /// The sightings it reads for: showing one again doesn't ask twice.
    var sightings: Set<AgentImageSighting>
    var cancelled = false
  }

  private(set) var entries: [Key: Entry] = [:]
  /// Files outside the session's folder, or deferred under Low Data Mode,
  /// that someone tapped to load.
  private(set) var allowed: Set<Key> = []
  /// Keys whose automatic prefetch was deferred or refused under Low Data Mode.
  private(set) var constrained: Set<Key> = []
  /// Observable flag tracking whether the active network path defers prefetches.
  private(set) var isNetworkConstrained = false
  /// Sightings on screen, counted per marker: only these hold pixels.
  private(set) var visible: [AgentImageSighting: Int] = [:]

  static let maximumDeferredKeys = 64
  static let maximumConstrainedRetries = 3

  /// Called before an entry's change reaches any view when it changes the
  /// layout (a shape becoming known, a file turning out missing), so the
  /// list can ease the rows it's in.
  @ObservationIgnored var onLayoutChange: ((Key) -> Void)?
  @ObservationIgnored private var images = NSCache<NSString, UIImage>()
  /// Pixels on screen now: the cache may let go of anything else.
  @ObservationIgnored private var pinned: [Key: UIImage] = [:]
  @ObservationIgnored private var requests: [Key: URLRequest] = [:]
  @ObservationIgnored private var interest: [Key: Int] = [:]
  @ObservationIgnored private var queue: [Key] = []
  /// Markers in view (not just in the margin) per key: their reads go first.
  @ObservationIgnored private var inView: [Key: Int] = [:]
  @ObservationIgnored private var reads: [Key: Read] = [:]
  @ObservationIgnored private var nextReadID = 0
  /// Sightings a read has answered: they don't read again.
  @ObservationIgnored private var fresh: Set<AgentImageSighting> = []
  /// Sightings waiting for a read that starts after they were seen.
  @ObservationIgnored private var unanswered: [Key: Set<AgentImageSighting>] = [:]
  @ObservationIgnored private var validators: [Key: AgentImageValidators] = [:]
  @ObservationIgnored private var failures: [Key: Int] = [:]
  @ObservationIgnored private var retries: [Key: Task<Void, Never>] = [:]
  /// Sightings a failed read didn't answer: the retry reads for them.
  @ObservationIgnored private var retrying: [Key: Set<AgentImageSighting>] = [:]
  @ObservationIgnored private let sizes: AgentImageSizeCache
  @ObservationIgnored private let loader: Loader
  @ObservationIgnored private let prober: Prober
  /// Keys probed this run: each is probed once (a new place rechecks with its read).
  @ObservationIgnored private var probed: Set<Key> = []
  @ObservationIgnored private var deadlines: [Key: Task<Void, Never>] = [:]
  /// Counts what full reads learned about each file's shape (a header, the
  /// whole file, a 404), so a probe that started before never overrides it.
  /// Galleries (a reply's block) that have shown something: they keep it
  /// while an image named later fetches its shape, across cell reloads.
  @ObservationIgnored private var presented: Set<String> = []
  @ObservationIgnored private var presentedOrder: [String] = []
  @ObservationIgnored private var readEvents = 0
  @ObservationIgnored private var lastReadEvent: [Key: Int] = [:]
  @ObservationIgnored private let decoder: Decoder
  @ObservationIgnored private let sleep: Sleep
  @ObservationIgnored private let shouldDeferPrefetch: @Sendable () -> Bool
  @ObservationIgnored private var constrainedOrder: [Key] = []
  @ObservationIgnored private var constrainedRetries: [Key: Int] = [:]
  @ObservationIgnored private var constrainedSightings: [Key: Set<AgentImageSighting>] = [:]
  @ObservationIgnored private var pathTask: Task<Void, Never>?

  init(
    sizes: AgentImageSizeCache = .live,
    loader: @escaping Loader = { request, validators, onSize in
      try await AgentImageDownload.load(request, validators: validators, maxBytes: AgentImagePreviews.maxBytes, onSize: onSize)
    },
    decoder: @escaping Decoder = { await AgentImagePreviews.decode($0, maxPixelSize: AgentImagePreviews.maxPixelSize) },
    sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
    prober: @escaping Prober = { try await AgentImageProbe.load($0, entityTag: $1) },
    shouldDeferPrefetch: @escaping @Sendable () -> Bool = { false },
    pathUpdates: @escaping @Sendable () -> AsyncStream<NetworkPathMonitor.Snapshot> = { NetworkPathMonitor.shared.updates() }
  ) {
    self.sizes = sizes
    self.loader = loader
    self.prober = prober
    self.decoder = decoder
    self.sleep = sleep
    self.shouldDeferPrefetch = shouldDeferPrefetch
    self.isNetworkConstrained = shouldDeferPrefetch()
    images.totalCostLimit = 96 * 1024 * 1024
    self.pathTask = Task { [weak self] in
      var wasConstrained = shouldDeferPrefetch()
      for await snapshot in pathUpdates() {
        guard !Task.isCancelled, let self else { return }
        let snapshotConstrained = !snapshot.isSatisfied
          || NetworkPathMonitor.shouldDeferLargePrefetch(
            snapshot: snapshot,
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled
          )
        let deferred = snapshotConstrained || self.shouldDeferPrefetch()
        self.isNetworkConstrained = deferred
        if !deferred, wasConstrained {
          self.retryDeferredOnUnconstrainedPath()
        }
        wasConstrained = deferred
      }
    }
  }

  deinit {
    pathTask?.cancel()
  }

  func entry(_ key: Key) -> Entry {
    if let entry = entries[key] { return entry }
    return Entry(size: sizes.size(for: key))
  }

  func isAllowed(_ key: Key) -> Bool { allowed.contains(key) }

  /// True when automatic background prefetch for `key` is deferred by Low Data
  /// Mode (or Low Power Mode on an expensive link) and the person hasn't
  /// explicitly tapped to load it yet. Already-loaded images stay visible.
  func isDeferredByNetwork(_ key: Key) -> Bool {
    guard !allowed.contains(key), entry(key).phase != .loaded else { return false }
    _ = isNetworkConstrained
    return constrained.contains(key) || shouldDeferPrefetch()
  }

  private func recordConstrained(_ key: Key, sightings: Set<AgentImageSighting> = []) {
    if !constrained.contains(key) {
      constrainedOrder.append(key)
      while constrainedOrder.count > Self.maximumDeferredKeys {
        let evicted = constrainedOrder.removeFirst()
        constrained.remove(evicted)
        constrainedSightings.removeValue(forKey: evicted)
      }
      constrained.insert(key)
    }
    if !sightings.isEmpty {
      constrainedSightings[key, default: []].formUnion(sightings)
    }
  }

  /// Retries visible/pending deferred image probes and prefetches (bounded by
  /// `maximumConstrainedRetries`) when the network path becomes unconstrained.
  func retryDeferredOnUnconstrainedPath() {
    let stillDeferred = shouldDeferPrefetch()
    isNetworkConstrained = stillDeferred
    guard !stillDeferred else { return }
    let keys = constrained.union(constrainedSightings.keys)
    guard !keys.isEmpty else { return }
    for key in keys {
      let attempts = constrainedRetries[key, default: 0]
      guard attempts < Self.maximumConstrainedRetries else {
        constrained.remove(key)
        constrainedSightings.removeValue(forKey: key)
        continue
      }
      constrainedRetries[key] = attempts + 1
      let wasConstrained = constrained.remove(key) != nil
      let pendingSightings = constrainedSightings.removeValue(forKey: key) ?? []
      if wasConstrained, entry(key).phase != .loaded {
        onLayoutChange?(key)
      }
      if !probed.contains(key), entry(key).phase != .loaded, let req = requests[key] {
        probe(key, request: req)
      }
      let onScreen = visible.keys.filter { $0.key == key && !fresh.contains($0) }
      let wanting = pendingSightings.intersection(visible.keys).union(onScreen)
      guard !wanting.isEmpty, (interest[key] ?? 0) > 0 else { continue }
      unanswered[key, default: []].formUnion(wanting)
      enqueue(key)
    }
  }

  func isPresented(_ place: String) -> Bool { presented.contains(place) }

  /// When a tile's pixel fade began, by media ID and arrival, kept here so a
  /// reloaded cell carries on (or shows settled pixels) rather than fading again.
  @ObservationIgnored private var fadeStarts: [String: TimeInterval] = [:]

  @ObservationIgnored private var tilesShown: [String: TimeInterval] = [:]

  /// When the tile `mediaID` was first drawn this run (now, the first time).
  func tileFirstShown(_ mediaID: String, now: TimeInterval) -> TimeInterval {
    if let shown = tilesShown[mediaID] { return shown }
    if tilesShown.count > 2000 { tilesShown.removeAll() }
    tilesShown[mediaID] = now
    return now
  }

  /// The fade's start for pixels that landed at `loadedAt`: the first frame
  /// that asks, if that's soon after they landed, else their landing.
  func fadeStart(_ mediaID: String, loadedAt: TimeInterval, now: TimeInterval, fresh: TimeInterval, notBefore: TimeInterval = 0) -> TimeInterval {
    let key = "\(mediaID)|\(loadedAt)"
    if let start = fadeStarts[key] { return start }
    let start = now - loadedAt < fresh ? max(now, notBefore) : loadedAt
    if fadeStarts.count > 2000 { fadeStarts.removeAll() }
    fadeStarts[key] = start
    return start
  }

  /// Lists whose session is still opening: a gallery that couldn't show at
  /// its first sight waits for the opening to settle, then enters on the
  /// row's growth, rather than changing rows while the list lands.
  @ObservationIgnored private let entranceHolds = NSHashTable<AnyObject>.weakObjects()
  @ObservationIgnored private var publishedEntranceHold = false
  private var entranceHoldsRevision = 0
  var holdsEntrances: Bool {
    let _ = entranceHoldsRevision
    return entranceHolds.allObjects.compactMap { $0 as? AgentImageViewport }.contains {
      $0.imageViewportIsVisible && $0.imageViewportIsSettling
    }
  }

  func holdEntrances(_ holder: AgentImageViewport, _ hold: Bool) {
    guard entranceHolds.contains(holder) != hold else { return }
    if hold { entranceHolds.add(holder) } else { entranceHolds.remove(holder) }
    refreshEntranceHolds()
  }

  /// A holder may settle, become hidden, or disappear without a membership edit.
  func refreshEntranceHolds() {
    let held = holdsEntrances
    guard held != publishedEntranceHold else { return }
    publishedEntranceHold = held
    entranceHoldsRevision += 1
  }

  /// Whether every image at `place` had a shape the first time it was drawn
  /// (remembered shapes): such a gallery shows from the first frame.
  @ObservationIgnored private var firstSight: [String: Bool] = [:]

  func readyAtFirstSight(_ place: String, ready: Bool) -> Bool {
    if let known = firstSight[place] { return known }
    if firstSight.count > 2000 { firstSight.removeAll() }
    firstSight[place] = ready
    return ready
  }

  // MARK: Bentos

  /// One decided arrangement of a gallery's images: their paths in the order
  /// named and the shapes it was laid out for, kept whatever shapes arrive
  /// later (a placeholder's real one, a recheck's), so nothing in it moves.
  nonisolated struct BentoBatch: Equatable, Sendable {
    var paths: [String]
    var aspects: [CGFloat]
    /// When it was decided: its tiles' pixels fade in no sooner, staggered.
    var decidedAt: TimeInterval

    func aspect(of path: String) -> CGFloat? {
      paths.firstIndex(of: path).map { aspects[$0] }
    }
  }

  /// How long a gallery whose block is still streaming gathers images named
  /// after its first before deciding their arrangement.
  static var bentoGather: Duration { shapeDeadline }

  @ObservationIgnored private var bentos: [String: [BentoBatch]] = [:]
  @ObservationIgnored private var bentoOrder: [String] = []
  /// When each gallery's undecided images were first seen.
  @ObservationIgnored private var gatheringSince: [String: TimeInterval] = [:]
  @ObservationIgnored private var gatherWakes: [String: Task<Void, Never>] = [:]
  /// Bumped when a gallery's gathering ends with nothing else changing, so
  /// it decides (galleries read it).
  private(set) var bentoRevision = 0

  /// The batches decided at `place`.
  func bentoBatches(_ place: String) -> [BentoBatch] { bentos[place] ?? [] }

  /// Decides the next batch at `place` from the previews not in one yet
  /// (`pending`, in the order named; `aspect` nil while a shape isn't known):
  /// once every one has a shape, and the block has stopped naming images (or
  /// `bentoGather` has passed since the first of them was seen). Decided, a
  /// batch never changes; images named later make a batch of their own.
  func settleBento(_ place: String, pending: [(key: Key, aspect: CGFloat?)], gathering: Bool, now: TimeInterval) -> [BentoBatch] {
    let decided = bentos[place] ?? []
    guard !pending.isEmpty else {
      gatheringSince[place] = nil
      return decided
    }
    let since = gatheringSince[place] ?? now
    gatheringSince[place] = since
    guard pending.allSatisfy({ $0.aspect != nil }) else { return decided }
    let window = Double(Self.bentoGather.components.seconds) + Double(Self.bentoGather.components.attoseconds) / 1e18
    if gathering, now - since < window {
      wakeAfterGathering(place, key: pending[0].key, at: since + window, now: now)
      return decided
    }
    let batch = BentoBatch(paths: pending.map(\.key.path), aspects: pending.map { $0.aspect ?? AgentImagePlan.placeholderAspect }, decidedAt: now)
    if bentos[place] == nil {
      bentoOrder.append(place)
      if bentoOrder.count > 2000 { bentos[bentoOrder.removeFirst()] = nil }
    }
    bentos[place, default: []].append(batch)
    gatheringSince[place] = nil
    Self.trace("image-bento", ["count": batch.paths.count, "arrangement": AgentImageBento(aspects: batch.aspects, width: 360).arrangement.rawValue])
    return decided + [batch]
  }

  /// At the end of `place`'s gathering, its row hears of the layout change
  /// first, then the gallery decides.
  private func wakeAfterGathering(_ place: String, key: Key, at time: TimeInterval, now: TimeInterval) {
    guard gatherWakes[place] == nil else { return }
    let delay = max(0, time - now)
    gatherWakes[place] = Task { [weak self, sleep] in
      try? await sleep(.milliseconds(Int(delay * 1000) + 1))
      guard let self else { return }
      self.gatherWakes[place] = nil
      self.onLayoutChange?(key)
      self.bentoRevision &+= 1
    }
  }

  /// When the pixels of a decided batch's `index`th tile may begin to fade
  /// in: the shared stagger (`Motion.staggerStep` apart, within
  /// `Motion.staggerCap`) from when it was decided.
  static func pixelsNotBefore(_ batch: BentoBatch?, index: Int) -> TimeInterval {
    guard let batch else { return 0 }
    return batch.decidedAt + MotionRole.staggerDelay(index: index)
  }

  /// The gallery at `place` showed something (bounded to recent places).
  func markPresented(_ place: String) {
    guard presented.insert(place).inserted else { return }
    presentedOrder.append(place)
    if presentedOrder.count > 2000 { presented.remove(presentedOrder.removeFirst()) }
  }

  func allow(_ key: Key) {
    let wasDeferred = isDeferredByNetwork(key)
    allowed.insert(key)
    constrained.remove(key)
    constrainedSightings.removeValue(forKey: key)
    constrainedRetries.removeValue(forKey: key)
    if entry(key).phase != .loaded {
      fresh = fresh.filter { $0.key != key }
    }
    if wasDeferred {
      onLayoutChange?(key)
    }
  }

  func image(_ key: Key) -> UIImage? {
    pinned[key] ?? images.object(forKey: Self.cacheKey(key))
  }

  /// Whether a full-screen page may show this sighting's pixels: read, and
  /// confirmed for its place.
  func isConfirmed(_ sighting: AgentImageSighting) -> Bool {
    entry(sighting.key).phase == .loaded && fresh.contains(sighting) && image(sighting.key) != nil
  }

  /// Keeps the pixels of a key on screen out of the cache's reach.
  private func pin(_ key: Key) {
    guard (interest[key] ?? 0) > 0, let image = images.object(forKey: Self.cacheKey(key)) ?? pinned[key] else { return }
    pinned[key] = image
  }

  func isVisible(_ sighting: AgentImageSighting) -> Bool { (visible[sighting] ?? 0) > 0 }

  /// Whether a read since this sighting appeared has answered for it.
  func isFresh(_ sighting: AgentImageSighting) -> Bool { fresh.contains(sighting) }

  private static func cacheKey(_ key: Key) -> NSString { key.path + "|" + key.server as NSString }

  private func store(_ image: UIImage, _ key: Key) {
    images.setObject(image, forKey: Self.cacheKey(key), cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4))
    if pinned[key] != nil || (interest[key] ?? 0) > 0 { pinned[key] = image }
  }

  /// The file is gone or unreadable now: its old pixels go too.
  private func forget(_ key: Key) {
    images.removeObject(forKey: Self.cacheKey(key))
    pinned[key] = nil
    validators[key] = nil
  }

#if DEBUG
  /// Reads under way, for tests: never more than `concurrentReads`.
  var activeReads: Int { reads.count }

  /// Lets the cache's copy go, as memory pressure would (tests).
  func evict(_ key: Key) { images.removeObject(forKey: Self.cacheKey(key)) }

  func isPinned(_ key: Key) -> Bool { pinned[key] != nil }
#endif

  /// Stores `entry`, telling the list first when it changes the layout.
  private func set(_ key: Key, _ entry: Entry) {
    let old = self.entry(key)
    guard entries[key] != entry else { return }
    if old.size != entry.size || Self.shows(old.phase) != Self.shows(entry.phase) || Self.isHeld(old) != Self.isHeld(entry) {
      onLayoutChange?(key)
    }
    entries[key] = entry
    // Held again (a card whose retry starts with no shape): a fresh deadline.
    if Self.isHeld(entry), !Self.isHeld(old), probed.contains(key) { armDeadline(key) }
  }

  /// Changes `key`'s entry where it stands: every write goes through `set`, so a layout change
  /// always reaches the list first.
  private func mutate(_ key: Key, _ change: (inout Entry) -> Void) {
    var entry = self.entry(key)
    change(&entry)
    set(key, entry)
  }

  /// Settles `key` at `phase`, keeping the shape and deadline it was laid out at: what it shows
  /// is no longer the pixels that were up.
  private func settle(_ key: Key, _ phase: Phase) {
    mutate(key) { entry in
      entry.phase = phase
      entry.loadedAt = nil
      entry.rechecking = false
    }
  }

  /// What a phase shows: a preview, Not found, or a card.
  private static func shows(_ phase: Phase) -> Int {
    switch phase {
    case .waiting, .loading, .loaded: 0
    case .missing: 1
    case .unavailable: 2
    }
  }

  // MARK: Shapes

  /// Learns `key`'s shape from its first bytes, as soon as a reply names it
  /// (not when it's on screen: the shape decides the layout around it). Once
  /// per run; a remembered shape is revalidated by its ETag. An unknown
  /// shape gets `shapeDeadline` before a placeholder stands in.
  func probe(_ key: Key, request: URLRequest) {
    if requests[key] == nil { requests[key] = request }
    guard !isDeferredByNetwork(key) else {
      recordConstrained(key)
      return
    }
    guard probed.insert(key).inserted else { return }
    // Its entry from now, so a change is measured against what's drawn.
    if entries[key] == nil { entries[key] = entry(key) }
    let known = entry(key).size != nil
    let tag = known ? sizes.entityTag(for: key) : nil
    let started = ContinuousClock.now
    let since = readEvents
    var request = request
    request.allowsConstrainedNetworkAccess = isAllowed(key)
    Task { [weak self, prober, request] in
      let result = (try? await prober(request, tag)) ?? .unknown
      self?.probed(key, result, since: since, after: started.duration(to: .now))
    }
    if !known { armDeadline(key) }
  }

  /// An image held out of the layout gets `shapeDeadline` before a
  /// placeholder stands in, whenever it becomes held.
  private func armDeadline(_ key: Key) {
    guard deadlines[key] == nil else { return }
    deadlines[key] = Task { [weak self, sleep] in
      try? await sleep(Self.shapeDeadline)
      guard !Task.isCancelled, let self else { return }
      self.deadlines[key] = nil
      guard Self.isHeld(self.entry(key)) else { return }
      self.mutate(key) { $0.overdue = true }
      Self.trace("image-overdue", [:])
    }
  }

  /// No shape to draw yet, nor a card: out of the layout.
  static func isHeld(_ entry: Entry) -> Bool {
    entry.size == nil && !entry.overdue && shows(entry.phase) == 0
  }

  /// A full read learned something about `key`'s shape: older probes yield.
  private func noteRead(_ key: Key) {
    readEvents += 1
    lastReadEvent[key] = readEvents
  }

  private func probed(_ key: Key, _ result: AgentImageProbeResult, since: Int, after elapsed: Duration) {
    let ms = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    let entry = self.entry(key)
    // A full read heard from the file since this probe started: it's newer.
    guard (lastReadEvent[key] ?? 0) <= since, entry.phase != .loaded else {
      Self.trace("image-probe", ["ms": ms, "result": "superseded"])
      return
    }
    switch result {
    case let .size(size, tag):
      if entry.size != size {
        let wasOverdue = entry.overdue
        mutate(key) { $0.size = size }
        Self.trace("image-shape", ["ms": ms, "source": "probe", "late": wasOverdue])
      }
      sizes.store(size, for: key)
      sizes.store(entityTag: tag, for: key)
    case .notFound:
      forget(key)
      settle(key, .missing)
    case .notModified, .unknown:
      break
    }
    Self.trace("image-probe", ["ms": ms, "result": "\(result)".prefix(while: { $0 != "(" }).description])
  }

  /// Notes for the motion trace (lab runs with `-lab-motion-trace`).
  private static func trace(_ name: String, _ values: [String: Any]) {
#if DEBUG
    TranscriptMotionTrace.shared.note(name, values)
#endif
  }

  // MARK: On screen

  /// A marker of `sighting` came on screen: read it unless a read has
  /// answered for it already (a recheck when its pixels are up).
  func show(_ sighting: AgentImageSighting, request: URLRequest) {
    let key = sighting.key
    visible[sighting, default: 0] += 1
    interest[key, default: 0] += 1
    requests[key] = request
    if entries[key] == nil { entries[key] = entry(key) }
    if entry(key).phase == .loaded { pin(key) }
    if entry(key).phase == .loaded, image(key) == nil {
      // The cache let the pixels go: they're owed again, to every place that
      // shows them, until a read brings them (however it's cancelled meanwhile).
      fresh = fresh.filter { $0.key != key }
      mutate(key) { entry in
        entry.phase = .waiting
        entry.loadedAt = nil
      }
    }
    if isDeferredByNetwork(key) {
      recordConstrained(key, sightings: [sighting])
      return
    }
    if fresh.contains(sighting) { return }
    // Already asked for: by the read under way, or the retry waiting.
    if reads[key].map({ !$0.cancelled && $0.sightings.contains(sighting) }) == true { return }
    if retrying[key]?.contains(sighting) == true, retries[key] != nil { return }
    // A new place, with no retry under way or queued for it: a fresh retry budget.
    if retries[key] == nil, retrying[key]?.contains(sighting) != true, unanswered[key]?.contains(sighting) != true {
      failures[key] = nil
    }
    unanswered[key, default: []].insert(sighting)
    enqueue(key)
  }

  /// A marker of `key` came into view: its waiting read goes ahead of the margin's.
  func enterView(_ key: Key) {
    inView[key, default: 0] += 1
    pump()
  }

  /// A marker of `key` left the view (for the margin, or the screen).
  func leaveView(_ key: Key) {
    if let count = inView[key] { inView[key] = count > 1 ? count - 1 : nil }
  }

  /// A marker of `sighting` left the screen.
  func hide(_ sighting: AgentImageSighting) {
    let key = sighting.key
    if let count = visible[sighting] { visible[sighting] = count > 1 ? count - 1 : nil }
    interest[key] = max(0, (interest[key] ?? 0) - 1)
    guard interest[key] == 0 else { return }
    Task { [weak self, sleep] in
      try? await sleep(Self.releaseDelay)
      guard let self, self.interest[key] == 0 else { return }
      self.pinned[key] = nil
      self.queue.removeAll { $0 == key }
      self.cancelRead(key)
    }
  }

  private func cancelRead(_ key: Key) {
    guard var read = reads[key], !read.cancelled else { return }
    // It stays counted until its task has finished, so no more than
    // `concurrentReads` ever run.
    read.cancelled = true
    reads[key] = read
    read.task.cancel()
    mutate(key) { entry in
      if entry.phase == .loading { entry.phase = .waiting }
      entry.rechecking = false
    }
  }

  private func enqueue(_ key: Key) {
    if !queue.contains(key), !(reads[key].map { !$0.cancelled } ?? false) { queue.append(key) }
    pump()
  }

  private func pump() {
    // What's in view first, then the margin, each in the order asked.
    while reads.count < Self.concurrentReads,
          let index = queue.firstIndex(where: { reads[$0] == nil && inView[$0] != nil })
            ?? queue.firstIndex(where: { reads[$0] == nil }) {
      let key = queue.remove(at: index)
      guard let request = requests[key], (interest[key] ?? 0) > 0 else { continue }
      start(key, request: request)
    }
  }

  private func start(_ key: Key, request: URLRequest) {
    nextReadID += 1
    let id = nextReadID
    let sightings = unanswered.removeValue(forKey: key) ?? []
    let rechecks = entry(key).phase == .loaded && image(key) != nil
    mutate(key) { entry in
      if rechecks { entry.rechecking = true } else if entry.phase == .waiting { entry.phase = .loading }
    }
    let sent = rechecks ? validators[key].flatMap { $0.isEmpty ? nil : $0 } : nil
    // The pixels a 304 confirms, kept until it answers whatever the cache does.
    let pinned = rechecks ? image(key) : nil
    var request = request
    request.allowsConstrainedNetworkAccess = isAllowed(key)
    let task = Task { [weak self, request] () -> Void in
      guard let self else { return }
      await self.read(key, id: id, request: request, validators: sent, pinned: pinned, sightings: sightings)
    }
    reads[key] = Read(id: id, task: task, sightings: sightings)
  }

  private func isCurrent(_ key: Key, _ id: Int) -> Bool {
    reads[key].map { $0.id == id && !$0.cancelled } ?? false
  }

  private func read(
    _ key: Key, id: Int, request: URLRequest, validators sent: AgentImageValidators?, pinned: UIImage?,
    sightings: Set<AgentImageSighting>
  ) async {
    defer {
      if reads[key]?.id == id { reads[key] = nil }
      // Sightings answered meanwhile (shown again during the read) don't ask again.
      unanswered[key]?.subtract(fresh)
      if unanswered[key]?.isEmpty == true { unanswered[key] = nil }
      // A sighting seen while this read ran asks for one more, if it's still on screen.
      if !(unanswered[key] ?? []).isEmpty, (interest[key] ?? 0) > 0 { enqueue(key) } else { pump() }
    }
    let answered = { [self] in fresh.formUnion(sightings) }
    do {
      let response = try await loader(request, sent) { size in
        Task { @MainActor [weak self] in self?.sized(key, size, id: id) }
      }
      guard isCurrent(key, id), !Task.isCancelled else { return requeue(key, sightings) }
      switch response {
      case .notModified:
        // Put back what the cache may have let go meanwhile.
        if image(key) == nil, let pinned { store(pinned, key) }
        mutate(key) { $0.rechecking = false }
      case let .file(data, received):
        guard let image = await decoder(data) else {
          guard isCurrent(key, id) else { return requeue(key, sightings) }
          forget(key)
          settle(key, .unavailable)
          break
        }
        guard isCurrent(key, id), !Task.isCancelled else { return requeue(key, sightings) }
        let size = AgentImageHeader.size(of: data, final: true) ?? image.size
        noteRead(key)
        let previous = self.entry(key)
        store(image, key)
        validators[key] = received
        sizes.store(entityTag: received.entityTag, for: key)
        // A recheck that brought new pixels swaps them in without a fade.
        let loadedAt = previous.phase == .loaded ? previous.loadedAt : Date.timeIntervalSinceReferenceDate
        set(key, Entry(phase: .loaded, size: size, loadedAt: loadedAt))
        sizes.store(size, for: key)
      }
      failures[key] = nil
      retrying[key] = nil
      constrainedRetries[key] = nil
      constrainedSightings[key] = nil
      answered()
    } catch AgentImageDownload.Failure.notFound {
      guard isCurrent(key, id) else { return requeue(key, sightings) }
      noteRead(key)
      forget(key)
      settle(key, .missing)
      failures[key] = nil
      answered()
    } catch AgentImageDownload.Failure.tooLarge {
      guard isCurrent(key, id) else { return requeue(key, sightings) }
      forget(key)
      settle(key, .unavailable)
      answered()
    } catch AgentImageDownload.Failure.constrained {
      guard isCurrent(key, id) else { return requeue(key, sightings) }
      if entry(key).phase == .loaded {
        // A recheck refused under Low Data Mode keeps what's shown, unconfirmed,
        // so tapping fetches the current file.
        mutate(key) { $0.rechecking = false }
        constrainedSightings[key, default: []].formUnion(sightings)
      } else {
        onLayoutChange?(key)
        recordConstrained(key, sightings: sightings)
        deadlines[key]?.cancel()
        deadlines[key] = nil
        probed.remove(key)
        mutate(key) { entry in
          entry.phase = .waiting
          entry.overdue = false
        }
      }
      failures[key] = nil
      retrying[key] = nil
    } catch {
      guard isCurrent(key, id), !(error is CancellationError) else { return requeue(key, sightings) }
      if entry(key).phase == .loaded {
        // A recheck that failed on the way keeps what's shown, unconfirmed.
        mutate(key) { $0.rechecking = false }
      } else if failures[key, default: 0] < Self.retryDelays.count {
        // A retry is coming: the preview waits at its shape rather than
        // turning into a card and back.
        mutate(key) { $0.phase = .waiting }
      } else {
        settle(key, .unavailable)
      }
      // Not an answer: these sightings read again on the retry.
      retrying[key, default: []].formUnion(sightings)
      scheduleRetry(key)
    }
  }

  /// A read that was cancelled or replaced: its sightings still wait.
  private func requeue(_ key: Key, _ sightings: Set<AgentImageSighting>) {
    unanswered[key, default: []].formUnion(sightings.filter { !fresh.contains($0) })
  }

  /// Another try after a failure on the way, with backoff, while it's on screen.
  private func scheduleRetry(_ key: Key) {
    let attempt = failures[key, default: 0]
    guard attempt < Self.retryDelays.count else { return }
    failures[key] = attempt + 1
    retries[key]?.cancel()
    retries[key] = Task { [weak self, sleep] in
      try? await sleep(Self.retryDelays[attempt])
      guard !Task.isCancelled, let self else { return }
      self.retries[key] = nil
      guard (self.interest[key] ?? 0) > 0 else { return }
      let onScreen = self.visible.keys.filter { $0.key == key && !self.fresh.contains($0) }
      let wanting = (self.retrying.removeValue(forKey: key) ?? []).union(onScreen)
      guard !wanting.isEmpty else { return }
      self.unanswered[key, default: []].formUnion(wanting)
      self.enqueue(key)
    }
  }

  private func sized(_ key: Key, _ size: CGSize, id: Int) {
    guard isCurrent(key, id) else { return }
    let entry = self.entry(key)
    // The current read's header is newer than a probe's 404: the file exists.
    guard entry.phase == .loading || entry.phase == .missing else { return }
    noteRead(key)
    let wasMissing = entry.phase == .missing
    if !wasMissing { guard entry.size != size else { return } }
    let wasOverdue = entry.overdue
    mutate(key) { entry in
      entry.phase = .loading
      entry.size = size
    }
    if !wasMissing { Self.trace("image-shape", ["source": "read", "late": wasOverdue]) }
    // The read's validator comes with its file; until then the shape has none.
    sizes.store(size, for: key)
    sizes.store(entityTag: nil, for: key)
  }

  @concurrent
  static func decode(_ data: Data, maxPixelSize: Int) async -> UIImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    return UIImage(cgImage: image)
  }
}
