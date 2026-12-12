import SwiftUI

/// How streamed assistant text reveals as chunks arrive.
nonisolated enum StreamTextRevealStyle: String, TunableChoice {
  /// Today's look: each chunk fades its opacity over 0.2 s on its own clock.
  case chunk
  /// Soft reading-order frontier sweeping left-to-right across each arriving chunk.
  case frontier
  /// Soft frontier sweep condensing out of a 2.5 pt focus blur with a slight phosphor lift.
  case focus

  /// One arriving chunk's reveal, captured when it arrives
  /// (`transcript.textReveal.duration`; the presets set 0.22 s and 0.24 s for 2 and 3).
  var duration: TimeInterval { TranscriptTextReveal.duration }

  static var current: Self {
    launchOverride ?? TextRevealTunables.style.value
  }

  /// A lab run's style from its environment or launch arguments, read once.
  private static let launchOverride: Self? = {
#if DEBUG || PERF
    if let env = ProcessInfo.processInfo.environment["OPENCODE_LAB_TEXT_REVEAL"],
       let style = Self(rawValue: env) {
      return style
    }
    let args = ProcessInfo.processInfo.arguments
    if let idx = args.firstIndex(of: "-lab-text-reveal-style"), idx + 1 < args.count,
       let style = Self(rawValue: args[idx + 1]) { return style }
#endif
    return nil
  }()
}

/// D-53 (Developer Mode → Tuning → Transcript → Text Reveal). Each chunk reads
/// them as it arrives, so a change shows on the next chunk without a relaunch.
nonisolated enum TextRevealTunables {
  /// The Tuning Panel sections it registers (the key segment after the group), in order.
  /// TuningTests checks a group shows exactly its enums' sections.
  static let sectionTitles = ["Text Reveal"]

  static let style = Tunable<StreamTextRevealStyle>("transcript.textReveal.style", "Stream reveal style", default: .chunk)
  static let feather = Tunable<Double>("transcript.textReveal.feather", "Frontier feather (×)", default: 1, in: 0.25...3, step: 0.05)
  static let blurRadius = Tunable<Double>("transcript.textReveal.blurRadius", "Focus blur radius (pt)", default: 2.5, in: 0...8, step: 0.25)
  static let phosphorLift = Tunable<Double>("transcript.textReveal.phosphorLift", "Phosphor lift", default: 0.09, in: 0...0.4, step: 0.01)
  static let stagger = Tunable<Double>("transcript.textReveal.stagger", "Per-chunk stagger (s)", default: 0, in: 0...0.2, step: 0.005)

  /// 1 Today · 2 Soft Frontier Sweep · 3 Focus Frontier, as recorded for D-53.
  static let options = TuningPresets("transcript.textReveal", "Text Reveal", [
    TuningPreset("Today"),
    TuningPreset("Soft Frontier Sweep", style.preset(.frontier), TranscriptTunables.textFadeDuration.preset(0.22)),
    TuningPreset("Focus Frontier", style.preset(.focus), TranscriptTunables.textFadeDuration.preset(0.24)),
  ])

  static func register(in store: TuningStore = .shared) {
    store.register(options)
    store.register(style)
    store.register(TranscriptTunables.textFadeDuration, feather, blurRadius, phosphorLift, stagger)
  }
}

/// When a streamed reply's text arrived, so what just landed fades in while
/// earlier text stays put. The list owns it, like disclosure, so a reused or
/// reloaded cell never fades its text again; a block it sees first (opening
/// a session, scrolling back) is history and appears at once.
@MainActor
final class TranscriptTextReveal {
  /// Short enough to keep up with a fast stream.
  nonisolated static var duration: TimeInterval { TranscriptTunables.textFadeDuration.value }

  /// Clock used by `MarkdownBlocksView` and `ArrivingText` (injectable for deterministic benchmarks).
  var now: () -> TimeInterval = { AnimationTimeScale.shared.referenceNow() }
  /// Each new chunk's reveal duration and the least time between chunk starts,
  /// read as it arrives (tunables; injectable for tests).
  var chunkDuration: () -> TimeInterval = { StreamTextRevealStyle.current.duration }
  var chunkStagger: () -> TimeInterval = { TextRevealTunables.stagger.value }

  /// Sleeps until the wall clock reaches `ends`; false if cancelled. A
  /// continuous-clock sleep can wake before the wall clock gets there, and
  /// settling early would leave clear text under a layer still showing it.
  static func wait(
    until ends: TimeInterval,
    now: () -> TimeInterval = { AnimationTimeScale.shared.referenceNow() },
    sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) async -> Bool {
    while now() < ends {
      let waitSeconds = AnimationTimeScale.shared.wallSeconds(forVirtual: ends - now())
      do { try await sleep(.seconds(max(0.008, waitSeconds))) } catch { return false }
      if Task.isCancelled { return false }
    }
    return !Task.isCancelled
  }

  struct Arrival: Equatable {
    /// Where in the block's characters the new text starts.
    var offset: Int
    var time: TimeInterval
    var duration: TimeInterval = TranscriptTextReveal.duration
  }

  private struct Record {
    var kind: Int
    var length: Int
    var arrivals: [Arrival]
    var cachedKind: OpenCodeMarkdownBlock.Kind?
    /// Text arrived into it on screen.
    var streamed = false
  }

  private var records: [String: [Int: Record]] = [:]
  /// The item text last streamed into: only its last block can still grow.
  private var growingItem: String?
  /// Pieces of streamed text that arrived into blocks already shown, each
  /// fading in on its own (the lab's scroll trace reports it).
  private(set) var grownArrivals = 0

  /// Whether text streamed into `blockID` of `itemID` while it was on screen
  /// and it is still the growing tail: the item text last streamed into, and
  /// its last block. Only that block holds its lines (`ArrivingText.holdsLines`).
  func streamed(item itemID: String, blockID: Int) -> Bool {
    records[itemID]?[blockID]?.streamed ?? false
  }

  /// The run ended: every reply lets go of its line hold.
  func settleAll() {
    for itemID in records.keys { settle(item: itemID) }
    growingItem = nil
  }

  /// The reply stopped growing: its text lets go of the line hold, so it
  /// renders as settled text does.
  func settle(item itemID: String) {
    guard var item = records[itemID], item.values.contains(where: \.streamed) else { return }
    for id in item.keys { item[id]?.streamed = false }
    records[itemID] = item
    if growingItem == itemID { growingItem = nil }
  }

  /// Cached character length of `blockID` in `itemID`, if already measured.
  func length(item itemID: String, blockID: Int) -> Int? {
    records[itemID]?[blockID]?.length
  }

  /// Recent arrivals per block of `item`, recording what grew since its last
  /// render. Rendering the same blocks again records nothing.
  func arrivals(
    item itemID: String,
    blocks: [OpenCodeMarkdownBlock],
    now: TimeInterval,
    useCache: Bool = true
  ) -> [Int: [Arrival]] {
    let activeDuration = chunkDuration()
    // The reply's first render (the row's own entrance fades it in) or history.
    let isNew = records[itemID] == nil
    let previous = records[itemID] ?? [:]
    // Only the blocks shown now: one merged away and then streamed in again
    // at the same index arrives afresh.
    var item: [Int: Record] = [:]
    defer {
      // Only the last block can still grow; text streaming into another item
      // leaves this one behind.
      let tail = blocks.last?.id
      for id in item.keys where id != tail { item[id]?.streamed = false }
      if item.values.contains(where: \.streamed) {
        if let growingItem, growingItem != itemID { settle(item: growingItem) }
        growingItem = itemID
      }
      records[itemID] = item
    }
    var result: [Int: [Arrival]] = [:]
    for block in blocks {
      if useCache, var unchanged = previous[block.id], unchanged.cachedKind == block.kind {
        unchanged.arrivals.removeAll { now - $0.time >= $0.duration || $0.offset >= unchanged.length }
        item[block.id] = unchanged
        if !unchanged.arrivals.isEmpty { result[block.id] = unchanged.arrivals }
        continue
      }
      let (kind, length) = Self.measure(block.kind, previous: useCache ? previous[block.id] : nil)
      guard var record = previous[block.id], record.kind == kind else {
        // A new block in a reply already on screen streamed in whole. One
        // whose kind changed (pipes becoming a table) replaces itself.
        let arrives = !isNew && previous[block.id] == nil && length > 0
        let arrivals = arrives ? [Arrival(offset: 0, time: now, duration: activeDuration)] : []
        item[block.id] = Record(kind: kind, length: length, arrivals: arrivals, cachedKind: useCache ? block.kind : nil, streamed: arrives)
        if arrives { result[block.id] = arrivals }
        continue
      }
      record.arrivals.removeAll { now - $0.time >= $0.duration || $0.offset >= length }
      if length > record.length {
        let stagger = chunkStagger()
        let start = stagger > 0 ? max(now, (record.arrivals.last?.time ?? -.infinity) + stagger) : now
        record.arrivals.append(Arrival(offset: record.length, time: start, duration: activeDuration))
        record.streamed = true
        grownArrivals += 1
      }
      record.length = length
      record.cachedKind = useCache ? block.kind : nil
      item[block.id] = record
      if !record.arrivals.isEmpty { result[block.id] = record.arrivals }
    }
    return result
  }

  /// A block's kind and how many characters it shows. Kinds without
  /// characters fade in whole when they arrive.
  private static func measure(_ kind: OpenCodeMarkdownBlock.Kind, previous: Record? = nil) -> (kind: Int, length: Int) {
    switch kind {
    case let .paragraph(text): return (0, text.characters.count)
    case let .numberedItem(_, text), let .listItem(_, _, text): return (1, text.characters.count)
    case let .blockquote(text): return (2, text.characters.count)
    case let .heading(_, text): return (3, text.characters.count)
    case let .code(code):
      let prevUTF8Count = if let previous, case let .code(prevCode) = previous.cachedKind {
        prevCode.source.utf8.count
      } else {
        -1
      }
      if let previous, case let .code(prevCode) = previous.cachedKind,
         prevUTF8Count >= 0,
         code.source.utf8.count >= prevUTF8Count,
         prevCode.source.utf8.last != 0x0D,
         code.source.utf8.prefix(prevUTF8Count).elementsEqual(prevCode.source.utf8) {
        let deltaUTF8 = code.source.utf8.dropFirst(prevUTF8Count)
        if deltaUTF8.allSatisfy({ $0 < 0x80 && $0 != 0x0D }) {
          return (4, previous.length + deltaUTF8.count)
        }
        let splitIdx = code.source.utf8.index(code.source.utf8.startIndex, offsetBy: prevUTF8Count)
        return (4, previous.length + code.source[splitIdx...].count)
      }
      return (4, code.source.count)
    case .table: return (5, 1)
    case .image: return (6, 1)
    case .pullRequest: return (7, 1)
    case .divider: return (8, 1)
    case .files: return (9, 1)
    case .math: return (10, 1)
    case .mermaid: return (11, 1)
    }
  }
}

extension EnvironmentValues {
  @Entry var transcriptTextReveal: TranscriptTextReveal?
}
