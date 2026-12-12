import Foundation
import Testing
@testable import OpenCode

/// A refresh reuses the rows of messages whose content hasn't changed, so
/// it parses (Markdown, syntax highlighting) only the ones that did.
struct ParsedMessageCacheTests {
  private func page(_ run: String, replies: [String]) -> Data {
    let messages = replies.enumerated().map { index, text in
      #"{"id":"msg_\#(run)_\#(index)","type":"assistant","content":[{"type":"text","text":"\#(text)"}]}"#
    }
    return Data(#"{"data":[\#(messages.reversed().joined(separator: ","))]}"#.utf8)
  }

  private func decode(_ data: Data) throws -> (items: [OpenCodeTranscriptItem], parsed: Int) {
    let tally = NewMessagesMark.Tally()
    let items = try ParsedMessageCache.$parsed.withValue(tally) { try OpenCodeClient.decodeTranscriptPage(data).items }
    return (items, tally.count)
  }

  @Test func aRefreshParsesOnlyTheMessagesThatChanged() throws {
    let run = UUID().uuidString.prefix(8)
    let replies = (0..<30).map { "Reply \($0) with `code` and **bold**\n\n```swift\nlet x = \($0)\n```" }
      .map { $0.replacingOccurrences(of: "\n", with: "\\n") }
    let first = try decode(page(String(run), replies: replies))
    #expect(first.parsed == 30)
    let again = try decode(page(String(run), replies: replies))
    #expect(again.parsed == 0, "An unchanged window parses nothing")
    #expect(again.items == first.items)

    var edited = replies
    edited[29] += " and more"
    let changed = try decode(page(String(run), replies: edited))
    #expect(changed.parsed == 1, "Only the message that changed is parsed")
    #expect(Array(changed.items.dropLast()) == Array(first.items.dropLast()))
    #expect(changed.items.last != first.items.last)
  }

  @Test func inlineImagesAreNeverKept() throws {
    let run = UUID().uuidString.prefix(8)
    let png = Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString()
    let data = Data(#"{"data":[{"id":"msg_\#(run)_img","type":"user","text":"Look","files":[{"mime":"image/png","data":"\#(png)","source":{"type":"inline"}}]}]}"#.utf8)
    #expect(try decode(data).parsed == 1)
    #expect(try decode(data).parsed == 1, "A message holding image bytes is parsed again rather than kept")
  }

  @Test func largePastedFilesAreNeverKept() throws {
    let run = UUID().uuidString.prefix(8)
    let text = Data(String(repeating: "pasted line\n", count: 7_000).utf8).base64EncodedString()
    let data = Data(#"{"data":[{"id":"msg_\#(run)_paste","type":"user","text":"Read this","files":[{"mime":"text/plain","name":"paste.txt","data":"\#(text)","source":{"type":"inline"}}]}]}"#.utf8)
    let first = try decode(data)
    #expect(first.items.contains { if case .userFiles = $0 { true } else { false } })
    #expect(try decode(data).parsed == 1, "A pasted file over 64 KB is parsed again rather than kept")
  }

  @Test func theCacheStaysBounded() {
    let cache = ParsedMessageCache()
    for index in 0...ParsedMessageCache.limit {
      _ = cache.items(id: "m\(index)", key: index) { [.userText(id: "m\(index)", text: "")] }
    }
    var parsed = 0
    // The newest half survived the trim; the oldest went.
    _ = cache.items(id: "m\(ParsedMessageCache.limit)", key: ParsedMessageCache.limit) { parsed += 1; return [] }
    _ = cache.items(id: "m0", key: 0) { parsed += 1; return [] }
    #expect(parsed == 1)
  }
}
