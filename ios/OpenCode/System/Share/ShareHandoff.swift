import Foundation

// Compiled into both the app and the share extension. The extension sends
// what was shared itself (`ShareSender`); what it can't send, or what you
// take on in the app (Continue in OpenCode), it re-encodes and files in the
// App Group, and the app picks it up on its next activation.

/// Sessions the share sheet can offer, published by the app for its current
/// server whenever it leaves the foreground. No credentials are included:
/// those travel in the keychain (`ShareCredentials`).
nonisolated struct ShareTargets: Codable, Equatable, Sendable {
  static let currentVersion = 1
  static let maximumRecents = 20

  static let maximumProjects = 12

  struct Session: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var title: String
    var projectID: String
    var projectName: String
    /// Where the session works: files shared to it upload there. Absent
    /// from targets written before the share sheet could send.
    var directory: String? = nil
  }

  struct Project: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var name: String
    var directory: String? = nil
  }

  var version = Self.currentVersion
  var serverID: String
  var serverName: String
  var lastViewedSessionID: String?
  /// Where New Session drafts start: the most recently used project.
  var newSessionProject: Project?
  var pinned: [Session]
  var recents: [Session]
  /// Projects a New Session can start in, most recently used first.
  var projects: [Project]? = nil

  /// Every session offered, pinned first.
  var sessions: [Session] { pinned + recents }

  /// Where a New Session can start: `projects`, else the one remembered.
  var newSessionProjects: [Project] {
    if let projects, !projects.isEmpty { return projects }
    return newSessionProject.map { [$0] } ?? []
  }

  static var fileURL: URL {
    (AppGroup.containerURL ?? .cachesDirectory).appending(component: "share-targets.json")
  }

  static func load(from url: URL = fileURL) -> Self? {
    guard let data = try? Data(contentsOf: url),
          let targets = try? JSONDecoder().decode(Self.self, from: data),
          targets.version == currentVersion else { return nil }
    return targets
  }

  @discardableResult func write(to url: URL = fileURL) -> Bool {  // false on failure: the extension has no AppLog
    guard let data = try? JSONEncoder().encode(self) else { return false }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    return (try? data.write(to: url, options: [.atomic, .completeFileProtection])) != nil
  }

  static func remove(at url: URL = fileURL) {
    try? FileManager.default.removeItem(at: url)
  }
}

/// One share-sheet submission waiting for the app.
nonisolated struct ShareHandoff: Codable, Equatable, Sendable, Identifiable {
  static let currentVersion = 1
  static let maximumImages = 10
  static let maximumFiles = 10

  enum Target: Codable, Equatable, Hashable, Sendable {
    /// The project travels along so a deleted session can fall back to a
    /// New Session draft in the same place.
    case session(id: String, projectID: String)
    case newSession(projectID: String?)
  }

  struct Image: Codable, Equatable, Sendable {
    var id: UUID
    var fileName: String
    var mime: String
  }

  /// A non-image file (PDF, document, video, audio) the app uploads.
  struct File: Codable, Equatable, Sendable {
    var id: UUID
    /// The stored name inside the share directory.
    var fileName: String
    /// The original name, shown on the chip and kept on the server.
    var name: String
    var mime: String
  }

  var version = Self.currentVersion
  var id: UUID
  var createdAt: Date
  var serverID: String
  var target: Target
  /// The optional message followed by any shared text and links.
  var text: String
  var images: [Image] = []
  /// Optional so shares written before files existed still decode.
  var files: [File]? = nil
  /// What the app does with it; nil (older shares) is `.draft`.
  var delivery: Delivery? = nil
  /// The ID the share sheet tried to send it under, so the app's send can't
  /// land twice if that try reached the server after all.
  var messageID: String? = nil
  /// The New Session the share sheet may have created trying, so the app's
  /// send finds it rather than making a second.
  var newSessionID: String? = nil

  enum Delivery: String, Codable, Equatable, Sendable {
    /// Waits in the session's composer (shares from before the sheet sent).
    case draft
    /// Couldn't be sent from the sheet: the app sends it when it next comes
    /// to the foreground, rather than leaving a draft.
    case send
    /// Continue in OpenCode: the app opens the session with it in the
    /// composer and the keyboard up.
    case openInComposer
  }

  var resolvedDelivery: Delivery { delivery ?? .draft }
}

nonisolated struct ReceivedShare: Equatable, Sendable {
  struct Image: Equatable, Sendable {
    var id: UUID
    var data: Data
    var mime: String
  }

  var handoff: ShareHandoff
  var images: [Image]
  var files: [ComposerStagedFile] = []
}

/// File-based queue in the App Group. Each share is a directory that appears
/// atomically (staged, then renamed into place), and consuming one first
/// renames it out of the queue, so a share is delivered at most once even if
/// two activations race.
nonisolated struct ShareHandoffStore: Sendable {
  static let maximumAge: TimeInterval = 24 * 60 * 60
  private static let manifestName = "share.json"
  private static let stagingPrefix = ".staging-"
  private static let claimedPrefix = ".claimed-"

  let root: URL

  init(root: URL) { self.root = root }

  static var live: Self? {
    AppGroup.containerURL.map { Self(root: $0.appending(component: "Shares", directoryHint: .isDirectory)) }
  }

  func save(_ handoff: ShareHandoff, images: [Data], files: [URL] = []) throws {
    precondition(handoff.images.count == images.count)
    precondition((handoff.files ?? []).count == files.count)
    let fileManager = FileManager.default
    try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
    let staging = root.appending(component: Self.stagingPrefix + handoff.id.uuidString, directoryHint: .isDirectory)
    try? fileManager.removeItem(at: staging)
    try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
    do {
      for (image, data) in zip(handoff.images, images) {
        try data.write(to: staging.appending(component: image.fileName), options: [.completeFileProtection])
      }
      for (file, source) in zip(handoff.files ?? [], files) {
        try fileManager.copyItem(at: source, to: staging.appending(component: file.fileName))
      }
      try JSONEncoder().encode(handoff)
        .write(to: staging.appending(component: Self.manifestName), options: [.completeFileProtection])
      try fileManager.moveItem(at: staging, to: root.appending(component: handoff.id.uuidString, directoryHint: .isDirectory))
    } catch {
      try? fileManager.removeItem(at: staging)
      throw error
    }
  }

  /// Every deliverable share, oldest first. Expired, unreadable, and
  /// abandoned entries are deleted rather than returned. Shared files move
  /// into `filesDirectory/<id>/<name>`; without one they are dropped.
  func consumeAll(now: Date, filesDirectory: URL? = nil) -> [ReceivedShare] {
    let fileManager = FileManager.default
    guard let entries = try? fileManager.contentsOfDirectory(
      at: root, includingPropertiesForKeys: [.contentModificationDateKey], options: []
    ) else { return [] }
    var shares: [ReceivedShare] = []
    for entry in entries {
      let name = entry.lastPathComponent
      if name.hasPrefix(Self.stagingPrefix) || name.hasPrefix(Self.claimedPrefix) {
        // A staging directory the extension is still writing is moments old.
        let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if modified.map({ now.timeIntervalSince($0) > 60 * 60 }) ?? true {
          try? fileManager.removeItem(at: entry)
        }
        continue
      }
      guard UUID(uuidString: name) != nil else { continue }
      let claimed = root.appending(component: Self.claimedPrefix + name, directoryHint: .isDirectory)
      guard (try? fileManager.moveItem(at: entry, to: claimed)) != nil else { continue }
      defer { try? fileManager.removeItem(at: claimed) }
      guard let share = Self.read(claimed, filesDirectory: filesDirectory),
            share.handoff.id.uuidString == name,
            now.timeIntervalSince(share.handoff.createdAt) <= Self.maximumAge else { continue }
      shares.append(share)
    }
    return shares.sorted { $0.handoff.createdAt < $1.handoff.createdAt }
  }

  private static func read(_ directory: URL, filesDirectory: URL?) -> ReceivedShare? {
    guard let data = try? Data(contentsOf: directory.appending(component: manifestName)),
          let handoff = try? JSONDecoder().decode(ShareHandoff.self, from: data),
          handoff.version == ShareHandoff.currentVersion,
          handoff.images.count <= ShareHandoff.maximumImages,
          (handoff.files ?? []).count <= ShareHandoff.maximumFiles else { return nil }
    var images: [ReceivedShare.Image] = []
    for image in handoff.images {
      // Only plain names inside this share's own directory.
      guard isPlainName(image.fileName), image.mime.hasPrefix("image/"),
            let bytes = try? Data(contentsOf: directory.appending(component: image.fileName)) else { continue }
      images.append(.init(id: image.id, data: bytes, mime: image.mime))
    }
    var files: [ComposerStagedFile] = []
    if let filesDirectory {
      for file in handoff.files ?? [] {
        guard isPlainName(file.fileName) else { continue }
        let name = isPlainName(file.name) ? file.name : file.fileName
        let source = directory.appending(component: file.fileName)
        let folder = filesDirectory.appending(component: file.id.uuidString, directoryHint: .isDirectory)
        let destination = folder.appending(component: name)
        do {
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
          try FileManager.default.moveItem(at: source, to: destination)
        } catch {
          try? FileManager.default.removeItem(at: folder)
          continue
        }
        let size = Int64((try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        files.append(.init(id: file.id, name: name, mime: file.mime, size: size, url: destination))
      }
    }
    return ReceivedShare(handoff: handoff, images: images, files: files)
  }

  private static func isPlainName(_ name: String) -> Bool {
    !name.isEmpty && !name.contains("/") && !name.hasPrefix(".")
  }
}
