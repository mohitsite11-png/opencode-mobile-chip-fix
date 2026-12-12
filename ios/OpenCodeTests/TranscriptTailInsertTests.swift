import ComposableArchitecture
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct TranscriptTailInsertTests {
  /// Timeline motion audit (mixed-content f1151): a reply's tool row the
  /// settlement adds above its text, already streaming at the end, grows in
  /// for a following reader. Landed, history jumped 45 pt in one frame.
  @Test func aRowInsertedAboveTheStreamingTextGrowsIn() async throws {
    let clock = TestMotionClock()
    let (controller, baseConfig, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "tail-insert", count: 30, reduceMotion: false)
    }
    defer { window.isHidden = true }
    let history = (0..<30).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    let text = OpenCodeTranscriptItem.assistantMarkdown(
      id: "msg_r-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "The screenshot shows the composer above the keyboard.")
    )
    let tool = OpenCodeTranscriptItem.tool(id: "msg_r-tool-call_0", call: OpenCodeToolCall(
      callID: "call_0", messageID: "msg_r", name: "read", status: .completed,
      input: .object(["path": .string("screenshots/composer.png")]), output: ["Image read successfully"], error: nil, metadata: [:]
    ))
    var config = baseConfig
    config.isRunning = true
    config.entries = TranscriptEntry.build(from: history + [text])
    controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    controller.arrivalsGlideAfter = 0
    controller.catchUpLandsUntil = 0
    _ = MotionFrameSampler(controller, list, clock: clock).waitUntilSettledOnBottom()
    controller.view.layoutIfNeeded()
    #expect(abs(list.contentOffset.y - listBottom(list)) < 1, "Following at the end")
    let endBefore = listBottom(list)

    config.entries = TranscriptEntry.build(from: history + [tool, text])
    let frames = MotionFrameSampler(controller, list, clock: clock)
    controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()
    _ = frames.waitUntilSettledOnBottom()
    #expect(listBottom(list) - endBefore > 25, "The tool row added its height")
    let largest = frames.largestStep
    let moving = frames.movingFrames
    #expect(largest < 20, "A frame moved \(largest) pt")
    #expect(moving >= 3, "Grew over \(moving) frames")
    #expect(abs(list.contentOffset.y - listBottom(list)) < 1)
  }

  /// Timeline motion audit (keyboard-steer f1157): the reply's text growing
  /// while the follower glides to a new end (a steering send's row below).
  /// Not ridden, the glide's slow last frames let the growth push Working
  /// down 13 pt before it rose again.
  @Test(arguments: [TranscriptListViewController.SpringKind.arrival, .viewport])
  func workingNeverSinksWhileAGlideCarriesAGrowingReply(_ kind: TranscriptListViewController.SpringKind) async throws {
    let clock = TestMotionClock()
    let (controller, baseConfig, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "glide-growth", count: 30, reduceMotion: false)
    }
    defer { window.isHidden = true }
    let history = (0..<30).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    func reply(_ lines: Int) -> OpenCodeTranscriptItem {
      .assistantMarkdown(id: "msg_r-text-0", blocks: OpenCodeMarkdownBlock.blocks(
        from: (0..<lines).map { "Line \($0) of the reply, long enough to wrap onto a second line on a phone." }.joined(separator: "\n\n")
      ))
    }
    var config = baseConfig
    config.isRunning = true
    config.entries = TranscriptEntry.build(from: history + [reply(2)])
    controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    controller.arrivalsGlideAfter = 0
    controller.catchUpLandsUntil = 0
    _ = MotionFrameSampler(controller, list, clock: clock).waitUntilSettledOnBottom()
    controller.view.layoutIfNeeded()

    let frames = MotionFrameSampler(controller, list, clock: clock)
    controller.moveOffset(to: controller.contentOffsetBounds.upperBound - 40)
    controller.springToBottom(kind: kind)
    func workingY() -> CGFloat? {
      controller.layoutFrame(for: .working).map { $0.minY - list.contentOffset.y }
    }
    var previous = workingY()
    var sank: CGFloat = 0
    for lines in 3...6 {
      config.entries = TranscriptEntry.build(from: history + [reply(lines)])
      controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
      list.layoutIfNeeded()
      for _ in 0..<6 {
        frames.stepFrame()
        if let y = workingY(), let before = previous { sank = max(sank, y - before) }
        previous = workingY()
      }
    }
    #expect(previous != nil, "Working is on screen")
    #expect(sank < 1, "Working sank \(sank) pt in one frame")
  }

  /// Timeline motion audit (keyboard-steer f1021): the composer grew a line
  /// while a spring carried the follower, so the list's geometry no longer
  /// matched where it was last pinned and the reply's next line landed 25 pt
  /// in one frame. The composer is the reader's own: the line grows in.
  @Test func aLineArrivingAfterTheComposerGrewUnderASpringGrowsIn() async throws {
    let clock = TestMotionClock()
    let (controller, baseConfig, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "composer-spring-growth", count: 30, reduceMotion: false)
    }
    defer { window.isHidden = true }
    let history = (0..<30).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    func reply(_ lines: Int) -> OpenCodeTranscriptItem {
      .assistantMarkdown(id: "msg_r-text-0", blocks: OpenCodeMarkdownBlock.blocks(
        from: (0..<lines).map { "Line \($0) of the reply, long enough to wrap onto a second line on a phone." }.joined(separator: "\n\n")
      ))
    }
    var config = baseConfig
    config.isRunning = true
    config.entries = TranscriptEntry.build(from: history + [reply(2)])
    controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    controller.arrivalsGlideAfter = 0
    controller.catchUpLandsUntil = 0
    _ = MotionFrameSampler(controller, list, clock: clock).waitUntilSettledOnBottom()
    controller.view.layoutIfNeeded()

    let frames = MotionFrameSampler(controller, list, clock: clock)
    controller.moveOffset(to: controller.contentOffsetBounds.upperBound - 30)
    controller.springToBottom(kind: .viewport)
    frames.stepFrame()
    controller.updateComposerHeight(100)
    frames.stepFrame()
    #expect(controller.springActive)
    let item = TranscriptListViewController.ItemID.message("msg_r-text-0")
    let before = try #require(controller.layoutFrame(for: item)).height
    config.entries = TranscriptEntry.build(from: history + [reply(3)])
    controller.update(configuration: config, composerHeight: 100, top: .init(), reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()
    frames.stepFrame()
    let after = try #require(controller.layoutFrame(for: item)).height
    #expect(after - before < 12, "The new line landed \(after - before) pt in one frame")
  }
}
