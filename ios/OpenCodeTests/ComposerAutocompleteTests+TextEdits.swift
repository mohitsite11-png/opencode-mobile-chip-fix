import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A keystroke's single action and the draft's shape (perf audit finding 6).
extension ComposerAutocompleteTests {
  /// A keystroke is one action (`textEdited`): the draft and the caret it
  /// left land in one pass, exactly as the binding and `caretChanged` did.
  @Test func aTypedEditAndItsCaretLandInOnePassAsTheBindingAndCaretDid() async {
    func seeded() -> TestStoreOf<SessionFeature> {
      makeStore(exhaustive: false, configureState: {
        $0.autocomplete.loadedCatalogDirectoryKey = session.directory
        $0.autocomplete.skills = sampleSkills
      }, configureDependencies: {
        $0.continuousClock = TestClock()
        $0.openCodeClient.findFiles = { _, _, _, _ in [] }
      })
    }
    let apart = seeded()
    await apart.send(\.binding.draft, "hello @kit world")
    await apart.send(.autocomplete(.caretChanged(10)))
    let together = seeded()
    await together.send(.autocomplete(.textEdited("hello @kit world", caret: .moved(10))))
    #expect(together.state.draft == "hello @kit world")
    #expect(together.state.draftShape == .init("hello @kit world"))
    #expect(together.state.autocomplete == apart.state.autocomplete)
    #expect(together.state.autocomplete.activeTrigger?.query == "kit")

    // Typing on at the end moves the caret with the draft: no caret update.
    let plainApart = seeded()
    await plainApart.send(\.binding.draft, "hi")
    let plain = seeded()
    await plain.send(.autocomplete(.textEdited("hi", caret: .unchanged)))
    #expect(plain.state.autocomplete == plainApart.state.autocomplete)
    #expect(plain.state.draftShape.hasText)
    await apart.skipInFlightEffects()
    await together.skipInFlightEffects()
  }

  /// The draft's shape changes only when it fills or empties, or turns blank.
  @Test func draftShapeFollowsEmptinessAndBlankness() {
    #expect(SessionFeature.State.DraftShape("") == .init())
    #expect(SessionFeature.State.DraftShape(" \n\t") == { var shape = SessionFeature.State.DraftShape(); shape.isEmpty = false; return shape }())
    #expect(SessionFeature.State.DraftShape("a").hasText)
    #expect(SessionFeature.State.DraftShape("\u{00A0}x\u{2003}").hasText)
    #expect(!SessionFeature.State.DraftShape("\u{00A0}\u{2003}").hasText, "Like trimming whitespace and newlines")
  }
}
