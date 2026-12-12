import Foundation
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct LinkPreviewMotionTests {
  @Test func catchUpBeforeFirstLayoutCannotDisableLaterMetadataGrowth() throws {
    let (controller, _, _, window) = try makeTranscriptListHarness(id: "link-growth", reduceMotion: false, snapshot: false)
    defer { window.isHidden = true }
    // Session replacement holds arrivals until the first layout. A catch-up
    // snapshot can arrive during that hold, before the geometry is available.
    controller.hasLaidOutContent = false
    controller.arrivalsGlideAfter = .infinity
    controller.landArrivals()
    #expect(controller.establishContentLayoutIfNeeded())
    #expect(controller.catchUpLandsUntil.isFinite, "Metadata must regain the row-growth path after opening")
    #expect(controller.catchUpLandsUntil <= CACurrentMediaTime() + BottomSpring.openingSettle)
  }

  private func preview(_ title: String? = nil) throws -> LinkPreview {
    let target = try #require(LinkPreviewTarget(URL(string: "https://github.com/acme/widget/pull/1240")!))
    return LinkPreview(target: target, result: title.map { .loaded(.init(kind: .page, title: $0)) })
  }

  @Test func reloadKeepsTheOriginalClockAndHeightForGrowthAndCollapse() throws {
    let row = LinkPreviewRowPresentation()
    let pending = try preview(), loaded = try preview("A title wrapping onto three lines")
    #expect(row.change(to: pending, at: 1, duration: 0.2).progress(at: 1) == 1, "History has no entrance")
    #expect(row.measure(44, preview: pending) == 0)
    let arrival = row.change(to: loaded, at: 2, duration: 0.2)
    #expect(row.change(to: loaded, at: 2.1, duration: 0.2).started == arrival.started, "A cell reload cannot replay metadata")
    #expect(row.measure(110, preview: loaded) == 66)
    #expect(row.measure(110, preview: loaded) == 0, "A reload cannot report growth twice")
    #expect(row.measure(44, preview: pending) == 0, "A departing cell cannot overwrite the new measurement")
    let failed = LinkPreview(target: pending.target, result: .unavailable)
    _ = row.change(to: failed, at: 3, duration: 0.2)
    #expect(row.measure(44, preview: failed) == -66, "Failures use the same signed height path")
  }

  @Test func aLaterMetadataUpdateKeepsEveryVisibleLayerAtItsCurrentOpacity() throws {
    let row = LinkPreviewRowPresentation()
    let pending = try preview(), first = try preview("First title"), second = try preview("Updated title")
    _ = row.change(to: pending, at: 0, duration: 1)
    let firstChange = row.change(to: first, at: 1, duration: 1)
    let before = firstChange.layers(at: 1.25)
    let after = row.change(to: second, at: 1.25, duration: 1).layers(at: 1.25)
    #expect(before.map(\.preview) == after.map(\.preview))
    #expect(before.map(\.opacity) == after.map(\.opacity), "Retargeting must not pop a half-faded layer")
  }

  @Test func anArrivingRowReportsEachLinksHeightOnce() throws {
    let row = LinkPreviewRowPresentation()
    row.arrives = true
    let pending = try preview()
    #expect(row.change(to: pending, at: 1, duration: 0.2).progress(at: 1) == 0)
    #expect(row.measure(44, preview: pending) == 44, "Copy rides the same block growth as the new links")
    #expect(row.measure(44, preview: pending) == 0)
  }
}
