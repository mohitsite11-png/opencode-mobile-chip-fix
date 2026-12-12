import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

/// The rendered window (`visibleLimit`) lets go of paged history once a
/// reader is back at the end, so later updates work on a screen or two of
/// rows rather than everything paged through.
@MainActor
struct SessionWindowTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_window_reset", title: "Window", projectID: "p", directory: "/p", updatedAt: .distantPast)

  private func messages(_ count: Int) -> [OpenCodeTranscriptItem] {
    (0..<count).map { .userText(id: "m\($0)", text: "Message \($0)") }
  }

  /// A reader who paged 200 rows in and browsed back to the end keeps every
  /// row through the glide, then settles to the base window.
  private func pagedState(_ count: Int = 200) -> SessionFeature.State {
    var state = SessionFeature.State(server: server, session: session, cachedItems: messages(count))
    state.hasRenderedFirstContentFrame = true
    state.visibleLimit = count
    state.browsingWindowStartID = "m0"
    return state
  }

  @Test func returningToTheEndSettlesToTheBaseWindowAfterTheGlide() async {
    let clock = TestClock()
    let store = TestStore(initialState: pagedState()) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.windowReset = true
    }
    await store.send(.transcriptBrowsingChanged(false)) {
      // The glide keeps every row it passes: nothing leaves the top yet.
      $0.browsingWindowStartID = nil
    }
    #expect(store.state.visibleItems.count == 200)
    await clock.advance(by: SessionFeature.windowResetDelay - .milliseconds(1))
    await clock.advance(by: .milliseconds(1))
    await store.receive(\.renderedWindowSettled) {
      $0.visibleLimit = SessionFeature.settledWindowEntries
    }
    #expect(store.state.visibleItems.map(\.id) == (200 - SessionFeature.settledWindowEntries..<200).map { "m\($0)" })
    #expect(store.state.hasEarlierItems, "The rows let go of page back in from memory")
  }

  @Test func browsingAgainBeforeTheWindowSettlesKeepsItWhole() async {
    let clock = TestClock()
    let store = TestStore(initialState: pagedState()) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.windowReset = true
    }
    await store.send(.transcriptBrowsingChanged(false)) { $0.browsingWindowStartID = nil }
    await clock.advance(by: .seconds(1))
    await store.send(.transcriptBrowsingChanged(true)) { $0.browsingWindowStartID = "m0" }
    await clock.advance(by: .seconds(5))
    #expect(store.state.visibleLimit == 200)
  }

  @Test func aSendFromHistorySettlesTheWindowToo() async {
    let clock = TestClock()
    var state = pagedState()
    state.draft = "Hello"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.windowReset = true
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(60)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    #expect(store.state.browsingWindowStartID == nil)
    #expect(store.state.visibleLimit >= 200)
    await clock.advance(by: SessionFeature.windowResetDelay)
    await store.receive(\.renderedWindowSettled)
    #expect(store.state.visibleLimit == SessionFeature.settledWindowEntries)
    #expect(store.state.visibleItems.last?.id == store.state.items.last?.id)
    await store.skipInFlightEffects()
  }

  @Test func settledWindowKeepsWholeEntriesAndTheNewDivider() {
    var state = SessionFeature.State(server: server, session: session, cachedItems: messages(100))
    state.hasRenderedFirstContentFrame = true
    #expect(state.settledVisibleLimit == SessionFeature.settledWindowEntries)
    // A tool group is one row however many tools it holds.
    let tools = (0..<50).map { OpenCodeTranscriptItem.tool(id: "t\($0)", call: .test(callID: "c\($0)", name: "read")) }
    state.items = messages(60) + tools
    #expect(state.settledVisibleLimit == 50 + SessionFeature.settledWindowEntries - 1)
    #expect(TranscriptEntry.entryStart(at: state.items.count - state.settledVisibleLimit, in: state.items)
      == state.items.count - state.settledVisibleLimit)
    // The New divider and the row above it stay.
    state.items = messages(100)
    state.newMessages = NewMessagesMark(itemID: "m10", generation: 1)
    #expect(state.settledVisibleLimit == 91)
  }

  /// After Revert to Here the undone turns stay folded: the window keeps
  /// the boundary and spends its entries above it.
  @Test func settledWindowKeepsRevertToHeresBoundary() {
    var reverted = session
    reverted.revertMessageID = "m80"
    var state = SessionFeature.State(server: server, session: reverted, cachedItems: messages(100))
    state.hasRenderedFirstContentFrame = true
    state.visibleLimit = state.settledVisibleLimit
    #expect(state.visibleLimit == 100 - (80 - SessionFeature.settledWindowEntries))
    guard case .undone = state.visibleItems.last else {
      Issue.record("The undone turns came back: \(state.visibleItems.suffix(3).map(\.id))")
      return
    }
    #expect(state.visibleItems.dropLast().last?.id == "m79")
  }

  /// The reset never cuts the turn on screen: a reply's Copy and link
  /// previews are built from the whole turn. A very long turn stays bounded.
  @Test func settledWindowKeepsTheBottomTurnWhole() {
    let replies = { (count: Int) in
      (0..<count).map { OpenCodeTranscriptItem.assistantMarkdown(id: "msg_r-text-\($0)", blocks: []) }
    }
    var state = SessionFeature.State(server: server, session: session, cachedItems: messages(10) + [.userText(id: "p", text: "Go")] + replies(60))
    state.hasRenderedFirstContentFrame = true
    state.visibleLimit = state.settledVisibleLimit
    #expect(state.visibleItems.first?.id == "p")

    state.items = [.userText(id: "p", text: "Go")] + replies(200)
    #expect(state.settledVisibleLimit == SessionFeature.settledWindowCap)
  }

  /// Paging back in while the window would settle is browsing: it doesn't settle.
  @Test func pagingBackInCancelsTheSettle() async {
    let clock = TestClock()
    var state = SessionFeature.State(server: server, session: session, cachedItems: messages(200))
    state.hasRenderedFirstContentFrame = true
    state.visibleLimit = 100
    state.browsingWindowStartID = "m100"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.windowReset = true
    }
    await store.send(.transcriptBrowsingChanged(false)) { $0.browsingWindowStartID = nil }
    await store.send(.showEarlierTapped) { $0.visibleLimit = 140 }
    await clock.advance(by: .seconds(10))
  }

  @Test func aWindowAlreadySmallIsLeftAlone() async {
    let clock = TestClock()
    var state = SessionFeature.State(server: server, session: session, cachedItems: messages(30))
    state.hasRenderedFirstContentFrame = true
    state.browsingWindowStartID = "m10"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.windowReset = true
    }
    // At the base window, nothing is scheduled.
    await store.send(.transcriptBrowsingChanged(false)) { $0.browsingWindowStartID = nil }
  }

  /// The reset only takes rows off above a following reader: the rows on
  /// screen stay exactly where they are (0 pt) and the end stays the end.
  @Test func lettingGoOfRowsAboveAFollowingReaderMovesNothingOnScreen() throws {
    let count = 120
    let (controller, configuration, list, window) = try makeTranscriptListHarness(id: "window-reset", count: count)
    defer { window.isHidden = true }
    controller.view.layoutIfNeeded()
    let bottom = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
    #expect(abs(list.contentOffset.y - bottom) <= 0.5, "Opens following at the end")

    func onScreen() -> [CGFloat] {
      let last = list.numberOfItems(inSection: 0) - 1
      return (max(0, last - 8)...last).compactMap { item in
        list.layoutAttributesForItem(at: IndexPath(item: item, section: 0)).map { $0.frame.minY - list.contentOffset.y }
      }
    }
    let before = onScreen()
    let items = (0..<count).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    var settled = configuration
    settled.entries = TranscriptEntry.build(from: Array(items.suffix(SessionFeature.settledWindowEntries)))
    settled.hasEarlierItems = true
    controller.update(configuration: settled, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    controller.view.layoutIfNeeded()
    let after = onScreen()
    #expect(before.count == after.count)
    for (old, new) in zip(before, after) {
      #expect(abs(old - new) <= 0.01, "A row on screen moved \(new - old) pt")
    }
    let end = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
    #expect(abs(list.contentOffset.y - end) <= 0.5, "Still on the end")
  }
}
