import Foundation

extension TranscriptListViewController {
  struct Configuration: Equatable {
    var server: OpenCodeServer = .init(url: "http://localhost:4096", username: "", password: "")
    var sessionID: String?
    var directory: String? = nil
    var historyGeneration: Int
    var entries: [TranscriptEntry]
    var hasEarlierItems: Bool
    var isLoadingEarlier: Bool
    var earlierHistoryError: String?
    var isLoading: Bool
    var showsEmptyState: Bool = true
    var isRunning: Bool
    var hasPendingRequests: Bool
    /// The Working line's orb, while the line shows.
    var working: WorkingActivity? = nil
    var showsMoveToBackground: Bool = false
    var actionableRunErrorID: String? = nil
    var actionableRunErrorActions: [OpenCodeRunError.Action] = []
    var subagents: [String: TranscriptSubagent] = [:]
    /// What the session IDs linked in replies name (`SessionLink`).
    var sessionLinks: [String: SessionLinkTarget] = [:]
    var isDraft: Bool
    var queuedInputs: [OpenCodeQueuedInput]
    /// Why each failed send failed, by message ID; its bubble offers Retry.
    var failedSends: [String: TranscriptSendFailure] = [:]
    /// A quiet line under a send that's taking a while, by message ID.
    var deliveryNotes: [String: String] = [:]
    /// Messages waiting in the queued pill: a steering row that leaves the
    /// transcript for one of these flies down into the pill.
    var queuedPillTexts: [String: String] = [:]
    var sentItemID: String?
    var sendGeneration: Int
    /// The New divider, above the first row that arrived while the reader
    /// was away.
    var newMessages: NewMessagesPlacement? = nil
    /// The REST snapshot this was made from (`PerfTimeline`); nil unless
    /// measuring.
    var snapshotRevision: Int? = nil

    /// Equal apart from a newer snapshot revision: what's shown is the same.
    func differsOnlyInSnapshotRevision(from other: Self) -> Bool {
      guard snapshotRevision != other.snapshotRevision else { return false }
      var revised = self
      revised.snapshotRevision = other.snapshotRevision
      return revised == other
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
      guard lhs.entries.count == rhs.entries.count,
            lhs.entries.last == rhs.entries.last,
            lhs.sessionID == rhs.sessionID,
            lhs.historyGeneration == rhs.historyGeneration,
            lhs.hasEarlierItems == rhs.hasEarlierItems,
            lhs.isLoadingEarlier == rhs.isLoadingEarlier,
            lhs.earlierHistoryError == rhs.earlierHistoryError,
            lhs.isLoading == rhs.isLoading,
            lhs.showsEmptyState == rhs.showsEmptyState,
            lhs.isRunning == rhs.isRunning,
            lhs.hasPendingRequests == rhs.hasPendingRequests,
            lhs.working == rhs.working,
            lhs.showsMoveToBackground == rhs.showsMoveToBackground,
            lhs.actionableRunErrorID == rhs.actionableRunErrorID,
            lhs.actionableRunErrorActions == rhs.actionableRunErrorActions,
            lhs.subagents == rhs.subagents,
            lhs.sessionLinks == rhs.sessionLinks,
            lhs.isDraft == rhs.isDraft,
            lhs.queuedInputs == rhs.queuedInputs,
            lhs.failedSends == rhs.failedSends,
            lhs.deliveryNotes == rhs.deliveryNotes,
            lhs.queuedPillTexts == rhs.queuedPillTexts,
            lhs.sentItemID == rhs.sentItemID,
            lhs.sendGeneration == rhs.sendGeneration,
            lhs.newMessages == rhs.newMessages,
            lhs.snapshotRevision == rhs.snapshotRevision,
            lhs.server == rhs.server,
            lhs.directory == rhs.directory
      else { return false }
      return lhs.entries == rhs.entries
    }

    /// The one entry that changed, when it is the tail assistant reply and
    /// nothing else in the configuration did. The copies' empty entries make
    /// `==` compare every field and no row, so a new field needs no entry
    /// here. A newer snapshot revision (only set while measuring) doesn't count.
    func differsOnlyInTailAssistantMarkdown(from other: Self) -> (entryID: String, entry: TranscriptEntry)? {
      guard !entries.isEmpty, entries.count == other.entries.count, isRunning else { return nil }
      var mine = self
      var theirs = other
      mine.entries = []
      theirs.entries = []
      mine.snapshotRevision = theirs.snapshotRevision
      guard mine == theirs else { return nil }
      let lastIndex = entries.count - 1
      guard entries[..<lastIndex] == other.entries[..<lastIndex] else { return nil }
      let newLast = entries[lastIndex]
      let oldLast = other.entries[lastIndex]
      guard newLast != oldLast,
            case let .single(.assistantMarkdown(newID, _, _)) = newLast,
            case let .single(.assistantMarkdown(oldID, _, _)) = oldLast,
            newID == oldID
      else { return nil }
      return (newID, newLast)
    }
  }
}
