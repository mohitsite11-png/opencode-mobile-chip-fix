import ComposableArchitecture
import CoreGraphics
import Testing
import UIKit
@testable import OpenCode

struct MediaZoomGeometryTests {
  let page = CGSize(width: 440, height: 956)

  private func close(_ a: CGSize, _ b: CGSize) -> Bool {
    abs(a.width - b.width) < 0.001 && abs(a.height - b.height) < 0.001
  }

  @Test
  func fitsTheWholeImageInsideThePage() {
    // Landscape: as wide as the page.
    #expect(close(MediaZoomGeometry.fittedSize(CGSize(width: 120, height: 90), in: page), CGSize(width: 440, height: 330)))
    // A tall screenshot: as tall as the page.
    #expect(close(MediaZoomGeometry.fittedSize(CGSize(width: 1000, height: 4000), in: page), CGSize(width: 239, height: 956)))
    #expect(MediaZoomGeometry.fittedSize(.zero, in: page) == .zero)
    #expect(MediaZoomGeometry.fittedSize(CGSize(width: 10, height: 10), in: .zero) == .zero)
  }

  @Test
  func centresContentSmallerThanThePage() {
    let insets = MediaZoomGeometry.centeringInsets(content: CGSize(width: 440, height: 330), bounds: page)
    #expect(insets == UIEdgeInsets(top: 313, left: 0, bottom: 313, right: 0))
    // Zoomed past the page along both axes: no insets, the edges are the image's.
    #expect(MediaZoomGeometry.centeringInsets(content: CGSize(width: 1300, height: 1000), bounds: page) == .zero)
    // Pinched below fit, it stays centred.
    let pinched = MediaZoomGeometry.centeringInsets(content: CGSize(width: 220, height: 165), bounds: page)
    #expect(pinched == UIEdgeInsets(top: 395.5, left: 110, bottom: 395.5, right: 110))
  }

  @Test
  func zoomsFarEnoughToSeeThePixels() {
    // A 12 MP photo on a 3× screen: one image pixel per screen pixel at
    // about 3×, so it zooms to twice that.
    let fitted = CGSize(width: 440, height: 330)
    #expect(abs(MediaZoomGeometry.maximumScale(pixelSize: CGSize(width: 4032, height: 3024), fitted: fitted, displayScale: 3) - 6.109) < 0.01)
    // A small image still zooms a useful way.
    #expect(MediaZoomGeometry.maximumScale(pixelSize: CGSize(width: 120, height: 90), fitted: fitted, displayScale: 3) == MediaZoomGeometry.smallestMaximumScale)
    #expect(MediaZoomGeometry.maximumScale(pixelSize: CGSize(width: 120, height: 90), fitted: .zero, displayScale: 3) == MediaZoomGeometry.smallestMaximumScale)
  }

  @Test
  func doubleTapFillsThePageOrZoomsFurther() {
    // Bars above and below: zoom until it fills the page's height.
    let landscape = MediaZoomGeometry.doubleTapScale(fitted: CGSize(width: 440, height: 330), bounds: page, maximum: 6)
    #expect(abs(landscape - 956.0 / 330) < 0.001)
    // Already fills it: zoom in a set amount.
    #expect(MediaZoomGeometry.doubleTapScale(fitted: CGSize(width: 440, height: 900), bounds: page, maximum: 6) == MediaZoomGeometry.doubleTapScale)
    // Never past the maximum.
    #expect(MediaZoomGeometry.doubleTapScale(fitted: CGSize(width: 440, height: 40), bounds: page, maximum: 6) == 6)
  }

  @Test
  func doubleTapZoomsAboutTheTapKeptInsideTheImage() {
    let content = CGSize(width: 440, height: 900)
    // In the middle: centred on the tap.
    let middle = MediaZoomGeometry.zoomRect(centeredAt: CGPoint(x: 220, y: 450), scale: 2, bounds: page, content: content)
    #expect(middle == CGRect(x: 110, y: 211, width: 220, height: 478))
    // Near a corner: slid back inside, so no empty space shows.
    let corner = MediaZoomGeometry.zoomRect(centeredAt: CGPoint(x: 10, y: 890), scale: 2, bounds: page, content: content)
    #expect(corner == CGRect(x: 0, y: 422, width: 220, height: 478))
    // Taller than the image at that scale: centred on the image vertically.
    let short = MediaZoomGeometry.zoomRect(centeredAt: CGPoint(x: 400, y: 10), scale: 2, bounds: page, content: CGSize(width: 440, height: 330))
    #expect(short == CGRect(x: 220, y: -74, width: 220, height: 478))
  }

  @Test
  func keepsAPointCentredWithinTheEdges() {
    let content = CGSize(width: 1320, height: 990)
    let offset = MediaZoomGeometry.contentOffset(centering: CGPoint(x: 660, y: 495), bounds: page, content: content, insets: .zero)
    #expect(offset == CGPoint(x: 440, y: 17))
    // A point near an edge can't pull empty space in.
    let edge = MediaZoomGeometry.contentOffset(centering: CGPoint(x: 1300, y: 0), bounds: page, content: content, insets: .zero)
    #expect(edge == CGPoint(x: 880, y: 0))
    // Narrower than the page: held by its centring inset.
    let narrow = MediaZoomGeometry.contentOffset(
      centering: CGPoint(x: 0, y: 500),
      bounds: page,
      content: CGSize(width: 300, height: 1200),
      insets: UIEdgeInsets(top: 0, left: 70, bottom: 0, right: 70)
    )
    #expect(narrow == CGPoint(x: -70, y: 22))
  }

  @Test
  func handsOffToThePagerOnlyFromTheEdgeItIsAt() {
    let content = CGSize(width: 1320, height: 990)
    func handsOff(_ x: CGFloat, _ translation: CGPoint) -> Bool {
      MediaZoomGeometry.handsOffToPager(offset: CGPoint(x: x, y: 0), content: content, bounds: page, insets: .zero, translation: translation)
    }
    // At the left edge, dragging right turns back a page; dragging left pans.
    #expect(handsOff(0, CGPoint(x: 12, y: 2)))
    #expect(!handsOff(0, CGPoint(x: -12, y: 2)))
    // At the right edge, the other way round.
    #expect(handsOff(880, CGPoint(x: -12, y: 0)))
    #expect(!handsOff(880, CGPoint(x: 12, y: 0)))
    // In between, or mostly vertical, it pans.
    #expect(!handsOff(400, CGPoint(x: 12, y: 0)))
    #expect(!handsOff(0, CGPoint(x: 4, y: 12)))
    // Narrower than the page, it's at both edges.
    let narrow = UIEdgeInsets(top: 0, left: 70, bottom: 0, right: 70)
    #expect(MediaZoomGeometry.handsOffToPager(offset: CGPoint(x: -70, y: 0), content: CGSize(width: 300, height: 1200), bounds: page, insets: narrow, translation: CGPoint(x: -10, y: 0)))
    #expect(MediaZoomGeometry.handsOffToPager(offset: CGPoint(x: -70, y: 0), content: CGSize(width: 300, height: 1200), bounds: page, insets: narrow, translation: CGPoint(x: 10, y: 0)))
  }

  @MainActor
  @Test
  func scrollViewReportsFullScreenFittedFrameWithoutSafeAreaOffset() {
    let scroll = MediaZoomScrollView(frame: CGRect(origin: .zero, size: page))
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 440, height: 330))
    let image = renderer.image { ctx in
      UIColor.systemBlue.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 440, height: 330))
    }
    var reported: CGRect?
    scroll.onFrame = { reported = $0 }
    scroll.image = image
    scroll.layoutIfNeeded()
    #expect(reported == CGRect(x: 0, y: 313, width: 440, height: 330))
  }
}

@MainActor
struct FullscreenViewerFeatureTests {
  private static func sampleImage(color: UIColor = .systemBlue) -> UIImage {
    UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).image { context in
      color.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
    }
  }

  @Test
  func controlsStartHiddenAndToggleOnTap() async {
    let image = Self.sampleImage()
    let preview = TranscriptImagePreview(id: "img-1", image: image, label: "Tool image 1 of 1")
    let haptics = LockIsolated<[String]>([])
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.haptics = .recording(haptics)
    }

    #expect(!store.state.isShowingControls)
    await store.send(.imageTapped) {
      $0.isShowingControls = true
    }
    await store.send(.imageTapped) {
      $0.isShowingControls = false
    }
    await store.send(.closeTapped) {
      $0.isDismissed = true
    }
    #expect(haptics.value.isEmpty)
  }

  @Test
  func savingPlaysSuccessOrErrorHaptics() async {
    let first = Self.sampleImage(color: .systemBlue)
    let second = Self.sampleImage(color: .systemGreen)
    let preview = TranscriptImagePreview(
      id: "img-1",
      pages: [
        .init(id: "img-1", image: first, label: "Tool image 1 of 2"),
        .init(id: "img-2", image: second, label: "Tool image 2 of 2"),
      ]
    )
    let savedImages = LockIsolated<[UIImage]>([])
    let sharedLabels = LockIsolated<[String]>([])
    let haptics = LockIsolated<[String]>([])
    let shouldFail = LockIsolated(false)

    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.haptics = .recording(haptics)
      $0.photoSave.saveImage = { image in
        if shouldFail.value { throw PhotoSaveClientError.denied }
        savedImages.withValue { $0.append(image) }
      }
      $0.imageShare.share = { _, label in
        sharedLabels.withValue { $0.append(label) }
      }
    }

    #expect(store.state.selectedPage?.displayTitle == nil)
    await store.send(.pageSelected("img-2")) {
      $0.selectedID = "img-2"
    }
    #expect(
      TranscriptImagePreview.Page(id: "file-1", image: first, label: "lab-iso.png").displayTitle == "lab-iso.png"
    )
    #expect(
      TranscriptImagePreview.Page(id: "diag-1", image: first, label: "Diagram, Flowchart").displayTitle == nil
    )

    await store.send(.saveTapped) {
      $0.isSaving = true
    }
    await store.receive(\.saveFinished, true) {
      $0.isSaving = false
    }
    #expect(savedImages.value.count == 1)
    #expect(savedImages.value.first === second)
    #expect(haptics.value == ["success"])

    shouldFail.setValue(true)
    await store.send(.saveTapped) {
      $0.isSaving = true
    }
    await store.receive(\.saveFinished, false) {
      $0.isSaving = false
    }
    #expect(haptics.value == ["success", "error"])

    await store.send(.shareTapped)
    #expect(sharedLabels.value == ["Tool image 2 of 2"])
  }
}
