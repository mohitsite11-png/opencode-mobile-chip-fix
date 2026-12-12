import Foundation

/// TeX math in Markdown: inline `$…$`, `$$…$$` and `\(…\)` within text, and
/// display `$$…$$` and `\[…\]` on lines of their own. Code spans, code
/// blocks, and escaped dollars are never math, and neither is currency:
/// an opening `$` is followed by a non-space, its closing `$` follows a
/// non-space and isn't followed by a digit, so “$5 and $10” stays text.
nonisolated enum MathSyntax {
  /// How inline math was written, so copying a reply gives it back as is.
  enum Delimiter: String, CaseIterable, Sendable {
    case dollar, doubleDollar, parenthesis

    var open: String {
      switch self {
      case .dollar: "$"
      case .doubleDollar: "$$"
      case .parenthesis: "\\("
      }
    }

    var close: String {
      switch self {
      case .dollar: "$"
      case .doubleDollar: "$$"
      case .parenthesis: "\\)"
      }
    }

    /// Marks an inline run as math (its characters are the TeX source).
    /// A Foundation attribute, so it survives the transcript cache.
    var languageIdentifier: String { "x-math-\(rawValue)" }

    init?(languageIdentifier: String?) {
      guard let languageIdentifier, languageIdentifier.hasPrefix("x-math-"),
            let delimiter = Self(rawValue: String(languageIdentifier.dropFirst("x-math-".count)))
      else { return nil }
      self = delimiter
    }
  }

  struct InlineSpan: Equatable, Sendable {
    var source: String
    var delimiter: Delimiter
  }

  /// Display math on lines of its own.
  struct Display: Equatable, Sendable {
    var source: String
    /// The lines as written, delimiters included.
    var raw: String
    /// The line after the closing delimiter.
    var end: Int
  }

  /// Stands in for a span while Markdown parses the text around it: a word
  /// of letters and digits, so emphasis around it still applies.
  static func placeholder(_ index: Int) -> String { "zqxmath\(index)zqx" }

  /// The text with each inline math span replaced by a placeholder, and the
  /// spans in order. Code spans and backslash escapes pass through as written.
  static func extractInline(_ text: String) -> (masked: String, spans: [InlineSpan]) {
    guard text.contains("$") || text.contains("\\(") else { return (text, []) }
    let characters = Array(text)
    var masked = ""
    var spans: [InlineSpan] = []
    var index = 0

    func math(_ source: ArraySlice<Character>, _ delimiter: Delimiter) {
      masked += placeholder(spans.count)
      spans.append(InlineSpan(source: String(source), delimiter: delimiter))
    }

    while index < characters.count {
      let character = characters[index]
      if character == "`" {
        let run = runLength(of: "`", in: characters, at: index)
        if let close = closingBackticks(run, in: characters, from: index + run) {
          masked += String(characters[index..<close + run])
          index = close + run
        } else {
          masked += String(repeating: "`", count: run)
          index += run
        }
        continue
      }
      if character == "\\", index + 1 < characters.count {
        if characters[index + 1] == "(",
           let close = find(["\\", ")"], in: characters, from: index + 2),
           isSource(characters[(index + 2)..<close]) {
          math(characters[(index + 2)..<close], .parenthesis)
          index = close + 2
        } else {
          // An escape: `\$` is a dollar sign, never a delimiter.
          masked.append(character)
          masked.append(characters[index + 1])
          index += 2
        }
        continue
      }
      if character == "$" {
        if index + 1 < characters.count, characters[index + 1] == "$" {
          if let close = find(["$", "$"], in: characters, from: index + 2),
             isSource(characters[(index + 2)..<close]) {
            math(characters[(index + 2)..<close], .doubleDollar)
            index = close + 2
          } else {
            masked += "$$"
            index += 2
          }
          continue
        }
        if let close = closingDollar(in: characters, from: index + 1) {
          math(characters[(index + 1)..<close], .dollar)
          index = close + 1
          continue
        }
      }
      masked.append(character)
      index += 1
    }
    return (masked, spans)
  }

  /// Display math opening `lines[start]`: `$$` or `\[` alone or with the
  /// math, through the line that closes it. Nil until it closes, so a
  /// streaming equation reads as text, never as a half-typeset one.
  static func display(in lines: [Substring], at start: Int) -> Display? {
    let first = lines[start].trimmingCharacters(in: .whitespaces)
    let delimiters: (open: String, close: String)
    if first.hasPrefix("$$") {
      delimiters = ("$$", "$$")
    } else if first.hasPrefix("\\[") {
      delimiters = ("\\[", "\\]")
    } else {
      return nil
    }
    let rest = String(first.dropFirst(delimiters.open.count))
    if rest.hasSuffix(delimiters.close) {
      let source = String(rest.dropLast(delimiters.close.count))
      guard isSource(ArraySlice(source)) else { return nil }
      return Display(source: source.trimmingCharacters(in: .whitespaces), raw: first, end: start + 1)
    }
    // Closed later on this line, with text after it: inline, in a paragraph.
    if rest.contains(delimiters.close) { return nil }
    var source = [rest]
    var raw = [first]
    var index = start + 1
    // A display that never closes in a reasonable span is text, and so is
    // one with a blank line in it (an error in TeX too), so a stray `$$`
    // never swallows the paragraphs after it.
    while index < lines.count, index - start <= 80 {
      let line = lines[index].trimmingCharacters(in: .whitespaces)
      if line.isEmpty { return nil }
      raw.append(line)
      if line.hasSuffix(delimiters.close) {
        source.append(String(line.dropLast(delimiters.close.count)))
        let joined = source.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else { return nil }
        return Display(source: joined, raw: raw.joined(separator: "\n"), end: index + 1)
      }
      if line.contains(delimiters.close) { return nil }
      source.append(line)
      index += 1
    }
    return nil
  }

  // MARK: Scanning

  private static func runLength(of mark: Character, in characters: [Character], at start: Int) -> Int {
    var end = start
    while end < characters.count, characters[end] == mark { end += 1 }
    return end - start
  }

  /// A code span closes on a run of exactly as many backticks.
  private static func closingBackticks(_ count: Int, in characters: [Character], from start: Int) -> Int? {
    var index = start
    while index < characters.count {
      guard characters[index] == "`" else { index += 1; continue }
      let run = runLength(of: "`", in: characters, at: index)
      if run == count { return index }
      index += run
    }
    return nil
  }

  /// The first unescaped occurrence of `pattern`.
  private static func find(_ pattern: [Character], in characters: [Character], from start: Int) -> Int? {
    var index = start
    while index + pattern.count <= characters.count {
      if characters[index] == "\\", pattern.first != "\\" {
        index += 2
        continue
      }
      if Array(characters[index..<index + pattern.count]) == pattern { return index }
      index += 1
    }
    return nil
  }

  /// The `$` closing one opened just before `start`, by the currency rules.
  /// Only the next unescaped `$` can close it, and inline `$` math stays on
  /// one line.
  private static func closingDollar(in characters: [Character], from start: Int) -> Int? {
    guard start < characters.count, !characters[start].isWhitespace, characters[start] != "$" else { return nil }
    var index = start
    while index < characters.count {
      let character = characters[index]
      if character == "\\" {
        index += 2
        continue
      }
      if character.isNewline { return nil }
      if character == "$" {
        guard !characters[index - 1].isWhitespace else { return nil }
        if index + 1 < characters.count, characters[index + 1].isNumber { return nil }
        return index
      }
      index += 1
    }
    return nil
  }

  private static func isSource(_ characters: ArraySlice<Character>) -> Bool {
    characters.contains { !$0.isWhitespace }
  }
}
