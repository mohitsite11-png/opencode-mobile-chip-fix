import ComposableArchitecture
import SwiftUI
import UIKit

@Reducer
struct CatchUpFeature {
  nonisolated static let receiptConcurrency = 4

  enum Disposition: Equatable, Sendable {
    case markRead
    case keepUnread
  }

  /// Enough to put an unread session back as it was if a Mark All receipt fails.
  struct ReadBackup: Equatable, Sendable {
    /// The idle watermark the receipt acknowledges.
    var idle: Int64
    var viewedMilliseconds: Int64?
    var locallyViewedMilliseconds: Int64?
    var readDate: Date?
    var wasManuallyUnread: Bool
  }

  struct Stack: Equatable {
    /// Sessions still to show; the first is the open card.
    var queue: [String]
    /// Cards already moved along, newest last, for Undo.
    var handled: [Handled] = []
    /// Where the reader was, restored on leaving.
    var returnSessionID: String?
    var returnComposerSessionID: String?
    var returnComposer = SessionFeature.State.DraftState()

    var composerTargetSessionID: String? {
      returnComposerSessionID ?? returnSessionID
    }

    struct Handled: Equatable {
      var sessionID: String
      var disposition: Disposition
      var idleMilliseconds: Int64?
      var updatedAt: Date
      var neededAttention: Bool

      /// New activity since the card was handled brings it back this pass.
      func isSuperseded(by session: OpenCodeSession, needsAttention: Bool) -> Bool {
        if needsAttention && !neededAttention { return true }
        if let idle = session.idleMilliseconds, let handledIdle = idleMilliseconds { return idle > handledIdle }
        return session.updatedAt > updatedAt
      }
    }

    mutating func dismissFront(
      session: OpenCodeSession,
      disposition: Disposition,
      neededAttention: Bool
    ) {
      guard queue.first == session.id else { return }
      queue.removeFirst()
      handled.append(Handled(
        sessionID: session.id,
        disposition: disposition,
        idleMilliseconds: session.idleMilliseconds,
        updatedAt: session.updatedAt,
        neededAttention: neededAttention
      ))
    }

    mutating func syncQueue(
      sessionsByID: [String: OpenCodeSession],
      candidates: [OpenCodeSession],
      needsCatchUp: (OpenCodeSession) -> Bool,
      needsAttention: (String) -> Bool
    ) {
      let front = queue.first
      queue = queue.filter { id in
        guard let session = sessionsByID[id] else { return false }
        return id == front || needsCatchUp(session)
      }
      let queued = Set(queue)
      let handledByID = Dictionary(handled.map { ($0.sessionID, $0) }, uniquingKeysWith: { _, latest in latest })
      for session in candidates where !queued.contains(session.id) {
        if let past = handledByID[session.id],
           !past.isSuperseded(by: session, needsAttention: needsAttention(session.id)) {
          continue
        }
        queue.append(session.id)
      }
    }
  }

  @ObservableState
  struct State: Equatable {
    struct ResolvedReceipt: Equatable {
      var sessionID: String
      var backup: ReadBackup
      var succeeded: Bool
    }

    var stack: Stack?
    /// Mark All's in-flight receipts, keyed by session ID: the row looks read at
    /// once, and a failed receipt puts it back if nothing else changed it.
    var markAllReceipts: [String: ReadBackup] = [:]
    /// Transient record of the card popped by `.undoTapped` for parent coordination.
    var lastUndone: Stack.Handled?
    /// Transient record of the stack exited by `.exitTapped` for parent coordination.
    var exitingStack: Stack?
    /// Transient record of the receipt settled by `.markAllReceiptResponse` for parent coordination.
    var lastResolvedReceipt: ResolvedReceipt?
    /// Catch Up just finished by its last card: the drawer's Catch Up row
    /// reads All Caught Up until it rests (`CatchUpFinish.swift`).
    var justFinished = false
    /// Real finishes so far: the row plays each one once, by this identity.
    var finishes = 0

    mutating func consumeLastUndone() -> Stack.Handled? {
      defer { lastUndone = nil }
      return lastUndone
    }

    mutating func consumeExitingStack() -> Stack? {
      defer { exitingStack = nil }
      return exitingStack
    }

    mutating func consumeLastResolvedReceipt() -> ResolvedReceipt? {
      defer { lastResolvedReceipt = nil }
      return lastResolvedReceipt
    }
  }

  enum Action: Equatable {
    case tapped
    case cardDismissed(sessionID: String, Disposition)
    case undoTapped
    case exitTapped
    /// The open card's title: leaves the stack for that session.
    case openTapped
    /// The drawer row's menu: reads every unread session, leaving waiting ones.
    case markAllReadTapped
    case markAllReceiptResponse(sessionID: String, idle: Int64, succeeded: Bool)
    /// The last card's flight is away and nothing is left: Catch Up closes
    /// itself, back to the drawer it was opened from.
    case finished(reducedMotion: Bool)
    /// The row's 0 becomes a check.
    case finishChecked
    /// The row has rested and folds away.
    case finishRested
    /// Unread or waiting work arrived before the row rested: the finish
    /// ends there, without its `.success`.
    case workArrived
  }

  nonisolated enum CancelID: Hashable, Sendable {
    case markAllReceipts
    case finish
  }

  @Dependency(\.continuousClock) var clock
  @Dependency(\.haptics) var haptics

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .undoTapped:
        guard let card = state.stack?.handled.popLast() else { return .none }
        state.stack?.queue.removeAll { $0 == card.sessionID }
        state.stack?.queue.insert(card.sessionID, at: 0)
        state.lastUndone = card
        haptics.play(.selection)
        return .none

      case .exitTapped:
        guard let exiting = state.stack else { return .none }
        state.stack = nil
        state.exitingStack = exiting
        return .none

      case .finished, .finishChecked, .finishRested, .tapped, .workArrived:
        return reduceFinish(&state, action)

      case let .markAllReceiptResponse(sessionID, idle, succeeded):
        // Reading or unreading the session since then supersedes the receipt.
        guard let backup = state.markAllReceipts[sessionID], backup.idle == idle else { return .none }
        state.markAllReceipts[sessionID] = nil
        state.lastResolvedReceipt = State.ResolvedReceipt(
          sessionID: sessionID,
          backup: backup,
          succeeded: succeeded
        )
        return .none

      case .cardDismissed,
           .openTapped,
           .markAllReadTapped:
        return .none
      }
    }
  }

  static func acknowledgeViews(
    _ receipts: [(sessionID: String, idle: Int64)],
    server: OpenCodeServer,
    openCodeClient: OpenCodeClient
  ) -> Effect<Action> {
    guard !receipts.isEmpty else { return .none }
    return .run { send in
      await withTaskGroup(of: Void.self) { group in
        func deliver(_ receipt: (sessionID: String, idle: Int64)) {
          group.addTask {
            let succeeded: Bool
            do throws(OpenCodeClientError) {
              try await openCodeClient.viewSession(server, receipt.sessionID, receipt.idle)
              succeeded = true
            } catch {
              succeeded = false
            }
            guard !Task.isCancelled else { return }
            await send(.markAllReceiptResponse(sessionID: receipt.sessionID, idle: receipt.idle, succeeded: succeeded))
          }
        }
        var waiting = receipts.makeIterator()
        for _ in 0..<Self.receiptConcurrency {
          guard let receipt = waiting.next() else { break }
          deliver(receipt)
        }
        while await group.next() != nil {
          if let receipt = waiting.next() { deliver(receipt) }
        }
      }
    }
    .cancellable(id: CancelID.markAllReceipts)
  }
}
