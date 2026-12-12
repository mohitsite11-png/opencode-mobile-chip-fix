import AVFoundation
import ComposableArchitecture
import UIKit
import Testing
import XCTest
@testable import OpenCode

@MainActor
struct VideoFrameCaptureTests {
  @Test func scrubbingKeepsTheExactPlayheadEvenWithoutAKnownDuration() {
    let playhead = CMTime(value: 1001, timescale: 30000)
    #expect(VideoFrameCapture.sampleTime(playhead, duration: .indefinite) == playhead)
    #expect(VideoFrameCapture.sampleTime(.indefinite, duration: playhead) == nil)
    #expect(VideoFrameCapture.sampleTime(.zero, duration: .zero) == nil)
  }

  @Test func replayAtEndSamplesInsideTheLastFrame() throws {
    let duration = CMTime(value: 2, timescale: 1)
    let sample = try #require(VideoFrameCapture.sampleTime(duration, duration: duration))
    #expect(sample < duration)
    #expect(sample > duration - CMTime(value: 1, timescale: 120))
  }

  @Test func movieShareUsesTheFileAndDeselectDropsPlaybackAndStaleFrames() async throws {
    let movie = URL(fileURLWithPath: "/draft/clip.mov")
    let playback = withDependencies {
      $0.audioSessionOwner = AudioSessionOwner()
    } operation: {
      FilePlayback(player: AVPlayer(), audio: .init(activate: { _ in }, deactivate: {}))
    }
    var page = TranscriptImagePreview.Page(id: "clip", image: UIImage(), label: "Movie")
    page.isVideo = true
    page.phase = .ready(.player(playback), localURL: movie)
    let photo = TranscriptImagePreview.Page(id: "still", image: UIImage(), label: "Still")
    let preview = TranscriptImagePreview(id: page.id, pages: [page, photo])
    let haptics = LockIsolated<[String]>([])
    let store = TestStore(initialState: FullscreenViewerFeature.State(preview: preview, allowsDrawing: true)) {
      FullscreenViewerFeature()
    } withDependencies: {
      $0.haptics = .recording(haptics)
    }
    await store.send(.shareTapped) { $0.shareURL = movie }
    await store.send(.shareDismissed) { $0.shareURL = nil }
    // A player without a ready item cannot start capture.
    #expect(!playback.isItemReady)
    await store.send(.drawTapped)
    await store.finish()

    // A playable audio-only asset becomes ready but cannot supply a video frame.
    let url = try #require(Bundle.main.url(forResource: "send", withExtension: "caf"))
    let ready = XCTestExpectation(description: "Draw observes the ready item")
    withObservationTracking { _ = playback.isItemReady } onChange: { ready.fulfill() }
    playback.player.isMuted = true
    playback.player.replaceCurrentItem(with: AVPlayerItem(url: url))
    let result = await XCTWaiter.fulfillment(of: [ready], timeout: 5)
    try #require(result == .completed && playback.isItemReady)
    await store.send(.drawTapped)
    await store.receive(\.frameCaptured) { $0.frameCaptureFailed = true }
    await store.send(.frameCaptureErrorDismissed) { $0.frameCaptureFailed = false }
    await store.send(.pageSelected(photo.id)) {
      $0.preview.pages[0].phase = .opening
      $0.selectedID = photo.id
    }
    await store.send(.frameCaptured(page.id, nil))
    await store.send(.frameCaptured(page.id, UIImage()))
    #expect(haptics.value == ["error"])
    await store.send(.fileUpdated(page.id, .ready(.player(playback), localURL: movie), export: false))
  }

  @Test func aMissingPlayerItemCannotReturnAnEditorImage() async {
    await #expect(throws: VideoFrameCapture.Failure.unavailable) {
      try await VideoFrameCapture.capture(from: AVPlayer())
    }
  }
}
