import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// A long paste becomes a Pasted Text card: an inline `text/plain` file the
/// model reads whole and every client gets back.
struct PastedTextThresholdTests {
  private func lines(_ count: Int) -> String {
    (1...count).map { "line \($0)" }.joined(separator: "\n")
  }

  @Test func pastesOverTwelveLinesOrAThousandCharactersBecomeCards() {
    #expect(!PastedText.isLong("A short note"))
    #expect(!PastedText.isLong(lines(12)))
    #expect(!PastedText.isLong(lines(12) + "\n"), "A trailing newline adds no line")
    #expect(PastedText.isLong(lines(13)))
    #expect(!PastedText.isLong(String(repeating: "a", count: 1_000)))
    #expect(PastedText.isLong(String(repeating: "a", count: 1_001)))
  }

  @Test func cardSummaryAndPreview() {
    let text = "\n\nFatal error: index out of range\n\tat UploadQueue.swift:42\n" + lines(40)
    #expect(PastedText.lineCount(text) == 44)
    #expect(PastedText.lineCount(lines(3) + "\n") == 3)
    #expect(PastedText.preview(text) == ["Fatal error: index out of range", "at UploadQueue.swift:42"])
    #expect(PastedTextSummary("one\ntwo").summary.hasPrefix("2 lines · "))
    #expect(PastedTextSummary(lines(3)).length == "3 lines")
    #expect(PastedTextSummary(String(repeating: "a", count: 2048)).length == "2 KB")
  }

  /// 5 MB on one line and 25,000 lines: deciding, previewing, and counting
  /// stay quick, and the preview never copies the long line.
  @Test func megabytePastesStayBounded() {
    let oneLine = "Fatal error: minified bundle " + String(repeating: "0123456789abcdef", count: 5 * 1024 * 1024 / 16)
    let manyLines = (0..<25_000).map { "\($0)  UploadQueue.drain(batch:) retrying upload" }.joined(separator: "\n")
    let clock = ContinuousClock()
    for text in [oneLine, manyLines] {
      // Bounded: a prefix of at most 1,000 characters or 4 KB, however long.
      let decided = clock.measure { #expect(PastedText.isLong(text)) }
      let previewed = clock.measure { #expect(PastedText.preview(text).allSatisfy { $0.count <= 200 }) }
      #expect(decided < .milliseconds(50))
      #expect(previewed < .milliseconds(50))
    }
    #expect(PastedText.preview(oneLine) == ["Fatal error: minified bundle " + String(repeating: "0123456789abcdef", count: 11).prefix(171)])
    #expect(PastedText.preview(manyLines) == ["0  UploadQueue.drain(batch:) retrying upload", "1  UploadQueue.drain(batch:) retrying upload"])

    let long = PastedTextSummary(oneLine)
    #expect(long.lineCount == 1)
    #expect(long.byteCount == oneLine.utf8.count)
    #expect(long.longestLineBytes == oneLine.utf8.count)
    #expect(long.opensAsPlainText, "Past 2 MB, and one line too long for a row")
    let many = PastedTextSummary(manyLines)
    #expect(many.lineCount == 25_000)
    #expect(!many.opensAsPlainText, "About 1 MB of short lines opens numbered")
  }

  @Test func plainDocumentSplitsLinesWithoutHighlighting() {
    let document = AgentTextDocument(plainText: "one\ntwo\n\nfour\n")
    #expect(document.lines.map { String($0.characters) } == ["one", "two", "", "four"])
    #expect(AgentTextDocument(plainText: "").lines.count == 1)
  }

  @Test func attachmentIsAPlainTextFileNamedPastedText() {
    let attachment = PastedText.attachment("a\r\nb\rc")
    #expect(attachment.mime == "text/plain")
    #expect(attachment.name == "Pasted Text")
    #expect(attachment.pastedText == "a\nb\nc", "Line endings normalised like desktop's")
    #expect(attachment.data == Data("a\nb\nc".utf8))
    #expect(attachment.pasted == PastedTextSummary("a\nb\nc"))
    #expect(attachment.dataURL.hasPrefix("data:text/plain;base64,"))
    #expect(OpenCodeOutgoingAttachment(data: Data("%PDF".utf8), mime: "application/pdf", name: "Spec.pdf").pastedText == nil)
  }
}

/// A big paste's summary is computed once, when it's pasted: the card in the
/// composer, its rows once sent, and every re-render read it.
@MainActor
struct PastedTextOnceTests {
#if DEBUG
  @Test func theSummaryIsComputedOnceForTheCardAndItsRows() throws {
    let text = (0..<25_000).map { "\($0)  retrying upload" }.joined(separator: "\n")
    let tally = PastedTextSummary.Tally()
    try PastedTextSummary.$tally.withValue(tally) {
      let attachment = PastedText.attachment(text)
      #expect(tally.count == 1, "Computed once, when pasted")

      let summary = try #require(attachment.pasted)
      let card = UIHostingController(rootView: PastedTextCard(text: text, summary: summary, id: "card"))
      for width in [220, 240, 260, 280, 300] as [CGFloat] {
        _ = card.sizeThatFits(in: CGSize(width: width, height: 400))
      }
      let rows = SessionFeature.inlineFiles(messageID: "msg_1", attachments: [attachment])
      #expect(rows.first?.pasted == summary)
      #expect(tally.count == 1, "Rendering and sending compute nothing")
    }
  }
#endif

  @Test func aMessageTakesPasteAttachmentsUntilRequestDockBMakesTheComposerAnAnswer() {
    let state = SessionFeature.State(
      server: OpenCodeServer(url: "http://localhost:4096", username: "", password: ""),
      session: OpenCodeSession(id: "ses_1", title: "Paste", projectID: "p", directory: "/project", updatedAt: .now),
      cachedItems: []
    )
    #expect(!state.isAnsweringRequest)
    #expect(state.takesPasteAttachments)
    var answering = state
    answering.beginAnswering()
    #expect(!answering.takesPasteAttachments, "A paste never becomes part of an answer")
  }
}

/// Send → server echo → card: what the app posts is what V2 stores, and what
/// it reads back (history or inbox) renders as the same card.
@MainActor
struct PastedTextRoundTripTests {
  private let log = (1...30).map { "2026-10-09 12:00:\(String(format: "%02d", $0)) worker[\($0)] retrying upload" }.joined(separator: "\n")

  @Test func promptCarriesThePasteAsAnInlineTextFile() async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: "{}") }
    defer { fixture.close() }
    let paste = PastedText.attachment(log)

    try await OpenCodeClient.liveValue.sendPrompt(fixture.server, "ses_1", "Why does this loop?", [paste], [], "msg_1", .steer)

    let request = try #require(fixture.requests.first)
    #expect(try request.json() == [
      "id": "msg_1",
      "text": "Why does this loop?",
      "files": [["uri": "data:text/plain;base64," + Data(log.utf8).base64EncodedString(), "name": "Pasted Text"]],
      "delivery": "steer",
    ] as NSDictionary)
  }

  @Test func theStoredMessageComesBackAsACard() throws {
    // As V2 stores it: `materializeAttachment` keeps the bytes inline and
    // detects `text/plain`.
    let data = Data(log.utf8).base64EncodedString()
    let items = try OpenCodeClient.decodeTranscript(Data("""
    {"data":[{"id":"msg_1","type":"user","text":"Why does this loop?",
      "files":[{"data":"\(data)","mime":"text/plain","source":{"type":"inline"},"name":"Pasted Text"}]}]}
    """.utf8))
    #expect(items == [
      .userFiles(id: "msg_1-files", files: [
        OpenCodeTranscriptFile(id: "msg_1-file-inline-0", name: "Pasted Text", mime: "text/plain", text: log),
      ]),
      .userText(id: "msg_1", text: "Why does this loop?"),
    ])
    let message = try #require(TranscriptEntry.build(from: items).first.flatMap(TranscriptUserMessage.init(entry:)))
    #expect(message.files.map(\.text) == [log])
    #expect(message.displayText == "Why does this loop?")
  }

  @Test func theComposersRowsMatchTheEcho() {
    let paste = PastedText.attachment(log)
    let image = OpenCodeOutgoingAttachment(data: Data([0x89, 0x50]), mime: "image/png")
    // Indices count images too, as the server's files do, so the card keeps its ID.
    #expect(SessionFeature.inlineFiles(messageID: "msg_1", attachments: [image, paste]) == [
      OpenCodeTranscriptFile(id: "msg_1-file-inline-1", name: "Pasted Text", mime: "text/plain", text: log),
    ])
  }

  @Test func theInboxListsAPendingPasteAsACard() async throws {
    let data = Data(log.utf8).base64EncodedString()
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/session/ses_1/inbox":
        .json(status: 200, body: """
        {"data":[{"id":"msg_1","type":"user","delivery":"steer","payload":{"text":"",
          "files":[{"data":"\(data)","mime":"text/plain","source":{"type":"inline"},"name":"Pasted Text"}]}}]}
        """)
      default: .status(404)
      }
    }
    defer { fixture.close() }

    let inputs = try await OpenCodeClient.liveValue.pendingInputs(fixture.server, "ses_1")
    #expect(inputs.first?.inlineFiles == [
      OpenCodeTranscriptFile(id: "msg_1-file-inline-0", name: "Pasted Text", mime: "text/plain", text: log),
    ])
    let message = try #require(inputs.first.map { TranscriptUserMessage(queued: OpenCodeQueuedInput(input: $0)) } ?? nil)
    #expect(message.files.map(\.text) == [log])
  }
}

@MainActor
struct PastedTextOutboxTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_1", title: "Paste", projectID: "p", directory: "/project", updatedAt: .now)
  private let log = (1...20).map { "frame \($0)" }.joined(separator: "\n")

  private func store(_ state: SessionFeature.State, sent: LockIsolated<[[OpenCodeOutgoingAttachment]]>) -> TestStoreOf<SessionFeature> {
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, attachments, _, _, _ in sent.withValue { $0.append(attachments) } }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Missing", statusCode: 404) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  @Test func anIdleSendShowsTheCardAndPostsTheWholeText() async {
    let sent = LockIsolated<[[OpenCodeOutgoingAttachment]]>([])
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.draft = "Why?"
    let store = store(state, sent: sent)

    await store.send(.attachmentAdded(PastedText.attachment(log)))
    await store.send(.sendTapped)

    let id = store.state.items.last?.id ?? ""
    #expect(id.hasPrefix("msg_"))
    #expect(store.state.items == [
      .userFiles(id: "\(id)-files", files: [OpenCodeTranscriptFile(id: "\(id)-file-inline-0", name: "Pasted Text", mime: "text/plain", text: log)]),
      .userText(id: id, text: "Why?"),
    ])
    #expect(store.state.pendingAttachments.isEmpty)
    await store.receive(\.promptAdmitted, timeout: .seconds(2))
    #expect(sent.value.map { $0.map(\.pastedText) } == [[log]])
  }

  @Test func aSteeringSendKeepsItsCardWhilePending() async {
    let sent = LockIsolated<[[OpenCodeOutgoingAttachment]]>([])
    var state = SessionFeature.State(server: server, session: session, cachedItems: [.userText(id: "msg_earlier", text: "Earlier")])
    state.isExternallyActive = true
    let store = store(state, sent: sent)

    await store.send(.attachmentAdded(PastedText.attachment(log)))
    await store.send(.sendTapped)

    let pending = store.state.queuedInputRows.first.flatMap(TranscriptUserMessage.init(queued:))
    #expect(pending?.files.map(\.text) == [log])
    #expect(pending?.pending == .steer)
  }
}

/// Past 12 lines a user bubble shows 8 and Show More; open, all of it.
@MainActor
struct UserBubbleFoldTests {
  private func height(_ text: String, expanded: Bool = false) -> CGFloat {
    let view = TranscriptUserMessageView(
      message: TranscriptUserMessage(id: "msg_1", text: text, images: [], files: [], pending: nil),
      fold: UserBubbleFold.State(isExpanded: expanded)
    )
    .environment(\.dynamicTypeSize, .large)
    return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 402, height: CGFloat.greatestFiniteMagnitude)).height
  }

  private func lines(_ count: Int) -> String {
    (1...count).map { "Line \($0)" }.joined(separator: "\n")
  }

  @Test func foldsPastTwelveLines() {
    let metrics = UserBubbleFold.Metrics(dynamicTypeSize: .large)
    #expect(!UserBubbleFold.folds(height: metrics.height(lines: 12), metrics: metrics))
    #expect(UserBubbleFold.folds(height: metrics.height(lines: 13), metrics: metrics))
    #expect(metrics.folded < metrics.height(lines: 9))
    #expect(metrics.folded > metrics.height(lines: 8))
  }

  @Test func aLongBubbleFoldsAndOpensInPlace() {
    let twelve = height(lines(12))
    let folded = height(lines(30))
    let open = height(lines(30), expanded: true)
    #expect(height(lines(3)) < twelve)
    #expect(folded < twelve, "Folded: 8 lines and Show More, shorter than 12 lines")
    #expect(folded > height(lines(8)))
    #expect(open > twelve * 2, "Open: all 30 lines")
    #expect(height(lines(12), expanded: true) == twelve, "Twelve lines never fold")
  }

  @Test func copyingASentUserMessageCopiesItsFullText() async throws {
    let foldedText = lines(30)
    let entries = TranscriptEntry.build(from: [
      .userText(id: "msg_1", text: "Check the upload retry schedule."),
      .userFiles(id: "msg_2-files", files: [
        OpenCodeTranscriptFile(id: "msg_2-file-0", name: "Pasted Text", mime: "text/plain", text: "stack trace"),
      ]),
      .userText(id: "msg_2", text: foldedText),
    ])
    let messages = entries.compactMap(TranscriptUserMessage.init(entry:))
    #expect(messages.map(\.displayText) == ["Check the upload retry schedule.", foldedText])
    #expect(messages.last?.files.count == 1)

    let copied = LockIsolated<[String]>([])
    let haptics = LockIsolated<[String]>([])
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "ses_1", title: "Copy", projectID: "p", directory: "/project", updatedAt: .now)
    let store = TestStore(
      initialState: SessionFeature.State(server: server, session: session, cachedItems: [])
    ) {
      SessionFeature()
    } withDependencies: {
      $0.pasteboard.setString = { text in copied.withValue { $0.append(text) } }
      $0.haptics = .recording(haptics)
    }

    for message in messages {
      await store.send(.copyTextTapped(message.displayText))
    }
    #expect(copied.value == ["Check the upload retry schedule.", foldedText])
    #expect(haptics.value == ["tap", "tap"], "Each copy plays .tap")
  }
}
