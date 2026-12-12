import ComposableArchitecture
import Foundation

/// Settings › Sessions › Start In: where a new session starts when nothing
/// names a folder for it, as Rune desktop's New sessions start in.
nonisolated enum NewSessionStart: String, CaseIterable, Codable, Equatable, Sendable, Identifiable {
  /// The folder the server was started in (`GET /api/location`).
  case defaultDirectory = "default-directory"
  /// The project with the newest session.
  case recentProject = "recent-project"

  var id: Self { self }

  var title: String {
    switch self {
    case .defaultDirectory: "Default Directory"
    case .recentProject: "Recent Project"
    }
  }
}

extension HomeFeature.State {
  /// The server's default directory under Default Directory, once the server
  /// has said; nil leaves the draft to the most recent project.
  var newSessionDirectory: String? {
    @Shared(.newSessionStart) var start
    return start == .defaultDirectory ? defaultDirectory : nil
  }
}
