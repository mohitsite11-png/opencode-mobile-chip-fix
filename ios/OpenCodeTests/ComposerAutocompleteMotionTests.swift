import CoreGraphics
import Foundation
import Testing
@testable import OpenCode

/// OC-474: search results swap near-instantly and retarget instead of
/// queueing; a drag through the list scrolls and never picks a row.
struct ComposerAutocompleteMotionTests {
  private let width: CGFloat = 360
  private let dt: CGFloat = 1.0 / 120.0

  private func skill(_ name: String) -> AutocompleteItem {
    .skill(OpenCodeAutocompleteSkill(id: name, name: name, description: nil))
  }

  private func sync(_ simulation: inout AutocompleteSimulation, _ items: [AutocompleteItem], query: String) {
    simulation.sync(
      isOpen: true,
      mode: .mention,
      query: query,
      key: "at:0",
      items: items,
      selectedRowID: nil,
      userMoved: false,
      composerWidth: width
    )
  }

  private func settle(_ simulation: inout AutocompleteSimulation, seconds: Double) {
    for _ in 0..<Int((seconds / Double(dt)).rounded()) {
      simulation.step(dt: dt, composerWidth: width)
    }
  }

  // MARK: - Search motion

  @Test
  func searchUpdatesCommitAtOnceAndSettleOnTheCollapseRole() {
    var simulation = AutocompleteSimulation(params: AutocompleteParameters())
    let all = ["kit-motion", "puckett", "plain-prose", "effect", "solidjs"].map(skill)
    sync(&simulation, all, query: "")
    settle(&simulation, seconds: 1)

    sync(&simulation, [all[1], all[2]], query: "p")
    #expect(simulation.pendingCommitAt == nil, "A keystroke's results commit at once, never queued")
    #expect(simulation.rows.filter(\.isEntering).map(\.id) == [all[1].id, all[2].id])

    // Typing stays crisp: the reflow is `Motion.collapse`, settled within twice its duration.
    settle(&simulation, seconds: 2 * Motion.collapse.curve().duration)
    let frame = simulation.frame(composerWidth: width)
    #expect(abs(frame.listHeight - 80) < 1, "Height settles to 2 rows on the collapse role: \(frame.listHeight)")
    #expect(frame.rows.allSatisfy { $0.blur == 0 && $0.scale == 1 }, "Search rows never blur or scale")
  }

  @Test
  func resultsArrivingMidAnimationRetargetInsteadOfQueueing() {
    var simulation = AutocompleteSimulation(params: AutocompleteParameters())
    let all = ["kit-motion", "puckett", "plain-prose", "effect", "solidjs"].map(skill)
    sync(&simulation, all, query: "")
    settle(&simulation, seconds: 1)

    sync(&simulation, [all[1], all[2]], query: "p")
    settle(&simulation, seconds: 0.03)
    let midHeight = simulation.frame(composerWidth: width).listHeight
    sync(&simulation, [all[1]], query: "pu")
    #expect(simulation.pendingCommitAt == nil)
    #expect(simulation.rows.filter(\.isEntering).map(\.id) == [all[1].id])
    let afterRetarget = simulation.frame(composerWidth: width).listHeight
    #expect(abs(afterRetarget - midHeight) < 1.5, "Retargeting never jumps the height")

    var previous = afterRetarget
    for _ in 0..<Int((2 * Motion.collapse.curve().duration / Double(dt)).rounded(.up)) {
      simulation.step(dt: dt, composerWidth: width)
      let height = simulation.frame(composerWidth: width).listHeight
      #expect(height <= previous + 0.01, "Height eases straight to the new target with no overshoot")
      previous = height
    }
    #expect(abs(previous - 40) < 1)
  }

  @Test
  func unchangedRowsKeepTheirIdentityAndDoNotReanimate() {
    var simulation = AutocompleteSimulation(params: AutocompleteParameters())
    let all = ["kit-motion", "puckett", "plain-prose"].map(skill)
    sync(&simulation, all, query: "")
    settle(&simulation, seconds: 1)
    let kept = simulation.rows.first { $0.id == all[0].id }

    sync(&simulation, [all[0], all[2]], query: "e")
    let after = simulation.rows.first { $0.id == all[0].id }
    #expect(after?.p.x == kept?.p.x && after?.p.t == 1, "A row that stays never fades again")
    #expect(after?.slot.x == kept?.slot.x && after?.slot.t == 1, "A row that stays never reopens its slot")
    #expect(after?.dy.x == 0 && after?.dy.t == 0, "A row that keeps its slot never glides")
  }

  @Test
  func reduceMotionSnapsHeightAndRowsOnSearch() {
    var simulation = AutocompleteSimulation(params: AutocompleteParameters(reducedMotion: true))
    let all = ["kit-motion", "puckett", "plain-prose", "effect"].map(skill)
    sync(&simulation, all, query: "")
    settle(&simulation, seconds: 1)

    sync(&simulation, [all[1]], query: "pu")
    let frame = simulation.frame(composerWidth: width)
    #expect(abs(frame.listHeight - 40) < 0.5, "Height snaps under Reduce Motion")
    #expect(simulation.rows.allSatisfy { $0.dy.x == 0 && $0.dx.x == 0 }, "Rows never glide under Reduce Motion")
    #expect(frame.rows.allSatisfy { $0.scale == 1 && $0.blur == 0 })
  }

  @Test
  func aListPulledPastItsEndRubberBandsAndSpringsHome() {
    var simulation = AutocompleteSimulation(params: AutocompleteParameters())
    let all = (0..<12).map { skill("row-\($0)") }
    sync(&simulation, all, query: "")
    settle(&simulation, seconds: 1)

    simulation.scroll(by: -60, listWidth: width - 24)
    let first = simulation.overscroll.x
    #expect(first < 0 && first > -60, "Past the end the list gives less than the finger moved: \(first)")
    #expect(simulation.scrollOffset == 0)
    simulation.scroll(by: -60, listWidth: width - 24)
    #expect(simulation.overscroll.x < first && abs(simulation.overscroll.x - first) < abs(first))

    simulation.endScroll()
    #expect(simulation.scrollExcess == 0)
    settle(&simulation, seconds: 1)
    #expect(abs(simulation.overscroll.x) < 0.01)
  }

  @Test
  func reduceMotionHoldsTheListAtItsEnd() {
    var simulation = AutocompleteSimulation(params: AutocompleteParameters(reducedMotion: true))
    sync(&simulation, (0..<12).map { skill("row-\($0)") }, query: "")
    settle(&simulation, seconds: 1)
    simulation.scroll(by: -60, listWidth: width - 24)
    #expect(simulation.overscroll.x == 0 && simulation.scrollOffset == 0)
  }

  // MARK: - Scroll vs select

  @Test
  func aTouchWithinTheTapSlopIsATap() {
    var tracker = AutocompleteTouchTracker()
    let start = CGPoint(x: 100, y: 100)
    #expect(tracker.move(start: start, to: CGPoint(x: 103, y: 104)) == nil)
    #expect(!tracker.isScrolling)
    #expect(tracker.end(start: start, at: CGPoint(x: 103, y: 104)) == CGPoint(x: 103, y: 104))
  }

  @Test
  func aDragPastTheSlopScrollsWithoutAJumpAndPicksNothing() {
    var tracker = AutocompleteTouchTracker()
    let start = CGPoint(x: 100, y: 100)
    #expect(tracker.move(start: start, to: CGPoint(x: 100, y: 106)) == nil)
    #expect(tracker.move(start: start, to: CGPoint(x: 100, y: 112)) == nil, "Crossing the slop starts scrolling from there")
    #expect(tracker.isScrolling)
    #expect(tracker.move(start: start, to: CGPoint(x: 100, y: 130)) == 18)
    #expect(tracker.move(start: start, to: CGPoint(x: 100, y: 101)) == -29)
    #expect(tracker.end(start: start, at: CGPoint(x: 100, y: 101)) == nil, "Lifting after a scroll picks nothing, even back near the start")
    #expect(tracker == AutocompleteTouchTracker())
  }

  @Test
  func aFlickThatEndsPastTheSlopPicksNothing() {
    var tracker = AutocompleteTouchTracker()
    let start = CGPoint(x: 100, y: 100)
    #expect(tracker.end(start: start, at: CGPoint(x: 100, y: 140)) == nil)
  }

  @Test
  func aNewTouchForgetsACancelledDrag() {
    var tracker = AutocompleteTouchTracker()
    let first = CGPoint(x: 100, y: 100)
    _ = tracker.move(start: first, to: CGPoint(x: 100, y: 160))
    #expect(tracker.isScrolling)
    let second = CGPoint(x: 50, y: 50)
    #expect(tracker.move(start: second, to: CGPoint(x: 51, y: 51)) == nil)
    #expect(!tracker.isScrolling)
    #expect(tracker.end(start: second, at: CGPoint(x: 51, y: 51)) == CGPoint(x: 51, y: 51))
  }

  @Test
  func tapsPickOnlySettledSelectableRows() {
    func row(_ id: String, y: CGFloat, leaving: Bool = false, alpha: CGFloat = 1, item: AutocompleteItem? = nil) -> AutocompleteSimulation.DrawnRow {
      AutocompleteSimulation.DrawnRow(
        id: id,
        item: item ?? skill(id),
        rect: CGRect(x: 0, y: y, width: 300, height: 40),
        fullSize: CGSize(width: 300, height: 40),
        isLeaving: leaving,
        alpha: alpha,
        blur: 0,
        scale: 1,
        isHighlighted: false,
        cornerRadius: 16
      )
    }
    let rows = [
      row("a", y: 0),
      row("b", y: 40, leaving: true),
      row("c", y: 80, alpha: 0.2),
      row("empty", y: 120, item: .empty(query: "zz")),
    ]
    #expect(AutocompleteTouchTracker.selectableRow(at: CGPoint(x: 10, y: 20), in: rows) == "a")
    #expect(AutocompleteTouchTracker.selectableRow(at: CGPoint(x: 10, y: 60), in: rows) == nil)
    #expect(AutocompleteTouchTracker.selectableRow(at: CGPoint(x: 10, y: 100), in: rows) == nil)
    #expect(AutocompleteTouchTracker.selectableRow(at: CGPoint(x: 10, y: 140), in: rows) == nil)
  }
}
