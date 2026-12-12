import Testing
@testable import OpenCode

/// Runs of user messages (D-44, Grouped Corners): adjacent messages of one
/// kind join, anything between them or a line under one ends the run, and
/// a bubble's trailing corners tighten where it meets another bubble;
/// attachments keep their own round shape.
struct UserMessageRunTests {
  typealias Member = UserMessageRun.Member

  @Test func adjacentSteeringMessagesJoinAndWorkingEndsTheRun() {
    // Delivered, Working, then three steering messages.
    let runs = UserMessageRun.plan([Member(pending: false), nil, Member(pending: true), Member(pending: true), Member(pending: true)])
    #expect(runs[0] == .alone)
    #expect(runs[1] == nil)
    #expect(runs[2] == UserMessageRun(joinsAbove: false, joinsBelow: true, bubbleAbove: false, bubbleBelow: true))
    #expect(runs[3] == UserMessageRun(joinsAbove: true, joinsBelow: true, bubbleAbove: true, bubbleBelow: true))
    #expect(runs[4] == UserMessageRun(joinsAbove: true, joinsBelow: false, bubbleAbove: true, bubbleBelow: false))
  }

  @Test func deliveredAndPendingNeverJoin() {
    let runs = UserMessageRun.plan([Member(pending: false), Member(pending: true)])
    #expect(runs.map { $0?.joinsAbove } == [false, false])
    #expect(runs.map { $0?.joinsBelow } == [false, false])
  }

  @Test func aLineUnderAMessageEndsItsRun() {
    let runs = UserMessageRun.plan([Member(pending: false, endsRun: true), Member(pending: false), Member(pending: false)])
    #expect(runs[0]?.joinsBelow == false)
    #expect(runs[1]?.joinsAbove == false)
    #expect(runs[1]?.joinsBelow == true)
    #expect(runs[2]?.joinsAbove == true)
  }

  @Test func bubblesJoinOnlyWhereTheyMeetABubble() {
    // Text, then an image with text, then text.
    let runs = UserMessageRun.plan([
      Member(pending: true), Member(pending: true, startsWithBubble: false), Member(pending: true),
    ])
    // The first bubble meets the second message's image: it keeps its corner.
    #expect(runs[0]?.bubbleCorners(hasAttachments: false) == .round)
    // The second's bubble sits under its own image, and meets the third's bubble.
    #expect(runs[1]?.bubbleCorners(hasAttachments: true) == UserSurfaceCorners(top: false, bottom: true))
    #expect(runs[2]?.bubbleCorners(hasAttachments: false) == UserSurfaceCorners(top: true, bottom: false))
    #expect(UserMessageRun.alone.bubbleCorners(hasAttachments: false) == .round)
  }
}
