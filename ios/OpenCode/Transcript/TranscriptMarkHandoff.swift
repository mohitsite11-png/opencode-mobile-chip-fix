import UIKit

/// One opacity-only hand-off. Content lays out immediately under the leaving mark,
/// holds until its minimum display time, then both fade in the same transaction.
/// No masks, transforms, row relayout or special Reduce Motion path.
@MainActor
final class TranscriptMarkHandoff {
  static let key = "mark.handoff"
  private let picture: UIView
  private let pictureOwner: AnyObject
  private weak var collectionView: UICollectionView?
  private(set) var isFinished = false
  /// When it began, in real time (`CACurrentMediaTime()`), so the touch net's
  /// deadline runs from here rather than from when it first noticed it.
  let startedAt: TimeInterval
  var onFinish: (() -> Void)?
  private var deadline: Task<Void, Never>?

  init(
    picture: UIView, owner: AnyObject, frame: CGRect, collectionView: UICollectionView,
    hold: Double, clock: any Clock<Duration> = ContinuousClock(),
    timeScale: AnimationTimeScale = .shared, startedAt: TimeInterval = CACurrentMediaTime()
  ) {
    self.startedAt = startedAt
    self.picture = picture
    self.pictureOwner = owner
    self.collectionView = collectionView
    picture.isUserInteractionEnabled = false
    picture.accessibilityElementsHidden = true
    if let host = collectionView.superview {
      picture.frame = collectionView.convert(frame, to: host)
      host.insertSubview(picture, aboveSubview: collectionView)
    } else {
      picture.frame = frame
      collectionView.addSubview(picture)
    }
    // Hidden content must not take taps or VoiceOver focus during the hold.
    collectionView.isUserInteractionEnabled = false
    collectionView.accessibilityElementsHidden = true
    // Replace, never sequence: the content arrives on `Motion.swap` on the
    // frame the mark starts leaving on its quicker exit.
    let duration = Motion.swapInDuration.value
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    CATransaction.setCompletionBlock { [weak self] in self?.finish() }
    picture.layer.opacity = 0
    picture.layer.add(Self.held(Motion.swap.caFade(from: 1, to: 0, .exit, reduceMotion: false), hold: hold), forKey: Self.key)
    collectionView.layer.add(Self.held(Motion.swap.caFade(from: 0, to: 1, reduceMotion: false), hold: hold), forKey: Self.key)
    CATransaction.commit()
    // Interaction must not depend on a render-server completion. A suspended
    // layer or interrupted transaction can outlive the short visual hand-off.
    // Budget the full supported tuning range in wall time, including slow-mo.
    let deadlineSeconds = timeScale.wallSeconds(forVirtual: max(hold + duration, Self.maximumDuration)) + 0.1
    deadline = Task { @MainActor [weak self] in
      guard !Task.isCancelled else { return }
      do { try await clock.sleep(for: .seconds(deadlineSeconds)) }
      catch { return }
      guard let self, !isFinished else { return }
      AppLog.app.error("transcript_handoff_deadline restoring interaction")
      finish()
    }
    MarkHandoffTrace.record("begin fade holdMs\(Int(hold * 1000)) fadeMs\(Int(duration * 1000))", in: collectionView.window)
  }

  /// The longest a hand-off can take: its longest supported hold and fade.
  nonisolated static var maximumDuration: TimeInterval {
    (MarkLoadingTunables.minimumTime.range?.upperBound ?? 1) + (Motion.swapInDuration.range?.upperBound ?? 0.5)
  }

  /// `fade`, starting once `hold` has passed and drawing its start until then.
  private static func held(_ fade: CABasicAnimation, hold: Double) -> CAAnimationGroup {
    fade.beginTime = hold
    fade.fillMode = .backwards
    let group = CAAnimationGroup()
    group.animations = [fade]
    group.duration = hold + fade.duration
    return group
  }

  /// Session changes remove the old presentation immediately, including during a hold.
  func cancel() { finish() }

  private func finish() {
    guard !isFinished else { return }
    isFinished = true
    deadline?.cancel()
    deadline = nil
    picture.layer.removeAnimation(forKey: Self.key)
    picture.removeFromSuperview()
    collectionView?.layer.removeAnimation(forKey: Self.key)
    collectionView?.isUserInteractionEnabled = true
    collectionView?.accessibilityElementsHidden = false
    MarkHandoffTrace.record("end fade", in: collectionView?.window)
    onFinish?()
  }
}

/// `-lab-mark-handoff-trace`: content-free presentation events for lab proof.
@MainActor
enum MarkHandoffTrace {
#if DEBUG
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-mark-handoff-trace")
  private static var events: [String] = [] {
    didSet { trace.value = events.joined(separator: " ") }
  }
  private static var trace = LabTraceWindow(identifier: "mark-handoff-trace", label: "Mark hand-off trace")
#endif

  static func record(_ event: @autoclosure () -> String, in appWindow: UIWindow?) {
#if DEBUG
    guard isEnabled else { return }
    trace.install(in: appWindow, initialValue: events.joined(separator: " "))
    events.append(event())
#endif
  }
}
