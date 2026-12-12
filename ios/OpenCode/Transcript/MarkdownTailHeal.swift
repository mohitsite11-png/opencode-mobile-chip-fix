import Foundation

/// Heals the end of the block that's still streaming, so a half-written
/// marker never draws as literal text and then flips into formatting: `**bold`
/// shows as bold, `` `code `` as code, `[label](https://…` as its label, and a
/// trailing `**` with nothing after it yet is hidden. A port of the desktop
/// app's `patchmark` `heal.ts` (itself after Vercel streamdown's `remend`).
/// Only the live tail is healed; completed blocks parse as written.
nonisolated enum MarkdownTailHeal {
  /// Bytes to drop from the right-trimmed end, then text to append.
  struct Edit: Equatable {
    var strip: Int
    var append: String
  }

  /// Heals the last block of a text segment (paragraph, list item, heading,
  /// quote or table cell). A segment that ends in a blank line has nothing
  /// open: its last block is finished.
  static func healLastBlock(_ segment: String) -> String {
    guard let start = lastInlineRunStart(segment) else { return segment }
    let contentStart = markerEnd(segment, from: start)
    let content = String(segment[contentStart...])
    let healed = heal(content)
    if healed == content { return segment }
    // Healed to nothing, the block would draw as its bare marker (a `-` or
    // `##` paragraph): hold it back like `holdingPendingMarker` does.
    if contentStart > start, healed.allSatisfy(\.isWhitespace) { return String(segment[..<start]) }
    return String(segment[..<contentStart]) + healed
  }

  /// The end of a list, heading or quote marker opening the line at `start`.
  private static func markerEnd(_ segment: String, from start: String.Index) -> String.Index {
    var index = start
    while index < segment.endIndex, segment[index] == " " || segment[index] == "\t" { index = segment.index(after: index) }
    let rest = segment[index...]
    for bullet in ["- ", "* ", "• ", "> "] where rest.hasPrefix(bullet) {
      return segment.index(index, offsetBy: bullet.count)
    }
    if rest.hasPrefix(">") { return segment.index(after: index) }
    let digits = rest.prefix(while: \.isNumber)
    if !digits.isEmpty, rest.dropFirst(digits.count).hasPrefix(". ") {
      return segment.index(index, offsetBy: digits.count + 2)
    }
    let hashes = rest.prefix(while: { $0 == "#" })
    if !hashes.isEmpty, hashes.count <= 6, rest.dropFirst(hashes.count).first == " " {
      return segment.index(index, offsetBy: hashes.count + 1)
    }
    return start
  }

  /// Where the last inline run starts, or nil when there's nothing to heal.
  static func lastInlineRunStart(_ segment: String) -> String.Index? {
    let lines = segment.split(separator: "\n", omittingEmptySubsequences: false)
    guard let last = lines.last, !last.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
    var first = lines.count - 1
    // A table row heals only its last cell.
    if last.trimmingCharacters(in: .whitespaces).hasPrefix("|") {
      guard let bar = last.lastIndex(of: "|") else { return nil }
      return last.index(after: bar)
    }
    let quoted = last.trimmingCharacters(in: .whitespaces).hasPrefix(">")
    while first > 0 {
      let line = lines[first]
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if quoted {
        let above = lines[first - 1].trimmingCharacters(in: .whitespaces)
        if !above.hasPrefix(">") { break }
        first -= 1
        continue
      }
      if startsBlock(trimmed) { break }
      let above = lines[first - 1].trimmingCharacters(in: .whitespaces)
      // A heading is one line; a table row or quote above starts its own block.
      if above.isEmpty || above.hasPrefix("#") || above.hasPrefix("|") || above.hasPrefix(">") { break }
      first -= 1
    }
    let head = lines[first].trimmingCharacters(in: .whitespaces)
    // Display math streams as text until it closes (docs/transcript.md).
    if head.hasPrefix("$$") || head.hasPrefix("\\[") { return nil }
    return lines[first].startIndex
  }

  private static func startsBlock(_ trimmed: String) -> Bool {
    if trimmed.hasPrefix("#") || trimmed.hasPrefix(">") || trimmed.hasPrefix("|") { return true }
    if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") { return true }
    let digits = trimmed.prefix(while: \.isNumber)
    return !digits.isEmpty && trimmed.dropFirst(digits.count).hasPrefix(". ")
  }

  /// Repairs incomplete inline markers at the end of `text` without touching
  /// closed spans.
  static func heal(_ text: String) -> String {
    let bytes = Array(text.utf8)
    let edit = edit(for: bytes)
    if edit.strip == 0, edit.append.isEmpty { return text }
    let end = rtrimLength(bytes)
    return String(decoding: bytes[..<max(0, end - edit.strip)], as: UTF8.self) + edit.append
  }

  static func edit(for text: String) -> Edit { edit(for: Array(text.utf8)) }

  // MARK: The scan (heal.ts `computeTailHeal`), over UTF-8 bytes. Every
  // decision reads ASCII, so a byte scan matches the UTF-16 original.

  private struct Open {
    var ch: UInt8
    var len: Int
    /// Index just after the opening run.
    var after: Int
    var start: Int
  }

  private static func edit(for input: [UInt8]) -> Edit {
    var text = Array(input[..<rtrimLength(input)])
    guard !text.isEmpty else { return Edit(strip: 0, append: "") }
    var heal = Edit(strip: 0, append: "")

    // 1. An unfinished link or image at the very end shows just its label.
    if let lastOpen = text.lastIndex(of: 0x5B), lastOpen == 0 || text[lastOpen - 1] != 0x5C {
      let start = lastOpen > 0 && text[lastOpen - 1] == 0x21 ? lastOpen - 1 : lastOpen
      if let match = linkTail(text, from: start) {
        heal = Edit(strip: match.length, append: match.replacement)
        text = Array(text[..<(text.count - match.length)]) + Array(match.replacement.utf8)
      }
    }

    // Not in heal.ts: a delimiter run at the very end after a space can
    // neither open nor close yet. Hide it, so `- **` or `text **` never
    // shows its stars for a frame (or closes an earlier run as `***`).
    if let last = text.last, last == 0x2A || last == 0x5F || last == 0x7E {
      var start = text.count
      while start > 0, text[start - 1] == last { start -= 1 }
      if start == 0 || isSpace(text[start - 1]) {
        var cut = start
        while cut > 0, text[cut - 1] == 0x20 || text[cut - 1] == 0x09 { cut -= 1 }
        heal = compose(heal, Edit(strip: text.count - cut, append: ""))
        text.removeSubrange(cut...)
      }
    }

    // 2. Code spans, math, and emphasis delimiters.
    let n = text.count
    var codeOpen: (len: Int, start: Int)?
    var wordHadEm = false
    var stack: [Open] = []
    var counts: [UInt8: Int] = [0x2A: 0, 0x5F: 0, 0x7E: 0]
    func push(_ open: Open) {
      counts[open.ch, default: 0] += 1
      stack.append(open)
    }
    func pop() {
      let open = stack.removeLast()
      counts[open.ch, default: 0] -= 1
    }
    func at(_ index: Int) -> UInt8? { index >= 0 && index < n ? text[index] : nil }
    var i = 0
    while i < n {
      let c = text[i]
      if let open = codeOpen {
        if c == 0x60 {
          var run = 1
          while i + run < n, text[i + run] == 0x60 { run += 1 }
          if run == open.len { codeOpen = nil }
          i += run
        } else {
          i += 1
        }
        continue
      }
      if isSpace(c) {
        wordHadEm = false
        i += 1
        continue
      }
      if c == 0x5C {
        if let length = parenMath(text, at: i) {
          i += length
          continue
        }
        i += 2
        continue
      }
      if c == 0x60 {
        var run = 1
        while i + run < n, text[i + run] == 0x60 { run += 1 }
        codeOpen = (run, i)
        i += run
        continue
      }
      if c == 0x24 {
        if let length = dollarMath(text, at: i) {
          i += length
          continue
        }
        i += 1
        continue
      }
      if c == 0x2A || c == 0x5F || c == 0x7E {
        var run = 1
        while i + run < n, text[i + run] == c { run += 1 }
        let prev = at(i - 1)
        let next = at(i + run)
        let isUnderscore = c == 0x5F
        let isSingleStar = c == 0x2A && run == 1
        let canOpen = !isSpace(next)
          && !(isUnderscore && isAlnum(prev))
          && !(isSingleStar && isAlnum(prev) && !wordHadEm)
        let canClose = !isSpace(prev) && !(isUnderscore && isAlnum(next))
        if c == 0x2A, run >= 2 || canOpen { wordHadEm = true }
        if c == 0x7E, run > 2 {
          i += run
          continue
        }
        var remaining = run
        if canClose {
          while remaining > 0, !stack.isEmpty {
            if stack[stack.count - 1].ch != c {
              if counts[c, default: 0] == 0 { break }
              while stack[stack.count - 1].ch != c { pop() }
            }
            if stack[stack.count - 1].len <= remaining {
              remaining -= stack[stack.count - 1].len
              pop()
            } else {
              stack[stack.count - 1].len -= remaining
              remaining = 0
            }
          }
        }
        if remaining > 0, canOpen {
          let start = i + (run - remaining)
          if c == 0x7E {
            push(Open(ch: c, len: remaining, after: i + run, start: start))
          } else if remaining >= 3 {
            push(Open(ch: c, len: 2, after: i + run, start: start))
            push(Open(ch: c, len: 1, after: i + run, start: start + 2))
          } else {
            push(Open(ch: c, len: remaining, after: i + run, start: start))
          }
        }
        i += run
        continue
      }
      i += 1
    }

    var strip = 0
    var append = ""
    var codeClosed = false
    var nonSpaceEnd = rtrimLength(text)

    if let open = codeOpen {
      if open.start + open.len >= nonSpaceEnd {
        strip = n - open.start
      } else {
        append += String(repeating: "`", count: open.len)
        codeClosed = true
      }
    }

    // Close (innermost first) markers with content after them; drop
    // trailing markers that have none.
    var limit = n - strip
    func clampNonSpaceEnd() {
      if nonSpaceEnd > limit {
        nonSpaceEnd = limit
        while nonSpaceEnd > 0, isSpace(text[nonSpaceEnd - 1]) { nonSpaceEnd -= 1 }
      }
    }
    clampNonSpaceEnd()
    for open in stack.reversed() {
      if open.start >= limit { continue }
      if open.after >= nonSpaceEnd {
        if append.isEmpty {
          // A dangling opener at the end: hide it and the spaces before it.
          var cut = open.start
          while cut > 0, text[cut - 1] == 0x20 || text[cut - 1] == 0x09 { cut -= 1 }
          strip = n - cut
          limit = cut
          clampNonSpaceEnd()
        }
        continue
      }
      append += String(repeating: Character(UnicodeScalar(open.ch)), count: open.len)
    }

    // Closers hug the text: drop trailing spaces before appending.
    if !append.isEmpty, !codeClosed {
      var cut = n - strip
      while cut > 0, isSpace(text[cut - 1]) { cut -= 1 }
      strip = n - cut
    }

    return compose(heal, Edit(strip: strip, append: append))
  }

  private static func compose(_ a: Edit, _ b: Edit) -> Edit {
    let appended = Array(a.append.utf8)
    if b.strip <= appended.count {
      return Edit(strip: a.strip, append: String(decoding: appended[..<(appended.count - b.strip)], as: UTF8.self) + b.append)
    }
    return Edit(strip: a.strip + (b.strip - appended.count), append: b.append)
  }

  /// `(!?)\[([^\]\n]*)\]\(([^)\n]*)$` from `start`: its length and what replaces it.
  private static func linkTail(_ text: [UInt8], from start: Int) -> (length: Int, replacement: String)? {
    var i = start
    let image = text[i] == 0x21
    if image { i += 1 }
    guard i < text.count, text[i] == 0x5B else { return nil }
    i += 1
    let labelStart = i
    while i < text.count, text[i] != 0x5D, text[i] != 0x0A { i += 1 }
    guard i + 1 < text.count, text[i] == 0x5D, text[i + 1] == 0x28 else { return nil }
    let label = String(decoding: text[labelStart..<i], as: UTF8.self)
    i += 2
    while i < text.count {
      if text[i] == 0x29 || text[i] == 0x0A { return nil }
      i += 1
    }
    return (text.count - start, image ? "" : label)
  }

  /// `\\\(((?:\\.|[^\\\n])*?)\\\)` anchored at `i`.
  private static func parenMath(_ text: [UInt8], at i: Int) -> Int? {
    guard i + 1 < text.count, text[i] == 0x5C, text[i + 1] == 0x28 else { return nil }
    var j = i + 2
    while j < text.count {
      if text[j] == 0x5C, j + 1 < text.count, text[j + 1] == 0x29 { return j + 2 - i }
      if text[j] == 0x5C {
        guard j + 1 < text.count, text[j + 1] != 0x0A else { return nil }
        j += 2
      } else if text[j] == 0x0A {
        return nil
      } else {
        j += 1
      }
    }
    return nil
  }

  /// `$$…$$` or `$…$` (heal.ts `reInlineDollarMath`) anchored at `i`.
  private static func dollarMath(_ text: [UInt8], at i: Int) -> Int? {
    let n = text.count
    if i + 1 < n, text[i + 1] == 0x24 {
      // \$\$(?!\$)((?:\\.|[^\\\n])*?(?:\\.|[^\\\n$]))\$\$
      if i + 2 < n, text[i + 2] == 0x24 { return nil }
      var j = i + 2
      var units = 0
      var lastValid = false
      while j < n {
        if units > 0, lastValid, j + 1 < n, text[j] == 0x24, text[j + 1] == 0x24 { return j + 2 - i }
        if text[j] == 0x5C {
          guard j + 1 < n, text[j + 1] != 0x0A else { return nil }
          lastValid = true
          j += 2
        } else if text[j] == 0x0A {
          return nil
        } else {
          lastValid = text[j] != 0x24
          j += 1
        }
        units += 1
      }
      return nil
    }
    // \$(?=[^\s$])((?:\\.|[^\\\n$])*?(?:\\\S|[^\s\\$]))\$(?!\w)
    guard i + 1 < n, !isRegexSpace(text[i + 1]), text[i + 1] != 0x24 else { return nil }
    var j = i + 1
    var lastValid = false
    while j < n {
      if j > i + 1, text[j] == 0x24, lastValid, !(j + 1 < n && isWord(text[j + 1])) { return j + 1 - i }
      if text[j] == 0x5C {
        guard j + 1 < n, text[j + 1] != 0x0A else { return nil }
        lastValid = !isRegexSpace(text[j + 1])
        j += 2
      } else if text[j] == 0x0A || text[j] == 0x24 {
        return nil
      } else {
        lastValid = !isRegexSpace(text[j])
        j += 1
      }
    }
    return nil
  }

  private static func isSpace(_ c: UInt8?) -> Bool {
    guard let c else { return true }
    return c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D
  }

  private static func isRegexSpace(_ c: UInt8) -> Bool {
    c == 0x20 || (0x09...0x0D).contains(c)
  }

  private static func isAlnum(_ c: UInt8?) -> Bool {
    guard let c else { return false }
    return (0x30...0x39).contains(c) || (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c)
  }

  private static func isWord(_ c: UInt8) -> Bool { isAlnum(c) || c == 0x5F }

  private static func rtrimLength(_ text: [UInt8]) -> Int {
    var end = text.count
    while end > 0, isSpace(text[end - 1]) { end -= 1 }
    return end
  }
}
