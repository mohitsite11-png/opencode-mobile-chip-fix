import QuartzCore
import SwiftUI
import UIKit

/// Photos picked in the New Plus Menu (OC-354) fly into the composer: each
/// leaves its tile in the sheet (or the strip a hold on + shows), shrinks and
/// rounds on Kit's spring, and lands exactly on its attachment's thumbnail,
/// which shows in the same frame the flight goes. Purely visual: the
/// attachments are the composer's as ever; a flight only hides one until it
/// lands.
nonisolated enum PhotoFlightTunables {
  /// The flight's spring (duration and bounce; bounce 0 never overshoots), a
  /// signature moment: the one knob that times it.
  static let spring = TunableSpring("composer.flight", "Photo flight", duration: 0.34, bounce: 0)
  /// Between one photo leaving and the next.
  static let stagger = Tunable<Double>("composer.flight.stagger", "Photo flight stagger (s)", default: 0.05, in: 0...0.25, step: 0.005)
  /// The rise leads the sideways travel by this much, so the path bows into
  /// a gentle arc (1 is a straight line).
  static let arc = Tunable<CGFloat>("composer.flight.arc", "Photo flight arc (rise leads ×)", default: 1.45, in: 1...3, step: 0.05)
  /// The composer grows (and its row reflows) on this; a flight lands only
  /// once its slot has been still this long.
  static let rowSettle = Tunable<Double>("composer.flight.rowSettle", "Photo flight waits for the row (s)", default: 0.3, in: 0...1, step: 0.01)

  static func register(in store: TuningStore = .shared) {
    store.register(spring)
    store.register(stagger, rowSettle)
    store.register(arc)
  }

  /// The composer growing to make room for the photos, and its row
  /// reflowing, on `Motion.layout`.
  static var rowAnimation: Animation { Motion.layout.animation(reduceMotion: false) }
  /// Progress (0–1) along the flight at which the corner × badge starts appearing.
  static let closeStart = Tunable<CGFloat>("composer.flight.closeStart", "Flight × start (0–1)", default: 0.2, in: 0...0.85, step: 0.02)
  /// Progress span (0–1) over which the corner × badge scales and fades to 1.
  static let closeSpan = Tunable<CGFloat>("composer.flight.closeSpan", "Flight × fade span (0–1)", default: 0.55, in: 0.1...1, step: 0.02)
  /// Initial scale of the corner × badge when it begins appearing (and end scale on leave).
  static let closeScale = Tunable<CGFloat>("composer.flight.closeScale", "Flight × start scale", default: 0.45, in: 0.1...1, step: 0.05)
}

/// The flights in the air, on one display link. A plain object: it moves
/// image layers directly each frame and changes observable state only when
/// a flight starts or lands (what the composer and the tiles hide).
@MainActor @Observable
final class PhotoFlights {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  /// Attachments whose flight hasn't landed: drawn by the flight, not the composer.
  private(set) var hiddenAttachments: Set<UUID> = []
  /// Incoming attachments whose 76×76 slot is reserved in the composer row on
  /// Frame 0 while `ComposerImageImporter` decodes them in the background.
  private(set) var reservedAttachments: [UUID] = []
  /// A row of reserved slots that just mounted stays collapsed until the
  /// first display frame after it commits (`revealHeldRow`). Mounting it can
  /// stall the main thread, and a spring that starts inside the stall is
  /// drawn most of the way along in its first frame: a leap, not a glide.
  private(set) var holdsReservedRow = false
  /// Tiles whose photo is in the air.
  private(set) var hiddenPhotos: Set<String> = []
  /// Something is in the air.
  private(set) var isFlying = false

  /// Where a photo can leave from: its tile on screen (window points), its
  /// corners, a highlight ring's opacity, and what it shows.
  struct Source {
    var frame: CGRect
    var radius: CGFloat
    var ring: CGFloat = 0
    var image: UIImage?
    var isSheet = false
    /// One-off sources (like a captured camera photo) are retired once their
    /// flight lands or is cancelled.
    var isEphemeral = false
  }

  @ObservationIgnored private var sources: [String: Source] = [:]
  @ObservationIgnored var sheetViewport: CGRect = .zero
  /// Each thumbnail's laid-out frame (window points), by attachment.
  @ObservationIgnored private var slots: [UUID: CGRect] = [:]
  /// Each reserved attachment's owning import batch.
  @ObservationIgnored private var reservationBatches: [UUID: UUID] = [:]
  /// The attachments in the composer, in order.
  @ObservationIgnored private var present: [UUID] = []
  @ObservationIgnored private var rowChangedAt: CFTimeInterval = 0
  /// The message field rides with the thumbnails: how far its drawn place is
  /// from its laid-out one is how far theirs is (a keyboard carrying them).
  @ObservationIgnored weak var anchor: UIView?
  @ObservationIgnored private(set) var flights: [Flight] = []
  @ObservationIgnored private var link: CADisplayLink?
  @ObservationIgnored private var revealLink: CADisplayLink?
  @ObservationIgnored private var lastTimestamp: CFTimeInterval?
  @ObservationIgnored private var lastPeriod: CFTimeInterval = 0
  /// The flights are drawn in a window of their own over the app's and the
  /// keyboard's, so the keyboard rising never covers one; shown only while
  /// something flies.
  @ObservationIgnored private var window: UIWindow?
  @ObservationIgnored private var canvas: PhotoFlightCanvas?
  @ObservationIgnored private var importing = false
  /// The composer's frame (window points), laid out in the same pass as the
  /// thumbnails, so the two always agree.
  @ObservationIgnored private var composerFrame: CGRect = .zero
  /// Where the composer will rest (window points) while the keyboard comes
  /// back: until it's there, slots are aimed at where they'll be with it,
  /// never at where the composer waits under the sheet.
  @ObservationIgnored private(set) var restingComposer: CGRect?
  @ObservationIgnored private var restingSince: CFTimeInterval = 0
  /// How long a flight waits for the composer to come to rest before it
  /// follows the composer where it is.
  static let restingPatience: CFTimeInterval = 1.2
  /// Every drawn frame of this batch, while Motion Watch or the lab trace
  /// listens (`PhotoFlightAudit`); nothing is kept otherwise.
  @ObservationIgnored private var recorder: PhotoFlightRecorder?

  /// The thumbnails' size and corners (`SessionView.attachmentThumbnail`).
  static let slotSide: CGFloat = 76
  static var slotRadius: CGFloat { ComposerTunables.attachmentRadius }
  static let slotSpacing: CGFloat = 8

  func hidesAttachment(_ id: UUID) -> Bool { hiddenAttachments.contains(id) }
  func hidesPhoto(_ id: String) -> Bool { hiddenPhotos.contains(id) }

  // MARK: Reports from the views

  func source(_ photoID: String, _ source: Source?) {
    sources[photoID] = source
  }

  func source(_ photoID: String) -> Source? { sources[photoID] }

  func composer(_ frame: CGRect) {
    composerFrame = frame
  }

  func slot(_ id: UUID, _ frame: CGRect) {
    guard slots[id] != frame else { return }
    if slots[id] != nil { rowChangedAt = CACurrentMediaTime() }
    slots[id] = frame
  }

  func reserve(_ ids: [UUID], batch batchID: UUID = UUID(), holdingRow: Bool = false) {
    let existing = Set(present).union(reservedAttachments)
    let added = ids.filter { !existing.contains($0) }
    for id in ids { reservationBatches[id] = batchID }
    guard !added.isEmpty else { return }
    reservedAttachments.append(contentsOf: added)
    if holdingRow { holdsReservedRow = true }
    rowChangedAt = CACurrentMediaTime()
  }

  /// Opens a held row on `animation` at the next display frame, once the
  /// frame that mounted it has drawn.
  func revealHeldRow(_ animation: Animation) {
    guard holdsReservedRow else { return }
    revealLink?.invalidate()
    revealLink = DisplayLinkTarget.link { [weak self] link in
      link.invalidate()
      guard let self else { return }
      self.revealLink = nil
      withAnimation(animation) { self.holdsReservedRow = false }
    }
  }

  private func releaseHeldRow() {
    revealLink?.invalidate()
    revealLink = nil
    holdsReservedRow = false
  }

  /// Releases a single reserved attachment slot (for example, when one source
  /// in a batch fails to load) and softens its flight away.
  func dropReservation(_ id: UUID) {
    reservedAttachments.removeAll { $0 == id }
    reservationBatches.removeValue(forKey: id)
    if !present.contains(id) { slots.removeValue(forKey: id) }
    for flight in flights where flight.state == .flying && flight.id == id {
      leave(flight)
    }
    wake()
  }

  /// The composer's attachments changed: one added, or one removed (a
  /// flight whose attachment went softens away; the others retarget).
  func attachmentsChanged(_ ids: [UUID]) {
    guard ids != present else { return }
    let previousLayout = present + reservedAttachments.filter { !present.contains($0) }
    present = ids
    let kept = Set(ids)
    reservedAttachments.removeAll { kept.contains($0) }
    for id in kept { reservationBatches.removeValue(forKey: id) }
    let currentLayout = present + reservedAttachments
    if currentLayout != previousLayout {
      rowChangedAt = AnimationTimeScale.shared.now()
    }
    let retainedSlots = kept.union(reservedAttachments)
    slots = slots.filter { retainedSlots.contains($0.key) }
    for flight in flights where flight.state == .flying {
      if kept.contains(flight.id) {
        flight.arrived = true
      } else if flight.arrived || !importing {
        leave(flight)
      }
    }
    wake()
  }

  /// The import ended: a flight whose attachment never came softens away.
  func importFinished(batch batchID: UUID? = nil) {
    let kept = Set(present)
    if let batchID {
      reservedAttachments.removeAll { reservationBatches[$0] == batchID }
      reservationBatches = reservationBatches.filter { $0.value != batchID }
      for flight in flights where flight.state == .flying && flight.batchID == batchID && !kept.contains(flight.id) {
        leave(flight)
      }
      importing = !reservationBatches.isEmpty || flights.contains { $0.state == .flying && !$0.arrived }
    } else {
      importing = false
      reservedAttachments.removeAll()
      reservationBatches.removeAll()
      for flight in flights where flight.state == .flying && !kept.contains(flight.id) { leave(flight) }
    }
    let retainedSlots = kept.union(reservedAttachments)
    slots = slots.filter { retainedSlots.contains($0.key) }
    wake()
  }

  // MARK: Flights

  /// Sends `picks` into the composer, in order, from their tiles. Picks
  /// without a tile on screen just arrive with the composer's own motion.
  func launch(_ picks: [(photo: String, attachment: UUID)], batch batchID: UUID = UUID(), restingComposer: CGRect? = nil) {
    // Nowhere to draw them: they arrive with the composer's own motion.
    guard let window = anchor?.window, window.windowScene != nil else {
      for pick in picks where sources[pick.photo]?.isEphemeral == true {
        sources.removeValue(forKey: pick.photo)
      }
      return
    }
    prepare(picks, batch: batchID, in: window.convert(window.bounds, to: nil), restingComposer: restingComposer)
    guard !flights.isEmpty else { return }
    showCanvas()
    canvas?.sync(flights)
    wake()
  }

  /// Admit a batch before mounting its presentation. Attachment membership,
  /// rather than a layout callback, owns whether an import has arrived.
  func prepare(_ picks: [(photo: String, attachment: UUID)], batch batchID: UUID = UUID(), in windowBounds: CGRect, restingComposer: CGRect? = nil) {
    for flight in flights where flight.state == .flying && !flight.arrived {
      leave(flight)
    }
    let now = AnimationTimeScale.shared.now()
    importing = true
    if recorder == nil, PhotoFlightRecorder.isListening { recorder = PhotoFlightRecorder() }
    var index = 0
    var attachmentsToHide = hiddenAttachments
    var photosToHide = hiddenPhotos
    for pick in picks {
      guard let source = sources[pick.photo], source.frame.width > 0,
            windowBounds.contains(source.frame),
            !source.isSheet || sheetViewport.contains(source.frame) else {
        if sources[pick.photo]?.isEphemeral == true {
          sources.removeValue(forKey: pick.photo)
        }
        continue
      }
      let flight = Flight(id: pick.attachment, batchID: batchID, photo: pick.photo, source: source, start: now + Double(index) * PhotoFlightTunables.stagger.value)
      flights.append(flight)
      attachmentsToHide.insert(pick.attachment)
      photosToHide.insert(pick.photo)
      index += 1
      recorder?.started(flight)
    }
    guard index > 0 else { return }
    if hiddenAttachments != attachmentsToHide { hiddenAttachments = attachmentsToHide }
    if hiddenPhotos != photosToHide { hiddenPhotos = photosToHide }
    isFlying = true
    rowChangedAt = now
    if let restingComposer {
      self.restingComposer = restingComposer
      restingSince = now
    }
  }

  /// Gone with the screen (a session switch): each softens away where it is.
  func cancelAll() {
    restingComposer = nil
    reservedAttachments.removeAll()
    reservationBatches.removeAll()
    releaseHeldRow()
    sources = sources.filter { !$0.value.isEphemeral }
    for flight in flights where flight.state == .flying { leave(flight) }
    importing = false
    wake()
  }

  func clearRestingComposer() {
    restingComposer = nil
  }

  /// No presentation survives an inactive or unmounted session.
  func reset() {
    flights.removeAll()
    sources = sources.filter { !$0.value.isEphemeral }
    restingComposer = nil
    hiddenAttachments.removeAll()
    reservedAttachments.removeAll()
    reservationBatches.removeAll()
    releaseHeldRow()
    hiddenPhotos.removeAll()
    importing = false
    canvas?.sync([])
    // An interrupted recording is not a visual pop-out.
    recorder = nil
    sleep()
  }

  private func leave(_ flight: Flight) {
    flight.state = .leaving
    hiddenAttachments.remove(flight.id)
    reservedAttachments.removeAll { $0 == flight.id }
    reservationBatches.removeValue(forKey: flight.id)
  }

  /// Horizontal overflow retires immediately. Vertical exclusion can be the
  /// composer growing around a newly laid-out row: keep its measured target
  /// for a bounded grace period, but containment still gates landing in tick.
  func resolvedSlot(for flight: Flight, at now: CFTimeInterval = AnimationTimeScale.shared.now()) -> CGRect? {
    guard let slot = slots[flight.id] else { return nil }
    let bounds = composerFrame.insetBy(dx: -1, dy: -1)
    let horizontallyClipped = composerFrame != .zero && (slot.minX < bounds.minX || slot.maxX > bounds.maxX)
    let contained = composerFrame != .zero && bounds.contains(slot)
    // Use the existing composer patience, measured from this flight's start,
    // not rowChangedAt: repeated layout reports must never extend it forever.
    if horizontallyClipped || (!contained && now - flight.start >= Self.restingPatience) {
      leave(flight)
      return nil
    }
    return slot
  }

  private func wake() {
    guard !flights.isEmpty, link == nil else { return }
    link = DisplayLinkTarget.link(
      preferredFrameRateRange: CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
    ) { [weak self] link in
      guard let self else { return link.invalidate() }
      self.tick(link)
    }
    lastTimestamp = nil
    lastPeriod = 0
  }

  private func sleep() {
    link?.invalidate()
    link = nil
    lastTimestamp = nil
    lastPeriod = 0
    isFlying = false
    restingComposer = nil
    recorder?.finish()
    recorder = nil
    window?.isHidden = true
    #if DEBUG
    if MotionXRay.shared.isRecording {
      MotionXRay.shared.recordFlights([])
    }
    #endif
  }

  private func showCanvas() {
    if window == nil, let scene = anchor?.window?.windowScene {
      let window = UIWindow(windowScene: scene)
      // Above the keyboard's window (no root view controller: it never
      // takes the status bar, focus or touches).
      window.windowLevel = UIWindow.Level(rawValue: 10_000_001)
      window.isUserInteractionEnabled = false
      window.backgroundColor = .clear
      window.accessibilityElementsHidden = true
      let canvas = PhotoFlightCanvas(frame: window.bounds)
      canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      window.addSubview(canvas)
      self.window = window
      self.canvas = canvas
    }
    window?.isHidden = false
  }

  fileprivate func tick(_ link: CADisplayLink) {
    let now = link.timestamp
    let nextPeriod = max(1.0 / 240.0, link.targetTimestamp - now)
    let period = lastPeriod > 0 ? lastPeriod : nextPeriod
    // A hitch slows a flight down rather than skipping it ahead.
    let raw = lastTimestamp.map { now - $0 } ?? nextPeriod
    let frames = max(1, Int((raw / period).rounded()))
    lastTimestamp = now
    lastPeriod = nextPeriod
    let dt = CGFloat(AnimationTimeScale.shared.scaledDelta(min(raw, 1.0 / 40)))
    let (omega, zeta) = SpringSolver.parameters(
      duration: PhotoFlightTunables.spring.duration.value, bounce: PhotoFlightTunables.spring.bounce.value
    )
    // A photo whose attachment never arrives softens away on `microOut`.
    let (exitOmega, exitZeta) = Motion.microOut.curve().springParameters
    let lead = PhotoFlightTunables.arc.value
    let geometryTime = AnimationTimeScale.shared.now()
    let (shift, offset) = aim(at: geometryTime)
    let settled = geometryTime - rowChangedAt >= PhotoFlightTunables.rowSettle.value
    var unresolved = 0

    for flight in flights {
      switch flight.state {
      case .flying:
        let resolved = resolvedSlot(for: flight, at: geometryTime)
        guard flight.state == .flying else { continue }
        let contained = composerFrame != .zero && resolved.map { composerFrame.insetBy(dx: -1, dy: -1).contains($0) } == true
        var model = resolved ?? predictedSlot(after: unresolved)
        // The composer grows up to take the row from below: until it's
        // still, a slot is no lower than where the row rests, so no flight
        // dips to meet a row on its way up.
        if !settled, composerFrame != .zero {
          model.origin.y = min(model.minY, composerFrame.maxY - PhotoFlightLayout.firstSlotAboveFoot - Self.slotSide)
        }
        if resolved == nil { unresolved += 1 }
        if let previous = flight.modelTarget, abs(previous.minX - model.minX) + abs(previous.minY - model.minY) + abs(previous.width - model.width) > 0.5 {
          flight.retargets += 1
        }
        flight.modelTarget = model
        let target = model.offsetBy(dx: shift.width + offset.width, dy: shift.height + offset.height)
        flight.target = target
        flight.arrived = flight.arrived || present.contains(flight.id)
        // Waiting its turn, it holds on its tile.
        guard geometryTime >= flight.start || flight.departed else { continue }
        flight.departed = true
        flight.x.step(toward: target.midX, omega: omega, zeta: zeta, dt: dt)
        flight.y.step(toward: target.midY, omega: omega * lead, zeta: zeta, dt: dt)
        flight.side.step(toward: target.width, omega: omega, zeta: zeta, dt: dt)
        flight.ring.step(toward: 0, omega: omega * 2, zeta: 1, dt: dt)
        let close = abs(flight.x.value - target.midX) < 0.5 && abs(flight.y.value - target.midY) < 0.5 && abs(flight.side.value - target.width) < 0.5
        let still = abs(flight.x.velocity) + abs(flight.y.velocity) + abs(flight.side.velocity) < 24
        if flight.arrived, contained, close, still, settled, restingComposer == nil {
          // Exactly on the thumbnail, which shows in this same frame.
          flight.x.value = target.midX
          flight.y.value = target.midY
          flight.side.value = target.width
          flight.state = .landed
          hiddenAttachments.remove(flight.id)
          recorder?.landed(flight, slot: target, index: present.firstIndex(of: flight.id), stepDuration: Double(dt))
        }
      case .landed:
        // Drawn one more frame over the thumbnail it now matches, then gone.
        flight.state = .done
      case .leaving:
        flight.fade.step(toward: 0, omega: exitOmega, zeta: exitZeta, dt: dt)
        if flight.fade.value < 0.01 { flight.state = .done }
      case .done:
        break
      }
    }
    recorder?.frame(flights, frames: frames, stepDuration: Double(dt))
    canvas?.draw(flights)
    let finished = flights.filter { $0.state == .done }
    if !finished.isEmpty {
      flights.removeAll { $0.state == .done }
      let flying = Set(flights.map(\.photo))
      for flight in finished where !flying.contains(flight.photo) {
        hiddenPhotos.remove(flight.photo)
        if sources[flight.photo]?.isEphemeral == true {
          sources.removeValue(forKey: flight.photo)
        }
      }
      canvas?.sync(flights)
    }
    #if DEBUG
    if MotionXRay.shared.isRecording {
      MotionXRay.shared.recordFlights(flights.map { flight in
        let badge = flight.closeBadgeAppearance()
        let r = flight.rect
        let s = flight.source.frame
        let t = flight.target
        return MotionXRay.FlightTelemetry(
          id: flight.id.uuidString,
          photoID: flight.photo,
          state: String(describing: flight.state),
          rect: [Double(r.minX), Double(r.minY), Double(r.width), Double(r.height)],
          targetRect: t.map { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] },
          sourceRect: [Double(s.minX), Double(s.minY), Double(s.width), Double(s.height)],
          radius: Double(flight.radius),
          opacity: Double(flight.opacity),
          closeBadgeOpacity: Double(badge.opacity),
          closeBadgeScale: Double(badge.scale),
          retargets: flight.retargets
        )
      })
    }
    #endif
    if flights.isEmpty { sleep() }
  }

  /// Where the next thumbnail will be laid out before it is: after the last
  /// one in the row, or above the message field.
  private func predictedSlot(after waiting: Int) -> CGRect {
    let side = Self.slotSide, step = side + Self.slotSpacing
    let ordered = present + reservedAttachments.filter { !present.contains($0) }
    if let last = ordered.compactMap({ slots[$0] }).max(by: { $0.maxX < $1.maxX }) {
      return CGRect(x: last.maxX + Self.slotSpacing + CGFloat(waiting) * step, y: last.minY, width: side, height: side)
    }
    guard composerFrame != .zero else { return .zero }
    return CGRect(
      x: composerFrame.minX + PhotoFlightLayout.firstSlotX + CGFloat(waiting) * step,
      y: composerFrame.maxY - PhotoFlightLayout.firstSlotAboveFoot - side,
      width: side, height: side
    )
  }

  /// How far to move a laid-out slot to aim at it: to where the composer
  /// will rest while it's on its way there (a flight never dips with the
  /// composer under the sheet or the keyboard bringing it up), otherwise by
  /// how far the field is drawn from its layout (a keyboard carrying it).
  /// Once it's at rest both are nothing, so letting go of the rest moves
  /// nothing.
  private func aim(at now: CFTimeInterval) -> (shift: CGSize, offset: CGSize) {
    let offset = anchorOffset()
    guard let rest = restingComposer, composerFrame != .zero else { return (.zero, offset) }
    let shift = CGSize(width: rest.minX - composerFrame.minX, height: rest.maxY - composerFrame.maxY)
    // At rest once it's laid out there and drawn there too (the keyboard
    // carries it up after its layout has already moved).
    let atRest = abs(shift.width) < 0.5 && abs(shift.height) < 0.5 && abs(offset.width) < 0.5 && abs(offset.height) < 0.5
    if atRest || now - restingSince > Self.restingPatience {
      restingComposer = nil
      return (.zero, offset)
    }
    return (shift, .zero)
  }

  /// How far the field is drawn from where it's laid out (window points).
  private func anchorOffset() -> CGSize {
    guard let anchor, let window = anchor.window else { return .zero }
    guard let drawn = PhotoFlightLayout.drawnOrigin(of: anchor.layer, in: window.layer) else { return .zero }
    let laid = anchor.convert(CGPoint.zero, to: nil)
    return CGSize(width: drawn.x - laid.x, height: drawn.y - laid.y)
  }

  /// One photo in the air.
  @MainActor
  final class Flight {
    enum State { case flying, landed, leaving, done }

    let id: UUID
    let batchID: UUID
    let photo: String
    let image: UIImage?
    let source: Source
    let start: CFTimeInterval
    var state = State.flying
    var departed = false
    /// Its slot is laid out (not predicted).
    var arrived = false
    var retargets = 0
    /// Stepped each frame with the flight's own `(omega, zeta)`, so their
    /// stored ones are only placeholders.
    var x: SpringSolver
    var y: SpringSolver
    var side: SpringSolver
    var ring: SpringSolver
    var fade = SpringSolver(value: 1, duration: 1)
    var target: CGRect?
    var modelTarget: CGRect?

    init(id: UUID, batchID: UUID = UUID(), photo: String, source: Source, start: CFTimeInterval) {
      self.id = id
      self.batchID = batchID
      self.photo = photo
      self.image = source.image
      self.source = source
      self.start = start
      x = SpringSolver(value: source.frame.midX, duration: 1)
      y = SpringSolver(value: source.frame.midY, duration: 1)
      side = SpringSolver(value: source.frame.width, duration: 1)
      ring = SpringSolver(value: source.ring, duration: 1)
    }

    /// Drawn this frame, in window points.
    var rect: CGRect {
      let s = side.value * (state == .leaving ? 0.96 + 0.04 * fade.value : 1)
      return CGRect(x: x.value - s / 2, y: y.value - s / 2, width: s, height: s)
    }

    /// Square corners grow round as it shrinks into its slot.
    var radius: CGFloat {
      let from = source.frame.width, to = PhotoFlights.slotSide
      guard abs(from - to) > 0.5 else { return PhotoFlights.slotRadius }
      let t = min(max((from - side.value) / (from - to), 0), 1)
      return source.radius + (PhotoFlights.slotRadius - source.radius) * t
    }

    /// Progress from its source (`0`) to its slot (`1`).
    var progress: CGFloat {
      if state == .landed || state == .done { return 1 }
      guard departed else { return 0 }
      let fromSide = source.frame.width, toSide = PhotoFlights.slotSide
      if abs(fromSide - toSide) > 2 {
        return min(max((fromSide - side.value) / (fromSide - toSide), 0), 1)
      }
      if let target {
        let total = hypot(target.midX - source.frame.midX, target.midY - source.frame.midY)
        guard total > 1 else { return 1 }
        let remaining = hypot(target.midX - x.value, target.midY - y.value)
        return min(max(1 - remaining / total, 0), 1)
      }
      return 0
    }

    /// Center of the corner `×` badge in window points, matching
    /// `removableAttachment`'s 44×44 button at `.offset(x: 8, y: -8)`.
    var closeBadgeCenter: CGPoint {
      let current = rect
      return CGPoint(
        x: current.maxX - PhotoFlightLayout.closeBadgeInset,
        y: current.minY + PhotoFlightLayout.closeBadgeInset
      )
    }

    func closeBadgeAppearance(
      start: CGFloat = PhotoFlightTunables.closeStart.value,
      span: CGFloat = PhotoFlightTunables.closeSpan.value,
      initialScale: CGFloat = PhotoFlightTunables.closeScale.value
    ) -> (opacity: CGFloat, scale: CGFloat) {
      let clampedStart = min(max(start, 0), 0.95)
      let clampedSpan = max(min(span, 1 - clampedStart), 0.05)
      let raw = min(max((progress - clampedStart) / clampedSpan, 0), 1)
      let smooth = raw * raw * (3 - 2 * raw)
      let effective: CGFloat = switch state {
      case .landed, .done: 1
      case .leaving: smooth * min(max(fade.value, 0), 1)
      case .flying: smooth
      }
      let clampedInitialScale = min(max(initialScale, 0.05), 1)
      let scale = clampedInitialScale + (1 - clampedInitialScale) * effective
      return (opacity: effective, scale: scale)
    }

    var opacity: CGFloat { state == .leaving ? fade.value : 1 }
  }
}

nonisolated enum PhotoFlightLayout {
  /// The first thumbnail in the composer, before any is laid out: its
  /// leading edge from the composer's, and its foot above the composer's.
  static let firstSlotX: CGFloat = 6
  static let firstSlotAboveFoot: CGFloat = 108
  /// Center of the 44×44 remove (`×`) button inset from the thumbnail's
  /// top-trailing corner (`44 / 2 - 8 = 14`).
  static let closeBadgeInset: CGFloat = 14
  static let closeBadgeSize: CGFloat = 44

  /// A layer's top-left as drawn this frame, through every ancestor's
  /// presentation (animations, scrolling, transforms ignored).
  @MainActor
  static func drawnOrigin(of layer: CALayer, in root: CALayer) -> CGPoint? {
    var point = CGPoint.zero
    var current: CALayer? = layer
    while let node = current, node !== root {
      let shown = node.presentation() ?? node
      point.x += shown.frame.minX
      point.y += shown.frame.minY
      guard let parent = node.superlayer else { return nil }
      let bounds = (parent.presentation() ?? parent).bounds
      point.x -= bounds.minX
      point.y -= bounds.minY
      current = parent
    }
    return current == nil ? nil : point
  }
}

/// The flights on screen: image layers moved directly each frame, above the
/// photo sheet, the keyboard and everything else.
final class PhotoFlightCanvas: UIView {
  private var views: [UUID: UIImageView] = [:]
  private var rings: [UUID: CAShapeLayer] = [:]
  private var closeBadges: [UUID: UIImageView] = [:]

  private static func makeCloseBadgeImage() -> UIImage? {
    let pointSize = UIFont.preferredFont(forTextStyle: .body).pointSize
    let font = UIFont.systemFont(ofSize: pointSize, weight: .semibold)
    let config = UIImage.SymbolConfiguration(font: font)
      .applying(UIImage.SymbolConfiguration(paletteColors: [.white, UIColor.black.withAlphaComponent(0.65)]))
    return UIImage(systemName: "xmark.circle.fill", withConfiguration: config)
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    backgroundColor = .clear
    accessibilityElementsHidden = true
  }

  required init?(coder: NSCoder) { fatalError() }

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

  func sync(_ flights: [PhotoFlights.Flight]) {
    let ids = Set(flights.map(\.id))
    for (id, view) in views where !ids.contains(id) {
      view.removeFromSuperview()
      closeBadges[id]?.removeFromSuperview()
      views[id] = nil
      rings[id] = nil
      closeBadges[id] = nil
    }
    let badgeImage = Self.makeCloseBadgeImage()
    for flight in flights where views[flight.id] == nil {
      let view = UIImageView(image: flight.image)
      view.accessibilityIdentifier = "photo-flight-\(flight.photo)"
      view.contentMode = .scaleAspectFill
      view.clipsToBounds = true
      view.layer.cornerCurve = .continuous
      view.backgroundColor = .secondarySystemFill
      let ring = CAShapeLayer()
      ring.fillColor = nil
      ring.strokeColor = UIColor.white.cgColor
      ring.lineWidth = 2
      view.layer.addSublayer(ring)
      addSubview(view)
      let badge = UIImageView(image: badgeImage)
      badge.contentMode = .center
      badge.bounds = CGRect(x: 0, y: 0, width: PhotoFlightLayout.closeBadgeSize, height: PhotoFlightLayout.closeBadgeSize)
      addSubview(badge)
      views[flight.id] = view
      rings[flight.id] = ring
      closeBadges[flight.id] = badge
    }
    draw(flights)
  }

  func draw(_ flights: [PhotoFlights.Flight]) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for flight in flights {
      guard let view = views[flight.id] else { continue }
      let rect = convert(flight.rect, from: nil)
      view.bounds = CGRect(origin: .zero, size: rect.size)
      view.center = CGPoint(x: rect.midX, y: rect.midY)
      view.layer.cornerRadius = flight.radius
      view.alpha = flight.opacity
      if let ring = rings[flight.id] {
        ring.frame = view.bounds
        ring.path = UIBezierPath(roundedRect: view.bounds.insetBy(dx: 1, dy: 1), cornerRadius: max(flight.radius - 1, 0)).cgPath
        ring.opacity = Float(min(max(flight.ring.value, 0), 1))
      }
      if let badge = closeBadges[flight.id] {
        let appearance = flight.closeBadgeAppearance()
        badge.bounds = CGRect(x: 0, y: 0, width: PhotoFlightLayout.closeBadgeSize, height: PhotoFlightLayout.closeBadgeSize)
        badge.center = CGPoint(
          x: rect.maxX - PhotoFlightLayout.closeBadgeInset,
          y: rect.minY + PhotoFlightLayout.closeBadgeInset
        )
        badge.transform = CGAffineTransform(scaleX: appearance.scale, y: appearance.scale)
        badge.alpha = flight.opacity * appearance.opacity
      }
    }
    CATransaction.commit()
  }
}

// MARK: - Audit

/// One drawn frame of one flight, or its start and landing, as the trace
/// records them (window points).
nonisolated struct PhotoFlightSample: Equatable, Sendable {
  enum Phase: String, Sendable { case start, fly, land, leave }
  var flight: String
  var phase: Phase
  /// ms since the trace began.
  var time: Double
  /// Display frames since the previous frame (more than one through a hitch).
  var frames: Int = 1
  /// Time actually advanced by the solver. Wall-clock gaps are reported
  /// separately: the solver caps a hitch rather than skipping ahead.
  var stepDuration: Double = 1.0 / 60
  var x: Double
  var y: Double
  var side: Double
  var alpha: Double
  /// Times its slot was laid out somewhere else (a predicted slot becoming
  /// the real one, or the row reflowing): reversals after one are retargets.
  var retargets: Int = 0
  /// At `land`, the thumbnail's frame where the flight ended.
  var slot: [Double]? = nil
  /// Where it was headed this frame (its slot's centre), if known.
  var targetY: Double? = nil
}

/// Pops, jumps, reversals and missed landings in recorded flights, the same
/// way the transcript's audit reads rows.
nonisolated enum PhotoFlightAudit {
  /// One axis's way of travel: moving back against it by more than
  /// `reversalThreshold` is a reversal, unless the slot moved since that
  /// way began (a retarget, which may turn it).
  struct Axis {
    var direction: Double = 0
    var back: Double = 0
    var retargets = 0

    mutating func turn(_ delta: Double, retargets now: Int) -> Double? {
      guard abs(delta) > 1e-3 else { return nil }
      let sign: Double = delta > 0 ? 1 : -1
      if direction == 0 {
        direction = sign
        retargets = now
        return nil
      }
      if sign == direction {
        back = 0
        return nil
      }
      back += abs(delta)
      guard back > PhotoFlightAudit.reversalThreshold else { return nil }
      defer {
        direction = sign
        back = 0
        retargets = now
      }
      return now == retargets ? back : nil
    }
  }

  /// A frame's step may change by this much from the last (pt per frame):
  /// a fast spring leaving rest accelerates about 14 pt a frame at 60 Hz.
  static let jumpThreshold = 20.0
  /// Movement back against the way it was going, beyond noise.
  static let reversalThreshold = 0.75
  /// A landing this far off its thumbnail shows as a jump.
  static let landingTolerance = 0.5

  static func findings(_ samples: [PhotoFlightSample]) -> [MotionFinding] {
    var findings: [MotionFinding] = []
    let flights = Dictionary(grouping: samples, by: \.flight)
    for (id, track) in flights.sorted(by: { $0.key < $1.key }) {
      let track = track.sorted { $0.time < $1.time }
      func add(_ kind: MotionFinding.Kind, _ sample: PhotoFlightSample, _ detail: String, magnitude: Double? = nil) {
        findings.append(MotionFinding(kind: kind, frame: 0, time: Int(sample.time), rows: [id], detail: detail, magnitudePt: magnitude))
      }
      guard let start = track.first(where: { $0.phase == .start }) else {
        if let first = track.first { add(.popIn, first, "drawn with no start on its tile") }
        continue
      }
      let drawn = track.filter { $0.phase == .fly || $0.phase == .land || $0.phase == .leave }
      if let first = drawn.first {
        let gap = max(abs(first.x - start.x), abs(first.y - start.y), abs(first.side - start.side))
        // The canvas draws it on its tile as it launches; its first step
        // from rest is small, so anything past a jump's worth is a pop.
        if gap > jumpThreshold, first.alpha > 0.05 {
          add(.popIn, first, String(format: "first frame %.1f pt from its tile", gap), magnitude: gap)
        }
      }
      // Steps, per display callback.
      var lastStep: (x: Double, y: Double, side: Double)?
      var axes = (x: Axis(), y: Axis(), side: Axis())
      for (previous, sample) in zip(drawn, drawn.dropFirst()) where sample.phase == .fly || sample.phase == .land {
        let n = max(sample.stepDuration * 60, 0.01)
        if sample.frames > 2 {
          add(.hitch, sample, "\(sample.frames) display frames between samples")
        }
        let step = (x: (sample.x - previous.x) / n, y: (sample.y - previous.y) / n, side: (sample.side - previous.side) / n)
        if let last = lastStep {
          let change = max(abs(step.x - last.x), abs(step.y - last.y), abs(step.side - last.side))
          if change > jumpThreshold {
            add(.snap, sample, String(format: "step changed %.1f pt in one frame", change), magnitude: change)
          }
        }
        lastStep = step
        for (name, delta, back) in [
          ("x", sample.x - previous.x, axes.x.turn(sample.x - previous.x, retargets: sample.retargets)),
          // A slot only ever moves sideways (the row reflowing); a flight
          // turning back up or down is always a dip, retargeted or not.
          ("y", sample.y - previous.y, axes.y.turn(sample.y - previous.y, retargets: 0)),
          ("size", sample.side - previous.side, axes.side.turn(sample.side - previous.side, retargets: sample.retargets)),
        ] {
          guard let back else { continue }
          add(.reversal, sample, String(format: "%@ turned back %.1f pt (last step %+.2f)", name, back, delta), magnitude: back)
        }
      }
      if let land = track.last(where: { $0.phase == .land }) {
        if let slot = land.slot, slot.count == 4 {
          let miss = max(abs(land.x - slot[0]), abs(land.y - slot[1]), abs(land.side - slot[2]))
          if miss > landingTolerance {
            add(.landingMiss, land, String(format: "landed %.1f pt off its thumbnail", miss), magnitude: miss)
          }
        }
      } else if let last = drawn.last, last.alpha > 0.05 {
        add(.popOut, last, String(format: "gone at alpha %.2f without landing", last.alpha), magnitude: last.side)
      }
    }
    return findings
  }
}

/// Records a batch of flights frame by frame, audits it when they've all
/// landed, and hands any finding to Motion Watch (and, in DEBUG lab runs,
/// the trace UI tests read).
@MainActor
final class PhotoFlightRecorder {
  static var isListening: Bool {
    #if DEBUG
    if PhotoFlightTrace.isEnabled { return true }
    #endif
    return MotionWatch.shared.isActive
  }

  private let began = CACurrentMediaTime()
  private var samples: [PhotoFlightSample] = []
  private var landings: [(photo: String, rect: CGRect, index: Int?)] = []

  private func sample(_ flight: PhotoFlights.Flight, _ phase: PhotoFlightSample.Phase, frames: Int = 1, stepDuration: Double = 1.0 / 60, slot: CGRect? = nil) -> PhotoFlightSample {
    let rect = phase == .start ? flight.source.frame : flight.rect
    return PhotoFlightSample(
      flight: flight.id.uuidString, phase: phase, time: (CACurrentMediaTime() - began) * 1000, frames: frames, stepDuration: stepDuration,
      x: rect.midX, y: rect.midY, side: rect.width,
      alpha: phase == .start ? 1 : flight.opacity, retargets: flight.retargets,
      slot: slot.map { [$0.midX, $0.midY, $0.width, $0.height] }, targetY: flight.target.map { Double($0.midY) }
    )
  }

  func started(_ flight: PhotoFlights.Flight) {
    samples.append(sample(flight, .start))
  }

  func frame(_ flights: [PhotoFlights.Flight], frames: Int, stepDuration: Double) {
    guard samples.count < 6_000 else { return }
    for flight in flights {
      switch flight.state {
      case .flying: samples.append(sample(flight, .fly, frames: frames, stepDuration: stepDuration))
      case .leaving: samples.append(sample(flight, .leave, frames: frames, stepDuration: stepDuration))
      case .landed, .done: break
      }
    }
  }

  func landed(_ flight: PhotoFlights.Flight, slot: CGRect, index: Int?, stepDuration: Double) {
    samples.append(sample(flight, .land, stepDuration: stepDuration, slot: slot))
    landings.append((flight.photo, flight.rect, index))
  }

  func finish() {
    let findings = PhotoFlightAudit.findings(samples)
    MotionWatch.shared.record(findings, kind: "photo-flight")
    #if DEBUG
    PhotoFlightTrace.publish(samples: samples, landings: landings, findings: findings)
    #endif
  }
}

#if DEBUG
/// `-lab-glass-trace`: the last batch of flights, audited, for UI tests
/// (`photo-flight-trace`):
/// `batch=1 flights=2 frames=71 findings=0|land 0: x,y,w,h|…|<finding>…`.
@MainActor
enum PhotoFlightTrace {
  static var isEnabled: Bool { ComposerMorphTrace.isEnabled }
  private(set) static var summary = ""
  private static var batch = 0

  static func publish(samples: [PhotoFlightSample], landings: [(photo: String, rect: CGRect, index: Int?)], findings: [MotionFinding]) {
    batch += 1
    let flown = Set(samples.map(\.flight)).count
    let frames = samples.filter { $0.phase == .fly }.count
    let lands = landings.sorted { ($0.index ?? 99) < ($1.index ?? 99) }.map {
      String(format: "land %d: %.1f,%.1f,%.1f,%.1f", $0.index ?? -1, $0.rect.minX, $0.rect.minY, $0.rect.width, $0.rect.height)
    }
    let header = "batch=\(batch) flights=\(flown) frames=\(frames) findings=\(findings.filter(\.kind.isError).count)"
    // The first flight's centre and aim each frame: `ms:y/aimed-y`.
    let first = samples.first?.flight
    let path = "path: " + samples.filter { $0.flight == first }.map { String(format: "%.0f:%.0f/%.0f", $0.time, $0.y, $0.targetY ?? -1) }.joined(separator: " ")
    summary = ([header] + lands + findings.map(\.description) + [path]).joined(separator: "|")
  }
}

/// The trace as an accessibility value, refreshed when the flights land.
struct PhotoFlightTraceProbe: View {
  let flights: PhotoFlights
  @State private var value = ""

  var body: some View {
    if PhotoFlightTrace.isEnabled {
      Color.clear
        .frame(width: 1, height: 1)
        .accessibilityElement()
        .accessibilityIdentifier("photo-flight-trace")
        .accessibilityValue(value)
        .onAppear { PlusInteractionTrace.install() }
        .task(id: flights.isFlying) {
          guard !flights.isFlying else { return }
          try? await Task.sleep(for: .milliseconds(120))
          value = PhotoFlightTrace.summary
        }
    }
  }
}
#endif
