import Foundation
import UniformTypeIdentifiers

// Compiled into both the app and the share extension. Mirrors the desktop
// app's attachment typing (packages/app/src/composer/attachments/attachments.ts
// `attachmentMime`, packages/session-ui/src/components/message-file.ts `typeLabel`).
nonisolated enum AttachmentFileType {
  static let imageMimes: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp"]
  static let pdfMime = "application/pdf"
  /// The server rejects inline attachments above this size, so larger media
  /// takes the path route.
  static let maxInlineBytes: Int64 = 20 * 1024 * 1024

  private static let imageExtensions: [String: String] = [
    "gif": "image/gif", "jpeg": "image/jpeg", "jpg": "image/jpeg", "png": "image/png", "webp": "image/webp",
  ]
  private static let textMimes: Set<String> = [
    "application/json", "application/ld+json", "application/toml", "application/x-toml",
    "application/x-yaml", "application/xml", "application/yaml",
  ]

  /// The declared MIME type for a file name, as a browser's `File.type` would report it.
  static func declaredMime(fileName: String) -> String? {
    let suffix = fileExtension(fileName)
    guard !suffix.isEmpty else { return nil }
    return UTType(filenameExtension: suffix)?.preferredMIMEType
  }

  /// Text-like files normalize to text/plain so the chip labels them as text;
  /// every other file keeps a binary type. `head` is the file's first bytes.
  static func mime(fileName: String, declared: String?, head: Data) -> String {
    let type = (declared ?? "").split(separator: ";", maxSplits: 1).first
      .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
    if imageMimes.contains(type) || type == pdfMime { return type }
    let suffix = fileExtension(fileName)
    let fallback = imageExtensions[suffix] ?? (suffix == "pdf" ? pdfMime : nil)
    if type.isEmpty || type == "application/octet-stream", let fallback { return fallback }
    if type.hasPrefix("text/") || textMimes.contains(type) || type.hasSuffix("+json") || type.hasSuffix("+xml") {
      return "text/plain"
    }
    let binary = type.isEmpty ? "application/octet-stream" : type
    let bytes = head.prefix(4096)
    if bytes.contains(0) { return binary }
    let control = bytes.filter { $0 < 9 || ($0 > 13 && $0 < 32) }.count
    if !bytes.isEmpty, Double(control) / Double(bytes.count) > 0.3 { return binary }
    return "text/plain"
  }

  /// Reads only the first 4 KB to sniff text.
  static func mime(of url: URL, fileName: String? = nil) -> String {
    let name = fileName ?? url.lastPathComponent
    let declared = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType?.preferredMIMEType
      ?? declaredMime(fileName: name)
    let head: Data = {
      guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
      defer { try? handle.close() }
      return (try? handle.read(upToCount: 4096)) ?? Data()
    }()
    return mime(fileName: name, declared: declared, head: head)
  }

  /// The chip subtitle: "PDF", a language name, or the extension in capitals.
  static func label(name: String, mime: String) -> String {
    if mime == pdfMime { return "PDF" }
    let suffix = fileExtension(name)
    guard !suffix.isEmpty else { return "File" }
    return languageNames[suffix] ?? suffix.uppercased()
  }

  static func subtitle(name: String, mime: String, size: Int64) -> String {
    "\(label(name: name, mime: mime)) · \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))"
  }

  static func symbolName(name: String, mime: String) -> String {
    if mime == pdfMime { return "doc.richtext" }
    if mime.hasPrefix("image/") { return "photo" }
    if mime.hasPrefix("video/") { return "film" }
    if mime.hasPrefix("audio/") { return "waveform" }
    if mime == "text/plain" {
      return languageNames[fileExtension(name)] == nil ? "doc.text" : "chevron.left.forwardslash.chevron.right"
    }
    let type = UTType(mimeType: mime)
    if type?.conforms(to: .archive) == true { return "doc.zipper" }
    if type?.conforms(to: .spreadsheet) == true { return "tablecells" }
    if type?.conforms(to: .presentation) == true { return "rectangle.on.rectangle" }
    return "doc"
  }

  /// A plain file name the server can use as the last path component.
  static func sanitizedName(_ name: String) -> String {
    let cleaned = name
      .replacingOccurrences(of: "/", with: "-")
      .replacingOccurrences(of: "\\", with: "-")
      .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
    let trimmed = cleaned.drop { $0 == "." }
    return trimmed.isEmpty ? "file" : String(trimmed)
  }

  /// The lowercased extension of the last path component; a leading dot is
  /// a dotfile like .gitignore, not an extension.
  static func fileExtension(_ name: String) -> String {
    let base = name.split(separator: "/").last ?? Substring(name)
    guard let dot = base.lastIndex(of: "."), dot != base.startIndex else { return "" }
    return base[base.index(after: dot)...].lowercased()
  }

  /// The common subset of the language names desktop takes from Shiki.
  private static let languageNames: [String: String] = [
    "c": "C", "cjs": "JavaScript", "cpp": "C++", "cs": "C#", "css": "CSS", "dart": "Dart",
    "go": "Go", "html": "HTML", "java": "Java", "js": "JavaScript",
    "json": "JSON", "jsx": "JSX", "kt": "Kotlin", "lua": "Lua", "md": "Markdown", "mjs": "JavaScript",
    "php": "PHP", "py": "Python", "rb": "Ruby", "rs": "Rust", "sh": "Shell", "sql": "SQL",
    "swift": "Swift", "toml": "TOML", "ts": "TypeScript", "tsx": "TSX",
    "xml": "XML", "yaml": "YAML", "yml": "YAML", "zsh": "Zsh",
  ]
}
