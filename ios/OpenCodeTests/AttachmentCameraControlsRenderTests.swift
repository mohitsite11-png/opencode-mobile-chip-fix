import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// Renders the camera controls over a placeholder viewfinder (the simulator has
/// no camera) into `.lab-output/camera/`. Opt in with
/// `TEST_RUNNER_OPENCODE_CAMERA_RENDER=1`.
@MainActor
struct AttachmentCameraControlsRenderTests {
  nonisolated private static let isEnabled = ProcessInfo.processInfo.environment["OPENCODE_CAMERA_RENDER"] == "1"

  private static let triple = CameraZoomModel(CameraDeviceDescription(
    position: .back, lenses: [.ultraWide, .wide, .telephoto], switchOverFactors: [2, 8],
    minZoom: 1, maxZoom: 123, nativeCropFactors: [4]
  ))
  private static let front = CameraZoomModel(CameraDeviceDescription(
    position: .front, lenses: [.wide], minZoom: 1, maxZoom: 16
  ))

  private struct Scenario {
    var name: String
    var zoom: CameraZoomModel
    var factor: Double
    var flash: AttachmentCameraFlash?
    var focus: AttachmentFocusMark? = nil
    var locked = false
  }

  private static let scenarios = [
    Scenario(name: "wide", zoom: triple, factor: 2, flash: .off),
    Scenario(name: "pinch-1.6", zoom: triple, factor: 3.2, flash: .auto,
             focus: AttachmentFocusMark(point: CGPoint(x: 250, y: 420), locked: false)),
    Scenario(name: "ultra-wide", zoom: triple, factor: 1, flash: .on),
    Scenario(name: "telephoto-locked", zoom: triple, factor: 8, flash: .off,
             focus: AttachmentFocusMark(point: CGPoint(x: 180, y: 380), locked: true), locked: true),
    Scenario(name: "front-1.4", zoom: front, factor: 1.4, flash: nil),
  ]

  @Test(.enabled(if: isEnabled))
  func renderControls() async throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let directory = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent(".lab-output/camera")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    for style in [UIUserInterfaceStyle.light, .dark] {
      for scenario in Self.scenarios {
        let view = ZStack {
          Placeholder()
            .overlay { AttachmentFocusIndicator(mark: scenario.focus) }
            .ignoresSafeArea()
          AttachmentCameraControls(
            canCapture: true,
            canFlip: true,
            flash: scenario.flash,
            zoom: scenario.zoom,
            zoomFactor: scenario.factor,
            isFocusLocked: scenario.locked
          )
        }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.overrideUserInterfaceStyle = style
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(600))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
          window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        window.isHidden = true
        let suffix = style == .dark ? "dark" : "light"
        let data = try #require(image.pngData())
        try data.write(to: directory.appendingPathComponent("\(scenario.name)-\(suffix).png"))
      }
    }
  }

  /// A stand-in scene: sky, a horizon, and something to focus on.
  private struct Placeholder: View {
    var body: some View {
      ZStack {
        LinearGradient(
          colors: [Color(red: 0.42, green: 0.62, blue: 0.86), Color(red: 0.86, green: 0.82, blue: 0.7)],
          startPoint: .top, endPoint: .center
        )
        VStack(spacing: 0) {
          Spacer()
          LinearGradient(
            colors: [Color(red: 0.36, green: 0.5, blue: 0.3), Color(red: 0.2, green: 0.3, blue: 0.18)],
            startPoint: .top, endPoint: .bottom
          )
          .frame(height: 420)
        }
        Circle()
          .fill(Color(red: 0.85, green: 0.45, blue: 0.3))
          .frame(width: 140)
          .offset(x: -40, y: -80)
        RoundedRectangle(cornerRadius: 12)
          .fill(Color(red: 0.95, green: 0.93, blue: 0.88))
          .frame(width: 120, height: 180)
          .offset(x: 90, y: 40)
      }
    }
  }
}
