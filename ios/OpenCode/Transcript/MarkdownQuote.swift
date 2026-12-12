import Foundation

/// Formats selected assistant reply text as a Markdown blockquote and appends
/// it to the composer draft with a trailing blank line ready for the reply.
nonisolated enum MarkdownQuote {
  static func blockquote(from text: String) -> String? {
    let normalized = normalizeNewlines(in: text).trimmingCharacters(in: .newlines)
    guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
    return lines.map { "> \($0)" }.joined(separator: "\n")
  }

  static func fencedCode(_ text: String, language: String?) -> String {
    var normalized = normalizeNewlines(in: text)
    while normalized.hasPrefix("\n") { normalized.removeFirst() }
    while normalized.hasSuffix("\n") { normalized.removeLast() }
    let fenceLength = max(3, longestBacktickRun(in: normalized) + 1)
    let fence = String(repeating: "`", count: fenceLength)
    let tag = (language ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return "\(fence)\(tag)\n\(normalized)\n\(fence)"
  }

  static func append(_ blockquote: String, to draft: String) -> String {
    let normalizedDraft = draft
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    guard !normalizedDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return "\(blockquote)\n\n"
    }
    var prefix = normalizedDraft
    while prefix.hasSuffix("\n") {
      prefix.removeLast()
    }
    return "\(prefix)\n\n\(blockquote)\n\n"
  }

  private static func normalizeNewlines(in text: String) -> String {
    text
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
      .replacingOccurrences(of: "\u{2028}", with: "\n")
      .replacingOccurrences(of: "\u{2029}", with: "\n")
  }

  private static func longestBacktickRun(in text: String) -> Int {
    var best = 0
    var current = 0
    for scalar in text.unicodeScalars {
      if scalar == "`" {
        current += 1
        if current > best { best = current }
      } else {
        current = 0
      }
    }
    return best
  }
}
