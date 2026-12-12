import Foundation
import Synchronization

/// One async request whose completion arrives on a callback thread and whose
/// cancellation must reach an API that takes it from somewhere else (PhotoKit's
/// request ID, a map snapshotter's `cancel()`), resuming its continuation
/// exactly once.
///
/// `arm` attaches the continuation; `started(_:)` hands over the request's own
/// cancel once it exists, so a cancellation that came first still reaches it;
/// `finish` and `cancel` resume once, and the underlying request is cancelled
/// outside the lock (a `-[MKMapSnapshotter cancel]` never calls back, and a
/// PhotoKit cancel can call back synchronously).
nonisolated final class OneShotRequestGate<Value: Sendable>: Sendable {
  private struct State {
    var continuation: CheckedContinuation<Value?, Never>?
    var cancelRequest: (@Sendable () -> Void)?
    var isStarted = false
    var isCancelled = false
    var isFinished = false
    var cancelSent = false
  }

  private let state = Mutex(State())

  var isCancelled: Bool {
    state.withLock { $0.isCancelled }
  }

  /// Arms the continuation. False when the gate was already cancelled or
  /// finished, having resumed it with nil.
  func arm(_ continuation: CheckedContinuation<Value?, Never>) -> Bool {
    let resumeImmediately = state.withLock { current -> Bool in
      if current.isCancelled || current.isFinished {
        current.isFinished = true
        return true
      }
      current.continuation = continuation
      return false
    }
    if resumeImmediately {
      continuation.resume(returning: nil)
      return false
    }
    return true
  }

  /// The underlying request exists: cancel it now if cancellation came first.
  func started(_ cancelUnderlying: @escaping @Sendable () -> Void) {
    let shouldCancel = state.withLock { current -> Bool in
      current.cancelRequest = cancelUnderlying
      current.isStarted = true
      guard current.isCancelled, !current.cancelSent else { return false }
      current.cancelSent = true
      return true
    }
    if shouldCancel { cancelUnderlying() }
  }

  /// Ends the request. A cancelled or failed result, and any result after
  /// cancellation, reads as nil.
  func finish(_ value: Value?, failed: Bool = false) {
    let outcome: (continuation: CheckedContinuation<Value?, Never>?, value: Value?) = state.withLock { current in
      guard !current.isFinished else { return (nil, nil) }
      current.isFinished = true
      let continuation = current.continuation
      current.continuation = nil
      return (continuation, current.isCancelled || failed ? nil : value)
    }
    outcome.continuation?.resume(returning: outcome.value)
  }

  func cancel() {
    let outcome: (cancel: (@Sendable () -> Void)?, continuation: CheckedContinuation<Value?, Never>?) = state.withLock { current in
      let cancel: (@Sendable () -> Void)? = current.isStarted && !current.cancelSent ? current.cancelRequest : nil
      if cancel != nil { current.cancelSent = true }
      current.isCancelled = true
      current.isFinished = true
      let continuation = current.continuation
      current.continuation = nil
      return (cancel, continuation)
    }
    outcome.cancel?()
    outcome.continuation?.resume(returning: nil)
  }
}
