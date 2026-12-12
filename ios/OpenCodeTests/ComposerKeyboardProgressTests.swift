import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// The composer follows the keyboard's layout guide frame by frame
/// (`ComposerKeyboardProgress`). With no keyboard on screen or on its way and
/// the field not asking for one, a launch, a session appearing or the app
/// coming back samples once instead of holding a 120 Hz link for 30 frames.
@MainActor
@Suite(.serialized)
struct ComposerKeyboardProgressTests {
  private func pump(until done: () -> Bool, seconds: TimeInterval) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end, !done() {
      CATransaction.flush()
      RunLoop.main.run(until: Date().addingTimeInterval(0.004))
    }
  }

  /// A marker resting on the guide with the keys down, as the probe lays it.
  private func restingMarker(in window: UIWindow) -> UIView {
    let marker = UIView()
    marker.frame = CGRect(x: 0, y: window.bounds.maxY - window.safeAreaInsets.bottom, width: 1, height: 1)
    window.addSubview(marker)
    return marker
  }

  @Test func noKeyboardSamplesOnce() throws {
    let hosted = try TestWindowHost(Color.clear)
    defer { hosted.close() }
    let marker = restingMarker(in: hosted.window)
    defer { marker.removeFromSuperview() }
    let progress = ComposerKeyboardProgress()
    progress.marker = marker
    progress.window = hosted.window
    defer { progress.stop() }

    // The probe appearing (a launch, a session screen) and the app coming back.
    for wake in [{ progress.wake(endFrame: DockedKeyboard.frameInScreen) }, { progress.appBecameActive() }] {
      wake()
      #expect(progress.isSampling)
      pump(until: { !progress.isSampling }, seconds: 1)
      #expect(!progress.isSampling)
      #expect(progress.ticks <= 2, "Frames sampled with no keyboard: \(progress.ticks)")
      #expect(progress.progress == 0)
    }
  }

  /// Focus asks for the keys before the guide moves: the startup wait stays,
  /// so the first frames of the keyboard's arrival are followed.
  @Test func focusKeepsTheStartupWait() throws {
    let hosted = try TestWindowHost(Color.clear)
    defer { hosted.close() }
    let marker = restingMarker(in: hosted.window)
    defer { marker.removeFromSuperview() }
    let progress = ComposerKeyboardProgress()
    progress.marker = marker
    progress.window = hosted.window
    defer { progress.stop() }

    progress.focusIntent = true
    progress.wake()
    pump(until: { progress.ticks > 5 || !progress.isSampling }, seconds: 1)
    #expect(progress.isSampling)
    #expect(progress.ticks > 5)
  }
}
