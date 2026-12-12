import Foundation

/// The container the app shares with its extensions. Compiled into the app
/// and the share extension (`OpenCodeWidgets` has no App Group).
nonisolated enum AppGroup {
  static let identifier = "group.ai.opencode.mobilecode"

  static var containerURL: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
  }
}
