import ComposableArchitecture
import SwiftUI
import UIKit

/// Snapshot of layout-affecting transcript tunables. Motion-only tunables
/// (`transcript.motion.*`) are excluded so adjusting a spring or duration
/// never reloads cells or interrupts an animation.
nonisolated struct TranscriptLayoutTuning: Equatable, Sendable {
  var flowHalf: CGFloat = TranscriptTunables.flowHalf.defaultValue
  var turnHalf: CGFloat = TranscriptTunables.turnHalf.defaultValue
  var sectionHalf: CGFloat = TranscriptTunables.sectionHalf.defaultValue
  var contentGutter: CGFloat = TranscriptTunables.contentGutter.defaultValue
  var bubbleVertical: CGFloat = TranscriptTunables.bubbleVertical.defaultValue
  var bubbleCornerRadius: CGFloat = TranscriptTunables.bubbleCornerRadius.defaultValue
  var bubbleMaxFraction: CGFloat = TranscriptTunables.bubbleMaxFraction.defaultValue
  var cardCornerRadius: CGFloat = TranscriptTunables.cardCornerRadius.defaultValue
  var bodySize: CGFloat = TranscriptTunables.bodySize.defaultValue
  var bodyLeading: CGFloat = TranscriptTunables.bodyLeading.defaultValue
  var bodyTone: Double = TranscriptTunables.bodyTone.defaultValue
  var h1Size: CGFloat = TranscriptTunables.h1Size.defaultValue
  var h2Size: CGFloat = TranscriptTunables.h2Size.defaultValue
  var h3Size: CGFloat = TranscriptTunables.h3Size.defaultValue
  var h3Weight: DrawerFontWeight = TranscriptTunables.h3Weight.defaultValue
  var metaSize: CGFloat = TranscriptTunables.metaSize.defaultValue
  var listNumSize: CGFloat = TranscriptTunables.listNumSize.defaultValue
  var codeLeading: CGFloat = TranscriptTunables.codeLeading.defaultValue
  var paragraphGap: CGFloat = MarkdownStyle.resolvedParagraphGap(
    paragraphGap: TranscriptTunables.paragraphGap.defaultValue,
    flowHalf: TranscriptTunables.flowHalf.defaultValue
  )
  var linkStyle: InlineLinkStyle = InlineLinkTunables.style.defaultValue
  var linkMaxHeight: CGFloat = AgentImageTunables.linkMaxHeight.defaultValue
}

extension EnvironmentValues {
  @Entry var transcriptLayoutTuning = TranscriptLayoutTuning()
}

@MainActor
@Observable
final class SessionScrollEdgeBridge {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  @ObservationIgnored let sendTransition = ComposerSendTransition()
  @ObservationIgnored weak var scrollView: UIScrollView? {
    didSet { onScrollViewChange?(scrollView) }
  }
  @ObservationIgnored var onScrollViewChange: ((UIScrollView?) -> Void)?
  /// The queued pill above the composer, in window coordinates, while it
  /// shows: steering messages moved to the queue and queued sends fly into it.
  @ObservationIgnored var queuedPillFrame: CGRect?
  /// The composer capsule, in window coordinates: where a send the composer
  /// didn't snapshot (dictation's ↑, a send that waited for uploads) flies
  /// from, since the dictation bar takes the capsule's place.
  @ObservationIgnored var composerFrame: CGRect?
  /// Reports when `ComposerTopEdge` moves in the layout pass where SwiftUI
  /// updates the composer's top edge on screen.
  @ObservationIgnored var onComposerTopMoved: (() -> Void)?
  /// Zero-height probe at the top edge of the composer's `safeAreaInset`
  /// stack, for measuring presentation-layer lock-step against transcript rows.
  @ObservationIgnored weak var composerTopView: UIView?
  /// Holds and releases the transcript's bottom obstruction in place while a
  /// keyboard-replacing picker (`OnePickerSurface`) occupies the keyboard region.
  @ObservationIgnored var onHoldKeyboardPlace: (() -> Void)?
  @ObservationIgnored var onReleaseKeyboardPlace: ((_ expectingKeyboardReturn: Bool, _ animated: Bool) -> Void)?
  /// Playground hooks to trigger real UIKit disclosure and browse-to-jump
  /// motions on the live collection view.
  @ObservationIgnored var onToggleSampleDisclosure: (() -> Void)?
  @ObservationIgnored var onScrollUpForJump: (() -> Void)?
  /// A vertical drag on a control floating over the transcript, which the
  /// transcript scrolls with (`passesDragsToTranscript`).
  @ObservationIgnored var onBorrowedDrag: ((TranscriptListViewController.BorrowedDragEvent) -> Void)?
  @ObservationIgnored private var workingRunStamps: [String: TimeInterval] = [:]
  @ObservationIgnored private var workingRunOrder: [String] = []
  /// How far content has scrolled under the header, capped where the
  /// backdrop is fully revealed, so it doesn't change while reading.
  private(set) var scrolledUnderHeader: CGFloat = 0
  /// The session card's own top safe area: the status bar full screen, none
  /// in an inset Catch Up card. SwiftUI's geometry under the card reports
  /// none, so the backdrop reads UIKit's.
  private(set) var topSafeArea: CGFloat = 0

  /// The composer area's own height (`safeAreaInset`), above the bottom safe
  /// area or the keyboard: the transcript's bottom content inset. Observed by
  /// `TranscriptListHost` rather than `SessionView` or `SessionTranscriptView`
  /// so composer geometry changes never rebuild transcript entries.
  var composerHeight: CGFloat = 0
  /// Incremented when the reader taps Jump to latest; observed only by
  /// `TranscriptListHost`.
  var jumpRequest: Int = 0
  /// Whether the list's scroll behavior currently shows Jump to latest.
  private(set) var showsJumpButton = false

  func setShowsJumpButton(_ value: Bool) {
    if value != showsJumpButton { showsJumpButton = value }
  }

  func resetShowsJumpButton() {
    if showsJumpButton { showsJumpButton = false }
  }

  func topSafeAreaChanged(_ value: CGFloat) {
    if value != topSafeArea { topSafeArea = value }
  }

  func holdKeyboardPlace() {
    onHoldKeyboardPlace?()
  }

  func releaseKeyboardPlace(expectingKeyboardReturn: Bool, animated: Bool) {
    onReleaseKeyboardPlace?(expectingKeyboardReturn, animated)
  }

  #if DEBUG
  func currentTranscriptVisualOffsetY() -> CGFloat? {
    guard let sv = scrollView else { return nil }
    return (sv.layer.presentation() ?? sv.layer).bounds.origin.y
  }
  #endif

  /// When this screen first drew a run's start or finale (`WorkingRun.token`),
  /// so Starting Up and the flash keep their timing across transcript remounts.
  func workingRunTime(_ token: String, now: TimeInterval) -> TimeInterval {
    if let stamp = workingRunStamps[token] { return stamp }
    workingRunStamps[token] = now
    workingRunOrder.append(token)
    while workingRunOrder.count > 64 { workingRunStamps[workingRunOrder.removeFirst()] = nil }
    return now
  }

  /// Tracked even when nothing reveals with the scroll (the system edge), so
  /// an app blur that takes over (a Tuning Panel change) is drawn at once
  /// over content already under the header, not from nothing.
  static let minimumTrackedReveal: CGFloat = 24

  func scrolled(underHeader distance: CGFloat, revealedAt revealDistance: CGFloat) {
    let capped = min(max(distance, 0), max(revealDistance, Self.minimumTrackedReveal)).rounded()
    if capped != scrolledUnderHeader { scrolledUnderHeader = capped }
  }
}

struct TranscriptListView: UIViewControllerRepresentable {
  var configuration: TranscriptListViewController.Configuration
  var jumpRequest: Int
  /// The composer's own height above the bottom safe area or the keyboard.
  var composerHeight: CGFloat
  let scrollEdgeBridge: SessionScrollEdgeBridge
  let top: SessionHeaderStyle.Resolved.TranscriptTop
  var dismissKeyboard: () -> Void
  var onPreviewImage: (TranscriptImagePreview) -> Void
  var onOpenFile: (AgentFileReference) -> Void = { _ in }
  var send: (SessionFeature.Action) -> Void = { _ in }
  var layoutTuning = TranscriptTunables.layoutSnapshot()

  /// Deferred: the controller reports during layout, when SwiftUI state
  /// must not change.
  private var setShowsJumpButton: (Bool) -> Void {
    let bridge = scrollEdgeBridge
    return { value in
      DispatchQueue.main.async {
        bridge.setShowsJumpButton(value)
      }
    }
  }

  func makeUIViewController(context: Context) -> TranscriptListViewController {
    let controller = TranscriptListViewController(
      configuration: configuration,
      composerHeight: composerHeight,
      scrollEdgeBridge: scrollEdgeBridge,
      top: top,
      reduceMotion: context.environment.accessibilityReduceMotion,
      layoutTuning: layoutTuning,
      setShowsJumpButton: setShowsJumpButton,
      dismissKeyboard: dismissKeyboard,
      onPreviewImage: onPreviewImage,
      send: send
    )
    controller.lastJumpRequest = jumpRequest
    controller.onOpenFile = onOpenFile
    return controller
  }

  func updateUIViewController(_ controller: TranscriptListViewController, context: Context) {
    controller.setShowsJumpButton = setShowsJumpButton
    controller.onPreviewImage = onPreviewImage
    controller.onOpenFile = onOpenFile
    controller.send = send
    controller.update(
      configuration: configuration,
      composerHeight: composerHeight,
      top: top,
      reduceMotion: context.environment.accessibilityReduceMotion,
      layoutTuning: layoutTuning,
      jumpRequest: jumpRequest
    )
  }
}

struct ComposerTopEdge: UIViewRepresentable {
  let bridge: SessionScrollEdgeBridge

  final class ProbeView: UIView {
    weak var bridge: SessionScrollEdgeBridge?
    private var centerObservation: NSKeyValueObservation?

    override func didMoveToSuperview() {
      super.didMoveToSuperview()
      centerObservation?.invalidate()
      centerObservation = superview?.observe(\.center, options: [.new]) { [weak self] _, _ in
        MainActor.assumeIsolated { self?.reportPlacement() }
      }
      reportPlacement()
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      reportPlacement()
    }

    private func reportPlacement() {
      guard superview?.window != nil else { return }
      bridge?.onComposerTopMoved?()
    }
  }

  func makeUIView(context: Context) -> ProbeView {
    let view = ProbeView(frame: .zero)
    view.isUserInteractionEnabled = false
    view.accessibilityElementsHidden = true
    view.bridge = bridge
    bridge.composerTopView = view
    return view
  }

  func updateUIView(_ uiView: ProbeView, context: Context) {
    uiView.bridge = bridge
    bridge.composerTopView = uiView
  }
}

#if DEBUG
/// `-lab-jump-trace`: each time the list shows or hides Jump to latest,
/// whether the reader's hand (a drag, its deceleration or rubber band) still
/// held the list, as the `jump-trace` element's value: `show:scrolling
/// hide:scrolling hide:rest …`, oldest first. On a window of its own, so it
/// outlives the session screen.
@MainActor
enum JumpButtonTrace {
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-jump-trace")

  private static var events: [String] = [] {
    didSet { trace.value = events.joined(separator: " ") }
  }
  private static var trace = LabTraceWindow(identifier: "jump-trace", label: "Jump trace")

  static func record(shows: Bool, scrolling: Bool, in appWindow: UIWindow?) {
    guard isEnabled else { return }
    trace.install(in: appWindow, initialValue: events.joined(separator: " "))
    // The list re-sends a hide on a jump or a new session; only changes count.
    guard events.last?.hasPrefix(shows ? "show" : "hide") != true else { return }
    events.append("\(shows ? "show" : "hide"):\(scrolling ? "scrolling" : "rest")")
  }
}
#endif
