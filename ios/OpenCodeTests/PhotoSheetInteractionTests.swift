import CoreGraphics
import Testing
@testable import OpenCode

struct PhotoSheetInteractionTests {
  @Test func reopeningMenuDoesNotReuseThePreviousDismissalSeed() {
    let menu = CGRect(x: 12, y: 620, width: 220, height: 156)
    let oldMenu = CGRect(x: 12, y: 400, width: 220, height: 156)
    let seed = CGRect(x: 24, y: 810, width: 34, height: 34)
    #expect(ComposerMorphGeometry.resolvedSource(shown: false, sheetActive: false, source: menu, openedFrom: oldMenu, landsOn: seed) == menu)
    #expect(ComposerMorphGeometry.resolvedSource(shown: true, sheetActive: false, source: menu, openedFrom: oldMenu, landsOn: seed) == seed)
    #expect(ComposerMorphGeometry.resolvedSource(shown: true, sheetActive: true, source: menu, openedFrom: oldMenu, landsOn: seed) == oldMenu)
  }

  @Test func compactDownwardDragTracksFingerEvenBeyondTheOldMinimumHeightClamp() {
    let target = CGRect(x: 8, y: 500, width: 386, height: 366)
    var detent = PlusPhotoSheetDetent(compactTop: 500, ceiling: 120)
    for frame in 0...300 {
      let translation = CGFloat(frame) * 1.5
      let drag = detent.dragChanged(translation)
      let (rect, downward) = ComposerMorphGeometry.stretched(
        rect: target, pull: drag, stretchesUpward: true,
        translatesDownward: detent.dragOriginExpanded == false
      )
      #expect(rect.size == target.size)
      #expect(rect.minY + downward == target.minY + translation)
      #expect(rect.maxY + downward == target.maxY + translation)
    }
    #expect(detent.settle(predicted: 600, velocity: 800) == .close)
    #expect(detent.dragOriginExpanded == false, "Release retains its drag geometry for the fold")
  }

  @Test func expandedCollapseKeepsItsDragGeometryUntilTheNextTouch() {
    var detent = PlusPhotoSheetDetent(isExpanded: true, compactTop: 500, ceiling: 120)
    _ = detent.dragChanged(100)
    _ = detent.settle(predicted: 200, velocity: 400)
    #expect(!detent.isExpanded)
    #expect(detent.dragOriginExpanded == true)
    _ = detent.dragChanged(5)
    #expect(detent.dragOriginExpanded == false)
  }
}
