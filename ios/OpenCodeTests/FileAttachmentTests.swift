import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Typing and presentation shared with desktop
/// (packages/app/src/composer/attachments/attachments.ts,
/// packages/session-ui/src/components/message-file.ts).
struct AttachmentFileTypeTests {
  @Test func mimeMirrorsDesktopNormalization() {
    #expect(AttachmentFileType.mime(fileName: "a.pdf", declared: "application/pdf", head: Data([0x25, 0x50])) == "application/pdf")
    #expect(AttachmentFileType.mime(fileName: "a.pdf", declared: nil, head: Data()) == "application/pdf")
    #expect(AttachmentFileType.mime(fileName: "a.PNG", declared: "application/octet-stream", head: Data()) == "image/png")
    #expect(AttachmentFileType.mime(fileName: "a.json", declared: "application/json", head: Data()) == "text/plain")
    #expect(AttachmentFileType.mime(fileName: "a.svg", declared: "image/svg+xml", head: Data("<svg/>".utf8)) == "text/plain")
    #expect(AttachmentFileType.mime(fileName: "a.mov", declared: "video/quicktime", head: Data([0, 0, 0, 0x14])) == "video/quicktime")
    #expect(AttachmentFileType.mime(fileName: "Makefile", declared: nil, head: Data("all:\n\techo".utf8)) == "text/plain")
    #expect(AttachmentFileType.mime(fileName: "blob", declared: nil, head: Data([1, 2, 3, 0])) == "application/octet-stream")
  }

  @Test func labelsMatchDesktopCards() {
    #expect(AttachmentFileType.label(name: "Report.pdf", mime: "application/pdf") == "PDF")
    #expect(AttachmentFileType.label(name: "/tmp/x/App.swift", mime: "text/plain") == "Swift")
    #expect(AttachmentFileType.label(name: "clip.mov", mime: "video/quicktime") == "MOV")
    #expect(AttachmentFileType.label(name: ".gitignore", mime: "text/plain") == "File")
    #expect(AttachmentFileType.label(name: "README", mime: "text/plain") == "File")
  }

  @Test func namesStayASinglePathComponent() {
    #expect(AttachmentFileType.sanitizedName("../../etc/passwd") == "-..-etc-passwd")
    #expect(AttachmentFileType.sanitizedName("  .hidden ") == "hidden")
    #expect(AttachmentFileType.sanitizedName("") == "file")
  }
}

struct PromptPresentationTests {
  let reference = OpenCodeFileReference(name: "Report.pdf", mime: "application/pdf", path: "/tmp/opencode/uploads/u1/Report.pdf")

  @Test func modelTextAppendsDesktopReferenceLines() {
    #expect(OpenCodePromptPresentation.modelText("Summarize", files: [reference])
      == "Summarize\nAttached file: `/tmp/opencode/uploads/u1/Report.pdf`")
    #expect(OpenCodePromptPresentation.modelText("  ", files: [reference])
      == "Attached file: `/tmp/opencode/uploads/u1/Report.pdf`")
  }

  @Test func displayTextDropsOnlyReferenceLines() {
    let text = "Summarize\nAttached file: `/tmp/opencode/uploads/u1/Report.pdf`\nThe user made the following comment regarding this file of a.ts: hi"
    #expect(OpenCodePromptPresentation.displayText(text, files: [reference])
      == "Summarize\nThe user made the following comment regarding this file of a.ts: hi")
  }

  @Test func userMessagesRenderChipsInsteadOfReferenceLines() throws {
    let items = try OpenCodeClient.decodeTranscript(Data(#"""
    {"data":[{"id":"msg_1","type":"user","text":"Summarize\nAttached file: `/tmp/opencode/uploads/u1/Report.pdf`",
      "metadata":{"displayText":"Summarize","comments":[],"attachments":[{"name":"Report.pdf","mime":"application/pdf","path":"/tmp/opencode/uploads/u1/Report.pdf"},{"name":"broken"}]},
      "files":[
        {"data":"JVBERg==","mime":"application/pdf","source":{"type":"inline"},"name":"Spec.pdf"},
        {"data":"","mime":"text/plain","source":{"type":"uri","uri":"file:///p/a.ts"},"name":"a.ts"},
        {"data":"aGk=","mime":"text/plain","source":{"type":"inline"},"name":"b.ts","mention":{"start":0,"end":5,"text":"@b.ts"}}
      ]}]}
    """#.utf8))
    #expect(items == [
      .userFiles(id: "msg_1-files", files: [
        OpenCodeTranscriptFile(id: "msg_1-file-0", name: "Report.pdf", mime: "application/pdf", path: "/tmp/opencode/uploads/u1/Report.pdf"),
        OpenCodeTranscriptFile(id: "msg_1-file-inline-0", name: "Spec.pdf", mime: "application/pdf"),
      ]),
      .userText(id: "msg_1", text: "Summarize"),
    ])
  }

  @Test func fileOnlyMessagesHaveNoBubble() throws {
    let items = try OpenCodeClient.decodeTranscript(Data(#"""
    {"data":[{"id":"msg_2","type":"user","text":"Attached file: `/tmp/a/clip.mov`",
      "metadata":{"displayText":"","comments":[],"attachments":[{"name":"clip.mov","mime":"video/quicktime","path":"/tmp/a/clip.mov"}]}}]}
    """#.utf8))
    #expect(items == [
      .userFiles(id: "msg_2-files", files: [
        OpenCodeTranscriptFile(id: "msg_2-file-0", name: "clip.mov", mime: "video/quicktime", path: "/tmp/a/clip.mov"),
      ]),
    ])
    #expect(TranscriptEntry.build(from: items).first?.userMessageID == "msg_2")
  }
}

@MainActor
struct FileAttachmentFeatureTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_1", title: "Files", projectID: "p", directory: "/project", updatedAt: .now)

  private func staged(_ name: String, mime: String = "application/pdf", size: Int64 = 100, id: Int = 1) -> ComposerStagedFile {
    ComposerStagedFile(
      id: UUID(id),
      name: name,
      mime: mime,
      size: size,
      url: URL(filePath: "/nonexistent/ComposerFiles/\(UUID(id).uuidString)/\(name)")
    )
  }

  private func uploadPath(_ name: String) -> String { "/tmp/opencode/uploads/u/\(name)" }

  @Test func uploadReportsProgressThenBecomesAPathReference() async {
    let (stream, upload) = AsyncThrowingStream<OpenCodeUploadEvent, any Error>.makeStream()
    let requests = LockIsolated<[String]>([])
    let file = staged("Report.pdf")
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.uploadFile = { _, directory, url, name in
        requests.withValue { $0.append("\(directory ?? "-") \(url.lastPathComponent) \(name)") }
        return stream
      }
    }

    await store.send(.filesStaged([file])) {
      $0.pendingFiles = [ComposerFileAttachment(file)]
    }
    #expect(store.state.hasPromptContent)
    upload.yield(.progress(sent: 40))
    await store.receive(.fileUploadProgress(id: file.id, sent: 40)) {
      $0.pendingFiles[0].status = .uploading(sent: 40)
    }
    #expect(store.state.pendingFiles[0].progress == 0.4)
    upload.yield(.finished(path: uploadPath("Report.pdf")))
    await store.receive(.fileUploadFinished(id: file.id, .success(uploadPath("Report.pdf")))) {
      $0.pendingFiles[0].status = .uploaded(path: uploadPath("Report.pdf"))
    }
    upload.finish()
    #expect(requests.value == ["/project Report.pdf Report.pdf"])
    #expect(store.state.pendingFiles[0].reference == OpenCodeFileReference(
      name: "Report.pdf", mime: "application/pdf", path: uploadPath("Report.pdf")
    ))
  }

  @Test func sendWaitsForUploadsAndCarriesTheirReferences() async {
    let (stream, upload) = AsyncThrowingStream<OpenCodeUploadEvent, any Error>.makeStream()
    let sent = LockIsolated<[(String, [OpenCodeFileReference])]>([])
    let file = staged("clip.mov", mime: "video/quicktime")
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.draft = "What happens here?"
    let haptics = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.haptics = .recording(haptics)
      $0.openCodeClient.uploadFile = { _, _, _, _ in stream }
      $0.openCodeClient.sendPrompt = { _, _, text, _, files, _, _ in sent.withValue { $0.append((text, files)) } }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in self.session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.filesStaged([file]))
    await store.send(.sendTapped) {
      $0.sendAfterUploads = .steer
    }
    #expect(store.state.draft == "What happens here?", "The draft stays put until the message goes")
    #expect(store.state.promptStates.isEmpty)
    #expect(!store.state.canSendPrompt)

    upload.yield(.finished(path: uploadPath("clip.mov")))
    upload.finish()
    await store.receive(\.fileUploadFinished)
    await store.receive(\.deferredSendReady) {
      $0.sendAfterUploads = nil
      $0.pendingFiles = []
      $0.draft = ""
    }
    #expect(haptics.value == ["selection", "tap"], "Send tapped once, at the press, not again when the upload lands")
    let messageID = "msg_00000000000100000000000000"
    #expect(store.state.items == [
      .userFiles(id: "\(messageID)-files", files: [
        OpenCodeTranscriptFile(id: "\(messageID)-file-0", name: "clip.mov", mime: "video/quicktime", path: uploadPath("clip.mov")),
      ]),
      .userText(id: messageID, text: "What happens here?"),
    ])
    await store.receive(\.promptAdmitted)
    #expect(sent.value.map(\.0) == ["What happens here?"])
    #expect(sent.value.map(\.1) == [[OpenCodeFileReference(name: "clip.mov", mime: "video/quicktime", path: uploadPath("clip.mov"))]])
    await store.finish()
  }

  @Test func failedUploadBlocksSendUntilRetried() async {
    let attempts = LockIsolated(0)
    let file = staged("notes.txt", mime: "text/plain")
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.uploadFile = { _, _, _, _ in
        attempts.withValue { $0 += 1 }
        let attempt = attempts.value
        return AsyncThrowingStream { continuation in
          if attempt == 1 {
            continuation.finish(throwing: OpenCodeClientError(message: "The server returned HTTP 500.", statusCode: 500))
          } else {
            continuation.yield(.finished(path: "/tmp/opencode/uploads/u/notes.txt"))
            continuation.finish()
          }
        }
      }
    }

    await store.send(.filesStaged([file])) {
      $0.pendingFiles = [ComposerFileAttachment(file)]
    }
    await store.receive(.fileUploadFinished(id: file.id, .failure(OpenCodeClientError(message: "The server returned HTTP 500.", statusCode: 500)))) {
      $0.pendingFiles[0].status = .failed("Couldn’t upload")
    }
    #expect(!store.state.canSendPrompt)
    await store.send(.sendTapped)
    #expect(store.state.promptStates.isEmpty)

    await store.send(.fileRetryTapped(file.id)) {
      $0.pendingFiles[0].status = .uploading(sent: 0)
    }
    await store.receive(.fileUploadFinished(id: file.id, .success("/tmp/opencode/uploads/u/notes.txt"))) {
      $0.pendingFiles[0].status = .uploaded(path: "/tmp/opencode/uploads/u/notes.txt")
    }
    #expect(attempts.value == 2)
    #expect(store.state.canSendPrompt)
  }

  @Test func removingAnUploadingFileCancelsItAndReleasesAWaitingSend() async {
    let terminated = LockIsolated(false)
    let file = staged("big.zip", mime: "application/zip")
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.draft = "Go"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.uploadFile = { _, _, _, _ in
        AsyncThrowingStream { continuation in
          continuation.onTermination = { _ in terminated.setValue(true) }
        }
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, files, _, _ in #expect(files.isEmpty) }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in self.session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.filesStaged([file]))
    await store.send(.sendTapped) { $0.sendAfterUploads = .steer }
    await store.send(.fileRemoved(file.id)) {
      $0.pendingFiles = []
    }
    for _ in 0..<100 where !terminated.value { await Task.yield() }
    #expect(terminated.value, "Removing the chip cancels its transfer")
    await store.receive(\.deferredSendReady)
    await store.receive(\.promptAdmitted)
    await store.finish()
  }

  @Test func missingRouteHidesFileOptionsForThatServer() async {
    let file = staged("a.pdf")
    let serverID = server.persistenceID
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.uploadFile = { _, _, _, _ in
        AsyncThrowingStream { $0.finish(throwing: OpenCodeClientError.uploadsUnsupported) }
      }
    }
    defer { store.state.$uploadUnsupportedServerIDs.withLock { $0 = [] } }
    #expect(store.state.supportsFileUploads)

    await store.send(.filesStaged([file])) {
      $0.pendingFiles = [ComposerFileAttachment(file)]
    }
    await store.receive(.fileUploadFinished(id: file.id, .failure(.uploadsUnsupported))) {
      $0.$uploadUnsupportedServerIDs.withLock { $0 = [serverID] }
      $0.pendingFiles[0].status = .failed("Server doesn’t support files")
    }
    #expect(!store.state.supportsFileUploads)
    // Retrying can't help until the server is updated.
    await store.send(.fileRetryTapped(file.id))
    // Another screen on the same server starts out without file options.
    #expect(!SessionFeature.State(server: server, session: session).supportsFileUploads)
  }

  @Test func pdfTravelsInlineWhenTheModelReadsPDFs() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appending(component: "Spec.pdf")
    try Data("%PDF-1.7".utf8).write(to: url)
    let file = ComposerStagedFile(id: UUID(7), name: "Spec.pdf", mime: "application/pdf", size: 8, url: url)
    let model = OpenCodeModel(modelID: "m", providerID: "p", name: "Reader", inputs: ["text", "image", "pdf"])
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.models = [model]
    state.currentModel = model.ref
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.uploadFile = { _, _, _, _ in
        Issue.record("A PDF the model reads natively must not upload")
        return AsyncThrowingStream { $0.finish() }
      }
    }

    await store.send(.filesStaged([file]))
    await store.receive(.attachmentAdded(OpenCodeOutgoingAttachment(id: UUID(7), data: Data("%PDF-1.7".utf8), mime: "application/pdf", name: "Spec.pdf"))) {
      $0.pendingAttachments = [OpenCodeOutgoingAttachment(id: UUID(7), data: Data("%PDF-1.7".utf8), mime: "application/pdf", name: "Spec.pdf")]
    }
    #expect(store.state.pendingFiles.isEmpty)
  }

  @Test func sharedFilesStartUploadingOnceAbsorbed() async {
    let calls = LockIsolated(0)
    let file = staged("memo.docx", mime: "application/vnd.openxmlformats-officedocument.wordprocessingml.document")
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.absorb(SharedComposerDraft(text: "From Files", files: [file]))
    #expect(state.pendingFiles == [ComposerFileAttachment(file)])
    #expect(state.unstartedUploadIDs == [file.id])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.uploadFile = { _, _, _, _ in
        calls.withValue { $0 += 1 }
        return AsyncThrowingStream { $0.finish(throwing: CancellationError()) }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.queuedUploadsStarted) {
      $0.unstartedUploadIDs = []
    }
    for _ in 0..<100 where calls.value == 0 { await Task.yield() }
    #expect(calls.value == 1)
    await store.finish()
  }

  @Test func composerAttachmentsFeatureReducesLocationAndAttachmentRemovalExhaustively() async {
    let place = SharedLocation(latitude: 37.77, longitude: -122.41, capturedAt: Date(timeIntervalSince1970: 1_000))
    let first = OpenCodeOutgoingAttachment(id: UUID(1), data: Data([1]), mime: "image/png", name: "a.png")
    let second = OpenCodeOutgoingAttachment(id: UUID(2), data: Data([2]), mime: "image/png", name: "b.png")
    let store = TestStore(
      initialState: ComposerAttachmentsFeature.State(
        pendingAttachments: [first, second]
      )
    ) {
      ComposerAttachmentsFeature()
    } withDependencies: {
      $0.location.current = { place }
    }

    await store.send(.attachmentRemoved(0)) {
      $0.pendingAttachments = [second]
    }
    await store.send(.locationTapped) {
      $0.isLocating = true
    }
    await store.receive(.locationResponse(.success(place))) {
      $0.isLocating = false
      $0.pendingLocation = place
    }
    await store.send(.locationRemoved) {
      $0.pendingLocation = nil
    }
  }
}

struct FileAttachmentWireTests {
  private func temporaryFile(_ name: String, contents: String) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appending(component: name)
    try Data(contents.utf8).write(to: url)
    return url
  }

  private func events(_ stream: AsyncThrowingStream<OpenCodeUploadEvent, any Error>) async throws -> [OpenCodeUploadEvent] {
    var events: [OpenCodeUploadEvent] = []
    for try await event in stream { events.append(event) }
    return events
  }

  @Test func promptWithFilesMatchesDesktopWireFormat() async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: "{}") }
    defer { fixture.close() }
    let pdf = OpenCodeOutgoingAttachment(data: Data("%PDF".utf8), mime: "application/pdf", name: "Spec.pdf")
    let file = OpenCodeFileReference(name: "clip.mov", mime: "video/quicktime", path: "/tmp/opencode/uploads/u1/clip.mov")

    try await OpenCodeClient.liveValue.sendPrompt(fixture.server, "ses_1", "Compare these", [pdf], [file], "msg_1", .steer)

    let request = try #require(fixture.requests.first)
    #expect(try request.json() == [
      "id": "msg_1",
      "text": "Compare these\nAttached file: `/tmp/opencode/uploads/u1/clip.mov`",
      "files": [["uri": pdf.dataURL, "name": "Spec.pdf"]],
      "delivery": "steer",
      "metadata": [
        "displayText": "Compare these",
        "comments": [],
        "attachments": [["name": "clip.mov", "mime": "video/quicktime", "path": "/tmp/opencode/uploads/u1/clip.mov"]],
      ],
    ] as NSDictionary)
  }

  @Test func uploadStreamsTheFileIntoTheServerTemporaryDirectory() async throws {
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/info":
        .json(status: 200, body: #"{"version":"1","pid":1,"urls":[],"paths":{"tmp":"/srv/tmp"}}"#)
      case "POST /api/experimental/fs/write":
        .json(status: 200, body: #"{"location":{"directory":"/a b"},"data":{"path":"/srv/tmp/uploads/u/notes.txt"}}"#)
      default:
        .status(404)
      }
    }
    defer { fixture.close() }
    let url = try temporaryFile("notes.txt", contents: "hello world")

    let events = try await events(OpenCodeClient.liveValue.uploadFile(fixture.server, "/a b", url, "notes.txt"))

    #expect(events.last == .finished(path: "/srv/tmp/uploads/u/notes.txt"))
    let write = try #require(fixture.requests.first { $0.route == "POST /api/experimental/fs/write" })
    #expect(write.queryValue("location[directory]") == "/a b")
    let path = try #require(write.queryValue("path"))
    #expect(path.wholeMatch(of: /\/srv\/tmp\/uploads\/[0-9a-f-]{36}\/notes\.txt/) != nil)
    #expect(write.headers["Content-Type"] == "application/octet-stream")
    #expect(write.headers["Authorization"] == fixture.server.basicAuthorization)
    if !write.body.isEmpty { #expect(write.body == Data("hello world".utf8)) }
  }

  @Test(arguments: [
    (#"{"version":"1","pid":1,"urls":[]}"#, 200, "", true),
    (#"{"version":"1","pid":1,"urls":[],"paths":{"tmp":"/t"}}"#, 404, "", true),
    (#"{"version":"1","pid":1,"urls":[],"paths":{"tmp":"/t"}}"#, 404, #"{"_tag":"LocationNotFoundError"}"#, false),
    (#"{"version":"1","pid":1,"urls":[],"paths":{"tmp":"/t"}}"#, 500, "", false),
  ])
  func uploadFailuresDistinguishAMissingRoute(info: String, writeStatus: Int, writeBody: String, unsupported: Bool) async throws {
    let fixture = WireFixture { request in
      request.route == "GET /api/info" ? .json(status: 200, body: info) : .json(status: writeStatus, body: writeBody)
    }
    defer { fixture.close() }
    let url = try temporaryFile("a.bin", contents: "x")

    await #expect {
      _ = try await events(OpenCodeClient.liveValue.uploadFile(fixture.server, nil, url, "a.bin"))
    } throws: { error in
      (error as? OpenCodeClientError)?.isUnsupported == unsupported
    }
  }
}

struct ShareHandoffFileTests {
  @Test func sharedFilesMoveIntoTheAppStagingDirectory() throws {
    let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    let staging = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    defer {
      try? FileManager.default.removeItem(at: root)
      try? FileManager.default.removeItem(at: staging)
    }
    let source = root.appending(component: "source.pdf")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data("%PDF".utf8).write(to: source)
    let store = ShareHandoffStore(root: root.appending(component: "Shares"))
    let id = UUID()
    let handoff = ShareHandoff(
      id: UUID(),
      createdAt: .now,
      serverID: "server",
      target: .newSession(projectID: nil),
      text: "",
      files: [.init(id: id, fileName: "file-0", name: "Q3 Report.pdf", mime: "application/pdf")]
    )
    try store.save(handoff, images: [], files: [source])

    let shares = store.consumeAll(now: .now, filesDirectory: staging)

    let file = try #require(shares.first?.files.first)
    #expect(file.name == "Q3 Report.pdf")
    #expect(file.size == 4)
    #expect(file.url == staging.appending(component: id.uuidString).appending(component: "Q3 Report.pdf"))
    #expect(try Data(contentsOf: file.url) == Data("%PDF".utf8))
    let draft = SharedComposerDraft(try #require(shares.first), projectID: nil)
    #expect(draft.files.map(\.name) == ["Q3 Report.pdf"])
  }
}
