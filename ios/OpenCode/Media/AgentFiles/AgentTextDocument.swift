import Foundation
import SwiftUI
import UIKit

/// Highlighted lines or lazy TextKit 2 storage for the code viewer, built off the main actor.
nonisolated struct AgentTextDocument: Equatable, Sendable {
  nonisolated struct AttributedBox: @unchecked Sendable {
    let value: NSAttributedString
  }

  let id = UUID()
  let lines: [AttributedString]
  let text: String
  let lineCount: Int
  /// The line a `path:42` reference pointed at, when it exists.
  let focusLine: Int?
  let focusUTF16Range: NSRange?
  private let attributedBox: AttributedBox?

  var attributedText: NSAttributedString? { attributedBox?.value }
  var usesLazyTextView: Bool { lines.isEmpty }

  static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

  /// Highlighting is linear and capped to a prefix and line length shared with `SyntaxHighlighter`.
  static let maxHighlightedCharacters = SyntaxHighlighter.maxHighlightedUTF8Bytes
  /// Files up to this size with short lines render numbered SwiftUI rows; larger files use TextKit 2.
  static let maxNumberedBytes = 64 * 1024
  static let maxNumberedLines = 1_500
  static let maxNumberedLineBytes = SyntaxHighlighter.maxHighlightedLineUTF8Bytes
  /// Maximum bytes per paragraph so TextKit 2 never lays out a multi-megabyte single line.
  static let maxParagraphBytes = 4_096
  static let jsonExtensions: Set<String> = ["json", "jsonc", "jsonl"]
  /// Prose, not code: keyword colouring would mark ordinary words.
  static let proseExtensions: Set<String> = ["md", "markdown", "mdx", "txt", "log", "csv", "tsv", "rtf"]
  static let markdownExtensions: Set<String> = ["md", "markdown", "mdx"]

  static var codeUIFont: UIFont {
    UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular))
  }

  init(source: String, fileName: String, focusLine: Int?) {
    let language = AttachmentFileType.fileExtension(fileName)
    let formatted = Self.formatSource(source, language: language)
    let scan = PastedTextSummary.scan(formatted.utf8)
    let clampedFocus = focusLine.flatMap { (1...max(scan.lineCount, 1)).contains($0) ? $0 : nil }
    self.lineCount = scan.lineCount
    self.focusLine = clampedFocus

    if formatted.utf8.count <= Self.maxNumberedBytes,
       scan.lineCount <= Self.maxNumberedLines,
       scan.longestLineBytes <= Self.maxNumberedLineBytes {
      let highlighted = !Self.proseExtensions.contains(language)
        ? SyntaxHighlighter.highlight(formatted, language: language.isEmpty ? nil : language)
        : AttributedString(formatted)
      self.lines = Self.lines(of: highlighted)
      self.text = ""
      self.focusUTF16Range = nil
      self.attributedBox = nil
    } else {
      self.lines = []
      let focusRange = clampedFocus.flatMap { Self.focusRange(in: formatted, line: $0) }
      self.focusUTF16Range = focusRange
      let needsHighlighting = !Self.proseExtensions.contains(language)
      if needsHighlighting || focusRange != nil {
        let attributed = NSMutableAttributedString(
          string: formatted,
          attributes: [.font: Self.codeUIFont, .foregroundColor: ThemePalette.uiText]
        )
        if needsHighlighting {
          SyntaxHighlighter.applyHighlighting(
            to: attributed,
            source: formatted,
            maxUTF8Bytes: Self.maxHighlightedCharacters,
            language: language.isEmpty ? nil : language
          )
        }
        if let focusRange {
          attributed.addAttribute(.backgroundColor, value: UIColor.systemYellow.withAlphaComponent(0.22), range: focusRange)
        }
        self.text = ""
        self.attributedBox = AttributedBox(value: attributed)
      } else {
        self.text = formatted
        self.attributedBox = nil
      }
    }
  }

  /// Plain lines, never highlighted, split from the string itself when small
  /// or backed by lazy TextKit 2 storage when large.
  init(plainText source: String) {
    let formatted = Self.foldLongLines(source, maxLineBytes: Self.maxParagraphBytes)
    let scan = PastedTextSummary.scan(formatted.utf8)
    self.lineCount = scan.lineCount
    self.focusLine = nil
    self.focusUTF16Range = nil
    self.attributedBox = nil
    if formatted.utf8.count <= Self.maxNumberedBytes,
       scan.lineCount <= Self.maxNumberedLines,
       scan.longestLineBytes <= Self.maxNumberedLineBytes {
      var lines = formatted.split(separator: "\n", omittingEmptySubsequences: false).map { AttributedString(String($0)) }
      if lines.count > 1, lines.last?.characters.isEmpty == true { lines.removeLast() }
      self.lines = lines.isEmpty ? [AttributedString()] : lines
      self.text = formatted
    } else {
      self.lines = []
      self.text = formatted
    }
  }

  /// Formats minified JSON into indented lines and folds any remaining
  /// multi-kilobyte lines so every paragraph lays out in bounded time.
  static func formatSource(_ source: String, language: String) -> String {
    let scan = PastedTextSummary.scan(source.utf8)
    let isMinifiedJSON = jsonExtensions.contains(language)
      && (scan.longestLineBytes > maxNumberedLineBytes || (scan.lineCount <= 4 && scan.longestLineBytes > 200))
    if isMinifiedJSON {
      return formatJSON(source, maxLineBytes: maxParagraphBytes)
    }
    return scan.longestLineBytes > maxParagraphBytes
      ? foldLongLines(source, maxLineBytes: maxParagraphBytes)
      : source
  }

  /// Single-pass UTF-8 JSON pretty-printer that avoids Foundation object-tree allocations.
  static func formatJSON(_ source: String, maxLineBytes: Int = maxParagraphBytes) -> String {
    let utf8 = source.utf8
    guard !utf8.isEmpty else { return source }
    return utf8.withContiguousStorageIfAvailable { buffer in
      formatJSONBytes(UnsafeBufferPointer(start: buffer.baseAddress, count: buffer.count), maxLineBytes: maxLineBytes)
    } ?? Array(utf8).withUnsafeBufferPointer { formatJSONBytes($0, maxLineBytes: maxLineBytes) }
  }

  private static func formatJSONBytes(_ buffer: UnsafeBufferPointer<UInt8>, maxLineBytes: Int) -> String {
    guard let src = buffer.baseAddress, buffer.count > 0 else { return "" }
    let count = buffer.count
    var capacity = max(count * 2 + 256, 4096)
    var dst = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
    defer { dst.deallocate() }
    var outPos = 0
    var lineBytes = 0
    let maxIndent = 64
    var inString = false
    var depth = 0
    var i = 0

    func reserve(_ needed: Int) {
      guard outPos + needed > capacity else { return }
      var next = capacity * 2
      while outPos + needed > next { next *= 2 }
      let reallocated = UnsafeMutablePointer<UInt8>.allocate(capacity: next)
      memcpy(reallocated, dst, outPos)
      dst.deallocate()
      dst = reallocated
      capacity = next
    }

    func writeNewlineAndIndent() {
      let indent = min(depth * 2, maxIndent)
      dst[outPos] = 0x0A
      outPos += 1
      if indent > 0 {
        memset(dst + outPos, 0x20, indent)
        outPos += indent
      }
      lineBytes = indent
    }

    while i < count {
      reserve(72)

      let byte = src[i]
      if inString {
        if maxLineBytes > 0, lineBytes >= maxLineBytes,
           byte != 0x22, byte != 0x0A, (byte & 0xC0) != 0x80 {
          dst[outPos] = 0x0A
          outPos += 1
          lineBytes = 0
        }
        let start = i
        var cursor = i
        while cursor < count {
          let b = src[cursor]
          if b == 0x22 || b == 0x5C || b == 0x0A { break }
          if maxLineBytes > 0, lineBytes + (cursor - start) >= maxLineBytes, (b & 0xC0) != 0x80 {
            break
          }
          cursor += 1
        }
        if cursor > start {
          let span = cursor - start
          reserve(span + 8)
          memcpy(dst + outPos, src + start, span)
          outPos += span
          lineBytes += span
          i = cursor
          if i < count, maxLineBytes > 0, lineBytes >= maxLineBytes,
             src[i] != 0x22, src[i] != 0x5C, src[i] != 0x0A, (src[i] & 0xC0) != 0x80 {
            dst[outPos] = 0x0A
            outPos += 1
            lineBytes = 0
          }
          continue
        }
        dst[outPos] = byte
        outPos += 1
        lineBytes = byte == 0x0A ? 0 : lineBytes + 1
        if byte == 0x5C, i + 1 < count {
          i += 1
          let escaped = src[i]
          dst[outPos] = escaped
          outPos += 1
          lineBytes = escaped == 0x0A ? 0 : lineBytes + 1
        } else if byte == 0x22 {
          inString = false
        }
        i += 1
        continue
      }

      switch byte {
      case 0x22:
        let remaining = count - (i + 1)
        let allowed = maxLineBytes > 0 ? min(remaining, max(maxLineBytes - lineBytes, 64)) : remaining
        if allowed > 0,
           let quoteHit = memchr(src + i + 1, 0x22, allowed) {
          let innerLen = UnsafeRawPointer(src + i + 1).distance(to: UnsafeRawPointer(quoteHit))
          if memchr(src + i + 1, 0x5C, innerLen) == nil,
             memchr(src + i + 1, 0x0A, innerLen) == nil {
            let span = innerLen + 2
            reserve(span + 8)
            memcpy(dst + outPos, src + i, span)
            outPos += span
            lineBytes += span
            i += span
            continue
          }
        }
        inString = true
        dst[outPos] = 0x22
        outPos += 1
        lineBytes += 1
      case 0x20, 0x09, 0x0D:
        break
      case 0x0A:
        if depth == 0, outPos > 0, dst[outPos - 1] != 0x0A {
          dst[outPos] = 0x0A
          outPos += 1
          lineBytes = 0
        }
      case 0x7B, 0x5B:
        dst[outPos] = byte
        outPos += 1
        lineBytes += 1
        let closing: UInt8 = byte == 0x7B ? 0x7D : 0x5D
        var next = i + 1
        while next < count, src[next] == 0x20 || src[next] == 0x09 || src[next] == 0x0A || src[next] == 0x0D {
          next += 1
        }
        if next < count, src[next] == closing {
          dst[outPos] = closing
          outPos += 1
          lineBytes += 1
          i = next
        } else {
          depth += 1
          writeNewlineAndIndent()
        }
      case 0x7D, 0x5D:
        depth = max(0, depth - 1)
        writeNewlineAndIndent()
        dst[outPos] = byte
        outPos += 1
        lineBytes += 1
      case 0x2C:
        dst[outPos] = 0x2C
        outPos += 1
        writeNewlineAndIndent()
      case 0x3A:
        dst[outPos] = 0x3A
        dst[outPos + 1] = 0x20
        outPos += 2
        lineBytes += 2
      default:
        if maxLineBytes > 0, lineBytes >= maxLineBytes, (byte & 0xC0) != 0x80 {
          dst[outPos] = 0x0A
          outPos += 1
          lineBytes = 0
        }
        dst[outPos] = byte
        outPos += 1
        lineBytes += 1
      }
      i += 1
    }
    return String(unsafeUninitializedCapacity: outPos) { outBuffer in
      guard let base = outBuffer.baseAddress, outPos > 0 else { return 0 }
      memcpy(base, dst, outPos)
      return outPos
    }
  }

  /// Splits lines longer than `maxLineBytes` on UTF-8 scalar boundaries so no
  /// single paragraph forces TextKit 2 to typeset megabytes at once.
  static func foldLongLines(_ source: String, maxLineBytes: Int = maxParagraphBytes) -> String {
    guard maxLineBytes > 0, PastedTextSummary.scan(source.utf8).longestLineBytes > maxLineBytes else {
      return source
    }
    let utf8 = source.utf8
    return utf8.withContiguousStorageIfAvailable { buffer in
      foldBytes(UnsafeBufferPointer(start: buffer.baseAddress, count: buffer.count), maxLineBytes: maxLineBytes)
    } ?? Array(utf8).withUnsafeBufferPointer { foldBytes($0, maxLineBytes: maxLineBytes) }
  }

  private static func foldBytes(_ buffer: UnsafeBufferPointer<UInt8>, maxLineBytes: Int) -> String {
    guard let src = buffer.baseAddress, buffer.count > 0 else { return "" }
    let count = buffer.count
    let maxCapacity = count + count / maxLineBytes + 16
    return String(unsafeUninitializedCapacity: maxCapacity) { dstBuffer in
      guard let dst = dstBuffer.baseAddress else { return 0 }
      var outPos = 0
      var pos = 0
      while pos < count {
        let remaining = count - pos
        let lineEnd: Int
        if let hit = memchr(src + pos, 0x0A, remaining) {
          lineEnd = UnsafeRawPointer(src).distance(to: UnsafeRawPointer(hit))
        } else {
          lineEnd = count
        }
        while lineEnd - pos > maxLineBytes {
          var split = pos + maxLineBytes
          while split > pos, (src[split] & 0xC0) == 0x80 {
            split -= 1
          }
          if split == pos { split = pos + maxLineBytes }
          let chunk = split - pos
          memcpy(dst + outPos, src + pos, chunk)
          outPos += chunk
          dst[outPos] = 0x0A
          outPos += 1
          pos = split
        }
        let copyLen = lineEnd < count ? (lineEnd - pos + 1) : (lineEnd - pos)
        if copyLen > 0 {
          memcpy(dst + outPos, src + pos, copyLen)
          outPos += copyLen
          pos += copyLen
        }
      }
      return outPos
    }
  }

  private static func focusRange(in text: String, line targetLine: Int) -> NSRange? {
    guard targetLine >= 1 else { return nil }
    let utf8 = text.utf8
    let byteOffsets: (start: Int, end: Int)? = utf8.withContiguousStorageIfAvailable { buffer in
      guard let base = buffer.baseAddress, buffer.count > 0 else { return targetLine == 1 ? (0, 0) : nil }
      var currentLine = 1
      var lineStart = 0
      while lineStart < buffer.count {
        if currentLine == targetLine {
          if let hit = memchr(base + lineStart, 0x0A, buffer.count - lineStart) {
            let lineEnd = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
            return (lineStart, lineEnd)
          }
          return (lineStart, buffer.count)
        }
        guard let hit = memchr(base + lineStart, 0x0A, buffer.count - lineStart) else {
          return nil
        }
        lineStart = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit)) + 1
        currentLine += 1
      }
      return currentLine == targetLine ? (buffer.count, buffer.count) : nil
    } ?? nil
    if let byteOffsets {
      let start = utf8.index(utf8.startIndex, offsetBy: byteOffsets.start)
      let end = utf8.index(utf8.startIndex, offsetBy: byteOffsets.end)
      return NSRange(start..<end, in: text)
    }
    var currentLine = 1
    var start = utf8.startIndex
    var index = start
    while index < utf8.endIndex {
      if utf8[index] == 0x0A {
        if currentLine == targetLine {
          return NSRange(start..<index, in: text)
        }
        currentLine += 1
        start = utf8.index(after: index)
      }
      index = utf8.index(after: index)
    }
    return currentLine == targetLine ? NSRange(start..<utf8.endIndex, in: text) : nil
  }

  /// Splits on newlines, keeping each line's highlighting.
  static func lines(of text: AttributedString) -> [AttributedString] {
    var lines: [AttributedString] = []
    let characters = text.characters
    var start = characters.startIndex
    var index = start
    while index < characters.endIndex {
      if characters[index] == "\n" {
        lines.append(AttributedString(text[start..<index]))
        start = characters.index(after: index)
      }
      index = characters.index(after: index)
    }
    lines.append(AttributedString(text[start..<characters.endIndex]))
    if lines.count > 1, lines.last?.characters.isEmpty == true { lines.removeLast() }
    return lines
  }
}
