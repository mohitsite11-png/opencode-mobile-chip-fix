import ComposableArchitecture
import Foundation

/// The Session sheet's own work: rename, compact, fork, export, and the
/// confirmations around them. What the sheet shows (title, model, context,
/// cost) is read from the session; list-level actions are delegated to Home.
@Reducer
struct SessionSheetFeature {
  @ObservableState
  struct State: Equatable {
    var server: OpenCodeServer
    var sessionID: String
    var renameDraft = ""
    /// The title the rename prompt opened with: submitting it unchanged sends nothing.
    var renameOriginalTitle = ""
    var isRenaming = false
    var operation: Operation?
    var confirmsDeletion = false
    var exportedFile: ExportedFile?
    var failure: Failure?
    /// Auto Rename failed: the title stays and says so briefly, no alert.
    var autoRenameFailed = false
    /// Always Notify is being written; the switch shows the value it's moving to.
    var alwaysNotifyPending: Bool?
    /// The composer's pick waiting for the next send: compaction applies it
    /// first, as the TUI does.
    var pendingModel: OpenCodeModelRef?

    init(server: OpenCodeServer, sessionID: String) {
      self.server = server
      self.sessionID = sessionID
    }
  }

  enum Operation: Equatable, Sendable {
    case renaming, compacting, forking
    /// The server is writing a title; the title shimmers until it arrives.
    case autoRenaming
    case exporting(OpenCodeExportFormat)
  }

  struct ExportedFile: Equatable, Identifiable, Sendable {
    var url: URL
    var id: URL { url }
  }

  struct Failure: Equatable, Sendable {
    var title: String
    var message: String
  }

  enum Action: BindableAction, Equatable {
    case binding(BindingAction<State>)
    case renameTapped(currentTitle: String)
    case renameSubmitted
    /// The server writes a title from the conversation, as for a new session.
    case autoRenameTapped
    case renameFinished(title: String, OpenCodeClientError?, sessionID: String)
    case autoRenameFailureCleared
    case compactTapped
    case compactFinished(OpenCodeClientError?, model: OpenCodeModelRef?)
    case forkTapped
    case forkFinished(Result<OpenCodeSession, OpenCodeClientError>)
    case exportTapped(OpenCodeExportFormat, title: String)
    case exportFinished(Result<URL, OpenCodeClientError>)
    case exportDismissed
    case copySessionIDTapped
    case pinTapped
    case readTapped
    case muteTapped
    case openAtLaunchTapped
    case alwaysNotifyToggled(Bool)
    case alwaysNotifyFinished(Bool, OpenCodeClientError?)
    case archiveTapped
    case deleteTapped
    case deleteConfirmed
    case failureDismissed
    case delegate(Delegate)

    @CasePathable
    enum Delegate: Equatable {
      case renamed(String)
      /// With the waiting pick it applied first, if any.
      case compacted(OpenCodeModelRef?)
      case forked(OpenCodeSession)
      case togglePin
      case toggleRead
      case toggleMute
      case toggleOpenAtLaunch
      case alwaysNotifyChanged(Bool)
      case archiveSession
      case deleteSession
    }
  }

  @Dependency(\.openCodeClient) var openCodeClient
  @Dependency(\.uuid) var uuid
  @Dependency(\.haptics) var haptics
  @Dependency(\.continuousClock) var clock
  @Dependency(\.sessionNotifications) var sessionNotifications
  @Dependency(\.notificationPermission) var notificationPermission
  @Dependency(\.sessionExport) var sessionExport
  @Dependency(\.pasteboard) var pasteboard

  var body: some Reducer<State, Action> {
    BindingReducer()
    Reduce { state, action in
      switch action {
      case .binding, .delegate:
        return .none

      case let .renameTapped(currentTitle):
        guard state.operation == nil else { return .none }
        state.renameDraft = currentTitle
        state.renameOriginalTitle = currentTitle
        state.isRenaming = true
        return .none

      case .renameSubmitted:
        state.isRenaming = false
        let title = state.renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard state.operation == nil, !title.isEmpty,
              title != state.renameOriginalTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return .none }
        state.operation = .renaming
        let (server, sessionID) = (state.server, state.sessionID)
        return .run { send in
          do throws(OpenCodeClientError) {
            try await openCodeClient.renameSession(server, sessionID, title)
            await send(.renameFinished(title: title, nil, sessionID: sessionID))
          } catch {
            await send(.renameFinished(title: title, error, sessionID: sessionID))
          }
        }

      case .autoRenameTapped:
        state.isRenaming = false
        guard state.operation == nil else { return .none }
        state.operation = .autoRenaming
        state.autoRenameFailed = false
        let (server, sessionID) = (state.server, state.sessionID)
        return .run { send in
          do throws(OpenCodeClientError) {
            // An empty title asks the server to generate one; it answers once
            // the new title is saved.
            try await openCodeClient.renameSession(server, sessionID, "")
            let session = try await openCodeClient.getSession(server, sessionID)
            await send(.renameFinished(title: session.title, nil, sessionID: sessionID))
          } catch {
            await send(.renameFinished(title: "", error, sessionID: sessionID))
          }
        }

      case let .renameFinished(title, error, sessionID):
        // A rename for a session this sheet no longer shows isn't its business.
        guard sessionID == state.sessionID else { return .none }
        let wasAuto = state.operation == .autoRenaming
        state.operation = nil
        // The server answers Auto Rename the same way whether or not it wrote
        // a title: when its title model fails, it keeps the old one and still
        // succeeds. A title that comes back unchanged failed too.
        let autoRenameChangedNothing = wasAuto && error == nil && title == state.renameOriginalTitle
        if wasAuto, error != nil || autoRenameChangedNothing {
          // The old title stays; the line under it says so for a moment.
          state.autoRenameFailed = true
          haptics.play(.error)
          return .run { send in
            try await clock.sleep(for: .seconds(2.2))
            await send(.autoRenameFailureCleared)
          }
          .cancellable(id: CancelID.autoRenameFailure, cancelInFlight: true)
        }
        if let error { return fail(&state, title: "Couldn’t Rename Session", error) }
        return .send(.delegate(.renamed(title)))

      case .autoRenameFailureCleared:
        state.autoRenameFailed = false
        return .none

      case .compactTapped:
        guard state.operation == nil else { return .none }
        state.operation = .compacting
        let (server, sessionID, model) = (state.server, state.sessionID, state.pendingModel)
        return .run { send in
          do throws(OpenCodeClientError) {
            if let model { try await openCodeClient.switchModel(server, sessionID, model) }
            try await openCodeClient.compactSession(server, sessionID)
            await send(.compactFinished(nil, model: model))
          } catch {
            await send(.compactFinished(error, model: nil))
          }
        }

      case let .compactFinished(error, model):
        state.operation = nil
        if let error { return fail(&state, title: "Couldn’t Compact Session", error) }
        haptics.play(.success)
        return .send(.delegate(.compacted(model)))

      case .forkTapped:
        guard state.operation == nil else { return .none }
        state.operation = .forking
        let (server, sessionID) = (state.server, state.sessionID)
        return .run { send in
          do throws(OpenCodeClientError) {
            await send(.forkFinished(.success(try await openCodeClient.forkSession(server, sessionID))))
          } catch {
            await send(.forkFinished(.failure(error)))
          }
        }

      case let .forkFinished(.success(session)):
        state.operation = nil
        return .send(.delegate(.forked(session)))

      case let .forkFinished(.failure(error)):
        return fail(&state, title: "Couldn’t Fork Session", error)

      case let .exportTapped(format, title):
        guard state.operation == nil else { return .none }
        state.operation = .exporting(format)
        let (server, sessionID) = (state.server, state.sessionID)
        let exportID = uuid()
        let sessionExport = sessionExport
        return .run { send in
          do throws(OpenCodeClientError) {
            let body = try await openCodeClient.exportSession(server, sessionID)
            let url: URL
            do {
              url = try sessionExport.write(body, format, title, exportID)
            } catch {
              throw OpenCodeClientError(message: "Couldn’t save export")
            }
            await send(.exportFinished(.success(url)))
          } catch {
            await send(.exportFinished(.failure(error)))
          }
        }

      case let .exportFinished(.success(url)):
        state.operation = nil
        state.exportedFile = ExportedFile(url: url)
        return .none

      case let .exportFinished(.failure(error)):
        return fail(&state, title: "Couldn’t Export Session", error)

      case .exportDismissed:
        guard let file = state.exportedFile else { return .none }
        state.exportedFile = nil
        let sessionExport = sessionExport
        return .run { _ in sessionExport.remove(file.url) }

      case .copySessionIDTapped:
        haptics.play(.tap)
        let sessionID = state.sessionID
        let pasteboard = pasteboard
        return .run { _ in await pasteboard.setString(sessionID) }

      case .pinTapped:
        return .send(.delegate(.togglePin))

      case .readTapped:
        return .send(.delegate(.toggleRead))

      case .muteTapped:
        return .send(.delegate(.toggleMute))

      case .openAtLaunchTapped:
        return .send(.delegate(.toggleOpenAtLaunch))

      case .archiveTapped:
        return .send(.delegate(.archiveSession))

      case let .alwaysNotifyToggled(isOn):
        guard state.alwaysNotifyPending == nil else { return .none }
        state.alwaysNotifyPending = isOn
        let (server, sessionID, notifications) = (state.server, state.sessionID, sessionNotifications)
        let permission = notificationPermission
        return .run { send in
          do throws(OpenCodeClientError) {
            var callbackURL: URL?
            if isOn {
              // Never asked yet: iOS Settings has no Notifications row for the
              // app until it asks, so ask here rather than send people there.
              if await permission.status() == .notDetermined {
                _ = await permission.request()
              }
              // The same callback a send attaches: nil when notifications are off.
              callbackURL = await notifications.callbackURL(server)
              guard callbackURL != nil else {
                throw OpenCodeClientError(message: "Turn on notifications in Settings first.")
              }
            }
            try await openCodeClient.setAlwaysNotify(server, sessionID, callbackURL)
            await send(.alwaysNotifyFinished(isOn, nil))
          } catch {
            await send(.alwaysNotifyFinished(isOn, error))
          }
        }

      case let .alwaysNotifyFinished(isOn, error):
        state.alwaysNotifyPending = nil
        if let error {
          state.failure = Failure(title: isOn ? "Couldn’t Turn On Always Notify" : "Couldn’t Turn Off Always Notify", message: error.message)
          haptics.play(.error)
          return .none
        }
        return .send(.delegate(.alwaysNotifyChanged(isOn)))

      case .deleteTapped:
        state.confirmsDeletion = true
        return .none

      case .deleteConfirmed:
        state.confirmsDeletion = false
        return .send(.delegate(.deleteSession))

      case .failureDismissed:
        state.failure = nil
        return .none
      }
    }
  }

  nonisolated enum CancelID: Hashable, Sendable { case autoRenameFailure }

  private func fail(_ state: inout State, title: String, _ error: OpenCodeClientError) -> Effect<Action> {
    state.operation = nil
    state.failure = Failure(title: title, message: error.message)
    haptics.play(.error)
    return .none
  }
}
