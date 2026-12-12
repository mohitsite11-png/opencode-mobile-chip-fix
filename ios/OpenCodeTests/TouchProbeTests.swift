import CoreGraphics
import Foundation
import Testing
@testable import OpenCode

struct TouchProbeTests {
  @Test func typeNamesDropGenericsAndModulesButKeepTheSessionScreen() {
    #expect(TouchProbeFormat.typeName("_UIHostingView<ModifiedContent<DebugReplaceableView, _FlexFrameLayout>>") == "_UIHostingView")
    #expect(TouchProbeFormat.typeName("_UIHostingView<SessionView>") == "_UIHostingView<SessionView>")
    #expect(TouchProbeFormat.typeName("OpenCode.TranscriptCollectionView") == "TranscriptCollectionView")
  }

  @Test func summaryNamesActiveGesturesGroupsQuietOnesAndStaysBounded() {
    let quiet = (0..<200).map { index in
      TouchProbeRecord.Recognizer(owner: index % 3, name: index.isMultiple(of: 2) ? "UIHoverGestureRecognizer" : "UITextTapRecognizer")
    }
    let record = TouchProbeRecord(
      start: CGPoint(x: 60, y: 481), end: CGPoint(x: 60, y: 600), durationMilliseconds: 120,
      hit: "TextSelectionInteractionView",
      chain: (0..<40).map { .init(name: "View\($0)", frame: CGRect(x: 0, y: CGFloat($0), width: 402, height: 20)) },
      recognizers: [
        .init(owner: 2, name: "UIScrollViewPanGestureRecognizer", states: ["possible", "began", "changed", "ended"]),
        .init(owner: nil, name: "_UIFlexInteractionPanGestureRecognizer", states: ["possible", "began", "cancelled"],
              tracks: CGRect(x: 16, y: 764, width: 160, height: 48)),
      ] + quiet,
      transcriptOffsetDelta: -97, composerFocused: false,
      composerFrame: CGRect(x: 39, y: 793, width: 324, height: 38), keyboardFrame: nil, dropped: 3
    )
    let short = TouchProbeFormat.summary(TouchProbeRecord(
      start: .zero, durationMilliseconds: 0, chain: [], recognizers: Array(record.recognizers.prefix(4)),
      composerFocused: true
    ))
    #expect(short.contains("gestures=2:UIScrollViewPanGestureRecognizer=possible>began>changed>ended,w:_UIFlexInteractionPanGestureRecognizer=possible>began>cancelled@(16,764 160x48)"))
    #expect(short.contains("quiet=UIHoverGestureRecognizer,UITextTapRecognizer"))
    #expect(short.contains("composer=focused") && short.contains("keyboard=hidden") && short.contains("transcriptMoved=n/a"))

    let long = TouchProbeFormat.summary(record)
    #expect(long.count <= TouchProbeFormat.maximumLength)
    #expect(long.hasPrefix("at=(60,481) to=(60,600) 120ms transcriptMoved=-97.0 composer=unfocused(39,793 324x38) keyboard=hidden dropped=3 hit=TextSelectionInteractionView"))
    #expect(long.contains("15:View15") && !long.contains("16:View16"))
  }

  @Test func throttleAllowsABurstThenOnePerSecondAndCountsWhatItDropped() {
    var throttle = TouchProbeThrottle(capacity: 2, perSecond: 1)
    #expect(throttle.take(now: 0) == 0)
    #expect(throttle.take(now: 0) == 0)
    #expect(throttle.take(now: 0.1) == nil)
    #expect(throttle.take(now: 0.5) == nil)
    #expect(throttle.take(now: 1.2) == 2)
    #expect(throttle.take(now: 1.3) == nil)
    #expect(throttle.take(now: 10) == 1)
  }

  @Test func throttleSkipsExpensiveExclusionsUntilRefilled() {
    var throttle = TouchProbeThrottle(capacity: 1, perSecond: 0.2)
    var inspections = 0
    #expect(throttle.take(now: 0, unless: { inspections += 1; return true }) == nil)
    #expect(throttle.tokens == 1)
    #expect(throttle.take(now: 0, unless: { inspections += 1; return false }) == 0)
    for time in [0.0, 1, 2, 3, 4] {
      #expect(throttle.take(now: time, unless: { inspections += 1; return false }) == nil)
    }
    #expect(inspections == 2)
    #expect(throttle.take(now: 5, unless: { inspections += 1; return false }) == 5)
    #expect(inspections == 3)
  }

  @Test func touchesLandInTheDiagnosticsTimelineAndItsTextExport() throws {
    let recorder = DiagnosticsRecorder(enabled: true, defaults: nil, monotonicNow: { 1 })
    recorder.recordTouch("at=(1,2) transcriptMoved=0.0")
    let event = try #require(recorder.snapshot().first)
    #expect(event.name == DiagnosticsRecorder.touchProbeEventName && event.kind == .mark)
    #expect(recorder.exportText().contains("touch_probe at=(1,2) transcriptMoved=0.0"))
    recorder.setEnabled(false)
    recorder.recordTouch("ignored")
    #expect(recorder.snapshot().isEmpty)
  }
}
