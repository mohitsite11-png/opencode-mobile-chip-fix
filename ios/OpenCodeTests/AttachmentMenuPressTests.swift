import ComposableArchitecture
import CoreGraphics
import Testing
@testable import OpenCode

/// The + button's touch: hold to open, slide over rows, release to choose,
/// and the haptics each step plays (`.recording` from `HapticsAuditTests`).
@MainActor
struct AttachmentMenuPressTests {
  private let button = CGRect(x: 20, y: 800, width: 44, height: 44)
  private let rows: [AttachmentMenuItem: CGRect] = [
    .camera: CGRect(x: 20, y: 600, width: 200, height: 48),
    .photos: CGRect(x: 20, y: 648, width: 200, height: 48),
    .files: CGRect(x: 20, y: 696, width: 200, height: 48),
    .paste: CGRect(x: 20, y: 744, width: 200, height: 48),
  ]
  private var onButton: CGPoint { CGPoint(x: button.midX, y: button.midY) }

  private func point(_ item: AttachmentMenuItem) -> CGPoint {
    CGPoint(x: rows[item]!.midX, y: rows[item]!.midY)
  }

  private func press(_ log: LockIsolated<[String]>) -> AttachmentMenuPress {
    withDependencies { $0.haptics = .recording(log) } operation: { AttachmentMenuPress() }
  }

  /// p282: autocomplete's rows hide while a request panel or a call's rows
  /// hold the composer's glass. Its dismiss area, which reaches over the
  /// whole transcript, must go with them, or it eats every swipe there.
  @Test func theDismissAreaIsMountedOnlyForWhatIsDrawn() {
    #expect(ComposerDismissTarget.current(attachmentMenuOpen: false, autocompleteOpen: true, autocompleteDrawn: false) == nil)
    #expect(ComposerDismissTarget.current(attachmentMenuOpen: false, autocompleteOpen: true, autocompleteDrawn: true) == .autocomplete)
    #expect(ComposerDismissTarget.current(attachmentMenuOpen: true, autocompleteOpen: true, autocompleteDrawn: false) == .attachmentMenu)
    #expect(ComposerDismissTarget.current(attachmentMenuOpen: false, autocompleteOpen: false, autocompleteDrawn: true) == nil)
  }

  @Test func aTapTogglesAndOpeningPlaysOneLightTap() {
    let log = LockIsolated<[String]>([])
    let press = press(log)
    press.began(isOpen: false)
    #expect(press.ended(at: onButton, button: button, rows: rows) == .toggle)
    press.menuOpened()
    #expect(log.value == ["lightTap"])

    press.began(isOpen: true)
    #expect(press.ended(at: onButton, button: button, rows: rows) == .toggle, "The × closes it")
    #expect(log.value == ["lightTap"], "Closing plays nothing")
  }

  @Test func holdingOpensOnceAndSlidingTicksOncePerRow() {
    let log = LockIsolated<[String]>([])
    let press = press(log)
    press.began(isOpen: false)
    #expect(press.highlighted == nil)
    // Before the hold elapses, sliding highlights nothing.
    press.moved(to: point(.files), button: button, rows: rows)
    #expect(press.highlighted == nil)
    #expect(press.holdElapsed())
    #expect(!press.holdElapsed(), "A touch opens the menu once")
    press.menuOpened()

    press.moved(to: point(.files), button: button, rows: rows)
    press.moved(to: CGPoint(x: 60, y: 700), button: button, rows: rows)
    press.moved(to: point(.photos), button: button, rows: rows)
    press.moved(to: CGPoint(x: 100, y: 660), button: button, rows: rows)
    press.moved(to: point(.camera), button: button, rows: rows)
    #expect(press.highlighted == .camera)
    #expect(log.value == ["lightTap", "selection", "selection", "selection"])

    #expect(press.ended(at: point(.camera), button: button, rows: rows) == .choose(.camera))
    #expect(log.value == ["lightTap", "selection", "selection", "selection", "lightTap"])
    #expect(press.highlighted == nil)
  }

  @Test func releasingOnFilesChoosesIt() {
    let log = LockIsolated<[String]>([])
    let press = press(log)
    press.began(isOpen: false)
    _ = press.holdElapsed()
    press.moved(to: point(.files), button: button, rows: rows)
    #expect(press.ended(at: point(.files), button: button, rows: rows) == .choose(.files))
    #expect(log.value == ["selection", "lightTap"])
  }

  @Test func pasteIsNeverChosenByDrag() {
    let log = LockIsolated<[String]>([])
    let press = press(log)
    press.began(isOpen: false)
    _ = press.holdElapsed()
    press.moved(to: point(.paste), button: button, rows: rows)
    #expect(press.highlighted == nil)
    #expect(press.ended(at: point(.paste), button: button, rows: rows) == .none)
    #expect(log.value.isEmpty)
  }

  @Test func releasingBackOnTheCloseButtonCancels() {
    let log = LockIsolated<[String]>([])
    let press = press(log)
    press.began(isOpen: false)
    _ = press.holdElapsed()
    press.moved(to: point(.photos), button: button, rows: rows)
    press.moved(to: onButton, button: button, rows: rows)
    #expect(press.highlighted == nil)
    #expect(press.ended(at: onButton, button: button, rows: rows) == .close)
    #expect(log.value == ["selection"])
  }

  @Test func heldOpenAndReleasedInPlaceOrAwayLeavesTheMenuOpen() {
    let log = LockIsolated<[String]>([])
    let press = press(log)
    press.began(isOpen: false)
    _ = press.holdElapsed()
    press.moved(to: CGPoint(x: onButton.x + 3, y: onButton.y - 2), button: button, rows: rows)
    #expect(press.ended(at: onButton, button: button, rows: rows) == .none)

    press.began(isOpen: false)
    _ = press.holdElapsed()
    press.moved(to: CGPoint(x: 300, y: 300), button: button, rows: rows)
    #expect(press.ended(at: CGPoint(x: 300, y: 300), button: button, rows: rows) == .none)
    #expect(log.value.isEmpty)
  }

  @Test func slidingFromTheOpenMenusCloseButtonChoosesARow() {
    let log = LockIsolated<[String]>([])
    let press = press(log)
    press.began(isOpen: true)
    #expect(!press.holdElapsed(), "An open menu doesn't reopen")
    press.moved(to: point(.photos), button: button, rows: rows)
    #expect(press.ended(at: point(.photos), button: button, rows: rows) == .choose(.photos))
    #expect(log.value == ["selection", "lightTap"])
  }

  /// With the photo card up, the button passes no rows: sliding from the ×
  /// across the card ticks nothing and chooses nothing.
  @Test func withoutRowsSlidingPlaysAndChoosesNothing() {
    let log = LockIsolated<[String]>([])
    let press = press(log)
    press.began(isOpen: true)
    press.moved(to: point(.photos), button: button, rows: [:])
    press.moved(to: point(.camera), button: button, rows: [:])
    #expect(press.highlighted == nil)
    #expect(press.ended(at: point(.camera), button: button, rows: [:]) == .none)
    #expect(log.value.isEmpty)
  }

  @Test func aCancelledTouchChoosesNothing() {
    let log = LockIsolated<[String]>([])
    let press = press(log)
    press.began(isOpen: false)
    _ = press.holdElapsed()
    press.moved(to: point(.files), button: button, rows: rows)
    press.cancelled()
    #expect(press.highlighted == nil)
    #expect(press.ended(at: point(.files), button: button, rows: rows) == .none)
    #expect(log.value == ["selection"])
  }

  @Test func theMenuUsesItsTunedHoldAndThePanelRoles() {
    #expect(AttachmentPickerButton.holdDuration == .seconds(PlusMenuTunables.holdDuration.value))
    #expect(AttachmentMenuMotion.open(reduceMotion: false) == Motion.panelOpen.animation(reduceMotion: false))
    #expect(AttachmentMenuMotion.close(reduceMotion: false) == Motion.panelClose.animation(reduceMotion: false))
    #expect(AttachmentMenuMotion.close(reduceMotion: true) == Motion.reduced.animation(reduceMotion: true))
  }
}
