import Foundation
import UniformTypeIdentifiers

/// A file the agent named in its reply, a tool row, or a sent attachment:
/// the phone opens it through the server's file reader. Mirrors desktop's
/// local-link handling (session-ui `markdown-image.ts` `localLinkPath`,
/// `markdown-inline-code-kind.ts` `inlineCodeKind`, gui-extensions file
/// `renderer.tsx` LinkHandler), which also strips a `:line:col` suffix.
nonisolated struct AgentFileReference: Equatable, Hashable, Codable, Identifiable, Sendable {
  /// The path as the agent wrote it, without a `file://` prefix or `:line:col`.
  var path: String
  /// The 1-based line a `path:42` reference points at, for text files.
  var line: Int?

  /// Only a decoded transcript attachment can supply a blob original. A path from Markdown cannot.
  struct MovieBlob: Hashable, Codable, Sendable {
    let hash: String
    let name: String
    let mime: String
    let byteCount: Int64?
  }
  var movieBlob: MovieBlob?

  var id: String { path }

  /// The card the viewer zooms out of and back into.
  var zoomSourceID: String { "file:" + path }

  var name: String {
    movieBlob?.name ?? path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? path
  }

  var kind: Kind { movieBlob == nil ? Kind(fileName: name) : .video }

  /// The MIME type implied by the extension; the server guesses the same way.
  var mime: String {
    movieBlob?.mime ?? UTType(filenameExtension: AttachmentFileType.fileExtension(name))?.preferredMIMEType ?? "application/octet-stream"
  }

  var typeLabel: String {
    switch kind {
    case .video: "Video · " + AttachmentFileType.fileExtension(name).uppercased()
    case .audio: "Audio · " + AttachmentFileType.fileExtension(name).uppercased()
    default: AttachmentFileType.label(name: name, mime: mime)
    }
  }

  var symbolName: String {
    switch kind {
    case .video: "film"
    case .audio: "waveform"
    case .image: "photo"
    case .pdf: "doc.richtext"
    case .text: AttachmentFileType.symbolName(name: name, mime: "text/plain")
    case .document: AttachmentFileType.symbolName(name: name, mime: mime)
    }
  }

  enum Kind: String, Equatable, Codable, Sendable {
    case video, audio, image, pdf, text, document

    init(fileName: String) {
      let suffix = AttachmentFileType.fileExtension(fileName)
      if AgentFileReference.textExtensions.contains(suffix) || AgentFileReference.knownFileNames.contains(fileName.lowercased()) {
        self = .text
        return
      }
      if suffix == "pdf" {
        self = .pdf
        return
      }
      if AgentFileReference.imageExtensions.contains(suffix) {
        self = .image
        return
      }
      if AgentFileReference.videoExtensions.contains(suffix) {
        self = .video
        return
      }
      if AgentFileReference.audioExtensions.contains(suffix) {
        self = .audio
        return
      }
      guard let type = UTType(filenameExtension: suffix) else {
        self = .document
        return
      }
      if type.conforms(to: .pdf) { self = .pdf }
      else if type.conforms(to: .audiovisualContent) && !type.conforms(to: .audio) { self = .video }
      else if type.conforms(to: .audio) { self = .audio }
      else if type.conforms(to: .image) { self = .image }
      else if type.conforms(to: .sourceCode) || type.conforms(to: .plainText) { self = .text }
      else { self = .document }
    }

    /// Media and documents earn a card under the reply; code paths stay
    /// inline links so a code-heavy answer doesn't sprout a row of cards.
    var showsCard: Bool { self != .text }

    /// Streams through range requests when the server supports them.
    var isTimeBased: Bool { self == .video || self == .audio }

    /// Shown in a dark room and dragged down to dismiss, like Photos.
    var isMedia: Bool { self == .image || isTimeBased }
  }

  // MARK: - Recognizing references

  /// A Markdown link's destination when it names a local file: a relative or
  /// absolute path, `~/…`, or a `file://` URL on this host. Web and other
  /// schemes, fragments, and queries are not files.
  static func fromLink(_ destination: String) -> AgentFileReference? {
    var value = destination.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
    guard !value.isEmpty, !value.hasPrefix("#"), !value.hasPrefix("?"), !value.hasPrefix("//") else { return nil }
    if value.lowercased().hasPrefix("file:") {
      guard let url = URL(string: value), url.host == nil || url.host == "" || url.host == "localhost" else { return nil }
      value = url.path
      // `file:///C:/Users/kit/a.pdf` names a Windows path.
      if value.range(of: #"^/[A-Za-z]:/"#, options: .regularExpression) != nil { value.removeFirst() }
    } else if !Self.isWindowsAbsolute(value),
              value.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:(?!\d+(?::\d+)?$)"#, options: .regularExpression) != nil {
      // A scheme, but not `SessionView.swift:42` (a dot is legal in schemes)
      // or a Windows drive (`C:/Users/kit/a.pdf`).
      return nil
    } else {
      // Keep a GitHub-style `#L42` for `withLocation`; drop other fragments.
      let lineAnchor = value.firstMatch(of: /#L\d+(?:-L?\d+)?$/).map { String(value[$0.range]) } ?? ""
      value = String(value.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
      value = String(value.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
      value = (value.removingPercentEncoding ?? value) + lineAnchor
    }
    guard !value.isEmpty, value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
    return withLocation(value)
  }

  /// Inline code that reads as a file path. Stricter than desktop's rule
  /// (which accepts any slash): the last component needs a recognizable file
  /// name, so API routes, flags, and `and/or` stay plain code.
  static func fromInlineCode(_ code: String) -> AgentFileReference? {
    let text = code.trimmingCharacters(in: .whitespaces)
    guard (2...512).contains(text.count),
          text.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*://"#, options: .regularExpression) == nil,
          text.range(of: #"[\s()\[\]{}*+=<>|&^"';,$`]"#, options: .regularExpression) == nil,
          !text.hasPrefix("-"), !text.hasPrefix("@")
    else { return nil }
    guard let reference = withLocation(text), reference.hasViewableName else { return nil }
    // A bare `Type.member` is code, not a file; require a path or a real name.
    let name = reference.name
    if !reference.path.contains("/"), !knownFileNames.contains(name.lowercased()),
       name.first?.isUppercase == true, codeLikeMemberAccess(name) { return nil }
    return reference
  }

  /// A file (not a folder) whose name the viewer recognizes.
  var hasViewableName: Bool {
    !path.hasSuffix("/")
      && (Self.knownFileNames.contains(name.lowercased()) || Self.viewableExtensions.contains(AttachmentFileType.fileExtension(name)))
  }

  /// Splits a trailing `:line` or `:line:col` (also `#L42`) off a path.
  static func withLocation(_ raw: String) -> AgentFileReference? {
    var path = raw
    var line: Int?
    if let match = path.firstMatch(of: /:(\d+)(?::\d+)?$/) {
      line = Int(match.1)
      path = String(path[..<match.range.lowerBound])
    } else if let match = path.firstMatch(of: /#L(\d+)(?:-L?\d+)?$/) {
      line = Int(match.1)
      path = String(path[..<match.range.lowerBound])
    }
    guard !path.isEmpty, path != "/", path != "~", path != "." , path != ".." else { return nil }
    return AgentFileReference(path: path, line: line)
  }

  /// `Config.lock` or `Logger.log` read as member access, not files, when
  /// the suffix doubles as a common identifier.
  private static func codeLikeMemberAccess(_ name: String) -> Bool {
    ["json", "map", "log", "lock", "env"].contains(AttachmentFileType.fileExtension(name))
  }

  // MARK: - Resolving against the server

  /// Where the server reads it: the session directory when the file lives
  /// inside it, otherwise the file's own folder (desktop's approach). A file
  /// outside the session starts a location for that folder on the server,
  /// so only an explicit tap, or a Markdown image drawn on screen, resolves one.
  struct Target: Equatable, Sendable {
    var location: String
    var relativePath: String
    var absolutePath: String
  }

  func target(in directory: String?) -> Target? {
    guard movieBlob == nil else { return nil }
    if Self.isWindowsAbsolute(path) || directory.map(Self.isWindowsAbsolute) == true {
      return windowsTarget(in: directory)
    }
    var path = self.path
    if path.hasPrefix("~/") || path == "~" {
      guard let home = Self.home(from: directory) else { return nil }
      path = home + path.dropFirst()
    }
    if !path.hasPrefix("/") {
      guard let directory, directory.hasPrefix("/") else { return nil }
      path = directory + "/" + path
    }
    guard let absolute = Self.normalized(path), absolute != "/" else { return nil }
    if let directory = directory.flatMap(Self.normalized), absolute.hasPrefix(directory == "/" ? "/" : directory + "/") {
      let relative = String(absolute.dropFirst(directory == "/" ? 1 : directory.count + 1))
      return Target(location: directory, relativePath: relative, absolutePath: absolute)
    }
    let components = absolute.split(separator: "/")
    guard let last = components.last else { return nil }
    let parent = "/" + components.dropLast().joined(separator: "/")
    return Target(location: parent, relativePath: String(last), absolutePath: absolute)
  }

  /// `/Users/kit`, `/home/kit`, or (on Windows) `C:/Users/kit` from a
  /// session directory; the server's info doesn't report a home folder.
  static func home(from directory: String?) -> String? {
    guard let directory else { return nil }
    if let windows = normalizedWindows(directory) {
      // `C:/Users/kit` from `C:\Users\kit\Desktop\app`.
      let parts = windows.split(separator: "/", omittingEmptySubsequences: true)
      guard parts.count >= 3, parts[1].lowercased() == "users" else { return nil }
      return "\(parts[0])/\(parts[1])/\(parts[2])"
    }
    let parts = directory.split(separator: "/", omittingEmptySubsequences: true)
    guard parts.count >= 2, ["Users", "home"].contains(parts[0]) else { return nil }
    return "/\(parts[0])/\(parts[1])"
  }

  // MARK: Windows servers

  /// A Windows server reports its directories as `C:\Users\kit\app`; agents
  /// there write `C:\…` or `C:/…`.
  static func isWindowsAbsolute(_ path: String) -> Bool {
    path.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
  }

  /// `C:\Users\kit\app\..\x` → `C:/Users/kit/x`: forward slashes, an
  /// upper-case drive, and `C:/` for the drive's root.
  static func normalizedWindows(_ path: String) -> String? {
    let slashed = path.replacingOccurrences(of: "\\", with: "/")
    guard isWindowsAbsolute(slashed), let rest = normalized(String(slashed.dropFirst(2))) else { return nil }
    return slashed.prefix(2).uppercased() + rest
  }

  /// A directory as the app compares paths: Windows ones normalized.
  static func comparableDirectory(_ directory: String?) -> String? {
    directory.map { normalizedWindows($0) ?? $0 }
  }

  /// The same rules as `target(in:)` on a Windows server, compared without
  /// regard to case or separator. A file inside the session reads from the
  /// session's location exactly as the server spelled it, so it never starts
  /// another location for the same folder.
  private func windowsTarget(in directory: String?) -> Target? {
    var path = self.path.replacingOccurrences(of: "\\", with: "/")
    let base = directory.flatMap(Self.normalizedWindows)
    if path.hasPrefix("~/") || path == "~" {
      guard let home = Self.home(from: directory) else { return nil }
      path = home + path.dropFirst()
    } else if path.hasPrefix("/"), let base {
      // `\tmp\a.log` is on the session's drive.
      path = String(base.prefix(2)) + path
    }
    if !Self.isWindowsAbsolute(path) {
      guard let base else { return nil }
      path = base + "/" + path
    }
    guard let absolute = Self.normalizedWindows(path), absolute.count > 3 else { return nil }
    if let directory, let base {
      let prefix = base.hasSuffix("/") ? base : base + "/"
      if absolute.lowercased().hasPrefix(prefix.lowercased()) {
        return Target(location: directory, relativePath: String(absolute.dropFirst(prefix.count)), absolutePath: absolute)
      }
    }
    guard let slash = absolute.lastIndex(of: "/") else { return nil }
    var parent = String(absolute[..<slash])
    if parent.count == 2 { parent += "/" }
    return Target(
      location: parent.replacingOccurrences(of: "/", with: "\\"),
      relativePath: String(absolute[absolute.index(after: slash)...]),
      absolutePath: absolute
    )
  }

  /// Collapses `.`, `..`, and repeated slashes without touching the phone's
  /// own file system (the path names a file on the server).
  static func normalized(_ path: String) -> String? {
    guard path.hasPrefix("/") else { return nil }
    var stack: [Substring] = []
    for component in path.split(separator: "/") {
      if component == "." { continue }
      if component == ".." { if !stack.isEmpty { stack.removeLast() }; continue }
      stack.append(component)
    }
    return "/" + stack.joined(separator: "/")
  }

  // MARK: - Links inside rendered Markdown

  static let linkScheme = "opencode-file"

  /// A private URL carried on the rendered text; the transcript opens it.
  var linkURL: URL {
    var components = URLComponents()
    components.scheme = Self.linkScheme
    components.host = "open"
    components.queryItems = [URLQueryItem(name: "path", value: path)] + (line.map { [URLQueryItem(name: "line", value: String($0))] } ?? [])
    return components.url!
  }

  init?(linkURL url: URL) {
    guard url.scheme == Self.linkScheme,
          let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
          let path = items.first(where: { $0.name == "path" })?.value, !path.isEmpty
    else { return nil }
    self.init(path: path, line: items.first(where: { $0.name == "line" })?.value.flatMap(Int.init))
  }

  init(path: String, line: Int? = nil) {
    self.path = path
    self.line = line
  }

  // MARK: - Vocabulary

  static let textExtensions: Set<String> = [
    "astro", "bash", "c", "cc", "cfg", "cjs", "clj", "conf", "cpp", "cs", "css", "csv", "cts", "dart", "diff",
    "dockerfile", "env", "erl", "ex", "exs", "fish", "go", "gql", "gradle", "graphql", "h", "hpp", "hs", "htm",
    "html", "ini", "java", "jl", "js", "json", "jsonc", "jsonl", "jsx", "kt", "kts", "less", "lock", "log", "lua",
    "m", "markdown", "md", "mdx", "mjs", "ml", "mm", "mts", "nix", "patch", "php", "pl", "plist", "properties",
    "proto", "ps1", "py", "r", "rb", "rs", "sass", "scala", "scss", "sh", "sql", "svelte", "swift", "tf", "toml",
    "ts", "tsv", "tsx", "txt", "vue", "xml", "yaml", "yml", "zig", "zsh",
  ]

  static let videoExtensions: Set<String> = [
    "avi", "m4v", "mkv", "mov", "mp4", "ogv", "webm",
  ]

  static let audioExtensions: Set<String> = [
    "aac", "aif", "aiff", "caf", "flac", "m4a", "mp3", "oga", "ogg", "opus", "wav", "weba",
  ]

  static let imageExtensions: Set<String> = [
    "bmp", "gif", "heic", "ico", "jpeg", "jpg", "png", "svg", "tif", "tiff", "webp",
  ]

  static let mediaExtensions: Set<String> = videoExtensions.union(audioExtensions)

  static let documentExtensions: Set<String> = [
    "bmp", "doc", "docx", "epub", "gif", "heic", "ico", "jpeg", "jpg", "key", "numbers", "pages", "pdf", "png",
    "ppt", "pptx", "rtf", "svg", "tif", "tiff", "webp", "xls", "xlsx", "zip",
  ]

  static let viewableExtensions = textExtensions.union(mediaExtensions).union(documentExtensions)

  static let knownFileNames: Set<String> = [
    "brewfile", "changelog", "codeowners", "containerfile", "dockerfile", "gemfile", "justfile", "license",
    "makefile", "podfile", "procfile", "readme", "vagrantfile",
  ]
}

nonisolated extension OpenCodeTranscriptFile {
  var movieReference: AgentFileReference? {
    guard path == nil, !isUnavailable, mime.lowercased().hasPrefix("video/"),
          let hash = mediaHash, OpenCodeMediaReference.isValidHash(hash) else { return nil }
    var reference = AgentFileReference(path: OpenCodeMediaReference.uri(forHash: hash))
    reference.movieBlob = .init(hash: hash, name: AttachmentFileType.sanitizedName(name), mime: mime.lowercased(), byteCount: byteCount)
    return reference
  }
}
