import ComposableArchitecture
import CoreGraphics
import Sharing
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

struct MediaDismissDragTests {
  let drag = MediaDismissDrag(screenHeight: 900)

  @Test
  func shrinksAndRevealsTheSessionAsItIsPulledDown() {
    #expect(drag.scale(at: 0) == 1)
    #expect(drag.backdropAlpha(at: 0) == 1)
    #expect(drag.scale(at: 225) == 0.8)
    #expect(drag.backdropAlpha(at: 225) == 0.5)
    #expect(drag.scale(at: 450) == MediaDismissDrag.minimumScale)
    #expect(drag.backdropAlpha(at: 450) == 0)
    // Past the range it holds; above the start it doesn't grow.
    #expect(drag.scale(at: 2000) == MediaDismissDrag.minimumScale)
    #expect(drag.scale(at: -100) == 1)
    #expect(drag.backdropAlpha(at: -100) == 1)
  }

  @Test
  func roundsTowardTheThumbnailWithTheScale() {
    #expect(drag.cornerRadius(at: 0, toward: 14) == 0)
    #expect(drag.cornerRadius(at: 225, toward: 14) == 7)
    #expect(drag.cornerRadius(at: 450, toward: 14) == 14)
    #expect(drag.cornerRadius(at: 2000, toward: 14) == 14)
    #expect(drag.cornerRadius(at: -50, toward: 14) == 0)
    // The radius follows the scale, so where the image is, its shape is too.
    for distance in [0, 60, 180, 300, 450] as [CGFloat] {
      let shrunk = (1 - drag.scale(at: distance)) / (1 - MediaDismissDrag.minimumScale)
      #expect(abs(drag.cornerRadius(at: distance, toward: 20) - 20 * shrunk) < 0.0001)
    }
  }

  @Test
  func aCaughtSpringBackContinuesFromItsScale() {
    for distance in [0, 90, 300, 450] as [CGFloat] {
      #expect(abs(drag.distance(atScale: drag.scale(at: distance)) - distance) < 0.001)
    }
  }

  @Test
  func letsGoPastTheDistanceOrWithAFlickDismisses() {
    #expect(!MediaDismissDrag.dismisses(distance: 70, velocity: 0))
    #expect(MediaDismissDrag.dismisses(distance: 200, velocity: 0))
    #expect(MediaDismissDrag.dismisses(distance: 40, velocity: 1200))
    #expect(!MediaDismissDrag.dismisses(distance: 200, velocity: -600), "Flicked back up, it stays")
  }

  @MainActor
  @Test
  func nonMediaViewerInheritsWindowAppearanceWhileMediaForcesDark() {
    @Shared(.appearanceColorScheme) var scheme = .system
    $scheme.withLock { $0 = .system }
    defer { $scheme.withLock { $0 = .system } }

    let mediaController = MediaViewerController(
      content: AnyView(EmptyView()),
      state: MediaViewerState(sourceID: nil),
      isMedia: true,
      reducesMotion: false
    )
    #expect(mediaController.overrideUserInterfaceStyle == .dark)

    let fileController = MediaViewerController(
      content: AnyView(EmptyView()),
      state: MediaViewerState(sourceID: nil),
      isMedia: false,
      reducesMotion: false
    )
    #expect(fileController.overrideUserInterfaceStyle == .unspecified)

    $scheme.withLock { $0 = .dark }
    #expect(MediaPresenter.interfaceStyle(isMedia: false) == .unspecified)

    $scheme.withLock { $0 = .light }
    #expect(MediaPresenter.interfaceStyle(isMedia: false) == .unspecified)
    #expect(MediaPresenter.interfaceStyle(isMedia: true) == .dark)
  }

  @MainActor
  @Test
  func viewerControlsHideFromAccessibilityUntilRevealedOrVoiceOverRuns() async {
    #expect(!FullscreenViewer.controlsAreVisible(isShowingControls: false, voiceOver: false, chromeHidden: false))
    #expect(FullscreenViewer.controlsAreVisible(isShowingControls: true, voiceOver: false, chromeHidden: false))
    #expect(FullscreenViewer.controlsAreVisible(isShowingControls: false, voiceOver: true, chromeHidden: false))
    #expect(!FullscreenViewer.controlsAreVisible(isShowingControls: true, voiceOver: true, chromeHidden: true))

    let preview = TranscriptImagePreview(id: "img-1", image: UIImage(), label: "shot.png")
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview)) {
      FullscreenViewerFeature()
    }
    await store.send(.imageTapped) {
      $0.isShowingControls = true
    }
    await store.send(.closeTapped) {
      $0.isDismissed = true
    }
  }
}
