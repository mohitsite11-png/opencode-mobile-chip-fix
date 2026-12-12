import AVFoundation
import ComposableArchitecture
import SwiftUI
import UIKit

/// Camera scanner for the QR code printed by `opencode pair`.
///
/// AVFoundation rather than VisionKit's DataScannerViewController: this only
/// needs one symbology, and AVFoundation reports `isAvailable` honestly on the
/// simulator (DataScanner is simply unsupported there).
struct PairingScannerView: View {
  let onScanned: (String) -> Void
  let onCancel: () -> Void

  @Dependency(\.pasteboard) private var pasteboard
  @Environment(\.openURL) private var openURL
  @State private var cameraAccess = AVCaptureDevice.authorizationStatus(for: .video)
  @State private var pasteFailed = false

  private var isAccessDenied: Bool {
    cameraAccess == .denied || cameraAccess == .restricted
  }

  var body: some View {
    NavigationStack {
      ZStack {
        Color.black.ignoresSafeArea()

        if !PairingScannerView.isCameraAvailable {
          // The simulator has no camera; pasting the pairing link is the
          // equivalent path (and a legitimate fallback on device too).
          fallback(
            symbol: "camera.metering.unknown",
            title: "No Camera Available",
            message: "Copy the link that `opencode pair --remote` prints on your computer, then paste it here."
          )
        } else if isAccessDenied {
          fallback(
            symbol: "camera.fill",
            title: "Camera Access Is Off",
            message: "Allow camera access in Settings to scan the QR code, or paste the link that `opencode pair --remote` prints.",
            settings: cameraAccess == .denied
          )
        } else {
          // The capture session is built once, when the scanner appears. Built
          // while the permission prompt is up, it never starts after Allow, so
          // wait for access before creating it.
          if cameraAccess == .authorized {
            CameraScanner(onScanned: onScanned)
              .ignoresSafeArea()
          }
          viewfinder
        }
      }
      .navigationTitle("Scan Pairing Code")
      .screenName("Scan Pairing Code")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button("Cancel") { onCancel() }
        }
        ToolbarItem(placement: .topBarTrailing) {
          if PairingScannerView.isCameraAvailable, !isAccessDenied {
            Button("Paste") { paste() }
          }
        }
      }
      .toolbarColorScheme(.dark, for: .navigationBar)
      .toolbarBackground(.visible, for: .navigationBar)
      .toolbarBackground(Color.black, for: .navigationBar)
      .alert("Nothing to Paste", isPresented: $pasteFailed) {
        Button("OK", role: .cancel) {}
      } message: {
        Text("Your clipboard doesn’t have a pairing link. Copy the link that opencode pair --remote prints, then try again.")
      }
      .task {
        guard cameraAccess == .notDetermined, PairingScannerView.isCameraAvailable else { return }
        _ = await AVCaptureDevice.requestAccess(for: .video)
        cameraAccess = AVCaptureDevice.authorizationStatus(for: .video)
      }
    }
    .environment(\.colorScheme, .dark)
  }

  private var viewfinder: some View {
    VStack(spacing: 28) {
      Spacer()
      RoundedRectangle(cornerRadius: 28, style: .continuous)
        .strokeBorder(.white.opacity(0.9), lineWidth: 3)
        .frame(width: 250, height: 250)
        .accessibilityHidden(true)
      Spacer()
      VStack(spacing: 6) {
        Text("Point your camera at the QR code")
          .font(.headline)
        Text("Run \(Text("opencode pair --remote").font(.custom("BerkeleyMonoVariable-Regular", size: 15, relativeTo: .subheadline))) on your computer to show it.")
          .font(.subheadline)
          .foregroundStyle(.white.opacity(0.8))
      }
      .multilineTextAlignment(.center)
      .foregroundStyle(.white)
      .padding(.horizontal, 20)
      .padding(.vertical, 14)
      .background(.black.opacity(0.6), in: .rect(cornerRadius: 18))
      .padding(.horizontal, 24)
      .padding(.bottom, 32)
    }
  }

  private func fallback(symbol: String, title: String, message: LocalizedStringKey, settings: Bool = false) -> some View {
    VStack(spacing: 16) {
      Image(systemName: symbol)
        .font(.largeTitle)
        .foregroundStyle(.white.opacity(0.75))
        .accessibilityHidden(true)
      Text(title)
        .font(.headline)
        .foregroundStyle(.white)
      Text(message)
        .font(.subheadline)
        .foregroundStyle(.white.opacity(0.75))
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
      VStack(spacing: 12) {
        if settings {
          Button {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
          } label: {
            Text("Open Settings").frame(maxWidth: .infinity)
          }
          .modifier(PasteButtonStyle(prominent: true))
        }
        Button { paste() } label: {
          Label("Paste Pairing Link", systemImage: "doc.on.clipboard").frame(maxWidth: .infinity)
        }
        .modifier(PasteButtonStyle(prominent: !settings))
      }
      .padding(.top, 8)
    }
    .padding(32)
  }

  private func paste() {
    guard let text = pasteboard.string(),
          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      pasteFailed = true
      return
    }
    onScanned(text)
  }

  static var isCameraAvailable: Bool {
    AVCaptureDevice.default(for: .video) != nil
  }
}

private struct PasteButtonStyle: ViewModifier {
  let prominent: Bool

  func body(content: Content) -> some View {
    if prominent {
      content
        .foregroundStyle(.black)
        .openCodePrimaryButton()
        .tint(.white)
    } else {
      content.openCodeSecondaryButton()
    }
  }
}

private struct CameraScanner: UIViewControllerRepresentable {
  let onScanned: (String) -> Void

  func makeUIViewController(context: Context) -> ScannerController {
    let controller = ScannerController()
    controller.onScanned = onScanned
    return controller
  }

  func updateUIViewController(_ controller: ScannerController, context: Context) {
    controller.onScanned = onScanned
  }
}

private final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
  var onScanned: ((String) -> Void)?
  private let capture = CaptureSession()
  private var hasScanned = false

  /// `AVCaptureSession` is not Sendable, and start/stop must not block the main
  /// thread. Confining those calls to one queue is what makes this safe, so the
  /// box asserts that invariant explicitly rather than silencing the check for
  /// all of AVFoundation with `@preconcurrency`.
  nonisolated final class CaptureSession: @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "ai.opencode.mobilecode.scanner")

    func start() {
      queue.async { if !self.session.isRunning { self.session.startRunning() } }
    }

    func stop() {
      queue.async { if self.session.isRunning { self.session.stopRunning() } }
    }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black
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

    let preview = AVCaptureVideoPreviewLayer(session: session)
    preview.videoGravity = .resizeAspectFill
    preview.frame = view.bounds
    view.layer.addSublayer(preview)
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    guard let preview = view.layer.sublayers?.first as? AVCaptureVideoPreviewLayer else { return }
    preview.frame = view.bounds
    preview.matchInterfaceOrientation(of: view)
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    capture.start()
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    capture.stop()
  }

  func metadataOutput(
    _: AVCaptureMetadataOutput,
    didOutput objects: [AVMetadataObject],
    from _: AVCaptureConnection
  ) {
    // One code per presentation: a QR in frame fires this repeatedly.
    guard !hasScanned,
          let code = objects.compactMap({ $0 as? AVMetadataMachineReadableCodeObject }).first,
          let text = code.stringValue
    else { return }
    hasScanned = true
    onScanned?(text)
  }
}

extension AVCaptureVideoPreviewLayer {
  /// The connection starts at portrait (90°) and never turns on its own, so
  /// without this the feed shows sideways on an iPad in landscape.
  func matchInterfaceOrientation(of view: UIView) {
    let angle: CGFloat = switch view.window?.windowScene?.effectiveGeometry.interfaceOrientation {
    case .landscapeLeft: 180
    case .landscapeRight: 0
    case .portraitUpsideDown: 270
    default: 90
    }
    guard let connection, connection.isVideoRotationAngleSupported(angle) else { return }
    connection.videoRotationAngle = angle
  }
}
