import Foundation

/// The transcript as the app drew it, frame by frame (`-lab-motion-trace`,
/// `TranscriptMotionTrace`, `MotionWatch`), and the jumps a reader would see in it.
nonisolated struct MotionFrame: Codable, Equatable, Sendable {
  struct Row: Codable, Equatable, Sendable {
    var id: String
    /// Top and height on the list's screen, and drawn opacity.
    var y: Double
    var h: Double
    var alpha: Double
    var kind: String
    /// The row's own layers were animating (an entrance, UIKit's update).
    var animated: Bool
    /// The message ID a user or pending row shows (never message text).
    var key: String?
    var bottom: Double { y + h }
  }

  /// Presentation-layer bounding box of non-row chrome (`header`, `composer`,
  /// `pills`, `drawer-card`) in the list window's coordinate space.
  struct Box: Codable, Equatable, Sendable {
    var id: String
    var kind: String
    var x: Double
    var y: Double
    var w: Double
    var h: Double
    var alpha: Double
  }

  struct Event: Codable, Equatable, Sendable {
    var name: String
    var inserted: [String] = []
    var removed: [String] = []
    var order: [String] = []
    var isInitial: Bool = false
    var targetID: String?

    init(
      name: String,
      inserted: [String] = [],
      removed: [String] = [],
      order: [String] = [],
      isInitial: Bool = false,
      targetID: String? = nil
    ) {
      self.name = name
      self.inserted = inserted
      self.removed = removed
      self.order = order
      self.isInitial = isInitial
      self.targetID = targetID
    }

    init?(raw: [String: Any]) {
      guard let name = raw["n"] as? String else { return nil }
      self.name = name
      inserted = raw["i"] as? [String] ?? []
      removed = raw["x"] as? [String] ?? []
      order = raw["order"] as? [String] ?? []
      isInitial = (raw["init"] as? Int) == 1
      targetID = raw["id"] as? String
    }

    func ids(_ key: String) -> [String] {
      switch key {
      case "i": inserted
      case "x": removed
      case "order": order
      default: []
      }
    }

    var dictionary: [String: Any] {
      var result: [String: Any] = ["n": name]
      if !inserted.isEmpty { result["i"] = inserted }
      if !removed.isEmpty { result["x"] = removed }
      if !order.isEmpty { result["order"] = order }
      if isInitial { result["init"] = 1 }
      if let targetID { result["id"] = targetID }
      return result
    }
  }

  var launch: String
  var index: Int
  /// The recorded frame's number in its launch: a gap is a lost post.
  var sequence: Int
  /// Display frames since the previous callback (more than one through a hitch).
  var elapsed: Int
  /// Scheduled display-link period for this frame (ms), e.g. 16.67 at 60 Hz or 8.33 at 120 Hz.
  var periodMs: Double = 1_000.0 / 60.0
  /// Wall clock, ms.
  var wall: Int
  var offset: Double
  var insetTop: Double
  var insetBottom: Double
  var contentHeight: Double
  var height: Double
  /// The card's leading edge on screen: far right while the drawer is open.
  var cardX: Double
  var width: Double
  var gesture: Bool
  var motions: [String]
  var phase: String
  var reduceMotion: Bool
  var browsing: Bool = false
  var trailingSpace: Double = 0
  var timeScale: Double = 1.0
  var session: String
  var rows: [Row]
  /// Each growing row's soft bottom edge (pt), keyed by row ID.
  var growthFades: [String: Double] = [:]
  /// The composer's drawn top on the list's screen, the bottom chrome's one
  /// source of truth: rows riding it in the same frame aren't a jump.
  var composerTop: Double?
  var boxes: [Box] = []
  var events: [Event]

  /// The part of the list the reader sees between the header and the composer.
  var visibleTop: Double { insetTop }
  var visibleBottom: Double { height - insetBottom }

  init(
    launch: String,
    index: Int,
    sequence: Int,
    elapsed: Int,
    periodMs: Double = 1_000.0 / 60.0,
    wall: Int,
    offset: Double,
    insetTop: Double,
    insetBottom: Double,
    contentHeight: Double,
    height: Double,
    cardX: Double,
    width: Double,
    gesture: Bool,
    motions: [String],
    phase: String,
    reduceMotion: Bool,
    browsing: Bool = false,
    trailingSpace: Double = 0,
    timeScale: Double = 1.0,
    session: String,
    rows: [Row],
    boxes: [Box] = [],
    events: [Event]
  ) {
    self.launch = launch
    self.index = index
    self.sequence = sequence
    self.elapsed = max(1, elapsed)
    self.periodMs = periodMs > 0 ? periodMs : (1_000.0 / 60.0)
    self.wall = wall
    self.offset = offset
    self.insetTop = insetTop
    self.insetBottom = insetBottom
    self.contentHeight = contentHeight
    self.height = height
    self.cardX = cardX
    self.width = width
    self.gesture = gesture
    self.motions = motions
    self.phase = phase
    self.reduceMotion = reduceMotion
    self.browsing = browsing
    self.trailingSpace = trailingSpace
    self.timeScale = timeScale
    self.session = session
    self.rows = rows
    self.boxes = boxes
    self.events = events
  }

  private enum CodingKeys: String, CodingKey {
    case launch, index, sequence, elapsed, periodMs, wall, offset, insetTop, insetBottom
    case contentHeight, height, cardX, width, gesture, motions, phase, reduceMotion
    case browsing, trailingSpace, timeScale, session, rows, growthFades, composerTop, boxes, events
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    launch = try container.decode(String.self, forKey: .launch)
    index = try container.decode(Int.self, forKey: .index)
    sequence = try container.decode(Int.self, forKey: .sequence)
    elapsed = max(1, try container.decode(Int.self, forKey: .elapsed))
    let decodedPeriod = try container.decodeIfPresent(Double.self, forKey: .periodMs) ?? (1_000.0 / 60.0)
    periodMs = decodedPeriod > 0 ? decodedPeriod : (1_000.0 / 60.0)
    wall = try container.decode(Int.self, forKey: .wall)
    offset = try container.decode(Double.self, forKey: .offset)
    insetTop = try container.decode(Double.self, forKey: .insetTop)
    insetBottom = try container.decode(Double.self, forKey: .insetBottom)
    contentHeight = try container.decode(Double.self, forKey: .contentHeight)
    height = try container.decode(Double.self, forKey: .height)
    cardX = try container.decode(Double.self, forKey: .cardX)
    width = try container.decode(Double.self, forKey: .width)
    gesture = try container.decode(Bool.self, forKey: .gesture)
    motions = try container.decode([String].self, forKey: .motions)
    phase = try container.decode(String.self, forKey: .phase)
    reduceMotion = try container.decode(Bool.self, forKey: .reduceMotion)
    browsing = try container.decodeIfPresent(Bool.self, forKey: .browsing) ?? false
    trailingSpace = try container.decodeIfPresent(Double.self, forKey: .trailingSpace) ?? 0
    let decodedScale = try container.decodeIfPresent(Double.self, forKey: .timeScale) ?? 1.0
    timeScale = decodedScale > 0 ? decodedScale : 1.0
    session = try container.decode(String.self, forKey: .session)
    rows = try container.decode([Row].self, forKey: .rows)
    growthFades = try container.decodeIfPresent([String: Double].self, forKey: .growthFades) ?? [:]
    composerTop = try container.decodeIfPresent(Double.self, forKey: .composerTop)
    boxes = try container.decodeIfPresent([Box].self, forKey: .boxes) ?? []
    events = try container.decodeIfPresent([Event].self, forKey: .events) ?? []
  }

  init?(_ raw: [String: Any]) {
    guard let index = raw["f"] as? Int else { return nil }
    func number(_ key: String) -> Double { (raw[key] as? NSNumber)?.doubleValue ?? 0 }
    launch = raw["L"] as? String ?? ""
    self.index = index
    sequence = raw["q"] as? Int ?? 0
    elapsed = max(1, raw["dn"] as? Int ?? 1)
    let rawPeriodMs = (raw["dp"] as? NSNumber)?.doubleValue ?? (1_000.0 / 60.0)
    periodMs = rawPeriodMs > 0 ? rawPeriodMs : (1_000.0 / 60.0)
    wall = raw["w"] as? Int ?? 0
    offset = number("o")
    insetTop = number("it")
    insetBottom = number("ib")
    contentHeight = number("ch")
    height = number("vh")
    cardX = number("vx")
    width = number("vw")
    gesture = (raw["g"] as? Int ?? 0) == 1
    motions = (raw["m"] as? String ?? "").split(separator: ",").map(String.init)
    phase = raw["p"] as? String ?? "live"
    reduceMotion = (raw["rm"] as? Int ?? 0) == 1
    browsing = (raw["b"] as? Int ?? 0) == 1
    trailingSpace = number("ts")
    let rawScale = (raw["sc"] as? NSNumber)?.doubleValue ?? 1.0
    timeScale = rawScale > 0 ? rawScale : 1.0
    session = raw["s"] as? String ?? ""
    rows = (raw["r"] as? [[Any]] ?? []).compactMap { values in
      guard values.count >= 6, let id = values[0] as? String else { return nil }
      func number(_ index: Int) -> Double { (values[index] as? NSNumber)?.doubleValue ?? 0 }
      return Row(
        id: id, y: number(1), h: number(2), alpha: number(3), kind: values[4] as? String ?? "",
        animated: number(5) == 1, key: values.count > 6 ? values[6] as? String : nil
      )
    }
    growthFades = (raw["gm"] as? [String: Any] ?? [:]).compactMapValues { ($0 as? NSNumber)?.doubleValue }
    composerTop = (raw["ct"] as? NSNumber)?.doubleValue
    boxes = (raw["bx"] as? [[Any]] ?? []).compactMap { values in
      guard values.count >= 7, let id = values[0] as? String, let kind = values[1] as? String else { return nil }
      func number(_ index: Int) -> Double { (values[index] as? NSNumber)?.doubleValue ?? 0 }
      return Box(id: id, kind: kind, x: number(2), y: number(3), w: number(4), h: number(5), alpha: number(6))
    }
    events = (raw["e"] as? [[String: Any]] ?? []).compactMap(Event.init(raw:))
  }

  func row(_ id: String) -> Row? { rows.first { $0.id == id } }

  /// Compact wire representation matching `-lab-motion-trace`.
  var dictionary: [String: Any] {
    var raw: [String: Any] = [
      "L": launch,
      "f": index,
      "q": sequence,
      "dn": elapsed,
      "w": wall,
      "o": offset,
      "it": insetTop,
      "ib": insetBottom,
      "ch": contentHeight,
      "vh": height,
      "vx": cardX,
      "vw": width,
      "g": gesture ? 1 : 0,
      "m": motions.joined(separator: ","),
      "p": phase,
      "rm": reduceMotion ? 1 : 0,
      "b": browsing ? 1 : 0,
      "ts": trailingSpace,
      "s": session,
      "r": rows.map { row -> [Any] in
        var values: [Any] = [row.id, row.y, row.h, row.alpha, row.kind, row.animated ? 1 : 0]
        if let key = row.key { values.append(key) }
        return values
      },
    ]
    if abs(timeScale - 1.0) > 1e-4 { raw["sc"] = timeScale }
    if abs(periodMs - 1_000.0 / 60.0) > 0.05 { raw["dp"] = (periodMs * 100).rounded() / 100 }
    if !growthFades.isEmpty { raw["gm"] = growthFades }
    if let composerTop { raw["ct"] = composerTop }
    if !boxes.isEmpty {
      raw["bx"] = boxes.map { [$0.id, $0.kind, $0.x, $0.y, $0.w, $0.h, $0.alpha] as [Any] }
    }
    if !events.isEmpty { raw["e"] = events.map(\.dictionary) }
    return raw
  }
}

nonisolated struct MotionFinding: Codable, Equatable, Sendable, CustomStringConvertible {
  enum Kind: String, Codable, Equatable, Sendable {
    /// A new row drawn at once, at full opacity and height, mid-screen.
    case popIn = "pop-in"
    /// A row gone in one frame with nothing in its place.
    case popOut = "pop-out"
    /// Rows moving more than a point in one frame with nothing animating.
    case snap
    /// The view's offset moved the rows with nothing animating.
    case offsetJump = "offset-jump"
    /// A row's height changing at once with nothing animating it.
    case heightSnap = "height-snap"
    /// A growing row's soft edge widening faster than the row grows (what
    /// was drawn dims) or vanishing while still wide (it brightens at once).
    case maskJump = "mask-jump"
    /// A row's speed changing by much in one frame during a motion.
    case jerk
    /// Three or more display frames dropped while something moved.
    case hitch
    /// One row, or one message, drawn twice.
    case duplicate
    /// Rows drawn out of the transcript's order, or over one another.
    case order
    case overlap
    /// A row on screen that drew nothing (`inkFraction`).
    case blank
    /// Frames the trace recorded never reached the lab.
    case incomplete
    /// A row's height or an image tile moving one way and then back during a
    /// motion: an overshoot or a wobble.
    case reversal
    /// A flight landing off the thumbnail it hands over to (`PhotoFlightAudit`).
    case landingMiss = "landing-miss"
    /// A dragged row more than a point from the finger after a frame (`DrawerDragAudit`).
    case followLag = "follow-lag"
    /// A dragged row cut off by a clipping ancestor.
    case liftedClipped = "lifted-clipped"
    /// Chrome (a header or footer) drawn over a dragged row.
    case underlap

    /// Jerks and hitches are reported; the rest fail the audit.
    var isError: Bool { self != .jerk && self != .hitch }
  }

  var kind: Kind
  var frame: Int
  /// ms since the scenario's first frame.
  var time: Int
  var rows: [String]
  var detail: String
  var magnitudePt: Double? = nil
  var runningMotions: [String] = []

  var description: String {
    String(format: "f%-6d %+6d ms  %-11@ %@  %@", frame, time, kind.rawValue as NSString,
           rows.joined(separator: ", ") as NSString, detail as NSString)
  }
}

nonisolated enum MotionAuditDetector {
  /// How far a row may move in one frame with nothing animating it.
  static let snapThreshold = 1.0
  /// How much a moving row's per-frame step may change in one 60 Hz frame at 1×.
  static let jerkThreshold = 10.0
  /// More than any of the list's follower or growth motions moves content in one 60 Hz frame at 1×.
  static let leapThreshold = 24.0
  /// Upper bound on a single 60 Hz frame step during UIKit's keyboard spring (`stiffness: 555`).
  static let keyboardLeapThreshold = 60.0
  /// How far past `keyboardLeapThreshold` a row riding the composer's drawn
  /// top may step under the keyboard: its first frame measures 64–73 pt.
  static let keyboardRideAllowance = 1.5
  /// Minimum single-frame step under `"keyboard"` that counts as a pop if the row stops dead next frame.
  static let keyboardStopDeadThreshold = 12.0
  /// How far a soft edge may widen beyond the row's growth in one frame.
  static let maskJumpThreshold = 1.0

  /// Incremental frame-by-frame detector used by both `MotionAuditDetector.findings(in:)`
  /// and live in-app `MotionWatch`.
  struct Scanner: Sendable {
    struct RowMove: Sendable {
      var index: Int
      var wall: Int
      var step: Double
    }

    struct ComposerMove: Sendable {
      var index: Int
      var wall: Int
      var step: Double
      var rate: Double
    }

    var firstWall: Int?
    var previous: MotionFrame?
    /// Rows present when the screen first drew this session: they appear in place.
    var shownAtOpen: Set<String> = []
    var openSettled = false
    var insertedAt: [String: (frame: Int, wall: Int)] = [:]
    var removedAt: [String: (frame: Int, wall: Int)] = [:]
    var lastRowMoves: [String: RowMove] = [:]
    /// Steps moved from rest under `"keyboard"`, to catch 1-frame pops that stop dead.
    var lastKeyboardMoves: [String: RowMove] = [:]
    /// The composer's drawn top's last step as drawn, and per display frame.
    var lastComposerMove: ComposerMove?
    /// Rows that rode the composer's last step.
    var composerRiders: [String] = []
    var lastGestureWall: Int?
    var order: [String] = []

    mutating func reset() {
      firstWall = nil
      previous = nil
      shownAtOpen = []
      openSettled = false
      insertedAt = [:]
      removedAt = [:]
      lastRowMoves = [:]
      lastKeyboardMoves = [:]
      lastComposerMove = nil
      composerRiders = []
      lastGestureWall = nil
      order = []
    }

    mutating func step(_ frame: MotionFrame, finalHeights: [String: Double]? = nil) -> [MotionFinding] {
      let origin = firstWall ?? frame.wall
      if firstWall == nil { firstWall = frame.wall }
      let effectiveScale = max(0.1, min(1.0, frame.timeScale))
      let windowMs = Int((1_500.0 / effectiveScale).rounded())
      let gestureGraceMs = Int((100.0 / effectiveScale).rounded())
      var findings: [MotionFinding] = []
      func add(_ kind: MotionFinding.Kind, _ rows: [String], _ detail: String, magnitudePt: Double? = nil) {
        findings.append(
          MotionFinding(
            kind: kind,
            frame: frame.index,
            time: frame.wall - origin,
            rows: rows,
            detail: detail,
            magnitudePt: magnitudePt.map { ($0 * 10).rounded() / 10 },
            runningMotions: frame.motions
          )
        )
      }

      if let earlier = previous, earlier.launch == frame.launch, frame.sequence > earlier.sequence + 1 {
        add(.incomplete, [], "\(frame.sequence - earlier.sequence - 1) recorded frames missing before this one")
      }
      defer { previous = frame }

      for event in frame.events where event.name == "apply" {
        for id in event.ids("i") { insertedAt[id] = (frame.index, frame.wall) }
        for id in event.ids("x") { removedAt[id] = (frame.index, frame.wall) }
        if !event.ids("order").isEmpty { order = event.ids("order") }
        if event.isInitial { event.ids("i").forEach { shownAtOpen.insert($0) } }
      }
      // A row the list fades out where it was leaves with a transition.
      for event in frame.events where event.name == "exit" {
        if let id = event.targetID { removedAt[id] = nil }
      }
      if !insertedAt.isEmpty {
        insertedAt = insertedAt.filter { frame.wall - $0.value.wall < windowMs }
      }
      if !removedAt.isEmpty {
        removedAt = removedAt.filter { frame.wall - $0.value.wall < windowMs }
      }
      // A new launch or another session starts over: what it first draws
      // appears in place. A draft becoming its session is the same transcript.
      if let last = previous, last.launch != frame.launch || (last.session != frame.session && !last.session.isEmpty) {
        previous = nil
        shownAtOpen = []
        openSettled = false
        insertedAt = [:]
        removedAt = [:]
        lastRowMoves = [:]
        lastKeyboardMoves = [:]
        lastComposerMove = nil
        composerRiders = []
        lastGestureWall = nil
        order = []
      }
      if frame.phase == "opening" || frame.events.contains(where: { $0.name == "first-frame" || $0.name == "attach" }) {
        openSettled = false
      }
      // The first frame that draws rows on screen is what the reader first sees.
      if !openSettled, frame.phase != "opening", frame.rows.contains(where: { $0.bottom > frame.visibleTop && $0.y < frame.visibleBottom }) {
        shownAtOpen.formUnion(frame.rows.map(\.id))
        openSettled = true
        lastRowMoves = [:]
        lastKeyboardMoves = [:]
        lastComposerMove = nil
        composerRiders = []
        return findings
      }
      if frame.phase == "opening" || !openSettled {
        shownAtOpen.formUnion(frame.rows.map(\.id))
        return findings
      }
      guard let previous else { return findings }
      if frame.gesture || previous.gesture { lastGestureWall = frame.wall }
      // Off screen behind the drawer, nothing is seen.
      let cardShown = frame.cardX < frame.width * 0.6 && previous.cardX < frame.width * 0.6
      guard cardShown else {
        lastRowMoves = [:]
        lastKeyboardMoves = [:]
        lastComposerMove = nil
        composerRiders = []
        return findings
      }
      let userMoving = lastGestureWall.map { frame.wall - $0 < gestureGraceMs } ?? false
      if frame.elapsed >= 3, !previous.motions.isEmpty {
        add(.hitch, [], "\(frame.elapsed - 1) frames dropped during \(previous.motions.joined(separator: "+"))")
      }
      let moving = !frame.motions.isEmpty || !previous.motions.isEmpty
      let growing = frame.motions.contains("grow") || previous.motions.contains("grow")
        || frame.motions.contains("disclosure") || previous.motions.contains("disclosure")
        // A promotion's row changes in place while SwiftUI moves its content.
        || frame.motions.contains("promotion") || previous.motions.contains("promotion")
        // The New divider's row closes or opens on its own spring.
        || frame.motions.contains("divider") || previous.motions.contains("divider")
      let top = frame.visibleTop, bottom = frame.visibleBottom
      func seen(_ row: MotionFrame.Row) -> Bool { row.bottom > top + 2 && row.y < bottom - 2 && row.alpha > 0.05 }

      // Duplicates and order.
      let ids = frame.rows.map(\.id).filter { $0 != "leaving" }
      let repeated = Dictionary(grouping: ids, by: { $0 }).filter { $0.value.count > 1 }.keys
      if !repeated.isEmpty { add(.duplicate, repeated.sorted(), "row drawn twice") }
      let keyed = Dictionary(grouping: frame.rows.filter { $0.key != nil && $0.alpha > 0.5 && seen($0) }, by: { $0.key! })
        .filter { $0.value.count > 1 }
      for (key, rows) in keyed { add(.duplicate, rows.map(\.id), "message \(key) shown by \(rows.count) rows") }
      let solid = frame.rows.filter { $0.alpha > 0.5 && seen($0) && !$0.animated }.sorted { $0.y < $1.y }
      let ranks = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
      for (upper, lower) in zip(solid, solid.dropFirst()) {
        if let a = ranks[upper.id], let b = ranks[lower.id], a > b, !moving {
          add(.order, [upper.id, lower.id], String(format: "%@ drawn above %@", upper.id, lower.id))
        }
        let overlap = upper.bottom - lower.y
        if overlap > 2, !moving, lower.h > 4, upper.h > 4 {
          add(.overlap, [upper.id, lower.id], String(format: "overlap %.1f pt", overlap), magnitudePt: overlap)
        }
      }

      // Rows arriving and leaving.
      let before = Set(previous.rows.map(\.id))
      let after = Set(ids)
      for row in frame.rows where !before.contains(row.id) {
        guard let inserted = insertedAt[row.id], frame.wall - inserted.wall < windowMs, !shownAtOpen.contains(row.id) else { continue }
        insertedAt[row.id] = nil
        // Entering from under the composer, or already fading in, is a transition.
        guard row.y < bottom - 20, row.bottom > top + 20, row.alpha > 0.95, !row.animated, !userMoving else { continue }
        let final = finalHeights?[row.id] ?? row.h
        guard row.h >= final * 0.9 else { continue }
        // In place of a row that left this frame (Working handing off to the reply's end).
        if previous.rows.contains(where: { !after.contains($0.id) && abs($0.y - row.y) <= 1.5 && abs($0.h - row.h) <= 1.5 }) { continue }
        add(.popIn, [row.id], String(format: "%@ drawn at y %.0f, h %.0f, alpha %.2f in one frame (inserted f%d, phase %@)",
                                     row.kind, row.y, row.h, row.alpha, inserted.frame, frame.phase), magnitudePt: row.h)
      }
      for row in previous.rows where !after.contains(row.id) {
        guard let removed = removedAt[row.id], frame.wall - removed.wall < windowMs else { continue }
        removedAt[row.id] = nil
        guard seen(row), row.alpha > 0.95, !row.animated, !userMoving, row.h > 4 else { continue }
        if frame.rows.contains(where: { !before.contains($0.id) && abs($0.y - row.y) <= 1.5 && abs($0.h - row.h) <= 1.5 }) { continue }
        add(.popOut, [row.id], String(format: "%@ at y %.0f, h %.0f gone in one frame (phase %@)", row.kind, row.y, row.h, frame.phase), magnitudePt: row.h)
      }

      // Rows moving and resizing.
      var nextRowMoves: [String: RowMove] = [:]
      var nextKeyboardMoves: [String: RowMove] = [:]
      var keyboardStoppedDead: [(MotionFrame.Row, Double)] = []
      var snapped: [(MotionFrame.Row, Double)] = []
      var resized: [(MotionFrame.Row, Double)] = []
      let offsetStep = frame.offset - previous.offset
      // Normalize 60 Hz 1× thresholds (`24 pt` leap, `10 pt` jerk) by each
      // producer's actual movement cadence and `AnimationTimeScale` (`0.25×`
      // slow-mo). `TranscriptMotionTrace` ticks at 120 Hz (`8.33 ms`) on
      // ProMotion while `motionLink` (`BottomSpring`, `RowGrowth`) runs at
      // default 60 Hz (`16.67 ms`), so only tighten below 60 Hz when a row or
      // the composer actually moves on back-to-back sub-60Hz ticks (`< 14.5 ms`).
      let basePeriodMs = 1_000.0 / 60.0
      let sub60CutoffMs = 14.5
      func gapMs(sinceIndex: Int, sinceWall: Int) -> Double {
        let ticks = max(frame.elapsed, max(1, frame.index - sinceIndex))
        let tickMs = Double(ticks) * frame.periodMs
        let wallMs = Double(max(0, frame.wall - sinceWall))
        return max(tickMs, min(wallMs, basePeriodMs))
      }
      func cadenceScale(lastMove: (index: Int, wall: Int)?) -> Double {
        let nominalMs = max(frame.periodMs, basePeriodMs)
        let producerMs: Double
        if let lastMove {
          let gap = gapMs(sinceIndex: lastMove.index, sinceWall: lastMove.wall)
          producerMs = gap < sub60CutoffMs ? gap : nominalMs
        } else {
          producerMs = nominalMs
        }
        let ratio = min(max(producerMs / basePeriodMs, 0.25), 2.0)
        return ratio * effectiveScale
      }
      let renderServerMotion = ["disclosure", "promotion", "divider"].contains {
        frame.motions.contains($0) || previous.motions.contains($0)
      }
      let hitchSpan = renderServerMotion ? Double(min(frame.elapsed, 4)) : 1.0
      // Jump to latest, the keyboard, and the slide up to what arrived while
      // the reader was away ride their own curves, which start or accelerate hard.
      let keyboardMoving = frame.motions.contains("keyboard") || previous.motions.contains("keyboard")
      let ownCurve = ["jump", "keyboard", "reveal"].contains { frame.motions.contains($0) || previous.motions.contains($0) }
      // Bottom chrome moves as one: a row moving with the composer's drawn
      // top in the same frame rides it (a new line, attachments easing in).
      // Riding it is no proof the composer moved smoothly: its own track,
      // per display frame (a stall merges frames), takes the moving rows'
      // leap and jerk limits, and rows riding a snap are a jump. A step from
      // rest takes only the leap limit, like a row's. A drawn step the
      // composer stops dead after was a snap however many frames it merged
      // (only a spring glides on), and the rows that rode it jumped. At 120 Hz,
      // one skipped 8.33 ms tick is just a 60 Hz producer's off-tick; two or
      // more (> 20 ms) means the composer sat still since `previous`.
      let skippedTicks = max(0, (frame.index - previous.index) - frame.elapsed)
      let ticksSincePrevious = max(frame.elapsed, max(1, frame.index - previous.index))
      let restedBetween = Double(skippedTicks + 1) * frame.periodMs > 20.0
        || Double(frame.wall - previous.wall) > Double(ticksSincePrevious) * frame.periodMs + 20.0
      var composerStep = frame.composerTop.flatMap { now in previous.composerTop.map { now - $0 } }
        .flatMap { abs($0) > snapThreshold ? $0 : nil }
      // The composer's step as drawn, before its own limits judge it: the
      // keyboard carries it farther in its first frame than the list's own
      // motions ever move.
      let keyboardComposerStep = keyboardMoving ? composerStep : nil
      var composerHoldTick = false
      if let prevComp = lastComposerMove {
        let compGap = gapMs(sinceIndex: prevComp.index, sinceWall: prevComp.wall)
        let compStopScale = cadenceScale(lastMove: nil)
        let compStopJerkLimit = max(2.0, jerkThreshold * compStopScale)
        if composerStep == nil, !restedBetween, compGap < sub60CutoffMs {
          composerHoldTick = true
        } else if frame.composerTop != nil, composerStep == nil || restedBetween,
                  abs(prevComp.step) > compStopJerkLimit, !composerRiders.isEmpty {
          add(.offsetJump, composerRiders,
              String(format: "%d rows rode the composer's %.1f pt step, then it stopped dead", composerRiders.count, abs(prevComp.step)),
              magnitudePt: abs(prevComp.step))
        }
      }
      if restedBetween { lastComposerMove = nil }
      if let step = composerStep {
        let compScale = cadenceScale(lastMove: lastComposerMove.map { ($0.index, $0.wall) })
        let composerLeapLimit = max(snapThreshold * 1.5, leapThreshold * compScale)
        let composerJerkLimit = max(2.0, jerkThreshold * compScale)
        let rate = step / Double(frame.elapsed)
        if abs(rate) > composerLeapLimit || lastComposerMove.map({ abs(rate - $0.rate) > composerJerkLimit }) == true { composerStep = nil }
        lastComposerMove = ComposerMove(index: frame.index, wall: frame.wall, step: step, rate: rate)
      } else if !composerHoldTick {
        lastComposerMove = nil
      }
      var riders: [String] = []
      for row in frame.rows {
        // Moving on screen: a row drawn off screen last frame wasn't seen there.
        guard let old = previous.row(row.id), seen(row), seen(old) else { continue }
        let step = row.y - old.y
        let grew = row.h - old.h
        if userMoving || row.animated || old.animated { continue }
        if !growing, abs(grew) > 1, row.alpha > 0.5 { resized.append((row, grew)) }
        let prevMove = restedBetween ? nil : lastRowMoves[row.id]
        let rowMoved = abs(step) > 0.5
        let isSub60Hold = !rowMoved && !restedBetween
          && prevMove.map { gapMs(sinceIndex: $0.index, sinceWall: $0.wall) < sub60CutoffMs } == true
        let rowScale = cadenceScale(lastMove: rowMoved ? prevMove.map { ($0.index, $0.wall) } : nil)
        let rowLeapLimit = max(snapThreshold * 1.5, leapThreshold * rowScale * hitchSpan)
        let rowJerkLimit = max(2.0, jerkThreshold * rowScale * hitchSpan)
        let keyboardLeapLimit = max(snapThreshold * 4.0, keyboardLeapThreshold * rowScale * Double(min(frame.elapsed, 4)))
        let keyboardStopDeadMin = max(snapThreshold * 2.0, keyboardStopDeadThreshold * rowScale)
        if rowMoved {
          nextRowMoves[row.id] = RowMove(index: frame.index, wall: frame.wall, step: step)
        } else if isSub60Hold, let prevMove {
          nextRowMoves[row.id] = prevMove
        }
        if let composerStep, abs(step - composerStep) <= snapThreshold {
          riders.append(row.id)
          continue
        }
        if !moving, abs(step) > snapThreshold { snapped.append((row, step)) }
        // The follower and growth never move content more than 18 pt per 60 Hz
        // frame; a larger step under them is a snap, not their motion.
        if moving, !ownCurve, abs(step) > rowLeapLimit { snapped.append((row, step)) }
        // Under a keyboard transition, catch 1-frame keyboard pops: either a
        // leap exceeding UIKit's keyboard spring peak, or a sharp step that
        // immediately stops dead instead of gliding on the keyboard curve.
        if let prevKb = lastKeyboardMoves[row.id] {
          let kbGap = gapMs(sinceIndex: prevKb.index, sinceWall: prevKb.wall)
          if !restedBetween, abs(step) <= snapThreshold, kbGap < sub60CutoffMs {
            nextKeyboardMoves[row.id] = prevKb
          } else if (restedBetween || abs(step) <= snapThreshold), abs(prevKb.step) > keyboardStopDeadMin {
            keyboardStoppedDead.append((row, prevKb.step))
          }
        }
        if keyboardMoving {
          // A row moving with the composer's drawn top in the same frame
          // follows the keyboard's curve, whose first full frame can pass
          // the leap limit (after a few-point first tick). Up to a ceiling
          // it isn't a jump, but it must glide on: wherever it falls, if
          // both stop dead next frame, it was a pop all the same.
          let ridesKeyboard = keyboardComposerStep.map {
            abs(step - $0) <= snapThreshold && abs(step) <= keyboardLeapLimit * keyboardRideAllowance
          } ?? false
          let rodePastLimit = abs(step) > keyboardLeapLimit && ridesKeyboard
          if abs(step) > keyboardLeapLimit, !ridesKeyboard {
            snapped.append((row, step))
          } else if abs(step) > snapThreshold, prevMove == nil || rodePastLimit {
            // Only a step starting from rest can be a 1-frame pop: the last
            // step of a multi-frame glide is never one.
            nextKeyboardMoves[row.id] = RowMove(index: frame.index, wall: frame.wall, step: step)
          }
        }
        // Jump to latest's far cut starts fast by design. Skip intermediate
        // 120 Hz off-ticks of a 60 Hz producer (`isSub60Hold`) so hold frames
        // don't false-flag jerk.
        if moving, !ownCurve, !isSub60Hold,
           let last = prevMove?.step, abs(step - last) > rowJerkLimit {
          add(.jerk, [row.id], String(format: "step %.1f → %.1f pt/frame (%@)", last, step, frame.motions.joined(separator: "+")), magnitudePt: abs(step - last))
        }
      }
      lastRowMoves = userMoving ? [:] : nextRowMoves
      lastKeyboardMoves = userMoving ? [:] : nextKeyboardMoves
      composerRiders = composerHoldTick ? composerRiders : (composerStep == nil ? [] : riders)
      if !keyboardStoppedDead.isEmpty, snapped.isEmpty {
        let worst = keyboardStoppedDead.map { abs($0.1) }.max() ?? 0
        add(.offsetJump, keyboardStoppedDead.map(\.0.id),
            String(format: "%d rows popped %.1f pt in one keyboard frame, then stopped dead",
                   keyboardStoppedDead.count, worst),
            magnitudePt: worst)
      }
      // Growing rows' soft edges: every pixel only ever brightens.
      for row in frame.rows {
        guard let old = previous.row(row.id), seen(row), seen(old) else { continue }
        let fadeBefore = previous.growthFades[row.id] ?? 0, fadeAfter = frame.growthFades[row.id] ?? 0
        guard fadeBefore > 0 || fadeAfter > 0 else { continue }
        let grew = row.h - old.h
        if fadeAfter - fadeBefore > max(0, grew) + MotionAuditDetector.maskJumpThreshold {
          add(.maskJump, [row.id], String(format: "%@ soft edge %.1f → %.1f pt while it grew %+.1f pt", row.kind, fadeBefore, fadeAfter, grew),
              magnitudePt: fadeAfter - fadeBefore - max(0, grew))
        } else if fadeBefore > MotionAuditDetector.maskJumpThreshold * 2, frame.growthFades[row.id] == nil {
          add(.maskJump, [row.id], String(format: "%@ soft edge %.1f pt gone in one frame", row.kind, fadeBefore), magnitudePt: fadeBefore)
        }
      }
      if !snapped.isEmpty {
        let uniform = abs(offsetStep) > snapThreshold && snapped.allSatisfy { abs($0.1 + offsetStep) < 1 }
        let worst = snapped.map { abs($0.1) }.max() ?? 0
        add(uniform ? .offsetJump : .snap, snapped.map(\.0.id),
            String(format: "%d rows moved up to %.1f pt in one frame, offset %+.1f, content %+.1f, phase %@%@",
                   snapped.count, worst, frame.offset - previous.offset, frame.contentHeight - previous.contentHeight, frame.phase,
                   moving ? " during " + frame.motions.joined(separator: "+") : ""),
            magnitudePt: worst)
      }
      // A row shrinking with nothing below it, or growing only below the
      // visible viewport with nothing moving on screen, moves nothing the reader sees.
      for (row, grew) in resized {
        let oldBottom = previous.row(row.id)?.bottom ?? row.bottom
        let visibleEdgeMoved = oldBottom < bottom - 2 || row.bottom < bottom - 2
        if (grew > 0 && visibleEdgeMoved) || snapped.contains(where: { $0.0.y > row.y }) {
          add(.heightSnap, [row.id], String(format: "%@ %+.1f pt in one frame to %.0f (phase %@)", row.kind, grew, row.h, frame.phase), magnitudePt: abs(grew))
        }
      }
      return findings
    }
  }

  static func findings(in frames: [MotionFrame]) -> [MotionFinding] {
    guard !frames.isEmpty else { return [] }
    var lastFrameBySession: [String: MotionFrame] = [:]
    for frame in frames { lastFrameBySession[frame.session] = frame }
    var heightsBySession: [String: [String: Double]] = [:]
    for (session, lastFrame) in lastFrameBySession {
      heightsBySession[session] = Dictionary( lastFrame.rows.map { ($0.id, $0.h) }, uniquingKeysWith: { _, latest in latest })
    }
    var scanner = Scanner()
    var incomplete: [MotionFinding] = []
    var rest: [MotionFinding] = []
    for frame in frames {
      let stepFindings = scanner.step(frame, finalHeights: heightsBySession[frame.session])
      for finding in stepFindings {
        if finding.kind == .incomplete {
          incomplete.append(finding)
        } else {
          rest.append(finding)
        }
      }
    }
    return incomplete + rest
  }

  static func report(scenario: String, frames: [MotionFrame], findings: [MotionFinding]) -> String {
    let errors = findings.filter(\.kind.isError)
    var lines = ["\(scenario): \(frames.count) frames, \(errors.count) jumps, \(findings.count - errors.count) jerks or hitches"]
    let counts = Dictionary(grouping: findings, by: \.kind.rawValue).map { "\($0.key) \($0.value.count)" }.sorted()
    if !counts.isEmpty { lines.append("  " + counts.joined(separator: " · ")) }
    lines += findings.prefix(60).map { "  " + $0.description }
    if findings.count > 60 { lines.append("  … \(findings.count - 60) more") }
    return lines.joined(separator: "\n") + "\n"
  }
}
