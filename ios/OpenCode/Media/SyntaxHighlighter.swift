import SwiftUI
import UIKit

/// Lightweight regex-free tokenizer producing a colored AttributedString for
/// fenced code blocks. Not a full grammar — keywords, strings, comments,
/// numbers, and capitalized type names cover the readability win.
nonisolated enum SyntaxHighlighter {
  /// Lines longer than this render plain so minified JS/JSON, SVG paths, or
  /// base64 blobs never stall token scanning during streaming or file open.
  static let maxHighlightedLineUTF8Bytes = 1_000
  /// Overall byte budget per highlight call, shared by code blocks and the file viewer.
  static let maxHighlightedUTF8Bytes = 128 * 1024

  struct Result: Sendable {
    var text: AttributedString
    var safePrefixUTF8Count: Int
    var safePrefixText: AttributedString
  }

  private enum TokenKind {
    case keyword, string, number, comment, type
  }

  static func highlight(
    _ code: String,
    language: String?,
    maxUTF8Bytes: Int = maxHighlightedUTF8Bytes
  ) -> AttributedString {
    highlightWithSafePrefix(code, language: language, maxUTF8Bytes: maxUTF8Bytes, computeSafePrefix: false).text
  }

  /// Highlights up to `maxUTF8Bytes` of `source` (snapped to a line boundary)
  /// directly onto `attributed` in a single forward UTF-16 pass.
  static func applyHighlighting(
    to attributed: NSMutableAttributedString,
    source: String,
    maxUTF8Bytes: Int = maxHighlightedUTF8Bytes,
    language: String?
  ) {
    guard !source.isEmpty, maxUTF8Bytes > 0 else { return }
    let endIndex = highlightEndIndex(in: source, maxUTF8Bytes: maxUTF8Bytes)
    guard endIndex > source.startIndex else { return }
    var cursor = source.startIndex
    var utf16Cursor = 0
    attributed.beginEditing()
    scanTokens(in: source, upTo: endIndex, language: Language(hint: language)) { range, kind in
      if cursor < range.lowerBound {
        utf16Cursor += source[cursor..<range.lowerBound].utf16.count
      }
      let length = source[range].utf16.count
      if length > 0 {
        attributed.addAttribute(
          .foregroundColor,
          value: UIPalette.color(for: kind),
          range: NSRange(location: utf16Cursor, length: length)
        )
      }
      utf16Cursor += length
      cursor = range.upperBound
    } onSafeNewline: { _ in }
    attributed.endEditing()
  }

  static func highlightIncremental(
    _ code: String,
    language: String?,
    maxUTF8Bytes: Int = maxHighlightedUTF8Bytes,
    reusing previous: (source: String, safePrefixUTF8Count: Int, safePrefixText: AttributedString)?
  ) -> Result {
    if let previous,
       previous.safePrefixUTF8Count > 0,
       code.utf8.count >= previous.safePrefixUTF8Count,
       code.utf8.prefix(previous.safePrefixUTF8Count).elementsEqual(previous.source.utf8.prefix(previous.safePrefixUTF8Count)) {
      let splitUTF8 = code.utf8.index(code.utf8.startIndex, offsetBy: previous.safePrefixUTF8Count)
      let suffix = String(code[splitUTF8...])
      let remainingBudget = max(0, maxUTF8Bytes - previous.safePrefixUTF8Count)
      let suffixResult = highlightWithSafePrefix(
        suffix,
        language: language,
        maxUTF8Bytes: remainingBudget,
        computeSafePrefix: remainingBudget > 0
      )
      var fullText = previous.safePrefixText
      fullText.append(suffixResult.text)
      var newSafeText = previous.safePrefixText
      if suffixResult.safePrefixUTF8Count > 0 {
        newSafeText.append(suffixResult.safePrefixText)
      }
      return Result(
        text: fullText,
        safePrefixUTF8Count: previous.safePrefixUTF8Count + suffixResult.safePrefixUTF8Count,
        safePrefixText: newSafeText
      )
    }
    return highlightWithSafePrefix(code, language: language, maxUTF8Bytes: maxUTF8Bytes, computeSafePrefix: true)
  }

  static func highlightWithSafePrefix(
    _ code: String,
    language: String?,
    maxUTF8Bytes: Int = maxHighlightedUTF8Bytes,
    computeSafePrefix: Bool = true
  ) -> Result {
    guard !code.isEmpty, maxUTF8Bytes > 0 else {
      return Result(text: AttributedString(code), safePrefixUTF8Count: 0, safePrefixText: AttributedString())
    }
    var code = code
    code.makeContiguousUTF8()
    let endLimit = highlightEndIndex(in: code, maxUTF8Bytes: maxUTF8Bytes)
    let language = Language(hint: language)
    var result = AttributedString(code)
    var lastSafeNewlineEnd: String.Index?

    scanTokens(in: code, upTo: endLimit, language: language) { range, kind in
      result[Range(range, in: result)!].foregroundColor = Palette.color(for: kind)
    } onSafeNewline: { newlineEnd in
      lastSafeNewlineEnd = newlineEnd
    }

    if computeSafePrefix,
       let safeEnd = lastSafeNewlineEnd,
       let attrRange = Range(code.startIndex..<safeEnd, in: result) {
      let utf8Count = code.utf8.distance(from: code.utf8.startIndex, to: safeEnd.samePosition(in: code.utf8)!)
      return Result(
        text: result,
        safePrefixUTF8Count: utf8Count,
        safePrefixText: safeEnd == code.endIndex ? result : AttributedString(result[attrRange])
      )
    }
    return Result(text: result, safePrefixUTF8Count: 0, safePrefixText: AttributedString())
  }

  private static func highlightEndIndex(in code: String, maxUTF8Bytes: Int) -> String.Index {
    guard maxUTF8Bytes > 0, !code.isEmpty else { return code.startIndex }
    let utf8 = code.utf8
    guard utf8.count > maxUTF8Bytes else { return code.endIndex }
    var rawEnd = utf8.index(utf8.startIndex, offsetBy: maxUTF8Bytes)
    while rawEnd > utf8.startIndex, (utf8[rawEnd] & 0xC0) == 0x80 {
      rawEnd = utf8.index(before: rawEnd)
    }
    let lookbackStart = utf8.index(rawEnd, offsetBy: -maxHighlightedLineUTF8Bytes, limitedBy: utf8.startIndex) ?? utf8.startIndex
    if let newline = utf8[lookbackStart..<rawEnd].lastIndex(of: 0x0A) {
      return utf8.index(after: newline)
    }
    return rawEnd
  }

  private static func skipLineIfOverBudget(
    in code: String,
    from start: String.Index,
    limit endLimit: String.Index
  ) -> String.Index? {
    let utf8 = code.utf8
    guard let windowEnd = utf8.index(start, offsetBy: maxHighlightedLineUTF8Bytes + 1, limitedBy: endLimit) else {
      return nil
    }
    if utf8[start..<windowEnd].contains(0x0A) {
      return nil
    }
    let nextLineOffset: Int? = utf8.withContiguousStorageIfAvailable { buffer in
      guard let base = buffer.baseAddress else { return nil }
      let startOffset = utf8.distance(from: utf8.startIndex, to: windowEnd)
      let limitOffset = utf8.distance(from: utf8.startIndex, to: endLimit)
      guard limitOffset > startOffset,
            let hit = memchr(base + startOffset, 0x0A, limitOffset - startOffset)
      else { return limitOffset }
      return UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit)) + 1
    } ?? nil
    if let nextLineOffset {
      return utf8.index(utf8.startIndex, offsetBy: nextLineOffset)
    }
    if let nl = utf8[windowEnd..<endLimit].firstIndex(of: 0x0A) {
      return utf8.index(after: nl)
    }
    return endLimit
  }

  private static func scanTokens(
    in code: String,
    upTo endLimit: String.Index,
    language: Language,
    onToken: (Range<String.Index>, TokenKind) -> Void,
    onSafeNewline: (String.Index) -> Void
  ) {
    var index = code.startIndex
    var atLineStart = true
    while index < endLimit {
      if atLineStart {
        if let afterLongLine = skipLineIfOverBudget(in: code, from: index, limit: endLimit) {
          if afterLongLine > index, code[code.index(before: afterLongLine)] == "\n" {
            onSafeNewline(afterLongLine)
          }
          index = afterLongLine
          continue
        }
        atLineStart = false
      }

      let character = code[index]

      // Line comments
      if character == "/", language.slashComments, peek(code, after: index, limit: endLimit) == "/" {
        let end = min(lineEnd(code, from: index), endLimit)
        onToken(index..<end, .comment)
        index = end
        continue
      }
      if character == "#", language.hashComments {
        let end = min(lineEnd(code, from: index), endLimit)
        onToken(index..<end, .comment)
        index = end
        continue
      }

      // Block comments
      if character == "/", language.slashComments, peek(code, after: index, limit: endLimit) == "*" {
        var end = code.index(index, offsetBy: 2, limitedBy: endLimit) ?? endLimit
        while end < endLimit {
          if code[end] == "*", peek(code, after: end, limit: endLimit) == "/" {
            end = code.index(end, offsetBy: 2, limitedBy: endLimit) ?? endLimit
            break
          }
          end = code.index(after: end)
        }
        onToken(index..<end, .comment)
        index = end
        if index < endLimit, let afterLongLine = skipLineIfOverBudget(in: code, from: index, limit: endLimit) {
          if afterLongLine > index, code[code.index(before: afterLongLine)] == "\n" {
            onSafeNewline(afterLongLine)
          }
          index = afterLongLine
          atLineStart = true
        }
        continue
      }

      // Strings
      if character == "\"" || (character == "'" && language.singleQuoteStrings) {
        let quote = character
        var end = code.index(after: index)
        while end < endLimit, code[end] != quote, code[end] != "\n" {
          if code[end] == "\\", code.index(after: end) < endLimit {
            end = code.index(after: end)
          }
          end = code.index(after: end)
        }
        if end < endLimit, code[end] == quote { end = code.index(after: end) }
        onToken(index..<end, .string)
        index = end
        continue
      }

      // Numbers
      if character.isNumber {
        var end = code.index(after: index)
        while end < endLimit,
              code[end].isHexDigit || "xXoObB._".contains(code[end]) {
          end = code.index(after: end)
        }
        onToken(index..<end, .number)
        index = end
        continue
      }

      // Identifiers, keywords, and types
      if character.isLetter || character == "_" {
        var end = code.index(after: index)
        while end < endLimit, code[end].isLetter || code[end].isNumber || code[end] == "_" {
          end = code.index(after: end)
        }
        let word = code[index..<end]
        if language.keywords.contains(String(word)) {
          onToken(index..<end, .keyword)
        } else if word.first?.isUppercase == true {
          onToken(index..<end, .type)
        }
        index = end
        continue
      }

      let next = code.index(after: index)
      if character == "\n" {
        onSafeNewline(next)
        atLineStart = true
      }
      index = next
    }
  }

  private static func peek(_ code: String, after index: String.Index, limit: String.Index) -> Character? {
    let next = code.index(after: index)
    return next < limit ? code[next] : nil
  }

  private static func lineEnd(_ code: String, from index: String.Index) -> String.Index {
    code[index...].firstIndex(of: "\n") ?? code.endIndex
  }

  private enum Palette {
    // Dynamic colors keep cached attributed code legible when appearance or theme changes.
    static func color(for kind: TokenKind) -> Color {
      switch kind {
      case .keyword: ThemePalette.syntaxKeyword
      case .string: ThemePalette.syntaxString
      case .number: ThemePalette.syntaxNumber
      case .comment: ThemePalette.syntaxComment
      case .type: ThemePalette.syntaxType
      }
    }
  }

  private enum UIPalette {
    static func color(for kind: TokenKind) -> UIColor {
      switch kind {
      case .keyword: ThemePalette.uiSyntaxKeyword
      case .string: ThemePalette.uiSyntaxString
      case .number: ThemePalette.uiSyntaxNumber
      case .comment: ThemePalette.uiSyntaxComment
      case .type: ThemePalette.uiSyntaxType
      }
    }
  }

  private struct Language {
    var keywords: Set<String>
    var slashComments: Bool
    var hashComments: Bool
    var singleQuoteStrings: Bool

    init(hint: String?) {
      switch hint.map({ $0.lowercased() }) {
      case "swift":
        keywords = Language.swiftKeywords
        slashComments = true
        hashComments = false
        singleQuoteStrings = false
      case "js", "jsx", "ts", "tsx", "javascript", "typescript":
        keywords = Language.jsKeywords
        slashComments = true
        hashComments = false
        singleQuoteStrings = true
      case "py", "python":
        keywords = Language.pythonKeywords
        slashComments = false
        hashComments = true
        singleQuoteStrings = true
      case "sh", "bash", "zsh", "shell", "yaml", "yml", "toml":
        keywords = Language.shellKeywords
        slashComments = false
        hashComments = true
        singleQuoteStrings = true
      default:
        keywords = Language.allKeywords
        slashComments = true
        hashComments = true
        singleQuoteStrings = true
      }
    }

    static let swiftKeywords: Set<String> = [
      "func", "let", "var", "if", "else", "guard", "return", "for", "while", "switch", "case",
      "break", "continue", "struct", "class", "enum", "protocol", "extension", "import", "init",
      "self", "static", "private", "public", "internal", "final", "throws", "async", "await",
      "try", "catch", "do", "defer", "in", "where", "nil", "true", "false", "some", "any",
      "typealias", "inout", "mutating", "override", "default",
    ]

    static let jsKeywords: Set<String> = [
      "function", "const", "let", "var", "if", "else", "return", "for", "while", "switch",
      "case", "break", "continue", "class", "extends", "import", "export", "from", "default",
      "new", "this", "static", "async", "await", "try", "catch", "finally", "throw", "typeof",
      "instanceof", "in", "of", "null", "undefined", "true", "false", "interface", "type",
      "enum", "implements", "readonly", "yield",
    ]

    static let pythonKeywords: Set<String> = [
      "def", "class", "if", "elif", "else", "return", "for", "while", "break", "continue",
      "import", "from", "as", "with", "try", "except", "finally", "raise", "lambda", "pass",
      "yield", "global", "nonlocal", "in", "is", "not", "and", "or", "None", "True", "False",
      "async", "await", "self",
    ]

    /// Unlabelled fences get every general-purpose language's keywords.
    static let allKeywords = swiftKeywords.union(jsKeywords).union(pythonKeywords)

    static let shellKeywords: Set<String> = [
      "if", "then", "else", "elif", "fi", "for", "while", "do", "done", "case", "esac",
      "function", "local", "export", "return", "echo", "exit", "set", "source",
    ]
  }
}
