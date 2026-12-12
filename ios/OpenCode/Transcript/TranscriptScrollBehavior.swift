import CoreGraphics

/// Pure decision-maker for transcript scrolling. The UIKit list feeds it
/// events and executes the returned commands; it never touches views.
/// Commands express intent, including whether motion is wanted; the list
/// applies accessibility policy such as Reduce Motion when executing them.
///
/// The reader either follows the bottom, where new content arrives and is
/// followed, or browses, where nothing but their own hand moves the view.
/// Sending a message is the reader's own act: it returns them to the end.
nonisolated struct TranscriptScrollBehavior: Equatable, Sendable {
  enum Mode: Equatable, Sendable {
    case following
    case browsing
  }

  struct Viewport: Equatable, Sendable {
    var offsetY: CGFloat
    var contentHeight: CGFloat
    var visibleHeight: CGFloat
    var trailingSpace: CGFloat
    var canRequestEarlierHistory: Bool
    /// The reader's finger (or its deceleration) owns the list.
    var isUserScrolling = false
  }

  enum Event: Equatable, Sendable {
    case dragBegan(Viewport)
    case userScrolled(Viewport)
    /// A drag or its deceleration came to rest, or an assistive scroll moved
    /// the list. `contentArrived` is content that joined the end meanwhile.
    case userSettled(Viewport, contentArrived: Bool)
    /// The reader asked to leave the bottom (the status bar's scroll to top).
    case userLeftBottom
    case layoutChanged(Viewport)
    /// The list moved the reader with the viewport (space held under the
    /// finger draining as the keyboard leaves): not the reader's own travel.
    case viewportRode(by: CGFloat)
    case contentChanged(anchorDelta: CGFloat, appended: Bool, viewport: Viewport, layoutReady: Bool)
    /// The reader opened or closed a row's disclosure, which stays where it
    /// is. Like coming to rest, they follow only if the end is still in view.
    case disclosureToggled(Viewport)
    case earlierHistoryRequestCompleted
    case jumpToLatestTapped
    /// The reader sent a message from the composer.
    case messageSent
    /// What arrived while the reader was away slides into view (or is put
    /// there): it moves the list, not the follower.
    case revealBegan
    /// The slide came to rest: on the end the reader follows again; at the
    /// New divider they browse from there.
    case revealEnded(atEnd: Bool)
    case sessionChanged
  }

  enum Command: Equatable, Sendable {
    case adjustOffset(by: CGFloat)
    case scrollToBottom(animated: Bool)
    case setTrailingSpace(CGFloat)
    case requestEarlierHistory
    case showJumpButton(Bool)
  }

  /// A drag farther than this from the bottom, or from where a following
  /// reader started it, is the reader leaving the bottom.
  static let leaveDistance: CGFloat = 120
  /// Coming to rest within this of the bottom is following again.
  static let restDistance: CGFloat = 1
  /// While the reader scrolls up, earlier history is asked for this many
  /// screens before the top.
  static let upwardPagingLookahead: CGFloat = 2.5

  private(set) var mode: Mode = .following
  /// Jump to latest's visibility. At rest it matches the mode; under the
  /// reader's hand it leaves the moment they reach the end and returns only
  /// once they're `leaveDistance` from it, so it never flickers at the edge.
  private(set) var showsJumpButton = false
  private var requestedEarlierHistory = false
  /// Put at the New divider with little above it, the reader hasn't asked
  /// for older history: it waits for their own scroll.
  private var holdsEarlierHistory = false
  /// Where a following reader's drag began. Rows arriving under the finger
  /// and space held under it (the keyboard leaving as the drag begins) put
  /// the end farther off without the reader moving, so leaving is measured
  /// from here.
  private var dragStartOffsetY: CGFloat?
  /// What the reader's last scroll event saw, to tell arriving at the end
  /// from passing it on the way up out of held space (where it also reads
  /// as zero).
  private var lastScrolledOffsetY: CGFloat?
  private var lastScrolledDistance: CGFloat?

  mutating func handle(_ event: Event) -> [Command] {
    var commands: [Command] = []
    switch event {
    case let .dragBegan(viewport):
      holdsEarlierHistory = false
      dragStartOffsetY = mode == .following ? viewport.offsetY : nil
      lastScrolledOffsetY = viewport.offsetY
      lastScrolledDistance = Self.distanceFromBottom(viewport)

    case let .userScrolled(viewport):
      // Scrolling up drains the space held under the finger: space the
      // reader no longer stands in shrinks without moving them.
      var viewport = viewport
      let positionFloor = Self.positionFloor(viewport)
      if positionFloor < viewport.trailingSpace {
        viewport.trailingSpace = positionFloor
        commands.append(.setTrailingSpace(positionFloor))
      }
      // Under a following finger only its own travel leaves: rows arriving
      // or a follower still gliding put the end farther off, not the reader.
      let leaving = dragStartOffsetY.map { $0 - viewport.offsetY } ?? Self.distanceFromBottom(viewport)
      if mode == .following, leaving > Self.leaveDistance {
        mode = .browsing
        setJumpButton(true, commands: &commands)
      }
      // Jump to latest answers the hand at once rather than at rest: it
      // leaves as a reader moving toward the end reaches it (or passes it,
      // rubber-banding), and returns once they're well clear of it. Held
      // space reads as the end wherever the reader stands in it, so only the
      // content's own end, reached by moving toward it, hides.
      let distance = Self.distanceFromBottom(viewport)
      let arrived = lastScrolledDistance.map { $0 > Self.restDistance } ?? true
      let towardEnd = lastScrolledOffsetY.map { viewport.offsetY > $0 + 0.5 } ?? true
      let towardTop = lastScrolledOffsetY.map { viewport.offsetY < $0 - 0.5 } ?? false
      lastScrolledOffsetY = viewport.offsetY
      lastScrolledDistance = distance
      if distance <= Self.restDistance, viewport.trailingSpace == 0, arrived || towardEnd {
        setJumpButton(false, commands: &commands)
      } else if mode == .browsing, distance > Self.leaveDistance {
        setJumpButton(true, commands: &commands)
      }
      // Only a browsing reader's way up: a following one nudging the list or
      // bouncing back off the end isn't heading for older history.
      let lookahead = mode == .browsing && towardTop && distance > Self.restDistance ? Self.upwardPagingLookahead : 1
      requestEarlierHistoryIfNeeded(viewport, lookahead: lookahead, commands: &commands)

    case let .userSettled(viewport, contentArrived):
      // Their own scroll, an assistive one included.
      holdsEarlierHistory = false
      // The list lets go of space held under the finger before this, so a
      // reader who came to rest inside it is past the end: at the bottom.
      // A drag that carried the reader up still left it, even if rows
      // arriving meanwhile put the end as far off as before.
      // Without a following drag (an assistive scroll, or a reader already
      // browsing), how far up they rest is their distance from the bottom.
      let travelled = dragStartOffsetY.map { $0 - viewport.offsetY } ?? Self.distanceFromBottom(viewport)
      dragStartOffsetY = nil
      lastScrolledOffsetY = nil
      lastScrolledDistance = nil
      // Only the bottom itself is following: a reader may rest just above it.
      // Content arriving keeps a short drag following.
      let keepsFollowing = travelled <= Self.restDistance || contentArrived && mode == .following
      if Self.distanceFromBottom(viewport) <= Self.restDistance {
        if mode == .browsing {
          mode = .following
          setJumpButton(false, commands: &commands)
        }
        commands.append(.scrollToBottom(animated: false))
      } else if mode == .following, keepsFollowing {
        // Short of an end that moved on (the follower was still gliding to
        // it), a drag that carried the reader nowhere up rides on.
        commands.append(.scrollToBottom(animated: false))
      } else if mode == .following {
        mode = .browsing
        setJumpButton(true, commands: &commands)
      }
      // At rest the button says what the mode is: a browsing reader who
      // touched the end mid-drag and came to rest above it gets it back.
      setJumpButton(mode == .browsing, commands: &commands)
      requestEarlierHistoryIfNeeded(viewport, commands: &commands)

    case .userLeftBottom:
      holdsEarlierHistory = false
      dragStartOffsetY = nil
      lastScrolledOffsetY = nil
      lastScrolledDistance = nil
      mode = .browsing
      setJumpButton(true, commands: &commands)

    case let .viewportRode(delta):
      dragStartOffsetY = dragStartOffsetY.map { $0 + delta }
      lastScrolledOffsetY = lastScrolledOffsetY.map { $0 + delta }

    case let .layoutChanged(viewport):
      if viewport.isUserScrolling {
        // The reader's finger holds the list: the viewport changing under it
        // (the keyboard leaving as the drag begins) must not clamp or
        // rubber-band what they hold. Space holds them, and drains as the
        // keyboard goes, the view riding down with it.
        holdPosition(viewport, commands: &commands)
        requestEarlierHistoryIfNeeded(viewport, commands: &commands)
      } else if mode == .following {
        commands.append(.scrollToBottom(animated: false))
      } else {
        followIfPastTheEnd(viewport, commands: &commands)
        if mode == .browsing {
          requestEarlierHistoryIfNeeded(viewport, commands: &commands)
        }
      }

    case let .contentChanged(anchorDelta, appended, viewport, layoutReady):
      guard layoutReady else { break }
      if anchorDelta != 0 {
        dragStartOffsetY = dragStartOffsetY.map { $0 + anchorDelta }
        lastScrolledOffsetY = lastScrolledOffsetY.map { $0 + anchorDelta }
        commands.append(.adjustOffset(by: anchorDelta))
        if anchorDelta > 0 { requestedEarlierHistory = false }
        if mode == .browsing, !viewport.isUserScrolling {
          var adjusted = viewport
          adjusted.offsetY += anchorDelta
          followIfPastTheEnd(adjusted, commands: &commands)
        }
      } else if viewport.isUserScrolling {
        // Rows arriving under the finger fill the space held there first;
        // rows shrinking under it are held like the viewport changing.
        holdPosition(viewport, commands: &commands)
      } else if mode == .following {
        if appended { commands.append(.scrollToBottom(animated: false)) }
      } else {
        followIfPastTheEnd(viewport, commands: &commands)
      }

    case let .disclosureToggled(viewport):
      let atBottom = Self.distanceFromBottom(viewport) <= Self.restDistance
      if mode == .following, !atBottom {
        holdsEarlierHistory = true
        mode = .browsing
      } else if mode == .browsing, atBottom {
        holdsEarlierHistory = false
        mode = .following
      }
      setJumpButton(mode == .browsing, commands: &commands)

    case .earlierHistoryRequestCompleted:
      // A valid page can fully overlap cached rows, producing no measurable
      // prepend. Completion still re-arms paging so a subsequent viewport
      // event can request the next cursor. Do not request synchronously here:
      // the collection view can still be applying and compensating the page
      // that just completed, so its geometry is not yet a safe trigger.
      requestedEarlierHistory = false

    case .messageSent:
      // Following, the message arrives like any other row. Browsing, the
      // send goes to the end the way Jump to latest does.
      guard mode == .browsing else { break }
      fallthrough

    case .jumpToLatestTapped:
      holdsEarlierHistory = false
      mode = .following
      dragStartOffsetY = nil
      lastScrolledOffsetY = nil
      lastScrolledDistance = nil
      showsJumpButton = false
      commands = [.showJumpButton(false), .scrollToBottom(animated: true)]

    case .revealBegan:
      dragStartOffsetY = nil
      lastScrolledOffsetY = nil
      lastScrolledDistance = nil
      mode = .browsing

    case let .revealEnded(atEnd):
      holdsEarlierHistory = !atEnd
      mode = atEnd ? .following : .browsing
      setJumpButton(!atEnd, commands: &commands)

    case .sessionChanged:
      holdsEarlierHistory = false
      mode = .following
      dragStartOffsetY = nil
      lastScrolledOffsetY = nil
      lastScrolledDistance = nil
      requestedEarlierHistory = false
      showsJumpButton = false
      commands = [.setTrailingSpace(0), .showJumpButton(false)]
    }
    return commands
  }

  private mutating func setJumpButton(_ shows: Bool, commands: inout [Command]) {
    guard shows != showsJumpButton else { return }
    showsJumpButton = shows
    commands.append(.showJumpButton(shows))
  }

  /// `lookahead`: how many screens above the reader an earlier page is asked
  /// for. One at rest; more while the reader scrolls up toward it
  /// (`upwardPagingLookahead`), so the page lands before they reach the top.
  private mutating func requestEarlierHistoryIfNeeded(
    _ viewport: Viewport,
    lookahead: CGFloat = 1,
    commands: inout [Command]
  ) {
    guard viewport.canRequestEarlierHistory, !holdsEarlierHistory,
          viewport.offsetY < viewport.visibleHeight * lookahead,
          !requestedEarlierHistory else { return }
    requestedEarlierHistory = true
    commands.append(.requestEarlierHistory)
  }

  /// How far past the end of the content the reader stands: the space that
  /// keeps their position inside the scroll range while a finger holds the
  /// list (the keyboard dismissing as a drag begins); without it UIKit
  /// clamps the view down under the finger. A transcript shorter than the
  /// viewport has nothing to hold: its only position is the top.
  private static func positionFloor(_ viewport: Viewport) -> CGFloat {
    max(0, viewport.offsetY - max(0, viewport.contentHeight - viewport.visibleHeight))
  }

  private static func distanceFromBottom(_ viewport: Viewport) -> CGFloat {
    max(0, viewport.contentHeight + viewport.trailingSpace - viewport.offsetY - viewport.visibleHeight)
  }

  private func holdPosition(_ viewport: Viewport, commands: inout [Command]) {
    let positionFloor = Self.positionFloor(viewport)
    if positionFloor != viewport.trailingSpace { commands.append(.setTrailingSpace(positionFloor)) }
  }

  /// A browsing reader the end came up to (rows below them shrank or left)
  /// is at the bottom now: they follow again, settling onto the end rather
  /// than being left standing past it.
  private mutating func followIfPastTheEnd(_ viewport: Viewport, commands: inout [Command]) {
    guard Self.distanceFromBottom(viewport) <= Self.restDistance else { return }
    mode = .following
    setJumpButton(false, commands: &commands)
    commands.append(.scrollToBottom(animated: false))
  }

}
