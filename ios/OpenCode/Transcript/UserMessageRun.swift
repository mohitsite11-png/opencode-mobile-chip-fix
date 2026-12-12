import SwiftUI

/// Consecutive user messages read as one block (D-44, Grouped Corners):
/// steering messages waiting under Working under one Steering label, and
/// delivered messages in a row. Every surface in a run (bubbles, sent
/// images, file and Pasted Text cards, a shared location) stacks
/// `spacing` apart. Where two bubbles meet, their trailing corners tighten
/// to `tightRadius`; attachments keep their own round shape, as Messages
/// draws photos in a run of bubbles.
nonisolated struct UserMessageRun: Hashable, Sendable {
  /// The row above is a message of the same run.
  var joinsAbove = false
  /// The row below is a message of the same run.
  var joinsBelow = false
  /// The surface it meets above (the message above's last) is a bubble.
  var bubbleAbove = false
  /// The surface it meets below (the message below's first) is a bubble.
  var bubbleBelow = false

  static let alone = UserMessageRun()
  /// Between two messages of a run, and between one message's surfaces.
  static let spacing: CGFloat = 4
  /// The trailing corners where two surfaces meet.
  static let tightRadius: CGFloat = 6

  /// What a row brings to the planner: whether it waits in the inbox, and
  /// whether a line under it (a failed send, a delivery note, a call log
  /// caption) closes the run.
  struct Member: Equatable, Sendable {
    var pending: Bool
    var endsRun = false
    /// Its first surface is its bubble (no attachments above it).
    var startsWithBubble = true
    /// Its last surface is its bubble (it has text).
    var endsWithBubble = true
  }

  /// A message's bubble's corners: tight where it meets another bubble of
  /// the run. A message's own attachments sit above its bubble, so its
  /// top joins only with no attachments (`hasAttachments`).
  func bubbleCorners(hasAttachments: Bool) -> UserSurfaceCorners {
    UserSurfaceCorners(top: !hasAttachments && joinsAbove && bubbleAbove, bottom: joinsBelow && bubbleBelow)
  }

  /// One run per stretch of adjacent user rows of the same kind: Working,
  /// the New divider, or any other row ends it, and a pending message never
  /// joins a delivered one.
  static func plan(_ members: [Member?]) -> [UserMessageRun?] {
    members.indices.map { index in
      guard let member = members[index] else { return nil }
      func joins(_ above: Member?, _ below: Member?) -> Bool {
        guard let above, let below else { return false }
        return above.pending == below.pending && !above.endsRun
      }
      let above = index > 0 ? members[index - 1] : nil
      let below = index + 1 < members.count ? members[index + 1] : nil
      return UserMessageRun(
        joinsAbove: joins(above, member),
        joinsBelow: joins(member, below),
        bubbleAbove: above?.endsWithBubble ?? false,
        bubbleBelow: below?.startsWithBubble ?? false
      )
    }
  }
}

/// A surface's trailing corners, tightened where it meets another surface
/// of its run.
nonisolated struct UserSurfaceCorners: Hashable, Sendable {
  var top = false
  var bottom = false

  static let round = UserSurfaceCorners()

  func shape(radius: CGFloat) -> UnevenRoundedRectangle {
    UnevenRoundedRectangle(
      topLeadingRadius: radius,
      bottomLeadingRadius: radius,
      bottomTrailingRadius: bottom ? UserMessageRun.tightRadius : radius,
      topTrailingRadius: top ? UserMessageRun.tightRadius : radius,
      style: .continuous
    )
  }
}
