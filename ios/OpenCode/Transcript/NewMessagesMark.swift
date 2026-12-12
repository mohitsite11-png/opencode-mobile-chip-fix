import ComposableArchitecture
import Foundation
import Synchronization

/// What arrived while the reader was away: from the first row that wasn't on
/// screen when they last left the session (another session, or the app). The
/// list brings them to it at the end, sliding it up when they're watching.
/// A New divider sits above it when it doesn't fit on screen.
nonisolated struct NewMessagesMark: Equatable, Sendable {
  /// The first transcript item the reader hadn't seen.
  var itemID: String
  /// The last item it covered: more arriving below makes a new mark, so the
  /// list brings the reader to them too.
  var lastItemID: String? = nil
  /// Changes whenever the divider moves to another item, so the list lands
  /// on each mark once.
  var generation: Int

  /// The first item in `items` that isn't in `seen`, or nil when nothing is
  /// new. Client-side rows (`info-` notices, send failures) never count as
  /// new, nor do the reader's own messages, from this phone or another
  /// client: like a chat app, sending one reads everything above it.
  /// Messages an agent sent into the session (`source`) are news.
  /// Rows in `watched` streamed in while the reader watched: seen, though
  /// rows a read brings in above them may not have been.
  static func firstUnseen(
    in items: [OpenCodeTranscriptItem],
    seen: Set<String>,
    watched: Set<String> = [],
    viewedMilliseconds: Int64? = nil,
    unread: Bool = false
  ) -> String? {
    guard !seen.isEmpty || unread || viewedMilliseconds != nil else { return nil }
    func isSeen(_ item: OpenCodeTranscriptItem) -> Bool {
      if seen.contains(item.id) { return true }
      if let viewedMilliseconds, TranscriptTimeStamps.isAtOrBefore(viewedMilliseconds, id: item.id) == true {
        return true
      }
      return false
    }
    // After the last row they saw: older rows paged in or a notice placed in
    // an earlier turn aren't news. Found from the end, so a long session's
    // read history is never walked; only the tail after it is.
    let afterSeen = items.lastIndex(where: isSeen).map { $0 + 1 } ?? items.startIndex
    TranscriptScan.record(items.count - afterSeen + (afterSeen > items.startIndex ? 1 : 0))
    // A viewed time alone marks only if something after it carries a later time.
    if seen.isEmpty, !unread, let cutoff = viewedMilliseconds,
       !items[afterSeen...].contains(where: { TranscriptTimeStamps.isAtOrBefore(cutoff, id: $0.id) == false }) {
      return nil
    }
    let isOwn = ownPrompts(in: items[afterSeen...])
    let start = items[afterSeen...].lastIndex(where: isOwn).map { $0 + 1 } ?? afterSeen
    return items[start...].first { item in
      if isSeen(item) || watched.contains(item.id) || item.id.hasPrefix("info-") { return false }
      switch item {
      case .sendFailure, .runRetry, .undone: return false
      default: return true
      }
    }?.id
  }

  /// Whether a row is part of the reader's own message, from any client;
  /// a message an agent sent into the session isn't theirs.
  static func ownPrompts(in items: some Sequence<OpenCodeTranscriptItem>) -> (OpenCodeTranscriptItem) -> Bool {
    let agentPrompts = Set(items.compactMap { item -> String? in
      if case let .userText(id, _, source) = item, source != nil { return id }
      return nil
    })
    return { item in TranscriptEntry.promptID(for: item).map { !agentPrompts.contains($0) } ?? false }
  }

#if DEBUG
  /// Counts the rows the mark's span reads (a turn rebuilt, the own-message
  /// check) while a test holds it, so the test can prove a streamed row
  /// doesn't read the transcript again.
  nonisolated final class Tally: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func add(_ rows: Int) { value.withLock { $0 += rows } }
  }
  @TaskLocal static var tally: Tally?
  static func recordSpan(_ rows: Int) { tally?.add(rows) }
#else
  static func recordSpan(_ rows: Int) {}
#endif
}

/// Unseen baseline kept when a settled mark starts at the top of a paged
/// window (`earlierHistory != .exhausted`), so loading an earlier page can
/// move the divider to the true first unseen row.
nonisolated struct NewMessagesEarlierBaseline: Equatable, Sendable {
  var seen: Set<String>
  var watched: Set<String>
  var viewedMilliseconds: Int64?
  var unread: Bool
}

/// New rows from `itemID` through `lastItemID` (of `count` rows) that start
/// no entry of their own.
nonisolated struct NewMessagesFold: Equatable, Sendable {
  var itemID: String
  var lastItemID: String?
  var count: Int

  /// Live events that only add text or tool input, never changing which rows
  /// start an entry (a tool's name or status: a question answered joins the
  /// transcript), so a fold found before them still holds.
  static func keepsShapes(_ events: [OpenCodeLiveContentEvent]) -> Bool {
    events.allSatisfy {
      switch $0 {
      case .stepStarted, .stepStreamed, .stepEnded, .textStarted, .textDelta, .textEnded,
           .reasoningStarted, .reasoningDelta, .reasoningEnded, .toolInputDelta, .toolInputEnded:
        true
      case .toolInputStarted, .toolCalled, .toolProgress, .toolSucceeded, .toolFailed:
        false
      }
    }
  }
}

/// Where the list draws the New divider: above the first entry holding an
/// item from the mark onward.
nonisolated struct NewMessagesPlacement: Equatable, Sendable {
  var entryID: String
  var generation: Int

  /// The reader has read past the divider once its bottom is above the top
  /// of what they can see, which is under the header, not the list's top.
  static func isPassed(dividerMaxY: CGFloat, offsetY: CGFloat, topInset: CGFloat) -> Bool {
    dividerMaxY <= offsetY + topInset
  }

  /// At the end with any of the divider still below the header (a reply a
  /// screen tall leaves it straddling the header's edge): everything under
  /// it is on screen.
  static func isOnLastScreen(dividerMaxY: CGFloat, offsetY: CGFloat, topInset: CGFloat, end: CGFloat) -> Bool {
    offsetY >= end - 1 && !isPassed(dividerMaxY: dividerMaxY, offsetY: offsetY, topInset: topInset)
  }

  static func resolve(_ mark: NewMessagesMark?, items: [OpenCodeTranscriptItem], entries: [TranscriptEntry]) -> Self? {
    guard let mark, let start = items.firstIndex(where: { $0.id == mark.itemID }) else { return nil }
    let newIDs = Set(items[start...].map(\.id))
    // An entry that starts with something new: a group the reader already
    // had on screen stays above the divider.
    guard var index = entries.firstIndex(where: { $0.itemIDs.first.map(newIDs.contains) ?? false }) else { return nil }
    // A message dated with a time just above it: the divider goes above both.
    if index > 0, case let .single(.info(id, _)) = entries[index - 1], id.hasPrefix(TranscriptTimeStamps.prefix) { index -= 1 }
    return .init(entryID: entries[index].id, generation: mark.generation)
  }
}

extension SessionFeature.State {
  /// Rows kept above the New divider.
  static let newMessagesContext = 20

  /// What was on screen as the reader leaves, kept until the read that
  /// follows their return settles what's new.
  mutating func noteLeaving() {
    guard !isDraft else { return }
    let unreadMarkID = newMessages?.itemID
    let earlierBaseline = newMessagesEarlierBaseline
    // What it marked has been in front of the reader: the divider goes while
    // they're away, so the next one arrives fresh rather than moving.
    newMessages = nil
    newMessagesFitThrough = nil
    newMessagesEarlierBaseline = nil
    guard newMessagesBaseline == nil else { return }
    let seen: Set<String>
    if let earlierBaseline {
      seen = earlierBaseline.seen
      newMessagesBaseline = seen
      newMessagesBaselineTimestamp = earlierBaseline.viewedMilliseconds
      newMessagesUnread = earlierBaseline.unread
      newMessagesWatched = earlierBaseline.watched
    } else if let unreadMarkID, let index = items.lastIndex(where: { $0.id == unreadMarkID }) {
      seen = SessionFeature.SwitchSnapshot.seenTail(items[..<index])
      newMessagesBaseline = seen
      newMessagesBaselineTimestamp = nil
      newMessagesUnread = index == items.startIndex
      newMessagesWatched = []
    } else {
      seen = SessionFeature.SwitchSnapshot.seenTail(items[...])
      newMessagesBaseline = seen
      newMessagesBaselineTimestamp = nil
      newMessagesUnread = false
      newMessagesWatched = []
    }
  }

  /// Opening a session: what the reader saw last time they were here, or,
  /// when this run hasn't shown it, the saved copy it opens with.
  mutating func noteOpening(
    seen: Set<String>?,
    viewedMilliseconds: Int64? = nil,
    unread: Bool = false
  ) {
    guard !isDraft else { return }
    let baseline: Set<String>? = if let seen, !seen.isEmpty {
      seen
    } else if unread || viewedMilliseconds != nil {
      []
    } else if let seen {
      seen
    } else {
      items.isEmpty ? nil : Set(items.map(\.id))
    }
    newMessagesBaseline = baseline
    newMessagesBaselineTimestamp = viewedMilliseconds
    newMessagesUnread = unread
    newMessagesEarlierBaseline = nil
    newMessagesWatched = []
    updateNewMessagesMark(settles: false)
  }

  /// The reader sent a message: everything above it is read, so the divider
  /// goes and nothing waiting to be settled counts as new.
  mutating func noteOwnSend() {
    newMessages = nil
    newMessagesFitThrough = nil
    newMessagesBaseline = nil
    newMessagesBaselineTimestamp = nil
    newMessagesUnread = false
    newMessagesEarlierBaseline = nil
    newMessagesWatched = []
  }

  /// A mark that fit on screen showed at the bottom without the divider: in
  /// front of the reader, its rows are seen, so only what comes after them
  /// can make a divider. (While away the list keeps measuring the whole
  /// span: rows that each fit can add up to a backlog that doesn't.)
  mutating func absorbFittingNewMessages() {
    guard let through = newMessagesFitThrough else { return }
    newMessagesFitThrough = nil
    guard let baseline = newMessagesBaseline, let end = items.firstIndex(where: { $0.id == through }) else { return }
    newMessagesBaseline = baseline.union(items[...end].map(\.id))
    newMessagesBaselineTimestamp = nil
    newMessagesUnread = false
  }

  /// Places the divider above the first row the reader hasn't seen. The read
  /// after their return `settles` it: with nothing new the divider goes, and
  /// what arrives from then on arrives in front of them. The list draws that
  /// divider only when what it marks doesn't fit on screen (`newMessagesFit`);
  /// without one the mark is still placed, and is what lets a following reader
  /// glide to what arrived instead of the rows landing in one frame. Only rows
  /// that `keptShapes` (grew or were added, `NewMessagesFold.keepsShapes`) may
  /// reuse a fold found before.
  mutating func updateNewMessagesMark(settles: Bool, keptShapes: Bool = false) {
    if !keptShapes { newMessagesFolded = nil }
    let seen = newMessagesBaseline
    let watched = newMessagesWatched
    let viewedMilliseconds = newMessagesBaselineTimestamp
    let unread = newMessagesUnread
    defer {
      if settles {
        newMessagesBaseline = nil
        newMessagesBaselineTimestamp = nil
        newMessagesUnread = false
        newMessagesWatched = []
      }
    }
    guard let seen else { return }
    if let itemID = NewMessagesMark.firstUnseen(
      in: items, seen: seen, watched: watched,
      viewedMilliseconds: viewedMilliseconds, unread: unread
    ),
       let index = items.lastIndex(where: { $0.id == itemID }) {
      let lastItemID = items.last?.id
      let moves = newMessages?.itemID != itemID || newMessages?.lastItemID != lastItemID
      // Everything new joined a group the reader already had on screen: no
      // row to put the divider above, so nothing is marked. A mark kept
      // anyway would wake on the next row to stream in front of them. A mark
      // already on this row found its entry; rows arriving after it can't
      // fold it into an earlier one.
      let span = NewMessagesFold(itemID: itemID, lastItemID: lastItemID, count: items.count)
      guard !moves || newMessages?.itemID == itemID || (newMessagesFolded != span && startsAnEntry(from: index)) else {
        newMessages = nil
        newMessagesFolded = span
        return
      }
      // The divider and what's below it show, however many arrived, with the
      // usual window's worth above it: landing at the divider mustn't put the
      // reader at the top, paging in more history under them.
      // Short of every loaded row while older history may still come: a
      // window that reaches them all asks for it.
      // The context comes with the first frame only: rows added above the
      // reader once it's drawn would page in under them.
      let needed = items.count - index + 1
      let reach = items.count - index + Self.newMessagesContext
      let context = hasRenderedFirstContentFrame ? needed : min(earlierHistory == .exhausted ? items.count : items.count - 1, reach)
      visibleLimit = max(visibleLimit, needed, context)
      if moves {
        // Measured again as a whole: an earlier fit says nothing about it.
        newMessagesFitThrough = nil
        newMessagesGeneration += 1
        newMessages = NewMessagesMark(itemID: itemID, lastItemID: lastItemID, generation: newMessagesGeneration)
      }
      if settles {
        let mayHaveEarlierUnseen = index == items.startIndex
          && earlierHistory != .exhausted
          && (earlierHistory != .unknownEdge || items.count >= SessionFeature.initialFetchLimit)
        newMessagesEarlierBaseline = mayHaveEarlierUnseen
          ? NewMessagesEarlierBaseline(seen: seen, watched: watched, viewedMilliseconds: viewedMilliseconds, unread: unread)
          : nil
      }
    } else if settles {
      newMessages = nil
      newMessagesEarlierBaseline = nil
    }
  }

  /// Recomputes a settled mark when an earlier history page prepends rows
  /// above a tail window that had overflowed the seen boundary.
  mutating func recomputeNewMessagesAfterEarlierHistory() {
    guard let earlier = newMessagesEarlierBaseline else { return }
    newMessagesBaseline = earlier.seen
    newMessagesWatched = earlier.watched
    newMessagesBaselineTimestamp = earlier.viewedMilliseconds
    newMessagesUnread = earlier.unread
    updateNewMessagesMark(settles: true)
  }

  /// Whether some entry starts at or after the item at `index`: an item
  /// folded into a group that started earlier has no row of its own.
  private func startsAnEntry(from index: Int) -> Bool {
    // Groups never cross the reader's own message: build from the turn's.
    let turn = items[..<index].lastIndex { TranscriptEntry.promptID(for: $0) != nil } ?? items.startIndex
    NewMessagesMark.recordSpan(items.count - turn)
    let ids = Set(items[index...].map(\.id))
    return TranscriptEntry.build(from: Array(items[turn...])).contains { $0.itemIDs.first.map(ids.contains) ?? false }
  }

  /// Rows that streamed in while the reader watched, before the read after
  /// their return settled: seen, so the read never marks them.
  mutating func noteWatched(_ previousIDs: Set<String>) {
    guard newMessagesBaseline != nil else { return }
    for item in items where !previousIDs.contains(item.id) { newMessagesWatched.insert(item.id) }
  }

  mutating func noteWatched(itemID: String) {
    guard newMessagesBaseline != nil else { return }
    newMessagesWatched.insert(itemID)
  }

  /// The reader's own message (from another client, or spoken on a call)
  /// came in under the divider: like a send here, it reads what's above.
  mutating func clearNewMessagesAfterOwnPrompt() {
    guard let mark = newMessages, let start = items.firstIndex(where: { $0.id == mark.itemID }) else { return }
    let suffix = items[start...]
    NewMessagesMark.recordSpan(suffix.count)
    let isOwn = NewMessagesMark.ownPrompts(in: suffix)
    guard suffix.contains(where: isOwn) else { return }
    noteOwnSend()
  }

  /// Something came over the transcript (a subagent, its browser, Settings)
  /// or went: covered is away, uncovered is back, with what the stream
  /// brought meanwhile already read in.
  mutating func setTranscriptCovered(_ covered: Bool) {
    guard covered != isTranscriptCovered else { return }
    isTranscriptCovered = covered
    guard isVisible else { return }
    if covered {
      if hasRenderedFirstContentFrame, isSceneActive { noteLeaving() }
    } else {
      absorbFittingNewMessages()
      updateNewMessagesMark(settles: true)
    }
  }

  /// In front of the reader: on screen in an active foreground scene, with
  /// nothing over the transcript.
  var watchesTranscript: Bool {
    isVisible && isSceneActive && !isBackgrounded && !isTranscriptCovered
  }
}
