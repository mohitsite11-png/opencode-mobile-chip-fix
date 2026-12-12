import ComposableArchitecture
import SwiftUI

/// The Living Orb's card or sheet over the composer: what the composer hides
/// and gives up while it's covered, and the request that shrinks it back.
extension SessionView {
  /// The Living Orb's card or sheet covers the composer (`call.stage.covers`):
  /// the composer and its pills hide under its glass rather than show
  /// through it, until the call shrinks back to the orb or ends.
  var floatingCallCovers: Bool {
    guard let callStore, !callStore.phase.isTerminal,
      FloatingCallStageTunables.covers.value else { return false }
    let stage = callStore.floatingStage
    let grown = max(stage.stage, stage.dragTarget ?? .orb)
    guard grown > .orb else { return false }
    return grown.covers(composer: floatingCallCenter.composerColumn, card: floatingCallCenter.card)
  }

  /// The resting orb's room above the composer, so the transcript ends
  /// above it and it never covers the last line (`OrbClearance`). Only the
  /// screen showing makes room.
  var orbClearance: OrbClearance {
    let active = !store.isCovered && callStore.map { !$0.phase.isTerminal } == true
    return OrbClearance(geometry: orbGeometry, center: floatingCallCenter, isActive: active)
  }

  func floatingCallCoverage(_ content: some View) -> some View {
    content
      // Covered, the composer gives up what it had open: the keyboard, the
      // + menu and its photos, the model panels, autocomplete. None would
      // show, and each would come back stranded when the call shrinks.
      .onChange(of: floatingCallCovers) { _, covers in
        guard covers else { return }
        modelListFocusRestore.cancel()
        endTextFocus()
        attachmentMenuRestoresFocus = false
        // The photo sheet goes at once: folding, it would land on the hidden
        // composer and hand it the keyboard.
        if photoSheet.isShown || showsAllPhotos { resetPhotoSheet() }
        if attachmentMenu != .closed { closeAttachmentMenu() }
        recentPeek.hide()
        closeModelPanels()
        if store.autocomplete.isOpen { store.send(.autocomplete(.dismissed)) }
      }
      // The card and the sheet would cover a docked request: the call
      // shrinks back to its orb, which sits above the composer, whichever
      // request docks and on whichever screen, once it's uncovered.
      .onChange(of: RequestDockCall(store: store, docksRequest: docksRequest), initial: true) { _, dock in
        guard dock.shrinksCall else { return }
        callStore?.send(.floatingStage(.requestDocked))
      }
  }
}

/// Which request docks in the composer, on which screen: a new one (another
/// waiting session, a subagent popped back to its parent, a queued request
/// replacing the answered one) or the screen uncovering makes way for it.
struct RequestDockCall: Equatable {
  var identity: SessionFeature.State.TaskIdentity
  var requestID: String?
  var isCovered: Bool
  var docksRequest: Bool

  /// A screen under another (a pushed subagent, the drawer's next) leaves
  /// the call alone until it's the one showing.
  var shrinksCall: Bool { docksRequest && !isCovered }
}

extension RequestDockCall {
  @MainActor init(store: StoreOf<SessionFeature>, docksRequest: Bool) {
    self.init(identity: store.taskIdentity, requestID: store.dockRequestID, isCovered: store.isCovered, docksRequest: docksRequest)
  }
}

/// The composer's frame without the orb's room, and its readable column
/// (narrower on an iPad's wide pane). They change every frame the composer
/// rides the keyboard, so only the `OrbClearance` leaves observe them, never
/// `SessionView` (as `PhotoSheetPresentation` keeps the photo sheet's).
@MainActor @Observable
final class OrbClearanceGeometry {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  var composer: CGRect = .zero
  var column: CGRect = .zero
}

/// The resting orb's room above the composer: from where the orb actually
/// rests (dragged, nudged, over a keyboard) to this composer's top, worked
/// out from the composer in the same pass, so a keyboard or a growing
/// composer never swings it. Beside the composer's readable column, or
/// dragged well up over the transcript, it makes none; without a call it
/// reads nothing.
@MainActor
struct OrbClearance {
  let geometry: OrbClearanceGeometry
  let center: FloatingCallCenter
  let isActive: Bool

  var value: CGFloat {
    guard isActive else { return 0 }
    let composer = geometry.composer
    guard let orb = center.restingOrb(composerTop: composer.minY) else { return 0 }
    let column = geometry.column.width > 0
      ? CGRect(x: geometry.column.minX, y: composer.minY, width: geometry.column.width, height: composer.height)
      : composer
    return FloatingCallRestArea.clearance(orb: orb, composer: column, gap: FloatingCallTunables.composerGap.value)
  }
}

/// The orb's room as padding above the composer column, following the orb.
struct OrbClearancePadding: ViewModifier {
  let clearance: OrbClearance
  let reducedMotion: Bool

  func body(content: Content) -> some View {
    let room = clearance.value
    content
      .padding(.top, room)
      .animation(Motion.layout.animation(room > 0 ? .enter : .exit, reduceMotion: reducedMotion), value: room)
  }
}

/// Lifts what stands above the composer (the jump button, a draft's
/// projects) by `base` and the orb's room.
struct OrbClearanceLift: ViewModifier {
  let clearance: OrbClearance
  let base: CGFloat

  func body(content: Content) -> some View {
    content.offset(y: -(base + clearance.value))
  }
}
