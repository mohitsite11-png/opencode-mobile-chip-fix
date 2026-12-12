import Foundation
import Synchronization

/// A long paste, sent as a text file instead of typed words: the composer
/// shows it as a Pasted Text card beside images and files, and the sent
/// message shows the same card where its images go.
///
/// On the wire it's an inline `file` part, `data:text/plain;base64,…` named
/// “Pasted Text”. The V2 server reads the bytes as `text/plain`
/// (`Mime.detect`) and gives the model the whole text after the typed words
/// (`to-llm-message.ts` `textAttachment`: “Attached file: Pasted Text” and
/// the contents). The stored message keeps the file inline, so the
/// transcript and the inbox hand it back and any inline `text/plain` file
/// renders as this card; the TUI and desktop show it as a named file chip.
///
/// A paste can be megabytes on one line, so nothing here copies or splits
/// the whole text: `isLong` and `preview` look at a bounded prefix, and
/// `PastedTextSummary` counts lines in one byte scan, once, when the
/// attachment (or transcript file) is made. Cards and the viewer's header
/// only read the summary.
nonisolated enum PastedText {
  static let name = "Pasted Text"
  static let mime = "text/plain"
  /// A paste longer than this many lines, or characters, becomes a card. The
  /// line limit is the bubble's fold (`UserBubbleFold`), so a pasted block
  /// never lands as a bubble that would fold.
  static let lineLimit = 12
  static let characterLimit = 1_000
  /// The card's preview reads at most this much of the start of a paste.
  static let previewWindowBytes = 4 * 1024

  /// More than `lineLimit` lines or `characterLimit` characters. Touches at
  /// most `characterLimit` characters (about 4 KB), however long the text.
  static func isLong(_ text: String) -> Bool {
    let utf8 = text.utf8
    if utf8.count > characterLimit,
       let index = text.index(text.startIndex, offsetBy: characterLimit, limitedBy: text.endIndex),
       index < text.endIndex {
      return true
    }
    // At most `characterLimit` characters remain, so this scan is bounded.
    var newlines = 0
    for byte in utf8 where byte == 0x0A {
      newlines += 1
      // 13 newlines are 13 lines even when the last ends the text.
      if newlines > lineLimit { return true }
    }
    return newlines == lineLimit && utf8.last != 0x0A
  }

  /// Lines as an editor numbers them: a trailing newline adds none. One
  /// pass over the bytes, no copies.
  static func lineCount(_ text: String) -> Int {
    PastedTextSummary.scan(text.utf8).lineCount
  }

  /// The composer attachment for a paste, with its summary computed once;
  /// line endings are normalised like desktop's.
  static func attachment(_ text: String, id: UUID = UUID()) -> OpenCodeOutgoingAttachment {
    let normalized = text.utf8.contains(0x0D)
      ? text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
      : text
    return OpenCodeOutgoingAttachment(
      id: id, data: Data(normalized.utf8), mime: mime, name: name,
      pastedText: normalized, pasted: PastedTextSummary(normalized)
    )
  }

  /// The text of a file that's plain text, else nil.
  static func text(mime: String, data: Data) -> String? {
    guard isText(mime: mime) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func isText(mime: String) -> Bool {
    mime.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == Self.mime
  }

  /// The first lines with words on them, tabs as spaces, each at most 200
  /// characters, read from only the first `previewWindowBytes` of the text.
  static func preview(_ text: String, lines: Int = 2) -> [String] {
    let utf8 = text.utf8
    let end = utf8.index(utf8.startIndex, offsetBy: min(previewWindowBytes, utf8.count))
    // A byte index inside a character rounds down to its start.
    let window = text[..<end]
    var result: [String] = []
    for line in window.split(separator: "\n", omittingEmptySubsequences: true) {
      let trimmed = line.prefix(400).replacingOccurrences(of: "\t", with: "  ").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      result.append(String(trimmed.prefix(200)))
      if result.count == lines { break }
    }
    return result
  }
}

/// What a Pasted Text card and the viewer's header show, computed once from
/// the text: its line count, size, longest line and a bounded preview.
nonisolated struct PastedTextSummary: Equatable, Hashable, Codable, Sendable {
  var lineCount: Int
  var byteCount: Int
  /// Bytes in the longest line; the viewer opens very long lines as plain text.
  var longestLineBytes: Int
  var preview: [String]

  /// Above either, the viewer shows plain text rather than numbered lines:
  /// the code viewer's limit for files, and a line too long for one row.
  static let plainTextBytes = AgentFileLoader.maxHighlightedBytes
  static let plainLineBytes = 16 * 1024

  init(_ text: String) {
    Self.recordComputation()
    let scan = Self.scan(text.utf8)
    lineCount = scan.lineCount
    byteCount = text.utf8.count
    longestLineBytes = scan.longestLineBytes
    preview = PastedText.preview(text)
  }

  init(lineCount: Int, byteCount: Int, longestLineBytes: Int, preview: [String]) {
    self.lineCount = lineCount
    self.byteCount = byteCount
    self.longestLineBytes = longestLineBytes
    self.preview = preview
  }

  /// “42 lines · 3 KB”.
  var summary: String {
    "\(lineCount) \(lineCount == 1 ? "line" : "lines") · \(size)"
  }

  /// “42 lines”, or the size of one long line.
  var length: String { lineCount > 1 ? "\(lineCount) lines" : size }

  var size: String { ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file) }

  /// Too big, or a line too long, for the numbered code viewer.
  var opensAsPlainText: Bool { byteCount > Self.plainTextBytes || longestLineBytes > Self.plainLineBytes }

  /// One pass: newlines (a trailing one adds no line) and the longest line.
  static func scan(_ utf8: String.UTF8View) -> (lineCount: Int, longestLineBytes: Int) {
    let counted = utf8.withContiguousStorageIfAvailable { scan(buffer: UnsafeRawBufferPointer($0)) }
    if let counted { return counted }
    let bytes = Array(utf8)
    return bytes.withUnsafeBytes { scan(buffer: $0) }
  }

  private static func scan(buffer: UnsafeRawBufferPointer) -> (lineCount: Int, longestLineBytes: Int) {
    guard let base = buffer.baseAddress, buffer.count > 0 else { return (1, 0) }
    var newlines = 0
    var longest = 0
    var start = 0
    while start < buffer.count {
      guard let hit = memchr(base + start, 0x0A, buffer.count - start) else {
        longest = max(longest, buffer.count - start)
        break
      }
      let offset = base.distance(to: UnsafeRawPointer(hit))
      longest = max(longest, offset - start)
      newlines += 1
      start = offset + 1
    }
    let endsWithNewline = buffer[buffer.count - 1] == 0x0A
    return (max(newlines + (endsWithNewline ? 0 : 1), 1), longest)
  }

#if DEBUG
  /// Counts the summaries computed while a test holds it, so the test can
  /// prove a card or a send computes none of its own.
  nonisolated final class Tally: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func increment() { value.withLock { $0 += 1 } }
  }
  @TaskLocal static var tally: Tally?
  private static func recordComputation() { tally?.increment() }
#else
  private static func recordComputation() {}
#endif
}
