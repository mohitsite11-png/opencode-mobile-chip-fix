import Foundation
import Synchronization

/// Pairs one `URLSessionDataTask` with its continuation so cancellation before
/// or during `start` cancels the task and resumes the continuation once.
nonisolated final class CancellableTaskGate<Output: Sendable>: Sendable {
  private struct State {
    var continuation: CheckedContinuation<Output, any Error>?
    var task: URLSessionDataTask?
    var cancelled = false
  }

  private let state = Mutex(State())

  func run(_ task: URLSessionDataTask, delegate: any URLSessionDataDelegate) async throws -> Output {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { start(task, delegate: delegate, continuation: $0) }
    } onCancel: {
      finish(.failure(CancellationError()))
    }
  }

  func start(_ task: URLSessionDataTask, delegate: any URLSessionDataDelegate, continuation: CheckedContinuation<Output, any Error>) {
    let cancelled = state.withLock { state -> Bool in
      if state.cancelled { return true }
      state.continuation = continuation
      state.task = task
      return false
    }
    guard !cancelled else { return continuation.resume(throwing: CancellationError()) }
    task.delegate = delegate
    task.resume()
  }

  func finish(_ result: Result<Output, any Error>) {
    let (continuation, task) = state.withLock { state in
      defer {
        state.continuation = nil
        state.task = nil
      }
      if state.continuation == nil, case .failure(is CancellationError) = result { state.cancelled = true }
      return (state.continuation, state.task)
    }
    task?.cancel()
    continuation?.resume(with: result)
  }
}
