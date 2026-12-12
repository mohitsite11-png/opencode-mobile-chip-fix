import Foundation

/// The page a message was sent from: what the agent receives with the user's
/// words. Read once, at send, from the open page (`PageReaderClient`).
nonisolated struct OpenCodePageContext: Equatable, Sendable {
  var url: URL
  var title: String
  /// The page's selected text, if any (never from a form field).
  var selection: String?
  /// What's on screen, without form fields, capped at `visibleTextLimit`.
  var visibleText: String?
  /// How far down the page the reader is, 0…1.
  var scroll: Double?

  /// Bytes of visible text the agent gets at most.
  static let visibleTextLimit = 4 * 1024
  static let selectionLimit = 1024
  static let titleLimit = 200

  /// The same page, capped and trimmed for the wire.
  var bounded: OpenCodePageContext {
    var page = self
    page.title = Self.trimmedClip(title, bytes: Self.titleLimit)
    page.selection = selection.flatMap { Self.trimmedClip($0, bytes: Self.selectionLimit).nonEmpty }
    page.visibleText = visibleText.flatMap { Self.trimmedClip($0, bytes: Self.visibleTextLimit).nonEmpty }
    page.scroll = scroll.map { min(1, max(0, ($0 * 100).rounded() / 100)) }
    return page
  }

  private static func trimmedClip(_ text: String, bytes: Int) -> String {
    clip(text.trimmingCharacters(in: .whitespacesAndNewlines), bytes: bytes)
  }

  /// At most `bytes` of UTF-8, cut on a character boundary.
  static func clip(_ text: String, bytes: Int) -> String {
    guard text.utf8.count > bytes else { return text }
    var result = ""
    var used = 0
    for character in text {
      let size = String(character).utf8.count
      if used + size > bytes - 3 { break }
      result.append(character)
      used += size
    }
    return result + "…"
  }
}

/// The page context a send carries while it posts, like `PromptNotification`:
/// `postPrompt` folds it into the body without changing every client mock.
nonisolated enum PromptPageContext {
  @TaskLocal static var current: OpenCodePageContext?
}

nonisolated extension OpenCodePromptPresentation {
  /// The model-visible block after the user's words:
  /// `<page url="…" title="…" selection="…">visible text</page>`.
  static func pageBlock(_ page: OpenCodePageContext) -> String {
    let page = page.bounded
    var attributes = "url=\"\(attribute(page.url.absoluteString))\" title=\"\(attribute(page.title))\""
    if let selection = page.selection { attributes += " selection=\"\(attribute(selection))\"" }
    let visible = (page.visibleText ?? "").replacingOccurrences(of: "</page>", with: "&lt;/page&gt;")
    return "<page \(attributes)>\n\(visible)\n</page>"
  }

  /// The typed text and file references, then the page block.
  static func modelText(_ text: String, files: [OpenCodeFileReference], page: OpenCodePageContext?) -> String {
    let base = modelText(text, files: files)
    guard let page else { return base }
    return base.isEmpty ? pageBlock(page) : base + "\n\n" + pageBlock(page)
  }

  /// The text a client shows: no reference lines, and no page block when the
  /// message says it carries one (`metadata.page`).
  static func displayText(_ text: String, files: [OpenCodeFileReference], metadata: [String: OpenCodeJSONValue]?) -> String {
    let stripped = metadata?["page"] == nil ? text : removingPageBlock(text)
    return displayText(stripped, files: files)
  }

  static func removingPageBlock(_ text: String) -> String {
    guard let range = text.range(of: #"\s*<page url="[^"]*"[^>]*>[\s\S]*</page>\s*$"#, options: .regularExpression) else { return text }
    return String(text[..<range.lowerBound])
  }

  private static func attribute(_ value: String) -> String {
    value
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "\"", with: "&quot;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: "\n", with: " ")
  }
}
