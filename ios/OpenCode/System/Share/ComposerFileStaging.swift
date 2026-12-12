import Foundation

/// A file copied into the app's or share extension's temporary storage.
nonisolated struct ComposerStagedFile: Equatable, Identifiable, Sendable {
  var id: UUID
  var name: String
  var mime: String
  var size: Int64
  var url: URL

  init(id: UUID, name: String, mime: String? = nil, size: Int64, url: URL) {
    self.id = id
    self.name = name
    self.mime = mime ?? AttachmentFileType.mime(of: url, fileName: name)
    self.size = size
    self.url = url
  }
}

/// Where picked and shared files wait while they upload. Upload streams read
/// from these copies, so the original's security scope and lifetime don't
/// matter once staging finishes.
nonisolated enum ComposerFileStaging {
  enum StagingError: Error, Equatable {
    case fileTooLarge
  }

  enum BoundedStageResult: Sendable {
    case staged(ComposerStagedFile)
    case rejected
    case cancelled
    case unavailable
  }

  static var directory: URL {
    FileManager.default.temporaryDirectory.appending(component: "ComposerFiles", directoryHint: .isDirectory)
  }

  /// Copies `source` (opening its security scope when it has one) into a
  /// fresh per-file directory that keeps the original name.
  static func stage(_ source: URL, name: String? = nil, id: UUID = UUID()) throws -> ComposerStagedFile {
    let scoped = source.startAccessingSecurityScopedResource()
    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
    let fileName = AttachmentFileType.sanitizedName(name ?? source.lastPathComponent)
    let folder = directory.appending(component: id.uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let destination = folder.appending(component: fileName)
    do {
      try FileManager.default.copyItem(at: source, to: destination)
    } catch {
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
    let size = Int64((try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    return ComposerStagedFile(id: id, name: fileName, size: size, url: destination)
  }

  /// Opens `source` without following a terminal symlink, verifies via `fstat`
  /// on the opened descriptor that it is a regular file within `maximumBytes`,
  /// and copies at most `maximumBytes` into a fresh staging directory.
  /// Never mutates `source`; if cancelled or if the file grows past
  /// `maximumBytes` while reading (TOCTOU), removes only the new staging folder.
  static func stageBoundedRegularFile(
    _ source: URL,
    name: String? = nil,
    id: UUID = UUID(),
    maximumBytes: Int64,
    isCancelled: () -> Bool = { false }
  ) -> BoundedStageResult {
    if isCancelled() { return .cancelled }
    let scoped = source.startAccessingSecurityScopedResource()
    defer { if scoped { source.stopAccessingSecurityScopedResource() } }

    let sourceFD = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard sourceFD >= 0 else {
      let err = errno
      return (err == ELOOP || err == EISDIR) ? .rejected : .unavailable
    }
    defer { _ = Darwin.close(sourceFD) }

    guard let sourceSize = regularFileSize(of: sourceFD), sourceSize <= maximumBytes else {
      return .rejected
    }
    if isCancelled() { return .cancelled }

    let fileName = AttachmentFileType.sanitizedName(name ?? source.lastPathComponent)
    let folder = directory.appending(component: id.uuidString, directoryHint: .isDirectory)
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    } catch {
      return .unavailable
    }
    let destination = folder.appending(component: fileName)
    let destFD = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
    guard destFD >= 0 else {
      try? FileManager.default.removeItem(at: folder)
      return .unavailable
    }

    var totalWritten: Int64 = 0
    let chunkSize = 64 * 1_024
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 1)
    defer { buffer.deallocate() }

    while true {
      if isCancelled() {
        _ = Darwin.close(destFD)
        try? FileManager.default.removeItem(at: folder)
        return .cancelled
      }
      let bytesRead = Darwin.read(sourceFD, buffer, chunkSize)
      if bytesRead < 0 {
        if errno == EINTR { continue }
        _ = Darwin.close(destFD)
        try? FileManager.default.removeItem(at: folder)
        return .unavailable
      }
      if bytesRead == 0 { break }
      totalWritten += Int64(bytesRead)
      if totalWritten > maximumBytes {
        _ = Darwin.close(destFD)
        try? FileManager.default.removeItem(at: folder)
        return .rejected
      }
      var offset = 0
      while offset < bytesRead {
        let written = Darwin.write(destFD, buffer.advanced(by: offset), bytesRead - offset)
        if written < 0 {
          if errno == EINTR { continue }
          _ = Darwin.close(destFD)
          try? FileManager.default.removeItem(at: folder)
          return .unavailable
        }
        offset += written
      }
    }

    let validDest = regularFileSize(of: destFD) == totalWritten && totalWritten <= maximumBytes
    _ = Darwin.close(destFD)

    guard validDest else {
      try? FileManager.default.removeItem(at: folder)
      return .rejected
    }
    if isCancelled() {
      try? FileManager.default.removeItem(at: folder)
      return .cancelled
    }

    return .staged(ComposerStagedFile(id: id, name: fileName, size: totalWritten, url: destination))
  }

  /// Writes in-memory bytes into a fresh per-file directory without decoding
  /// or reformatting them.
  static func stage(
    _ data: Data,
    name: String,
    id: UUID = UUID(),
    maximumBytes: Int64? = nil
  ) throws -> ComposerStagedFile {
    if let maximumBytes, Int64(data.count) > maximumBytes {
      throw StagingError.fileTooLarge
    }
    let fileName = AttachmentFileType.sanitizedName(name)
    let folder = directory.appending(component: id.uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let destination = folder.appending(component: fileName)
    do {
      try data.write(to: destination, options: [.atomic])
    } catch {
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
    return ComposerStagedFile(id: id, name: fileName, size: Int64(data.count), url: destination)
  }

  static func rename(_ staged: ComposerStagedFile, to newName: String) -> ComposerStagedFile {
    let fileName = AttachmentFileType.sanitizedName(newName)
    guard fileName != staged.name else { return staged }
    let folder = staged.url.deletingLastPathComponent()
    guard folder.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL else {
      return staged
    }
    let destination = folder.appending(component: fileName)
    guard (try? FileManager.default.moveItem(at: staged.url, to: destination)) != nil else {
      return staged
    }
    return ComposerStagedFile(id: staged.id, name: fileName, size: staged.size, url: destination)
  }

  /// Returns the byte size of `url` only when it is a regular file (not a
  /// symlink, directory, or special file).
  static func regularFileSize(of url: URL) -> Int64? {
    let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { _ = Darwin.close(fd) }
    return regularFileSize(of: fd)
  }

  static func regularFileSize(of fd: Int32) -> Int64? {
    var st = stat()
    guard fstat(fd, &st) == 0,
          (st.st_mode & S_IFMT) == S_IFREG,
          st.st_size >= 0 else {
      return nil
    }
    return Int64(st.st_size)
  }

  static func discard(_ url: URL) {
    let folder = url.deletingLastPathComponent()
    guard folder.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL else { return }
    try? FileManager.default.removeItem(at: folder)
  }
}
