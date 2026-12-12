import AVFoundation
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct AgentFileAudioOwnershipTests {
  @Test func aDelayedCallStopCannotDeactivateVideoAndClosingReleasesOnce() throws {
    let owner = AudioSessionOwner()
    let active = LockIsolated(false)
    let deactivations = LockIsolated(0)
    let call = owner.holder { active.setValue(false) }
    try call.activate { active.setValue(true) }
    var model: FilePlayback? = withDependencies {
      $0.audioSessionOwner = owner
    } operation: {
      FilePlayback(player: AVPlayer(), audio: .init(
          activate: { _ in active.setValue(true) },
          deactivate: { active.setValue(false); deactivations.withValue { $0 += 1 } }
        )
      )
    }
    // An empty player performs no hardware I/O and never emits audio.
    #expect(model != nil)
    #expect(owner.activeCount == 2)
    call.release()
    #expect(active.value)
    model = nil
    #expect(owner.activeCount == 0)
    #expect(!active.value)
    #expect(deactivations.value == 1)
  }

  /// Activation used to run on the main thread and switch a call's
  /// play-and-record to `.playback` under its microphone.
  @Test func playbackActivatesOffTheCallerAndJoinsACallsSession() throws {
    let owner = AudioSessionOwner()
    let call = owner.holder {}
    try call.activate {}
    let queued = LockIsolated<[@Sendable () -> Void]>([])
    let shared = LockIsolated<[Bool]>([])
    var model: FilePlayback? = withDependencies {
      $0.audioSessionOwner = owner
    } operation: {
      FilePlayback(player: AVPlayer(), audio: .init(
          activate: { value in shared.withValue { $0.append(value) } },
          deactivate: {},
          perform: { work in queued.withValue { $0.append(work) } }
        )
      )
    }
    #expect(model != nil)
    #expect(owner.activeCount == 1, "Nothing activates on the caller's thread")
    for work in queued.value { work() }
    #expect(shared.value == [true])
    #expect(owner.activeCount == 2)
    call.release()
    model = nil
    #expect(owner.activeCount == 1, "Release runs where activation did")
    for work in queued.value.dropFirst() { work() }
    #expect(owner.activeCount == 0)
  }
}

/// Recognizing files the agent mentions, mirroring desktop's local-link rules
/// (session-ui markdown-image.ts, markdown-inline-code-kind.ts).
struct AgentFileReferenceTests {
  @Test func inlineCodePathsNeedARecognizableFileName() {
    #expect(AgentFileReference.fromInlineCode("OpenCode/SessionView.swift")?.path == "OpenCode/SessionView.swift")
    #expect(AgentFileReference.fromInlineCode("SessionView.swift")?.path == "SessionView.swift")
    #expect(AgentFileReference.fromInlineCode("/tmp/demo.mp4")?.kind == .video)
    #expect(AgentFileReference.fromInlineCode("~/Downloads/spec.pdf")?.kind == .pdf)
    #expect(AgentFileReference.fromInlineCode("Makefile")?.kind == .text)
    #expect(AgentFileReference.fromInlineCode("types/index.d.ts") != nil)

    // Code, routes, flags, URLs, and prose stay plain inline code.
    for text in ["store.send", "/api/fs/read", "--port", "https://example.com/a.pdf", "and/or", "a b.swift",
                 "foo()", "Config.lock", "v1.2", "e.g.", "docs/", "@scope/pkg", "$HOME/x.txt", "~"] {
      #expect(AgentFileReference.fromInlineCode(text) == nil, "\(text)")
    }
  }

  @Test func lineSuffixesAreSplitOff() {
    #expect(AgentFileReference.fromInlineCode("OpenCode/SessionView.swift:42") == AgentFileReference(path: "OpenCode/SessionView.swift", line: 42))
    #expect(AgentFileReference.fromInlineCode("main.go:10:4") == AgentFileReference(path: "main.go", line: 10))
    #expect(AgentFileReference.fromLink("src/app.ts#L7") == AgentFileReference(path: "src/app.ts", line: 7))
    // A dot is legal in a URL scheme; `name.swift:42` is still a path.
    #expect(AgentFileReference.fromLink("SessionView.swift:42") == AgentFileReference(path: "SessionView.swift", line: 42))
    #expect(AgentFileReference.fromLink("README.md?plain=1#L7") == AgentFileReference(path: "README.md", line: 7))
  }

  @Test func localLinksAreFilesAndWebLinksAreNot() {
    #expect(AgentFileReference.fromLink("docs/spec.pdf")?.path == "docs/spec.pdf")
    #expect(AgentFileReference.fromLink("/tmp/demo%20clip.mov")?.path == "/tmp/demo clip.mov")
    #expect(AgentFileReference.fromLink("file:///Users/kit/a.mp4")?.path == "/Users/kit/a.mp4")
    #expect(AgentFileReference.fromLink("file://other-host/a.mp4") == nil)
    #expect(AgentFileReference.fromLink("https://example.com/a.mp4") == nil)
    #expect(AgentFileReference.fromLink("mailto:kit@example.com") == nil)
    #expect(AgentFileReference.fromLink("#section") == nil)
    #expect(AgentFileReference.fromLink("README.md?plain=1")?.path == "README.md")
  }

  @Test func kindsChooseTheViewer() {
    #expect(AgentFileReference(path: "a.mov").kind == .video)
    #expect(AgentFileReference(path: "a.m4a").kind == .audio)
    #expect(AgentFileReference(path: "a.png").kind == .image)
    #expect(AgentFileReference(path: "a.pdf").kind == .pdf)
    #expect(AgentFileReference(path: "a.swift").kind == .text)
    #expect(AgentFileReference(path: "a.zip").kind == .document)
    #expect(AgentFileReference(path: "a.mp4").typeLabel == "Video · MP4")
    #expect(!AgentFileReference(path: "a.swift").kind.showsCard)
    #expect(AgentFileReference(path: "a.pdf").kind.showsCard)
  }

  @Test func targetsReadInsideTheSessionOrFromTheFilesOwnFolder() {
    let directory = "/Users/kit/code/app"
    #expect(AgentFileReference(path: "OpenCode/A.swift").target(in: directory)
      == .init(location: directory, relativePath: "OpenCode/A.swift", absolutePath: "/Users/kit/code/app/OpenCode/A.swift"))
    #expect(AgentFileReference(path: "/Users/kit/code/app/docs/./spec.pdf").target(in: directory)?.relativePath == "docs/spec.pdf")
    // Outside the session: the file's folder becomes the location.
    #expect(AgentFileReference(path: "/tmp/demo.mp4").target(in: directory)
      == .init(location: "/tmp", relativePath: "demo.mp4", absolutePath: "/tmp/demo.mp4"))
    #expect(AgentFileReference(path: "../other/x.md").target(in: directory)
      == .init(location: "/Users/kit/code/other", relativePath: "x.md", absolutePath: "/Users/kit/code/other/x.md"))
    #expect(AgentFileReference(path: "~/Downloads/a.pdf").target(in: directory)?.absolutePath == "/Users/kit/Downloads/a.pdf")
    #expect(AgentFileReference(path: "~/a.pdf").target(in: "/srv/app") == nil, "No home to expand")
    #expect(AgentFileReference(path: "a.pdf").target(in: nil) == nil)
    // A prefix that isn't a folder boundary is outside.
    #expect(AgentFileReference(path: "/Users/kit/code/app2/a.md").target(in: directory)?.location == "/Users/kit/code/app2")
  }

  /// A Windows server reports `C:\…` directories (opencode-ios #62): files
  /// inside the session read from its location as the server spelled it.
  @Test func windowsServersResolveDriveAndBackslashPaths() {
    let directory = #"C:\Users\kit\Desktop\bbb"#
    #expect(AgentFileReference(path: "Dashboard.html").target(in: directory)
      == .init(location: directory, relativePath: "Dashboard.html", absolutePath: "C:/Users/kit/Desktop/bbb/Dashboard.html"))
    #expect(AgentFileReference(path: #"src\app.ts"#).target(in: directory)?.relativePath == "src/app.ts")
    #expect(AgentFileReference(path: #"c:\users\kit\desktop\bbb\docs\..\README.md"#).target(in: directory)
      == .init(location: directory, relativePath: "README.md", absolutePath: "C:/users/kit/desktop/bbb/README.md"))
    #expect(AgentFileReference(path: "C:/Users/kit/Desktop/bbb/a.pdf").target(in: directory)?.location == directory)
    // Outside the session: the file's folder, in the server's own spelling.
    #expect(AgentFileReference(path: #"D:\media\clip.mp4"#).target(in: directory)
      == .init(location: #"D:\media"#, relativePath: "clip.mp4", absolutePath: "D:/media/clip.mp4"))
    #expect(AgentFileReference(path: #"C:\a.log"#).target(in: directory)?.location == #"C:\"#)
    #expect(AgentFileReference(path: #"\temp\a.log"#).target(in: directory)?.absolutePath == "C:/temp/a.log")
    #expect(AgentFileReference(path: "~/Downloads/a.pdf").target(in: directory)?.absolutePath == "C:/Users/kit/Downloads/a.pdf")
    #expect(AgentFileReference(path: "../bbb2/x.md").target(in: directory)?.location == #"C:\Users\kit\Desktop\bbb2"#)
    #expect(AgentFileReference(path: #"C:\Users\kit\Desktop\bbb\Dashboard.html"#).name == "Dashboard.html")
    #expect(AgentFileReference(path: #"C:\"#).target(in: directory) == nil)
    // Links and inline code name Windows files too.
    #expect(AgentFileReference.fromLink("C:/Users/kit/a.pdf")?.path == "C:/Users/kit/a.pdf")
    #expect(AgentFileReference.fromLink(#"C:\Users\kit\a.pdf"#)?.path == "C:/Users/kit/a.pdf")
    #expect(AgentFileReference.fromLink("file:///C:/Users/kit/a.pdf")?.path == "C:/Users/kit/a.pdf")
    #expect(AgentFileReference.fromInlineCode(#"C:\Users\kit\Desktop\bbb\Dashboard.html"#)?.name == "Dashboard.html")
  }

  @Test func linkURLsRoundTrip() {
    let file = AgentFileReference(path: "/tmp/a clip?.mp4", line: 3)
    #expect(AgentFileReference(linkURL: file.linkURL) == file)
    #expect(AgentFileReference(linkURL: URL(string: "https://example.com")!) == nil)
  }

  @Test func readRequestScopesToTheLocation() throws {
    let server = OpenCodeServer(url: "https://box.ts.net:4096", username: "opencode", password: "pw")
    let target = AgentFileReference.Target(location: "/tmp/x y", relativePath: "my clip.mp4", absolutePath: "/tmp/x y/my clip.mp4")
    let request = try #require(server.fileReadRequest(target))
    #expect(request.url?.absoluteString == "https://box.ts.net:4096/api/fs/read/my%20clip.mp4?location%5Bdirectory%5D=/tmp/x%20y")
    #expect(request.value(forHTTPHeaderField: "Authorization") == server.basicAuthorization)
  }
}

struct AgentFileMarkdownTests {
  @Test func pathsInCodeAndLocalLinksBecomeFileLinks() throws {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "See `OpenCode/SessionView.swift:12`, [the spec](docs/spec.pdf), and [the site](https://opencode.ai).")
    guard case let .paragraph(text) = blocks.first?.kind else { Issue.record("Expected a paragraph"); return }
    let urls = text.runs.compactMap(\.link)
    #expect(urls.count == 3)
    #expect(AgentFileReference(linkURL: urls[0]) == AgentFileReference(path: "OpenCode/SessionView.swift", line: 12))
    #expect(AgentFileReference(linkURL: urls[1])?.path == "docs/spec.pdf")
    #expect(urls[2].absoluteString == "https://opencode.ai")
  }

  @Test func mediaAndDocumentsGetOneCardRowAfterTheirFirstMention() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    The recording is `out/demo.mp4` and the code is `src/app.ts`.

    - Spec: [spec](docs/spec.pdf)
    - Again: `out/demo.mp4`

    ```sh
    ls out/demo.mp4
    ```
    """)
    let cards = blocks.compactMap { block -> [String]? in
      if case let .files(files) = block.kind { return files.map(\.path) }
      return nil
    }
    #expect(cards == [["out/demo.mp4"], ["docs/spec.pdf"]])
    #expect(blocks.map(\.id) == Array(blocks.indices), "Ids stay sequential after inserting cards")
  }

  @Test func markdownImagesOfMediaBecomeCards() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "![demo](recordings/demo.mov)\n\n![shot](shot.png)")
    guard case let .files(files) = blocks.first?.kind else { Issue.record("Expected a card"); return }
    #expect(files.map(\.path) == ["recordings/demo.mov"])
    guard case .image = blocks.last?.kind else { Issue.record("Expected an image"); return }
  }

  @Test func aFileMentionedTwiceGetsOneCard() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "Rendered `out/demo.mp4`.\n\n![demo](out/demo.mp4)\n\n![code](src/app.ts)")
    let cards = blocks.compactMap { block -> [String]? in
      if case let .files(files) = block.kind { return files.map(\.path) }
      return nil
    }
    #expect(cards == [["out/demo.mp4"]])
  }

  @Test func cardsSurviveTheTranscriptSnapshot() throws {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "Rendered `out/demo.mp4`.")
    let decoded = try JSONDecoder().decode([OpenCodeMarkdownBlock].self, from: JSONEncoder().encode(blocks))
    #expect(decoded.map(\.kind) == blocks.map(\.kind))
  }

  @Test func toolRowsOfferViewableFiles() {
    func call(_ name: String, _ input: [String: OpenCodeJSONValue]) -> OpenCodeToolCall {
      .test(callID: "c", name: name, input: .object(input))
    }
    #expect(call("write", ["path": .string("/repo/a.swift")]).fileReference?.path == "/repo/a.swift")
    #expect(call("read", ["filePath": .string("docs/spec.pdf")]).fileReference?.kind == .pdf)
    #expect(call("list", ["path": .string("/repo/src")]).fileReference == nil)
    #expect(call("glob", ["path": .string("src/*.ts")]).fileReference == nil)
    #expect(call("shell", ["path": .string("a.swift"), "command": .string("ls")]).fileReference == nil)
  }
}

@Suite(.serialized)
struct AgentFileLoadingTests {
  private func response(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
    HTTPURLResponse(url: URL(string: "https://box/api/fs/read/a.mp4")!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
  }

  @Test func probeReadsRangeSupportAndSize() {
    let ranged = AgentFileProbe(response: response(206, ["Content-Range": "bytes 0-1/48213", "Content-Type": "video/mp4", "ETag": "W/\"1\""]))
    #expect(ranged == AgentFileProbe(size: 48213, mime: "video/mp4", supportsRanges: true, entityTag: "W/\"1\""))
    let whole = AgentFileProbe(response: response(200, ["Content-Length": "900", "Content-Type": "application/pdf"]))
    #expect(whole.size == 900 && !whole.supportsRanges)
    #expect(AgentFileProbe(response: response(416, ["Content-Range": "bytes */0"])).size == 0)
    #expect(AgentFileProbe.totalLength(contentRange: "bytes 0-1/*") == nil)
  }

  @Test func streamingAsksForExactlyTheBytesAVFoundationWants() {
    #expect(StreamingFileLoader.rangeHeader(offset: 0, length: 2, toEnd: false) == "bytes=0-1")
    #expect(StreamingFileLoader.rangeHeader(offset: 1000, length: 500, toEnd: false) == "bytes=1000-1499")
    #expect(StreamingFileLoader.rangeHeader(offset: 1000, length: 500, toEnd: true) == "bytes=1000-")
  }

  @Test func errorsReadAsUserFacingCopy() {
    #expect(AgentFileError.from(status: 404) == .notFound)
    #expect(AgentFileError.from(status: 206) == nil)
    #expect(AgentFileError.notFound.title == "File Not Found")
    #expect(AgentFileError.server(500).title == "Couldn’t Open File")
  }

  @Test func textDocumentsSplitLinesAndClampTheFocus() {
    let document = AgentTextDocument(source: "let a = 1\nlet b = 2\n", fileName: "a.swift", focusLine: 2)
    #expect(document.lines.map { String($0.characters) } == ["let a = 1", "let b = 2"])
    #expect(document.focusLine == 2)
    #expect(AgentTextDocument(source: "x", fileName: "a.txt", focusLine: 9).focusLine == nil)
  }

  @Test func jsonFormattingAndLineFoldingKeepParagraphsBoundedAndUTF8Safe() {
    let raw = #"{"items":[{"id":"a:1,b:2","empty":{},"list":[],"escaped":"quote \" { } [ ] , : end"}],"ok":true}"#
    let formatted = AgentTextDocument.formatJSON(raw)
    #expect(formatted.contains("\"id\": \"a:1,b:2\""))
    #expect(formatted.contains("\"empty\": {}"))
    #expect(formatted.contains("\"list\": []"))
    #expect(formatted.contains(#""escaped": "quote \" { } [ ] , : end""#))

    // Multi-byte UTF-8 scalars (4-byte emoji) never split mid-scalar when folded.
    let emojiLine = String(repeating: "🦊", count: 1_500) // 6,000 UTF-8 bytes on one line
    let folded = AgentTextDocument.foldLongLines(emojiLine, maxLineBytes: 4_096)
    let scan = PastedTextSummary.scan(folded.utf8)
    #expect(scan.lineCount == 2)
    #expect(scan.longestLineBytes <= 4_096)
    #expect(folded.replacingOccurrences(of: "\n", with: "") == emojiLine)

    // Escapes at `maxLineBytes - 1` or right after a multi-byte scalar at the boundary
    // still fold subsequent runs and finish within budget.
    let limit = 100
    // After `{\n  "k": "` (8 bytes on the line), 91 bytes brings lineBytes to 99 (limit - 1) before `\"`,
    // and 89 bytes + 4-byte 🦊 brings lineBytes to 101 (> limit) before `\"`.
    let boundaryPrefix = String(repeating: "a", count: 91) + #"\""# + String(repeating: "b", count: 95) + "🦊" + #"\""#
    let boundaryChunk = String(repeating: "c", count: 99) + #"\n"#
    let escapedJSON = #"{"k":""# + boundaryPrefix + String(repeating: boundaryChunk, count: 5_000) + #""}"#
    let clock = ContinuousClock()
    var formattedEscaped = ""
    let formatElapsed = clock.measure {
      formattedEscaped = AgentTextDocument.formatJSON(escapedJSON, maxLineBytes: limit)
    }
    let escapedScan = PastedTextSummary.scan(formattedEscaped.utf8)
    #expect(escapedScan.longestLineBytes <= limit + 2, "Longest line was \(escapedScan.longestLineBytes) bytes")
    #expect(escapedScan.lineCount > 5_000)
    #expect(formatElapsed < .milliseconds(50), "Boundary-escape JSON format took \(formatElapsed)")
  }

  @Test func singleLine200KBJSONAndLongLinesStayWithinHighlightBudget() {
    let entries = (0..<2_000).map { i in
      #"{"id":"item_\#(i)","index":\#(i),"active":true,"score":\#(i).5,"message":"Payload entry number \#(i) with realistic text content"}"#
    }.joined(separator: ",")
    let singleLine200KB = "[" + entries + "]"
    #expect(singleLine200KB.utf8.count > 200_000)

    let clock = ContinuousClock()
    var highlighted = AttributedString()
    let highlightElapsed = clock.measure {
      highlighted = SyntaxHighlighter.highlight(singleLine200KB, language: "json")
    }
    #expect(highlightElapsed < .milliseconds(50), "200 KB single-line JSON highlight took \(highlightElapsed)")
    #expect(highlighted.runs.count == 1, "Lines over 1,000 bytes render plain without token runs")
    #expect(highlighted.runs.first?.foregroundColor == nil)

    var incremental: SyntaxHighlighter.Result!
    let incrementalElapsed = clock.measure {
      incremental = SyntaxHighlighter.highlightIncremental(singleLine200KB, language: "json", reusing: nil)
    }
    #expect(incrementalElapsed < .milliseconds(50), "200 KB single-line JSON incremental highlight took \(incrementalElapsed)")
    #expect(incremental.text.runs.count == 1)

    // A long line between short lines renders plain while short neighbors still highlight
    // and incremental highlighting advances safePrefixUTF8Count past the long line.
    let longLine = #"let blob = ""# + String(repeating: "abcdefghij", count: 150) + #"""#
    let mixed = "let before = 1\n" + longLine + "\nlet after = 2\n"
    let firstPass = SyntaxHighlighter.highlightIncremental("let before = 1\n" + longLine + "\n", language: "swift", reusing: nil)
    #expect(firstPass.safePrefixUTF8Count == ("let before = 1\n" + longLine + "\n").utf8.count)
    let secondPass = SyntaxHighlighter.highlightIncremental(
      mixed,
      language: "swift",
      reusing: (source: "let before = 1\n" + longLine + "\n", safePrefixUTF8Count: firstPass.safePrefixUTF8Count, safePrefixText: firstPass.safePrefixText)
    )
    let colored = secondPass.text.runs.compactMap { run -> String? in
      run.foregroundColor == nil ? nil : String(secondPass.text.characters[run.range])
    }
    #expect(colored == ["let", "1", "let", "2"], "Short lines highlight while the >1,000-byte line between them stays plain")

    // A streaming code block crossing the 128 KB budget still advances safePrefixUTF8Count
    // to the last complete line before the cap.
    let line = "let counter = 12345\n" // 20 UTF-8 bytes
    let beforeCap = String(repeating: line, count: 6_500) // 130,000 bytes (< 131,072)
    let afterCap = beforeCap + String(repeating: line, count: 100) // 132,000 bytes (> 131,072)
    let preCapResult = SyntaxHighlighter.highlightIncremental(beforeCap, language: "swift", reusing: nil)
    #expect(preCapResult.safePrefixUTF8Count == beforeCap.utf8.count)
    let postCapResult = SyntaxHighlighter.highlightIncremental(
      afterCap,
      language: "swift",
      reusing: (source: beforeCap, safePrefixUTF8Count: preCapResult.safePrefixUTF8Count, safePrefixText: preCapResult.safePrefixText)
    )
    #expect(postCapResult.safePrefixUTF8Count > preCapResult.safePrefixUTF8Count, "Crossing 128 KB still advances safePrefixUTF8Count to the boundary line")
    #expect(postCapResult.safePrefixUTF8Count <= SyntaxHighlighter.maxHighlightedUTF8Bytes)
  }

  @MainActor
  @Test func largeFilesFormatAndHighlightOffMainActorAndRenderWithinBudget() async throws {
    let tempDir = FileManager.default.temporaryDirectory.appending(path: "large-file-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let clock = ContinuousClock()
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    let window = scene.map { UIWindow(windowScene: $0) }
    window?.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    window?.makeKeyAndVisible()
    defer {
      window?.rootViewController = nil
      window?.isHidden = true
    }

    func verifyCase(
      minBytes: Int,
      name: String,
      focusLine: Int? = nil,
      wrapsLines: Bool,
      buildBudget: Duration,
      makeText: () -> String,
      check: (AgentTextDocument) -> Void = { _ in }
    ) async throws {
      let url = tempDir.appending(path: name)
      try autoreleasepool {
        let text = makeText()
        #expect(text.utf8.count > minBytes)
        try Data(text.utf8).write(to: url)
      }
      defer { try? FileManager.default.removeItem(at: url) }

      let beforeMemKB = LabMarks.physicalFootprintKB()
      var loaded: ViewerFile.Content?
      let buildElapsed = await clock.measure {
        loaded = await ViewerFile.loadTextContent(at: url, fileName: name, focusLine: focusLine, isMarkdown: false)
      }
      guard case let .text(document) = loaded else {
        Issue.record("Expected .text document for \(name)")
        return
      }
      let buildDeltaMB = Double(Int64(LabMarks.physicalFootprintKB()) - Int64(beforeMemKB)) / 1024.0
      #expect(document.usesLazyTextView)
      #expect(buildElapsed < buildBudget, "\(name) build took \(buildElapsed)")
      #expect(buildDeltaMB < 48, "\(name) build memory delta was \(buildDeltaMB) MB")
      check(document)

      var paintElapsed: Duration = .zero
      var toggleElapsed: Duration = .zero
      if let window {
        let renderer = UIGraphicsImageRenderer(size: window.bounds.size)
        autoreleasepool {
          var host: UIHostingController<AgentCodeView>!
          paintElapsed = clock.measure {
            host = UIHostingController(rootView: AgentCodeView(document: document, wrapsLines: wrapsLines))
            window.rootViewController = host
            window.layoutIfNeeded()
            _ = renderer.image { _ in
              window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
          }
          toggleElapsed = clock.measure {
            host.rootView = AgentCodeView(document: document, wrapsLines: !wrapsLines)
            window.layoutIfNeeded()
            _ = renderer.image { _ in
              window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
          }
          window.rootViewController = nil
          window.layoutIfNeeded()
        }
        #expect(paintElapsed < .milliseconds(250), "\(name) first paint took \(paintElapsed)")
        #expect(toggleElapsed < .milliseconds(250), "\(name) wrap toggle took \(toggleElapsed)")
      }

      let afterPaintDeltaMB = Double(Int64(LabMarks.physicalFootprintKB()) - Int64(beforeMemKB)) / 1024.0
      #expect(afterPaintDeltaMB < 96, "\(name) peak render memory delta was \(afterPaintDeltaMB) MB")
      loaded = nil
    }

    try await verifyCase(
      minBytes: 5_000_000,
      name: "pretty-5mb.json",
      focusLine: 100_000,
      wrapsLines: false,
      buildBudget: .milliseconds(500),
      makeText: {
        let prettyEntries = (0..<4_000).map { i in
          """
            {
              "id": "item_\(i)",
              "index": \(i),
              "active": \(i % 2 == 0 ? "true" : "false"),
              "score": \(i * 17).42,
              "message": "Payload entry number \(i) with realistic text content for the viewer"
            }
          """
        }.joined(separator: ",\n")
        return "[\n" + String(repeating: prettyEntries + ",\n", count: 6) + prettyEntries + "\n]\n"
      },
      check: { doc in
        #expect(doc.focusLine == 100_000)
        #expect(doc.focusUTF16Range != nil)
      }
    )
    try await verifyCase(
      minBytes: 4_800_000,
      name: "minified-5mb.json",
      wrapsLines: true,
      buildBudget: .milliseconds(500),
      makeText: {
        let minifiedEntries = (0..<6_500).map { i in
          #"{"id":"item_\#(i)","index":\#(i),"active":true,"score":\#(i).5,"message":"Payload entry number \#(i) with realistic text content"}"#
        }.joined(separator: ",")
        return "[" + String(repeating: minifiedEntries + ",", count: 5) + minifiedEntries + "]"
      },
      check: { doc in
        #expect(doc.lineCount > 200_000, "Minified 5 MB JSON is formatted into indented lines")
      }
    )
    try await verifyCase(
      minBytes: 5_000_000,
      name: "server-5mb.log",
      wrapsLines: true,
      buildBudget: .milliseconds(500),
      makeText: {
        let logChunk = (0..<50).map { i in
          "2026-10-18T12:00:\(String(format: "%02d", i))Z INFO worker[\(i)] " + String(repeating: "frame=\(i) ", count: 600)
        }.joined(separator: "\n")
        return String(repeating: logChunk + "\n", count: 22)
      },
      check: { doc in
        #expect(PastedTextSummary.scan(doc.text.utf8).longestLineBytes <= AgentTextDocument.maxParagraphBytes)
      }
    )
    try await verifyCase(
      minBytes: 5_000_000,
      name: "changes-5mb.diff",
      wrapsLines: false,
      buildBudget: .milliseconds(500),
      makeText: {
        let diffHunk = """
        diff --git a/OpenCode/SessionView.swift b/OpenCode/SessionView.swift
        index 1234567..89abcdef 100644
        --- a/OpenCode/SessionView.swift
        +++ b/OpenCode/SessionView.swift
        @@ -10,6 +10,8 @@ struct SessionView: View {
           let title: String
        +  let subtitle: String = "Added line in diff hunk"
        +  let count: Int = 42
           var body: some View { Text(title) }
        }
        """
        return String(repeating: diffHunk + "\n", count: 16_000)
      }
    )
  }

  @Test func cacheKeysSeparateServersAndPaths() {
    let a = OpenCodeServer(url: "https://a:4096", username: "opencode", password: "")
    let b = OpenCodeServer(url: "https://b:4096", username: "opencode", password: "")
    let first = AgentFileLoader.cacheURL(server: a, absolutePath: "/tmp/x.mp4", name: "x.mp4")
    #expect(first.lastPathComponent == "x.mp4")
    #expect(first != AgentFileLoader.cacheURL(server: b, absolutePath: "/tmp/x.mp4", name: "x.mp4"))
    #expect(first != AgentFileLoader.cacheURL(server: a, absolutePath: "/var/x.mp4", name: "x.mp4"))
  }

  @Test func probeAndDownloadAttachCustomServerHeadersAndRecordContact() async throws {
    let server = OpenCodeServer(
      url: "http://100.101.102.103:4096",
      username: "opencode",
      password: "pw",
      headers: [
        .init(name: "CF-Access-Client-Id", value: "id-123"),
        .init(name: "CF-Access-Client-Secret", value: "sec-456"),
      ]
    )
    let rawRequest = URLRequest(url: URL(string: "http://100.101.102.103:4096/api/fs/read/demo.txt?location%5Bdirectory%5D=/tmp")!)
    let contact = ServerContact()
    let probe = try await AgentFileLoader.probe(rawRequest, server: server, contact: contact) { request in
      #expect(request.value(forHTTPHeaderField: "Range") == "bytes=0-1")
      #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "id-123")
      #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Secret") == "sec-456")
      #expect(request.value(forHTTPHeaderField: "Authorization") == server.basicAuthorization)
      #expect(NetworkRetry.policy == .once)
      let http = HTTPURLResponse(
        url: request.url!,
        statusCode: 206,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Range": "bytes 0-1/12", "Content-Type": "text/plain"]
      )!
      return (http, {})
    }
    #expect(probe == AgentFileProbe(size: 12, mime: "text/plain", supportsRanges: true))
    #expect(contact.hasAnsweredHTTPOrigin(rawRequest.url!))

    let destination = FileManager.default.temporaryDirectory
      .appending(path: "agent-file-test-\(UUID().uuidString)")
      .appending(path: "demo.txt")
    defer { try? FileManager.default.removeItem(at: destination.deletingLastPathComponent()) }
    let downloadContact = ServerContact()
    let downloaded = try await AgentFileLoader.download(
      rawRequest,
      to: destination,
      server: server,
      contact: downloadContact,
      transfer: { request, progress in
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "id-123")
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Secret") == "sec-456")
        #expect(request.value(forHTTPHeaderField: "Authorization") == server.basicAuthorization)
        #expect(NetworkRetry.policy == .once)
        progress(12, 12)
        let temp = FileManager.default.temporaryDirectory.appending(path: "agent-file-tmp-\(UUID().uuidString)")
        try Data("hello world\n".utf8).write(to: temp)
        let http = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (temp, http)
      },
      progress: { _, _ in }
    )
    #expect(downloaded == destination)
    #expect(AgentFileLoader.readText(at: downloaded) == "hello world\n")
    #expect(downloadContact.hasAnsweredHTTPOrigin(rawRequest.url!))
  }

  @Test func foreignOriginRequestsExcludeServerAuthAndCustomHeaders() async throws {
    let server = OpenCodeServer(
      url: "http://100.101.102.103:4096",
      username: "opencode",
      password: "pw",
      alternateURLs: [
        "https://box.tail1234.ts.net",
        "http://[fe80::1%25en0]:4096",
      ],
      headers: [
        .init(name: "CF-Access-Client-Id", value: "id-123"),
        .init(name: "CF-Access-Client-Secret", value: "sec-456"),
      ]
    )
    let alternateRequest = AgentFileLoader.authorizedRequest(
      URLRequest(url: URL(string: "https://box.tail1234.ts.net:443/api/fs/read/demo.txt")!),
      server: server
    )
    #expect(alternateRequest.value(forHTTPHeaderField: "Authorization") == server.basicAuthorization)
    #expect(alternateRequest.value(forHTTPHeaderField: "CF-Access-Client-Id") == "id-123")

    let matchingZoneRequest = AgentFileLoader.authorizedRequest(
      URLRequest(url: URL(string: "http://[fe80::1%25en0]:4096/api/fs/read/demo.txt")!),
      server: server
    )
    #expect(matchingZoneRequest.value(forHTTPHeaderField: "Authorization") == server.basicAuthorization)
    #expect(matchingZoneRequest.value(forHTTPHeaderField: "CF-Access-Client-Id") == "id-123")

    for foreign in [
      "https://cdn.example.com/demo.txt",
      "http://100.101.102.103:8080/api/fs/read/demo.txt",
      "https://100.101.102.103:4096/api/fs/read/demo.txt",
      "http://[fe80::1%25en1]:4096/api/fs/read/demo.txt",
      "http://[fe80::1]:4096/api/fs/read/demo.txt",
    ] {
      let url = URL(string: foreign)!
      let contact = ServerContact()
      _ = try await AgentFileLoader.probe(URLRequest(url: url), server: server, contact: contact) { request in
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil, "leaked Authorization to \(foreign)")
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == nil, "leaked custom header to \(foreign)")
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Secret") == nil, "leaked custom header to \(foreign)")
        let http = HTTPURLResponse(
          url: url,
          statusCode: 206,
          httpVersion: "HTTP/1.1",
          headerFields: ["Content-Range": "bytes 0-1/12", "Content-Type": "text/plain"]
        )!
        return (http, {})
      }
      #expect(!contact.hasAnsweredHTTPOrigin(url))
    }
  }
}

struct ToolSummaryTests {
  private func tool(_ name: String, _ status: OpenCodeToolCall.Status = .completed) -> OpenCodeTranscriptItem {
    .tool(id: UUID().uuidString, call: .test(callID: "c", name: name, status: status, input: .object([:])))
  }

  /// Kit's phone: nine reads, two shells, seven image edits and more, one
  /// of which failed, count the tools and mark the failure.
  @Test func longFailedMixCountsToolsAndFailures() {
    let tools = Array(repeating: tool("read"), count: 9) + [tool("shell"), tool("shell")]
      + Array(repeating: tool("opencode_image_edit"), count: 6) + [tool("opencode_image_edit", .error), tool("grep")]
    let header = InlineToolGroupHeader(tools)
    #expect(header.title == "Used 19 tools")
    #expect(header.failed == 1)
    #expect(header.cue == nil)
    #expect(TranscriptEntryView.toolGroupFailedNotices(tools) == nil)
    #expect(OpenCodeToolCall.displayName(for: "opencode_image_generate") == "Image generate")
    #expect(OpenCodeToolCall.displayName(for: "slack_send") == "Slack send", "Other MCP servers keep their name")
  }

  /// Kit, build 204: "Used 7 Patch, 7 Read, 11 Shell · Failed" while the
  /// agent carried on. Like the TUI's grouped rows, no tool call's failure
  /// reaches the collapsed row, recovered or not, final or not.
  @Test func toolCallFailuresNeverCueTheCollapsedRow() {
    #expect(TranscriptEntryView.toolGroupFailedNotices([tool("read", .error), tool("read")]) == nil)
    #expect(TranscriptEntryView.toolGroupFailedNotices([tool("read"), tool("patch", .error)]) == nil, "The final patch failed")
    #expect(TranscriptEntryView.toolGroupFailedNotices([tool("shell", .error), tool("shell"), tool("subagent", .error)]) == nil)
  }

  /// A failed background shell or subagent notice keeps a quiet cue naming
  /// what failed, as the TUI and desktop keep a failed completion in view.
  @Test func failedNoticesKeepAQuietCue() {
    let shell = OpenCodeTranscriptItem.notice(id: "n1", text: "Shell failed · swift test", isError: true)
    let agent = OpenCodeTranscriptItem.notice(id: "n2", text: "Subagent failed · Review", isError: true)
    let finished = OpenCodeTranscriptItem.notice(id: "n3", text: "Shell finished · git status")
    let again = OpenCodeTranscriptItem.notice(id: "n4", text: "Shell failed · swift build", isError: true)
    #expect(TranscriptEntryView.toolGroupFailedNotices([tool("read", .error), finished]) == nil)
    #expect(TranscriptEntryView.toolGroupFailedNotices([tool("read"), shell]) == "Shell failed")
    #expect(TranscriptEntryView.toolGroupFailedNotices([shell, tool("shell"), agent, again]) == "Shell failed, Subagent failed")
  }

  /// The collapsed row as it reads: label, then any quiet cue.
  private func label(_ tools: [OpenCodeTranscriptItem]) -> String {
    let (text, cue) = TranscriptEntryView.toolGroupLabel(tools)
    return cue.map { "\(text) · \($0)" } ?? text
  }

  /// Kit: "If there's just one of them, it should say what it was." A lone
  /// notice's collapsed row is its own status, without the description.
  @Test(arguments: [
    ("Shell finished · git status", false, "Shell finished"),
    ("Explore finished · Find the header", false, "Explore finished"),
    ("Subagent interrupted · Review", false, "Subagent interrupted"),
    ("Shell failed · swift test", true, "Shell failed"),
    ("Session update · Rebased", false, "Session update"),
  ])
  func aLoneNoticeSaysWhatItWas(text: String, isError: Bool, label: String) {
    let notice = OpenCodeTranscriptItem.notice(id: "n", text: text, isError: isError)
    let (shown, cue) = TranscriptEntryView.toolGroupLabel([notice])
    #expect(shown == label)
    #expect(cue == nil, "A failure is already in the label")
  }

  @Test func severalNoticesOfOneKindAreCounted() {
    let finished = TranscriptNoticeKind(source: .subagent, outcome: .finished)
    let subagents: [OpenCodeTranscriptItem] = [
      .notice(id: "s1", text: "Explore finished · Find the header", kind: finished),
      .notice(id: "s2", text: "General finished · Rename the test", kind: finished),
    ]
    #expect(label(subagents) == "2 subagents finished")
    let failed = (1...3).map {
      OpenCodeTranscriptItem.notice(id: "f\($0)", text: "Shell failed · Run \($0)", isError: true, kind: .init(source: .shell, outcome: .failed))
    }
    #expect(label(failed) == "3 shells failed")
  }

  @Test func mixedNoticesReadUpdatesAndKeepTheirFailureCue() {
    let finished = OpenCodeTranscriptItem.notice(id: "n1", text: "Shell finished · git status", kind: .init(source: .shell, outcome: .finished))
    let failed = OpenCodeTranscriptItem.notice(id: "n2", text: "Explore failed · Review", isError: true, kind: .init(source: .subagent, outcome: .failed))
    let other = OpenCodeTranscriptItem.notice(id: "n3", text: "Shell finished · swift build", kind: .init(source: .shell, outcome: .finished))
    #expect(label([finished, failed, other]) == "Updates · Explore failed")
    let updates = (1...2).map { OpenCodeTranscriptItem.notice(id: "u\($0)", text: "Session update · Rebased") }
    #expect(label(updates) == "Updates", "Only shells and subagents are counted")
  }

  @Test func groupsWithToolsKeepTheUsedWording() {
    let notice = OpenCodeTranscriptItem.notice(id: "n", text: "Shell failed · swift test", isError: true)
    #expect(label([tool("shell"), notice]) == "Used 1 tool · Shell failed")
    #expect(label([tool("read"), tool("read")]) == "Used 2 tools")
  }

  /// Like the TUI and desktop, a subagent's notice names its agent.
  @Test func noticeHeadingsNameTheSubagent() {
    let finished = TranscriptNoticeKind(source: .subagent, outcome: .finished)
    #expect(finished.heading(agent: "explore") == "Explore finished")
    #expect(finished.heading(agent: "code-reviewer") == "Code-Reviewer finished")
    #expect(finished.heading(agent: nil) == "Subagent finished")
    #expect(finished.heading(agent: " ") == "Subagent finished")
    #expect(TranscriptNoticeKind(source: .shell, outcome: .failed).heading(agent: "explore") == "Shell failed")
    #expect(TranscriptNoticeKind(source: .shell, outcome: .cancelled).count(1) == "1 shell interrupted")
    #expect(AgentDisplayName.of("my_agent v2") == "My_agent V2")
  }

  /// A turn that ends in an error keeps that error in view as its own row
  /// after the Used N row, whatever the tools did.
  @Test func aTurnThatEndedInErrorKeepsItsOwnRow() {
    let runError = OpenCodeTranscriptItem.info(id: "msg-error", text: "Provider error")
    let entries = TranscriptEntry.build(from: [tool("read", .error), tool("read"), runError])
    #expect(entries.count == 2)
    guard case let .toolGroup(_, tools) = entries[0], case .single(runError) = entries[1] else {
      Issue.record("Expected the group, then the error row: \(entries)")
      return
    }
    #expect(TranscriptEntryView.toolGroupFailedNotices(tools) == nil)
  }
}

/// A file opened again shows its copy from Caches at once and is rechecked
/// in the background (`ViewerFile.open`); only files that don't stream do.
@MainActor
struct AgentFileRevisitTests {
  private let server = OpenCodeServer(url: "https://fixture.invalid", username: "", password: "")

  private func withCachedCopy(_ path: String, _ body: (ViewerFile, URL) throws -> Void) throws {
    let file = ViewerFile(reference: AgentFileReference(path: path), directory: "/work/app")
    let url = AgentFileLoader.cacheURL(server: server, absolutePath: "/work/app/" + path, name: file.reference.name)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: url)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try body(file, url)
  }

  @Test func aDownloadedImageOrDocumentOpensFromItsCopy() throws {
    try withCachedCopy("docs/revisit-\(UUID().uuidString).png") { file, url in
      #expect(file.cachedCopy(server: server) == url)
    }
    try withCachedCopy("docs/revisit-\(UUID().uuidString).pdf") { file, url in
      #expect(file.cachedCopy(server: server) == url)
    }
  }

  @Test func streamedMediaAndMissingCopiesOpenAsBefore() throws {
    try withCachedCopy("recordings/revisit-\(UUID().uuidString).mp4") { file, _ in
      #expect(file.cachedCopy(server: server) == nil)
    }
    let never = ViewerFile(reference: AgentFileReference(path: "docs/never-\(UUID().uuidString).png"), directory: "/work/app")
    #expect(never.cachedCopy(server: server) == nil)
  }
}
