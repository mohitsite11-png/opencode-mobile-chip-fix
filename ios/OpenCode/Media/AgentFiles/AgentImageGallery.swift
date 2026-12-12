import SwiftUI

/// What a block's named files show (Image Previews, for everyone):
/// images in the session's folder as justified rows (a lone one at most
/// 360 pt tall) once their shape is known (a header probe, `probe`), held
/// out of the layout until then, so an image enters once at its own size
/// (past `shapeDeadline`, a placeholder at a guessed shape stands in); one
/// outside it as Tap to load (it's never read before the tap: reading
/// starts a server location for its folder), a path that doesn't resolve as
/// a muted Not found card, and everything else as today's file cards.
nonisolated struct AgentImagePlan: Equatable {
  var previews: [AgentFileReference] = []
  var notFound: [AgentFileReference] = []
  var outside: [AgentFileReference] = []
  var cards: [AgentFileReference] = []
  /// Images whose read failed or was refused, shown as cards: still watched,
  /// so a retry or a new place can read them again.
  var unavailable: [AgentFileReference] = []
  /// What each file shows, in the order they're named.
  var items: [AgentImageItem] = []

  /// Every image the app may read here: each keeps a marker on screen, so
  /// reads, rechecks and retries follow it whatever it shows now.
  var watched: [AgentFileReference] { previews + notFound + unavailable }

  /// A lone image stands at most this tall, like a Markdown image.
  static let loneMaxHeight: CGFloat = 360
  /// The shape a preview holds if its size is ever unknown in the gallery.
  static let placeholderAspect: CGFloat = 4 / 3

  /// `phase` is the read's state for a file the app may read; `allowed`
  /// says an outside file was tapped to load.
  static func make(
    files: [AgentFileReference],
    directory: String?,
    phase: (AgentFileReference, AgentFileReference.Target) -> AgentImagePreviews.Phase,
    allowed: (AgentFileReference.Target) -> Bool,
    sized: (AgentFileReference.Target) -> Bool = { _ in false },
    deferred: (AgentFileReference.Target) -> Bool = { _ in false }
  ) -> AgentImagePlan {
    var plan = AgentImagePlan()
    for file in files {
      guard file.kind == .image, let target = file.target(in: directory) else {
        plan.cards.append(file)
        plan.items.append(.card(watched: false))
        continue
      }
      guard (isInside(target, directory: directory) && !deferred(target)) || allowed(target) else {
        plan.outside.append(file)
        plan.items.append(.outside)
        continue
      }
      switch phase(file, target) {
      case .missing:
        plan.notFound.append(file)
        plan.items.append(.notFound)
      case .unavailable:
        plan.cards.append(file)
        plan.unavailable.append(file)
        plan.items.append(.card(watched: true))
      case .waiting, .loading, .loaded:
        plan.previews.append(file)
        plan.items.append(.preview(sized: sized(target)))
      }
    }
    return plan
  }

  /// The files in the order they're named: each decided batch of previews
  /// as one bento where its first image is named (`batch`), each run of file
  /// cards together (one row), and each Not found or Tap to load card alone,
  /// so a file never moves ahead of one named before it whatever answers
  /// first. A preview in no batch yet is held out: nothing is drawn for it,
  /// so it enters once, at its place in its bento.
  /// Every preview with a shape in one decided batch.
  static func segments(_ items: [AgentImageItem]) -> [AgentImageSegment] {
    segments(items) { items[$0] == .preview(sized: true) ? 0 : nil }
  }

  static func segments(_ items: [AgentImageItem], batch: (Int) -> Int?) -> [AgentImageSegment] {
    var segments: [AgentImageSegment] = []
    var bentos: [Int: Int] = [:]
    for (index, item) in items.enumerated() {
      switch (item, segments.last) {
      case (.preview, _):
        guard let b = batch(index) else { continue }
        if let at = bentos[b], case let .run(indices) = segments[at] {
          segments[at] = .run(indices + [index])
        } else {
          bentos[b] = segments.count
          segments.append(.run([index]))
        }
      case let (.card, .cards(indices)?):
        segments[segments.count - 1] = .cards(indices + [index])
      case (.notFound, _): segments.append(.notFound(index))
      case (.outside, _): segments.append(.outside(index))
      case (.card, _): segments.append(.cards([index]))
      }
    }
    return segments
  }

  /// Read from the session's own location, which is already running.
  static func isInside(_ target: AgentFileReference.Target, directory: String?) -> Bool {
    guard let directory else { return false }
    return target.location == directory || target.location == AgentFileReference.normalized(directory)
  }

  /// Accessibility value for a Tap to load card: distinguishes an in-project
  /// image deferred by Low Data Mode from a path outside the project.
  static func outsideAccessibilityValue(for file: AgentFileReference, in directory: String?) -> String {
    guard let target = file.target(in: directory) else { return "Outside the project" }
    return isInside(target, directory: directory) ? "Deferred for Low Data Mode" : "Outside the project"
  }

  /// The images held out of the layout until their shape is known.
  static func held(_ items: [AgentImageItem]) -> [Int] {
    items.indices.filter { items[$0] == .preview(sized: false) }
  }

  /// While a gallery holds its images, the ones it still reads (every preview,
  /// shaped or not, and Not found ones, so a retry or a new place reads them).
  static func watchedWhileHeld(_ items: [AgentImageItem]) -> [Int] {
    items.indices.filter {
      switch items[$0] {
      case .preview, .notFound, .card(watched: true): true
      case .outside, .card(watched: false): false
      }
    }
  }

  /// A preview's shape: its pixels' when known, else a guess from its name.
  static func aspect(of size: CGSize?, guessing file: AgentFileReference? = nil) -> CGFloat {
    guard let size, size.width > 0, size.height > 0 else { return file.map(guessedAspect) ?? placeholderAspect }
    return size.width / size.height
  }

  /// The shape a file's name suggests, for a placeholder standing in for a
  /// slow server (a remembered shape comes first, through the size cache).
  static func guessedAspect(_ file: AgentFileReference) -> CGFloat {
    let name = file.name.lowercased()
    func has(_ words: [String]) -> Bool { words.contains { name.contains($0) } }
    if has(["screenshot", "screen-shot", "simulator", "iphone", "phone", "ios", "mobile"]) { return 1179.0 / 2556 }
    if has(["pano", "banner", "strip", "header", "wide"]) { return 3 }
    if has(["icon", "avatar", "logo", "square", "thumb"]) { return 1 }
    return placeholderAspect
  }
}

/// What one named file shows.
nonisolated enum AgentImageItem: Equatable, Sendable {
  /// A preview; with a shape to draw (known, or guessed once overdue) or
  /// held out of the layout until it has one.
  case preview(sized: Bool)
  case notFound
  case outside
  /// Today's file card; `watched` for an image whose read failed.
  case card(watched: Bool)

  var isPreview: Bool {
    if case .preview = self { true } else { false }
  }
}

nonisolated enum AgentImageSegment: Equatable, Sendable {
  case run([Int])
  case notFound(Int)
  case outside(Int)
  case cards([Int])

  /// The first file it shows: its identity.
  var first: Int {
    switch self {
    case let .run(indices), let .cards(indices): indices[0]
    case let .notFound(index), let .outside(index): index
    }
  }
}

extension EnvironmentValues {
  /// The gap above a gallery, which it keeps only while it shows something.
  @Entry var agentImageGap: CGFloat?
  /// The gallery's block ends a reply still streaming, so more images may
  /// be named in it: its bento gathers them a moment before deciding.
  @Entry var agentImageGathering = false
  /// Every image a reply names, in order, so full screen swipes through them.
  @Entry var agentImageSiblings: [AgentFileReference] = []
  /// The place these blocks are shown (a reply's item): each new place an
  /// image is named rechecks it, and its full-screen flight starts there.
  @Entry var agentImageOccurrence = "blocks"
}

struct AgentImageGallery: View {
  let files: [AgentFileReference]
  let server: OpenCodeServer
  let directory: String?
  let onPreviewImage: (TranscriptImagePreview) -> Void
  let onOpenFile: (AgentFileReference) -> Void
  @Environment(\.agentImageSiblings) private var siblings
  @Environment(\.agentImageOccurrence) private var occurrence
  @Environment(\.agentImageBlock) private var block
  @Environment(\.agentImageRowGrowth) private var rowGrowth
  @Environment(\.agentImageGap) private var gap
  /// The block is the end of a reply still streaming: it may name more.
  @Environment(\.agentImageGathering) private var gathering
  /// The height last laid out, for this gallery's place (a reused cell's
  /// state belongs to another).
  @State private var laidOut: (place: String, height: CGFloat)?
  private var previews: AgentImagePreviews { .shared }

  var body: some View {
    // Read so a gathering that ends with nothing else changing decides.
    let _ = previews.bentoRevision
    let plan = AgentImagePlan.make(
      files: files, directory: directory,
      phase: { _, target in previews.entry(key(target)).phase },
      allowed: { previews.isAllowed(key($0)) },
      sized: { target in
        let entry = previews.entry(key(target))
        return entry.size != nil || entry.overdue
      },
      deferred: { previews.isDeferredByNetwork(key($0)) }
    )
    // Each batch of images is laid out once, as a bento, when every shape in
    // it is known and the block has stopped naming images (bounded by
    // `bentoGather`): it never reshuffles as more arrive. Until the first
    // batch, the gallery shows nothing (cards wait too), so nothing enters
    // and then moves. While the list's session opens, a gallery that
    // couldn't show at once waits for the opening to settle (`holdsEntrances`).
    let held = AgentImagePlan.held(plan.items)
    let readyAtOnce = previews.readyAtFirstSight(place, ready: held.isEmpty)
    let holdsOpening = !isPresented && previews.holdsEntrances && !readyAtOnce
    let batches = holdsOpening
      ? previews.bentoBatches(place)
      : previews.settleBento(place, pending: pending(plan, decided: previews.bentoBatches(place)), gathering: gathering && !readyAtOnce, now: Date.timeIntervalSinceReferenceDate)
    let batchOf = Self.batchIndex(batches)
    let undecided = plan.items.indices.filter { plan.items[$0].isPreview && path(of: $0).flatMap { batchOf[$0] } == nil }
    let holdsAll = !isPresented && (holdsOpening || batches.isEmpty && !undecided.isEmpty)
    let segments = holdsAll ? [] : AgentImagePlan.segments(plan.items) { index in path(of: index).flatMap { batchOf[$0] } }
    VStack(alignment: .leading, spacing: TranscriptMetrics.clustered) {
      ForEach(segments, id: \.first) { segment in
        self.segment(segment, plan: plan, batches: batches, batchOf: batchOf)
      }
    }
    // The gap above it only once something shows: until then the text
    // around it lays out as if it weren't there.
    .padding(.top, segments.isEmpty ? 0 : gap ?? 0)
    .background {
      ZStack {
        // Undecided images: no frame of their own, but read, and found when their batch lands.
        ForEach(holdsAll ? AgentImagePlan.watchedWhileHeld(plan.items) : undecided, id: \.self) { index in
          files[index].target(in: directory).map(marker)
        }
      }
    }
    .task(id: probeKeys) {
      for (key, request) in requests.sorted(by: { $0.key.path < $1.key.path }) {
        previews.probe(key, request: request)
      }
    }
    // Reports its own growth (from nothing too), so the text below holds still while the row eases.
    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
      if let laidOut, laidOut.place == place, abs(height - laidOut.height) > 0.5, let block {
        rowGrowth?.add(block: block, delta: height - laidOut.height)
      }
      laidOut = (place, height)
      if height > 0.5 { previews.markPresented(place) }
    }
  }

  /// The previews in no decided batch, in the order named, with their
  /// shapes (nil while unknown; a guess once overdue).
  private func pending(_ plan: AgentImagePlan, decided: [AgentImagePreviews.BentoBatch]) -> [(key: AgentImagePreviews.Key, aspect: CGFloat?)] {
    let taken = Set(decided.flatMap(\.paths))
    return plan.items.indices.compactMap { index in
      guard plan.items[index].isPreview, let target = files[index].target(in: directory), !taken.contains(target.absolutePath) else { return nil }
      let entry = previews.entry(key(target))
      let aspect: CGFloat? = entry.size != nil || entry.overdue ? AgentImagePlan.aspect(of: entry.size, guessing: files[index]) : nil
      return (key(target), aspect)
    }
  }

  private func path(of index: Int) -> String? { files[index].target(in: directory)?.absolutePath }

  private static func batchIndex(_ batches: [AgentImagePreviews.BentoBatch]) -> [String: Int] {
    var index: [String: Int] = [:]
    for (n, batch) in batches.enumerated() { for path in batch.paths where index[path] == nil { index[path] = n } }
    return index
  }

  private var place: String { "\(server.persistenceID)|\(occurrence)#\(block ?? -1)" }

  /// Whether this gallery has shown something in its place (kept by the
  /// store: the list reloads cells, which recreates their state).
  private var isPresented: Bool { previews.isPresented(place) }

  /// The images the app may read here, by key, with their requests: probed
  /// as soon as the reply names them, for their shape.
  private var requests: [AgentImagePreviews.Key: URLRequest] {
    var requests: [AgentImagePreviews.Key: URLRequest] = [:]
    for file in files where file.kind == .image {
      guard let target = file.target(in: directory) else { continue }
      let imageKey = key(target)
      let explicitlyAllowed = previews.isAllowed(imageKey)
      guard (AgentImagePlan.isInside(target, directory: directory) && !previews.isDeferredByNetwork(imageKey)) || explicitlyAllowed,
            var request = server.fileReadRequest(target) else { continue }
      request.allowsConstrainedNetworkAccess = explicitlyAllowed
      requests[imageKey] = request
    }
    return requests
  }

  private var probeKeys: [AgentImagePreviews.Key] {
    requests.keys.sorted { $0.path < $1.path }
  }

  @ViewBuilder
  private func segment(_ segment: AgentImageSegment, plan: AgentImagePlan, batches: [AgentImagePreviews.BentoBatch], batchOf: [String: Int]) -> some View {
    switch segment {
    case let .run(indices):
      let run = indices.compactMap { index in files[index].target(in: directory).map { (files[index], $0) } }
      let batch = run.first.flatMap { batchOf[$0.1.absolutePath] }.map { batches[$0] }
      let outer = TranscriptMetrics.cardCornerRadius
      let inner = run.count == 1 ? outer : AgentImageTunables.innerRadius.value
      AgentImageBentoLayout(
        // The shapes it was decided for, whatever arrived since: nothing in it moves.
        aspects: run.map { file, target in batch?.aspect(of: target.absolutePath) ?? AgentImagePlan.aspect(of: previews.entry(key(target)).size, guessing: file) },
        spacing: AgentImageTunables.gutter.value,
        loneMaxHeight: AgentImagePlan.loneMaxHeight
      ) {
        ForEach(Array(run.enumerated()), id: \.element.0.id) { n, item in
          tile(item.0, target: item.1, radius: inner, pixelsNotBefore: AgentImagePreviews.pixelsNotBefore(batch, index: n))
        }
      }
      // Its outer corners are a card's; inside, tiles meet at small ones.
      .clipShape(.rect(cornerRadius: outer, style: .continuous))
      .overlay {
        RoundedRectangle(cornerRadius: outer, style: .continuous)
          .strokeBorder(Color(.separator).opacity(0.6), lineWidth: 0.5)
          .allowsHitTesting(false)
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("agent-image-gallery")
    case let .notFound(index):
      let file = files[index]
      AgentImageStatusCard(file: file, status: .notFound)
        .background { file.target(in: directory).map(marker) }
    case let .outside(index):
      let file = files[index]
      Button {
        guard let target = file.target(in: directory) else { return }
        previews.allow(key(target))
      } label: {
        AgentImageStatusCard(file: file, status: .outside)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(file.name)
      .accessibilityValue(AgentImagePlan.outsideAccessibilityValue(for: file, in: directory))
      .accessibilityHint("Loads the image")
      .accessibilityIdentifier("agent-image-outside")
    case let .cards(indices):
      AgentFileCards(files: indices.map { files[$0] }, onOpen: onOpenFile)
        .background {
          ZStack {
            // An image whose read failed keeps its marker, so it's read again.
            ForEach(indices.filter { plan.items[$0] == .card(watched: true) }, id: \.self) { index in
              files[index].target(in: directory).map(marker)
            }
          }
        }
    }
  }

  private func key(_ target: AgentFileReference.Target) -> AgentImagePreviews.Key {
    AgentImagePreviews.Key(server: server.persistenceID, path: target.absolutePath)
  }

  private func sighting(_ target: AgentFileReference.Target) -> AgentImageSighting {
    AgentImageSighting(key: key(target), occurrence: occurrence)
  }

  /// Reads the file while this preview is on screen (`AgentImageVisibility`).
  @ViewBuilder
  private func marker(_ target: AgentFileReference.Target) -> some View {
    if var request = server.fileReadRequest(target) {
      let _ = (request.allowsConstrainedNetworkAccess = previews.isAllowed(key(target)))
      AgentImageMarker(sighting: sighting(target), request: request).accessibilityHidden(true)
    }
  }

  private func tile(_ file: AgentFileReference, target: AgentFileReference.Target, radius: CGFloat, pixelsNotBefore: TimeInterval) -> some View {
    let sighting = sighting(target)
    let entry = previews.entry(sighting.key)
    // Off screen a tile holds no pixels: only the cache keeps them.
    let image = entry.phase == .loaded && previews.isVisible(sighting) ? previews.image(sighting.key) : nil
    return Button {
      // Until a read has answered for this place, the viewer reads the file itself.
      if let image, previews.isFresh(sighting) {
        open(sighting, image: image, file: file)
      } else {
        onOpenFile(file)
      }
    } label: {
      AgentImageTile(
        mediaID: sighting.mediaID, image: image, loadedAt: entry.loadedAt,
        aspect: entry.size.map { $0.width / max($0.height, 1) }, radius: radius, pixelsNotBefore: pixelsNotBefore
      )
      // The marker under the tile's fade, so the motion trace sees what's drawn.
      .background { marker(target) }
      .modifier(AgentImageAppearance(id: sighting.mediaID))
    }
    .buttonStyle(.plain)
    .transcriptDragSource(
      .agentFile(file: file, server: server, directory: directory, cachedImage: image),
      cornerRadius: radius
    )
    .accessibilityLabel(file.name)
    .accessibilityValue(entry.phase == .loaded ? "" : "Loading")
    .accessibilityHint("Opens the image")
    .accessibilityIdentifier("agent-image")
  }

  /// Full screen swipes through every image of the reply that's loaded, in order.
  private func open(_ sighting: AgentImageSighting, image: UIImage, file: AgentFileReference) {
    let candidates = siblings.contains(file) ? siblings : files
    var seen = Set<String>()
    let pages: [TranscriptImagePreview.Page] = candidates.compactMap { sibling in
      guard sibling.kind == .image, let target = sibling.target(in: directory) else { return nil }
      let page = self.sighting(target)
      // Only pages read and confirmed for this reply: never a file since gone.
      guard seen.insert(page.mediaID).inserted, page == sighting || previews.isConfirmed(page),
            let image = previews.image(page.key) else { return nil }
      return .init(id: page.mediaID, image: image, label: sibling.name)
    }
    onPreviewImage(TranscriptImagePreview(
      id: sighting.mediaID,
      pages: pages.contains { $0.id == sighting.mediaID } ? pages : [.init(id: sighting.mediaID, image: image, label: file.name)]
    ))
  }
}

/// One preview: a quiet tile at its exact frame in the bento, whose pixels
/// cross-fade in where they land (a short fade under Reduce Motion; none when
/// they were already there). An image whose shape differs from its tile's
/// (laid out at a guessed shape, or rechecked into a new one) fills it,
/// cropping gently, or shows whole in it when that would crop too much.
private struct AgentImageTile: View {
  let mediaID: String
  let image: UIImage?
  let loadedAt: TimeInterval?
  let aspect: CGFloat?
  var radius: CGFloat = JustifiedImageRows.cornerRadius
  var pixelsNotBefore: TimeInterval = 0

  var body: some View {
    GeometryReader { proxy in
      ZStack {
        // Behind transparent images, and while it reads.
        Color(.secondarySystemBackground)
        if let image {
          let aspect = aspect ?? image.size.width / max(image.size.height, 1)
          AgentImagePixels(
            mediaID: mediaID, image: image, loadedAt: loadedAt,
            fitsWhole: AgentImageBento.fits(proxy.size, aspect: aspect), radius: radius, notBefore: pixelsNotBefore
          )
        } else {
          AgentImageWaiting()
        }
      }
      .frame(width: proxy.size.width, height: proxy.size.height)
    }
    .clipShape(.rect(cornerRadius: radius, style: .continuous))
    .overlay {
      // Keeps a white image's edge visible on a white transcript.
      RoundedRectangle(cornerRadius: radius, style: .continuous)
        .strokeBorder(Color(.separator).opacity(0.6), lineWidth: 0.5)
    }
  }
}

/// The pixels cross-fade in from the first frame that draws them (when
/// that's within a second of their landing, and no sooner than their
/// stagger in the bento), drawn per frame (SwiftUI animations don't run
/// reliably in the list's cells); over a shorter fade under Reduce Motion,
/// and at once when they were already there (a reused or reloaded cell).
private struct AgentImagePixels: View {
  /// Pixels first drawn this long after landing were already there.
  static let fresh: TimeInterval = 1
  let mediaID: String
  let image: UIImage
  let loadedAt: TimeInterval?
  var fitsWhole = false
  var radius: CGFloat = JustifiedImageRows.cornerRadius
  var notBefore: TimeInterval = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let now = Date.timeIntervalSinceReferenceDate
    let landed = loadedAt ?? 0
    // A tile-sized cross-fade from the placeholder, on `Motion.dim`'s length.
    let fade = (reduceMotion ? Motion.reduced : Motion.dim).curve().duration
    // Kept by the store: a reloaded cell carries on from the first frame's clock.
    let begin = AgentImagePreviews.shared.fadeStart(mediaID, loadedAt: landed, now: now, fresh: Self.fresh, notBefore: reduceMotion ? 0 : notBefore)
    PerFrameFade(start: begin, duration: fade) { opacity in
      thumbnail(opacity: opacity)
    }
  }

  private func thumbnail(opacity: Double) -> some View {
    // Fitted, the image view takes the image's own frame, which the flight starts from.
    MediaThumbnail(image: image, ids: [mediaID], fits: fitsWhole, cornerRadius: radius)
      .opacity(opacity)
  }
}

/// Every display frame up to `end`, then `end`, then nothing.
struct FadeSchedule: TimelineSchedule {
  let end: Date
  var interval: TimeInterval = 1.0 / 120

  func entries(from start: Date, mode: TimelineScheduleMode) -> AnySequence<Date> {
    let step = interval, end = end
    return AnySequence(sequence(first: min(start, end)) { date in
      guard date < end else { return nil }
      return min(date.addingTimeInterval(step), end)
    })
  }
}

/// Content faded in on the display's own clock, `1 - (1 - t)²` from `start` over `duration`.
/// Always the same structure, so what it fades is never rebuilt as the fade ends: frames until
/// then, then none (one, if it already has). SwiftUI animations don't run reliably in the list's
/// cells, so tiles are drawn per frame.
struct PerFrameFade<Content: View>: View {
  let start: TimeInterval
  let duration: TimeInterval
  @ViewBuilder let content: (Double) -> Content

  var body: some View {
    TimelineView(FadeSchedule(end: Date(timeIntervalSinceReferenceDate: start + duration))) { context in
      let t = min(max((context.date.timeIntervalSinceReferenceDate - start) / duration, 0), 1)
      content(1 - pow(1 - t, 2))
    }
  }
}

/// Nothing at first, so a quick read never flashes a spinner; a slow one
/// shows a small one, faded in.
private struct AgentImageWaiting: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var slow = false

  var body: some View {
    ProgressView()
      .tint(.secondary)
      .opacity(slow ? 1 : 0)
      .task {
        // motion-allow: sleep-visual-timer -- a dwell, not an exit: only a read slower than this shows the spinner
        try? await Task.sleep(for: .milliseconds(900))
        withAnimation(Motion.swap.animation(reduceMotion: reduceMotion)) { slow = true }
      }
      .accessibilityHidden(true)
  }
}

/// A named image the gallery can't show: missing, or outside the project
/// until tapped.
struct AgentImageStatusCard: View {
  enum Status {
    case notFound
    case outside
  }

  let file: AgentFileReference
  let status: Status

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: status == .notFound ? "photo.badge.exclamationmark" : "arrow.down.circle")
      .font(.title3)
      .foregroundStyle(.secondary)
      .frame(width: 28, height: 24)
      .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.subheadline.weight(.medium))
          .foregroundStyle(status == .notFound ? .secondary : .primary)
          .lineLimit(1)
          .truncationMode(.middle)
        Text(file.path)
          .font(.caption.monospaced())
          .foregroundStyle(status == .notFound ? .tertiary : .secondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, TranscriptMetrics.standard)
    .padding(.vertical, 10)
    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    .background(
      Color(.secondarySystemBackground).opacity(status == .notFound ? 0.6 : 1),
      in: .rect(cornerRadius: TranscriptMetrics.cardCornerRadius)
    )
    .contentShape(.rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
    .modifier(NotFoundAccessibility(file: file, applies: status == .notFound))
  }

  private var title: String {
    switch status {
    case .notFound: "Not found"
    case .outside: "Tap to load"
    }
  }
}

private struct NotFoundAccessibility: ViewModifier {
  let file: AgentFileReference
  let applies: Bool

  func body(content: Content) -> some View {
    if applies {
      content
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(file.name)
        .accessibilityValue("Not found")
        .accessibilityIdentifier("agent-image-not-found")
    } else {
      content
    }
  }
}

/// A tile fades in where it first appears, over `Motion.swap`'s fade in
/// (kept by the store, so a reloaded cell never fades again): the bento's
/// placeholders come up as the row's soft edge passes them, and under
/// Reduce Motion, where the row lands at once, this is their cross-fade
/// (`Motion.reduced`). Nothing in a bento moves once it's laid out, so
/// there's no other motion.
struct AgentImageAppearance: ViewModifier {
  let id: String
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    let now = Date.timeIntervalSinceReferenceDate
    let shown = AgentImagePreviews.shared.tileFirstShown(id, now: now)
    PerFrameFade(start: shown, duration: Motion.swap.curve(reduceMotion: reduceMotion).duration) { opacity in
      content.opacity(opacity)
    }
  }
}
