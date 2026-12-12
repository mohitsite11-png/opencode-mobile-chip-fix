import ComposableArchitecture
import CoreGraphics
import Foundation
import SwiftUI
import UIKit

// MARK: - Catalog & Section Builder

nonisolated enum OnePickerCatalog {
  /// Builds truthful One Picker sections:
  /// - Searching: flat ranked `searchResults` across `models` (words in any
  ///   order, provider matching, and optional trailing level words such as `"opus high"`).
  /// - Idle: `Favorites`, then `Recent` (frozen at open, excluding favorites,
  ///   always keeping `currentModelID` visible at the top if not already in
  ///   Favorites or Recent), then per-provider sections in the server's order
  ///   (unless `showsAllModels` is off and Favorites + Recent already offer >= 2 picks).
  static func sections(
    models: [OpenCodeModel],
    favorites: Set<String>,
    recents: [String],
    currentModelID: String?,
    filter: String,
    recentLimit: Int = 3,
    showsAllModels: Bool = true
  ) -> [ModelPickerSection] {
    let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines)
    if !needle.isEmpty {
      let ranked = ModelSearch.rank(
        models,
        query: needle,
        favorites: favorites,
        recents: recents,
        parseLevel: true
      )
      guard !ranked.isEmpty else { return [] }
      return [ModelPickerSection(kind: .searchResults, models: ranked)]
    }

    let byID = Dictionary(models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let favModels = models.filter { favorites.contains($0.id) }
    let favIDs = Set(favModels.map(\.id))

    var recentModels: [OpenCodeModel] = []
    var seenRecent: Set<String> = []
    let cap = max(0, recentLimit)
    if cap > 0 {
      for id in recents where !favIDs.contains(id) {
        guard seenRecent.insert(id).inserted, let model = byID[id] else { continue }
        recentModels.append(model)
        if recentModels.count >= cap { break }
      }
      if let currentID = currentModelID,
         !favIDs.contains(currentID),
         !recentModels.contains(where: { $0.id == currentID }),
         let current = byID[currentID] {
        recentModels.insert(current, at: 0)
        if recentModels.count > cap {
          recentModels = Array(recentModels.prefix(cap))
        }
      }
    }

    var out: [ModelPickerSection] = []
    if !favModels.isEmpty {
      out.append(ModelPickerSection(kind: .favorites, models: favModels))
    }
    if !recentModels.isEmpty {
      out.append(ModelPickerSection(kind: .recent, models: recentModels))
    }

    let curatedCount = favModels.count + recentModels.count
    if showsAllModels || curatedCount < 2 {
      var order: [String] = []
      var byProvider: [String: [OpenCodeModel]] = [:]
      for model in models {
        if byProvider[model.providerID] == nil { order.append(model.providerID) }
        byProvider[model.providerID, default: []].append(model)
      }
      out += order.map { ModelPickerSection(kind: .provider($0), models: byProvider[$0] ?? []) }
    }
    return out
  }

  /// Returns an explicit level parsed from the search query (`"astra high"` → `"high"`),
  /// resolved against `model.variants`, or `nil` when no level word was typed.
  static func parsedSearchLevel(query: String, for model: OpenCodeModel) -> (level: String?, matched: Bool) {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, ModelLevelScale(variants: model.variants).isAdjustable,
          let requested = ModelSearch.parseLevelQuery(trimmed).level
    else { return (nil, false) }
    return (ModelSearch.resolveVariant(requested, for: model), true)
  }
}

// MARK: - Pure 120 Hz Analytical Morph & Keyboard Simulation

/// Pure value-type simulation for One Picker's Liquid Glass morph, detents,
/// interactive drag, and bottom-search keyboard ride. Tested directly at 120 Hz
/// in `ModelPickerTests` to guarantee zero single-frame jumps and stationary
/// edge stability (`1/64 pt` two-edge snapping).
nonisolated struct OnePickerSimulation: Equatable, Sendable {
  enum Phase: Equatable, Sendable {
    case closed
    case armed
    case open
    case closing
  }

  enum DragOutcome: Equatable, Sendable {
    case stayAtDetent(ModelListDetent)
    case expandToLarge
    case collapseToMedium
    case dismiss
  }

  struct Metrics: Equatable, Sendable {
    var viewport: CGRect
    var sourceRect: CGRect
    var sourceRadius: CGFloat = 28
    var ceiling: CGFloat = 104
    var compactHeight: CGFloat = 460
    var sideInset: CGFloat = 8
    var bottomInset: CGFloat = 8
    var keyboardGap: CGFloat = 6
    var topRadius: CGFloat = 32
    var bottomRadius: CGFloat = 46
    var keyboardTop: CGFloat? = nil

    var floorY: CGFloat { viewport.maxY - bottomInset }

    var activeBottomY: CGFloat {
      if let kt = keyboardTop, kt < floorY {
        return max(ceiling + 140, kt - keyboardGap)
      }
      return floorY
    }

    var compactTopY: CGFloat {
      min(activeBottomY - 140, max(ceiling, floorY - compactHeight))
    }

    func restingTopY(for detent: ModelListDetent) -> CGFloat {
      if keyboardTop != nil || detent == .large {
        return ceiling
      }
      return compactTopY
    }

    var targetMinX: CGFloat { viewport.minX + sideInset }
    var targetMaxX: CGFloat { viewport.maxX - sideInset }
  }

  struct FramePose: Equatable, Sendable {
    var rect: CGRect
    var targetRect: CGRect
    var layoutSize: CGSize
    var topRadius: CGFloat
    var bottomRadius: CGFloat
    var contentReveal: CGFloat
    var contentClipHeight: CGFloat = 0
    var searchBarReveal: CGFloat = 0
    var glassOpacity: Double
    var composerOpacity: Double
    var backdropStrength: Double
  }

  private(set) var phase: Phase = .closed
  private(set) var detent: ModelListDetent = .medium
  private(set) var isDragging = false
  private(set) var reduceMotion = false

  var metrics: Metrics
  var top: SpringSolver
  var bottom: SpringSolver
  var sideProgress: SpringSolver
  var reveal: SpringSolver
  var reduceFade: SpringSolver

  private var dragOriginTop: CGFloat = 0
  private var dragOriginDetent: ModelListDetent = .medium
  private var didCrossCloseThreshold = false
  private var frozenClosingLayoutSize: CGSize?
  private var lastPinnedClosingBottom: CGFloat?
  private var closingComposerRestFrames = 0

  init(
    metrics: Metrics = Metrics(
      viewport: CGRect(x: 0, y: 0, width: 402, height: 874),
      sourceRect: CGRect(x: 20, y: 780, width: 362, height: 56)
    )
  ) {
    self.metrics = metrics
    self.top = SpringSolver(value: metrics.sourceRect.minY, duration: 0.35, bounce: 0.06)
    self.bottom = SpringSolver(value: metrics.sourceRect.maxY, duration: 0.267, bounce: 0)
    self.sideProgress = SpringSolver(value: 0, duration: 0.25, bounce: 0, positionEpsilon: 0.001, velocityEpsilon: 0.02)
    self.reveal = SpringSolver(value: 0, duration: 0.24, bounce: 0, positionEpsilon: 0.001, velocityEpsilon: 0.02)
    self.reduceFade = SpringSolver(value: 0, duration: 0.20, bounce: 0, positionEpsilon: 0.001, velocityEpsilon: 0.02)
  }

  /// Two-edge `1/64 pt` snapping (`kit-motion` rule): snapping both edges and
  /// subtracting guarantees an anchored edge never jiggles by 1 sub-pixel quantum.
  static func snapGrid(_ value: CGFloat) -> CGFloat {
    (value * 64).rounded() / 64
  }

  var isShown: Bool { phase != .closed }
  var isOpen: Bool { phase == .open }

  var isAllSettled: Bool {
    if reduceMotion { return reduceFade.isSettled }
    return top.isSettled && bottom.isSettled && sideProgress.isSettled && reveal.isSettled
  }

  mutating func arm(
    metrics: Metrics,
    initialDetent: ModelListDetent = .medium,
    reduceMotion: Bool
  ) {
    self.metrics = metrics
    self.detent = initialDetent
    self.reduceMotion = reduceMotion
    self.isDragging = false
    self.frozenClosingLayoutSize = nil
    if phase == .closing {
      return
    }
    phase = .armed
    top = SpringSolver(value: metrics.sourceRect.minY, duration: 0.35, bounce: 0.06)
    bottom = SpringSolver(value: metrics.sourceRect.maxY, duration: 0.267, bounce: 0)
    sideProgress = SpringSolver(value: 0, duration: 0.25, bounce: 0, positionEpsilon: 0.001, velocityEpsilon: 0.02)
    reveal = SpringSolver(value: 0, duration: 0.24, bounce: 0, positionEpsilon: 0.001, velocityEpsilon: 0.02)
    reduceFade = SpringSolver(value: 0, duration: 0.20, bounce: 0, positionEpsilon: 0.001, velocityEpsilon: 0.02)
  }

  /// Launches or retargets the morph open, preserving in-flight velocity when
  /// reversing a closing picker mid-flight.
  mutating func launchOpen(
    openDuration: Double = 0.35,
    openBounce: Double = 0.06,
    widthDuration: Double = 0.25,
    bottomDuration: Double = 0.267,
    contentDuration: Double = 0.24,
    reduceFadeDuration: Double = 0.20
  ) {
    let wasClosing = phase == .closing
    frozenClosingLayoutSize = nil
    phase = .open
    isDragging = false
    let targetTop = metrics.restingTopY(for: detent)
    let targetBottom = metrics.activeBottomY
    if reduceMotion {
      top = SpringSolver(value: targetTop, target: targetTop, duration: openDuration, bounce: 0)
      bottom = SpringSolver(value: targetBottom, target: targetBottom, duration: bottomDuration, bounce: 0)
      sideProgress = SpringSolver(value: 1, target: 1, duration: widthDuration, bounce: 0, positionEpsilon: 0.001, velocityEpsilon: 0.02)
      reveal = SpringSolver(value: 1, target: 1, duration: contentDuration, bounce: 0, positionEpsilon: 0.001, velocityEpsilon: 0.02)
      reduceFade.retarget(to: 1, preservingVelocity: wasClosing ? nil : 0, duration: reduceFadeDuration, bounce: 0)
      return
    }
    top.retarget(to: targetTop, preservingVelocity: wasClosing ? nil : 0, duration: openDuration, bounce: openBounce)
    bottom.retarget(to: targetBottom, preservingVelocity: wasClosing ? nil : 0, duration: bottomDuration, bounce: 0)
    sideProgress.retarget(to: 1, preservingVelocity: wasClosing ? nil : 0, duration: widthDuration, bounce: 0)
    reveal.retarget(to: 1, preservingVelocity: wasClosing ? nil : 0, duration: contentDuration, bounce: 0)
  }

  /// Updates keyboard geometry (e.g. bottom search focusing or dismissing) on a
  /// critically damped spring, carrying existing velocity so there is zero jump.
  mutating func updateKeyboardTop(
    _ keyboardTop: CGFloat?,
    rideDuration: Double = 0.267,
    omega: CGFloat? = nil,
    zeta: CGFloat? = nil
  ) {
    let changed = metrics.keyboardTop != keyboardTop
    metrics.keyboardTop = keyboardTop
    guard phase == .open, !isDragging else { return }
    let targetTop = metrics.restingTopY(for: detent)
    let targetBottom = metrics.activeBottomY
    if reduceMotion {
      top.value = targetTop
      top.target = targetTop
      bottom.value = targetBottom
      bottom.target = targetBottom
      return
    }
    if changed {
      top.retarget(to: targetTop, duration: rideDuration, bounce: 0)
      bottom.retarget(to: targetBottom, duration: rideDuration, bounce: 0)
      if let omega, let zeta {
        top.omega = omega
        top.zeta = zeta
        bottom.omega = omega
        bottom.zeta = zeta
      }
    } else if let omega, let zeta, !bottom.isSettled {
      bottom.omega = omega
      bottom.zeta = zeta
    }
  }

  /// Retargets an already-closing fold (such as a grabber drag release) onto the
  /// resolved composer destination, clamping downward velocity when the rising
  /// keyboard carries the destination above the dragged top edge.
  mutating func retargetClose(
    to destinationRect: CGRect,
    keepsKeyboard: Bool = false,
    closeDuration: Double = 0.28,
    omega: CGFloat? = nil,
    zeta: CGFloat? = nil
  ) {
    guard phase == .closing else { return }
    metrics.sourceRect = destinationRect
    // The composer's presentation layer only starts its keyboard move next
    // frame: rest from before the retarget isn't rest on the new destination.
    lastPinnedClosingBottom = nil
    closingComposerRestFrames = -Self.composerRestHoldAfterRetarget
    if !keepsKeyboard {
      metrics.keyboardTop = nil
    }
    if reduceMotion { return }
    let clampedVy: CGFloat? = if top.value > destinationRect.minY, top.velocity > 0 {
      0
    } else {
      nil
    }
    top.retarget(to: destinationRect.minY, preservingVelocity: clampedVy, duration: closeDuration, bounce: 0)
    bottom.retarget(to: destinationRect.maxY, duration: closeDuration, bounce: 0)
    sideProgress.retarget(to: 0, duration: closeDuration, bounce: 0)
    if let omega, let zeta {
      top.omega = omega
      top.zeta = zeta
      bottom.omega = omega
      bottom.zeta = zeta
      sideProgress.omega = omega
      sideProgress.zeta = zeta
    }
  }

  mutating func setDetent(
    _ next: ModelListDetent,
    preservingVelocity velocityY: CGFloat? = nil,
    duration: Double = 0.34,
    bounce: Double = 0.04
  ) {
    detent = next
    isDragging = false
    guard phase == .open else { return }
    let targetTop = metrics.restingTopY(for: next)
    if reduceMotion {
      top.value = targetTop
      top.target = targetTop
      top.velocity = 0
      return
    }
    top.retarget(to: targetTop, preservingVelocity: velocityY, duration: duration, bounce: bounce)
  }

  mutating func beginDrag() {
    guard phase == .open else { return }
    isDragging = true
    dragOriginTop = top.value
    dragOriginDetent = detent
    didCrossCloseThreshold = false
    top.velocity = 0
  }

  /// Applies a 1:1 finger translation (`dy > 0` downward). Returns `true` once
  /// when crossing `dragCloses` from `.medium` so the caller plays `.threshold`.
  @discardableResult
  mutating func updateDrag(translationY dy: CGFloat, dragCloses: CGFloat = 88) -> Bool {
    guard phase == .open else { return false }
    if !isDragging { beginDrag() }
    let ceiling = metrics.ceiling
    let minHeight: CGFloat = 64
    let rawTop = dragOriginTop + dy
    let clampedTop: CGFloat
    if rawTop < ceiling {
      let rubber = MotionRubberBand(dimension: 36, coefficient: 0.3).stretch(ceiling - rawTop)
      clampedTop = ceiling - rubber
    } else {
      clampedTop = min(bottom.value - minHeight, rawTop)
    }
    top.value = clampedTop
    top.target = clampedTop
    top.velocity = 0

    if dragOriginDetent == .medium, dy >= dragCloses, !didCrossCloseThreshold {
      didCrossCloseThreshold = true
      return true
    }
    if dy < dragCloses * 0.75 {
      didCrossCloseThreshold = false
    }
    return false
  }

  mutating func endDrag(
    translationY dy: CGFloat,
    velocityY vy: CGFloat,
    dragCloses: CGFloat = 88,
    throwCloses: CGFloat = 680,
    detentDuration: Double = 0.34,
    detentBounce: Double = 0.04,
    closeDuration: Double = 0.30,
    contentOutDuration: Double = 0.16,
    destinationRect: CGRect? = nil,
    keepsKeyboard: Bool = false
  ) -> DragOutcome {
    guard isDragging else { return .stayAtDetent(detent) }
    isDragging = false
    let origin = dragOriginDetent

    switch origin {
    case .medium:
      if dy < -36 || (vy < -420 && dy < -14), metrics.keyboardTop == nil {
        setDetent(.large, preservingVelocity: vy, duration: detentDuration, bounce: detentBounce)
        return .expandToLarge
      }
      if dy > dragCloses || (vy > throwCloses && dy > 16) {
        startClose(
          to: destinationRect ?? metrics.sourceRect,
          preservingTopVelocity: vy,
          keepsKeyboard: keepsKeyboard,
          closeDuration: closeDuration,
          contentOutDuration: contentOutDuration
        )
        return .dismiss
      }
      setDetent(.medium, preservingVelocity: vy, duration: detentDuration, bounce: detentBounce)
      return .stayAtDetent(.medium)

    case .large:
      if (vy > max(throwCloses * 1.25, 850) && dy > 40) || top.value > metrics.compactTopY + dragCloses {
        startClose(
          to: destinationRect ?? metrics.sourceRect,
          preservingTopVelocity: vy,
          keepsKeyboard: keepsKeyboard,
          closeDuration: closeDuration,
          contentOutDuration: contentOutDuration
        )
        return .dismiss
      }
      if dy > 36 || (vy > 380 && dy > 14), metrics.keyboardTop == nil {
        setDetent(.medium, preservingVelocity: vy, duration: detentDuration, bounce: detentBounce)
        return .collapseToMedium
      }
      setDetent(.large, preservingVelocity: vy, duration: detentDuration, bounce: detentBounce)
      return .stayAtDetent(.large)
    }
  }

  /// Folds the picker smoothly back into `destinationRect`, preserving any
  /// existing velocity (or drag release velocity) with zero bounce.
  mutating func startClose(
    to destinationRect: CGRect,
    preservingTopVelocity velocityY: CGFloat? = nil,
    keepsKeyboard: Bool = false,
    holdBottomUntilKeyboardSync: Bool = false,
    closeDuration: Double = 0.30,
    contentOutDuration: Double = 0.16,
    reduceFadeDuration: Double = 0.20
  ) {
    if phase == .armed || phase == .closed {
      reset()
      return
    }
    if frozenClosingLayoutSize == nil {
      frozenClosingLayoutSize = drawnFrame().targetRect.size
    }
    metrics.sourceRect = destinationRect
    if !keepsKeyboard {
      metrics.keyboardTop = nil
    }
    isDragging = false
    phase = .closing
    lastPinnedClosingBottom = nil
    closingComposerRestFrames = 0
    if reduceMotion {
      reduceFade.retarget(to: 0, duration: reduceFadeDuration, bounce: 0)
      return
    }
    top.retarget(to: destinationRect.minY, preservingVelocity: velocityY, duration: closeDuration, bounce: 0)
    if holdBottomUntilKeyboardSync {
      bottom.retarget(to: bottom.value, duration: closeDuration, bounce: 0)
    } else {
      bottom.retarget(to: destinationRect.maxY, duration: closeDuration, bounce: 0)
    }
    sideProgress.retarget(to: 0, duration: closeDuration, bounce: 0)
    reveal.retarget(to: 0, duration: contentOutDuration, bounce: 0)
  }

  mutating func reset() {
    phase = .closed
    isDragging = false
    detent = .medium
    frozenClosingLayoutSize = nil
    lastPinnedClosingBottom = nil
    closingComposerRestFrames = 0
    metrics.keyboardTop = nil
    top = SpringSolver(value: metrics.sourceRect.minY, duration: 0.35, bounce: 0.06)
    bottom = SpringSolver(value: metrics.sourceRect.maxY, duration: 0.267, bounce: 0)
    sideProgress = SpringSolver(value: 0, duration: 0.25, bounce: 0, positionEpsilon: 0.001, velocityEpsilon: 0.02)
    reveal = SpringSolver(value: 0, duration: 0.24, bounce: 0, positionEpsilon: 0.001, velocityEpsilon: 0.02)
    reduceFade = SpringSolver(value: 0, duration: 0.20, bounce: 0, positionEpsilon: 0.001, velocityEpsilon: 0.02)
  }

  /// Closing with no keyboard, the live composer owns the bottom edge: the
  /// controller pins it there once a frame. Once the composer has come to
  /// rest, the fold lands on it: off its destination (the keyboard came or
  /// went, or the synthetic resting rect was off), the destination moves onto
  /// it and `top` retargets there with its velocity, so the glass never
  /// detaches or stretches; and once the rest of the fold has settled, the
  /// bottom takes the composer's edge as its target, so the close can't be
  /// held open forever. While the close still waits on the keyboard
  /// (`countsRest` false) the composer only pins the bottom.
  mutating func pinClosingToComposer(_ live: CGRect, countsRest: Bool = true) {
    defer { lastPinnedClosingBottom = live.maxY }
    bottom.value = live.maxY
    guard phase == .closing, !reduceMotion, let last = lastPinnedClosingBottom else { return }
    guard countsRest, abs(live.maxY - last) <= bottom.positionEpsilon else {
      closingComposerRestFrames = 0
      return
    }
    closingComposerRestFrames += 1
    guard closingComposerRestFrames >= Self.composerRestFrames else { return }
    let src = metrics.sourceRect
    if abs(live.minY - src.minY) > 0.5 || abs(live.maxY - src.maxY) > 0.5 {
      metrics.sourceRect = CGRect(x: src.minX, y: live.minY, width: src.width, height: live.height)
      top.target = live.minY
    }
    guard top.isSettled, sideProgress.isSettled, reveal.isSettled else { return }
    bottom.target = live.maxY
    bottom.velocity = 0
  }

  /// Frames the live composer must hold still before the close lands on it,
  /// so the first frames of a keyboard curve don't read as rest.
  static let composerRestFrames = 3

  /// Extra still frames after a retarget before the close lands on the
  /// composer, unless it moves first: a keyboard curve can start a few frames
  /// after its notification.
  static let composerRestHoldAfterRetarget = 12

  /// Advances all active springs by `dt` seconds. Returns `true` when settled.
  @discardableResult
  mutating func step(dt: CGFloat) -> Bool {
    guard phase == .open || phase == .closing else { return true }
    if isDragging {
      bottom.step(dt: dt)
      sideProgress.step(dt: dt)
      reveal.step(dt: dt)
      return false
    }
    if reduceMotion {
      let done = reduceFade.step(dt: dt).isSettled
      if done, phase == .closing { phase = .closed }
      return done
    }
    let tDone = top.step(dt: dt).isSettled
    let bDone = bottom.step(dt: dt).isSettled
    let sDone = sideProgress.step(dt: dt).isSettled
    let rDone = reveal.step(dt: dt).isSettled
    let allDone = tDone && bDone && sDone && rDone
    if allDone, phase == .closing {
      phase = .closed
    }
    return allDone
  }

  func drawnFrame() -> FramePose {
    let targetTop = metrics.restingTopY(for: detent)
    let targetBottom = metrics.activeBottomY
    let tx0 = Self.snapGrid(metrics.targetMinX)
    let tx1 = Self.snapGrid(metrics.targetMaxX)
    let ty0 = Self.snapGrid(targetTop)
    let ty1 = Self.snapGrid(max(targetTop + 120, targetBottom))
    let targetRect = CGRect(x: tx0, y: ty0, width: max(1, tx1 - tx0), height: max(120, ty1 - ty0))
    let layoutSize = (phase == .closing ? frozenClosingLayoutSize : nil) ?? targetRect.size

    if reduceMotion {
      let alpha = Double(min(max(reduceFade.value, 0), 1))
      let minSide = min(targetRect.width, targetRect.height)
      let hasKeyboard = metrics.keyboardTop != nil
      let bRad = hasKeyboard ? metrics.topRadius : metrics.bottomRadius
      let gAlpha = phase == .armed || phase == .closed ? 0 : alpha
      let compOp = 1 - gAlpha
      let clipH: CGFloat = if gAlpha <= 0 {
        0
      } else if compOp > 0.02 {
        max(0, targetRect.height - metrics.sourceRect.height - 8)
      } else {
        targetRect.height
      }
      return FramePose(
        rect: targetRect,
        targetRect: targetRect,
        layoutSize: layoutSize,
        topRadius: GlassGeometry.radius(metrics.topRadius, height: minSide),
        bottomRadius: GlassGeometry.radius(bRad, height: minSide),
        contentReveal: CGFloat(alpha),
        contentClipHeight: clipH,
        searchBarReveal: compOp > 0.02 ? 0 : CGFloat(alpha),
        glassOpacity: gAlpha,
        composerOpacity: compOp,
        backdropStrength: alpha
      )
    }

    let pw = min(max(sideProgress.value, 0), 1)
    let src = metrics.sourceRect
    let rawLeft = src.minX + (metrics.targetMinX - src.minX) * pw
    let rawRight = src.maxX + (metrics.targetMaxX - src.maxX) * pw
    let x0 = Self.snapGrid(rawLeft)
    let x1 = Self.snapGrid(rawRight)
    let y0 = Self.snapGrid(top.value)
    let y1 = Self.snapGrid(max(top.value + 44, bottom.value))
    let rect = CGRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(44, y1 - y0))

    let minSide = min(rect.width, rect.height)
    let keyboardLift = max(0, min(1, (metrics.floorY - bottom.value) / 140))
    let targetBottomR = metrics.bottomRadius + (metrics.topRadius - metrics.bottomRadius) * keyboardLift
    let rawTopR = metrics.sourceRadius + (metrics.topRadius - metrics.sourceRadius) * pw
    let rawBottomR = metrics.sourceRadius + (targetBottomR - metrics.sourceRadius) * pw

    if phase == .closed {
      return FramePose(
        rect: rect,
        targetRect: targetRect,
        layoutSize: layoutSize,
        topRadius: GlassGeometry.radius(rawTopR, height: minSide),
        bottomRadius: GlassGeometry.radius(rawBottomR, height: minSide),
        contentReveal: 0,
        contentClipHeight: 0,
        searchBarReveal: 0,
        glassOpacity: 0,
        composerOpacity: 1,
        backdropStrength: 0
      )
    }

    // Pure geometric height fraction in [0, 1] with strict spatial disjointness:
    // while `composerOpacity > 0` (`geomFrac < 0.28`), `contentClipHeight` hard-clips
    // the picker's header and rows at least 8 pt ABOVE the composer's top edge,
    // unrolling downward over `0.28...0.48` only after `composerOpacity == 0`.
    // Meanwhile `max(composerOpacity, contentReveal) >= 0.45` across [0, 1] so
    // the single glass surface is never empty.
    let baseH = min(src.height, targetRect.height)
    let spanH = max(targetRect.height - baseH, 1)
    let geomFrac = min(max((rect.height - baseH) / spanH, 0), 1)
    let composerAlpha = Double(Self.smoothstep(1 - min(max((geomFrac - 0.06) / 0.22, 0), 1)))
    let compBand = src.height + 8
    let curtainRelease = Self.smoothstep(min(max((geomFrac - 0.28) / 0.20, 0), 1))
    let clipH = Self.snapGrid(max(0, rect.height - compBand * (1 - curtainRelease)))
    let roomGate = Self.smoothstep(min(max((clipH - 16) / 64, 0), 1))
    let geomReveal = Self.smoothstep(min(max((geomFrac - 0.08) / 0.28, 0), 1))
    let effectiveReveal = min(geomReveal, roomGate)
    let searchReveal = Self.smoothstep(min(max((geomFrac - 0.38) / 0.20, 0), 1))

    return FramePose(
      rect: rect,
      targetRect: targetRect,
      layoutSize: layoutSize,
      topRadius: GlassGeometry.radius(rawTopR, height: minSide),
      bottomRadius: GlassGeometry.radius(rawBottomR, height: minSide),
      contentReveal: effectiveReveal,
      contentClipHeight: clipH,
      searchBarReveal: searchReveal,
      glassOpacity: 1,
      composerOpacity: composerAlpha,
      backdropStrength: Double(pw)
    )
  }

  static func smoothstep(_ x: CGFloat) -> CGFloat {
    let t = min(max(x, 0), 1)
    return t * t * (3 - 2 * t)
  }
}
