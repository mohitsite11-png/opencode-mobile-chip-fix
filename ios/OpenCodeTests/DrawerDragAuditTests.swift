import CoreGraphics
import Testing
@testable import OpenCode

/// The follow checks for a lifted drawer row (OC-600): it tracks the finger
/// 1:1 with a frame's latency allowed, is never clipped, and floats above the
/// drawer's chrome.
struct DrawerDragAuditTests {
  private let size = CGSize(width: 220, height: 36)

  private func frame(_ index: Int, finger y: CGFloat, row rowY: CGFloat, clipped: CGFloat = 0, underChrome: Bool = false) -> DrawerDragFrame {
    DrawerDragFrame(
      index: index,
      time: index * 16,
      finger: CGPoint(x: 120, y: y),
      expected: CGPoint(x: 130, y: y + 4),
      lifted: CGRect(x: 130 - size.width / 2, y: rowY + 4 - size.height / 2, width: size.width, height: size.height),
      clipped: clipped,
      underChrome: underChrome
    )
  }

  @Test func aRowOnTheFingerHasNoFindings() {
    let frames = (0..<10).map { frame($0, finger: 600 - CGFloat($0) * 12, row: 600 - CGFloat($0) * 12) }
    let summary = DrawerDragAudit.summarize(frames)
    #expect(summary.frames == 10)
    #expect(summary.lagFrames == 0)
    #expect(summary.maxGap == 0)
    #expect(summary.kinds.isEmpty)
    #expect(DrawerDragAudit.findings(in: frames).isEmpty)
  }

  @Test func oneFrameBehindIsAllowed() {
    // The row shows where the finger was on the frame before.
    let frames = (0..<10).map { frame($0, finger: 600 - CGFloat($0) * 12, row: 600 - CGFloat(max($0 - 1, 0)) * 12) }
    let summary = DrawerDragAudit.summarize(frames)
    #expect(summary.maxGap == 12)
    #expect(summary.maxLag == 0)
    #expect(summary.lagFrames == 0)
    #expect(DrawerDragAudit.findings(in: frames).isEmpty)
  }

  @Test func trailingTheFingerIsFollowLag() {
    // The system platter's way: a few points behind, more than a frame late.
    let frames = (0..<6).map { frame($0, finger: 600 - CGFloat($0) * 12, row: 600 - CGFloat($0) * 12 + 9) }
    let summary = DrawerDragAudit.summarize(frames)
    #expect(summary.lagFrames == 6)
    #expect(summary.kinds == [.followLag])
    let findings = DrawerDragAudit.findings(in: frames)
    #expect(findings.allSatisfy { $0.kind == .followLag })
    // 9 pt behind on the first frame; after it, 3 pt short of where the
    // finger was a frame before.
    #expect(findings.map(\.magnitudePt) == [9, 3, 3, 3, 3, 3])
  }

  @Test func clippedAndUnderChromeAreFindings() {
    let frames = [
      frame(0, finger: 120, row: 120),
      frame(1, finger: 100, row: 100, clipped: 14),
      frame(2, finger: 80, row: 80, underChrome: true),
      frame(3, finger: 70, row: 70, clipped: 0.4),
    ]
    let summary = DrawerDragAudit.summarize(frames)
    #expect(summary.maxClipped == 14)
    #expect(summary.underChromeFrames == 1)
    #expect(summary.kinds == [.liftedClipped, .underlap])
    #expect(DrawerDragAudit.findings(in: frames).map(\.kind) == [.liftedClipped, .underlap])
    #expect(summary.fingerMinY == 74)
    #expect(summary.liftedMinY == 74)
  }
}
