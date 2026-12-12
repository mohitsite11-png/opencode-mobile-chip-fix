import AVFoundation
import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

/// Session Media (`SessionMediaIndex`, `SessionMediaFeature`): what a
/// session shared, gathered from its rows without hidden ones, and older
/// history read in bounded pages.
@MainActor
struct SessionMediaTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
  private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
  private let hash = String(repeating: "a", count: 64)

  private func reply(_ id: String, _ markdown: String) -> OpenCodeTranscriptItem {
    .assistantMarkdown(id: id, blocks: OpenCodeMarkdownBlock.blocks(from: markdown, inlineCache: nil))
  }

  private func tool(_ id: String, path: String? = nil, images: [OpenCodeImageAttachment] = [], status: OpenCodeToolCall.Status = .completed) -> OpenCodeTranscriptItem {
    let input: OpenCodeJSONValue = path.map { .object(["path": .string($0)]) } ?? .object([:])
    return .tool(id: id, call: OpenCodeToolCall(
      callID: id, name: "read", status: status, input: input, output: [], error: nil, metadata: [:], images: images
    ))
  }

  /// A session that shared one of everything, oldest first.
  private var rows: [OpenCodeTranscriptItem] {
    [
      .userText(id: "msg_1", text: "Here’s the drawer, and https://example.com/bug?utm_source=chat"),
      .userImages(id: "msg_1-images", images: [OpenCodeImageAttachment(id: "img_1", data: png, name: "drawer.png")]),
      tool("tool_shots", images: [OpenCodeImageAttachment(id: "img_tool", mediaHash: hash, mime: "image/png")]),
      tool("tool_code", path: "/work/app/Sources/App.swift"),
      tool("tool_spec", path: "/work/app/docs/spec.pdf"),
      reply("msg_2-text-0", "Read [the spec](docs/spec.pdf) and the render `docs/render.png`.\n\nSee [Apple’s **design** guide](https://developer.apple.com/design) and https://example.com/bug again."),
      .userFiles(id: "msg_3-files", files: [
        OpenCodeTranscriptFile(id: "msg_3-file-0", name: "spec.pdf", mime: "application/pdf", path: "/work/app/docs/spec.pdf"),
        OpenCodeTranscriptFile(id: "msg_3-file-1", name: "Pasted Text", mime: "text/plain", text: "log line"),
      ]),
      .userText(id: "msg_3", text: "Check it against this"),
      .notice(id: "notice_1", text: "Compacted"),
    ]
  }

  // MARK: Gathering

  @Test func gathersEveryKindNewestFirstEachOnce() {
    let items = SessionMediaIndex.items(in: rows, revertMessageID: nil, directory: "/work/app")
    #expect(items.map(\.id) == [
      // msg_3: the attached PDF (which the reply and the tool named too) and the paste.
      "file:msg_3-file-0", "file:msg_3-file-1",
      // The reply: its render, then its links. The bug link msg_1 shared
      // first shows once, where it was last shared, without tracking parameters.
      "path:docs/render.png", "link:https://developer.apple.com/design", "link:https://example.com/bug",
      // The tool's image; a code file it read earns no card.
      "image:img_tool",
      "image:img_1",
    ])
    #expect(items.map(\.origin) == [.user, .user, .agent, .agent, .agent, .tool, .user])
    #expect(items.first { $0.id == "image:img_tool" }?.rowID == "tool_shots")
    // A Markdown link keeps its whole label; a bare URL has none.
    #expect(items.first { $0.id == "link:https://developer.apple.com/design" }?.content
      == .link(URL(string: "https://developer.apple.com/design")!, label: "Apple’s design guide"))
    #expect(items.first { $0.id == "link:https://example.com/bug" }?.content == .link(URL(string: "https://example.com/bug")!, label: nil))
  }

  @Test func filtersSplitMediaFilesAndLinksWithNoMixedView() {
    let items = SessionMediaIndex.items(in: rows, revertMessageID: nil, directory: "/work/app")
    #expect(SessionMediaFilter.allCases == [.media, .files, .links])
    #expect(SessionMediaFilter.allCases.map(\.title) == ["Media", "Files", "Links"])
    // Images, video and audio only, newest first.
    #expect(items.filter(SessionMediaFilter.media.includes).map(\.id) == ["path:docs/render.png", "image:img_tool", "image:img_1"])
    // Documents and pastes.
    #expect(items.filter(SessionMediaFilter.files.includes).map(\.id) == ["file:msg_3-file-0", "file:msg_3-file-1"])
    #expect(items.filter(SessionMediaFilter.links.includes).map(\.id) == ["link:https://developer.apple.com/design", "link:https://example.com/bug"])
    // Every item is under exactly one filter.
    for item in items {
      #expect(SessionMediaFilter.allCases.count { $0.includes(item) } == 1)
    }
  }

  @Test func videoAndAudioAreMediaAndDocumentsAreFiles() {
    let reply = reply("msg_1-text-0", "The demo is `recordings/demo.mp4`, the note `recordings/note.m4a`, the spec `docs/spec.pdf` and the deck `docs/deck.key`.")
    let sent: OpenCodeTranscriptItem = .userFiles(id: "msg_2-files", files: [
      OpenCodeTranscriptFile(id: "f0", name: "clip.mov", mime: "video/quicktime", path: "/work/app/clip.mov"),
      OpenCodeTranscriptFile(id: "f1", name: "photo.png", mime: "image/png", path: "/work/app/photo.png"),
      OpenCodeTranscriptFile(id: "f2", name: "memo.m4a", mime: "audio/mp4", mediaHash: hash),
      OpenCodeTranscriptFile(id: "f3", name: "Pasted Text", mime: "text/plain", text: "log"),
    ])
    let items = SessionMediaIndex.items(in: [reply, sent], revertMessageID: nil, directory: "/work/app")
    let category = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.category) })
    #expect(category["path:recordings/demo.mp4"] == .media)
    #expect(category["path:recordings/note.m4a"] == .media)
    #expect(category["path:docs/spec.pdf"] == .file)
    #expect(category["path:docs/deck.key"] == .file)
    #expect(category["file:f0"] == .media)
    #expect(category["file:f1"] == .media)
    // Bytes only in the media store: nothing the file reader can stream.
    #expect(category["file:f2"] == .file)
    #expect(category["file:f3"] == .file)
    #expect(items.first { $0.id == "file:f0" }?.mediaPage == .file(AgentFileReference(path: "/work/app/clip.mov")))
    #expect(items.first { $0.id == "path:docs/spec.pdf" }?.mediaPage == nil)
  }

  // MARK: Gallery

  @Test func theGalleryPagesThroughOnlyMediaFromTheOneTapped() {
    let state = mediaState(hasEarlierHistory: false, loaded: rows)
    #expect(state.filter == .media)
    #expect(state.shownItems == state.mediaItems)
    #expect(state.mediaItems.map(\.id) == ["path:docs/render.png", "image:img_tool", "image:img_1"])
    let preview = SessionMediaGalleryPlan.preview(items: state.mediaItems, startID: "image:img_tool", server: server, directory: "/work/app")
    // The shared viewer's pages, newest first, opened on the one tapped.
    #expect(preview?.id == "img_tool")
    #expect(preview?.pages.map(\.id) == ["file:docs/render.png", "img_tool", "img_1"])
    // A file is a file page read through the server; images the session holds are not.
    #expect(preview?.pages[0].file?.reference == AgentFileReference(path: "docs/render.png"))
    #expect(preview?.pages[1].file == nil)
    #expect(preview?.pages[1].mediaHash == hash)
    // It flies from the tile: an image the session holds by its own ID, a
    // file by the file viewer's.
    let tool = state.mediaItems[1], file = state.mediaItems[0]
    #expect(SessionMediaGalleryPlan.sourceID(tool) == preview?.pages[1].id)
    #expect(SessionMediaGalleryPlan.sourceID(file) == preview?.pages[0].id)
    #expect(SessionMediaGalleryPlan.preview(items: state.mediaItems, startID: "file:missing", server: server, directory: nil) == nil)
  }

  @Test func videoAndVoiceNotesArePagesToo() {
    let items = SessionMediaIndex.items(in: [
      reply("msg_1-text-0", "Video `recordings/demo.mp4` and voice note `recordings/note.m4a`; spec `docs/spec.pdf`."),
    ], revertMessageID: nil, directory: "/work/app")
    let media = items.filter(SessionMediaFilter.media.includes)
    let preview = SessionMediaGalleryPlan.preview(items: media, startID: media[1].id, server: server, directory: "/work/app")
    // The PDF is a file, opened on its own page from Files, never here.
    #expect(preview?.pages.map { $0.file?.reference.kind } == [.video, .audio])
    #expect(preview?.pages[0].isVideo == true)
    #expect(preview?.id == AgentFileReference(path: "recordings/note.m4a").zoomSourceID)
  }

  @Test func rowsAStagedUndoHidesStayOut() {
    let undone: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_undo", text: "Try https://example.com/undone"),
      .userImages(id: "msg_undo-images", images: [OpenCodeImageAttachment(id: "img_undone", data: png)]),
      reply("msg_undo_reply-text-0", "Here: https://example.com/undone/preview"),
    ]
    let items = SessionMediaIndex.items(in: rows + undone, revertMessageID: "msg_undo", directory: "/work/app")
    #expect(items == SessionMediaIndex.items(in: rows, revertMessageID: nil, directory: "/work/app"))
    // An undo whose rows aren't loaded hides nothing that is.
    #expect(SessionMediaIndex.items(in: rows, revertMessageID: "msg_elsewhere", directory: "/work/app").count == 7)
  }

  @Test func privateLinksAndRunningToolsStayOut() {
    let items = SessionMediaIndex.items(in: [
      .userText(id: "msg_1", text: "Preview at http://localhost:5173 and https://box.tail1234.ts.net/app, token https://example.com/a?token=secret"),
      tool("tool_running", path: "/work/app/docs/spec.pdf", status: .running),
    ], revertMessageID: nil)
    #expect(items.isEmpty)
  }

  @Test func relativePathsResolveInTheSessionFolder() {
    #expect(SessionMediaIndex.absolute("docs/a.pdf", in: "/work/app") == "/work/app/docs/a.pdf")
    #expect(SessionMediaIndex.absolute("./docs/a.pdf", in: "/work/app/") == "/work/app/docs/a.pdf")
    #expect(SessionMediaIndex.absolute("/tmp/a.pdf", in: "/work/app") == "/tmp/a.pdf")
    #expect(SessionMediaIndex.absolute("~/a.pdf", in: "/work/app") == "~/a.pdf")
    #expect(SessionMediaIndex.absolute("docs/a.pdf", in: nil) == "docs/a.pdf")
  }

  @Test func earlierPagesNeverReplaceLoadedRows() {
    let loaded: [OpenCodeTranscriptItem] = [.userText(id: "b", text: "new"), .userText(id: "c", text: "newest")]
    let earlier: [OpenCodeTranscriptItem] = [.userText(id: "a", text: "old"), .userText(id: "b", text: "stale"), .userText(id: "a", text: "old")]
    #expect(SessionMediaIndex.merged(earlier: earlier, loaded: loaded) == [
      .userText(id: "a", text: "old"), .userText(id: "b", text: "new"), .userText(id: "c", text: "newest"),
    ])
    #expect(SessionMediaIndex.merged(earlier: [], loaded: loaded) == loaded)
  }

  // MARK: Tiles

  /// An ID in OpenCode's ascending format, minted at `date`.
  private func messageID(_ date: Date, _ counter: Int = 1) -> String {
    let value = (UInt64(date.timeIntervalSince1970 * 1000) * 0x1000 + UInt64(counter)) & 0xFFFF_FFFF_FFFF
    return "msg_" + String(format: "%012llx", value) + "LabMessagesFix"
  }

  private var calendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    calendar.locale = Locale(identifier: "en_US")
    return calendar
  }

  @Test func mediaTilesGroupByTheMonthTheirMessageWasSent() {
    let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 17, hour: 12))!
    let october = calendar.date(from: DateComponents(year: 2026, month: 10, day: 8))!
    let lastYear = calendar.date(from: DateComponents(year: 2025, month: 12, day: 3))!
    func image(_ id: String, row: String) -> SessionMediaItem {
      SessionMediaItem(id: id, content: .image(OpenCodeImageAttachment(id: id, data: png)), origin: .user, rowID: row)
    }
    let items = [
      image("undated-first", row: "msg_local"),
      image("today", row: messageID(now) + "-images"),
      image("today-tool", row: "call_shot"),
      image("october", row: messageID(october)),
      image("last-year", row: messageID(lastYear) + "-images"),
    ]
    let months = SessionMediaMonth.group(items, now: now, calendar: calendar)
    #expect(months.map(\.title) == ["Earlier", "This Month", "October", "December 2025"])
    #expect(months.map(\.id) == ["undated", "2026-11", "2026-10", "2025-12"])
    // A row with no time of its own (a tool's part) joins the month before it.
    #expect(months[1].items.map(\.id) == ["today", "today-tool"])
    #expect(months.flatMap(\.items) == items)
  }

  @Test func theGridFitsTilesAtLeast104PointsWide() {
    #expect(SessionMediaGrid.columns(width: 440) == 3)
    #expect(SessionMediaGrid.columns(width: 402) == 3)
    #expect(SessionMediaGrid.columns(width: 300) == 2)
    #expect(SessionMediaGrid.columns(width: 1024) == 9)
    #expect(SessionMediaGrid.columns(width: 80) == 1)
    // Three across a 440 pt sheet: each tile wider than the minimum.
    let tile = (440 - 2 * SessionMediaGrid.inset - 2 * SessionMediaGrid.gutter) / 3
    #expect(tile >= SessionMediaGrid.minimumTile)
  }

  @Test func tileDurationsReadLikeAPlayers() {
    #expect(SessionMediaTileLoader.durationText(5.6) == "0:06")
    #expect(SessionMediaTileLoader.durationText(724) == "12:04")
    #expect(SessionMediaTileLoader.durationText(3723) == "1:02:03")
    #expect(SessionMediaTileLoader.durationText(-1) == "0:00")
  }

  @Test func tilesReadPreviewsOnlyForMediaInTheSessionFolder() {
    #expect(SessionMediaTileLoader.reads(AgentFileReference(path: "recordings/demo.mp4"), directory: "/work/app"))
    #expect(SessionMediaTileLoader.reads(AgentFileReference(path: "/work/app/shots/a.png"), directory: "/work/app"))
    // Outside the folder boots another server location: only read when opened.
    #expect(!SessionMediaTileLoader.reads(AgentFileReference(path: "/tmp/memo.m4a"), directory: "/work/app"))
    #expect(!SessionMediaTileLoader.reads(AgentFileReference(path: "docs/spec.pdf"), directory: "/work/app"))
    #expect(!SessionMediaTileLoader.reads(AgentFileReference(path: "recordings/demo.mp4"), directory: nil))
  }

  // MARK: Layout

  @Test func mediaOpensAsTilesAndKeepsItsLayoutAcrossTabs() async {
    let log = LockIsolated<[String]>([])
    let store = TestStore(initialState: mediaState(hasEarlierHistory: false, loaded: rows)) { SessionMediaFeature() } withDependencies: {
      $0.haptics = .recording(log)
    }
    #expect(store.state.mediaLayout == .tiles)
    #expect(SessionMediaLayout.allCases.map(\.title) == ["Tiles", "List"])
    await store.send(.binding(BindingAction<SessionMediaFeature.State>.allCasePaths.mediaLayout.embed(.list))) { $0.mediaLayout = .list }
    // Files and back: still a list.
    await store.send(.binding(BindingAction<SessionMediaFeature.State>.allCasePaths.filter.embed(.files))) { $0.filter = .files }
    await store.send(.binding(BindingAction<SessionMediaFeature.State>.allCasePaths.filter.embed(.media))) { $0.filter = .media }
    #expect(store.state.mediaLayout == .list)
    #expect(log.value == ["selection", "selection", "selection"])
  }

  @Test func bothLayoutsShowTheSameMediaInTheSameOrder() {
    var state = mediaState(hasEarlierHistory: false, loaded: rows)
    let tiles = state.mediaMonths.flatMap(\.items)
    state.mediaLayout = .list
    // The list shows `mediaItems`; the tiles are its months, flattened.
    #expect(tiles == state.mediaItems)
    #expect(state.shownItems == state.mediaItems)
  }

  @Test func listRowsShowTheFilePictureTheirTileRead() {
    let items = SessionMediaIndex.items(in: [
      reply("msg_1-text-0", "Render `renders/silk-\(UUID().uuidString).png`, loop `recordings/loop-\(UUID().uuidString).mp4`, note `notes/note.m4a`."),
    ], revertMessageID: nil, directory: "/work/app")
    let image = items.first { $0.id.hasSuffix(".png") }!, video = items.first { $0.id.hasSuffix(".mp4") }!
    let audio = items.first { $0.id.hasSuffix(".m4a") }!
    // Before the tile has read anything, the row keeps its glyph.
    #expect(SessionMediaCard.filePreview(of: image, server: server, directory: "/work/app") == nil)
    let picture = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
    for item in [image, video, audio] {
      guard case let .file(reference) = item.mediaPage else { Issue.record("Expected a file page"); return }
      SessionMediaTileLoader.remember(SessionMediaTilePreview(image: picture, duration: 3), for: reference, server: server, directory: "/work/app")
    }
    defer {
      for item in [image, video, audio] {
        if case let .file(reference) = item.mediaPage { SessionMediaTileLoader.remember(nil, for: reference, server: server, directory: "/work/app") }
      }
    }
    // The same picture, from memory: an image's pixels, a video's frame.
    #expect(SessionMediaCard.filePreview(of: image, server: server, directory: "/work/app") === picture)
    #expect(SessionMediaCard.filePreview(of: video, server: server, directory: "/work/app") === picture)
    // Audio keeps its own glyph.
    #expect(SessionMediaCard.filePreview(of: audio, server: server, directory: "/work/app") == nil)
    // Another session's folder with the same relative path is another file.
    #expect(SessionMediaCard.filePreview(of: image, server: server, directory: "/work/web") == nil)
  }

  // MARK: Reading history

  private func mediaState(
    hasEarlierHistory: Bool,
    loaded: [OpenCodeTranscriptItem] = [],
    directory: String? = "/work/app"
  ) -> SessionMediaFeature.State {
    SessionMediaFeature.State(
      server: server, sessionID: "ses_1", directory: directory, loaded: loaded, revertMessageID: nil,
      hasEarlierHistory: hasEarlierHistory
    )
  }

  @Test func aCompleteTranscriptReadsNoHistory() async {
    let store = TestStore(initialState: mediaState(hasEarlierHistory: false, loaded: rows)) { SessionMediaFeature() }
    #expect(store.state.items.count == 7)
    // Only the render in the session folder is checked; it's there.
    let render = AgentFileReference(path: "docs/render.png")
    await store.send(.task) { $0.requestedChecks = ["docs/render.png"] }
    await store.receive(.filesChecked(["docs/render.png": .found(render)])) {
      $0.fileChecks = ["docs/render.png": .found(render)]
    }
    #expect(store.state.items.count == 7)
  }

  @Test func filesThatArentThereStayOut() async {
    let loaded: [OpenCodeTranscriptItem] = [
      reply("msg_1-text-0", "The demo `recordings/demo.mp4`, the render `missing.png`, the clip `clip.mov` and `/tmp/outside.mp4`."),
      reply("msg_2-text-0", "Also `renders/clip.mov`."),
    ]
    let checked = LockIsolated<[String]>([])
    let store = TestStore(initialState: mediaState(hasEarlierHistory: false, loaded: loaded)) { SessionMediaFeature() } withDependencies: {
      $0.agentFileCheck.check = { _, directory, reference in
        #expect(directory == "/work/app")
        checked.withValue { $0.append(reference.path) }
        switch reference.path {
        case "missing.png": return .missing
        // A bare name found in a subfolder.
        case "clip.mov": return .found(AgentFileReference(path: "renders/clip.mov"))
        default: return .found(reference)
        }
      }
    }
    #expect(Set(store.state.mediaItems.map(\.id)) == [
      "path:renders/clip.mov", "path:recordings/demo.mp4", "path:missing.png", "path:clip.mov", "path:/tmp/outside.mp4",
    ])
    // A file outside the folder isn't read up front: that starts a server location.
    await store.send(.task) { $0.requestedChecks = ["renders/clip.mov", "recordings/demo.mp4", "missing.png", "clip.mov"] }
    await store.receive(\.filesChecked) {
      $0.fileChecks = [
        "renders/clip.mov": .found(AgentFileReference(path: "renders/clip.mov")),
        "recordings/demo.mp4": .found(AgentFileReference(path: "recordings/demo.mp4")),
        "missing.png": .missing,
        "clip.mov": .found(AgentFileReference(path: "renders/clip.mov")),
      ]
      $0.reindex()
    }
    #expect(Set(checked.value) == ["renders/clip.mov", "recordings/demo.mp4", "missing.png", "clip.mov"])
    // The clip found by its bare name is the one named by its path: one tile, under its real path's id.
    #expect(store.state.mediaItems.map(\.id) == ["path:renders/clip.mov", "path:recordings/demo.mp4", "path:/tmp/outside.mp4"])
    #expect(store.state.mediaItems[0].mediaPage == .file(AgentFileReference(path: "renders/clip.mov")))
    // Opening again checks nothing again.
    await store.send(.task)
    #expect(checked.value.count == 4)
  }

  @Test func aFileFoundByNameThatWasAlsoSentShowsOnce() async {
    let loaded: [OpenCodeTranscriptItem] = [
      .userFiles(id: "msg_1-files", files: [
        OpenCodeTranscriptFile(id: "f0", name: "clip.mov", mime: "video/quicktime", path: "/work/app/renders/clip.mov"),
      ]),
      reply("msg_2-text-0", "Here's `clip.mov`."),
    ]
    let store = TestStore(initialState: mediaState(hasEarlierHistory: false, loaded: loaded)) { SessionMediaFeature() } withDependencies: {
      $0.agentFileCheck.check = { _, _, _ in .found(AgentFileReference(path: "renders/clip.mov")) }
    }
    #expect(store.state.mediaItems.map(\.id) == ["path:clip.mov", "file:f0"])
    await store.send(.task) { $0.requestedChecks = ["clip.mov"] }
    await store.receive(\.filesChecked) {
      $0.fileChecks = ["clip.mov": .found(AgentFileReference(path: "renders/clip.mov"))]
      $0.requestedChecks.insert("renders/clip.mov")
      $0.reindex()
    }
    // The newer one, the reply's, stays.
    #expect(store.state.mediaItems.map(\.id) == ["path:renders/clip.mov"])
  }

  @Test func aFindThatFailsKeepsTheFile() async {
    let reference = AgentFileReference(path: "clip.mov")
    let result = await withDependencies {
      $0.openCodeClient.findFiles = { _, _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "timed out") }
    } operation: {
      await AgentFileCheckClient.found(afterRootMiss: reference, server: server, directory: "/work/app")
    }
    #expect(result == .found(reference))
  }

  @Test func readsOlderPagesUntilTheFirstMessage() async {
    let older: OpenCodeTranscriptPage = .init(items: [.userText(id: "old_1", text: "https://example.com/first")], next: "cursor_2")
    let oldest: OpenCodeTranscriptPage = .init(items: [.userText(id: "old_0", text: "https://example.com/zero")], next: nil)
    let requests = LockIsolated<[String?]>([])
    // No folder, so no file checks: only the history reads.
    let store = TestStore(initialState: mediaState(hasEarlierHistory: true, loaded: rows, directory: nil)) { SessionMediaFeature() } withDependencies: {
      $0.openCodeClient.historyPage = { _, sessionID, cursor in
        requests.withValue { $0.append(cursor) }
        #expect(sessionID == "ses_1")
        return cursor == nil ? older : oldest
      }
    }
    await store.send(.task) { $0.history = .loading(pagesRead: 0) }
    await store.receive(.historyResponse(cursor: nil, .success(older))) {
      $0.earlier = older.items
      $0.reindex()
      $0.history = .loading(pagesRead: 1)
    }
    await store.receive(.historyResponse(cursor: "cursor_2", .success(oldest))) {
      $0.earlier = oldest.items + older.items
      $0.reindex()
      $0.history = .complete
    }
    #expect(requests.value == [nil, "cursor_2"])
    #expect(store.state.items.suffix(2).map(\.id) == ["link:https://example.com/first", "link:https://example.com/zero"])
    // Opening again doesn't read again.
    await store.send(.task)
  }

  @Test func stopsAtThePageLimit() async {
    let store = TestStore(initialState: mediaState(hasEarlierHistory: true)) { SessionMediaFeature() } withDependencies: {
      $0.openCodeClient.historyPage = { _, _, cursor in
        let n = cursor.flatMap { Int($0) } ?? 0
        return .init(items: [.userText(id: "old_\(n)", text: "page \(n)")], next: "\(n + 1)")
      }
    }
    store.exhaustivity = .off
    await store.send(.task)
    await store.skipReceivedActions()
    #expect(store.state.history == .truncated)
    #expect(store.state.earlier.count == SessionMediaFeature.maxHistoryPages)
  }

  @Test func aFailedPageOffersTryAgainFromWhereItStopped() async {
    let failing = LockIsolated(true)
    let page: OpenCodeTranscriptPage = .init(items: [.userText(id: "old", text: "https://example.com/old")], next: nil)
    let log = LockIsolated<[String]>([])
    let store = TestStore(initialState: mediaState(hasEarlierHistory: true)) { SessionMediaFeature() } withDependencies: {
      $0.haptics = .recording(log)
      $0.openCodeClient.historyPage = { _, _, _ throws(OpenCodeClientError) in
        if failing.value { throw OpenCodeClientError(message: "offline") }
        return page
      }
    }
    await store.send(.task) { $0.history = .loading(pagesRead: 0) }
    await store.receive(.historyResponse(cursor: nil, .failure(OpenCodeClientError(message: "offline")))) {
      $0.history = .failed(pagesRead: 0, cursor: nil)
    }
    failing.setValue(false)
    await store.send(.retryTapped) { $0.history = .loading(pagesRead: 0) }
    await store.receive(.historyResponse(cursor: nil, .success(page))) {
      $0.earlier = page.items
      $0.reindex()
      $0.history = .complete
    }
    #expect(log.value == ["tap"])
  }

  @Test func changingTheFilterTicksAndALinkGoesToTheSession() async {
    let log = LockIsolated<[String]>([])
    let store = TestStore(initialState: mediaState(hasEarlierHistory: false, loaded: rows)) { SessionMediaFeature() } withDependencies: {
      $0.haptics = .recording(log)
    }
    await store.send(.binding(BindingAction<SessionMediaFeature.State>.allCasePaths.filter.embed(.links))) { $0.filter = .links }
    #expect(store.state.shownItems.count == 2)
    #expect(store.state.counts == [.media: 3, .files: 2, .links: 2])
    let url = URL(string: "https://developer.apple.com/design")!
    await store.send(.linkTapped(url))
    await store.receive(.delegate(.openLink(url)))
    #expect(log.value == ["selection"])
  }

  // MARK: From the session

  @Test func theSessionOpensItFromWhatItShowsWithoutFailedSends() async {
    let session = OpenCodeSession(
      id: "ses_1", title: "Drawer", projectID: "prj", directory: "/work/app", updatedAt: Date(timeIntervalSince1970: 100),
      revertMessageID: "msg_undo"
    )
    var state = SessionFeature.State(server: server, session: session, cachedItems: rows)
    state.sessionSheet = SessionSheetFeature.State(server: server, sessionID: session.id)
    state.activePicker = .session
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: { $0.date.now = now }
    await store.send(.sessionMediaTapped) {
      $0.sessionMedia = SessionMediaFeature.State(
        server: self.server, sessionID: "ses_1", directory: "/work/app", loaded: $0.itemsWithoutFailedSends,
        revertMessageID: "msg_undo", hasEarlierHistory: $0.hasEarlierItems, now: now
      )
      $0.activePicker = .media
    }
    #expect(store.state.sessionMedia?.items.count == 7)
    // Dismissed, its reads end with it.
    await store.send(.binding(BindingAction<SessionFeature.State>.allCasePaths.activePicker.embed(nil))) { $0.activePicker = nil }
    await store.send(.projectPickerDismissed) { $0.sessionMedia = nil }
  }
}
