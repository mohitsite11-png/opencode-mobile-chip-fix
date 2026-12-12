import ComposableArchitecture
import Foundation

/// Browsing the connected server's folders for a new session, from the
/// Project sheet. Each folder is read only when it's opened, one
/// `GET /api/fs/list` through the server's default location, so browsing
/// never boots another location and never reads ahead.
@Reducer
struct FolderBrowserFeature {
  /// A folder pushed in the Project sheet; nil is where browsing starts,
  /// the server's default folder.
  nonisolated struct Route: Hashable, Sendable {
    var path: String?
  }

  nonisolated enum Listing: Equatable, Sendable {
    case loading
    case loaded(OpenCodeDirectoryListing)
    case failed(String)
  }

  @ObservableState
  struct State: Equatable {
    var server: OpenCodeServer
    /// The Project sheet's navigation path.
    var routes: [Route] = []
    var listings: [Route: Listing] = [:]

    /// A route's absolute path, once known.
    func directory(_ route: Route) -> String? {
      if let path = route.path { return path }
      if case let .loaded(listing) = listings[route] { return listing.directory }
      return nil
    }

    /// The folder can be chosen once the server has listed it.
    func canSelect(_ route: Route) -> Bool {
      if case .loaded = listings[route] { return true }
      return false
    }
  }

  enum Action: Equatable {
    /// The Project sheet's navigation path, from its stack.
    case routesChanged([Route])
    case folderAppeared(Route)
    case retryTapped(Route)
    case listed(Route, Result<OpenCodeDirectoryListing, OpenCodeClientError>)
    /// A folder above the current one, from the title menu.
    case ancestorTapped(String)
    case selectTapped(Route)
    case delegate(Delegate)

    @CasePathable
    enum Delegate: Equatable {
      case selected(String)
    }
  }

  @Dependency(\.openCodeClient) var openCodeClient

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .delegate:
        return .none

      case let .routesChanged(routes):
        state.routes = routes
        return .none

      case let .folderAppeared(route):
        // Coming back to a folder shows what it showed; a failure waits for Try Again.
        guard state.listings[route] == nil else { return .none }
        return load(route, &state)

      case let .retryTapped(route):
        return load(route, &state)

      case let .listed(route, .success(listing)):
        state.listings[route] = .loaded(listing)
        return .none

      case let .listed(route, .failure(error)):
        state.listings[route] = .failed(error.message)
        return .none

      case let .ancestorTapped(path):
        if let index = state.routes.lastIndex(where: { state.directory($0) == path }) {
          state.routes.removeSubrange((index + 1)...)
        } else {
          // Above where browsing started: it replaces the stack, and loads.
          let route = Route(path: path)
          state.routes = [route]
          if state.listings[route] == nil { return load(route, &state) }
        }
        return .none

      case let .selectTapped(route):
        guard state.canSelect(route), let directory = state.directory(route) else { return .none }
        return .send(.delegate(.selected(directory)))
      }
    }
  }

  private func load(_ route: Route, _ state: inout State) -> Effect<Action> {
    state.listings[route] = .loading
    let server = state.server
    return .run { send in
      do throws(OpenCodeClientError) {
        await send(.listed(route, .success(try await openCodeClient.listDirectory(server, route.path))))
      } catch {
        await send(.listed(route, .failure(error)))
      }
    }
    .cancellable(id: route, cancelInFlight: true)
  }
}

extension FolderBrowserFeature {
  /// The folders above `path`, nearest last, for the title menu.
  nonisolated static func ancestors(of path: String) -> [String] {
    var result: [String] = []
    var current = ServerPath.parent(of: path)
    while let folder = current, folder != path, !result.contains(folder) {
      result.insert(folder, at: 0)
      current = ServerPath.parent(of: folder)
    }
    return result
  }

  nonisolated static func name(of path: String) -> String {
    ServerPath.name(of: path)
  }
}
