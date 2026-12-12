import Foundation

#if DEBUG
/// Detects a row removed and restored within five seconds, independently of
/// cell reuse or whether that row is currently onscreen. IDs only, no content.
nonisolated struct TranscriptSnapshotTrace {
  var sessionID: String?
  var previous: Set<String> = []
  var missing: [String: TimeInterval] = [:]

  mutating func record(sessionID: String?, ids: [String], now: TimeInterval) -> (vanished: [String], reappeared: [String]) {
    if self.sessionID != sessionID {
      self.sessionID = sessionID
      previous = []
      missing = [:]
    }
    missing = missing.filter { now - $0.value <= 5 }
    let current = Set(ids)
    let vanished = previous.subtracting(current).sorted()
    for id in vanished { missing[id] = now }
    let reappeared = current.filter { missing[$0] != nil }.sorted()
    for id in reappeared { missing[id] = nil }
    previous = current
    return (vanished, reappeared)
  }
}
#endif

/// A stable, list-sized unit of transcript presentation.
nonisolated enum TranscriptEntry: Identifiable, Equatable, Sendable {
  case single(OpenCodeTranscriptItem)
  case userGroup(id: String, items: [OpenCodeTranscriptItem], startsTurn: Bool)
  case toolGroup(id: String, tools: [OpenCodeTranscriptItem])
  /// After a finished reply: actions on the whole reply, such as Copy.
  case replyEnd(id: String, blocks: [OpenCodeMarkdownBlock])

  var id: String {
    switch self {
    case let .single(item): item.id
    case let .userGroup(id, _, _): "user-\(id)"
    case let .toolGroup(id, _): "group-\(id)"
    case let .replyEnd(id, _): id
    }
  }

  /// IDs of all transcript items represented by this list entry.
  var itemIDs: [String] {
    switch self {
    case let .single(item): [item.id]
    case let .userGroup(_, items, _): items.map(\.id)
    case let .toolGroup(_, tools): tools.map(\.id)
    case .replyEnd: []
    }
  }

  /// Images produced by the tool calls this entry renders, in display order.
  var toolImageAttachments: [OpenCodeImageAttachment] {
    let tools: [OpenCodeTranscriptItem]
    switch self {
    case let .single(item): tools = [item]
    case let .toolGroup(_, items): tools = items
    case .userGroup, .replyEnd: return []
    }
    return tools.flatMap { item -> [OpenCodeImageAttachment] in
      guard case let .tool(_, call) = item else { return [] }
      return call.imageAttachments
    }
  }

  /// One chip per original in a tool group, separate from the image mosaic.
  var toolMovies: [OpenCodeTranscriptFile] {
    guard case let .toolGroup(_, tools) = self else { return [] }
    var seen = Set<String>()
    return tools.flatMap { item -> [OpenCodeTranscriptFile] in
      guard case let .tool(_, call) = item else { return [] }
      return (call.movies ?? []).filter { seen.insert($0.mediaHash ?? $0.id).inserted }
    }
  }

  /// The members of a group whose members can move between rows: a tool
  /// group's tools and notices, or a prompt's items.
  var groupMembers: [OpenCodeTranscriptItem]? {
    switch self {
    case let .toolGroup(_, tools): tools
    case let .userGroup(_, items, _): items
    case .single, .replyEnd: nil
    }
  }

  /// The prompt ID represented by a user group.
  var userMessageID: String? {
    guard case let .userGroup(_, items, _) = self else { return nil }
    return items.first.flatMap(Self.promptID(for:))
  }

  /// Image rows use the decoder's deterministic `<prompt-id>-images` suffix.
  static func promptID(for item: OpenCodeTranscriptItem) -> String? {
    switch item {
    case let .userText(id, _, _): id
    case let .userImages(id, _) where id.hasSuffix("-images"):
      String(id.dropLast("-images".count))
    case let .userImages(id, _): id
    case let .userFiles(id, _) where id.hasSuffix("-files"):
      String(id.dropLast("-files".count))
    case let .userFiles(id, _): id
    default: nil
    }
  }

  /// A session created without a model gets its first one as a switch from
  /// nothing ahead of anything else (the phone creates, then applies its
  /// model): that's no switch. Read from all the loaded items, so a later
  /// window of them doesn't mistake a real switch for one.
  static func sessionStartModelIDs(in items: [OpenCodeTranscriptItem]) -> Set<String> {
    var ids: Set<String> = []
    for item in items {
      switch item {
      case let .modelSwitch(id, _, .none, _): ids.insert(id)
      case .modelSwitch: continue
      default: return ids
      }
    }
    return ids
  }

  /// Groups raw transcript items into the entries rendered by the list.
  /// Each finished reply ends with a `replyEnd`; the last one only once the
  /// session stops running. Model switches take their names from `models`
  /// (`sessionStartModels`, from `sessionStartModelIDs`, are left out).
  static func build(
    from items: [OpenCodeTranscriptItem],
    isRunning: Bool = false,
    models: [OpenCodeModel] = [],
    sessionStartModels: Set<String>? = nil
  ) -> [TranscriptEntry] {
    let sessionStartModels = sessionStartModels ?? sessionStartModelIDs(in: items)
    enum Run: Equatable {
      case tools
      case user(promptID: String)
    }
    var entries: [TranscriptEntry] = []
    var run: [OpenCodeTranscriptItem] = []
    var kind: Run?

    func flush() {
      switch kind {
      case .tools: entries.append(.toolGroup(id: run[0].id, tools: run))
      case .user:
        let startsTurn = if case .userGroup? = entries.last { false } else { true }
        entries.append(.userGroup(id: run[0].id, items: run, startsTurn: startsTurn))
      case nil: break
      }
      run.removeAll()
      kind = nil
    }

    func append(_ item: OpenCodeTranscriptItem, to next: Run) {
      if kind != next { flush() }
      kind = next
      run.append(item)
    }

    var reply: [OpenCodeMarkdownBlock] = []
    var replyID: String?
    /// The turn already shows how its run ended: the run's idle message
    /// repeats its last step's error.
    var turnHasRunError = false
    func endReply() {
      if let replyID, !reply.isEmpty {
        flush()
        // Copy is an explicit action. Keep the already-parsed blocks instead
        // of serializing every completed reply on each streamed view update.
        entries.append(.replyEnd(id: "reply-end-\(replyID)", blocks: reply))
      }
      reply = []
      replyID = nil
    }

    for (index, item) in items.enumerated() {
      switch item {
      case let .tool(_, call) where call.name == "question"
        && (call.questions != nil || call.status == .running || call.status == .streaming):
        // A pending question is the dock's, even before its input has
        // streamed in; it joins the transcript answered.
        if call.status == .running || call.status == .streaming { continue }
        flush()
        entries.append(.single(item))
      case .tool, .notice:
        append(item, to: .tools)
      case .userText, .userImages, .userFiles:
        endReply()
        turnHasRunError = false
        append(item, to: .user(promptID: promptID(for: item) ?? item.id))
      case let .runError(_, error):
        if error.beforeReply && turnHasRunError { continue }
        turnHasRunError = true
        flush()
        entries.append(.single(item))
      case let .assistantMarkdown(id, blocks, _):
        flush()
        entries.append(.single(item))
        if reply.isEmpty { reply = blocks } else { reply += blocks }
        replyID = id
      case .compaction, .info, .undone:
        flush()
        entries.append(.single(item))
      case let .modelSwitch(id, model, previous, _):
        if sessionStartModels.contains(id) { continue }
        // It's recorded just before the send that applied it, which ends the
        // reply, unless the turn goes on: a steering send still waiting, or
        // more of the reply after it.
        if Self.switchEndsReply(at: index, in: items, isRunning: isRunning) { endReply() }
        flush()
        entries.append(.single(.modelSwitch(id: id, model: model, previous: previous, name: models.model(for: model)?.name)))
      case .sendFailure, .runRetry:
        continue
      }
    }
    flush()
    if !isRunning { endReply() }
    return entries
  }

  /// Where a window of `items` starting at `index` may start without splitting
  /// the entry `build` makes there: back to the first row of a tool group or of
  /// a send's rows, so a window never shows part of either.
  static func entryStart(at index: Int, in items: [OpenCodeTranscriptItem]) -> Int {
    enum Kind: Equatable {
      case passes
      case breaks
      case run(String)
    }
    func kind(_ item: OpenCodeTranscriptItem) -> Kind {
      switch item {
      case let .tool(_, call) where call.name == "question"
        && (call.questions != nil || call.status == .running || call.status == .streaming):
        call.status == .running || call.status == .streaming ? .passes : .breaks
      case .tool, .notice: .run("tools")
      case .userText, .userImages, .userFiles: .run("user:\(promptID(for: item) ?? item.id)")
      case .sendFailure, .runRetry: .passes
      default: .breaks
      }
    }
    guard index > 0, index < items.count else { return index }
    var first = index
    while first < items.count, kind(items[first]) == .passes { first += 1 }
    guard first < items.count, case .run = kind(items[first]) else { return index }
    let run = kind(items[first])
    var start = index
    var previous = index - 1
    while previous >= 0 {
      switch kind(items[previous]) {
      case .passes: break
      case run: start = previous
      default: return start
      }
      previous -= 1
    }
    return start
  }

  private static func switchEndsReply(at index: Int, in items: [OpenCodeTranscriptItem], isRunning: Bool) -> Bool {
    for item in items[(index + 1)...] {
      switch item {
      case .userText, .userImages, .userFiles: return true
      case .assistantMarkdown: return false
      default: continue
      }
    }
    return !isRunning
  }

  /// The entries at the end of the transcript: the last one, and when that
  /// is a finished reply's actions, the reply before it, whose height still
  /// moves the end.
  static func tail(of entries: [TranscriptEntry]) -> [TranscriptEntry] {
    guard let last = entries.last else { return [] }
    guard case .replyEnd = last,
          let content = entries.last(where: { if case .replyEnd = $0 { false } else { true } }) else { return [last] }
    return [last, content]
  }

  /// Finds the list entry that contains a raw transcript item ID.
  static func entryID(containing itemID: String, in entries: [TranscriptEntry]) -> String? {
    entries.first { $0.itemIDs.contains(itemID) }?.id
  }
}

/// Assigns persistent diffable IDs while queued input is echoed by the server
/// and then promoted into transcript history. The view controller owns the
/// resulting maps; this pure planner also preserves regrouped member overlap.
nonisolated struct TranscriptRowIdentityPlan: Equatable, Sendable {
  var entryStableIDs: [String: String]
  var queuedStableIDs: [String: String]
  var promotedEntryIDs: Set<String>
  var supersededQueuedIDs: Set<String>

  static func make(
    previousEntries: [TranscriptEntry],
    previousQueued: [OpenCodeQueuedInput],
    previousEntryStableIDs: [String: String],
    previousQueuedStableIDs: [String: String],
    entries: [TranscriptEntry],
    queued: [OpenCodeQueuedInput]
  ) -> Self {
    var availableQueued = previousQueued.map { input in
      (input: input, stableID: previousQueuedStableIDs[input.id] ?? input.id)
    }
    var entryStableIDs: [String: String] = [:]
    var promotedEntryIDs: Set<String> = []
    // Two rows never share a diffable ID: a taken one is never handed out again.
    var takenStableIDs: Set<String> = []
    func take(_ stableID: String, avoiding reserved: Set<String> = []) -> String {
      var candidate = stableID
      var suffix = 2
      while takenStableIDs.contains(candidate) || reserved.contains(candidate) {
        candidate = "\(stableID)#\(suffix)"
        suffix += 1
      }
      takenStableIDs.insert(candidate)
      return candidate
    }

    func sameMemberIDs(_ lhs: [OpenCodeTranscriptItem]?, _ rhs: [OpenCodeTranscriptItem]?) -> Bool {
      switch (lhs, rhs) {
      case (.none, .none):
        return true
      case let (.some(a), .some(b)):
        guard a.count == b.count else { return false }
        for index in a.indices where a[index].id != b[index].id { return false }
        return true
      default:
        return false
      }
    }

    // Fast path for streamed deltas: when the entry sequence and group member
    // IDs are unchanged in place, stable IDs carry over without rebuilding
    // group dictionaries or allocating member ID arrays.
    if entries.count == previousEntries.count,
       queued.isEmpty,
       previousQueued.isEmpty,
       previousEntryStableIDs.count == entries.count {
      var identicalOrder = true
      for index in entries.indices {
        let entry = entries[index]
        let previous = previousEntries[index]
        if entry.id != previous.id || previousEntryStableIDs[entry.id] == nil
          || !sameMemberIDs(previous.groupMembers, entry.groupMembers) {
          identicalOrder = false
          break
        }
      }
      if identicalOrder {
        return Self(
          entryStableIDs: previousEntryStableIDs,
          queuedStableIDs: [:],
          promotedEntryIDs: [],
          supersededQueuedIDs: []
        )
      }
    }

    // Groups whose members can move between rows (tool groups and a prompt's
    // items), by ID: only these are compared member by member.
    var previousGroups: [String: (index: Int, members: [OpenCodeTranscriptItem])] = [:]
    for (index, entry) in previousEntries.enumerated() {
      if let members = entry.groupMembers { previousGroups[entry.id] = (index, members) }
    }
    // Every row kept its name and every group its members (a streamed delta):
    // identities carry over as they are.
    let unchanged = entries.allSatisfy { entry in
      guard previousEntryStableIDs[entry.id] != nil else { return false }
      guard let members = entry.groupMembers else { return true }
      return sameMemberIDs(previousGroups[entry.id]?.members, members)
    }
    if unchanged {
      for entry in entries { entryStableIDs[entry.id] = take(previousEntryStableIDs[entry.id]!) }
    } else {
      // Which old group each member was in.
      var previousOwner: [String: Int] = [:]
      for (_, group) in previousGroups {
        for member in group.members { previousOwner[member.id] = group.index }
      }
      var matchedPreviousIndexes: Set<Int> = []

      // Exact names first. A group is named for its first member, so a group
      // that gathers members from rows around it can take a name another row
      // had (a delivered notice that history puts ahead of the read it was
      // shown after). Its identity then follows its tools: the name only
      // counts while it still holds that row's tools and none of its tools
      // came from an earlier row. Otherwise the earliest row it shares tools
      // with keeps its identity below, and the row on screen reconfigures
      // instead of being deleted and grown back.
      for entry in entries {
        guard let stableID = previousEntryStableIDs[entry.id] else { continue }
        if let members = entry.groupMembers, let exact = previousGroups[entry.id] {
          let tools = members.filter(\.isGroupedTool).map(\.id)
          let exactTools = Set(exact.members.filter(\.isGroupedTool).map(\.id))
          let keepsItsTools = exactTools.isEmpty || tools.contains(where: exactTools.contains)
          let joinsEarlierRow = tools.contains { (previousOwner[$0] ?? .max) < exact.index }
          guard keepsItsTools, !joinsEarlierRow else { continue }
          matchedPreviousIndexes.insert(exact.index)
        }
        entryStableIDs[entry.id] = take(stableID)
      }

      // Then shared members: the earliest old row sharing tools with a new
      // one keeps its identity (notices don't count; they move between
      // groups), then rows sharing only notices; each old row once.
      var candidates: [(sharesTools: Bool, oldIndex: Int, tools: Int, newIndex: Int)] = []
      for (newIndex, entry) in entries.enumerated() where entryStableIDs[entry.id] == nil {
        guard let members = entry.groupMembers else { continue }
        var shared: [Int: Int] = [:]
        for member in members {
          guard let oldIndex = previousOwner[member.id], !matchedPreviousIndexes.contains(oldIndex) else { continue }
          shared[oldIndex, default: 0] += member.isGroupedTool ? 1 : 0
        }
        for (oldIndex, tools) in shared {
          candidates.append((tools > 0, oldIndex, tools, newIndex))
        }
      }
      candidates.sort { lhs, rhs in
        if lhs.sharesTools != rhs.sharesTools { return lhs.sharesTools }
        if lhs.oldIndex != rhs.oldIndex { return lhs.oldIndex < rhs.oldIndex }
        if lhs.tools != rhs.tools { return lhs.tools > rhs.tools }
        return lhs.newIndex < rhs.newIndex
      }
      for candidate in candidates {
        let entry = entries[candidate.newIndex]
        let old = previousEntries[candidate.oldIndex]
        guard entryStableIDs[entry.id] == nil, !matchedPreviousIndexes.contains(candidate.oldIndex),
              let stableID = previousEntryStableIDs[old.id], !takenStableIDs.contains(stableID) else { continue }
        entryStableIDs[entry.id] = take(stableID)
        matchedPreviousIndexes.insert(candidate.oldIndex)
      }

      let previousEntryIDs = Set(previousEntries.map(\.id))
      for entry in entries where entryStableIDs[entry.id] == nil {
        if !previousEntryIDs.contains(entry.id),
           let messageID = entry.userMessageID,
           let index = availableQueued.firstIndex(where: { !$0.input.isCompaction && $0.input.id == messageID }) {
          entryStableIDs[entry.id] = take(availableQueued.remove(at: index).stableID)
          promotedEntryIDs.insert(entry.id)
        } else {
          // A pending input keeps its own identity for its row.
          entryStableIDs[entry.id] = take(entry.id, avoiding: Set(availableQueued.map(\.stableID)))
        }
      }
    }

    var queuedStableIDs: [String: String] = [:]
    var supersededQueuedIDs: Set<String> = []
    let previousQueuedStableIDSet = Set(previousQueuedStableIDs.values)
    for input in queued {
      // A transcript row already shows this input (it was promoted, or the
      // bubble was there first, ahead of an inbox read): the pending row
      // never shows as well.
      let echo = input.isCompaction ? nil : entries.first(where: { $0.userMessageID == input.id })
      // The identity of a transcript row that already echoes this input.
      let echoStableID: String? = {
        guard let echo, let entryStableID = entryStableIDs[echo.id],
              promotedEntryIDs.contains(echo.id) || previousQueuedStableIDSet.contains(entryStableID)
        else { return nil }
        return entryStableID
      }()
      // A transcript row that left as this input arrived (a failed message
      // retried mid-run) hands it its identity, so the row reconfigures.
      let demotedStableID: String? = {
        guard echoStableID == nil, !input.isCompaction, !previousQueuedStableIDs.keys.contains(input.id),
              let previous = previousEntries.first(where: { $0.userMessageID == input.id }),
              !entries.contains(where: { $0.id == previous.id }),
              let stableID = previousEntryStableIDs[previous.id],
              !entryStableIDs.values.contains(stableID) else { return nil }
        return stableID
      }()
      let stableID = if let index = availableQueued.firstIndex(where: { $0.input.id == input.id }) {
        availableQueued.remove(at: index).stableID
      } else {
        echoStableID ?? demotedStableID ?? input.id
      }
      if echo != nil {
        // Hidden behind its echo, which shows under the same identity.
        queuedStableIDs[input.id] = stableID
        supersededQueuedIDs.insert(input.id)
      } else {
        queuedStableIDs[input.id] = take(stableID)
      }
    }

    return Self(
      entryStableIDs: entryStableIDs,
      queuedStableIDs: queuedStableIDs,
      promotedEntryIDs: promotedEntryIDs,
      supersededQueuedIDs: supersededQueuedIDs
    )
  }
}

private extension OpenCodeTranscriptItem {
  /// A group member that is the row's own work: a tool call, or a prompt's
  /// text, images or files. Notices move between groups as history settles.
  nonisolated var isGroupedTool: Bool {
    if case .notice = self { false } else { true }
  }
}
