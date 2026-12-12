import ComposableArchitecture
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// Whether closing the drawer gives the keyboard back to the composer.
struct DrawerKeyboardTests {
  @Test
  func onlyTheSameSessionGetsTheKeyboardBack() {
    #expect(DrawerKeyboard.restoresFocus(openedOn: "ses_a", closedOn: "ses_a", sheetPresented: false))
    #expect(!DrawerKeyboard.restoresFocus(openedOn: "ses_a", closedOn: "ses_b", sheetPresented: false))
    // A sheet over the card (Settings from the drawer) keeps it down.
    #expect(!DrawerKeyboard.restoresFocus(openedOn: "ses_a", closedOn: "ses_a", sheetPresented: true))
    // New Session's draft keeps its own focus behaviour.
    #expect(DrawerKeyboard.restoresFocus(openedOn: "ses_a", closedOn: nil, sheetPresented: false))
    // A draft that became a session is another session.
    #expect(!DrawerKeyboard.restoresFocus(openedOn: nil, closedOn: "ses_b", sheetPresented: false))
  }

  @Test
  func theDrawerClosesOntoTheSessionChosenNotTheOneStillShowing() {
    // An uncached session keeps the old card until it loads.
    let closing = DrawerKeyboard.closingSession(chosen: "ses_b", shown: "ses_a")
    #expect(closing == "ses_b")
    #expect(!DrawerKeyboard.restoresFocus(openedOn: "ses_a", closedOn: closing, sheetPresented: false))
    // Nothing chosen: the session on screen.
    #expect(DrawerKeyboard.closingSession(chosen: nil, shown: "ses_a") == "ses_a")
  }
}

/// The card's field keeps its focus and the real keyboard while the drawer
/// moves; the keys slide with the card, or, where they can't, step down
/// once it rests open (`DrawerKeyboardHold`), against a real drawer
/// controller.
@MainActor
@Suite(.serialized)
struct DrawerKeyboardHoldTests {
  private final class FieldBox {
    var field: UITextField?
  }

  private struct FieldProbe: UIViewRepresentable {
    let box: FieldBox
    func makeUIView(context: Context) -> UITextField {
      let field = UITextField()
      box.field = field
      return field
    }
    func updateUIView(_ field: UITextField, context: Context) {}
  }

  private struct Harness {
    let controller: SessionDrawerViewController<FieldProbe, Color, Color, Color>
    let window: UIWindow
    let field: UITextField
    private let findKeys: @MainActor (UIScreen?) -> UIView?

    /// `keys` stands in for the system's keyboard window; without one the
    /// keys can't follow the card.
    init(keys: UIView? = nil) throws {
      findKeys = DrawerKeyboardHold.keyboardWindow
      DrawerKeyboardHold.keyboardWindow = { _ in keys }
      let box = FieldBox()
      controller = SessionDrawerViewController(
        content: FieldProbe(box: box), drawer: Color.black, chrome: Color.gray,
        preview: { _ in Color.white }, width: 330, reducedMotion: true, isPresented: false
      )
      let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      window = UIWindow(windowScene: scene)
      window.rootViewController = controller
      window.makeKeyAndVisible()
      controller.view.layoutIfNeeded()
      field = try #require(box.field)
      #expect(field.becomeFirstResponder())
    }

    var contentHost: UIViewController? { controller.children.last }
    var keysAway: Bool { field.inputView != nil }

    func close() {
      field.resignFirstResponder()
      controller.viewDidDisappear(false)
      window.rootViewController = nil
      window.isHidden = true
      DrawerKeyboardHold.keyboardWindow = findKeys
      NotificationCenter.default.post(
        name: UIResponder.keyboardWillChangeFrameNotification,
        object: nil,
        userInfo: [
          UIResponder.keyboardFrameEndUserInfoKey: CGRect.zero,
          UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
          UIResponder.keyboardAnimationCurveUserInfoKey: UIView.AnimationCurve.easeInOut.rawValue,
        ]
      )
    }
  }

  @Test func theKeysSlideWithTheCardAndRestBesideTheOpenDrawer() throws {
    let keys = UIView()
    let harness = try Harness(keys: keys)
    defer { harness.close() }
    harness.controller.beginDrag()
    harness.controller.drag(translation: 120)
    #expect(keys.transform.tx == 120, "Mid-drag the keys are where the card is")
    #expect(harness.field.isFirstResponder)

    harness.controller.setPresented(true, animated: false)
    #expect(keys.transform.tx == 330, "Resting open, the keys sit beside the drawer")
    #expect(!harness.keysAway, "Keys that follow the card never step down")
    #expect(harness.field.isFirstResponder)

    harness.controller.setPresented(false, animated: false)
    #expect(keys.transform == .identity)
    #expect(harness.field.isFirstResponder)
  }

  /// Back from the background UIKit sets the keyboard window's frame under
  /// the slide, which moved its center by the slide: closing then left the
  /// keys that far aside, the keyboard up with none of it on screen.
  @Test func keysReframedUnderTheSlideComeBackToTheScreen() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let keys = UIWindow(windowScene: scene)
    let screen = keys.screen.bounds
    keys.frame = screen
    let harness = try Harness(keys: keys)
    defer { harness.close() }
    harness.controller.setPresented(true, animated: false)
    #expect(keys.transform.tx == 330)

    keys.frame = screen
    #expect(keys.center.x == screen.midX - 330, "Set under the slide, the frame moves the window's center")
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    #expect(keys.center.x == screen.midX, "Back from the background the window is back in its place")
    #expect(keys.transform.tx == 330, "and the keys still beside the drawer")

    keys.frame = screen
    harness.controller.setPresented(false, animated: false)
    #expect(keys.transform == .identity)
    #expect(keys.frame == screen, "Closed, the keys are on screen")
  }

  @Test func keysLeavingWithAnotherSessionSlideOffAndReturnOnceTheyAreGone() async throws {
    let keys = UIView(frame: CGRect(x: 0, y: 0, width: 440, height: 300))
    let harness = try Harness(keys: keys)
    defer { harness.close() }
    harness.controller.contentSessionID = "ses_a"
    harness.controller.setPresented(true, animated: false)
    #expect(keys.transform.tx == 330)
    harness.controller.contentSessionID = "ses_b"
    #expect(keys.transform.tx == 440, "The keys leave past the screen's edge, never into the incoming card")
    #expect(DrawerKeyboardHold.excludesKeyboard, "The incoming card lays out without the keyboard")
    #expect((harness.contentHost as? UIHostingController<FieldProbe>)?.safeAreaRegions == .container)
    try await Task.sleep(for: .milliseconds(50))
    #expect(!harness.field.isFirstResponder)
    try await Task.sleep(for: .seconds(1.7))
    #expect(keys.transform == .identity, "The keyboard's window returns to its place")
    #expect(!DrawerKeyboardHold.excludesKeyboard)
    #expect((harness.contentHost as? UIHostingController<FieldProbe>)?.safeAreaRegions == .all)
  }

  @Test func choosingInTheDrawerLetsTheKeyboardGoInTheTap() throws {
    let keys = UIView(frame: CGRect(x: 0, y: 0, width: 440, height: 300))
    let harness = try Harness(keys: keys)
    defer { harness.close() }
    harness.controller.contentSessionID = "ses_a"
    harness.controller.setPresented(true, animated: false)
    DrawerKeyboardHold.cardWillChange()
    #expect(!harness.field.isFirstResponder, "The switch's own update has the composer unfocused")
  }

  @Test func theDrawerLeavingTheScreenPutsTheKeysBack() throws {
    let keys = UIView(frame: CGRect(x: 0, y: 0, width: 440, height: 300))
    let harness = try Harness(keys: keys)
    defer { harness.close() }
    harness.controller.setPresented(true, animated: false)
    #expect(keys.transform.tx == 330)
    // A server switch tears the drawer down with the keys still aside.
    harness.controller.viewDidDisappear(false)
    #expect(keys.transform == .identity, "Nothing the hold did to the keyboard's window outlives the drawer")
    #expect(keys.layer.mask == nil)
    #expect(!DrawerKeyboardHold.isHeld(harness.field))
  }

  @Test func anotherFieldTakesTheKeysWhereItIs() async throws {
    let keys = UIView()
    let harness = try Harness(keys: keys)
    defer { harness.close() }
    harness.controller.setPresented(true, animated: false)
    let search = UITextField()
    harness.window.addSubview(search)
    defer { search.removeFromSuperview() }
    #expect(search.becomeFirstResponder())
    // Decided just after, once the field taking the keys is known.
    try await Task.sleep(for: .milliseconds(50))
    #expect(keys.transform == .identity)
    search.resignFirstResponder()
  }

  @Test func keysThatCannotFollowStayWhileTheCardMovesAndStepDownOnceItRestsOpen() throws {
    let harness = try Harness()
    defer { harness.close() }
    harness.controller.beginDrag()
    harness.controller.drag(translation: 120)
    #expect(harness.field.isFirstResponder, "Dragging never resigns the composer")
    #expect(!harness.keysAway, "The real keys stay on screen while the card moves")
    #expect(harness.contentHost?.view.isUserInteractionEnabled == true, "Turning its touches off would resign the field")

    // Released short of halfway, nothing about the keyboard ever changed.
    harness.controller.endDrag(velocity: -600)
    #expect(harness.field.isFirstResponder)
    #expect(!harness.keysAway)

    // Resting open, the keys step out of the drawer's way; the field keeps its focus.
    harness.controller.setPresented(true, animated: false)
    #expect(harness.keysAway)
    #expect(harness.field.isFirstResponder)
    // Dragging the open card again brings them back up with it.
    harness.controller.beginDrag()
    #expect(!harness.keysAway)
    #expect(harness.field.isFirstResponder)
  }

  @Test func closingOntoTheSameSessionGivesTheKeysBack() throws {
    let harness = try Harness()
    defer { harness.close() }
    harness.controller.contentSessionID = "ses_a"
    harness.controller.setPresented(true, animated: false)
    #expect(harness.keysAway)
    harness.controller.setPresented(false, animated: false)
    #expect(harness.field.isFirstResponder)
    #expect(!harness.keysAway, "Closing onto the same session gives the keys back")
    // The hold is over: the next drag starts afresh.
    harness.controller.setPresented(true, animated: false)
    #expect(harness.keysAway)
  }

  @Test func aSessionChosenInTheDrawerLetsTheKeyboardGoWhileTheDrawerCoversTheCard() async throws {
    let harness = try Harness()
    defer { harness.close() }
    harness.controller.contentSessionID = "ses_a"
    harness.controller.setPresented(true, animated: false)
    #expect(harness.keysAway)

    harness.controller.contentSessionID = "ses_b"
    #expect(!harness.keysAway, "The composer's next focus shows the keys")
    // The focus goes just after, outside the SwiftUI update that chose it.
    try await Task.sleep(for: .milliseconds(50))
    #expect(!harness.field.isFirstResponder, "Another session opens with the keyboard down")
    #expect(harness.contentHost?.view.isUserInteractionEnabled == false, "The card under the open drawer takes no touches")

    harness.controller.setPresented(false, animated: false)
    #expect(!harness.field.isFirstResponder)
    #expect(harness.contentHost?.view.isUserInteractionEnabled == true)
  }

  @Test func anotherFieldTakingTheKeyboardEndsTheHold() throws {
    let harness = try Harness()
    defer { harness.close() }
    harness.controller.setPresented(true, animated: false)
    #expect(harness.keysAway)

    let search = UITextField()
    harness.window.addSubview(search)
    defer { search.removeFromSuperview() }
    #expect(search.becomeFirstResponder())
    #expect(!harness.keysAway, "The composer's next focus shows the keys")
    search.resignFirstResponder()
  }

  @Test func aHardwareKeyboardCannotTypeIntoTheComposerTheDrawerTakesAway() throws {
    let harness = try Harness()
    defer { harness.close() }
    harness.controller.beginDrag()
    harness.controller.drag(translation: 120)
    #expect(DrawerKeyboardHold.isHeld(harness.field), "Mid-drag, Return must not send from a card on its way out")
    harness.controller.endDrag(velocity: -600)
    #expect(!DrawerKeyboardHold.isHeld(harness.field), "Back in place, the composer types again")
    harness.controller.setPresented(true, animated: false)
    #expect(DrawerKeyboardHold.isHeld(harness.field))
    harness.controller.setPresented(false, animated: false)
    #expect(!DrawerKeyboardHold.isHeld(harness.field))
  }

  @Test func drawerSearchExcludesTheKeyboardFromTheSessionCardUntilItHides() throws {
    let earlier = try Harness()
    defer { earlier.close() }
    earlier.field.resignFirstResponder()

    let harness = try Harness()
    defer { harness.close() }
    harness.field.resignFirstResponder()
    harness.controller.setPresented(true, animated: false)
    let drawerView = try #require(harness.controller.children.first?.view)
    let search = UITextField()
    drawerView.addSubview(search)
    defer { search.removeFromSuperview() }

    DrawerKeyboardHold.setDrawerSearching(true)
    #expect(search.becomeFirstResponder())
    #expect(DrawerKeyboardHold.excludesKeyboard, "Drawer search excludes the keyboard from the peeking session card")
    #expect((harness.contentHost as? UIHostingController<FieldProbe>)?.safeAreaRegions == .container)

    DrawerKeyboardHold.setDrawerSearching(false)
    #expect(DrawerKeyboardHold.excludesKeyboard, "The exclusion holds while the drawer search keyboard is still dismissing")
    search.resignFirstResponder()
    NotificationCenter.default.post(name: UIResponder.keyboardDidHideNotification, object: nil)
    #expect(!DrawerKeyboardHold.excludesKeyboard, "Once the keyboard has hidden, the session card takes keyboard safe areas again")
    #expect((harness.contentHost as? UIHostingController<FieldProbe>)?.safeAreaRegions == .all)
  }

  @Test func suspendedSessionCardTranscriptIgnoresDrawerKeyboardFrameChanges() throws {
    let items: [OpenCodeTranscriptItem] = (0..<12).map { index in
      .userText(id: "m\(index)", text: "Message \(index)")
    }
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "ses_drawer_kb", title: "Session", projectID: "p", directory: "/p", updatedAt: .distantPast)
    let store = Store(initialState: SessionFeature.State(server: server, session: session, cachedItems: items)) {
      Reduce<SessionFeature.State, SessionFeature.Action> { _, _ in .none }
    }
    let config = TranscriptListViewController.Configuration(
      sessionID: session.id, historyGeneration: 0, entries: TranscriptEntry.build(from: items),
      hasEarlierItems: false, isLoadingEarlier: false, earlierHistoryError: nil, isLoading: false,
      isRunning: false, hasPendingRequests: false, isDraft: false, queuedInputs: [], sentItemID: nil, sendGeneration: 0
    )
    let transcript = TranscriptListViewController(
      store: store, configuration: config, composerHeight: 80,
      scrollEdgeBridge: SessionScrollEdgeBridge(), top: .init(), reduceMotion: false,
      setShowsJumpButton: { _ in }, dismissKeyboard: {}, onPreviewImage: { _ in }
    )
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    defer {
      window.isHidden = true
      NotificationCenter.default.post(
        name: UIResponder.keyboardWillChangeFrameNotification,
        object: nil,
        userInfo: [
          UIResponder.keyboardFrameEndUserInfoKey: CGRect.zero,
          UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
        ]
      )
    }
    let container = UIViewController()
    container.addChild(transcript)
    container.view.addSubview(transcript.view)
    transcript.view.frame = container.view.bounds
    transcript.view.autoresizingMask = [UIView.AutoresizingMask.flexibleWidth, .flexibleHeight]
    transcript.didMove(toParent: container)
    window.rootViewController = container
    window.makeKeyAndVisible()
    container.view.layoutIfNeeded()

    let scroll = try #require(transcript.view as? UICollectionView)
    let baseBottomInset = scroll.contentInset.bottom
    let baseOffsetY = scroll.contentOffset.y

    // Suspend the session card container as `SessionDrawerViewController.setContentTouches(false)` does when the drawer is open.
    container.view.isUserInteractionEnabled = false

    let screenBounds = window.screen.bounds
    let keyboardFrame = CGRect(x: 0, y: screenBounds.maxY - 320, width: screenBounds.width, height: 320)
    NotificationCenter.default.post(
      name: UIResponder.keyboardWillChangeFrameNotification,
      object: nil,
      userInfo: [
        UIResponder.keyboardFrameEndUserInfoKey: keyboardFrame,
        UIResponder.keyboardAnimationDurationUserInfoKey: 0.25,
      ]
    )
    container.view.layoutIfNeeded()

    #expect(abs(scroll.contentInset.bottom - baseBottomInset) <= 0.5, "Suspended card bottom inset jumped from \(baseBottomInset) to \(scroll.contentInset.bottom)")
    #expect(abs(scroll.contentOffset.y - baseOffsetY) <= 1.5, "Suspended card offset jumped from \(baseOffsetY) to \(scroll.contentOffset.y)")
  }

  /// Closing the drawer mid-search restores keyboard safe-area regions on the
  /// session card and clears `DrawerKeyboardHold.excludesKeyboard` so the
  /// composer is never left under the keyboard.
  @Test func closingDrawerMidSearchRestoresCardKeyboardSafeArea() throws {
    let keys = UIView(frame: CGRect(x: 0, y: 0, width: 440, height: 300))
    let harness = try Harness(keys: keys)
    defer {
      DrawerKeyboardHold.setDrawerSearching(false)
      harness.close()
    }
    harness.controller.contentSessionID = "ses_a"
    harness.controller.setPresented(true, animated: false)

    // Focus drawer search while the drawer is open.
    DrawerKeyboardHold.setDrawerSearching(true)
    #expect(DrawerKeyboardHold.excludesKeyboard)
    #expect((harness.contentHost as? UIHostingController<FieldProbe>)?.safeAreaRegions == .container)

    // Close the drawer mid-search without first tapping Cancel in the search bar.
    harness.controller.setPresented(false, animated: false)
    #expect(!DrawerKeyboardHold.excludesKeyboard, "Closing the drawer mid-search clears keyboard exclusion")
    #expect((harness.contentHost as? UIHostingController<FieldProbe>)?.safeAreaRegions == .all, "Closing the drawer mid-search restores .all safeAreaRegions so the composer is never left under the keyboard")
  }
}
