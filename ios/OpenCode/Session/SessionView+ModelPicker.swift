import ComposableArchitecture
#if DEBUG && canImport(HotReloadUI)
import HotReloadUI
#endif
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
extension SessionView {

  /// Whether One Picker can morph directly from the composer capsule on screen.
  var canPresentOnePickerMorph: Bool {
    !docksRequest
  }

  /// Binding passed to `SessionView`'s `.sheet(item:)` so `.modelButtonTapped`
  /// opens the morphing One Picker directly instead of presenting a sheet when
  /// the composer is available (the sheet is its fallback when a docked
  /// request holds the composer).
  var activeSheetPicker: Binding<SessionFeature.State.ActivePicker?> {
    Binding(
      get: {
        if canPresentOnePickerMorph, store.activePicker == .model {
          return nil
        }
        return store.activePicker
      },
      set: { next in
        store.activePicker = next
      }
    )
  }

  /// The message field takes the keyboard back from the model list, unless
  /// something else took the composer meanwhile (another screen, a panel or
  /// menu, a request, dictation, a call) or the field can't be reached. The
  /// field is still faded out under the folding glass, which the binding's
  /// own focus would wait out, so it's focused here, past that fade alone.
  @discardableResult
  func restoreFocusAfterModelList(screen: SessionFeature.State.TaskIdentity) -> Bool {
    guard store.taskIdentity == screen, scenePhase == .active, !onePicker.isOpen,
          attachmentMenu == .closed, !showsBackgroundWork, !floatingCallCovers, !store.isAnsweringRequest,
          store.dictationHold == nil, !store.isDictating, !store.isPreparingDictation,
          let field = scrollEdgeBridge.sendTransition.input, field.window != nil, field.isReachable(ignoringFade: true)
    else { return false }
    switch MessageFieldFocusHandback.attempt(field, sessionSheetDismissing: sessionSheetDismissing) {
    case .raised:
      messageFieldFocused = true
      return true
    case .deferredToSheetDismiss:
      sheetRestoresFocus = true
      return false
    case .refused:
      return false
    }
  }

  /// The attachment menu and the background work panel give way to a model panel.
  func closeOthersForModelPanel() {
    modelListFocusRestore.cancel()
    if attachmentMenu != .closed {
      attachmentMenuRestoresFocus = false
      closeAttachmentMenu()
    }
    showsBackgroundWork = false
  }

  /// The session sheet takes the composer's keyboard and UIKit gives it back
  /// as the sheet leaves. Its Model row opens One Picker as it leaves instead,
  /// which refuses that focus while open, so remember where the focused
  /// composer sat for One Picker's close to hand the keyboard back to.
  func showSessionInfo() {
    let composer = attachmentMenuAnchors.composer
    sessionSheetComposer = messageFieldFocused && composer.width > 0 ? composer : nil
    store.send(.sessionInfoTapped)
  }

  /// `restoringFocusTo`: the composer with its keyboard up, when One Picker
  /// opens with the keyboard already down but owes it back (the session sheet).
  func openOnePicker(restoringFocusTo keyboardComposer: CGRect? = nil) {
    guard !onePicker.isOpen else { return }
#if PERF
    PerfTransitionWindow.begin("picker_open")
#endif
    closeOthersForModelPanel()
    let viewport = onePicker.latestViewportInSpace
    let fallbackSource = CGRect(
      x: viewport.minX + 20,
      y: viewport.maxY - 96,
      width: max(200, viewport.width - 40),
      height: 56
    )
    let source = attachmentMenuAnchors.composer.width > 0 ? attachmentMenuAnchors.composer : fallbackSource
    let hadKeyboard = messageFieldFocused
    let initialDetent: ModelListDetent = UIAccessibility.isVoiceOverRunning ? .large : .medium
    let ceiling = headerHeight + 8

    // Hold the transcript's bottom obstruction in place before lowering the
    // keyboard so One Picker takes the keyboard's place without sliding the
    // transcript (like the emoji keyboard or Messages' app drawer).
    scrollEdgeBridge.holdKeyboardPlace()

    onePicker.open(
      sourceRect: source,
      viewport: viewport,
      ceiling: ceiling,
      recentModelIDs: store.recentModelIDs,
      hadKeyboard: hadKeyboard,
      restoresFocusTo: hadKeyboard ? nil : keyboardComposer,
      initialKeyboardTop: nil,
      initialDetent: initialDetent,
      reduceMotion: reducedMotion,
      onLaunch: {
        if hadKeyboard { dismissComposerKeyboard() }
      },
      onOpened: {
        store.send(.modelListOpened)
      }
    )
  }

  func pickOnePickerModel(_ model: OpenCodeModel, level: String?) {
    store.send(.modelPickedWithLevel(model, level))
    closeOnePicker()
  }

  func closeOnePicker() {
#if PERF
    PerfTransitionWindow.begin("picker_close")
#endif
    let restores = onePicker.restoresComposerFocus
    let searchHad = onePicker.searchFocused
    onePicker.restoresComposerFocus = false
    let screen = store.taskIdentity

    // The rows on screen, as last built: nothing is built again to fold.
    let freeze = { [onePicker] in onePicker.catalogCache.shownSections ?? [] }
    let bottomDest = onePicker.restingBottomComposer.width > 0
      ? onePicker.restingBottomComposer
      : (attachmentMenuAnchors.composer.width > 0 ? attachmentMenuAnchors.composer : onePicker.openedFromComposer)
    let keyboardUpDest = onePicker.openedFromComposer.width > 0 ? onePicker.openedFromComposer : bottomDest
    let alreadyClosing = onePicker.simulation.phase == .closing

    if restores && searchHad {
      // Search already holds the keyboard: start closing onto `keyboardUpDest`,
      // then synchronously transfer first responder straight from Search to the
      // message box so the keyboard never drops and re-rises.
      onePicker.handedKeyboardToComposer = true
      if alreadyClosing {
        onePicker.retargetCloseDestination(keyboardUpDest, keepsKeyboard: true, matchingKeyboardSpring: false)
      } else {
        onePicker.close(to: keyboardUpDest, keepsKeyboard: true, matchingKeyboardSpring: false, freezeSections: freeze)
      }
      let raised = restoreFocusAfterModelList(screen: screen)
      if !raised {
        onePicker.handedKeyboardToComposer = false
        onePicker.retargetCloseDestination(bottomDest, keepsKeyboard: false, matchingKeyboardSpring: true)
        dismissComposerKeyboard()
        scrollEdgeBridge.releaseKeyboardPlace(expectingKeyboardReturn: false, animated: !reducedMotion)
      } else {
        modelListFocusRestore.schedule(after: .milliseconds(50)) {
          restoreFocusAfterModelList(screen: screen)
        }
      }
      return
    }

    if restores && !searchHad {
      // Message box had the keyboard when One Picker opened (keyboard is down now):
      // start the fold onto `keyboardUpDest` first, then raise the message box
      // keyboard so `awaitsKeyboardCloseSync` locks onto UIKit's rising curve.
      // Keep `heldBottomObstruction` held until `onePicker.isShown` settles false
      // so `ComposerKeyboardSpacing`'s 6 pt layout catch-up never dips the transcript.
      if alreadyClosing {
        onePicker.retargetCloseDestination(keyboardUpDest, keepsKeyboard: false, matchingKeyboardSpring: true)
      } else {
        onePicker.close(to: keyboardUpDest, keepsKeyboard: false, matchingKeyboardSpring: true, freezeSections: freeze)
      }
      let raised = restoreFocusAfterModelList(screen: screen)
      if !raised {
        onePicker.retargetCloseDestination(bottomDest, keepsKeyboard: false, matchingKeyboardSpring: false)
        scrollEdgeBridge.releaseKeyboardPlace(expectingKeyboardReturn: false, animated: !reducedMotion)
      } else {
        modelListFocusRestore.schedule(after: .milliseconds(50)) {
          restoreFocusAfterModelList(screen: screen)
        }
      }
      return
    }

    if !restores && searchHad {
      // Message box did not have the keyboard, so the search keyboard retreats in
      // step as One Picker folds onto the bottom composer.
      if alreadyClosing {
        onePicker.retargetCloseDestination(bottomDest, keepsKeyboard: false, matchingKeyboardSpring: true)
      } else {
        onePicker.close(to: bottomDest, keepsKeyboard: false, matchingKeyboardSpring: true, freezeSections: freeze)
      }
      dismissComposerKeyboard()
      scrollEdgeBridge.releaseKeyboardPlace(expectingKeyboardReturn: false, animated: !reducedMotion)
      return
    }

    if !alreadyClosing {
      onePicker.close(to: bottomDest, keepsKeyboard: false, matchingKeyboardSpring: false, freezeSections: freeze)
    }
    scrollEdgeBridge.releaseKeyboardPlace(expectingKeyboardReturn: false, animated: !reducedMotion)
  }

  /// A session switch, a call, a request, or dictation taking the composer
  /// closes what grew out of it, at once.
  func closeModelPanels() {
    modelListFocusRestore.cancel()
    scrollEdgeBridge.releaseKeyboardPlace(expectingKeyboardReturn: false, animated: false)
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      onePicker.reset()
    }
  }

  // MARK: Pickers

  var projectPicker: some View {
    ProjectPickerSheet(store: store)
  }

  /// The sheet One Picker falls back to while a docked request holds the composer.
  var modelPicker: some View {
    OnePickerSheetHost(store: store)
      .modifier(ModelPickerDetents { store.activePicker = nil })
  }
}

/// The model picker sheet's medium and large detents. Dragged down from large,
/// a flick closes it and a slower drag rests at medium. VoiceOver's grabber
/// still steps between the two: collapsing there isn't a request to close.
private struct ModelPickerDetents: ViewModifier {
  let close: () -> Void
  @State private var detent: PresentationDetent = .medium
  @State private var drag = SheetDragProbe.Tracker()

  func body(content: Content) -> some View {
    content
      .background(SheetDragProbe(tracker: drag))
      .presentationDetents([.medium, .large], selection: $detent)
      .onChange(of: detent) { old, new in
        guard old == .large, new == .medium, !UIAccessibility.isVoiceOverRunning else { return }
        if drag.downwardVelocity >= ModelPickerTunables.flickCloses.value { close() }
      }
  }
}

/// Watches drags on the sheet it sits in, beside the sheet's own drag, never
/// instead of it: the detent selection says where the sheet settled, not how
/// fast it was thrown there.
private struct SheetDragProbe: UIViewRepresentable {
  /// How fast the latest drag on the sheet was moving down (pt/s): kept as it
  /// moves, since the sheet settles a moment before the drag reports its end.
  @MainActor final class Tracker {
    var downwardVelocity: CGFloat = 0
    nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  }

  let tracker: Tracker

  func makeUIView(context: Context) -> ProbeView { ProbeView(tracker: tracker) }
  func updateUIView(_ view: ProbeView, context: Context) {}
  static func dismantleUIView(_ view: ProbeView, coordinator: ()) { view.detach() }

  final class ProbeView: UIView, UIGestureRecognizerDelegate {
    private let tracker: Tracker
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))

    init(tracker: Tracker) {
      self.tracker = tracker
      super.init(frame: .zero)
      isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      guard window != nil else { return detach() }
      guard pan.view == nil, let sheet = sheetView else { return }
      pan.cancelsTouchesInView = false
      pan.delaysTouchesEnded = false
      pan.delegate = self
      sheet.addGestureRecognizer(pan)
    }

    func detach() { pan.view?.removeGestureRecognizer(pan) }

    private var sheetView: UIView? {
      var responder: UIResponder? = self
      while let next = responder?.next {
        if let controller = next as? UIViewController, controller.presentingViewController != nil,
           let sheet = controller.presentationController as? UISheetPresentationController {
          return sheet.presentedView ?? controller.view
        }
        responder = next
      }
      return nil
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
      switch pan.state {
      case .changed, .ended: tracker.downwardVelocity = max(pan.velocity(in: nil).y, 0)
      default: tracker.downwardVelocity = 0
      }
    }

    func gestureRecognizer(_: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith _: UIGestureRecognizer) -> Bool { true }
  }
}

/// Handing the keyboard back to the message field: UIKit refuses while a sheet
/// over it is still leaving (or while the field refuses focus), and focus state
/// only follows a responder that actually took it.
enum MessageFieldFocusHandback: Equatable {
  case raised
  /// Refused while the session sheet leaves: its `onDismiss` tries again.
  case deferredToSheetDismiss
  case refused

  @MainActor
  static func attempt(_ field: UIResponder, sessionSheetDismissing: Bool) -> Self {
    if field.becomeFirstResponder() { return .raised }
    return sessionSheetDismissing ? .deferredToSheetDismiss : .refused
  }
}
