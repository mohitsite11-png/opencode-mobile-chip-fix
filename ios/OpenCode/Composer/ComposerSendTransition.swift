import SwiftUI
import UIKit

/// The composer's text handed off to its bubble. The real text stays owned
/// by the composer and the transcript; these snapshots exist only for the
/// animation. Sends never wait for each other, so flights overlap: each one
/// owns its snapshots, keyed by the message it lands on, and preparing the
/// next send never touches one already in the air.
@MainActor
final class ComposerSendTransition {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  weak var input: UITextView?
  let images = SentImageFlight()
  /// The next send's words, snapshotted as they leave the composer.
  private var prepared: UIView?
  /// Whether `prepared` is the composer's own pixels, not words laid out
  /// again where it was (a lab mark tells the two apart).
  private var preparedFromComposer = false
  private(set) var flights: [String: Flight] = [:]
  var isPrepared: Bool { prepared != nil || images.preparedSnapshot != nil }
  /// The next send's snapshot, to name it later in `dissolvePrepared(_:)`.
  var preparedSnapshot: UIView? { prepared ?? images.preparedSnapshot }

  struct Flight {
    var source: UIView
    var landing: UIView
    /// What the row shows above its bubble (a steering message's label): it
    /// settles in over the flight's last stretch, so it never pops in when
    /// the row's own content shows at the landing.
    var chrome: UIView?
    var chromeOffset: CGPoint = .zero
    /// What the message itself shows above its bubble (a sent image).
    var attachments: UIView?
    var attachmentsOffset: CGPoint = .zero
    /// `-lab-promotion-trace`: per frame `[ms, progress, bubbleY, bubbleAlpha,
    /// attachmentsY, attachmentsAlpha, destinationY, lift]`, posted as it lands.
    var trace: [[Double]] = []
    var startedAt: CFTimeInterval = CACurrentMediaTime()
    var origin: CGRect
    var destination: CGRect
    weak var hiddenContent: UIView?
  }

  func prepare(reduceMotion: Bool, attachments: [OpenCodeOutgoingAttachment] = []) {
    cancelPrepared()
    images.prepare(attachments, reduceMotion: reduceMotion)
    guard !reduceMotion, let input, !input.text.isEmpty, let window = input.window else { return }
    input.layoutManager.ensureLayout(for: input.textContainer)
    let textBounds = input.layoutManager.usedRect(for: input.textContainer)
      .offsetBy(dx: input.textContainerInset.left, dy: input.textContainerInset.top)
      .intersection(input.bounds)
    guard !textBounds.isEmpty,
          let snapshot = input.resizableSnapshotView(from: textBounds, afterScreenUpdates: false, withCapInsets: .zero)
    else { return }
    Self.installSnapshot(snapshot, frame: input.convert(textBounds, to: window), in: window)
    prepared = snapshot
    preparedFromComposer = true
  }

  /// A send the composer didn't snapshot as it left: its words laid out as
  /// the composer lays them out, starting where the field (or the dictation
  /// bar in its place) sits.
  func prepare(text: String, from composer: CGRect, in window: UIView) {
    cancelPrepared()
    let label = UILabel()
    label.text = text
    label.font = .preferredFont(forTextStyle: .body)
    label.adjustsFontForContentSizeCategory = true
    label.textColor = .label
    label.numberOfLines = 4
    label.lineBreakMode = .byTruncatingTail
    let inset = TranscriptMetrics.contentGutter
    let size = label.sizeThatFits(CGSize(width: max(composer.width - inset * 2, 40), height: .greatestFiniteMagnitude))
    // The field's first line: the capsule's top when it's tall, its middle when it's one row.
    let top = min(composer.minY + ComposerTextInput.expandedTopInset, composer.midY - size.height / 2)
    Self.installSnapshot(label, frame: CGRect(x: composer.minX + inset, y: top, width: size.width, height: size.height), in: window)
    prepared = label
    preparedFromComposer = false
  }

  /// Starts the prepared send's flight into `cell`'s bubble for `itemID`.
  /// The caller steps it every frame, so it lands wherever the list has
  /// carried the bubble.
  func beginLanding(in cell: UICollectionViewCell, itemID: String) -> Bool {
    let imageLanding = images.begin(in: cell, itemID: itemID)
    // Snapshot the row while visible; both coordinators hide it after capture.
    if imageLanding { cell.contentView.alpha = 1 }
    guard let source = prepared, let window = source.superview,
          let marker = cell.sendLandingMarker(itemID: itemID), marker.window === window,
          let snapshot = cell.resizableSnapshotView(
            from: marker.convert(marker.bounds, to: cell), afterScreenUpdates: true, withCapInsets: .zero
           ) else {
      if imageLanding {
        images.carryRemainder(in: cell, itemID: itemID)
        cell.contentView.alpha = 0
      }
      return imageLanding
    }
    if let previous = flights.removeValue(forKey: itemID) { Self.remove(previous) }
    prepared = nil
    let origin = source.frame
    Self.installSnapshot(
      snapshot,
      frame: origin.insetBy(dx: -TranscriptMetrics.contentGutter, dy: -TranscriptMetrics.bubbleVertical),
      alpha: 0,
      in: window
    )
    var flight = Flight(source: source, landing: snapshot, origin: origin, destination: marker.convert(marker.bounds, to: window))
    let bubble = marker.convert(marker.bounds, to: cell)
    // What sits above the bubble in the message itself (a sent image) flies
    // with it, as the row draws it: pending dim included, nothing added.
    var labelBottom = bubble.minY
    if let surfaces = cell.sendLandingMarker(itemID: itemID + SendLandingProbe.surfacesSuffix), surfaces.window === window {
      let top = surfaces.convert(surfaces.bounds, to: cell).minY
      if top < bubble.minY - 1 {
        labelBottom = max(0, top)
        let band = CGRect(x: 0, y: labelBottom, width: cell.bounds.width, height: bubble.minY - labelBottom)
        if let attachments = cell.resizableSnapshotView(from: band, afterScreenUpdates: false, withCapInsets: .zero) {
          flight.attachmentsOffset = CGPoint(x: band.minX - bubble.minX, y: band.minY - bubble.minY)
          Self.installSnapshot(
            attachments, frame: CGRect(origin: Self.attachmentsOrigin(flight), size: band.size), alpha: 0, in: window
          )
          flight.attachments = attachments
          images.maskImages(in: attachments, band: band, cell: cell, itemID: itemID)
        }
      }
    }
    // Above that, where a steering row's label sits (a plain row has only its inset there).
    let above = CGRect(x: 0, y: 0, width: cell.bounds.width, height: labelBottom)
    if above.height > 1, let label = cell.resizableSnapshotView(from: above, afterScreenUpdates: false, withCapInsets: .zero) {
      flight.chromeOffset = CGPoint(x: above.minX - bubble.minX, y: above.minY - bubble.minY)
      Self.installSnapshot(label, frame: CGRect(origin: Self.chromeOrigin(flight, progress: 0), size: above.size), alpha: 0, in: window)
      flight.chrome = label
    }
    Self.hide(cell.contentView, in: &flight)
    flights[itemID] = flight
    LabMarks.mark("send_flight_started", values: ["composer": preparedFromComposer ? 1 : 0])
    return true
  }

  /// One frame of `itemID`'s flight at `progress` (0...1) toward the bubble's
  /// current place in `cell`; a missing cell keeps the last known place.
  /// `lift` raises the aim of everything in the flight (words, bubble,
  /// attachments, label, photos) together, by `SendLift`. `frameTime` stamps
  /// the trace with the frame being drawn (the link's target timestamp), not
  /// when a late callback happened to run.
  func stepLanding(
    itemID: String, in cell: UICollectionViewCell?, progress: CGFloat, lift: CGFloat = 0, frameTime: CFTimeInterval = CACurrentMediaTime()
  ) {
    guard var flight = flights[itemID], let window = flight.source.superview else {
      images.step(itemID, in: cell, progress: progress)
      return
    }
    if let cell, let marker = cell.sendLandingMarker(itemID: itemID), marker.window === window {
      flight.destination = SentImageFlight.visibleFrame(marker, in: window)
      // Every frame: a reconfigured cell shows its content again.
      Self.hide(cell.contentView, in: &flight)
    }
    let text = flight.destination.insetBy(dx: TranscriptMetrics.contentGutter, dy: TranscriptMetrics.bubbleVertical)
    images.step(itemID, in: cell, progress: progress, lift: lift)
    flight.source.frame = Self.interpolate(flight.origin, text.offsetBy(dx: 0, dy: -lift), progress)
    flight.source.alpha = 1 - progress
    flight.landing.frame = Self.interpolate(
      flight.origin.insetBy(dx: -TranscriptMetrics.contentGutter, dy: -TranscriptMetrics.bubbleVertical),
      flight.destination.offsetBy(dx: 0, dy: -lift),
      progress
    )
    flight.landing.alpha = progress
    if let chrome = flight.chrome {
      chrome.frame.origin = Self.chromeOrigin(flight, progress: progress, lift: lift)
      chrome.alpha = Self.chromeProgress(progress)
    }
    if let attachments = flight.attachments {
      attachments.frame.origin = Self.attachmentsOrigin(flight, lift: lift)
      attachments.alpha = progress
    }
#if DEBUG
    if Self.tracesFlights {
      flight.trace.append([
        ((frameTime - flight.startedAt) * 1000).rounded(), Double(progress),
        Double(flight.landing.frame.minY), Double(flight.landing.alpha),
        Double(flight.attachments?.frame.minY ?? -1), Double(flight.attachments?.alpha ?? -1),
        Double(flight.destination.minY), Double(lift),
      ])
    }
#endif
    flights[itemID] = flight
  }

  /// A sent image rides on top of the bubble's landing place, with it.
  static func attachmentsOrigin(_ flight: Flight, lift: CGFloat = 0) -> CGPoint {
    CGPoint(x: flight.destination.minX + flight.attachmentsOffset.x, y: flight.destination.minY + flight.attachmentsOffset.y - lift)
  }

  /// The label fades and settles down into place over the flight's last
  /// half, finishing with it, so it lands with the bubble.
  private static func chromeProgress(_ progress: CGFloat) -> CGFloat {
    let t = min(1, max(0, (progress - 0.5) / 0.5))
    return t * t * (3 - 2 * t)
  }

  static func chromeOrigin(_ flight: Flight, progress: CGFloat, lift: CGFloat = 0) -> CGPoint {
    let rise = PromotionMotion.labelRise * (1 - chromeProgress(progress))
    return CGPoint(x: flight.destination.minX + flight.chromeOffset.x, y: flight.destination.minY + flight.chromeOffset.y - rise - lift)
  }

  /// A queued send: the composer's text shrinks into the queued pill, or
  /// toward where it appears, trailing the row above the composer.
  func flyIntoPill(_ pill: CGRect?) {
    images.dissolvePrepared(images.preparedSnapshot)
    guard let source = prepared, let window = source.superview else { return }
    prepared = nil
    let origin = source.frame
    let target = pill ?? CGRect(x: window.bounds.maxX - 20 - 110, y: origin.minY - 56, width: 110, height: 34)
    LabMarks.mark("send_flight_started", values: ["composer": preparedFromComposer ? 1 : 0])
    Self.animateIntoPill(source, pill: target, duration: Motion.flight.curve().duration, heightScale: 0.6) {
      LabMarks.mark("send_flight_finished")
    }
  }

  /// Lands `itemID`'s flight now: its row shows again where it is.
  func finishLanding(itemID: String) {
    images.finish(itemID)
    guard let flight = flights.removeValue(forKey: itemID) else { return }
    Self.remove(flight)
    LabMarks.mark("send_flight_finished")
#if DEBUG
    if Self.tracesFlights, !flight.trace.isEmpty { LabMarks.sendFlightTrace(frames: flight.trace) }
#endif
  }

  /// A reloaded row can move the bubble into a new cell mid-flight; a
  /// reconfigured one shows its content again. Hidden every frame.
  private static func hide(_ content: UIView, in flight: inout Flight) {
    if flight.hiddenContent !== content {
      flight.hiddenContent?.alpha = 1
      flight.hiddenContent = content
    }
    content.alpha = 0
  }

#if DEBUG
  private static let tracesFlights = ProcessInfo.processInfo.arguments.contains("-lab-promotion-trace")
#endif

  private static func remove(_ flight: Flight) {
    flight.hiddenContent?.alpha = 1
    flight.source.removeFromSuperview()
    flight.landing.removeFromSuperview()
    flight.chrome?.removeFromSuperview()
    flight.attachments?.removeFromSuperview()
  }

  /// Fades a send's snapshot out where it is: a send that doesn't fly. Only
  /// while it's still the prepared one: a later send may have replaced it.
  func dissolvePrepared(_ snapshot: UIView?) {
    guard let snapshot else { return }
    if prepared === snapshot { images.dissolvePrepared(images.preparedSnapshot) }
    else { images.dissolvePrepared(snapshot) }
    guard let source = prepared, source === snapshot else { return }
    prepared = nil
    Motion.microOut.animate(reduceMotion: false) {
      source.alpha = 0
    } completion: { _ in
      source.removeFromSuperview()
    }
  }

  /// Drops the next send's snapshot; flights in the air carry on.
  func cancelPrepared() {
    images.cancelPrepared()
    prepared?.removeFromSuperview()
    prepared = nil
  }

  /// Everything, flights included (the screen is going away).
  func cancel() {
    images.cancel()
    cancelPrepared()
    for flight in flights.values { Self.remove(flight) }
    flights = [:]
  }
}

struct SendLandingProbe: UIViewRepresentable {
  /// Marks where a message's surfaces start (`itemID` + this).
  static let surfacesSuffix = "#surfaces"
  /// Marks a pending label above a message (`itemID` + this).
  static let labelSuffix = "#label"
  var itemID: String
  func makeUIView(context: Context) -> SendLandingMarker {
    let view = SendLandingMarker()
    view.isUserInteractionEnabled = false
    return view
  }
  func updateUIView(_ view: SendLandingMarker, context: Context) { view.itemID = itemID }
}

final class SendLandingMarker: UIView {
  var itemID = ""
}

extension UIView {
  /// The first send landing marker under this view, whatever its message.
  var anySendLandingMarker: SendLandingMarker? {
    if let marker = self as? SendLandingMarker, !marker.itemID.contains("#") { return marker }
    for child in subviews {
      if let marker = child.anySendLandingMarker { return marker }
    }
    return nil
  }

  func sendLandingMarker(itemID: String) -> SendLandingMarker? {
    if let marker = self as? SendLandingMarker, marker.itemID == itemID { return marker }
    for child in subviews {
      if let marker = child.sendLandingMarker(itemID: itemID) { return marker }
    }
    return nil
  }
}
