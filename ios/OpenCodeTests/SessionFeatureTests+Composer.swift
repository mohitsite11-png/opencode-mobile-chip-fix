import AVFoundation
import ComposableArchitecture
import Foundation
import Speech
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
extension SessionFeatureTests {
  @Test
  func returnKeySubmitsInsteadOfInsertingNewline() async {
    @Shared(.returnKeySends) var returnKeySends = false
    $returnKeySends.withLock { $0 = true }
    defer { $returnKeySends.withLock { $0 = false } }
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.hasRenderedFirstContentFrame = true
    state.draft = "Ship it\n"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.returnKeyTapped) {
      $0.draft = "Ship it"
    }
    await store.receive(.sendTapped) {
      $0.optimisticPromptIDs = ["msg_00000000000100000000000000"]
      $0.draft = ""
      $0.items = [.userText(id: "msg_00000000000100000000000000", text: "Ship it")]
    }
  }

  @Test
  func returnKeyInsertsNewlineWhenReturnKeySendsIsOffAndSendButtonSubmits() async {
    @Shared(.returnKeySends) var returnKeySends
    #expect(!returnKeySends, "Return inserts a newline without opting into a setting")
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.hasRenderedFirstContentFrame = true
    state.draft = "Line one\n"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // With Return Key Sends off, Return leaves the newline in the draft.
    await store.send(.returnKeyTapped)
    #expect(store.state.draft == "Line one\n")
    #expect(store.state.items.isEmpty)

    await store.send(\.binding.draft, "Line one\nLine two") {
      $0.draft = "Line one\nLine two"
    }
    await store.send(.sendTapped) {
      $0.optimisticPromptIDs = ["msg_00000000000100000000000000"]
      $0.draft = ""
      $0.items = [.userText(id: "msg_00000000000100000000000000", text: "Line one\nLine two")]
    }
  }

  @Test(arguments: [true, false])
  func commandReturnAlwaysSubmitsRegardlessOfReturnKeySendsSetting(sendsOnReturn: Bool) async {
    @Shared(.returnKeySends) var returnKeySends = false
    $returnKeySends.withLock { $0 = sendsOnReturn }
    defer { $returnKeySends.withLock { $0 = false } }
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.hasRenderedFirstContentFrame = true
    state.draft = "First line\nSecond line"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.commandReturnTapped)
    await store.receive(.sendTapped) {
      $0.optimisticPromptIDs = ["msg_00000000000100000000000000"]
      $0.draft = ""
      $0.items = [.userText(id: "msg_00000000000100000000000000", text: "First line\nSecond line")]
    }

    // Empty draft: ⌘↩ is a no-op.
    await store.send(.commandReturnTapped)
    #expect(store.state.items.count == 1)
  }

  @Test
  func commandReturnDoesNothingDuringDictationOrPendingUploads() async {
    @Shared(.returnKeySends) var returnKeySends = false
    $returnKeySends.withLock { $0 = true }
    defer { $returnKeySends.withLock { $0 = false } }
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.draft = "Existing draft"
    state.dictationPhase = .recording
    state.dictationHold = .init(text: "Dictated words", isLocked: false)
    let store = TestStore(initialState: state) { SessionFeature() }

    // ⌘↩ while hold-to-dictate is active does nothing and leaves recording intact.
    await store.send(.commandReturnTapped)
    #expect(store.state.dictationPhase == .recording)
    #expect(store.state.dictationHold?.text == "Dictated words")
    #expect(store.state.items.isEmpty)

    // ⇧↩ during dictation is ignored so it never swallows the next Return after dictation ends.
    await store.send(.nonSendNewlineInserted("Existing draft\n"))
    #expect(store.state.nonSendNewlineDraft == nil)

    var afterDictationState = SessionFeature.State(server: server, session: session, cachedItems: [])
    afterDictationState.hasRenderedFirstContentFrame = true
    afterDictationState.draft = "Existing draft"
    afterDictationState.dictationPhase = .recording
    afterDictationState.dictationHold = .init(text: "Dictated words", isLocked: false)
    let afterDictationStore = TestStore(initialState: afterDictationState) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    afterDictationStore.exhaustivity = .off(showSkippedAssertions: false)
    await afterDictationStore.send(.nonSendNewlineInserted("Existing draft\n"))
    await afterDictationStore.send(.dictation(.micPressCancelled))
    await afterDictationStore.send(\.binding.draft, "Existing draft\n")
    await afterDictationStore.send(.returnKeyTapped)
    await afterDictationStore.receive(.sendTapped)
    #expect(afterDictationStore.state.items == [.userText(id: "msg_00000000000100000000000000", text: "Existing draft")])

    // ⌘↩ while waiting for uploads or with a failed attachment does nothing.
    let stagedFile = ComposerStagedFile(
      id: UUID(1),
      name: "clip.mov",
      mime: "video/quicktime",
      size: 100,
      url: URL(filePath: "/nonexistent/clip.mov")
    )
    var uploadState = SessionFeature.State(server: server, session: session, cachedItems: [])
    uploadState.draft = "Ready text"
    uploadState.pendingFiles = [ComposerFileAttachment(stagedFile)]
    uploadState.sendAfterUploads = .steer
    let uploadStore = TestStore(initialState: uploadState) { SessionFeature() }
    await uploadStore.send(.commandReturnTapped)
    #expect(uploadStore.state.items.isEmpty)

    var failedAttachment = ComposerFileAttachment(stagedFile)
    failedAttachment.status = .failed("Couldn’t upload")
    var failedFileState = SessionFeature.State(server: server, session: session, cachedItems: [])
    failedFileState.draft = "Ready text"
    failedFileState.pendingFiles = [failedAttachment]
    let failedFileStore = TestStore(initialState: failedFileState) { SessionFeature() }
    await failedFileStore.send(.commandReturnTapped)
    #expect(failedFileStore.state.items.isEmpty)
  }

  /// An IME composition (marked text) that wraps to a new line lands at once:
  /// holding the text mid-composition committed Japanese and Pinyin input
  /// where the line wrapped (#190). A send's clear commits the composition
  /// first, so nothing is left to land in a stale range (#186).
  @Test
  func aComposingLineLandsAtOnceAndASendsClearCommitsTheComposition() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 10))
    window.addSubview(view)
    window.makeKeyAndVisible()
    defer { view.removeFromSuperview(); window.isHidden = true }
    var currentText = "One"
    let input = ComposerTextInput(
      text: .init(get: { currentText }, set: { currentText = $0 }),
      isFocused: .constant(true),
      expanded: true,
      onImagePaste: { _ in }
    )
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)
    view.frame.size.height = input.measureSize(width: 300, uiView: view).height
    view.layoutIfNeeded()
    #expect(view.becomeFirstResponder())

    view.selectedRange = NSRange(location: 3, length: 0)
    view.setMarkedText(" " + String(repeating: "zhongwen", count: 8), selectedRange: NSRange(location: 65, length: 0))
    coordinator.textViewDidChange(view)
    #expect(view.markedTextRange != nil, "still composing")
    #expect(view.lineGrowthHeight == nil, "no hold while composing")

    // A send clears the draft while the composition is open.
    currentText = ""
    input.configure(view, coordinator: coordinator)
    #expect(view.markedTextRange == nil)
    #expect(view.text == "")
    #expect(currentText == "", "the committed words don't come back")
  }

  /// Paste is offered for a copied image without reading the pasteboard's
  /// items (`hasImages`), which raised the system "Allow Paste" alert whenever
  /// UIKit validated the edit menu or a key command.
  @Test
  func pasteIsOfferedForACopiedImageWithoutReadingThePasteboard() {
    let saved = UIPasteboard.general.items
    defer { UIPasteboard.general.items = saved }
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 40))
    UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }
    #expect(view.canPerformAction(#selector(UITextView.paste(_:)), withSender: nil))
  }

  /// A typed line grows the field on `ComposerTunables.lineGrowth`, its text
  /// held to the field's bottom frame by frame so the caret's line stays put;
  /// Reduce Motion takes the new height at once.
  @Test
  func aTypedLineRidesTheLineSpringHeldToTheFieldsBottom() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 10))
    window.addSubview(view)
    defer { view.removeFromSuperview() }
    var currentText = "One"
    let input = ComposerTextInput(
      text: .init(get: { currentText }, set: { currentText = $0 }),
      isFocused: .constant(false),
      expanded: true,
      onImagePaste: { _ in }
    )
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)
    let one = input.measureSize(width: 300, uiView: view).height
    view.frame.size.height = one
    view.layoutIfNeeded()

    view.text = "One\nTwo"
    coordinator.textViewDidChange(view)
    #expect(currentText == "One\nTwo")
    let two = input.fittedHeight(width: 300, uiView: view).height
    #expect(two > one + 10)
    #expect(view.lineGrowthHeight == two)
    // SwiftUI's spring takes the frame through every height in between.
    for height in [one, (one + two) / 2, two - 2] {
      view.frame.size.height = height
      view.layoutIfNeeded()
      #expect(abs(view.contentOffset.y - (two - height)) < 0.5, "held to the bottom at \(height)")
    }
    view.frame.size.height = two
    view.layoutIfNeeded()
    #expect(view.lineGrowthHeight == nil)
    #expect(abs(view.contentOffset.y) < 0.5)

    // Deleting the line shrinks it the same way.
    _ = input.measureSize(width: 300, uiView: view)
    view.text = "One"
    coordinator.textViewDidChange(view)
    #expect(view.lineGrowthHeight == one)
    view.layoutIfNeeded()
    #expect(abs(view.contentOffset.y - (one - two)) < 0.5)

    // Reduce Motion: the new height at once, the text at the top.
    view.frame.size.height = one
    view.layoutIfNeeded()
    coordinator.reduceMotion = true
    _ = input.measureSize(width: 300, uiView: view)
    view.text = "One\nTwo"
    coordinator.textViewDidChange(view)
    #expect(view.lineGrowthHeight == nil)
  }

  /// A send clears a multiline draft on a spring quicker than the list's
  /// arrival glide, the text held like a typed line's; Reduce Motion and a
  /// one-line draft clear at once.
  @Test
  func aSendsClearShrinksTheFieldAheadOfTheGlide() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 10))
    window.addSubview(view)
    defer { view.removeFromSuperview() }
    var currentText = "One"
    let input = ComposerTextInput(
      text: .init(get: { currentText }, set: { currentText = $0 }),
      isFocused: .constant(false),
      expanded: true,
      onImagePaste: { _ in }
    )
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)
    let one = input.measureSize(width: 300, uiView: view).height
    view.frame.size.height = one
    #expect(view.sendShrinkAnimation(reduceMotion: false) == nil)

    currentText = "One\nTwo\nThree"
    input.configure(view, coordinator: coordinator)
    let three = input.measureSize(width: 300, uiView: view).height
    view.frame.size.height = three
    view.layoutIfNeeded()
    #expect(three > one + 20)
    let shrink = Animation.spring(duration: 2 * .pi / (BottomSpring.arrivalOmega * ComposerTunables.sendShrinkSpeed.value), bounce: 0)
    #expect(view.sendShrinkAnimation(reduceMotion: false) == shrink)
    #expect(view.sendShrinkAnimation(reduceMotion: true) == nil)

    // Sent: the clear arrives in the send's animated update.
    currentText = ""
    input.configure(view, coordinator: coordinator, animatesHeight: true)
    #expect(view.text.isEmpty)
    #expect(view.lineGrowthHeight == one)
    view.frame.size.height = (one + three) / 2
    view.layoutIfNeeded()
    #expect(abs(view.contentOffset.y - (one - view.frame.height)) < 0.5, "held to the bottom")

    // Without an animation (Reduce Motion) it takes one line at once.
    currentText = "One\nTwo\nThree"
    input.configure(view, coordinator: coordinator)
    _ = input.measureSize(width: 300, uiView: view)
    currentText = ""
    input.configure(view, coordinator: coordinator)
    #expect(view.lineGrowthHeight == nil)
  }

  /// Growing for a word wrapped off an earlier line keeps the caret's line
  /// below the field's top edge: the hold follows the selection, not the
  /// bottom.
  @Test
  func lineGrowthKeepsAnEarlierCaretLineInView() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 10))
    window.addSubview(view)
    defer { view.removeFromSuperview() }
    var currentText = "One\nTwo"
    let input = ComposerTextInput(
      text: .init(get: { currentText }, set: { currentText = $0 }),
      isFocused: .constant(false),
      expanded: true,
      onImagePaste: { _ in }
    )
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)
    let two = input.measureSize(width: 300, uiView: view).height
    view.frame.size.height = two
    view.layoutIfNeeded()

    // Typing at the start of the first line wraps its last word.
    view.text = "A few words typed in front wrap the first line One\nTwo"
    view.selectedRange = NSRange(location: 3, length: 0)
    coordinator.textViewDidChange(view)
    let three = input.fittedHeight(width: 300, uiView: view).height
    #expect(three > two + 10)
    #expect(view.lineGrowthHeight == three)
    let caret = view.caretRect(for: view.selectedTextRange!.end)
    for height in [two, (two + three) / 2, three - 2] {
      view.frame.size.height = height
      view.layoutIfNeeded()
      // Its line's top no nearer the top edge than its padding.
      let lineTop = caret.midY - ImagePasteTextView.lineHeight(of: view.font!) / 2
      #expect(lineTop - view.contentOffset.y >= view.textContainerInset.top - 0.5, "caret's line in view at \(height)")
    }

    // A caret on the last line still holds to the bottom.
    view.frame.size.height = three
    view.layoutIfNeeded()
    _ = input.measureSize(width: 300, uiView: view)
    view.text += "\nFour"
    coordinator.textViewDidChange(view)
    let four = input.fittedHeight(width: 300, uiView: view).height
    view.frame.size.height = (three + four) / 2
    view.layoutIfNeeded()
    #expect(abs(view.contentOffset.y - (four - view.frame.height)) < 0.5)
  }

  @Test
  func composerTextViewReturnKeyTypeHardwareShortcutsAndPaste() {
    let view = ImagePasteTextView()
    var currentText = "Hello"
    var isFocused = false
    var commandReturnCount = 0
    var nonSendNewlines: [String] = []
    var longPastes: [String] = []

    let input = ComposerTextInput(
      text: .init(get: { currentText }, set: { currentText = $0 }),
      isFocused: .init(get: { isFocused }, set: { isFocused = $0 }),
      expanded: true,
      onImagePaste: { _ in },
      onLongTextPaste: { longPastes.append($0) },
      onCommandReturn: { commandReturnCount += 1 },
      onNonSendNewline: { nonSendNewlines.append($0) }
    )
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)
    #expect(view.returnKeyType == .default)
    var inputOn = input
    inputOn.returnKeySends = true
    inputOn.configure(view, coordinator: coordinator)
    #expect(view.returnKeyType == .send)
    #expect(view.text == "Hello")

    // Flipping Return Key Sends off switches returnKeyType to .default.
    var inputOff = inputOn
    inputOff.returnKeySends = false
    inputOff.configure(view, coordinator: coordinator)
    #expect(view.returnKeyType == .default)

    // Hardware key commands expose ⌘↩ and ⇧↩ with priority over system behavior.
    let commands = view.keyCommands ?? []
    let cmdReturn = commands.first { $0.input == "\r" && $0.modifierFlags == .command }
    let shiftReturn = commands.first { $0.input == "\r" && $0.modifierFlags == .shift }
    #expect(cmdReturn?.wantsPriorityOverSystemBehavior == true)
    #expect(shiftReturn?.wantsPriorityOverSystemBehavior == true)

    // ⌘↩ invokes commandReturnHandler without inserting a newline.
    view.handleCommandReturn(nil)
    #expect(commandReturnCount == 1)
    #expect(currentText == "Hello")

    // ⇧↩ inserts a newline and reports the non-send newline draft before updating text.
    view.selectedRange = NSRange(location: (view.text as NSString).length, length: 0)
    view.handleShiftReturn(nil)
    #expect(currentText == "Hello\n")
    #expect(nonSendNewlines == ["Hello\n"])

    // Pasting a single newline or multi-line text inserts without triggering Return-to-send.
    view.pasteText("\n")
    #expect(currentText == "Hello\n\n")
    #expect(nonSendNewlines == ["Hello\n", "Hello\n\n"])

    view.pasteText("Second line\nThird line")
    #expect(currentText == "Hello\n\nSecond line\nThird line")
    #expect(nonSendNewlines.count == 2)
    #expect(longPastes.isEmpty)
  }

  @Test
  func dictationStreamsIntoDraftAfterTypedText() async {
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.draft = "Fix"
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      // Stopping finalizes: the engine delivers its last transcript, then
      // the stream ends — mirroring finalizeAndFinishThroughEndOfInput.
      $0.dictation.stop = { _ in
        feed.yield("the spinner ring!")
        feed.finish()
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micTapped) {
      $0.dictationPhase = .preparing
    }
    await store.receive(.dictationReady) {
      $0.dictationPhase = .recording
    }
    feed.yield("the spinner")
    await store.receive(.dictationUpdated("the spinner")) {
      $0.draft = "Fix the spinner"
    }
    feed.yield("the spinner ring")
    await store.receive(.dictationUpdated("the spinner ring")) {
      $0.draft = "Fix the spinner ring"
    }
    // An intentional stop keeps the stream alive: the finalized transcript
    // (often the only accurate one) still lands in the draft.
    await store.send(.micTapped) {
      $0.dictationPhase = .finishing(send: nil)
    }
    await store.receive(.dictationUpdated("the spinner ring!")) {
      $0.draft = "Fix the spinner ring!"
    }
    await store.receive(.dictationStopped(errorMessage: nil)) {
      $0.dictationPhase = .idle
    }
    // Late results after teardown must not clobber the draft.
    await store.send(.dictationUpdated("ghost"))
    #expect(store.state.draft == "Fix the spinner ring!")
  }

  @Test
  func micRetapWhileFinishingIsIgnored() async {
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      // Engine finalizes slowly; the final transcript arrives later.
      $0.dictation.stop = { _ in}
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micTapped) {
      $0.dictationPhase = .preparing
    }
    await store.receive(.dictationReady) {
      $0.dictationPhase = .recording
    }
    await store.send(.micTapped) {
      $0.dictationPhase = .finishing(send: nil)
    }
    // A double-tap on stop must not restart dictation mid-teardown.
    await store.send(.micTapped)
    #expect(store.state.isDictating == false)

    feed.yield("final words")
    await store.receive(.dictationUpdated("final words")) {
      $0.draft = "final words"
    }
    feed.finish()
    await store.receive(.dictationStopped(errorMessage: nil)) {
      $0.dictationPhase = .idle
    }
  }

  /// Send Report? waits out dictation and a call on its bar, then returns:
  /// hiding it never touches the pending report.
  @Test
  func sendingWhileDictatingStopsTheMic() async {
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.hasRenderedFirstContentFrame = true
    state.draft = "Deploy"
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in feed.finish() }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micTapped) {
      $0.dictationPhase = .preparing
    }
    await store.send(.sendTapped) {
      $0.optimisticPromptIDs = ["msg_00000000000100000000000000"]
      $0.dictationPhase = .idle
      $0.draft = ""
    }
    #expect(store.state.items == [.userText(id: "msg_00000000000100000000000000", text: "Deploy")])
  }
}
