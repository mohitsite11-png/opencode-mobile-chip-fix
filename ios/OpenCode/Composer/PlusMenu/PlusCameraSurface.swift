import SwiftUI

/// The camera viewfinder opened from the photo sheet's camera button:
/// inactive while browsing photos so opening the sheet never starts
/// `AVCaptureSession`, and expanded from the button's measured tile on tap.
@MainActor @Observable
final class PlusCameraPresentation {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  var tile: CGRect = .zero
  var viewport: CGRect = .zero
  var expanded = false
  var mounted = false

  func reset() { expanded = false; mounted = false; tile = .zero; viewport = .zero }

  func shouldActivateCamera(sheetIsOpen: Bool) -> Bool {
    sheetIsOpen && expanded
  }

  func handleScenePhase(_ phase: ScenePhase) {
    if phase == .background {
      expanded = false
    }
  }

  func captureSourceFrame(
    fallback: CGRect = .zero,
    inset: CGFloat = PlusCameraTunables.captureInset.value
  ) -> CGRect {
    if expanded, viewport.width > 0, viewport.height > 0 {
      let side = max(min(viewport.width, viewport.height) - inset * 2, PhotoFlights.slotSide)
      return CGRect(
        x: viewport.midX - side / 2,
        y: viewport.midY - side / 2,
        width: side,
        height: side
      )
    }
    if tile != .zero { return tile }
    return fallback
  }
}

nonisolated enum PlusCameraTunables {
  static let captureInset = Tunable<CGFloat>("composer.camera.captureInset", "Shutter flight inset", default: 20, in: 0...80, step: 2)
  static let captureRadius = Tunable<CGFloat>("composer.camera.captureRadius", "Shutter flight corner radius", default: 24, in: 8...44, step: 1)
}

struct PlusCameraSurface: View {
  let presentation: PlusCameraPresentation
  let sheet: ComposerMorph
  let onCapture: (Data) -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    GeometryReader { proxy in
      let window = proxy.frame(in: .global)
      let active = presentation.shouldActivateCamera(sheetIsOpen: sheet.isOpen)
      let tile = presentation.tile.offsetBy(dx: -window.minX, dy: -window.minY)
      let full = CGRect(origin: .zero, size: proxy.size)
      let rect = (reduceMotion || presentation.expanded || tile == .zero) ? full : tile
      AttachmentCameraView(
        onCapture: { data in
          onCapture(data)
          close()
        },
        onBack: close,
        isEmbeddedInSheet: true,
        isActive: active
      )
      .frame(width: max(rect.width, 1), height: max(rect.height, 1))
      .clipped()
      .offset(x: rect.minX, y: rect.minY)
      .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
      .mask(alignment: .topLeading) {
        let clip = (reduceMotion || presentation.expanded) ? full : presentation.viewport.offsetBy(dx: -window.minX, dy: -window.minY)
        RoundedRectangle(cornerRadius: (reduceMotion || presentation.expanded) ? 0 : ComposerMorphTunables.topRadius.value)
          .frame(width: max(clip.width, 1), height: max(clip.height, 1))
          .offset(x: clip.minX, y: clip.minY)
      }
      .opacity(active ? Double(sheet.content) : 0)
      .transaction(value: sheet.isOpen) { transaction in
        if !sheet.isOpen, !presentation.expanded { transaction.animation = nil }
      }
      .animation(Motion.panelOpen.animation(presentation.expanded ? .enter : .exit, reduceMotion: reduceMotion), value: presentation.expanded)
      .allowsHitTesting(active)
      .accessibilityHidden(!active)
    }
    .ignoresSafeArea()
    .onChange(of: sheet.isOpen) { _, open in if !open { presentation.expanded = false } }
    .onChange(of: sheet.isShown) { _, shown in if !shown { presentation.expanded = false } }
    .onChange(of: scenePhase) { _, phase in presentation.handleScenePhase(phase) }
    .onDisappear { presentation.reset() }
  }

  private func close() {
    withAnimation(Motion.panelClose.animation(reduceMotion: reduceMotion)) {
      presentation.expanded = false
    }
  }
}
