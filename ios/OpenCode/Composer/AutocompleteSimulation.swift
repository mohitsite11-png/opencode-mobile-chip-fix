import CoreGraphics
import Foundation
import Observation
import QuartzCore
import SwiftUI
import UIKit

/// Pure, frame-by-frame simulation of the Round 2 Composer Grows autocomplete
/// popover, row slot collapse, concentric highlight, edge fades, and chip flights.
nonisolated struct AutocompleteSimulation: Equatable, Sendable {

  var params: AutocompleteParameters
  var time: Double = 0
  var isOpen = false
  var mode: AutocompleteTrigger.Mode?
  var query = ""
  var key: String?

  var a = AutocompleteSpring(0)
  var g = AutocompleteSpring(0)
  var c = AutocompleteSpring(0)
  var h = AutocompleteSpring(0)

  var rows: [RowState] = []
  var highlightedID: String?
  var userMoved = false
  var hx = AutocompleteSpring(0)
  var hy = AutocompleteSpring(0)
  var hw = AutocompleteSpring(0)
  var hh = AutocompleteSpring(0)
  var ha = AutocompleteSpring(0)

  struct PendingCommit: Equatable, Sendable {
    var items: [AutocompleteItem]
    var highlightedID: String?
    var userMoved: Bool
  }

  var scrollOffset: CGFloat = 0
  /// Drawn past an end of the list, rubber-banded while a finger holds it
  /// (`scrollExcess` is how far the finger is past that end); let go, it
  /// springs home.
  var overscroll = AutocompleteSpring(0)
  var scrollExcess: CGFloat = 0
  var lastCommitTime: Double = -10
  var pendingItems: PendingCommit?
  var pendingCommitAt: Double?
  var contentInScheduledAt: Double?

  var flights: [ChipFlight] = []
  var landedChipIDs: Set<UUID> = []

  init(params: AutocompleteParameters = AutocompleteParameters()) {
    self.params = params
  }

  static func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
    min(max(value, low), high)
  }

  static func smooth(_ edge0: CGFloat, _ edge1: CGFloat, _ x: CGFloat) -> CGFloat {
    let t = clamp((x - edge0) / max(edge1 - edge0, 1e-6), 0, 1)
    return t * t * (3 - 2 * t)
  }

  /// Snaps a single coordinate edge to the pixel grid for `scale`.
  static func snapEdge(_ value: CGFloat, scale: CGFloat) -> CGFloat {
    guard scale > 0 else { return value }
    return (value * scale).rounded() / scale
  }

  /// Snaps a span whose `anchoredEnd` stays fixed while its opposite `start`
  /// edge grows (`start = anchoredEnd - rawSpan`), deriving `span = end - start`
  /// from the two pixel-snapped edges so `start + span == end` on every frame.
  static func snapAnchoredSpan(
    anchoredEnd: CGFloat,
    rawSpan: CGFloat,
    scale: CGFloat
  ) -> (start: CGFloat, end: CGFloat, span: CGFloat) {
    let clampedSpan = max(0, rawSpan)
    let start = snapEdge(anchoredEnd - clampedSpan, scale: scale)
    let end = snapEdge(anchoredEnd, scale: scale)
    return (start: start, end: end, span: max(0, end - start))
  }

  /// Snaps all four edges (`left`, `top`, `right`, `bottom`) to the pixel grid
  /// for `scale` and derives `width = right - left` and `height = bottom - top`.
  static func snapEdges(
    left rawLeft: CGFloat,
    top rawTop: CGFloat,
    right rawRight: CGFloat,
    bottom rawBottom: CGFloat,
    scale: CGFloat
  ) -> CGRect {
    guard scale > 0 else {
      return CGRect(
        x: rawLeft,
        y: rawTop,
        width: max(0, rawRight - rawLeft),
        height: max(0, rawBottom - rawTop)
      )
    }
    let left = snapEdge(rawLeft, scale: scale)
    let top = snapEdge(rawTop, scale: scale)
    let right = snapEdge(rawRight, scale: scale)
    let bottom = snapEdge(rawBottom, scale: scale)
    return CGRect(
      x: left,
      y: top,
      width: max(0, right - left),
      height: max(0, bottom - top)
    )
  }

  /// Snaps all four edges (`minX`, `minY`, `maxX`, `maxY`) of `rect` to the
  /// pixel grid for `scale` and derives `width = maxX - minX` and
  /// `height = maxY - minY`.
  static func snapRectEdges(_ rect: CGRect, scale: CGFloat) -> CGRect {
    snapEdges(
      left: rect.minX,
      top: rect.minY,
      right: rect.minX + max(0, rect.width),
      bottom: rect.minY + max(0, rect.height),
      scale: scale
    )
  }

  var isCollapsingExit: Bool {
    params.exitMode == .collapse && !params.reducedMotion
  }

  var isBottomOrder: Bool {
    params.order == .bottom
  }

  var maxListHeight: CGFloat {
    params.maxRows * params.rowHeight
  }

  var highlightCornerRadius: CGFloat {
    max(0, min(params.rowHeight / 2, params.cornerRadius - params.padding))
  }

  var isAnimating: Bool {
    !flights.isEmpty
      || pendingCommitAt != nil
      || contentInScheduledAt != nil
      || !a.isStill()
      || !g.isStill()
      || !c.isStill()
      || !h.isStill()
      || !hx.isStill()
      || !hy.isStill()
      || !hw.isStill()
      || !hh.isStill()
      || !ha.isStill()
      || !overscroll.isStill()
      || (!isOpen && !rows.isEmpty)
      || rows.contains {
        !$0.p.isStill()
          || !$0.slot.isStill()
          || !$0.dx.isStill()
          || !$0.dy.isStill()
          || !$0.w.isStill()
          || !$0.h.isStill()
          || !$0.isEntering
      }
  }

  /// Under Reduce Motion nothing moves (heights, slots and the highlight
  /// snap elsewhere); what remains are cross-fades, never slower than the
  /// spring they stand in for.
  private func springConfig(_ duration: Double, _ bounce: Double) -> (duration: Double, bounce: Double) {
    params.reducedMotion ? (min(duration, params.reduceFade), 0) : (duration, bounce)
  }

  private func slotFactor(for row: RowState) -> CGFloat {
    if isCollapsingExit {
      return Self.clamp(row.slot.x, 0, 1)
    }
    return row.isEntering ? 1 : 0
  }

  private struct StackLayout {
    struct Entry {
      var ox: CGFloat
      var oy: CGFloat
      var tw: CGFloat
      var th: CGFloat
      var u: CGFloat
      var uEnd: CGFloat
      var size: CGFloat
      var k: CGFloat
      var span: CGFloat
    }
    var entries: [String: Entry]
    var length: CGFloat
    var finalLength: CGFloat
  }

  private func layoutRows(listWidth: CGFloat) -> StackLayout {
    var entries: [String: Entry] = [:]
    typealias Entry = StackLayout.Entry
    var u: CGFloat = 0
    var finalLength: CGFloat = 0
    for row in rows {
      let size = params.rowHeight
      let tw = listWidth
      let th = size
      if row.isEntering { finalLength += size }
      if row.frozen != nil {
        entries[row.id] = Entry(ox: 0, oy: 0, tw: tw, th: th, u: u, uEnd: u, size: size, k: 0, span: 0)
        continue
      }
      let k = slotFactor(for: row)
      let span = size * k
      let nextU = u + span
      let oy = isBottomOrder ? -nextU : u
      entries[row.id] = Entry(ox: 0, oy: oy, tw: tw, th: th, u: u, uEnd: nextU, size: size, k: k, span: span)
      u = nextU
    }
    return StackLayout(entries: entries, length: u, finalLength: finalLength)
  }

  private struct RowBox {
    var rect: CGRect
    var left: CGFloat
    var top: CGFloat
    var right: CGFloat
    var bottom: CGFloat
    var fullSize: CGSize
  }

  /// Computes each row's slot rect in list-local coordinates (where `0..<listWidth` and `0..<listHeight` is the list window).
  private func rowRects(listWidth: CGFloat, listHeight: CGFloat) -> (layout: StackLayout, rects: [String: RowBox], anchorY: CGFloat, scrollY: CGFloat) {
    let lay = layoutRows(listWidth: listWidth)
    let anchorY: CGFloat = isBottomOrder ? listHeight : 0
    let drawnOffset = scrollOffset + overscroll.x
    let sy: CGFloat = isBottomOrder ? drawnOffset : -drawnOffset
    var rects: [String: RowBox] = [:]
    for row in rows {
      guard let entry = lay.entries[row.id] else { continue }
      if let frozen = row.frozen {
        let left = frozen.offsetFromAnchor.x
        let top = anchorY + frozen.offsetFromAnchor.y + sy
        let right = left + max(0, frozen.rect.width)
        let bottom = top + max(0, frozen.rect.height)
        let rect = CGRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top))
        rects[row.id] = RowBox(rect: rect, left: left, top: top, right: right, bottom: bottom, fullSize: frozen.fullSize)
      } else {
        let left = entry.ox + row.dx.x
        let right = left + max(0, row.w.x)
        let top: CGFloat
        let bottom: CGFloat
        if isBottomOrder {
          top = anchorY - entry.uEnd + row.dy.x + sy
          bottom = anchorY - entry.u + row.dy.x + sy
        } else {
          top = anchorY + entry.u + row.dy.x + sy
          bottom = anchorY + entry.uEnd + row.dy.x + sy
        }
        let rect = CGRect(
          x: left,
          y: top,
          width: max(0, right - left),
          height: max(0, bottom - top)
        )
        rects[row.id] = RowBox(
          rect: rect,
          left: left,
          top: top,
          right: right,
          bottom: bottom,
          fullSize: CGSize(width: row.w.x, height: row.h.x)
        )
      }
    }
    return (lay, rects, anchorY, sy)
  }

  private func currentHighlightRect(in rects: [String: RowBox]) -> CGRect? {
    guard let id = highlightedID, let target = rects[id]?.rect else { return nil }
    return CGRect(
      x: target.minX + hx.x,
      y: target.minY + hy.x,
      width: max(0, target.width + hw.x),
      height: max(0, target.height + hh.x)
    )
  }

  private mutating func syncHeight(listWidth: CGFloat, instant: Bool) {
    let lay = layoutRows(listWidth: listWidth)
    let targetLen = min(maxListHeight, isCollapsingExit ? lay.length : lay.finalLength)
    if instant || params.reducedMotion || isCollapsingExit {
      h.snap(targetLen)
    } else if abs(h.t - targetLen) > 0.01 {
      let cfg = springConfig(params.resizeDuration, params.resizeBounce)
      h.to(targetLen, duration: cfg.duration, bounce: cfg.bounce)
    }
    scrollOffset = Self.clamp(scrollOffset, 0, max(0, lay.length - maxListHeight))
  }

  private mutating func aimHighlight(
    _ id: String?,
    from oldRect: CGRect?,
    in rects: [String: RowBox],
    instant: Bool
  ) {
    highlightedID = id
    guard let id else {
      let cfg = springConfig(params.rowOutDuration, params.rowOutBounce)
      ha.to(0, duration: cfg.duration, bounce: cfg.bounce)
      return
    }
    let nextRect = rects[id]?.rect
    let snapNow = instant || params.reducedMotion || ha.x < 0.02 || oldRect == nil || nextRect == nil
    if snapNow {
      hx.snap(0)
      hy.snap(0)
      hw.snap(0)
      hh.snap(0)
    } else if let oldRect, let nextRect {
      let cfg = springConfig(params.highlightDuration, params.highlightBounce)
      hx.x = oldRect.minX - nextRect.minX
      hx.t = hx.x
      hx.to(0, duration: cfg.duration, bounce: cfg.bounce)
      hy.x = oldRect.minY - nextRect.minY
      hy.t = hy.x
      hy.to(0, duration: cfg.duration, bounce: cfg.bounce)
      hw.x = oldRect.width - nextRect.width
      hw.t = hw.x
      hw.to(0, duration: cfg.duration, bounce: cfg.bounce)
      hh.x = oldRect.height - nextRect.height
      hh.t = hh.x
      hh.to(0, duration: cfg.duration, bounce: cfg.bounce)
    }
    let inCfg = springConfig(params.rowInDuration, params.rowInBounce)
    ha.to(1, duration: inCfg.duration, bounce: inCfg.bounce)
  }

  /// Opens or updates the autocomplete popover with `items`.
  mutating func sync(
    isOpen: Bool,
    mode: AutocompleteTrigger.Mode?,
    query: String,
    key: String?,
    items: [AutocompleteItem],
    selectedRowID: String?,
    userMoved: Bool,
    composerWidth: CGFloat
  ) {
    let listWidth = max(0, composerWidth - 2 * params.padding)
    guard isOpen, let mode, !items.isEmpty else {
      close()
      return
    }

    let wasClosed = !self.isOpen && a.x < 0.05
    if wasClosed {
      rows = []
      scrollOffset = 0
      scrollExcess = 0
      overscroll.snap(0)
      lastCommitTime = -10
      pendingItems = nil
      pendingCommitAt = nil
    }

    let openedNow = !self.isOpen
    self.isOpen = true
    self.mode = mode
    self.query = query
    self.key = key

    if openedNow {
      let openCfg = springConfig(params.openDuration, params.openBounce)
      a.to(1, duration: openCfg.duration, bounce: openCfg.bounce)
      g.to(1, duration: openCfg.duration, bounce: openCfg.bounce)
      if params.contentDelay > 0 && !params.reducedMotion && wasClosed {
        contentInScheduledAt = time + params.contentDelay
      } else {
        contentInScheduledAt = nil
        let cCfg = springConfig(params.contentInDuration, params.contentInBounce)
        c.to(1, duration: cCfg.duration, bounce: cCfg.bounce)
      }
      commit(items: items, highlightedID: selectedRowID, userMoved: userMoved, listWidth: listWidth, fresh: wasClosed)
      return
    }

    // If only selection moved (arrow keys / hover), aim the highlight immediately.
    let currentInIDs = rows.filter(\.isEntering).map(\.id)
    let nextIDs = items.map(\.id)
    if currentInIDs == nextIDs {
      if selectedRowID != highlightedID {
        let before = rowRects(listWidth: listWidth, listHeight: h.x)
        let oldHi = currentHighlightRect(in: before.rects)
        self.userMoved = userMoved
        aimHighlight(selectedRowID, from: oldHi, in: before.rects, instant: params.keysInstant)
        reveal(selectedRowID, listWidth: listWidth)
      }
      return
    }

    // Coalesce rapid filter updates to `coalesce` (0.1 s).
    let sinceLastCommit = time - lastCommitTime
    if params.reducedMotion || params.coalesce <= 0 || sinceLastCommit >= params.coalesce {
      pendingItems = nil
      pendingCommitAt = nil
      commit(items: items, highlightedID: selectedRowID, userMoved: userMoved, listWidth: listWidth, fresh: false)
    } else {
      pendingItems = PendingCommit(items: items, highlightedID: selectedRowID, userMoved: userMoved)
      if pendingCommitAt == nil {
        pendingCommitAt = lastCommitTime + params.coalesce
      }
    }
  }

  mutating func commit(
    items: [AutocompleteItem],
    highlightedID: String?,
    userMoved: Bool,
    listWidth: CGFloat,
    fresh: Bool
  ) {
    lastCommitTime = time
    let before = fresh ? nil : rowRects(listWidth: listWidth, listHeight: h.x)
    let oldHi = before.flatMap { currentHighlightRect(in: $0.rects) }

    let byID: [String: RowState] = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
    let wantedIDs = Set(items.map(\.id))
    var next: [RowState] = []

    let rowInCfg = springConfig(params.rowInDuration, params.rowInBounce)
    let reflowCfg = springConfig(params.reflowDuration, params.reflowBounce)
    let rowOutCfg = springConfig(params.rowOutDuration, params.rowOutBounce)

    for item in items {
      var r: RowState
      if var existing = byID[item.id] {
        existing.item = item
        existing.taken = false
        if !existing.isEntering {
          existing.isEntering = true
          if existing.frozen != nil {
            existing.frozen = nil
            existing.slot.snap(isCollapsingExit ? 0 : 1)
          }
        }
        r = existing
      } else {
        r = RowState(
          id: item.id,
          item: item,
          isEntering: true,
          p: AutocompleteSpring(fresh ? 1 : 0),
          slot: AutocompleteSpring(fresh || !isCollapsingExit ? 1 : 0),
          w: AutocompleteSpring(listWidth),
          h: AutocompleteSpring(params.rowHeight),
          fresh: true
        )
      }
      if fresh {
        r.p.snap(1)
        r.slot.snap(1)
      } else {
        r.p.to(1, duration: rowInCfg.duration, bounce: rowInCfg.bounce)
        if isCollapsingExit {
          r.slot.to(1, duration: reflowCfg.duration, bounce: reflowCfg.bounce)
        } else {
          r.slot.snap(1)
        }
      }
      next.append(r)
    }

    // Leaving rows keep their place in the order, after the row that preceded them.
    for (index, oldRow) in rows.enumerated() where !wantedIDs.contains(oldRow.id) {
      var r = oldRow
      if r.isEntering {
        r.isEntering = false
        r.p.to(0, duration: rowOutCfg.duration, bounce: rowOutCfg.bounce)
        if isCollapsingExit {
          r.slot.to(0, duration: reflowCfg.duration, bounce: reflowCfg.bounce)
        } else if let before, let b = before.rects[r.id] {
          r.frozen = FrozenRow(
            rect: b.rect,
            fullSize: b.fullSize,
            offsetFromAnchor: CGPoint(
              x: b.rect.minX,
              y: b.rect.minY - before.anchorY - before.scrollY
            )
          )
        }
      }
      if fresh { continue }
      let precedingKept = rows[..<index].reversed().first { prev in
        next.contains(where: { $0.id == prev.id })
      }
      if let precedingKept, let insertAfter = next.firstIndex(where: { $0.id == precedingKept.id }) {
        next.insert(r, at: insertAfter + 1)
      } else {
        next.insert(r, at: 0)
      }
    }

    rows = next
    let lay = layoutRows(listWidth: listWidth)
    for i in rows.indices {
      guard let entry = lay.entries[rows[i].id] else { continue }
      if fresh || rows[i].fresh || params.reducedMotion {
        rows[i].w.snap(entry.tw)
        rows[i].h.snap(entry.th)
        rows[i].fresh = false
      } else {
        if abs(rows[i].w.t - entry.tw) > 0.01 {
          rows[i].w.to(entry.tw, duration: reflowCfg.duration, bounce: reflowCfg.bounce)
        }
        if abs(rows[i].h.t - entry.th) > 0.01 {
          rows[i].h.to(entry.th, duration: reflowCfg.duration, bounce: reflowCfg.bounce)
        }
      }
    }

    syncHeight(listWidth: listWidth, instant: fresh)

    // FLIP: rows that changed slot position start where they were drawn and glide home.
    if let before {
      let now = rowRects(listWidth: listWidth, listHeight: h.x)
      for i in rows.indices where rows[i].frozen == nil {
        let id = rows[i].id
        guard let b = before.rects[id]?.rect, let n = now.rects[id]?.rect else { continue }
        let ddx = b.minX - n.minX
        let ddy = b.minY - n.minY
        if params.reducedMotion {
          rows[i].dx.snap(0)
          rows[i].dy.snap(0)
        } else {
          if abs(ddx) > 0.01 {
            rows[i].dx.x += ddx
            rows[i].dx.t = rows[i].dx.x
            rows[i].dx.to(0, duration: reflowCfg.duration, bounce: reflowCfg.bounce)
          }
          if abs(ddy) > 0.01 {
            rows[i].dy.x += ddy
            rows[i].dy.t = rows[i].dy.x
            rows[i].dy.to(0, duration: reflowCfg.duration, bounce: reflowCfg.bounce)
          }
        }
      }
    }

    let nowRects = rowRects(listWidth: listWidth, listHeight: h.x).rects
    self.userMoved = userMoved
    let targetHi = highlightedID ?? rows.first(where: { $0.isEntering && $0.item.isSelectable })?.id
    if fresh {
      aimHighlight(targetHi, from: nil, in: nowRects, instant: true)
    } else if targetHi != self.highlightedID || ha.t < 1 {
      aimHighlight(targetHi, from: oldHi, in: nowRects, instant: false)
    }
  }

  mutating func close() {
    guard isOpen else { return }
    isOpen = false
    pendingItems = nil
    pendingCommitAt = nil
    contentInScheduledAt = nil
    let closeCfg = springConfig(params.closeDuration, params.closeBounce)
    let outCfg = springConfig(params.contentOutDuration, params.contentOutBounce)
    a.to(0, duration: closeCfg.duration, bounce: closeCfg.bounce)
    g.to(0, duration: closeCfg.duration, bounce: closeCfg.bounce)
    c.to(0, duration: outCfg.duration, bounce: outCfg.bounce)
  }

  mutating func reveal(_ id: String?, listWidth: CGFloat) {
    guard let id, let entry = layoutRows(listWidth: listWidth).entries[id] else { return }
    let view = maxListHeight
    if entry.u < scrollOffset {
      scrollOffset = entry.u
    } else if entry.u + entry.size > scrollOffset + view {
      scrollOffset = entry.u + entry.size - view
    }
  }

  mutating func scroll(by deltaY: CGFloat, listWidth: CGFloat) {
    let lay = layoutRows(listWidth: listWidth)
    let maxScroll = max(0, lay.length - maxListHeight)
    let delta = isBottomOrder ? deltaY : -deltaY
    let wanted = scrollOffset + scrollExcess + delta
    scrollOffset = Self.clamp(wanted, 0, maxScroll)
    // Past an end it gives like a scroll view's; a list that fits, and
    // Reduce Motion, just stop there.
    guard maxScroll > 0, !params.reducedMotion else { return }
    scrollExcess = wanted - scrollOffset
    overscroll.snap(MotionRubberBand(dimension: maxListHeight).stretch(scrollExcess))
  }

  /// The finger let go: a list held past its end springs home.
  mutating func endScroll() {
    scrollExcess = 0
    if overscroll.x != 0 { overscroll.to(0, duration: params.releaseDuration, bounce: 0) }
  }

  /// Launches a solid opaque chip flight from the chosen row's highlight rect
  /// (in composer-local coordinates) to `targetRect` (in composer-local coordinates).
  mutating func launchFlight(
    rowID: String,
    chip: ComposerAutocompleteChip,
    composerWidth: CGFloat,
    composerHeight: CGFloat = 52,
    displayScale: CGFloat = 3,
    targetRect: CGRect
  ) {
    let f = frame(composerWidth: composerWidth, composerHeight: composerHeight, displayScale: displayScale)
    let listOrigin = CGPoint(x: f.padding, y: -f.listHeight)
    let fromLocal: CGRect
    if let hi = f.highlight, highlightedID == rowID, hi.alpha > 0.5 {
      fromLocal = hi.rect.offsetBy(dx: listOrigin.x, dy: listOrigin.y)
    } else if let drawn = f.rows.first(where: { $0.id == rowID }) {
      fromLocal = drawn.rect.offsetBy(dx: listOrigin.x, dy: listOrigin.y)
    } else {
      fromLocal = CGRect(x: f.padding, y: -params.rowHeight, width: max(60, f.listWidth), height: params.rowHeight)
    }

    if let idx = rows.firstIndex(where: { $0.id == rowID }) {
      rows[idx].taken = true
    }
    ha.snap(0)

    if params.reducedMotion {
      landedChipIDs.insert(chip.id)
      close()
      return
    }

    var flight = ChipFlight(
      id: UUID(),
      chipID: chip.id,
      item: chip.item,
      fromRadius: highlightCornerRadius,
      targetRect: targetRect,
      x: AutocompleteSpring(fromLocal.minX),
      y: AutocompleteSpring(fromLocal.minY),
      w: AutocompleteSpring(fromLocal.width),
      h: AutocompleteSpring(fromLocal.height)
    )
    retargetFlight(&flight, to: targetRect)
    flights.append(flight)
    close()
  }

  /// Updates the destination rect of an in-flight chip as the text view lays it out.
  mutating func updateFlightTarget(chipID: UUID, targetRect: CGRect) {
    for i in flights.indices where flights[i].chipID == chipID {
      retargetFlight(&flights[i], to: targetRect)
    }
  }

  private func retargetFlight(_ flight: inout ChipFlight, to targetRect: CGRect) {
    let duration = params.flightDuration
    let bounce = params.flightBounce
    flight.targetRect = targetRect
    flight.x.to(targetRect.minX, duration: duration, bounce: bounce)
    flight.y.to(targetRect.minY, duration: duration, bounce: bounce, lead: params.flightArc)
    flight.w.to(targetRect.width, duration: duration, bounce: bounce, lead: params.widthLead)
    flight.h.to(targetRect.height, duration: duration, bounce: bounce)
  }

  /// Advances all springs by `dt` seconds.
  mutating func step(dt: CGFloat, composerWidth: CGFloat) {
    let clampedDt = min(max(dt, 1.0 / 240.0), 1.0 / 20.0)
    time += Double(clampedDt)
    let listWidth = max(0, composerWidth - 2 * params.padding)

    if let contentAt = contentInScheduledAt, time >= contentAt {
      contentInScheduledAt = nil
      if isOpen {
        let cCfg = springConfig(params.contentInDuration, params.contentInBounce)
        c.to(1, duration: cCfg.duration, bounce: cCfg.bounce)
      }
    }

    if let commitAt = pendingCommitAt, time >= commitAt {
      pendingCommitAt = nil
      if let pending = pendingItems, isOpen {
        pendingItems = nil
        commit(items: pending.items, highlightedID: pending.highlightedID, userMoved: pending.userMoved, listWidth: listWidth, fresh: false)
      }
    }

    a.step(dt: clampedDt)
    g.step(dt: clampedDt)
    c.step(dt: clampedDt)
    h.step(dt: clampedDt)
    hx.step(dt: clampedDt)
    hy.step(dt: clampedDt)
    hw.step(dt: clampedDt)
    hh.step(dt: clampedDt)
    ha.step(dt: clampedDt)
    overscroll.step(dt: clampedDt)

    for i in rows.indices {
      rows[i].p.step(dt: clampedDt)
      rows[i].slot.step(dt: clampedDt)
      rows[i].dx.step(dt: clampedDt)
      rows[i].dy.step(dt: clampedDt)
      rows[i].w.step(dt: clampedDt)
      rows[i].h.step(dt: clampedDt)
    }

    let collapsingExit = isCollapsingExit
    rows.removeAll { r in
      !r.isEntering
        && r.p.x < 0.003
        && r.p.isStill()
        && (r.frozen != nil || !collapsingExit || (r.slot.x < 0.003 && r.slot.isStill()))
    }

    if !rows.isEmpty {
      syncHeight(listWidth: listWidth, instant: false)
    }

    if !isOpen && a.x < 0.002 && a.isStill() && g.isStill() && c.x < 0.01 {
      rows = []
      h.snap(0)
      ha.snap(0)
    }

    // Step chip flights.
    var remainingFlights: [ChipFlight] = []
    for var fl in flights {
      fl.x.step(dt: clampedDt)
      fl.y.step(dt: clampedDt)
      fl.w.step(dt: clampedDt)
      fl.h.step(dt: clampedDt)
      let tx = fl.targetRect.minX
      let ty = fl.targetRect.minY
      let tw = fl.targetRect.width
      let th = fl.targetRect.height
      let left = hypot(fl.x.x - tx, fl.y.x - ty) + abs(fl.w.x - tw) + abs(fl.h.x - th)
      let d0 = fl.initialDistance ?? max(1, left)
      fl.initialDistance = d0
      fl.progress = Self.clamp(1 - left / d0, fl.progress, 1)
      if fl.x.isStill(eps: 0.3) && fl.y.isStill(eps: 0.3) && fl.w.isStill(eps: 0.3) && fl.h.isStill(eps: 0.3) {
        landedChipIDs.insert(fl.chipID)
      } else {
        remainingFlights.append(fl)
      }
    }
    flights = remainingFlights
  }

  /// Produces the current rendered frame in points, snapping both edges of
  /// every anchored span and row rect to `displayScale` and deriving sizes
  /// from `bottom - top` / `right - left` so stationary edges never flicker.
  func frame(
    composerWidth: CGFloat,
    composerHeight: CGFloat = 52,
    displayScale: CGFloat = 3
  ) -> Frame {
    let gridScale = displayScale > 0 ? displayScale : 1
    let R = params.reducedMotion
    let rawPad = params.padding
    let pad = Self.snapEdge(rawPad, scale: gridScale)
    let listLeft = Self.snapEdge(rawPad, scale: gridScale)
    let listRight = Self.snapEdge(composerWidth - rawPad, scale: gridScale)
    let listWidth = max(0, listRight - listLeft)

    let rawL = max(0, h.x)
    let L = Self.snapAnchoredSpan(anchoredEnd: 0, rawSpan: rawL, scale: gridScale).span
    let rawRestingLift = rawL > 0 ? rawL + rawPad : 0
    let restingLift = Self.snapAnchoredSpan(anchoredEnd: 0, rawSpan: rawRestingLift, scale: gridScale).span
    let gProgress = R ? (isOpen || !rows.isEmpty ? 1 : 0) : Self.clamp(g.x, 0, 1.1)
    let rawGlassLift = max(0, rawRestingLift * gProgress)
    let clampedComposerHeight = max(0, composerHeight)
    let glassRect = Self.snapEdges(
      left: 0,
      top: -rawGlassLift,
      right: max(0, composerWidth),
      bottom: clampedComposerHeight,
      scale: gridScale
    )
    let glassLift = max(0, Self.snapEdge(0, scale: gridScale) - glassRect.minY)

    let cIn = Self.clamp(c.x, 0, 1)
    let entering = c.t > 0.5
    let contentAlpha = R ? cIn : Self.smooth(0, 1, cIn)
    let contentBlur = R ? 0 : (1 - cIn) * (entering ? params.blur : params.blur * 0.75)
    let contentScale = R ? 1 : params.scale + (1 - params.scale) * cIn

    let geo = rowRects(listWidth: listWidth, listHeight: L)
    let hiRadius = highlightCornerRadius
    var drawnRows: [DrawnRow] = []
    for r in rows {
      guard let pair = geo.rects[r.id] else { continue }
      let snappedRect = Self.snapEdges(
        left: pair.left,
        top: pair.top,
        right: pair.right,
        bottom: pair.bottom,
        scale: gridScale
      )
      guard snappedRect.width > 0, snappedRect.height > 0 else { continue }
      let pr = Self.clamp(r.p.x, 0, 1)
      let alpha: CGFloat = r.taken ? 0 : (R ? pr : Self.smooth(0, 1, pr))
      let blur: CGFloat = R || !r.isEntering ? 0 : (1 - pr) * params.rowBlur
      let rowScale: CGFloat = R ? 1 : params.rowScale + (1 - params.rowScale) * pr
      let snappedFullSize = CGSize(
        width: max(0, Self.snapEdge(pair.fullSize.width, scale: gridScale)),
        height: max(0, Self.snapEdge(pair.fullSize.height, scale: gridScale))
      )
      drawnRows.append(DrawnRow(
        id: r.id,
        item: r.item,
        rect: snappedRect,
        fullSize: snappedFullSize,
        isLeaving: !r.isEntering,
        alpha: alpha,
        blur: blur,
        scale: rowScale,
        isHighlighted: r.id == highlightedID,
        cornerRadius: hiRadius
      ))
    }

    let drawnHighlight: DrawnHighlight?
    if let hiRect = currentHighlightRect(in: geo.rects), ha.x > 0.002 {
      drawnHighlight = DrawnHighlight(
        rect: Self.snapRectEdges(hiRect, scale: gridScale),
        alpha: Self.clamp(ha.x, 0, 1),
        cornerRadius: hiRadius
      )
    } else {
      drawnHighlight = nil
    }

    // Edge-fade mask: 24 pt fade at top/bottom only when content extends past
    // the visible top or bottom edge (`autocomplete.js` `edgeStops`).
    let visibleTop: CGFloat = max(0, L - max(0, glassLift - pad))
    let visibleBottom: CGFloat = L
    let shown = drawnRows.filter { $0.alpha > 0.01 && $0.rect.height > 0.5 }
    let minY = shown.map(\.rect.minY).min() ?? visibleTop
    let maxY = shown.map(\.rect.maxY).max() ?? visibleBottom
    let rawTopHidden = shown.isEmpty ? 0 : max(0, visibleTop - minY)
    let rawBottomHidden = shown.isEmpty ? 0 : max(0, maxY - visibleBottom)
    let topHidden = rawTopHidden > 0.5 ? rawTopHidden : 0
    let bottomHidden = rawBottomHidden > 0.5 ? rawBottomHidden : 0
    let F = max(1, params.edgeFade)
    let edgeFade = EdgeFadeMask(
      topHidden: topHidden,
      bottomHidden: bottomHidden,
      fadeLength: F,
      topEdgeAlpha: 1 - Self.clamp(topHidden / F, 0, 1),
      bottomEdgeAlpha: 1 - Self.clamp(bottomHidden / F, 0, 1)
    )

    let isShown = isOpen || glassLift > 0.5 || contentAlpha > 0.01 || !rows.isEmpty
    return Frame(
      isOpen: isOpen,
      isShown: isShown,
      glassRect: glassRect,
      glassLift: glassLift,
      restingLift: restingLift,
      listHeight: L,
      listWidth: listWidth,
      padding: pad,
      displayScale: gridScale,
      contentAlpha: contentAlpha,
      contentBlur: contentBlur,
      contentScale: contentScale,
      rows: drawnRows,
      highlight: drawnHighlight,
      edgeFade: edgeFade,
      flights: flights
    )
  }
}
