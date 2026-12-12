import ComposableArchitecture
import Foundation
import Synchronization

/// A version of a transcript's rows above its last one
/// (`SessionFeature.State.itemsRevision`). Each is minted once, app-wide, so
/// two equal values mean the same rows, even across states.
nonisolated struct TranscriptItemsRevision: Equatable, Sendable {
  private static let minted = Atomic<UInt64>(0)
  let value: UInt64

  init() { value = Self.minted.add(1, ordering: .relaxed).newValue }

  /// Bookkeeping, not state: two states with the same rows are equal
  /// whichever revisions they carry.
  static func == (_: Self, _: Self) -> Bool { true }
}

extension SessionFeature.State {
    /// Puts `item` at `index`. A streamed update to the last row, same ID,
    /// keeps `itemsRevision`: the rows above it haven't changed.
    mutating func replaceItem(at index: Int, with item: OpenCodeTranscriptItem) {
      let revision = itemsRevision
      let keepsRows = index == items.count - 1 && items[index].id == item.id
      items[index] = item
      if keepsRows { itemsRevision = revision }
    }

    /// Where the row with `id` is, looked for outward from `guess`: a
    /// window's edge sits about where its size says, so this finds it in a
    /// few steps however long the transcript. IDs are unique, so it's the
    /// same row `firstIndex` would find.
    func index(ofItemID id: String, near guess: Int) -> Int? {
      guard !items.isEmpty else { return nil }
      let guess = min(max(guess, 0), items.count - 1)
      var read = 0
      defer { TranscriptScan.record(read) }
      var distance = 0
      while true {
        let below = guess - distance, above = guess + distance
        guard below >= 0 || above < items.count else { return nil }
        if below >= 0 {
          read += 1
          if items[below].id == id { return below }
        }
        if distance > 0, above < items.count {
          read += 1
          if items[above].id == id { return above }
        }
        distance += 1
      }
    }

    /// Where the window starts by its size alone, before a browsing reader's
    /// edge or a group's start moves it back.
    var latestWindowStart: Int { max(0, items.count - visibleLimit) }

    /// The transcript as the server confirmed it, for caches: no message
    /// still in flight or failed, so a relaunch never shows one as sent.
    /// Failed ones come back from `UndeliveredPrompts` with their failure.
    var cacheableItems: [OpenCodeTranscriptItem] {
      items(excluding: optimisticPromptIDs.union(failedSends.ids))
    }

    /// Without failed sends' bubbles, which `restoreFailedSends` brings back.
    var itemsWithoutFailedSends: [OpenCodeTranscriptItem] {
      items(excluding: Set(failedSends.ids))
    }

    /// The first loaded row the transcript shows: the window's size back from
    /// the end, or where a browsing reader's window starts, moved back so it
    /// never starts partway through a tool group or a send's rows.
    var windowStart: Int {
      let latestStart = latestWindowStart
      let start = min(latestStart, browsingStartIndex ?? latestStart)
      return TranscriptEntry.entryStart(at: start, in: items)
    }

    var visibleItems: [OpenCodeTranscriptItem] {
      hidingUndone(Array(items[windowStart...]))
    }

    var firstVisibleItemID: String? {
      guard session?.revertMessageID == nil else { return visibleItems.first?.id }
      let start = windowStart
      return items.indices.contains(start) ? items[start].id : nil
    }

    /// Once drawn, keeps the window starting at the row it started at before
    /// an update (OC-375/386), so rows arriving at the end never take rows
    /// off its top.
    mutating func retainRenderedWindowStart(previousFirstID: String?) {
      guard hasRenderedFirstContentFrame, let previousFirstID else { return }
      let index = items.first?.id == previousFirstID ? 0
        : self.index(ofItemID: previousFirstID, near: latestWindowStart)
        ?? items.firstIndex(where: {
          let messageID = SessionFeature.messageID(for: $0)
          return messageID == previousFirstID || previousFirstID.hasPrefix(messageID + "-")
        })
      guard let index else { return }
      // A row removed below it must not pull an earlier one into view (a
      // reply's end showing up mid-run): then exactly the rows from it on.
      let nextLimit = windowStart < index ? items.count - index : max(visibleLimit, items.count - index)
      if visibleLimit != nextLimit { visibleLimit = nextLimit }
    }

    /// The window a reader back at the end settles to: the last
    /// `settledWindowEntries` entries (at least `baseVisibleLimit` rows)
    /// from the end, or from Revert to Here's boundary so the undone turns
    /// stay folded under it; back to the start of the turn it would cut
    /// (a reply's Copy and link previews take the whole turn), within
    /// `settledWindowCap` rows; and the New divider with the row above it.
    var settledVisibleLimit: Int {
      let end = revertBoundaryIndex ?? items.count
      var start = end
      for _ in 0..<SessionFeature.settledWindowEntries {
        guard start > 0 else { break }
        start = TranscriptEntry.entryStart(at: start - 1, in: items)
      }
      if start < end, start > 0, TranscriptEntry.promptID(for: items[start]) == nil,
         let prompt = items[..<start].lastIndex(where: { TranscriptEntry.promptID(for: $0) != nil }) {
        let cap = max(0, items.count - SessionFeature.settledWindowCap)
        start = min(start, TranscriptEntry.entryStart(at: max(prompt, cap), in: items))
      }
      var limit = max(SessionFeature.baseVisibleLimit, items.count - start)
      if let mark = newMessages, let index = items.lastIndex(where: { $0.id == mark.itemID }) {
        limit = max(limit, items.count - index + 1)
      }
      return limit
    }

    /// Where Revert to Here's undone rows start, when they're loaded.
    var revertBoundaryIndex: Int? {
      guard let boundary = session?.revertMessageID else { return nil }
      let rows = SessionFeature.MessageRows(boundary)
      return items.firstIndex { item in
        switch item {
        case .userText, .userImages, .userFiles: rows.contains(item)
        default: false
        }
      }
    }

    mutating func pinBrowsingWindowIfNeeded() {
      guard browsingWindowStartID != nil else { return }
      let start = windowStart
      let nextID = items.indices.contains(start) ? items[start].id : firstVisibleItemID
      if browsingWindowStartID != nextID {
        browsingWindowStartID = nextID
      }
    }

    var hasEarlierItems: Bool {
      items.count > visibleLimit
        // A restored cache can be browsed immediately, but do not start the
        // cursor chain from its stale edge. Wait for the authoritative newest
        // window to overlap it first; otherwise every page can be skipped while
        // searching for overlap and the final page reports a false conflict.
        || (earlierHistory != .exhausted && !isLoading
          && ((!hasRenderedFirstContentFrame
            && (earlierHistory != .unknownEdge || items.isEmpty || (refresh == nil && items.count >= SessionFeature.initialFetchLimit)))
            || initialTranscriptIsFresh)
          && !(items.isEmpty && initialTranscriptIsFresh && earlierHistory == .unknownEdge))
    }

    /// Whether a transcript request is in flight or the first load has not yet been attempted.
    var isTranscriptLoading: Bool {
      isLoading || isLoadingEarlier
        || (!initialTranscriptIsFresh
          && (refresh != nil || initialTranscriptRequestIsExternal || (!isDraft && nextRefreshID == 0 && loadError == nil))
          && items.isEmpty)
    }

    /// Whether the empty-session placeholder may be shown.
    var showsEmptyState: Bool {
      !isDraft && initialTranscriptIsFresh && items.isEmpty && queuedInputs.isEmpty
        && !isRunning && !isTranscriptLoading && !hasEarlierItems && earlierHistoryError == nil
    }
}
