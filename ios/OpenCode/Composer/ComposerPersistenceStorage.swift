import ComposableArchitecture
import Dependencies
import Foundation
import Synchronization

// MARK: - Storage

nonisolated struct ComposerPersistenceStorage: Sendable {
  var identity: String
  /// Nil when there's no state file; throws when there is one it can't read
  /// (before first unlock), so that's never mistaken for no state.
  var readStateData: @Sendable () throws -> Data?
  /// Writes the state file atomically, or removes it for nil; true once it's done.
  var writeStateData: @Sendable (Data?) -> Bool
  var readAttachment: @Sendable (UUID) -> Data?
  /// Writes one attachment blob; true once it's safely on disk.
  var writeAttachment: @Sendable (_ id: UUID, _ data: Data) -> Bool
  /// Deletes every blob not in `keeping`; returns the IDs left on disk.
  var removeAttachments: @Sendable (_ keeping: Set<UUID>) -> Set<UUID>
  var removeAll: @Sendable () -> Void

  private static func applyProtection(to url: URL) {
    try? FileManager.default.setAttributes(
      [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
      ofItemAtPath: url.path
    )
    var resourceValues = URLResourceValues()
    resourceValues.isExcludedFromBackup = true
    var mutableURL = url
    try? mutableURL.setResourceValues(resourceValues)
  }

  static func live(_ baseDirectory: URL) -> Self {
    let stateFileURL = baseDirectory.appending(component: "composer-state.json")
    let attachmentsDirectoryURL = baseDirectory.appending(component: "ComposerAttachments", directoryHint: .isDirectory)

    return Self(
      identity: baseDirectory.path,
      readStateData: {
        do {
          return try Data(contentsOf: stateFileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
          return nil
        }
      },
      writeStateData: { data in
        do {
          if let data {
            try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
            Self.applyProtection(to: baseDirectory)
            try data.write(to: stateFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            Self.applyProtection(to: stateFileURL)
          } else if FileManager.default.fileExists(atPath: stateFileURL.path) {
            try FileManager.default.removeItem(at: stateFileURL)
          }
          return true
        } catch {
          AppLog.app.error("Couldn’t write composer state: \((error as NSError).code)")
          return false
        }
      },
      readAttachment: { id in
        let fileURL = attachmentsDirectoryURL.appending(component: id.uuidString)
        return try? Data(contentsOf: fileURL)
      },
      writeAttachment: { id, data in
        let fileURL = attachmentsDirectoryURL.appending(component: id.uuidString)
        do {
          try FileManager.default.createDirectory(at: attachmentsDirectoryURL, withIntermediateDirectories: true)
          Self.applyProtection(to: attachmentsDirectoryURL)
          try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
          AppLog.app.error("Couldn’t write composer attachment (\(data.count) bytes): \((error as NSError).code)")
          return false
        }
        Self.applyProtection(to: fileURL)
        return true
      },
      removeAttachments: { keeping in
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: attachmentsDirectoryURL, includingPropertiesForKeys: nil) else {
          return []
        }
        var kept = Set<UUID>()
        for url in urls {
          if let id = UUID(uuidString: url.lastPathComponent), keeping.contains(id) {
            kept.insert(id)
            continue
          }
          try? fm.removeItem(at: url)
        }
        if keeping.isEmpty {
          try? fm.removeItem(at: attachmentsDirectoryURL)
        }
        return kept
      },
      removeAll: {
        try? FileManager.default.removeItem(at: stateFileURL)
        try? FileManager.default.removeItem(at: attachmentsDirectoryURL)
      }
    )
  }

  static func inMemory() -> Self {
    struct Memory {
      var stateData: Data?
      var attachments: [UUID: Data] = [:]
    }
    let memory = Mutex(Memory())
    return Self(
      identity: "in-memory-\(UUID().uuidString)",
      readStateData: {
        memory.withLock { $0.stateData }
      },
      writeStateData: { data in
        memory.withLock { $0.stateData = data }
        return true
      },
      readAttachment: { id in
        memory.withLock { $0.attachments[id] }
      },
      writeAttachment: { id, data in
        memory.withLock { $0.attachments[id] = data }
        return true
      },
      removeAttachments: { keeping in
        memory.withLock { state in
          state.attachments = state.attachments.filter { keeping.contains($0.key) }
          return Set(state.attachments.keys)
        }
      },
      removeAll: {
        memory.withLock { $0 = Memory() }
      }
    )
  }
}
