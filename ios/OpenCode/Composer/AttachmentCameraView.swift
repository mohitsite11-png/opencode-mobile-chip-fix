import AVFoundation
import SwiftUI
import UIKit

/// A still camera presented full screen; the preview fills the display while
/// the controls stay inside the safe area.
struct AttachmentCameraView: View {
  let onCapture: (Data) -> Void
  let onBack: () -> Void
  /// The + sheet keeps this same preview mounted from tile to full screen.
  var isEmbeddedInSheet = false
  var isActive = true

  private var showsControls: Bool { isActive }
  private var closesOnBack: Bool { !isEmbeddedInSheet }

  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.openURL) private var openURL
  @State private var camera = AttachmentCameraState()

  var body: some View {
    ZStack {
      if !isEmbeddedInSheet || isActive || camera.isVisible || camera.canCapture {
        AttachmentCameraPreview(
          capture: camera.capture,
          isInteractive: showsControls && camera.canCapture && camera.zoom != nil,
          onPinch: { phase in camera.pinch(phase) },
          onFocus: { point, devicePoint, lock in camera.focus(at: point, devicePoint: devicePoint, lock: lock) }
        )
        .overlay { AttachmentFocusIndicator(mark: camera.focusMark) }
        .background(.black)
        .ignoresSafeArea()
        .accessibilityElement()
        .accessibilityLabel("Viewfinder")
        .accessibilityValue(camera.zoom.map { CameraZoomModel.label($0.displayed(camera.zoomState.shownFactor), active: true) } ?? "")
        .accessibilityAdjustableAction { direction in
          switch direction {
          case .increment: camera.stepZoom(up: true)
          case .decrement: camera.stepZoom(up: false)
          @unknown default: break
          }
        }
        .accessibilityHidden(!camera.canCapture || !(camera.zoom?.canZoom ?? false))
      }

      #if DEBUG || PERF
      if isEmbeddedInSheet, PhotoLibraryClient.isLabFixture {
        LinearGradient(
          colors: [Color(red: 0.24, green: 0.30, blue: 0.38), Color(red: 0.09, green: 0.11, blue: 0.14)],
          startPoint: .topLeading,
          endPoint: .bottomTrailing
        )
        .ignoresSafeArea()
        .overlay {
          if showsControls {
            Circle()
              .strokeBorder(.yellow.opacity(0.65), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
              .frame(width: 132, height: 132)
          } else {
            Image(systemName: "camera").font(.title2).accessibilityHidden(true)
          }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      }
      #endif

      if showsControls, let message = camera.message {
        VStack(spacing: 12) {
          Text(message)
            .font(.subheadline)
            .multilineTextAlignment(.center)
          if camera.needsSettings {
            Button("Open Settings") {
              guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
              openURL(url)
            }
          } else if camera.canRetry {
            Button("Try Again") { camera.activate() }
          }
        }
        .padding(12)
        .background(.black.opacity(0.7))
        .padding(.horizontal, 16)
        .padding(.bottom, 72)
      }

      if showsControls { AttachmentCameraControls(
        canCapture: camera.canCapture,
        canFlip: camera.canFlip,
        flash: camera.hasFlash ? camera.flash : nil,
        zoom: camera.zoom,
        zoomFactor: camera.zoomState.shownFactor,
        isPinching: camera.zoomState.isPinching,
        isFocusLocked: camera.isFocusLocked,
        onClose: {
          if closesOnBack { camera.close() }
          onBack()
        },
        onShutter: { camera.takePhoto() },
        onFlip: { camera.flip() },
        onFlash: { camera.flash = camera.flash.next },
        onLens: { camera.select($0) }
      ) }
      if !showsControls && !camera.canCapture {
        Color(.tertiarySystemFill)
        Image(systemName: "camera").font(.title2).accessibilityHidden(true)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .clipped()
    .foregroundStyle(.white)
    .onAppear {
      camera.onCapture = onCapture
      camera.reduceMotion = reduceMotion
      updateActivity()
    }
    .onChange(of: reduceMotion) { _, value in camera.reduceMotion = value }
    .onChange(of: scenePhase) { _, _ in updateActivity() }
    .onChange(of: isActive) { _, _ in updateActivity() }
    .onDisappear { camera.close() }
  }

  private func updateActivity() {
    #if DEBUG || PERF
    let labFixture = isEmbeddedInSheet && PhotoLibraryClient.isLabFixture
    camera.usesLabFixture = labFixture
    #else
    let labFixture = false
    #endif
    let activity = AttachmentCameraActivity(
      visible: isActive, sceneActive: scenePhase == .active,
      // Hidden, it never activates: no need to ask the system.
      authorized: labFixture || (isActive && AVCaptureDevice.authorizationStatus(for: .video) == .authorized),
      requestsAccess: isActive
    )
    camera.isVisible = activity.shouldActivate
    if activity.shouldActivate {
      camera.onCapture = onCapture
      if !camera.canCapture, !camera.isActivating { camera.activate() }
    } else {
      camera.pause()
    }
  }
}

/// The tile never prompts for permission and no hidden/background camera runs.
nonisolated struct AttachmentCameraActivity: Equatable {
  var visible: Bool
  var sceneActive: Bool
  var authorized: Bool
  var requestsAccess: Bool
  var shouldActivate: Bool { visible && sceneActive && (authorized || requestsAccess) }
}

/// The camera's controls, independent of the capture session so they can be
/// rendered over a placeholder in tests.
struct AttachmentCameraControls: View {
  var canCapture: Bool
  var canFlip: Bool
  /// nil hides the flash button (front camera, or no flash).
  var flash: AttachmentCameraFlash?
  var zoom: CameraZoomModel?
  var zoomFactor: Double
  var isPinching = false
  var isFocusLocked = false
  var onClose: () -> Void = {}
  var onShutter: () -> Void = {}
  var onFlip: () -> Void = {}
  var onFlash: () -> Void = {}
  var onLens: (CameraZoomModel.Preset) -> Void = { _ in }
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        if let flash {
          Button(action: onFlash) {
            Image(systemName: flash.systemImage)
              .foregroundStyle(flash == .off ? Color.white : Color.yellow)
              .contentTransition(.symbolEffect(.replace))
              .openCodeGlassCircle(tint: .black.opacity(0.3))
          }
          .disabled(!canCapture)
          .opacity(canCapture ? 1 : 0.35)
          .accessibilityLabel("Flash")
          .accessibilityValue(flash.accessibilityValue)
          .accessibilityShowsLargeContentViewer()
        } else {
          Color.clear.frame(width: 44, height: 44)
        }
        Spacer()
        if isFocusLocked {
          Text("AE/AF Lock")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.yellow, in: .capsule)
            .motionMicroTransition()
        }
        Spacer()
        Color.clear.frame(width: 44, height: 44)
      }
      .padding(.horizontal, 20)
      .padding(.top, 8)
      .animation(Motion.microIn.animation(isFocusLocked ? .enter : .exit, reduceMotion: reduceMotion), value: isFocusLocked)

      Spacer()

      if let zoom, zoom.canZoom {
        AttachmentLensPicker(zoom: zoom, factor: zoomFactor, isPinching: isPinching, onSelect: onLens)
          .disabled(!canCapture)
          .opacity(canCapture ? 1 : 0.35)
          .padding(.bottom, 14)
      }

      HStack {
        Button(action: onClose) {
          Image(systemName: "xmark")
            .openCodeGlassCircle(tint: .black.opacity(0.3))
        }
        .accessibilityLabel("Close camera")
        Spacer()
        Button(action: onShutter) {
          Circle()
            .fill(.white)
            .padding(5)
            .overlay(Circle().strokeBorder(.white, lineWidth: 2))
            .frame(width: 58, height: 58)
            .opacity(canCapture ? 1 : 0.35)
        }
        .disabled(!canCapture)
        .accessibilityLabel("Take photo")
        Spacer()
        if canFlip {
          Button(action: onFlip) {
            Image(systemName: "arrow.triangle.2.circlepath")
              .openCodeGlassCircle(tint: .black.opacity(0.3))
          }
          .disabled(!canCapture)
          .accessibilityLabel("Switch Camera")
        } else {
          Color.clear.frame(width: 44, height: 44)
        }
      }
      .padding(.horizontal, 20)
      .padding(.bottom, 18)
    }
    .font(.system(size: 20))
    .buttonStyle(.plain)
    .environment(\.colorScheme, .dark)
    .foregroundStyle(.white)
  }
}

/// Round lens buttons like Camera's: the active one is larger and shows the
/// live zoom, the others their lens's factor.
private struct AttachmentLensPicker: View {
  let zoom: CameraZoomModel
  let factor: Double
  let isPinching: Bool
  let onSelect: (CameraZoomModel.Preset) -> Void

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let active = zoom.activePreset(at: factor)
    let live = CameraZoomModel.label(zoom.displayed(factor), active: true)
    HStack(spacing: 0) {
      ForEach(zoom.presets) { preset in
        let isActive = preset == active
        Button {
          onSelect(preset)
        } label: {
          Text(isActive ? live : CameraZoomModel.label(preset.displayFactor, active: false))
            .font(.system(size: isActive ? 13 : 12, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(isActive ? Color.yellow : Color.white)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .padding(.horizontal, 2)
            .frame(width: isActive ? 38 : 30, height: isActive ? 38 : 30)
            .background(.black.opacity(0.45), in: .circle)
            .openCodeTapTarget()
        }
        .accessibilityLabel(preset.accessibilityLabel)
        .accessibilityValue(isActive ? live : "")
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityShowsLargeContentViewer {
          Text(isActive ? live : CameraZoomModel.label(preset.displayFactor, active: true))
        }
      }
    }
    .padding(2)
    .openCodeGlass(in: .capsule, tint: .black.opacity(0.25))
    .animation(Motion.microIn.animation(reduceMotion: reduceMotion), value: active?.id)
    .haptic(.selection, trigger: active?.id) { _, _ in isPinching }
  }
}

nonisolated struct AttachmentFocusMark: Equatable, Sendable {
  var id = UUID()
  var point: CGPoint
  var locked: Bool
}

/// Camera's brief yellow square where a tap focused; it pulses once on a lock.
struct AttachmentFocusIndicator: View {
  let mark: AttachmentFocusMark?

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ZStack {
      if let mark {
        Rectangle()
          .strokeBorder(.yellow, lineWidth: 1.5)
          .frame(width: mark.locked ? 92 : 76, height: mark.locked ? 92 : 76)
          .position(mark.point)
          .id(mark.id)
          // In from a larger square; out as a plain fade. Under Reduce Motion
          // it only fades.
          .transition(.asymmetric(
            insertion: .scale(scale: MotionReduce.scale(1.4, reduceMotion: reduceMotion)).combined(with: .opacity),
            removal: .opacity
          ))
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
    .animation(Motion.microIn.animation(mark == nil ? .exit : .enter, reduceMotion: reduceMotion), value: mark?.id)
  }
}

@Observable
final class AttachmentCameraState {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  var message: String? = "Opening camera…"
  var needsSettings = false
  var canRetry = false
  var canCapture = false
  var canFlip = false
  var isVisible = false
  var isActivating = false
  var zoom: CameraZoomModel?
  var zoomState = CameraZoomState()
  var hasFlash = false
  var flash = AttachmentCameraFlash.off
  var focusMark: AttachmentFocusMark?
  var isFocusLocked = false
  var onCapture: ((Data) -> Void)?
  @ObservationIgnored var reduceMotion = false
  #if DEBUG || PERF
  @ObservationIgnored var usesLabFixture = false
  #endif
  private var generation: UUID?

  // Only camera-local presentation state lives here; the parent owns attachments.
  /// Made the first time something needs it (the preview, activating):
  /// the + sheet's resting viewfinder pauses and closes without one, so a
  /// session screen never builds an `AVCaptureSession` it doesn't open.
  @ObservationIgnored private var madeCapture: AttachmentCaptureSession?
  var hasCaptureSession: Bool { madeCapture != nil }
  fileprivate var capture: AttachmentCaptureSession {
    if let madeCapture { return madeCapture }
    let made = makeCapture()
    madeCapture = made
    return made
  }

  private func makeCapture() -> AttachmentCaptureSession {
    AttachmentCaptureSession { [weak self] generation, event in
      Task { @MainActor [weak self] in
        guard let self, self.isVisible, self.generation == generation else { return }
        switch event {
        case let .ready(readiness):
          self.isActivating = false
          self.canCapture = true
          self.canFlip = readiness.canFlip
          self.message = nil
          self.canRetry = false
          self.zoom = CameraZoomModel(readiness.device)
          self.zoomState.reset(to: readiness.zoom)
          self.hasFlash = readiness.hasFlash
          self.isFocusLocked = false
        case let .zoom(factor, ramp):
          self.zoomState.rampProgressed(ramp, to: factor)
        case .focusReset:
          self.isFocusLocked = false
        case let .failure(message, retry):
          self.isActivating = false
          self.message = message
          self.canCapture = false
          self.canRetry = retry
          self.resetInteraction()
        case let .captureFailed(message):
          self.message = message
          self.canCapture = true
        case let .photo(data):
          let callback = self.onCapture
          self.close()
          callback?(data)
        }
      }
    }
  }

  func activate() {
    guard isVisible else { return }
    let generation = UUID()
    self.generation = generation
    #if DEBUG || PERF
    if usesLabFixture {
      isActivating = false
      canCapture = true
      canFlip = true
      canRetry = false
      needsSettings = false
      message = nil
      return
    }
    #endif
    isActivating = true
    canCapture = false
    canRetry = false
    needsSettings = false
    message = "Opening camera…"
    Task { @MainActor [weak self] in
      var status = AVCaptureDevice.authorizationStatus(for: .video)
      if status == .notDetermined {
        _ = await AVCaptureDevice.requestAccess(for: .video)
        status = AVCaptureDevice.authorizationStatus(for: .video)
      }
      guard let self, self.isVisible, self.generation == generation else { return }
      guard status == .authorized else {
        self.isActivating = false
        self.needsSettings = true
        self.message = status == .restricted
          ? "Camera access is restricted."
          : "Allow camera access in Settings to take a photo."
        return
      }
      self.capture.start(generation: generation)
    }
  }

  func pause() {
    generation = nil
    isActivating = false
    canCapture = false
    resetInteraction()
    madeCapture?.stop()
  }

  /// Ends any pinch, ramp, focus square, and lock badge; the session resumes
  /// continuous focus when it next reports ready.
  private func resetInteraction() {
    zoomState.reset(to: zoomState.factor)
    focusMark = nil
    isFocusLocked = false
  }

  func close() {
    isVisible = false
    pause()
    onCapture = nil
  }

  func takePhoto() {
    guard canCapture, let generation else { return }
    #if DEBUG || PERF
    if usesLabFixture {
      guard let data = PhotoLibraryClient.renderLabCameraCapture() else { return }
      onCapture?(data)
      return
    }
    #endif
    canCapture = false
    message = nil
    capture.takePhoto(generation: generation, flash: hasFlash ? flash : .off)
  }

  func flip() {
    guard canCapture, canFlip, let generation else { return }
    canCapture = false
    resetInteraction()
    capture.flip(generation: generation)
  }

  fileprivate func pinch(_ phase: AttachmentCameraPreview.Pinch) {
    guard canCapture, let zoom, let generation else {
      zoomState.endPinch()
      return
    }
    switch phase {
    case .began:
      zoomState.beginPinch()
    case let .changed(scale):
      guard let factor = zoomState.pinch(scale: scale, in: zoom) else { return }
      capture.zoom(to: factor, ramp: nil, generation: generation)
    case .ended:
      zoomState.endPinch()
    }
  }

  func select(_ preset: CameraZoomModel.Preset) {
    guard canCapture, let zoom, let generation else { return }
    let (target, ramp) = zoomState.select(preset, in: zoom, animated: !reduceMotion)
    capture.zoom(to: target, ramp: ramp, generation: generation)
  }

  func stepZoom(up: Bool) {
    guard canCapture, let zoom, let generation else { return }
    capture.zoom(to: zoomState.step(up: up, in: zoom), ramp: nil, generation: generation)
  }

  func focus(at point: CGPoint, devicePoint: CGPoint, lock: Bool) {
    guard canCapture, zoom != nil, let generation else { return }
    let mark = AttachmentFocusMark(point: point, locked: lock)
    focusMark = mark
    isFocusLocked = lock
    capture.focus(at: devicePoint, lock: lock, generation: generation)
    Task { @MainActor [weak self] in
      // motion-allow: sleep-visual-timer -- the focus square's dwell, as long as the system Camera's
      try? await Task.sleep(for: .seconds(lock ? 1.6 : 1.1))
      if self?.focusMark?.id == mark.id { self?.focusMark = nil }
    }
  }
}

private struct AttachmentCameraPreview: UIViewRepresentable {
  enum Pinch { case began, changed(Double), ended }

  let capture: AttachmentCaptureSession
  let isInteractive: Bool
  let onPinch: (Pinch) -> Void
  /// The point in this view, the same point in the device's coordinates, and whether to lock.
  let onFocus: (CGPoint, CGPoint, Bool) -> Void

  func makeUIView(context: Context) -> PreviewView {
    let view = PreviewView()
    view.capture = capture
    view.layer.addSublayer(capture.preview)
    view.installGestures()
    return view
  }

  func updateUIView(_ view: PreviewView, context: Context) {
    view.isUserInteractionEnabled = isInteractive
    view.onPinch = onPinch
    view.onFocus = onFocus
  }

  static func dismantleUIView(_ view: PreviewView, coordinator: ()) {
    view.capture?.stop()
  }

  final class PreviewView: UIView {
    var capture: AttachmentCaptureSession?
    var onPinch: ((Pinch) -> Void)?
    var onFocus: ((CGPoint, CGPoint, Bool) -> Void)?

    func installGestures() {
      let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
      let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed))
      press.minimumPressDuration = 0.5
      let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
      tap.require(toFail: press)
      for recognizer in [pinch, press, tap] { addGestureRecognizer(recognizer) }
    }

    @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
      switch recognizer.state {
      case .began:
        onPinch?(.began)
        onPinch?(.changed(recognizer.scale))
      case .changed: onPinch?(.changed(recognizer.scale))
      default: onPinch?(.ended)
      }
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
      guard recognizer.state == .ended else { return }
      focus(at: recognizer.location(in: self), lock: false)
    }

    @objc private func pressed(_ recognizer: UILongPressGestureRecognizer) {
      guard recognizer.state == .began else { return }
      focus(at: recognizer.location(in: self), lock: true)
    }

    private func focus(at point: CGPoint, lock: Bool) {
      guard let preview = capture?.preview else { return }
      // Accounts for aspect fill, rotation, and front mirroring.
      let devicePoint = preview.captureDevicePointConverted(fromLayerPoint: layer.convert(point, to: preview))
      guard (0...1).contains(devicePoint.x), (0...1).contains(devicePoint.y) else { return }
      onFocus?(point, devicePoint, lock)
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      capture?.preview.frame = bounds
      let angle: CGFloat
      switch window?.windowScene?.effectiveGeometry.interfaceOrientation {
      case .landscapeLeft: angle = 180
      case .landscapeRight: angle = 0
      case .portraitUpsideDown: angle = 270
      default: angle = 90
      }
      capture?.rotatePreview(to: angle)
    }
  }
}

extension CameraDeviceDescription {
  nonisolated init(_ device: AVCaptureDevice) {
    let constituents = device.isVirtualDevice ? device.constituentDevices : [device]
    self.init(
      position: device.position == .front ? .front : .back,
      lenses: constituents.map { lens in
        switch lens.deviceType {
        case .builtInUltraWideCamera: .ultraWide
        case .builtInTelephotoCamera: .telephoto
        default: .wide
        }
      },
      switchOverFactors: device.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue),
      minZoom: Double(device.minAvailableVideoZoomFactor),
      maxZoom: Double(device.maxAvailableVideoZoomFactor),
      nativeCropFactors: device.activeFormat.secondaryNativeResolutionZoomFactors.map(Double.init)
    )
  }
}

/// Like PairingScanner's queue box: session configuration, connections, capture,
/// device configuration (zoom, focus, exposure), delegate state, start and stop
/// are confined to `queue`. On the main thread only preview layer geometry and
/// point conversion are touched; its session binding is immutable. Delegate
/// and observer callbacks extract owned values before hopping onto the queue.
nonisolated private final class AttachmentCaptureSession: NSObject, @unchecked Sendable,
  AVCapturePhotoCaptureDelegate
{
  nonisolated struct Readiness: Sendable {
    var canFlip: Bool
    var device: CameraDeviceDescription
    var zoom: Double
    var hasFlash: Bool
  }

  nonisolated enum Event: Sendable {
    case ready(Readiness)
    /// A lens button's ramp progressing; direct zooms aren't echoed.
    case zoom(Double, ramp: UUID)
    case focusReset
    case failure(String, retry: Bool)
    case captureFailed(String)
    case photo(Data)
  }

  /// Zoom ramps in powers of two per second: 0.5× to 3× in under half a second.
  private static let zoomRampRate: Float = 6

  let preview: AVCaptureVideoPreviewLayer
  private let session: AVCaptureSession
  private let output = AVCapturePhotoOutput()
  private let queue = DispatchQueue(label: "ai.opencode.attachment-camera")
  private let onEvent: @Sendable (UUID, Event) -> Void
  private var input: AVCaptureDeviceInput?
  private var rotation: AVCaptureDevice.RotationCoordinator?
  private var generation: UUID?
  private var pendingID: Int64?
  private var pendingData: Data?
  private var pendingError: String?
  private var observers: [NSObjectProtocol] = []
  private var deviceObserver: NSObjectProtocol?
  private var zoomObservation: NSKeyValueObservation?
  private var ramp: (id: UUID, target: CGFloat)?
  private var previewAngle: CGFloat = 90

  init(onEvent: @escaping @Sendable (UUID, Event) -> Void) {
    let session = AVCaptureSession()
    self.session = session
    preview = AVCaptureVideoPreviewLayer(session: session)
    preview.videoGravity = .resizeAspectFill
    self.onEvent = onEvent
    super.init()
  }

  deinit {
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    if let deviceObserver { NotificationCenter.default.removeObserver(deviceObserver) }
    zoomObservation?.invalidate()
  }

  /// The best camera at a position: the back's virtual multi-lens device when
  /// there is one, so the ultra wide and telephoto are reachable by zoom.
  private static func device(at position: AVCaptureDevice.Position) -> AVCaptureDevice? {
    let types: [AVCaptureDevice.DeviceType] = position == .back
      ? [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
      : [.builtInWideAngleCamera]
    for type in types {
      if let device = AVCaptureDevice.default(type, for: .video, position: position) { return device }
    }
    return nil
  }

  func start(generation: UUID) {
    queue.async {
      self.generation = generation
      self.pendingID = nil
      self.pendingData = nil
      self.pendingError = nil
      if self.input == nil {
        guard let device = Self.device(at: .back) ?? AVCaptureDevice.default(for: .video) else {
          self.emit(.failure("No camera available on this device.", retry: false))
          return
        }
        do {
          let input = try AVCaptureDeviceInput(device: device)
          self.session.beginConfiguration()
          self.session.sessionPreset = .photo
          guard self.session.canAddInput(input), self.session.canAddOutput(self.output) else {
            self.session.commitConfiguration()
            self.emit(.failure("Camera is unavailable.", retry: true))
            return
          }
          self.session.addInput(input)
          self.session.addOutput(self.output)
          self.input = input
          self.rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
          self.session.commitConfiguration()
          self.prepare(device)
          self.observeSession()
        } catch {
          self.emit(.failure("Couldn’t open the camera.", retry: true))
          return
        }
      }
      self.updatePreview()
      if !self.session.isRunning {
        self.resumeContinuousFocus()
        self.session.startRunning()
      }
      self.reportReadiness()
    }
  }

  func stop() {
    queue.async {
      self.generation = nil
      self.pendingID = nil
      self.pendingData = nil
      self.pendingError = nil
      self.ramp = nil
      if self.session.isRunning { self.session.stopRunning() }
    }
  }

  func rotatePreview(to angle: CGFloat) {
    queue.async {
      self.previewAngle = angle
      self.updatePreview()
    }
  }

  private func updatePreview() {
    let angle = previewAngle
    let isFront = input?.device.position == .front
    let preview = self.preview
    DispatchQueue.main.async {
      guard let connection = preview.connection else { return }
      if connection.isVideoRotationAngleSupported(angle) {
        connection.videoRotationAngle = angle
      }
      if connection.isVideoMirroringSupported {
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = isFront
      }
    }
  }

  func takePhoto(generation: UUID, flash: AttachmentCameraFlash) {
    queue.async {
      guard self.generation == generation else { return }
      guard self.pendingID == nil, self.session.isRunning, !self.session.isInterrupted,
        let connection = self.output.connection(with: .video), connection.isActive
      else {
        self.emit(.failure("Camera is temporarily unavailable.", retry: true))
        return
      }
      let angle = self.rotation?.videoRotationAngleForHorizonLevelCapture ?? self.previewAngle
      if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
      // Keep the camera's EXIF orientation in fileDataRepresentation; the parent
      // decodes and resizes the image. Front photos are unmirrored, like Camera.
      if connection.isVideoMirroringSupported {
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = false
      }
      let settings = AVCapturePhotoSettings()
      let mode: AVCaptureDevice.FlashMode = switch flash {
      case .off: .off
      case .auto: .auto
      case .on: .on
      }
      if self.output.supportedFlashModes.contains(mode) { settings.flashMode = mode }
      self.pendingID = settings.uniqueID
      self.pendingData = nil
      self.pendingError = nil
      self.output.capturePhoto(with: settings, delegate: self)
    }
  }

  func flip(generation: UUID) {
    queue.async {
      guard self.generation == generation, self.pendingID == nil, let previous = self.input else { return }
      let position: AVCaptureDevice.Position = previous.device.position == .front ? .back : .front
      guard let device = Self.device(at: position),
        let replacement = try? AVCaptureDeviceInput(device: device)
      else {
        self.emit(.captureFailed("Couldn’t switch cameras."))
        return
      }
      self.session.beginConfiguration()
      self.session.removeInput(previous)
      if self.session.canAddInput(replacement) {
        self.session.addInput(replacement)
        self.input = replacement
        self.rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
      } else {
        self.session.addInput(previous)
      }
      self.session.commitConfiguration()
      if self.input === replacement { self.prepare(device) }
      self.updatePreview()
      self.reportReadiness()
    }
  }

  /// Sets the zoom directly, or ramps to it when given a ramp ID, whose
  /// progress is then reported until it arrives.
  func zoom(to factor: Double, ramp id: UUID?, generation: UUID) {
    queue.async {
      guard self.generation == generation, let device = self.input?.device,
        (try? device.lockForConfiguration()) != nil
      else { return }
      let target = min(max(CGFloat(factor), device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
      if let id {
        self.ramp = (id, target)
        device.ramp(toVideoZoomFactor: target, withRate: Self.zoomRampRate)
      } else {
        self.ramp = nil
        if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
        device.videoZoomFactor = target
      }
      device.unlockForConfiguration()
    }
  }

  /// Focuses and exposes once at a device point, then holds. A tap releases
  /// back to continuous when the scene changes; a lock holds until the next tap.
  func focus(at point: CGPoint, lock: Bool, generation: UUID) {
    queue.async {
      guard self.generation == generation, let device = self.input?.device,
        (try? device.lockForConfiguration()) != nil
      else { return }
      if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
        device.focusPointOfInterest = point
        device.focusMode = .autoFocus
      }
      if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.autoExpose) {
        device.exposurePointOfInterest = point
        device.exposureMode = .autoExpose
      }
      device.isSubjectAreaChangeMonitoringEnabled = !lock
      device.unlockForConfiguration()
    }
  }

  /// A newly attached device starts at 1× (the wide lens) with continuous
  /// focus and exposure, and reports zoom changes, including ramps.
  private func prepare(_ device: AVCaptureDevice) {
    let zoom = CameraZoomModel(CameraDeviceDescription(device))
    if (try? device.lockForConfiguration()) != nil {
      device.videoZoomFactor = CGFloat(zoom.defaultFactor)
      Self.resumeContinuousFocus(device)
      device.unlockForConfiguration()
    }
    ramp = nil
    zoomObservation?.invalidate()
    zoomObservation = device.observe(\.videoZoomFactor, options: [.new]) { [weak self] _, change in
      guard let self, let factor = change.newValue else { return }
      self.queue.async {
        guard let ramp = self.ramp else { return }
        if abs(factor - ramp.target) < 0.001 { self.ramp = nil }
        self.emit(.zoom(Double(factor), ramp: ramp.id))
      }
    }
    let center = NotificationCenter.default
    if let deviceObserver { center.removeObserver(deviceObserver) }
    deviceObserver = center.addObserver(
      forName: AVCaptureDevice.subjectAreaDidChangeNotification, object: device, queue: nil
    ) { [weak self] _ in
      guard let self else { return }
      self.queue.async {
        self.resumeContinuousFocus()
        self.emit(.focusReset)
      }
    }
  }

  /// Releases a tap's focus or an AE/AF Lock, as after a scene change or a restart.
  private func resumeContinuousFocus() {
    guard let device = input?.device, (try? device.lockForConfiguration()) != nil else { return }
    Self.resumeContinuousFocus(device)
    device.unlockForConfiguration()
  }

  /// Call between lockForConfiguration and unlockForConfiguration.
  private static func resumeContinuousFocus(_ device: AVCaptureDevice) {
    let center = CGPoint(x: 0.5, y: 0.5)
    if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = center }
    if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
    if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = center }
    if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
    device.isSubjectAreaChangeMonitoringEnabled = false
  }

  private func reportReadiness() {
    guard session.isRunning, !session.isInterrupted else {
      emit(.failure("Camera is temporarily unavailable.", retry: true))
      return
    }
    guard pendingID == nil, let device = input?.device else { return }
    let opposite: AVCaptureDevice.Position = device.position == .front ? .back : .front
    emit(.ready(Readiness(
      canFlip: Self.device(at: opposite) != nil,
      device: CameraDeviceDescription(device),
      zoom: Double(device.videoZoomFactor),
      hasFlash: device.position == .back && device.hasFlash && output.supportedFlashModes.contains(.on)
    )))
  }

  private func emit(_ event: Event) {
    guard let generation else { return }
    onEvent(generation, event)
  }

  private func observeSession() {
    let center = NotificationCenter.default
    observers = [
      center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] _ in
        guard let self else { return }
        self.queue.async { self.emit(.failure("Camera interrupted. It will resume when available.", retry: false)) }
      },
      center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
        guard let self else { return }
        self.queue.async {
          guard self.generation != nil else { return }
          self.resumeContinuousFocus()
          if !self.session.isRunning { self.session.startRunning() }
          self.reportReadiness()
        }
      },
      center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] _ in
        guard let self else { return }
        self.queue.async { self.emit(.failure("Camera stopped. Try again.", retry: true)) }
      }
    ]
  }

  func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
    let id = photo.resolvedSettings.uniqueID
    let data = error == nil ? photo.fileDataRepresentation() : nil
    queue.async {
      guard self.pendingID == id else { return }
      self.pendingData = data
      if data == nil { self.pendingError = "Couldn’t capture the photo. Try again." }
    }
  }

  func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
    let id = resolvedSettings.uniqueID
    let failed = error != nil
    queue.async {
      guard self.pendingID == id else { return }
      let data = self.pendingData
      let message = self.pendingError
      self.pendingID = nil
      self.pendingData = nil
      self.pendingError = nil
      if !failed, let data {
        self.emit(.photo(data))
      } else if self.session.isRunning, !self.session.isInterrupted {
        self.emit(.captureFailed(message ?? "Couldn’t capture the photo. Try again."))
      } else {
        self.emit(.failure("Camera is temporarily unavailable.", retry: true))
      }
    }
  }
}
