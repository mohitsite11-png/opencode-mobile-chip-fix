import UIKit

nonisolated extension TranscriptTunables {
  static let sendBubbleWaitMax = Tunable<Double>("transcript.send.bubbleWaitMax", "Hold over low bubble (s)", default: 0.3, in: 0...0.8, step: 0.02)
  static let sendLiftSoftness = Tunable<Double>("transcript.send.liftSoftness", "Lift softness (pt)", default: 24, in: 0...40, step: 1)
}

/// How far a send's words aim above their bubble while it is still below
/// them (a time stamp laid out above it pushes it there), so they never dip
/// toward the composer. The lift is a smooth function of how far the bubble
/// is below (a softened `max(0, gap)`), so as the list carries the bubble
/// past the words they take up its motion without a corner in their speed.
/// It holds only a bubble that starts below, never follows one back down,
/// and lets go smoothly when its time is up or something else moves the list.
struct SendLift: Equatable {
  enum Phase: Equatable { case pending, holding, releasing(since: CFTimeInterval), off }
  private(set) var phase: Phase
  /// The furthest the bubble has risen: one moving back down never holds
  /// the words again.
  private(set) var lowestGap: CGFloat = 0
  private(set) var value: CGFloat = 0

  init(enabled: Bool = true) { phase = enabled ? .pending : .off }

  /// Whether the words are visibly lifted, which keeps the flight open.
  var isLifting: Bool { value > 0.5 }

  /// `max(0, gap)`, rounded off over about `softness` points either side.
  static func softened(_ gap: CGFloat, softness: CGFloat) -> CGFloat {
    guard softness > 0.5 else { return max(0, gap) }
    let x = Double(gap / softness)
    return softness * CGFloat(max(0, x) + log1p(exp(-abs(x))))
  }

  /// The lift for the frame `elapsed` seconds into the flight, given how far
  /// the bubble's top is below the words' (nil while it's off screen).
  mutating func step(gap: CGFloat?, elapsed: CFTimeInterval, interrupted: Bool, hold: CFTimeInterval, softness: CGFloat) -> CGFloat {
    if phase == .pending {
      guard let gap, gap > 0.5, hold > 0 else { phase = .off; value = 0; return 0 }
      phase = .holding
      lowestGap = gap
    }
    guard phase != .off else { value = 0; return 0 }
    let gap = gap ?? lowestGap
    if phase == .holding, interrupted || gap > lowestGap + 0.5 || elapsed >= hold {
      phase = .releasing(since: elapsed)
    }
    lowestGap = min(lowestGap, gap)
    var weight: CGFloat = 1
    if case let .releasing(since) = phase {
      let t = CGFloat(min(1, max(0, (elapsed - since) / (hold / 2))))
      weight = 1 - t * t * (3 - 2 * t)
    }
    value = Self.softened(lowestGap, softness: softness) * weight
    // Risen well past the words, or let go: off for good.
    if value < 0.05 { phase = .off; value = 0 }
    return value
  }
}

extension TranscriptListViewController {
  /// A sent message's flight from the composer into its bubble, driven by the
  /// motion link so it lands on the bubble wherever the follower has carried it.
  struct SendFlight {
    /// About 0.45 s, like the send animation it replaces.
    static var omega: Double { TranscriptTunables.sendFlightOmega.value / slowmo }
    /// The flight's length as a spring's perceptual duration (`2π / ω`), for
    /// what lands with it (a sent message's time stamp).
    static var duration: CFTimeInterval { 2 * .pi / max(omega, 0.01) }
#if DEBUG
    /// `-lab-send-flight-slowmo N` slows every send flight N times, so a lab
    /// test can act while one is in the air.
    static let slowmo = max(1, UserDefaults.standard.double(forKey: "lab-send-flight-slowmo"))
#else
    static let slowmo = 1.0
#endif
    var item: ItemID
    /// The message ID its bubble's landing marker carries.
    var itemID: String
    var start: CFTimeInterval = 0
    var capturedOmega: Double = Self.omega
    var landedFrame = false
    /// Off under Reduce Motion.
    var lift = SendLift()
    var timeout: CFTimeInterval { max(0.8 * Self.slowmo, 8.0 / max(1, capturedOmega), Self.maximumHold * 1.5 + 0.1) }
    /// A bubble that starts below the words would pull them down toward the
    /// composer before the list carries it up. For up to this long they aim
    /// no lower than they left (`SendLift`), then let go over half as long
    /// again. The spring runs from the first frame all the same, so they rise
    /// with the bubble as soon as it passes them.
    static var maximumHold: CFTimeInterval { TranscriptTunables.sendBubbleWaitMax.value * slowmo }

    /// The spring's progress and the words' lift for the frame at
    /// `targetTimestamp`, given the bubble's `gap` below the words and
    /// whether something else is moving the list; nil once landed.
    mutating func step(
      timestamp: CFTimeInterval, targetTimestamp: CFTimeInterval, gap: CGFloat? = nil, interrupted: Bool = false
    ) -> (progress: CGFloat, lift: CGFloat)? {
      if start == 0 { start = AnimationTimeScale.shared.now(at: timestamp) }
      let elapsed = max(0, AnimationTimeScale.shared.now(at: targetTimestamp) - start)
      let progress = 1 - (1 + capturedOmega * elapsed) * exp(-capturedOmega * elapsed)
      let raised = lift.step(
        gap: gap, elapsed: elapsed, interrupted: interrupted, hold: Self.maximumHold,
        softness: CGFloat(TranscriptTunables.sendLiftSoftness.value)
      )
      guard progress < 0.995 || lift.isLifting, elapsed < timeout else { return nil }
      return (CGFloat(progress), raised)
    }
  }


  /// A steering message moved to the queue: a snapshot of its row shrinks
  /// down into the queued pill above the composer while the row's own cell,
  /// hidden, leaves with the list's animated update.
  func flyIntoQueuedPill(_ item: ItemID) {
    // Mid-flight from the composer, it lands first so the snapshot has it.
    finishSendFlight(item)
    guard let window = view.window, let cell = visibleCell(for: item),
          let snapshot = cell.contentView.snapshotView(afterScreenUpdates: false) else { return }
    let origin = cell.contentView.convert(cell.contentView.bounds, to: window)
    ComposerSendTransition.installSnapshot(snapshot, frame: origin, in: window)
    cell.contentView.alpha = 0
    demotedCells.append(cell)
    // The pill trails the row just inside the transcript's bottom inset;
    // until it has appeared, aim there.
    let pill = scrollEdgeBridge.queuedPillFrame ?? {
      let corner = collectionView.convert(
        CGPoint(x: collectionView.bounds.maxX, y: collectionView.bounds.maxY - collectionView.adjustedContentInset.bottom), to: window
      )
      return CGRect(x: corner.x - 20 - 110, y: corner.y + 5, width: 110, height: 34)
    }()
    ComposerSendTransition.animateIntoPill(
      snapshot,
      pill: pill,
      duration: Motion.flight.curve().duration,
      options: [.allowUserInteraction, .beginFromCurrentState]
    ) { [weak self] in
      self?.releaseDemotedCell(cell)
    }
  }


  /// `update(configuration:)` runs inside SwiftUI's `updateUIViewController`.
  /// Starting the flight there snapshots the new bubble with
  /// `afterScreenUpdates: true`, which commits the screen and lays out the
  /// hosting views SwiftUI is still updating: AttributeGraph aborts (#40).
  /// The flight starts on the next turn of the main queue instead, after the
  /// update; until then the new bubble stays hidden, so no frame shows it
  /// next to the text that is about to fly into it.
  func scheduleSendLanding(stableID: String?, generation: Int, flies: Bool) {
    // Hidden whether it flies or fades in: a reader just above the end has
    // it on screen, and its entrance only starts on the next turn.
    let hidden = hideSentBubble(stableID: stableID)
    // The time stamp a first message of the day brings stays hidden with it,
    // then settles in as the bubble lands.
    let stamp = reduceMotion ? nil : sentStamp(stableID: stableID)
    let hiddenStamp = stamp.flatMap { visibleCell(for: $0) }?.contentView
    hiddenStamp?.alpha = 0
    let snapshot = scrollEdgeBridge.sendTransition.preparedSnapshot
    let sessionID = configuration.sessionID
#if DEBUG
    if let stableID { SentRowTrace.start(self, item: .message(stableID)) }
#endif
    DispatchQueue.main.async { [weak self] in
      hidden?.alpha = 1
      hiddenStamp?.alpha = 1
      // A draft that became its session meanwhile is the same transcript.
      guard let self, self.configuration.sessionID == sessionID || (sessionID == nil && self.configuration.sessionID != nil),
            self.configuration.sendGeneration == generation else {
        // Its snapshot fades where it is, unless a later send replaced it.
        self?.scrollEdgeBridge.sendTransition.dissolvePrepared(snapshot)
        return
      }
      self.landSentMessage(stableID: stableID, flies: flies, snapshot: snapshot, stamp: stamp)
    }
  }

  /// The time stamp just above a sent message's bubble, if it has one.
  private func sentStamp(stableID: String?) -> ItemID? {
    guard let stableID, case let .entry(entry, _, _)? = messageRowsByStableID[stableID],
          let promptID = entry.userMessageID else { return nil }
    let id = TranscriptTimeStamps.prefix + promptID
    let item = ItemID.message(entryStableIDs[id] ?? id)
    return dataSource.indexPath(for: item) == nil ? nil : item
  }

  /// Hides a sent bubble that is already on screen and about to be flown
  /// into, without snapshotting it.
  private func hideSentBubble(stableID: String?) -> UIView? {
    guard let stableID, (!reduceMotion || scrollEdgeBridge.sendTransition.images.preparedSnapshot != nil), behavior.mode == .following,
          let indexPath = dataSource.indexPath(for: .message(stableID)),
          let cell = collectionView.cellForItem(at: indexPath) else { return nil }
    cell.contentView.alpha = 0
    return cell.contentView
  }

  /// The composer's text flies into the sent bubble while the follower
  /// glides the list up to it: one motion, because the flight lands on the
  /// bubble wherever the list has carried it this frame. A send from a
  /// browsing reader (`flies` false) doesn't fly: the list is already gliding
  /// back to the end, so the text fades where it was and the bubble fades and
  /// rises in at the end as the glide reaches it.
  private func landSentMessage(stableID: String?, flies: Bool, snapshot: UIView?, stamp: ItemID? = nil) {
    let stamps = stamp.map { [$0] } ?? []
    let transition = scrollEdgeBridge.sendTransition
    let isQueued = configuration.sentItemID.map { configuration.queuedPillTexts[$0] != nil } ?? false
    // Sends the composer couldn't snapshot as they left (dictation's ↑, a
    // send that waited for uploads) fly from the composer's place instead,
    // where the dictation bar was.
    if flies || isQueued, !transition.isPrepared, !reduceMotion, let window = view.window,
       let frame = scrollEdgeBridge.composerFrame, let text = sentText(stableID: stableID) {
      transition.prepare(text: text, from: frame, in: window)
    }
    // A queued send goes into the pill above the composer.
    if isQueued {
      if reduceMotion { transition.cancelPrepared() } else { transition.flyIntoPill(scrollEdgeBridge.queuedPillFrame) }
      return
    }
    let fliesImages = transition.images.preparedSnapshot != nil
    if !flies && !fliesImages {
      transition.dissolvePrepared(snapshot)
      if let stableID, !reduceMotion { beginEntrances(of: [.message(stableID)] + stamps) }
      return
    }
    guard let stableID, let itemID = configuration.sentItemID, transition.isPrepared, (!reduceMotion || fliesImages),
          behavior.mode == .following else {
      if fliesImages { SentImageFlight.probe("land skip=\(configuration.sentItemID == nil ? "noItem" : behavior.mode == .following ? "unprepared" : "notFollowing")") }
      transition.cancelPrepared()
      beginEntrances(of: stamps)
      return
    }
    // Image-only prompts end in a synthetic `-images` item. Landing probes
    // belong to the grouped user message, not to that last transport item.
    let landingID = messageRowsByStableID[stableID].flatMap { Self.userMessage(in: $0)?.id } ?? itemID
    let item = ItemID.message(stableID)
    collectionView.layoutIfNeeded()
    guard let indexPath = dataSource.indexPath(for: item) else {
      if fliesImages { SentImageFlight.probe("land skip=noRow") }
      transition.cancelPrepared()
      beginEntrances(of: stamps)
      return
    }
    var landed = false
    if let cell = collectionView.cellForItem(at: indexPath) {
      landed = transition.beginLanding(in: cell, itemID: landingID)
    } else {
      // The follower has not carried the bubble into view yet (a reader just
      // above the bottom, the keyboard up). Lay it out where the follower
      // will bring it, start the flight there, and put the list back.
      let origin = collectionView.contentOffset.y
      UIView.performWithoutAnimation {
        moveOffset(to: contentOffsetBounds.upperBound)
        collectionView.layoutIfNeeded()
        if let cell = collectionView.cellForItem(at: indexPath) {
          landed = transition.beginLanding(in: cell, itemID: landingID)
        }
        moveOffset(to: origin)
        collectionView.layoutIfNeeded()
      }
    }
    guard landed else {
      if fliesImages { SentImageFlight.probe("land skip=noLanding") }
      // No flight: the bubble enters like any other new row.
      transition.cancelPrepared()
      beginEntrances(of: [item] + stamps)
      return
    }
    beginEntrances(of: stamps, style: .withFlight)
    // Text and images share one clock; 7.43 is the critical spring's 99.5% point.
    let omega = transition.images.isActive
      ? 7.43 / (reduceMotion ? Motion.reducedDuration.value : TranscriptTunables.sendImageDuration.value) / SendFlight.slowmo : SendFlight.omega
    sendFlights[item] = SendFlight(item: item, itemID: landingID, capturedOmega: omega, lift: SendLift(enabled: !reduceMotion))
    startMotionLink()
  }

  /// The words a send shows: its bubble's, or the queued pill's.
  private func sentText(stableID: String?) -> String? {
    if let stableID, let row = messageRowsByStableID[stableID], let text = Self.userMessage(in: row)?.displayText, !text.isEmpty {
      return text
    }
    return configuration.sentItemID.flatMap { configuration.queuedPillTexts[$0] }.flatMap { $0.isEmpty ? nil : $0 }
  }

  func stepSendFlights(timestamp: CFTimeInterval, targetTimestamp: CFTimeInterval) {
    for var flight in sendFlights.values {
      let transition = scrollEdgeBridge.sendTransition
      let cell = visibleCell(for: flight.item)
      let gap = transition.bubbleGap(itemID: flight.itemID, in: cell)
      guard let step = flight.step(timestamp: timestamp, targetTimestamp: targetTimestamp, gap: gap, interrupted: isUserScrolling || sendFlightsInterrupted) else {
        transition.stepLanding(itemID: flight.itemID, in: cell, progress: 1, frameTime: targetTimestamp)
        // Commit one fully landed frame before removing the copy. The old
        // code drew 99.5%, then removed its unseen 100% frame in the same turn.
        let landed = transition.images.isLanded(flight.itemID)
        if flight.landedFrame && landed, transition.images.handOff(flight.itemID) {
          finishSendFlight(flight.item)
        } else { flight.landedFrame = landed; sendFlights[flight.item] = flight }
        continue
      }
      sendFlights[flight.item] = flight
      transition.stepLanding(itemID: flight.itemID, in: cell, progress: step.progress, lift: step.lift, frameTime: targetTimestamp)
    }
    sendFlightsInterrupted = false
  }

  /// Lands `item`'s flight now, if one is in the air.
  func finishSendFlight(_ item: ItemID) {
    guard let flight = sendFlights.removeValue(forKey: item) else { return }
    scrollEdgeBridge.sendTransition.finishLanding(itemID: flight.itemID)
  }

  func finishSendFlights() {
    for item in Array(sendFlights.keys) { finishSendFlight(item) }
  }
}

#if DEBUG
/// `-lab-sent-image-trace`: for 1.4 s after a send, per display frame
/// `[ms, rowBottom, composerTop, composerHeight, targetComposerHeight,
/// placedObstruction, insetBottom]`, the sent row's and the composer's drawn
/// edges in window points, posted as `sent-row-trace`.
@MainActor final class SentRowTrace: NSObject {
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-sent-image-trace")
  private static var window = LabTraceWindow(identifier: "sent-row-trace", label: "Sent row trace")
  private static var current: SentRowTrace?
  private weak var list: TranscriptListViewController?
  private let item: TranscriptListViewController.ItemID
  private var link: CADisplayLink?
  private let started = CACurrentMediaTime()
  private var frames: [[Double]] = []

  static func start(_ list: TranscriptListViewController, item: TranscriptListViewController.ItemID) {
    guard isEnabled else { return }
    current?.link?.invalidate()
    window.install(in: list.view.window)
    window.value = "[]"
    current = SentRowTrace(list: list, item: item)
  }

  private init(list: TranscriptListViewController, item: TranscriptListViewController.ItemID) {
    self.list = list
    self.item = item
    super.init()
    let link = CADisplayLink(target: self, selector: #selector(tick))
    link.add(to: .main, forMode: .common)
    self.link = link
  }

  @objc private func tick() {
    guard let list, let window = list.view.window else { link?.invalidate(); return }
    let ms = (CACurrentMediaTime() - started) * 1000
    let windowLayer = window.layer.presentation() ?? window.layer
    func drawn(_ view: UIView?) -> CGRect? {
      guard let view, view.window === window else { return nil }
      let layer = view.layer.presentation() ?? view.layer
      return layer.convert(layer.bounds, to: windowLayer)
    }
    let row = drawn(list.visibleCell(for: item))?.maxY ?? -1
    let composer = drawn(list.scrollEdgeBridge.composerTopView?.superview)?.minY ?? -1
    frames.append([ms, row, composer, list.composerHeight, list.targetComposerHeight,
                   list.placedComposerObstruction ?? -1, list.collectionView.contentInset.bottom])
    guard ms > 1400 else { return }
    link?.invalidate()
    if let data = try? JSONSerialization.data(withJSONObject: frames) {
      Self.window.value = String(data: data, encoding: .utf8)
    }
  }
}
#endif
