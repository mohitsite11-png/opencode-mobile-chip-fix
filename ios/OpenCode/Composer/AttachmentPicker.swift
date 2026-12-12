import ComposableArchitecture
import SwiftUI
import Synchronization
import UIKit

/// The composer's + button. A tap opens the attachment menu
/// (`PlusMenuGlassSurface`), which grows up out of the button; touching
/// down and holding opens it too, and the finger can slide across the rows
/// and release on one to choose it. While the menu is open the + turns into
/// a × that closes it. While dictating the same + turns into the
/// recording's ×, which cancels it, and a filled circle grows in behind it
/// in the same spring.
struct AttachmentPickerButton: View {
  /// The recording the × cancels while dictating.
  struct Dictation: Equatable {
    /// Sliding the held mic left has armed cancel.
    var isCancelArmed = false
    /// Finishing after Stop: nothing left to cancel.
    var isEnabled = true
  }

  /// The + menu and the photo sheet take up to 8 photos.
  static let maxPhotoSelection = 8

  let isLoading: Bool
  let isOpen: Bool
  let anchors: AttachmentMenuAnchors
  let press: AttachmentMenuPress
  /// The rows a slide can reach: none unless the menu itself is up (not
  /// while the photo card has taken its place).
  let rows: [AttachmentMenuItem: CGRect]
  var dictation: Dictation?
  let onToggle: () -> Void
  let onChoose: (AttachmentMenuItem) -> Void
  var onCancelDictation: () -> Void = {}
  /// Moves the glyph's ink inside the 44 pt target (the composer lines its
  /// + up with the placeholder's leading edge); the target stays put.
  var glyphOffset: CGFloat = 0
  /// New Plus Menu (OC-354): a hold shows recent photos instead of the menu
  /// when this returns true (it showed them); sliding picks one and letting
  /// go adds it.
  var peek: RecentPhotoPeek? = nil
  /// A finger landed on + (the photos a hold shows start loading).
  var onTouchDown: () -> Void = {}
  var onHoldPeek: () -> Bool = { false }
  var onPeekChoose: (String) -> Void = { _ in }
  /// The + menu is showing; when it collapses back into + the glyph pops.
  var popsOnClose = false

  /// How long a touch rests on + before the menu opens under it.
  static var holdDuration: Duration { .seconds(PlusMenuTunables.holdDuration.value) }
  /// Moving this far before the hold elapses opens the menu at once.
  private static let dragDistance: CGFloat = 10

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// The recording's × sits in a circle the size of the composer's controls.
  @ScaledMetric(relativeTo: .body) private var circleDiameter: CGFloat = 34
  @ScaledMetric(relativeTo: .body) private var basePlusSize: CGFloat = 17
  @State private var hold: Task<Void, Never>?
  @State private var pops = 0
  @State private var isTouching = false
  /// Resets however the touch ends, so a press the system takes (the drawer's
  /// pan) still finishes.
  @GestureState private var isPressing = false

  private var isDictating: Bool { dictation != nil }
  private var showsX: Bool { isOpen || isDictating || peek?.isShown == true }
  private var cancelArmed: Bool { dictation?.isCancelArmed == true }
  private var visualOffsetX: CGFloat {
    ComposerTunables.plusOffset.value - (ComposerTunables.innerHorizontal.value + 22)
  }

  var body: some View {
    ZStack {
      dictationCircle
      glyph
        .foregroundStyle(cancelArmed ? Color.white : Color.primary)
        .modifier(PlusPop(pops: pops))
        .offset(x: isDictating ? 0 : glyphOffset)
    }
    .onChange(of: popsOnClose) { was, now in
      if was, !now, !isOpen, !reduceMotion { pops += 1 }
    }
    .offset(x: visualOffsetX)
    // The glyph and its circle change together, in the menu's own springs.
    .animation(
      isDictating ? AttachmentMenuMotion.open(reduceMotion: reduceMotion) : AttachmentMenuMotion.close(reduceMotion: reduceMotion),
      value: isDictating
    )
    // Arming cancel swells the × in; letting go settles it back.
    .animation(Motion.microIn.animation(cancelArmed ? .enter : .exit, reduceMotion: reduceMotion), value: cancelArmed)
    .motionPressEffect(isTouching && !showsX)
    .frame(width: 44, height: 44)
    .contentShape(.rect)
    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    // High priority: the composer's tap-to-focus must not take the touch.
    .highPriorityGesture(isLoading || isDictating ? nil : gesture)
    .highPriorityGesture(isDictating ? TapGesture().onEnded { cancelDictation() } : nil)
    .onChange(of: isPressing) { _, pressing in
      if !pressing { cancelPress() }
    }
    .onChange(of: isDictating) { _, dictating in
      // A touch that began on + (the menu's) isn't the recording's.
      if dictating { cancelPress() }
    }
    .attachmentMenuAnchor(\.button, in: anchors)
    .accessibilityElement()
    .accessibilityAddTraits(.isButton)
    .accessibilityLabel(
      isDictating ? "Cancel dictation" : isLoading ? "Adding attachment" : isOpen ? "Close" : "Add attachment"
    )
    .accessibilityIdentifier("attachment-menu-button")
    .accessibilityAction {
      if isDictating { cancelDictation() } else if !isLoading { onToggle() }
    }
    .disabled(isDictating ? dictation?.isEnabled == false : isLoading)
  }

  private func cancelDictation() {
    guard dictation?.isEnabled == true else { return }
    onCancelDictation()
  }

  /// One glyph that turns 45° into a ×; under Reduce Motion + and × cross-fade.
  /// Large scale, like the mic, so it balances the call button's circle (D-37).
  /// The × is always the turned +: an `xmark` at this scale is a third larger.
  @ViewBuilder private var glyph: some View {
    let plusScale = ComposerTunables.plusScale.value
    let font: Font = plusScale == 17
      ? .body.weight(.medium)
      : .system(size: basePlusSize * (plusScale / 17), weight: .medium)
    if isLoading && !isDictating {
      ProgressView().controlSize(.small)
    } else if reduceMotion {
      ZStack {
        Image(systemName: "plus").opacity(showsX ? 0 : 1)
        Image(systemName: "plus").rotationEffect(.degrees(45)).opacity(showsX ? 1 : 0)
      }
      .font(font)
      .imageScale(.large)
    } else {
      Image(systemName: "plus")
        .font(font)
        .imageScale(.large)
        .modifier(PlusRotation(degrees: showsX ? 45 : 0))
        .scaleEffect(cancelArmed ? 1.1 : 1)
    }
  }

  /// Behind the recording's ×: grows from 0.6 and fades in as the + turns,
  /// and shrinks back out as it returns; red while sliding has armed cancel.
  /// The menu's × has none. Under Reduce Motion it only fades.
  private var dictationCircle: some View {
    let diameter = min(circleDiameter * (ComposerTunables.buttonDiameter.value / 34), 44)
    return Circle()
      .fill(cancelArmed ? Color.red : Color(.tertiarySystemFill))
      .frame(width: diameter, height: diameter)
      .scaleEffect(reduceMotion ? 1 : isDictating ? (cancelArmed ? 1.1 : 1) : 0.6)
      .opacity(isDictating ? 1 : 0) // tap-target: ok the dictation circle is decoration under the mic, which owns the touch
  }

  private var gesture: some Gesture {
    DragGesture(minimumDistance: 0, coordinateSpace: .named(AttachmentMenuAnchors.space))
      .updating($isPressing) { _, pressing, _ in pressing = true }
      .onChanged { value in
        let button = anchors.button
        if !isTouching {
          isTouching = true
          press.began(isOpen: isOpen)
          onTouchDown()
          if !isOpen {
            hold = Task { @MainActor in
              // motion-allow: sleep-visual-timer -- the press-and-hold threshold before the menu opens under the finger
              try? await Task.sleep(for: Self.holdDuration)
              guard !Task.isCancelled else { return }
              openByHold()
            }
          }
        } else if hypot(value.translation.width, value.translation.height) > Self.dragDistance {
          openByHold()
        }
        if let peek, peek.isShown {
          peek.moved(to: value.location, button: button)
        } else {
          press.moved(to: value.location, button: button, rows: rows)
        }
      }
      .onEnded { value in
        guard isTouching else { return }
        finishTouch()
        if let peek, peek.isShown {
          press.cancelled()
          if let id = peek.ended() { onPeekChoose(id) }
          return
        }
        switch press.ended(at: value.location, button: anchors.button, rows: rows) {
        case .none: break
        case .toggle, .close: onToggle()
        case let .choose(item): onChoose(item)
        }
      }
  }

  private func openByHold() {
    hold?.cancel()
    hold = nil
    guard press.holdElapsed() else { return }
    if peek == nil || !onHoldPeek() { onToggle() }
  }

  private func finishTouch() {
    hold?.cancel()
    hold = nil
    isTouching = false
  }

  private func cancelPress() {
    guard isTouching else { return }
    finishTouch()
    press.cancelled()
    peek?.hide()
  }
}

/// What the menu offers. Paste is a system paste control, so it can only be
/// tapped, never chosen by releasing a drag over it.
enum AttachmentMenuItem: Hashable, CaseIterable {
  case camera, photos, files, location, paste

  var title: String {
    switch self {
    case .camera: "Camera"
    case .photos: "Photos"
    case .files: "Files"
    case .location: "Location"
    case .paste: "Paste"
    }
  }

  var systemImage: String {
    switch self {
    case .camera: "camera"
    case .photos: "photo.on.rectangle"
    case .files: "folder"
    case .location: "location"
    case .paste: "doc.on.clipboard"
    }
  }

  var isDragSelectable: Bool { self != .paste }

  /// Whether this device has a camera: asked once, not on every render.
  static let cameraAvailable = UIImagePickerController.isSourceTypeAvailable(.camera)
}

/// A touch on + and what it does: opening by hold, sliding over rows with a
/// highlight, and releasing to choose, cancel, or leave the menu open. It
/// plays the menu's haptics, each once: a light impact as the menu opens, a
/// selection tick as the finger reaches each row, and a light impact as a
/// release chooses one. Closing plays nothing, like the system's menus.
@MainActor @Observable
final class AttachmentMenuPress {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  enum Outcome: Equatable {
    /// Nothing changes: a release away from the rows and the button.
    case none
    /// A plain tap: opens a closed menu, closes an open one.
    case toggle
    /// Released back on the × after sliding away from it.
    case close
    case choose(AttachmentMenuItem)
  }

  /// The row under the finger.
  private(set) var highlighted: AttachmentMenuItem?
  /// The pasteboard holds an image, so the menu offers Paste. Read as + is
  /// touched and as the pasteboard changes (`watchPasteboard`), never while
  /// the session draws: each read is a round trip to the pasteboard server.
  private(set) var pasteboardHasImages = false

  @ObservationIgnored @Dependency(\.haptics) private var haptics
  @ObservationIgnored @Dependency(\.pasteboard) private var pasteboard
  @ObservationIgnored private var touch: Touch?

  private struct Touch {
    var wasOpen: Bool
    var openedByHold = false
    var leftButton = false
  }

  /// Slop around the 44 pt button before the finger counts as having left it.
  private static let buttonSlop: CGFloat = 8

  /// A finger is down on +.
  var isTouching: Bool { touch != nil }

  /// The menu opened, by a tap, a hold, or assistive technology.
  func menuOpened() {
    haptics.play(.lightTap)
    refreshPasteboard()
  }

  /// Follows the pasteboard while the session is on screen.
  func watchPasteboard() async {
    for await hasImages in pasteboard.imageAvailability() {
      setPasteboardHasImages(hasImages)
    }
  }

  private func refreshPasteboard() {
    setPasteboardHasImages(pasteboard.hasImages())
  }

  private func setPasteboardHasImages(_ hasImages: Bool) {
    if pasteboardHasImages != hasImages { pasteboardHasImages = hasImages }
  }

  /// A row tapped (a slide-release ticks in `ended`).
  func rowTapped() {
    haptics.play(.lightTap)
  }

  func began(isOpen: Bool) {
    touch = Touch(wasOpen: isOpen)
    highlighted = nil
    refreshPasteboard()
  }

  /// The hold elapsed, or the finger moved before it did. Returns whether
  /// the menu should open now: once per touch, and only if it was closed.
  func holdElapsed() -> Bool {
    guard var touch, !touch.wasOpen, !touch.openedByHold else { return false }
    touch.openedByHold = true
    self.touch = touch
    return true
  }

  func moved(to point: CGPoint, button: CGRect, rows: [AttachmentMenuItem: CGRect]) {
    guard var touch, touch.wasOpen || touch.openedByHold else { return }
    if !button.insetBy(dx: -Self.buttonSlop, dy: -Self.buttonSlop).contains(point) {
      touch.leftButton = true
      self.touch = touch
    }
    let item = Self.item(at: point, rows: rows)
    guard item != highlighted else { return }
    highlighted = item
    if item != nil { haptics.play(.selection) }
  }

  func ended(at point: CGPoint, button: CGRect, rows: [AttachmentMenuItem: CGRect]) -> Outcome {
    defer {
      touch = nil
      highlighted = nil
    }
    guard let touch else { return .none }
    let isMenuUp = touch.wasOpen || touch.openedByHold
    if isMenuUp, touch.leftButton, let item = Self.item(at: point, rows: rows) {
      haptics.play(.lightTap)
      return .choose(item)
    }
    guard button.insetBy(dx: -Self.buttonSlop, dy: -Self.buttonSlop).contains(point) else { return .none }
    if !touch.openedByHold { return .toggle }
    // Held open and released in place: the menu stays for a tap.
    return touch.leftButton ? .close : .none
  }

  func cancelled() {
    touch = nil
    highlighted = nil
  }

  static func item(at point: CGPoint, rows: [AttachmentMenuItem: CGRect]) -> AttachmentMenuItem? {
    rows.first { $0.key.isDragSelectable && $0.value.contains(point) }?.key
  }
}

/// Frames the attachment menu lays itself out against, in the session
/// screen's `AttachmentMenuAnchors.space`. Measured after layout rather than
/// read as preferences: the overlay must not depend on the composer's layout
/// while the composer's text view takes focus mid-update.
@MainActor @Observable
final class AttachmentMenuAnchors {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  nonisolated static let space = "attachment-menu"

  /// The + button the menu grows from and shrinks back into.
  var button: CGRect = .zero
  /// The composer surface the menu and the photo card stand above.
  var composer: CGRect = .zero
  /// Each row of the menu where it rests open, for choosing by sliding a
  /// finger from +.
  var rows: [AttachmentMenuItem: CGRect] = [:]
  /// The 36 × 36 seed centered on + that the menu grows out of.
  var seed: CGRect = .zero
  /// The menu's glass where it rests open: the photo sheet grows out of it.
  var menu: CGRect = .zero
  /// Horizontal offset of the + glyph's center from the menu's leading edge;
  /// invariant across vertical keyboard travel so the photo sheet morph never
  /// invalidates on every keyboard frame.
  var buttonCenterXInMenu: CGFloat = 26
}

/// How the composer's anchors follow it while the photo sheet is over it.
/// Followed, the sink moved them every frame and redrew everything that lays
/// out against them, which cost the sheet's grow and fold frames.
nonisolated enum AttachmentMenuAnchorHold: Equatable, Sendable {
  /// Frame by frame.
  case follows
  /// The sheet is over them: they keep where they rest, refreshed only when
  /// the viewport changes (a rotation, a resized window, the keys' height
  /// after either), so Add and Back fold toward where the composer and +
  /// are now.
  case resting
  /// Folding back onto them: they hold still whatever happens.
  case folding
}

/// One reading of an anchor: equal when nothing about it is worth writing,
/// so `onGeometryChange` stays quiet while the composer sinks or rises.
nonisolated struct AttachmentMenuAnchorSample: Equatable, Sendable {
  var hold: AttachmentMenuAnchorHold
  var viewportWidth: CGFloat
  /// A window resized only in height (Stage Manager, split view) moves them too.
  var viewportHeight: CGFloat = 0
  /// The docked keys' height: it changes with a rotation, never as they travel.
  var keyboardHeight: CGFloat = 0
  var frame: CGRect

  private var viewport: [CGFloat] { [viewportWidth, viewportHeight, keyboardHeight] }

  static func == (a: Self, b: Self) -> Bool {
    guard a.hold == b.hold else { return false }
    switch a.hold {
    case .follows: return a.frame == b.frame
    case .resting: return a.viewport == b.viewport
    case .folding: return true
    }
  }

  /// Whether moving from `old` to `new` writes `new.frame`: always when
  /// following, on a viewport change while resting, never while folding or
  /// as a hold begins.
  static func writes(from old: Self, to new: Self) -> Bool {
    switch new.hold {
    case .follows: true
    case .resting: old.hold == .resting && old.viewport != new.viewport
    case .folding: false
    }
  }
}

extension EnvironmentValues {
  /// The composer is sinking under the photo sheet, resting under it or
  /// rising back from it (`AttachmentMenuAnchorHold`).
  @Entry var attachmentMenuAnchorHold = AttachmentMenuAnchorHold.follows
}

extension View {
  func attachmentMenuAnchor(
    _ keyPath: ReferenceWritableKeyPath<AttachmentMenuAnchors, CGRect>,
    in anchors: AttachmentMenuAnchors
  ) -> some View {
    modifier(AttachmentMenuAnchor(keyPath: keyPath, anchors: anchors))
  }
}

private struct AttachmentMenuAnchor: ViewModifier {
  let keyPath: ReferenceWritableKeyPath<AttachmentMenuAnchors, CGRect>
  let anchors: AttachmentMenuAnchors
  @Environment(\.attachmentMenuAnchorHold) private var hold

  func body(content: Content) -> some View {
    content.onGeometryChange(for: AttachmentMenuAnchorSample.self) { [hold] proxy in
      let viewport = proxy.bounds(of: .named(AttachmentMenuAnchors.space))?.size ?? .zero
      return AttachmentMenuAnchorSample(
        hold: hold,
        viewportWidth: viewport.width,
        viewportHeight: viewport.height,
        keyboardHeight: DockedKeyboard.frameInScreen?.height ?? 0,
        frame: proxy.frame(in: .named(AttachmentMenuAnchors.space))
      )
    } action: { old, new in
      if AttachmentMenuAnchorSample.writes(from: old, to: new) { anchors[keyPath: keyPath] = new.frame }
    }
  }
}

/// The + arriving back as the + menu's glass collapses into it: hidden under
/// the glass, then fading in from `plusPop` and springing to full size.
private struct PlusPop: ViewModifier {
  let pops: Int

  private struct Frame {
    var scale: CGFloat = 1
    var opacity: Double = 1
  }

  func body(content: Content) -> some View {
    content.keyframeAnimator(initialValue: Frame(), trigger: pops) { content, frame in
      content.scaleEffect(frame.scale).opacity(frame.opacity)
    } keyframes: { _ in
      // Held under the folding glass until it arrives, then in on `microIn`
      // (its fade on `swap`'s entrance).
      let delay = ComposerMorph.wallSeconds(Motion.panelClose.curve().duration * PlusMenuTunables.plusPopLead)
      let pop = Motion.microIn.curve()
      let settle = ComposerMorph.wallSeconds(pop.duration)
      let fade = ComposerMorph.wallSeconds(Motion.swap.curve().duration)
      KeyframeTrack(\.scale) {
        MoveKeyframe(PlusMenuTunables.plusPop.value)
        LinearKeyframe(PlusMenuTunables.plusPop.value, duration: delay)
        // motion-allow: raw-spring -- `microIn`'s own spring, stretched by render-time slow motion
        SpringKeyframe(1, duration: settle, spring: Spring(duration: settle, bounce: pop.bounce))
      }
      KeyframeTrack(\.opacity) {
        MoveKeyframe(0)
        LinearKeyframe(0, duration: delay)
        // motion-allow: raw-spring -- `swap`'s entrance, critically damped and stretched by slow motion
        SpringKeyframe(1, duration: fade, spring: Spring(duration: fade, bounce: 0))
      }
    }
  }
}

/// The + turning 45° into the ×: one glyph, rotated. With
/// `-lab-plus-trace` each whole degree it passes through is a lab mark
/// (`plus_rotation <sequence> <degrees>`), so the lab can see it turn.
private struct PlusRotation: ViewModifier, Animatable {
  var degrees: Double

  var animatableData: Double {
    get { degrees }
    set { degrees = newValue }
  }

  func body(content: Content) -> some View {
#if DEBUG
    PlusRotationTrace.record(degrees)
#endif
    return content.rotationEffect(.degrees(degrees))
  }
}

#if DEBUG
nonisolated enum PlusRotationTrace {
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-plus-trace")
  private static let last = Mutex<(sequence: Int, degrees: Int?)>((0, nil))

  static func record(_ degrees: Double) {
    guard isEnabled else { return }
    let rounded = Int(degrees.rounded())
    let sequence: Int? = last.withLock { last in
      guard last.degrees != rounded else { return nil }
      last = (last.sequence + 1, rounded)
      return last.sequence
    }
    if let sequence { LabMarks.mark("plus_rotation \(sequence) \(rounded)") }
  }
}
#endif
