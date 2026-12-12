import ComposableArchitecture
import SwiftUI
import UIKit

/// An inset Catch Up card owns its layout: rotation, drag translation, and
/// the preview's 0.92 scale must never propagate window safe-area insets
/// into the hosted session's header, transcript, or composer.
final class CatchUpCardSurfaceView: UIView {
  var locksSafeAreaInsets = false {
    didSet {
      guard locksSafeAreaInsets != oldValue else { return }
      safeAreaInsetsDidChange()
    }
  }

  override var safeAreaInsets: UIEdgeInsets {
    locksSafeAreaInsets ? .zero : super.safeAreaInsets
  }
}

extension UIView {
  var isInsideLockedCatchUpCard: Bool {
    var current: UIView? = self
    while let view = current {
      if let card = view as? CatchUpCardSurfaceView, card.locksSafeAreaInsets {
        return true
      }
      current = view.superview
    }
    return false
  }
}

/// Catch Up's mode changes (opening, leaving for the drawer, finishing onto
/// the session) start from rest in the same update that swaps whole screens:
/// another session lays out in the card, the drawer's list comes back, the
/// stage mounts. That commit can take several frames, and an animator
/// started before it keeps its own clock, so the first frame anyone saw was
/// already that far into the motion and its short fades had ended: surfaces
/// vanished and the card jumped.
///
/// `hold` pauses an animator on its first pose; `start` runs everything held
/// once that pose is on screen: when the render server reports a one-frame
/// probe committed with it as done, so a server still drawing the new
/// screens (the first frame of glass, a list) holds the pose rather than
/// losing the motion's start. Surfaces that fade in are held at
/// `prerenderAlpha`, not 0, so that first drawing happens under the held pose
/// rather than on the motion's first frame. Motion from rest only: a flick's
/// flight keeps the finger's clock.
@MainActor
final class CatchUpMotionStart {
  /// Too faint to see over what covers it, but drawn, so a surface's first
  /// frame is paid for while the pose holds.
  static let prerenderAlpha: CGFloat = 0.02

  private var held: [UIViewPropertyAnimator] = []
  private var fades: [(view: UIView, key: String)] = []
  private var isCurrent: (@MainActor () -> Bool)?
  private var generation = 0
  private let probe = CALayer()

  isolated deinit {
    finish()
  }

  /// Shows `animator`'s first pose now and keeps it there until `start`.
  func hold(_ animator: UIViewPropertyAnimator) {
    animator.pauseAnimation()
    held.append(animator)
  }

  /// `view` at full opacity in the model (it takes touches and lays out at
  /// once), drawn at `prerenderAlpha` until it fades in on `Motion.swap` at
  /// the start. Its owner removes the animation under `key` when the
  /// transition lands.
  func holdFadeIn(_ view: UIView, key: String) {
    view.alpha = 1
    // Held faint until `start` replaces it with the real fade.
    let now = view.layer.convertTime(CACurrentMediaTime(), from: nil)
    view.layer.add(Self.fade(beginTime: now + 3600), forKey: key)
    fades.append((view, key))
  }

  /// Runs what's held once the pose is drawn. `isCurrent` is asked then: what
  /// a transition cut short meanwhile held (Catch Up again, a drag) lands at
  /// its end instead of starting. `view` carries the probe.
  func start(on view: UIView, isCurrent: @escaping @MainActor () -> Bool) {
    self.isCurrent = isCurrent
    generation += 1
    let generation = generation
    if probe.superlayer !== view.layer {
      probe.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
      view.layer.addSublayer(probe)
    }
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak self] in
      guard let self, self.generation == generation else { return }
      self.run(starting: self.isCurrent?() ?? false)
    }
    let frame = CABasicAnimation(keyPath: "opacity")
    frame.fromValue = 0
    frame.toValue = 0
    frame.duration = 1.0 / 60
    probe.add(frame, forKey: "catch-up-start-probe")
    CATransaction.commit()
  }

  /// Lands everything held at its end now, without waiting for the frame.
  func finish() {
    generation += 1
    run(starting: false)
  }

  private func run(starting: Bool) {
    isCurrent = nil
    let animators = held
    let fadeIns = fades
    held = []
    fades = []
    for animator in animators where animator.state == .active && !animator.isRunning {
      if starting {
        animator.startAnimation()
      } else {
        // Never released paused: UIKit raises for that.
        animator.stopAnimation(false)
        animator.finishAnimation(at: .end)
      }
    }
    // A fade its owner already removed (the transition landed) stays gone.
    for fade in fadeIns where fade.view.layer.animation(forKey: fade.key) != nil {
      if starting {
        let now = fade.view.layer.convertTime(CACurrentMediaTime(), from: nil)
        fade.view.layer.add(Self.fade(beginTime: now), forKey: fade.key)
      } else {
        fade.view.layer.removeAnimation(forKey: fade.key)
      }
    }
  }

  private static func fade(beginTime: CFTimeInterval) -> CABasicAnimation {
    let fade = Motion.swap.caFade(from: Float(prerenderAlpha), to: 1, reduceMotion: false)
    fade.beginTime = beginTime
    fade.fillMode = .backwards
    return fade
  }
}

/// One piece of work on the next display frame, or sooner with `flush`.
@MainActor
final class CatchUpNextFrame {
  private var body: (() -> Void)?
  private var link: CADisplayLink?

  var isPending: Bool { body != nil }

  isolated deinit {
    link?.invalidate()
  }

  /// Replaces any work still waiting, which runs first.
  func schedule(_ body: @escaping () -> Void) {
    flush()
    self.body = body
    let link = DisplayLinkTarget.link { [weak self] link in
      guard let self else { return link.invalidate() }
      self.flush()
    }
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
    self.link = link
  }

  /// Runs the waiting work now.
  func flush() {
    let body = self.body
    cancel()
    body?()
  }

  /// Drops the waiting work.
  func cancel() {
    link?.invalidate()
    link = nil
    body = nil
  }
}

/// The session card as the top of a catch-up stack.
struct CatchUpStage {
  /// Sessions still to show; the first is the open card.
  var queue: [String]
  /// How the most recently handled card left, for Undo to reverse.
  var undoDirection: HomeFeature.CatchUpDisposition?
  var onDismiss: (HomeFeature.CatchUpDisposition) -> Void
  var onUndo: () -> Void
  var onExit: () -> Void
  /// The stack emptied: Catch Up closes itself (`CatchUpFinish.swift`).
  var onFinish: () -> Void = {}

  var cardID: String? { queue.first }
  var nextCardID: String? { queue.dropFirst().first }
}

/// Lets SwiftUI buttons play the same choreography as a swipe.
@MainActor
final class CatchUpStageProxy {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  var dismiss: (HomeFeature.CatchUpDisposition) -> Void = { _ in }
  var undo: () -> Void = {}

  func dismissCard(_ disposition: HomeFeature.CatchUpDisposition) { dismiss(disposition) }
  func undoCard() { undo() }
}

/// Inert stores that render the next card from its cached transcript. The
/// preview is the real session screen, so when it becomes the open card the
/// live screen, seeded from the same cache, replaces it without a visible seam.
@MainActor
final class CatchUpPreviewStores {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private struct Entry {
    var session: OpenCodeSession
    var items: [OpenCodeTranscriptItem]?
    var isRunning: Bool
    var snapshot: SessionFeature.SwitchSnapshot?
    var activeFamilyIDs: Set<String>
    var store: StoreOf<SessionFeature>
  }

  private var cached: Entry?
  private(set) var revision = 0

  func store(for session: OpenCodeSession, in home: HomeFeature.State) -> StoreOf<SessionFeature> {
    _ = home.previewRevision
    let items = home.transcriptCache[session.id]
    let isRunning = home.activeSessionIDs.contains(session.id)
    let snapshot = home.sessionSnapshots[session.id]
    let familyIDs = snapshot.map { Set($0.family.map(\.id)) } ?? [session.id]
    let activeFamilyIDs = home.activeSessionIDs.isEmpty ? [] : home.activeSessionIDs.intersection(familyIDs)
    if let entry = cached, entry.session == session, entry.items == items, entry.isRunning == isRunning,
       entry.snapshot == snapshot, entry.activeFamilyIDs == activeFamilyIDs {
      return entry.store
    }
    var state = SessionFeature.State(
      server: home.server, session: session, projects: home.projects, cachedItems: items, isRunning: isRunning
    )
    home.seedSessionSnapshot(into: &state)
    // Marked as the card will be once it's open, so it doesn't jump then.
    home.applyOpening(for: session, to: &state)
    state.readsOnView = false
    // Inert: its shell glyph doesn't probe the server either.
    state.requestsConnectionIsAvailable = false
    if let entry = cached, entry.session.id == session.id, entry.store.hasRenderedFirstContentFrame {
      state.hasRenderedFirstContentFrame = true
    }
    revision &+= 1
    if let existingStore = cached?.store {
      existingStore.send(.previewStateReplaced(state))
      cached = Entry(session: session, items: items, isRunning: isRunning, snapshot: snapshot,
                     activeFamilyIDs: activeFamilyIDs, store: existingStore)
      return existingStore
    }
    let store = Store(initialState: state) {
      Reduce<SessionFeature.State, SessionFeature.Action> { state, action in
        // Honor the renderer's first-frame event just like the live screen:
        // the provisional history spacer must disappear in both. Preview
        // stores perform no loading, request handling, or read receipts.
        switch action {
        case .firstContentFrameRendered:
          state.hasRenderedFirstContentFrame = true
        case let .previewStateReplaced(next):
          state = next
        default:
          break
        }
        return .none
      }
    }
    // One preview host, one store: updating its state in place reuses the
    // preview card's SessionView scaffold and glass controls across swipes.
    cached = Entry(session: session, items: items, isRunning: isRunning, snapshot: snapshot,
                   activeFamilyIDs: activeFamilyIDs, store: store)
    return store
  }
}
