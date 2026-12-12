import ComposableArchitecture
import SwiftUI
import Testing
@testable import OpenCode

@MainActor
struct ComposerTextSyncTests {
  @Test
  func choosingASuggestionAtTheEndPlacesTheCaretAfterTheChip() async {
    let fixture = ComposerAutocompleteTests()
    let store = fixture.makeStore(configureState: {
      $0.draft = "@kit"
      $0.autocomplete.activeTrigger = .init(mode: .mention, query: "kit", key: "at:0", utf16Start: 0, utf16End: 4)
      $0.autocomplete.rows = [.skill(fixture.sampleSkills[0])]
      $0.autocomplete.selectedRowID = "skill:kit-motion"
    })
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 80))
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
    window.addSubview(view)
    window.makeKeyAndVisible()
    defer { view.resignFirstResponder(); view.removeFromSuperview(); window.isHidden = true }
    let bridge = ComposerAutocompleteTextBridge()
    bridge.isEnabled = true
    let input = ComposerTextInput(
      text: .constant(store.state.draft), currentText: { store.state.draft },
      isFocused: .constant(true), expanded: true, onImagePaste: { _ in }, autocompleteBridge: bridge
    )
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)
    #expect(view.becomeFirstResponder())
    view.selectedRange = NSRange(location: 4, length: 0)

    let chip = fixture.chip(0, .skill(fixture.sampleSkills[0]))
    await store.send(.autocomplete(.confirmSelection)) {
      $0.draft = "@kit-motion "
      $0.autocomplete.chips = [chip]
      $0.autocomplete.chooseGeneration = 1
      $0.autocomplete.lastChosenChip = chip
      $0.autocomplete.lastChosenRowID = "skill:kit-motion"
      $0.autocomplete.closePopover()
    }
    #expect(store.state.autocomplete.caretUTF16Offset == nil, "nil means end, not preserve")
    bridge.caretUTF16Offset = store.state.autocomplete.caretUTF16Offset
    bridge.chips = store.state.autocomplete.chips
    input.configure(view, coordinator: coordinator)
    #expect(view.selectedRange == NSRange(location: 12, length: 0))
    view.insertText("x")
    #expect(view.text == "@kit-motion x")
  }

  @Test
  func dictationIntoAFocusedComposerPlacesTheCaretAfterTheInsertedWords() {
    let fixture = ComposerAutocompleteTests()
    var state = SessionFeature.State(server: fixture.server, session: fixture.session, cachedItems: [])
    state.draft = "Existing draft"
    state.dictationPhase = .recording
    state.dictationBase = "Existing draft "
    state.autocomplete.setCaret(offset: 3, draftLength: (state.draft as NSString).length)
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 80))
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
    window.addSubview(view)
    window.makeKeyAndVisible()
    defer { view.resignFirstResponder(); view.removeFromSuperview(); window.isHidden = true }
    let bridge = ComposerAutocompleteTextBridge()
    bridge.isEnabled = true
    bridge.caretUTF16Offset = state.autocomplete.caretUTF16Offset
    let input = ComposerTextInput(
      text: .init(get: { state.draft }, set: { state.draft = $0 }), currentText: { state.draft },
      isFocused: .constant(true), expanded: true, onImagePaste: { _ in }, autocompleteBridge: bridge
    )
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)
    #expect(view.becomeFirstResponder())
    view.selectedRange = NSRange(location: 3, length: 0)

    state.showDictation("dictated words")
    #expect(state.composerFocusRequest == 0)
    #expect(state.autocomplete.caretUTF16Offset == nil)
    bridge.caretUTF16Offset = state.autocomplete.caretUTF16Offset
    input.configure(view, coordinator: coordinator)
    #expect(view.text == "Existing draft dictated words")
    #expect(view.selectedRange == NSRange(location: 29, length: 0))
    view.insertText("!")
    #expect(view.text == "Existing draft dictated words!")
  }

  @Test(arguments: [false, true])
  func replacingAMiddleWordSurvivesALaggingLayoutSnapshot(autocomplete: Bool) {
    var presented = "the quick brown fox"
    var published = presented
    let bridge = ComposerAutocompleteTextBridge()
    bridge.isEnabled = autocomplete
    let input = ComposerTextInput(
      text: .init(get: { presented }, set: { published = $0 }),
      currentText: { published },
      isFocused: .constant(false),
      expanded: true,
      onImagePaste: { _ in },
      autocompleteBridge: autocomplete ? bridge : nil
    )
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 160, height: 80))
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)

    // Double-tapping "quick" selects this UTF-16 range. UIKit replaces it
    // before SwiftUI has delivered the binding's new snapshot to layout.
    view.selectedRange = NSRange(location: 4, length: 5)
    view.insertText("s")
    #expect(published == "the s brown fox")
    _ = input.measureSize(width: 160, uiView: view, animatesHeight: true)
    input.configure(view, coordinator: coordinator)
    #expect(view.text == "the s brown fox")
    #expect(view.selectedRange == NSRange(location: 5, length: 0))

    presented = published
    input.configure(view, coordinator: coordinator)
    view.insertText("low")
    #expect(view.text == "the slow brown fox")
    #expect(published == "the slow brown fox")
    #expect(view.selectedRange == NSRange(location: 8, length: 0))

    // A still-retained layout snapshot cannot undo a later edit either.
    _ = input.measureSize(width: 160, uiView: view)
    #expect(view.text == "the slow brown fox")
    #expect(view.selectedRange == NSRange(location: 8, length: 0))

    // Real reducer replacements, including returning to an earlier value,
    // still apply; we don't blacklist strings that were once typed.
    published = "the quick brown fox"
    input.configure(view, coordinator: coordinator)
    #expect(view.text == published)
    published = ""
    input.configure(view, coordinator: coordinator)
    #expect(view.text.isEmpty)
    #expect(view.selectedRange == NSRange(location: 0, length: 0))
  }

  @Test
  func layoutReenteringBeforeTheBindingCommitsCannotOverwriteTheEdit() {
    var draft = "the quick brown fox"
    var reenter: (() -> Void)?
    let input = ComposerTextInput(
      text: .init(get: { draft }, set: { newText in
        reenter?()
        draft = newText
      }),
      currentText: { draft },
      isFocused: .constant(false),
      expanded: true,
      onImagePaste: { _ in }
    )
    let view = ImagePasteTextView()
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)
    reenter = { _ = input.measureSize(width: 160, uiView: view, animatesHeight: true) }
    view.selectedRange = NSRange(location: 4, length: 5)
    view.insertText("s")
    view.insertText("low")
    #expect(view.text == "the slow brown fox")
    #expect(draft == "the slow brown fox")
    #expect(view.selectedRange == NSRange(location: 8, length: 0))
  }

  @Test
  func focusedProgrammaticChangesPreserveAndClampSelectionUnlessFocusWasRequested() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 80))
    window.addSubview(view)
    window.makeKeyAndVisible()
    defer {
      view.resignFirstResponder()
      view.removeFromSuperview()
      window.isHidden = true
    }
    var draft = "🐈 quick brown fox"
    var input = ComposerTextInput(
      text: .init(get: { draft }, set: { draft = $0 }),
      currentText: { draft },
      isFocused: .constant(true),
      expanded: true,
      onImagePaste: { _ in }
    )
    let coordinator = input.makeCoordinator()
    view.delegate = coordinator
    input.configure(view, coordinator: coordinator)
    #expect(view.becomeFirstResponder())
    view.selectedRange = NSRange(location: 3, length: 5)

    // Echoing equal text does not collapse a selection, even with an old
    // autocomplete caret value (a selection is represented there as zero).
    let bridge = ComposerAutocompleteTextBridge()
    bridge.isEnabled = true
    bridge.caretUTF16Offset = 0
    input.autocompleteBridge = bridge
    input.configure(view, coordinator: coordinator)
    #expect(view.selectedRange == NSRange(location: 3, length: 5))
    input.autocompleteBridge = nil

    draft += "!"
    input.configure(view, coordinator: coordinator)
    #expect(view.selectedRange == NSRange(location: 3, length: 5))
    #expect(!view.pinsToEnd)
    draft = "🐈 hi"
    input.configure(view, coordinator: coordinator)
    #expect(view.selectedRange == NSRange(location: 3, length: 2))
    draft = "🐈"
    input.configure(view, coordinator: coordinator)
    #expect(view.selectedRange == NSRange(location: 2, length: 0))

    // Quote/restore's explicit focus request places the caret at the end.
    draft = "Quoted text"
    input.autocompleteBridge = bridge
    input.focusRequest += 1
    input.configure(view, coordinator: coordinator)
    #expect(view.selectedRange == NSRange(location: 11, length: 0))
    #expect(view.pinsToEnd)
  }
}
