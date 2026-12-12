import Testing
import UIKit
@testable import OpenCode

/// What a drawer row hold leaves in the Troubleshooting export when it opens
/// its menu but never drags.
@MainActor
struct DrawerDragDiagnosticsTests {
  private final class Sink {
    var lines: [(line: String, isError: Bool)] = []
    var time: CFTimeInterval = 100
  }

  private func make(enabled: Bool = true) -> (DrawerDragDiagnostics, Sink) {
    let sink = Sink()
    let diagnostics = DrawerDragDiagnostics(isEnabled: enabled, now: { sink.time }) { sink.lines.append(($0, $1)) }
    return (diagnostics, sink)
  }

  private func drag(_ diagnostics: DrawerDragDiagnostics, _ id: String, sink: Sink) {
    diagnostics.touchBegan(id, first: true)
    diagnostics.itemsAsked(id)
    diagnostics.menuShown(id)
    diagnostics.began(id)
    sink.time += 2
    diagnostics.ended(.move)
    diagnostics.menuEnded(id, dragEnabled: true, listState: "active=0")
  }

  private func menuOnlyHold(_ diagnostics: DrawerDragDiagnostics, _ id: String, items: Bool = true) {
    diagnostics.touchBegan(id, first: true)
    if items { diagnostics.itemsAsked(id) }
    diagnostics.liftEnded(id, position: .end)
    diagnostics.menuShown(id)
    diagnostics.menuEnded(id, dragEnabled: true, listState: "active=0")
  }

  @Test func aDragLogsNothing() {
    let (diagnostics, sink) = make()
    drag(diagnostics, "a", sink: sink)
    #expect(sink.lines.isEmpty)
    #expect(diagnostics.openSessions == 0)
    #expect(diagnostics.hold == nil)
  }

  @Test func aMenuOnlyHoldIsANoticeWithTheLastDragsTrail() throws {
    let (diagnostics, sink) = make()
    drag(diagnostics, "a", sink: sink)
    sink.time += 60
    menuOnlyHold(diagnostics, "b")
    let entry = try #require(sink.lines.first)
    #expect(sink.lines.count == 1)
    #expect(!entry.isError)
    #expect(entry.line.hasPrefix("drawer_hold_no_drag session=b items=1 lift=end preview=1 add=0 drag=1 open=0 sinceDrag=62s list=[active=0]"))
    #expect(entry.line.contains("trail=[+0.0s begin a open=1; +2.0s end op=3 open=0; +62.0s menu b]"))
  }

  @Test func aHoldUIKitNeverAskedToLiftIsAnError() throws {
    let (diagnostics, sink) = make()
    menuOnlyHold(diagnostics, "a", items: false)
    let entry = try #require(sink.lines.first)
    #expect(entry.isError)
    #expect(entry.line.contains("items=0"))
    #expect(entry.line.contains("sinceDrag=never"))
  }

  @Test func aRowWithItsDragOffOrNoPreviewIsAnError() throws {
    let (diagnostics, sink) = make()
    diagnostics.touchBegan("a", first: true)
    diagnostics.itemsAsked("a")
    diagnostics.menuShown("a")
    diagnostics.menuEnded("a", dragEnabled: false, listState: "")
    diagnostics.touchBegan("b", first: true)
    diagnostics.itemsAsked("b")
    diagnostics.liftPreviewFailed("b")
    diagnostics.menuShown("b")
    diagnostics.menuEnded("b", dragEnabled: true, listState: "")
    #expect(sink.lines.count == 2)
    #expect(sink.lines.allSatisfy { $0.isError })
    #expect(sink.lines[0].line.contains("drag=0"))
    #expect(sink.lines[1].line.contains("preview=0"))
  }

  @Test func aSessionThatNeverEndedMarksTheNextHold() {
    let (diagnostics, sink) = make()
    diagnostics.touchBegan("a", first: true)
    diagnostics.itemsAsked("a")
    diagnostics.began("a")
    diagnostics.touchBegan("b", first: true)
    diagnostics.addAsked("b", sessions: 1)
    diagnostics.menuShown("b")
    diagnostics.menuEnded("b", dragEnabled: true, listState: "active=1")
    #expect(sink.lines.count == 2)
    #expect(sink.lines[0].line.hasPrefix("drawer_drag_add session=b sessions=1 open=1"))
    #expect(sink.lines.allSatisfy { $0.isError })
    #expect(sink.lines[1].line.contains("items=0 lift=none preview=1 add=1 drag=1 open=1"))
  }

  @Test func aSecondDragKeepsTheTrailOfOneThatNeverEnded() {
    let (diagnostics, _) = make()
    diagnostics.began("a")
    diagnostics.record("cancel row")
    diagnostics.began("b")
    #expect(diagnostics.openSessions == 2)
    #expect(diagnostics.trail.count == 3)
    #expect(diagnostics.trail.first?.hasSuffix("begin a open=1") == true)
  }

  @Test func aHoldTheRowsObserverMissedStillCounts() throws {
    let (diagnostics, sink) = make()
    diagnostics.itemsAsked("a")
    diagnostics.menuShown("a")
    diagnostics.menuEnded("a", dragEnabled: true, listState: "")
    let entry = try #require(sink.lines.first)
    #expect(entry.line.contains("session=a items=1"))
  }

  @Test func aSecondFingerKeepsTheHold() throws {
    let (diagnostics, sink) = make()
    diagnostics.touchBegan("a", first: true)
    diagnostics.itemsAsked("a")
    diagnostics.touchBegan("a", first: false)
    diagnostics.menuShown("a")
    diagnostics.menuEnded("a", dragEnabled: true, listState: "")
    let entry = try #require(sink.lines.first)
    #expect(!entry.isError)
    #expect(entry.line.contains("items=1"))
  }

  @Test func anotherRowsMenuClosingLateIsIgnored() {
    let (diagnostics, sink) = make()
    diagnostics.touchBegan("b", first: true)
    diagnostics.itemsAsked("b")
    diagnostics.menuShown("b")
    diagnostics.menuEnded("a", dragEnabled: true, listState: "")
    #expect(sink.lines.isEmpty)
    #expect(diagnostics.hold?.sessionID == "b")
  }

  @Test func aStartedDragClearsTheHold() {
    let (diagnostics, sink) = make()
    diagnostics.touchBegan("a", first: true)
    diagnostics.itemsAsked("a")
    diagnostics.menuShown("a")
    diagnostics.began("a")
    diagnostics.liftEnded("a", position: .end)
    diagnostics.menuEnded("a", dragEnabled: true, listState: "")
    #expect(diagnostics.hold == nil)
    #expect(sink.lines.isEmpty)
  }

  @Test func anUnmountedDragIsAnError() throws {
    let (diagnostics, sink) = make()
    diagnostics.began("a")
    diagnostics.beganUnmounted("a", listState: "active=0 lifted=0")
    let entry = try #require(sink.lines.first)
    #expect(entry.isError)
    #expect(entry.line.hasPrefix("drawer_drag_unmounted session=a open=1 list=[active=0 lifted=0]"))
  }

  @Test func theTrailKeepsItsNewestEntries() {
    let (diagnostics, _) = make()
    diagnostics.began("a")
    for index in 0..<40 { diagnostics.record("event \(index)") }
    #expect(diagnostics.trail.count == DrawerDragDiagnostics.trailLimit)
    #expect(diagnostics.trail.last?.hasSuffix("event 39") == true)
  }

  @Test func releaseBuildsRecordNothing() {
    let (diagnostics, sink) = make(enabled: false)
    diagnostics.touchBegan("a", first: true)
    diagnostics.menuShown("a")
    diagnostics.addAsked("a", sessions: 1)
    diagnostics.menuEnded("a", dragEnabled: true, listState: "")
    #expect(sink.lines.isEmpty)
    #expect(diagnostics.trail.isEmpty)
  }

  @Test func theTroubleshootingExportKeepsTheDrawerLines() {
    #expect(DiagnosticsExport.isTouchSafetyLine("drawer_hold_no_drag session=a items=0"))
    #expect(DiagnosticsExport.isTouchSafetyLine("drawer_drag_add session=a sessions=1"))
    #expect(DiagnosticsExport.isTouchSafetyLine("transcript_touch_blocked part=1"))
    #expect(!DiagnosticsExport.isTouchSafetyLine("send_started id=1"))
  }

  /// The selectors only the diagnostics implement are the real delegate
  /// methods, so internal builds answer them and App Store builds don't.
  @Test func theDiagnosticDelegateMethodsAreTheRealOnes() {
    let coordinator = DrawerRowInteraction.Coordinator(row: DrawerRowInteraction(
      sessionID: "a", select: {}, pressed: {}, menu: { UIMenu(children: []) }, lifted: { _ in }
    ))
    for name in [
      "dragInteraction:itemsForAddingToSession:withTouchAtPoint:",
      "dragInteraction:sessionForAddingItems:withTouchAtPoint:",
      "dragInteraction:willAnimateLiftWithAnimator:session:",
    ] {
      #expect(coordinator.responds(to: NSSelectorFromString(name)) == InternalBuild.isEnabled, "\(name)")
    }
  }
}
