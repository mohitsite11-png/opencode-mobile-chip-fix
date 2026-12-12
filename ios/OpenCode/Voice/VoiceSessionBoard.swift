import Dependencies
import Foundation
import Synchronization

/// What the drawer knows about this server's sessions, published by Home
/// while a call is up so the delegator's session tools reuse it rather than
/// reading requests per session. Nothing here comes from a location-scoped
/// read the delegator made: pending requests are Home's bounded attention
/// refresh (`HomeFeature.attentionDirectories`).
nonisolated struct VoiceSessionBoard: Equatable, Sendable {
  var serverID: String
  /// Home's root sessions.
  var sessions: [OpenCodeSession]
  /// Running roots, subagents' runs included.
  var busyIDs: Set<String>
  /// Roots waiting on a permission or question (the drawer's orange).
  var attentionIDs: Set<String>
  /// The drawer's blue: unread and not muted.
  var unreadIDs: Set<String>
  /// Pins in drawer order.
  var pinnedIDs: [String]
  /// Directories Home's attention refresh reads. A running session outside
  /// them may be waiting without Home knowing.
  var attentionDirectories: Set<String>
  /// Home has a live event stream (or is briefly reconnecting after one), so
  /// its indicators are current.
  var isLive: Bool
  /// Home's latest attention read succeeded. Filled in by the client.
  var attentionKnown = false
  /// The drawer and composer, for a Developer Mode screenshot's app state.
  var home: VoiceAppState.Home? = nil

  /// A yes/no answer the tools can also report as unknown.
  enum Flag: Equatable, Sendable {
    case yes, no, unknown

    init(_ value: Bool) { self = value ? .yes : .no }

    var json: Any {
      switch self {
      case .yes: true
      case .no: false
      case .unknown: "unknown"
      }
    }
  }

  func isRunning(_ sessionID: String) -> Bool { busyIDs.contains(sessionID) }

  /// A session blocked on a request is still running, so an idle session has
  /// none. A running one is known only when Home's latest read succeeded and
  /// covered its directory; a failed read is never "no requests".
  func needsInput(_ session: OpenCodeSession, running: Bool) -> Flag {
    guard isLive else { return running ? .unknown : .no }
    if attentionIDs.contains(session.id) { return .yes }
    guard running else { return .no }
    guard attentionKnown, attentionDirectories.contains(session.directory) else { return .unknown }
    return .no
  }

  func unread(_ session: OpenCodeSession) -> Flag {
    if sessions.contains(where: { $0.id == session.id }) {
      return isLive ? Flag(unreadIDs.contains(session.id)) : .unknown
    }
    // Outside the drawer's list only the server's own read state is known.
    guard let idle = session.idleMilliseconds else { return .unknown }
    return Flag(idle > (session.viewedMilliseconds ?? -1))
  }
}

nonisolated struct VoiceSessionBoardClient: Sendable {
  /// Home's latest board, or nil when no call is up.
  var publish: @Sendable (_ board: VoiceSessionBoard?) -> Void
  /// Whether Home's latest attention read for a server succeeded.
  var attentionRead: @Sendable (_ serverID: String, _ succeeded: Bool) -> Void
  var current: @Sendable (_ serverID: String) -> VoiceSessionBoard?

  /// One process-wide store; tests make their own.
  static func inMemory() -> Self {
    struct Store {
      var board: VoiceSessionBoard?
      var attentionKnown: [String: Bool] = [:]
    }
    let store = Mutex(Store())
    return Self(
      publish: { board in store.withLock { $0.board = board } },
      attentionRead: { serverID, succeeded in store.withLock { $0.attentionKnown[serverID] = succeeded } },
      current: { serverID in
        store.withLock { store in
          guard var board = store.board, board.serverID == serverID else { return nil }
          board.attentionKnown = store.attentionKnown[serverID] ?? false
          return board
        }
      }
    )
  }
}

nonisolated extension VoiceSessionBoardClient: DependencyKey {
  static let liveValue = inMemory()
  static let testValue = Self(publish: { _ in }, attentionRead: { _, _ in }, current: { _ in nil })
}

nonisolated extension DependencyValues {
  var voiceSessionBoard: VoiceSessionBoardClient {
    get { self[VoiceSessionBoardClient.self] }
    set { self[VoiceSessionBoardClient.self] = newValue }
  }
}

extension HomeFeature.State {
  /// Everything the board is built from, compared per action in its place.
  /// While nothing changed each collection compares by its buffer, so a
  /// call's caption deltas cost a few pointer checks instead of two rebuilds
  /// of the drawer's status, unread set and attention directories.
  struct VoiceSessionBoardInput: Equatable {
    /// Read and mute state, attention and whether activity shows; `busy` is
    /// left empty and compared through its sources below.
    var status: StatusSnapshot
    var sessions: [OpenCodeSession]
    var activeSessionIDs: Set<String>
    var parents: ParentSources
    var pinnedSessionKeys: [String]
    var openSessionID: String?
    var home: VoiceAppState.Home?
  }

  /// Nil between calls, so Home pays nothing for the board then.
  var voiceSessionBoardInput: VoiceSessionBoardInput? {
    guard sessionDetail?.voice != nil else { return nil }
    return VoiceSessionBoardInput(
      status: statusSnapshot(busy: []),
      sessions: sessions,
      activeSessionIDs: activeSessionIDs,
      parents: parentSources,
      pinnedSessionKeys: pinnedSessionKeys,
      openSessionID: sessionDetail?.session?.id,
      home: DeveloperMode.isEnabled ? voiceAppStateHome : nil
    )
  }

  /// The board while a call is up; nil otherwise. Built only when
  /// `voiceSessionBoardInput` changes.
  var voiceSessionBoard: VoiceSessionBoard? {
    guard sessionDetail?.voice != nil else { return nil }
    let prefix = server.persistenceID + "|"
    let status = statusSnapshot()
    return VoiceSessionBoard(
      serverID: server.persistenceID,
      sessions: sessions,
      busyIDs: status.busy,
      attentionIDs: status.attention,
      unreadIDs: Set(sessions.filter { status.isUnread($0) && !status.isMuted($0.id) }.map(\.id)),
      pinnedIDs: pinnedSessionKeys.compactMap { key in
        key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : nil
      },
      attentionDirectories: Set(HomeFeature.attentionDirectories(self)),
      isLive: status.showsActivity,
      home: DeveloperMode.isEnabled ? voiceAppStateHome : nil
    )
  }
}

/// Forgiving title matching for spoken queries: any word order, filler words
/// dropped, word prefixes, run-together words ("earpiece" for "ear piece"),
/// and one misheard letter in longer words.
nonisolated struct VoiceSessionSearch: Sendable {
  let phrase: String
  let terms: [String]

  private static let filler: Set<String> = [
    "a", "an", "the", "my", "our", "that", "this", "one", "ones", "session", "sessions",
    "about", "for", "on", "in", "of", "to", "and", "with", "chat", "conversation", "called", "named",
  ]

  init(_ query: String) {
    phrase = Self.normalize(query)
    let words = phrase.split(separator: " ").map(String.init)
    let meaningful = words.filter { !Self.filler.contains($0) }
    terms = meaningful.isEmpty ? words : meaningful
  }

  /// The most specific word, for a second server search when the phrase as a
  /// whole matches no title.
  var longestTerm: String? { terms.max { $0.count < $1.count } }

  /// Nil when the session doesn't match; higher is better.
  func score(_ session: OpenCodeSession) -> Int? {
    guard !terms.isEmpty else { return nil }
    let title = Self.normalize(session.title)
    if title == phrase { return 100 }
    if title.contains(phrase) { return 80 }
    let words = (title + " " + Self.normalize(URL(fileURLWithPath: session.directory).lastPathComponent))
      .split(separator: " ").map(String.init)
    let joined = words.joined()
    let matched = terms.filter { term in
      words.contains { $0.hasPrefix(term) || (term.count >= 5 && Self.withinOneEdit($0, term)) }
        || (term.count >= 4 && joined.contains(term))
    }.count
    if matched == terms.count { return 50 + matched * 5 }
    if matched > 0, matched * 2 >= terms.count { return 20 + matched * 5 }
    return nil
  }

  static func normalize(_ text: String) -> String {
    let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
    return String(folded.map { $0.isLetter || $0.isNumber ? $0 : " " })
      .split(separator: " ")
      .joined(separator: " ")
  }

  static func withinOneEdit(_ a: String, _ b: String) -> Bool {
    let a = Array(a), b = Array(b)
    guard abs(a.count - b.count) <= 1 else { return false }
    var i = 0, j = 0, edits = 0
    while i < a.count, j < b.count {
      if a[i] == b[j] { i += 1; j += 1; continue }
      edits += 1
      if edits > 1 { return false }
      if a.count > b.count { i += 1 } else if a.count < b.count { j += 1 } else { i += 1; j += 1 }
    }
    return edits + (a.count - i) + (b.count - j) <= 1
  }
}
