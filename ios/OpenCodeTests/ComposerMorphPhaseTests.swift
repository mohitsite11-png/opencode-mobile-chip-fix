import Testing
@testable import OpenCode

@MainActor
struct ComposerMorphPhaseTests {
  /// p282: a fold waiting for its next turn is dropped when the morph opens or
  /// closes another way. Its flag must go with it: left set, the morph stays
  /// open but never `isOpening`, so Back and every close guard bail.
  @Test func openingOrClosingAnotherWayClearsAPendingFold() {
    let morph = ComposerMorph()
    morph.open()
    morph.launchThenFold(Motion.panelClose.animation(reduceMotion: false), reduceMotion: true, launch: {}, edge: { nil })
    #expect(morph.foldPending)
    morph.open()
    #expect(!morph.foldPending)
    #expect(morph.isOpening)

    morph.launchThenFold(Motion.panelClose.animation(reduceMotion: false), reduceMotion: true, launch: {}, edge: { nil })
    morph.close(reduceMotion: true)
    #expect(!morph.foldPending)
    #expect(morph.phase == .closing)
  }

  /// The photo sheet's host hands the menu back from this, so it runs while
  /// the morph is still drawn, and only for the fold that's still current.
  @Test func launchThenFoldReportsLandingWhileClosingUnlessItReopened() async throws {
    let close = Motion.panelClose.animation(reduceMotion: false)
    let morph = ComposerMorph()
    morph.open()
    var landedIn: ComposerMorph.Phase?
    morph.launchThenFold(close, reduceMotion: true, launch: {}, edge: { nil }, landed: { landedIn = morph.phase })
    for _ in 0..<100 where landedIn == nil { try await Task.sleep(for: .milliseconds(10)) }
    #expect(landedIn == .closing)

    let reopened = ComposerMorph()
    reopened.open()
    var landed = false
    reopened.launchThenFold(close, reduceMotion: true, launch: {}, edge: { nil }, landed: { landed = true })
    reopened.open()
    try await Task.sleep(for: .milliseconds(100))
    #expect(!landed)
    #expect(reopened.isOpen)
  }
}
