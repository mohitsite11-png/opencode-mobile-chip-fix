import ComposableArchitecture
import Foundation

/// Live output of one server shell. Polls only while its view is on screen,
/// tails the newest bytes, and keeps a bounded window of the capture.
@Reducer
struct ShellOutputFeature {
  /// One read of the capture file; the server's default page size.
  nonisolated static let pageBytes = 64 * 1024
  /// How much of an existing capture the first read shows.
  nonisolated static let initialTailBytes = 256 * 1024
  /// The retained window while tailing; older bytes drop off the front.
  nonisolated static let retainedBytes = 1024 * 1024
  /// Load Earlier can grow the window up to this much, never further.
  nonisolated static let maximumRetainedBytes = 4 * 1024 * 1024
  nonisolated static let pollInterval: Duration = .seconds(1)
  nonisolated static let retryInterval: Duration = .seconds(3)
  nonisolated static let maximumRetryInterval: Duration = .seconds(30)

  /// A server that keeps failing is asked less often: 3, 6, 12, 24, then
  /// every 30 s. Traffic into a dead route can stall a VPN tunnel.
  nonisolated static func retryDelay(afterFailures failures: Int) -> Duration {
    min(retryInterval * (1 << min(max(failures - 1, 0), 4)), maximumRetryInterval)
  }
  /// Asks the server for the capture's size without reading any of it.
  nonisolated static let endOfCapture = 9_007_199_254_740_991

  @ObservableState
  struct State: Equatable, Identifiable {
    var id: String { shell.id }
    var server: OpenCodeServer
    var directory: String
    var shell: OpenCodeShell
    /// The retained output; it ends at `endCursor`.
    var output = ""
    /// Absolute byte offset of the first retained byte.
    var startCursor = 0
    /// The next byte to read; nil until the tail has been located.
    var endCursor: Int?
    var retainLimit = ShellOutputFeature.retainedBytes
    var isLoadingEarlier = false
    var isConfirmingStop = false
    var isStopping = false
    /// The server no longer has this shell: stopped here or elsewhere, or expired.
    var isUnavailable = false
    var errorMessage: String?

    init(server: OpenCodeServer, directory: String, shell: OpenCodeShell) {
      self.server = server
      self.directory = directory
      self.shell = shell
    }

    var isLoaded: Bool { endCursor != nil }
    var isRunning: Bool { shell.status == .running && !isUnavailable }
    var hasEarlierOutput: Bool { startCursor > 0 }
    var canLoadEarlier: Bool { hasEarlierOutput && output.utf8.count < ShellOutputFeature.maximumRetainedBytes }
  }

  enum Action: BindableAction, Equatable {
    case binding(BindingAction<State>)
    /// Sent by the view for its lifetime; polling stops when it ends.
    case task
    case tailLocated(start: Int)
    case outputReceived(OpenCodeShellOutputPage)
    case statusReceived(OpenCodeShell)
    case pollFailed(OpenCodeClientError)
    case loadEarlierTapped
    case earlierOutputReceived(start: Int, Result<OpenCodeShellOutputPage, OpenCodeClientError>)
    case stopTapped
    case stopConfirmed
    case stopFinished(OpenCodeClientError?)
    case copyOutputTapped
  }

  nonisolated private enum CancelID: Hashable, Sendable { case poll, earlier, stop }

  @Dependency(\.openCodeClient) var openCodeClient
  @Dependency(\.continuousClock) var clock
  @Dependency(\.haptics) var haptics
  @Dependency(\.pasteboard) var pasteboard
  @Dependency(\.shellOutputMeter) var shellOutputMeter

  var body: some Reducer<State, Action> {
    BindingReducer()

    Reduce { state, action in
      switch action {
      case .binding:
        return .none

      case .task:
        guard !state.isUnavailable, !state.isStopping,
              state.shell.status == .running || !state.isLoaded else { return .none }
        return poll(state)

      case let .tailLocated(start):
        guard state.endCursor == nil else { return .none }
        state.startCursor = start
        state.endCursor = start
        return .none

      case let .outputReceived(page):
        state.errorMessage = nil
        guard let end = state.endCursor, page.cursor > end else { return .none }
        state.output += page.output
        state.endCursor = page.cursor
        trimFront(&state)
        return .none

      case let .statusReceived(shell):
        state.errorMessage = nil
        state.shell.status = shell.status
        state.shell.exitCode = shell.exitCode
        state.shell.startedAt = shell.startedAt ?? state.shell.startedAt
        state.shell.completedAt = shell.completedAt
        if !state.isRunning { state.isConfirmingStop = false }
        return .none

      case let .pollFailed(error):
        if error.statusCode == 404 {
          state.isUnavailable = true
          state.isConfirmingStop = false
          state.errorMessage = nil
          if state.endCursor == nil { state.endCursor = 0 }
        } else {
          state.errorMessage = "Couldn’t refresh output"
        }
        return .none

      case .loadEarlierTapped:
        guard state.canLoadEarlier, !state.isLoadingEarlier, !state.isUnavailable else { return .none }
        let start = max(0, state.startCursor - Self.initialTailBytes)
        let limit = state.startCursor - start
        state.isLoadingEarlier = true
        let (server, directory, id) = (state.server, state.directory, state.shell.id)
        return .run { send in
          do throws(OpenCodeClientError) {
            let page = try await openCodeClient.shellOutput(server, directory, id, start, limit)
            await send(.earlierOutputReceived(start: start, .success(page)))
          } catch {
            await send(.earlierOutputReceived(start: start, .failure(error)))
          }
        }
        .cancellable(id: CancelID.earlier, cancelInFlight: true)

      case let .earlierOutputReceived(start, result):
        state.isLoadingEarlier = false
        switch result {
        case let .success(page):
          // The front moved while the page was in flight; it no longer joins up.
          guard page.cursor == state.startCursor, start < state.startCursor else { return .none }
          state.output = page.output + state.output
          state.startCursor = start
          state.retainLimit = min(Self.maximumRetainedBytes, max(state.retainLimit, state.output.utf8.count))
        case let .failure(error):
          if error.statusCode == 404 {
            state.isUnavailable = true
            state.isConfirmingStop = false
          }
          else { state.errorMessage = "Couldn’t load earlier output" }
        }
        return .none

      case .stopTapped:
        guard state.isRunning, !state.isStopping else { return .none }
        state.isConfirmingStop = true
        return .none

      case .stopConfirmed:
        state.isConfirmingStop = false
        guard state.isRunning, !state.isStopping else { return .none }
        state.isStopping = true
        state.errorMessage = nil
        haptics.play(.confirm)
        let (server, directory, id) = (state.server, state.directory, state.shell.id)
        let cursor = state.endCursor
        return .merge(
          .cancel(id: CancelID.poll),
          .run { send in
            // Stopping discards the server's capture: read what's left first.
            if let cursor, let page = try? await openCodeClient.shellOutput(server, directory, id, cursor, Self.pageBytes) {
              await send(.outputReceived(page))
            }
            do throws(OpenCodeClientError) {
              try await openCodeClient.stopShell(server, directory, id)
              await send(.stopFinished(nil))
            } catch {
              await send(.stopFinished(error))
            }
          }
          .cancellable(id: CancelID.stop, cancelInFlight: true)
        )

      case let .stopFinished(error):
        state.isStopping = false
        if let error, error.statusCode != 404 {
          haptics.play(.error)
          state.errorMessage = "Couldn’t stop shell"
          return poll(state)
        }
        state.shell.status = .killed
        state.isUnavailable = true
        return .none

      case .copyOutputTapped:
        guard !state.output.isEmpty else { return .none }
        haptics.play(.tap)
        let output = state.output
        let pasteboard = pasteboard
        return .run { _ in await pasteboard.setString(output) }
      }
    }
  }

  /// Status first, then every byte up to the capture's current size: output
  /// read after an exit is complete. Repeats while the command runs.
  private func poll(_ state: State) -> Effect<Action> {
    let (server, directory, id) = (state.server, state.directory, state.shell.id)
    let initialCursor = state.endCursor
    let wasRunning = state.shell.status == .running
    let shellOutputMeter = shellOutputMeter
    return .run { send in
      var cursor = initialCursor
      var isRunning = wasRunning
      var failures = 0
      while !Task.isCancelled {
        do throws(OpenCodeClientError) {
          if cursor == nil {
            let probe = try await openCodeClient.shellOutput(server, directory, id, Self.endOfCapture, 1)
            shellOutputMeter.record(id, probe.size)
            let start = max(0, probe.size - Self.initialTailBytes)
            await send(.tailLocated(start: start))
            cursor = start
          }
          if isRunning {
            let shell = try await openCodeClient.shell(server, directory, id)
            await send(.statusReceived(shell))
            isRunning = shell.status == .running
          }
          while let current = cursor {
            let page = try await openCodeClient.shellOutput(server, directory, id, current, Self.pageBytes)
            // The shell glyph's rate: the capture's size as each read finds it.
            shellOutputMeter.record(id, page.size)
            guard page.cursor > current else { break }
            await send(.outputReceived(page))
            cursor = page.cursor
            if page.cursor >= page.size { break }
          }
          guard isRunning else { return }
          failures = 0
          try? await clock.sleep(for: Self.pollInterval)
        } catch {
          guard !Task.isCancelled else { return }
          await send(.pollFailed(error))
          if error.statusCode == 404 { return }
          failures += 1
          try? await clock.sleep(for: Self.retryDelay(afterFailures: failures))
        }
      }
    }
    .cancellable(id: CancelID.poll, cancelInFlight: true)
  }

  /// Drops the oldest output past the retained window, at a line boundary
  /// when one is near so the first visible line is whole.
  private func trimFront(_ state: inout State) {
    let excess = state.output.utf8.count - state.retainLimit
    guard excess > 0 else { return }
    let utf8 = state.output.utf8
    var cut = utf8.index(utf8.startIndex, offsetBy: excess)
    let searchEnd = utf8.index(cut, offsetBy: 4096, limitedBy: utf8.endIndex) ?? utf8.endIndex
    if let newline = utf8[cut..<searchEnd].firstIndex(of: UInt8(ascii: "\n")) {
      cut = utf8.index(after: newline)
    } else {
      while cut < utf8.endIndex, String.Index(cut, within: state.output) == nil {
        cut = utf8.index(after: cut)
      }
    }
    state.startCursor += utf8.distance(from: utf8.startIndex, to: cut)
    state.output.removeSubrange(..<cut)
  }
}
