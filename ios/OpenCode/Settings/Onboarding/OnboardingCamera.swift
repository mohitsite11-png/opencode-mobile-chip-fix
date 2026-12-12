import AVFoundation
import SwiftUI
import UIKit

/// The playground's real camera, used only when the app already has access.
/// It reads QR codes like the pairing scanner but hands them to the
/// playground, which only checks whether one is a pairing code.
struct OnboardingCameraPreview: UIViewRepresentable {
  var isRunning: Bool
  let onScanned: (String) -> Void

  func makeUIView(context: Context) -> CameraView {
    let view = CameraView()
    view.onScanned = onScanned
    view.setRunning(isRunning)
    return view
  }

  func updateUIView(_ view: CameraView, context: Context) {
    view.onScanned = onScanned
    view.setRunning(isRunning)
  }

  static func dismantleUIView(_ view: CameraView, coordinator: ()) {
    view.setRunning(false)
  }

  final class CameraView: UIView, AVCaptureMetadataOutputObjectsDelegate {
    var onScanned: ((String) -> Void)?
    private let capture = Capture()
    private var isConfigured = false
    private var isRunning = false
    private var preview: AVCaptureVideoPreviewLayer?

    /// `AVCaptureSession` start and stop block; one queue owns them.
    nonisolated final class Capture: @unchecked Sendable {
      let session = AVCaptureSession()
      private let queue = DispatchQueue(label: "ai.opencode.mobilecode.onboarding-camera")

      func start() { queue.async { if !self.session.isRunning { self.session.startRunning() } } }
      func stop() { queue.async { if self.session.isRunning { self.session.stopRunning() } } }
    }

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .black
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setRunning(_ running: Bool) {
      guard running != isRunning else { return }
      isRunning = running
      if running {
        configureIfNeeded()
        capture.start()
      } else {
        capture.stop()
      }
    }

    private func configureIfNeeded() {
      guard !isConfigured else { return }
      isConfigured = true
      let session = capture.session
      guard let device = AVCaptureDevice.default(for: .video),
            let input = try? AVCaptureDeviceInput(device: device),
            session.canAddInput(input)
      else { return }
      session.addInput(input)
      let output = AVCaptureMetadataOutput()
      guard session.canAddOutput(output) else { return }
      session.addOutput(output)
      output.setMetadataObjectsDelegate(self, queue: .main)
      output.metadataObjectTypes = [.qr]
      let layer = AVCaptureVideoPreviewLayer(session: session)
      layer.videoGravity = .resizeAspectFill
      layer.frame = bounds
      self.layer.addSublayer(layer)
      preview = layer
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      preview?.frame = bounds
      preview?.matchInterfaceOrientation(of: self)
    }

    func metadataOutput(_: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from _: AVCaptureConnection) {
      guard isRunning,
            let text = objects.compactMap({ $0 as? AVMetadataMachineReadableCodeObject }).first?.stringValue
      else { return }
      onScanned?(text)
    }
  }
}

/// Without camera access: a dim desk with a sample code drifting in the
/// frame, so the scan reads without a Mac. The code isn't decodable.
struct SimulatedCameraFeed: View {
  var isRunning: Bool

  var body: some View {
    TimelineView(.animation(minimumInterval: 1 / 30, paused: !isRunning)) { context in
      let t = context.date.timeIntervalSinceReferenceDate
      Canvas { canvas, size in
        canvas.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(
          Gradient(colors: [Color(white: 0.16), Color(white: 0.07)]),
          startPoint: .zero, endPoint: CGPoint(x: size.width, y: size.height)
        ))
        // A hand holding a phone: the code drifts a few points and tilts a little.
        let drift = CGSize(width: sin(t * 0.9) * 4, height: cos(t * 0.7) * 3)
        let side = size.width * 0.58
        let origin = CGPoint(x: (size.width - side) / 2 + drift.width, y: (size.height - side) / 2 + drift.height)
        var plate = canvas
        plate.translateBy(x: origin.x + side / 2, y: origin.y + side / 2)
        plate.rotate(by: .degrees(sin(t * 0.5) * 1.5))
        plate.translateBy(x: -side / 2, y: -side / 2)
        plate.fill(Path(roundedRect: CGRect(x: -10, y: -10, width: side + 20, height: side + 20), cornerRadius: 8), with: .color(Color(white: 0.92)))
        let modules = 25
        let cell = side / CGFloat(modules)
        for y in 0..<modules {
          for x in 0..<modules where Self.isDark(x, y, modules) {
            plate.fill(Path(CGRect(x: CGFloat(x) * cell, y: CGFloat(y) * cell, width: cell + 0.3, height: cell + 0.3)), with: .color(Color(white: 0.08)))
          }
        }
      }
    }
    .accessibilityHidden(true)
  }

  /// Three finder squares and a fixed scatter: QR-shaped, never a real code.
  static func isDark(_ x: Int, _ y: Int, _ n: Int) -> Bool {
    for (fx, fy) in [(0, 0), (n - 7, 0), (0, n - 7)] where x >= fx && x < fx + 7 && y >= fy && y < fy + 7 {
      let a = x - fx, b = y - fy
      return a == 0 || a == 6 || b == 0 || b == 6 || (2...4).contains(a) && (2...4).contains(b)
    }
    return (x * 17 + y * 31 + x * y * 7) % 11 < 5
  }
}
