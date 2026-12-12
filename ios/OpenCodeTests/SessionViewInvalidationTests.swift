import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// `SessionView`'s body is the whole screen: the composer riding the keyboard
/// up, and typing into it, must not run it frame by frame or key by key.
@MainActor
@Suite(.serialized)
struct SessionViewInvalidationTests {
  private func makeStore() -> StoreOf<SessionFeature> {
    let session = OpenCodeSession(
      id: "ses_invalidation",
      title: "Invalidation",
      projectID: "proj_1",
      directory: "/tmp/project",
      updatedAt: .now,
      model: nil
    )
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    return Store(initialState: SessionFeature.State(server: server, session: session)) {
      BindingReducer()
      // A keystroke runs the real draft pass: it reaches every piece of state
      // the composer's chrome observes. A stub that only set the draft kept
      // this test green while `SessionView` still redrew key by key.
      Reduce<SessionFeature.State, SessionFeature.Action> { state, action in
        guard case .autocomplete = action else { return .none }
        var passes = false
        return SessionFeature().reduceCallAndBindings(&state, action, &passes)
      }
    }
  }

  private func host(_ store: StoreOf<SessionFeature>, bridge: ComposerPlaygroundBridge) throws -> TestWindowHost<some View> {
    try TestWindowHost(SessionView(store: store).environment(\.composerPlaygroundBridge, bridge))
  }

  /// Lets real frames run for `seconds`, laying out after each.
  private func run(_ view: UIView, _ seconds: TimeInterval) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { frame(view) }
  }

  private func frame(_ view: UIView) {
    CATransaction.flush()
    RunLoop.main.run(until: Date().addingTimeInterval(0.004))
    view.layoutIfNeeded()
  }

  private func textView(in view: UIView) -> ImagePasteTextView? {
    if let field = view as? ImagePasteTextView { return field }
    for subview in view.subviews {
      if let field = textView(in: subview) { return field }
    }
    return nil
  }

  private func startWatching() {
    OnePickerPerfProbe.reset()
    ComposerTextPerfProbe.reset()
    OnePickerPerfProbe.isEnabled = true
    ComposerTextPerfProbe.isEnabled = true
  }

  private func stopWatching() {
    OnePickerPerfProbe.isEnabled = false
    ComposerTextPerfProbe.isEnabled = false
    OnePickerPerfProbe.reset()
    ComposerTextPerfProbe.reset()
  }

  /// The keyboard rising carries the composer up 336 pt over 30 frames: the
  /// orb's geometry and everything measured on the way update leaves, never
  /// `SessionView`'s body.
  @Test func keyboardRiseRunsSessionBodyAtMostTwice() throws {
    let store = makeStore()
    let bridge = ComposerPlaygroundBridge()
    let hosted = try host(store, bridge: bridge)
    let view = hosted.host.view!
    defer {
      stopWatching()
      textView(in: view)?.resignFirstResponder()
      hosted.close()
    }
    run(view, 0.5)
    bridge.send(.setFocus(true))
    // Focus expands the composer.
    run(view, 0.7)
    let field = try #require(textView(in: view))
    let restingY = field.convert(field.bounds, to: nil).minY

    startWatching()
    for step in 1...30 {
      let t = CGFloat(step) / 30
      hosted.host.additionalSafeAreaInsets.bottom = 336 * (1 - pow(1 - t, 3))
      frame(view)
    }
    run(view, 0.1)
    let evaluations = OnePickerPerfProbe.sessionBodyEvaluations
    stopWatching()

    let raisedY = field.convert(field.bounds, to: nil).minY
    #expect(restingY - raisedY > 300, "The composer rode the rise (\(restingY) → \(raisedY))")
    #expect(evaluations <= 2, "SessionView body evaluations across the rise: \(evaluations)")
  }

  /// After the first character, typing changes only the draft: neither
  /// `SessionView` nor the composer around the field redraws, the text's
  /// attributes are left alone, and each keystroke measures the text once.
  @Test func typingCharactersTwoThroughFiftyRedrawsNeitherSessionNorComposer() throws {
    let store = makeStore()
    let bridge = ComposerPlaygroundBridge()
    let hosted = try host(store, bridge: bridge)
    let view = hosted.host.view!
    defer {
      stopWatching()
      textView(in: view)?.resignFirstResponder()
      hosted.close()
    }
    run(view, 0.5)
    bridge.send(.setFocus(true))
    run(view, 0.7)
    let field = try #require(textView(in: view))
    if !field.isFirstResponder { _ = field.becomeFirstResponder() }

    // The first character fills the composer: Send lights up, the
    // placeholder goes. That one may redraw.
    field.insertText("T")
    run(view, 0.6)
    #expect(store.draft == "T")
    let oneLine = field.bounds.height

    let rest = "he quick brown fox jumps over the lazy dog, twice"
    #expect(rest.count == 49)
    startWatching()
    for character in rest {
      field.insertText(String(character))
      frame(view)
    }
    run(view, 0.6)
    let session = OnePickerPerfProbe.sessionBodyEvaluations
    let composer = OnePickerPerfProbe.composerEvaluations
    let stylings = ComposerTextPerfProbe.fullStylings
    let measurements = ComposerTextPerfProbe.measurements
    stopWatching()
    print("TYPING_PERF session=\(session) composer=\(composer) stylings=\(stylings) measurements=\(measurements)")

    #expect(store.draft == "T" + rest)
    #expect(field.text == "T" + rest)
    #expect(session == 0, "SessionView body evaluations while typing: \(session)")
    #expect(composer == 0, "Composer evaluations while typing: \(composer)")
    #expect(stylings == 0, "Whole-draft attribute rewrites while typing: \(stylings)")
    // One per keystroke (it ran 3 to 4 per keystroke).
    #expect(measurements <= rest.count, "Text measurements: \(measurements) for \(rest.count) keystrokes")
    // The draft wrapped: the field grew without its parents redrawing.
    #expect(field.bounds.height > oneLine + 10, "The field grew to two lines (\(oneLine) → \(field.bounds.height))")
  }

  /// Speaking while the mic is held or locked: each heard word changes the
  /// words the hold keeps for Send, which nothing draws until the recording
  /// ends, so neither `SessionView` nor the composer redraws word by word.
  @Test func heldDictationWordsRedrawNeitherSessionNorComposer() throws {
    // The hold's own state changes, without the recording's audio and
    // speech clients: locked, the words shown as the reducer shows them
    // (`DictationFeature.State.show`), and cancelled.
    let session = OpenCodeSession(
      id: "ses_dictation", title: "Dictation", projectID: "proj_1", directory: "/tmp/project", updatedAt: .now, model: nil
    )
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let store = Store(initialState: SessionFeature.State(server: server, session: session)) {
      Reduce<SessionFeature.State, SessionFeature.Action> { state, action in
        switch action {
        case .dictation(.micPressLocked):
          state.dictationHold = SessionFeature.State.DictationHold(text: "", isLocked: true)
        case let .dictation(.updated(transcript, _)):
          _ = state.dictation.show(transcript)
        case .dictation(.micPressCancelled):
          state.dictationHold = nil
        default:
          break
        }
        return .none
      }
    }
    let bridge = ComposerPlaygroundBridge()
    let hosted = try host(store, bridge: bridge)
    let view = hosted.host.view!
    defer {
      stopWatching()
      store.send(.micPressCancelled)
      run(view, 0.4)
      hosted.close()
    }
    run(view, 0.5)
    store.send(.micPressLocked)
    run(view, 0.6)

    startWatching()
    var words = ""
    for word in 1...30 {
      words += " word\(word)"
      store.send(.dictationUpdated(words))
      frame(view)
    }
    run(view, 0.1)
    let sessionBodies = OnePickerPerfProbe.sessionBodyEvaluations
    let composer = OnePickerPerfProbe.composerEvaluations
    stopWatching()
    #expect(store.dictationHold?.text == words, "The hold kept every word for Send")
    #expect(sessionBodies == 0, "SessionView body evaluations across 30 heard words: \(sessionBodies)")
    #expect(composer == 0, "Composer evaluations across 30 heard words: \(composer)")
  }

  /// What a session screen asked of PhotoKit, with Photos allowed.
  private struct PhotoReads {
    let reads = LockIsolated(0)
    let fetches = LockIsolated(0)
    let thumbnails = LockIsolated(0)
    let watches = LockIsolated(0)

    var client: PhotoLibraryClient {
      PhotoLibraryClient(
        access: { [reads] in
          reads.withValue { $0 += 1 }
          return .full
        },
        requestAccess: { .full },
        recent: { [fetches] _ in
          fetches.withValue { $0 += 1 }
          return [LibraryPhoto(id: "p1", created: nil, modified: nil)]
        },
        thumbnail: { [thumbnails] _, _, _, _ in
          thumbnails.withValue { $0 += 1 }
          return nil
        },
        imageData: { _ in nil },
        changes: { [watches] in
          watches.withValue { $0 += 1 }
          return AsyncStream { $0.finish() }
        },
        manageLimitedSelection: {}
      )
    }
  }

  /// Lets main-actor tasks the screen started run: a synchronous test holds
  /// the main queue, so `RunLoop` frames alone never reach them.
  private func settle() async {
    for _ in 0..<200 { await Task.yield() }
  }

  /// Mounts a session screen, checks it left Photos alone for half a
  /// second, runs `intent`, and checks that read the newest photos once.
  private func expectPhotosWaitFor(_ intent: (ComposerPlaygroundBridge, UIView) -> Void) async throws {
    let photos = PhotoReads()
    let store = makeStore()
    let bridge = ComposerPlaygroundBridge()
    let hosted = try TestWindowHost(
      SessionView(store: store)
        .environment(\.composerPlaygroundBridge, bridge)
        .environment(\.playgroundPhotoLibrary, photos.client)
    )
    let view = hosted.host.view!
    defer {
      textView(in: view)?.resignFirstResponder()
      // The menu draws in its own window, retired as the screen goes.
      hosted.window.rootViewController = nil
      run(view, 0.1)
      hosted.close()
      // The keys' last (hidden) frame stays behind for the next test.
      NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil, userInfo: [
        UIResponder.keyboardFrameEndUserInfoKey: CGRect.zero,
        UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
      ])
    }
    run(view, 0.5)
    await settle()
    #expect(photos.reads.value == 0, "Photos access reads at rest: \(photos.reads.value)")
    #expect(photos.fetches.value == 0, "Photo fetches at rest: \(photos.fetches.value)")
    #expect(photos.thumbnails.value == 0, "Thumbnail loads at rest: \(photos.thumbnails.value)")
    #expect(photos.watches.value == 0, "Library observers at rest: \(photos.watches.value)")

    intent(bridge, view)
    await settle()
    #expect(photos.fetches.value == 1, "Photo fetches once wanted: \(photos.fetches.value)")
    #expect(photos.watches.value == 1, "Library observers once wanted: \(photos.watches.value)")
  }

  /// Opening a session screen with Photos allowed reads nothing from
  /// PhotoKit (no 300-photo fetch, thumbnail warm-up or change observer)
  /// until the + menu opens; then it reads the newest photos once.
  @Test func sessionScreenLeavesPhotosAloneUntilThePlusMenu() async throws {
    try await expectPhotosWaitFor { bridge, view in
      bridge.send(.setAttachmentMenu(.menu))
      run(view, 0.4)
      bridge.send(.setAttachmentMenu(.closed))
      run(view, 0.4)
    }
  }

  /// Typing comes before most holds on +, so the composer's first focus
  /// reads them too, early enough for the hold's recent strip.
  @Test func firstComposerFocusReadsThePhotosOnce() async throws {
    try await expectPhotosWaitFor { bridge, view in
      bridge.send(.setFocus(true))
      run(view, 0.6)
      // The menu after it reads nothing more.
      bridge.send(.setAttachmentMenu(.menu))
      run(view, 0.4)
      bridge.send(.setAttachmentMenu(.closed))
      run(view, 0.4)
    }
  }
}
