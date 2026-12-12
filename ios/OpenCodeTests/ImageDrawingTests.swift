import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct ImageDrawingTests {
  @Test func undoingAllStrokesLeavesNothingToAttach() async {
    var drawing = ImageDrawing()
    #expect(drawing.ink == .red)
    drawing.strokes.append(.init(ink: drawing.ink, points: [.zero]))
    drawing.ink = .yellow
    drawing.strokes.append(.init(ink: drawing.ink, points: [.zero]))
    drawing.undo()
    #expect(drawing.strokes.map(\.ink) == [.red])
    drawing.undo()
    #expect(!drawing.changed)
    let result = await drawing.attachment(over: UIImage(), id: UUID(0))
    #expect(result == nil)
  }

  @Test func exportFlattensTheStrokeIntoANewBoundedJPEG() async throws {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 2
    let image = UIGraphicsImageRenderer(size: CGSize(width: 1000, height: 500), format: format).image { ctx in
      UIColor.white.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 1000, height: 500))
    }
    let before = image.pngData()
    var drawing = ImageDrawing()
    drawing.strokes = [.init(ink: .red, points: [CGPoint(x: 200, y: 500), CGPoint(x: 1800, y: 500)])]
    let result = await drawing.attachment(over: image, id: UUID(7))
    let output = try #require(result)
    let flat = try #require(UIImage(data: output.data)?.cgImage)
    #expect(output.id == UUID(7))
    #expect(output.mime == "image/jpeg")
    #expect(flat.width == 1568 && flat.height == 784)
    // Sample the middle of the horizontal line in known RGBA bytes.
    let center = try #require(flat.cropping(to: CGRect(x: flat.width / 2, y: flat.height / 2, width: 1, height: 1)))
    var rgba = [UInt8](repeating: 0, count: 4)
    rgba.withUnsafeMutableBytes { bytes in
      let ctx = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      ctx?.draw(center, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    }
    #expect(rgba[0] > 200 && rgba[1] < 120 && rgba[2] < 120)
    #expect(image.pngData() == before)
  }
}

/// The editor (`ImageDrawingFeature`) and the viewer that presents it.
@MainActor
struct ImageDrawingFeatureTests {
  private let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image { ctx in
    UIColor.white.setFill()
    ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
  }
  private let stroke = ImageDrawing.Stroke(ink: .red, points: [CGPoint(x: 2, y: 2), CGPoint(x: 30, y: 20)])

  nonisolated private static func copy(_ id: UUID) -> OpenCodeOutgoingAttachment {
    OpenCodeOutgoingAttachment(id: id, data: Data([0xFF, 0xD8]), mime: "image/jpeg")
  }

  private func editor(
    accepts: Bool = true,
    flattens: Bool = true,
    added: LockIsolated<[OpenCodeOutgoingAttachment]>,
    dismissals: LockIsolated<Int>
  ) -> TestStoreOf<ImageDrawingFeature> {
    TestStore(initialState: ImageDrawingFeature.State(image: image)) {
      ImageDrawingFeature { attachment in
        added.withValue { $0.append(attachment) }
        return accepts
      }
    } withDependencies: {
      $0.uuid = .incrementing
      $0.imageDrawing.flatten = { _, _, id in flattens ? Self.copy(id) : nil }
      $0.dismiss = DismissEffect { dismissals.withValue { $0 += 1 } }
    }
  }

  @Test func strokesInkAndUndoChangeOnlyTheDrawing() async {
    let added = LockIsolated<[OpenCodeOutgoingAttachment]>([])
    let dismissals = LockIsolated(0)
    let store = editor(added: added, dismissals: dismissals)
    await store.send(.strokeFinished(stroke)) { $0.drawing.strokes = [stroke] }
    let yellow = ImageDrawing.Stroke(ink: .yellow, points: [CGPoint(x: 5, y: 5)])
    await store.send(.inkSelected(.yellow)) { $0.drawing.ink = .yellow }
    await store.send(.strokeFinished(yellow)) { $0.drawing.strokes = [stroke, yellow] }
    await store.send(.undoTapped) { $0.drawing.strokes = [stroke] }
    await store.send(.undoTapped) { $0.drawing.strokes = [] }
    await store.send(.addTapped)
    #expect(added.value.isEmpty)
    #expect(dismissals.value == 0)
  }

  @Test func cancelGoesAtOnceWithNothingDrawn() async {
    let added = LockIsolated<[OpenCodeOutgoingAttachment]>([])
    let dismissals = LockIsolated(0)
    let store = editor(added: added, dismissals: dismissals)
    await store.send(.cancelTapped)
    await store.finish()
    #expect(dismissals.value == 1)
    #expect(added.value.isEmpty)
  }

  @Test func cancelAsksBeforeDiscardingADrawing() async {
    let added = LockIsolated<[OpenCodeOutgoingAttachment]>([])
    let dismissals = LockIsolated(0)
    let store = editor(added: added, dismissals: dismissals)
    await store.send(.strokeFinished(stroke)) { $0.drawing.strokes = [self.stroke] }
    await store.send(.cancelTapped) { $0.isConfirmingDiscard = true }
    // Keep Drawing.
    await store.send(.binding(BindingAction<ImageDrawingFeature.State>.allCasePaths.isConfirmingDiscard.embed(false))) {
      $0.isConfirmingDiscard = false
    }
    #expect(dismissals.value == 0)
    await store.send(.cancelTapped) { $0.isConfirmingDiscard = true }
    await store.send(.discardConfirmed) { $0.isConfirmingDiscard = false }
    await store.finish()
    #expect(dismissals.value == 1)
    #expect(added.value.isEmpty)
  }

  @Test func addToPromptHandsANewCopyToTheOpenerAndGoes() async {
    let added = LockIsolated<[OpenCodeOutgoingAttachment]>([])
    let dismissals = LockIsolated(0)
    let store = editor(added: added, dismissals: dismissals)
    await store.send(.strokeFinished(stroke)) { $0.drawing.strokes = [self.stroke] }
    await store.send(.addTapped) { $0.isAdding = true }
    await store.receive(.addFinished(nil))
    await store.receive(.delegate(.added))
    #expect(added.value == [Self.copy(UUID(0))])
    #expect(dismissals.value == 1)
  }

  @Test func aCopyThatCantBeMadeSaysSoAndKeepsTheDrawing() async {
    let added = LockIsolated<[OpenCodeOutgoingAttachment]>([])
    let dismissals = LockIsolated(0)
    let store = editor(flattens: false, added: added, dismissals: dismissals)
    await store.send(.strokeFinished(stroke)) { $0.drawing.strokes = [self.stroke] }
    await store.send(.addTapped) { $0.isAdding = true }
    await store.receive(.addFinished(.flatten)) {
      $0.isAdding = false
      $0.failure = .flatten
    }
    await store.send(.failureDismissed) { $0.failure = nil }
    #expect(ImageDrawingFeature.Failure.flatten.message == "Couldn’t create the image. Try again.")
    #expect(added.value.isEmpty)
    #expect(dismissals.value == 0)
  }

  @Test func aPromptThatNoLongerTakesAttachmentsSaysSoAndKeepsTheDrawing() async {
    let added = LockIsolated<[OpenCodeOutgoingAttachment]>([])
    let dismissals = LockIsolated(0)
    let store = editor(accepts: false, added: added, dismissals: dismissals)
    await store.send(.strokeFinished(stroke)) { $0.drawing.strokes = [self.stroke] }
    await store.send(.addTapped) { $0.isAdding = true }
    await store.receive(.addFinished(.prompt)) {
      $0.isAdding = false
      $0.failure = .prompt
    }
    #expect(ImageDrawingFeature.Failure.prompt.message == "This session’s message doesn’t take attachments right now.")
    #expect(added.value == [Self.copy(UUID(0))], "Offered once; the opener declined it")
    #expect(dismissals.value == 0)
  }

  // MARK: The viewer

  private func viewer(
    allowsDrawing: Bool = true,
    page: TranscriptImagePreview.Page? = nil,
    suspends: Bool = false,
    added: LockIsolated<[OpenCodeOutgoingAttachment]>
  ) -> TestStoreOf<FullscreenViewerFeature> {
    let page = page ?? TranscriptImagePreview.Page(id: "img_1", image: image, label: "Image")
    let preview = TranscriptImagePreview(id: page.id, pages: [page])
    return TestStore(initialState: FullscreenViewerFeature.State(preview: preview, isShowingControls: true, allowsDrawing: allowsDrawing)) {
      FullscreenViewerFeature { attachment in
        added.withValue { $0.append(attachment) }
        return true
      }
    } withDependencies: {
      $0.uuid = .incrementing
      $0.imageDrawing.flatten = { _, _, id in
        if suspends { _ = try? await Task.never() }
        return Self.copy(id)
      }
    }
  }

  @Test func drawOpensOnlyOnADecodedImageForAPromptThatTakesIt() async {
    let added = LockIsolated<[OpenCodeOutgoingAttachment]>([])
    await viewer(allowsDrawing: false, added: added).send(.drawTapped)
    var video = TranscriptImagePreview.Page(id: "img_video", image: image, label: "Video")
    video.isVideo = true
    await viewer(page: video, added: added).send(.drawTapped)
    let thumbnail = TranscriptImagePreview.Page(id: "img_thumb", image: image, label: "Image", original: Data([1]))
    await viewer(page: thumbnail, added: added).send(.drawTapped)

    let store = viewer(added: added)
    await store.send(.drawTapped) { $0.drawing = ImageDrawingFeature.State(image: self.image) }
    #expect(added.value.isEmpty)
  }

  @Test func drawStaysOffOnAThumbnailWhoseOriginalFailedToDecode() async {
    let added = LockIsolated<[OpenCodeOutgoingAttachment]>([])
    let thumbnail = TranscriptImagePreview.Page(id: "img_thumb", image: image, label: "Image", original: Data([1]))
    let store = viewer(page: thumbnail, added: added)
    await store.send(.originalDecoded(pageID: "img_thumb", nil)) {
      $0.preview.pages[0].original = nil
      $0.preview.pages[0].originalFailed = true
    }
    await store.send(.drawTapped)
    #expect(added.value.isEmpty)
  }

  @Test func theViewerClosesOnlyOnceAnAddedDrawingsEditorHasGone() async {
    let added = LockIsolated<[OpenCodeOutgoingAttachment]>([])
    let store = viewer(added: added)
    await store.send(.drawTapped) { $0.drawing = ImageDrawingFeature.State(image: self.image) }
    await store.send(.drawing(.presented(.strokeFinished(stroke)))) { $0.drawing?.drawing.strokes = [self.stroke] }
    await store.send(.drawing(.presented(.addTapped))) { $0.drawing?.isAdding = true }
    await store.receive(.drawing(.presented(.addFinished(nil))))
    await store.receive(.drawing(.presented(.delegate(.added)))) { $0.closesAfterDrawing = true }
    await store.receive(.drawing(.dismiss)) { $0.drawing = nil }
    #expect(!store.state.isDismissed, "The cover's onDismiss puts the viewer away")
    #expect(added.value == [Self.copy(UUID(0))])
  }

  @Test func closingTheEditorMidExportAddsNothing() async {
    let added = LockIsolated<[OpenCodeOutgoingAttachment]>([])
    let store = viewer(suspends: true, added: added)
    await store.send(.drawTapped) { $0.drawing = ImageDrawingFeature.State(image: self.image) }
    await store.send(.drawing(.presented(.strokeFinished(stroke)))) { $0.drawing?.drawing.strokes = [self.stroke] }
    await store.send(.drawing(.presented(.addTapped))) { $0.drawing?.isAdding = true }
    await store.send(.drawing(.dismiss)) { $0.drawing = nil }
    await store.finish()
    #expect(added.value.isEmpty)
  }

  @Test func closingAFileEditorMidExportAddsNothing() async {
    let added = LockIsolated<[OpenCodeOutgoingAttachment]>([])
    let preview = TranscriptImagePreview(file: .init(path: "/fixture/drawer.png"), server: .init(url: "https://fixture.invalid", username: "", password: ""), directory: nil)
    var page = preview.pages[0]
    page.image = image
    let store = viewer(page: page, suspends: true, added: added)
    await store.send(.drawTapped) { $0.drawing = ImageDrawingFeature.State(image: self.image) }
    await store.send(.drawing(.presented(.strokeFinished(stroke)))) { $0.drawing?.drawing.strokes = [self.stroke] }
    await store.send(.drawing(.presented(.addTapped))) { $0.drawing?.isAdding = true }
    await store.send(.drawing(.dismiss)) { $0.drawing = nil }
    await store.finish()
    #expect(added.value.isEmpty)
  }

  // MARK: The opener's prompt

  private func session(answering: Bool = false) -> SessionFeature.State {
    var state = SessionFeature.State(
      server: .init(url: "http://127.0.0.1:4105", username: "", password: ""),
      session: OpenCodeSession(id: "ses_draw", title: "Draw", projectID: "proj", directory: "/tmp/draw", updatedAt: .now),
      cachedItems: []
    )
    state.draft = "Check this detail"
    state.pendingAttachments = [OpenCodeOutgoingAttachment(id: UUID(1), data: Data([1]), mime: "image/png")]
    if answering { state.beginAnswering() }
    return state
  }

  @Test func aDrawingJoinsTheDraftThatOpenedItAndNothingElse() async {
    let state = session()
    let store = TestStore(initialState: state) { SessionFeature() }
    let copy = Self.copy(UUID(2))
    await store.send(.composerAttachments(.drawingAdded(copy, from: state.taskIdentity))) {
      $0.pendingAttachments.append(copy)
    }
    await store.finish()
  }

  @Test func aDrawingForAnotherComposerAddsNothing() async {
    let state = session()
    var elsewhere = state.taskIdentity
    elsewhere.visit += 1
    let store = TestStore(initialState: state) { SessionFeature() }
    await store.send(.composerAttachments(.drawingAdded(Self.copy(UUID(2)), from: elsewhere)))
  }

  private func sending(
    _ state: SessionFeature.State,
    upload: AsyncThrowingStream<OpenCodeUploadEvent, any Error>,
    sent: LockIsolated<[[OpenCodeOutgoingAttachment]]>
  ) -> TestStoreOf<SessionFeature> {
    let session = state.session
    return TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.uploadFile = { _, _, _, _ in upload }
      $0.openCodeClient.sendPrompt = { _, _, _, attachments, _, _, _ in sent.withValue { $0.append(attachments) } }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in session! }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
  }

  private let clip = ComposerStagedFile(
    id: UUID(9), name: "clip.mov", mime: "video/quicktime", size: 100,
    url: URL(filePath: "/nonexistent/ComposerFiles/\(UUID(9).uuidString)/clip.mov")
  )

  /// Add lands while Send waits on an upload: like a paste, it goes with that message.
  @Test func aDrawingWhileItsDraftWaitsToSendJoinsThatMessage() async {
    let state = session()
    let photo = state.pendingAttachments
    let (stream, upload) = AsyncThrowingStream<OpenCodeUploadEvent, any Error>.makeStream()
    let sent = LockIsolated<[[OpenCodeOutgoingAttachment]]>([])
    let store = sending(state, upload: stream, sent: sent)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.filesStaged([clip]))
    await store.send(.sendTapped) { $0.sendAfterUploads = .steer }

    store.exhaustivity = .on
    let drawing = Self.copy(UUID(2))
    await store.send(.composerAttachments(.drawingAdded(drawing, from: state.taskIdentity))) {
      $0.pendingAttachments.append(drawing)
    }

    store.exhaustivity = .off(showSkippedAssertions: false)
    upload.yield(.finished(path: "/tmp/opencode/uploads/u/clip.mov"))
    upload.finish()
    await store.receive(\.fileUploadFinished)
    await store.receive(\.deferredSendReady)
    await store.receive(\.promptAdmitted)
    await store.finish()
    #expect(sent.value == [photo + [drawing]])
  }

  @Test func aDrawingWhileTheComposerAnswersARequestAddsNothing() async {
    let state = session(answering: true)
    #expect(!state.takesPasteAttachments)
    let store = TestStore(initialState: state) { SessionFeature() }
    await store.send(.composerAttachments(.drawingAdded(Self.copy(UUID(2)), from: state.taskIdentity)))
  }
}
