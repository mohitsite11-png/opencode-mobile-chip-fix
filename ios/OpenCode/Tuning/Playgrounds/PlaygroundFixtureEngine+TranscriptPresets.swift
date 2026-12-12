import Foundation
import Synchronization
import UIKit

@MainActor
extension PlaygroundFixtureEngine {
  // MARK: - Generated Self-Contained Images

  nonisolated static let imageCache = Mutex<[Int: Data]>([:])

  nonisolated static func fixturePNG(index: Int, width: CGFloat = 360, height: CGFloat = 240) -> Data {
    if let cached = imageCache.withLock({ $0[index] }) { return cached }
    let palettes: [(UIColor, UIColor)] = [
      (UIColor(red: 0.16, green: 0.34, blue: 0.68, alpha: 1), UIColor(red: 0.28, green: 0.62, blue: 0.88, alpha: 1)),
      (UIColor(red: 0.78, green: 0.44, blue: 0.18, alpha: 1), UIColor(red: 0.94, green: 0.68, blue: 0.28, alpha: 1)),
      (UIColor(red: 0.18, green: 0.56, blue: 0.44, alpha: 1), UIColor(red: 0.34, green: 0.78, blue: 0.62, alpha: 1)),
      (UIColor(red: 0.52, green: 0.32, blue: 0.68, alpha: 1), UIColor(red: 0.76, green: 0.48, blue: 0.86, alpha: 1)),
    ]
    let (primary, secondary) = palettes[abs(index) % palettes.count]
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let data = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { ctx in
      let rect = CGRect(origin: .zero, size: CGSize(width: width, height: height))
      primary.setFill()
      ctx.fill(rect)
      secondary.setFill()
      UIBezierPath(roundedRect: rect.insetBy(dx: 24, dy: 24), cornerRadius: 18).fill()
      UIColor(white: 0.97, alpha: 0.9).setFill()
      for bar in 0..<3 {
        let barRect = CGRect(x: 44, y: 48 + CGFloat(bar) * 44, width: width - 88 - CGFloat(bar) * 36, height: 18)
        UIBezierPath(roundedRect: barRect, cornerRadius: 6).fill()
      }
    }
    imageCache.withLock { $0[index] = data }
    return data
  }

  /// Creates an OpenCode ascending hex-timestamp ID so `TranscriptTimeStamps`
  /// formats real relative day and time headers ("Yesterday", "Today", etc.).
  nonisolated static func timestampID(prefix: String = "msg", date: Date, counter: Int = 1) -> String {
    let ms = UInt64(max(0, date.timeIntervalSince1970 * 1000))
    let encoded = ((ms &* 0x1000) &+ UInt64(counter & 0xFFF)) & 0xFFFF_FFFF_FFFF
    return String(format: "%@_%012llxPlayground%04d", prefix, encoded, abs(counter) % 10_000)
  }

  // MARK: - Transcript Presets

  func loadTranscriptPreset(_ preset: TranscriptPlaygroundPreset, now: Date = .now) {
    cancelTasks()
    transcriptPreset = preset
    isOffline = false
    seededAttentionIDs = []
    func session(
      id: String,
      title: String,
      projectIndex: Int = 0,
      offset: TimeInterval = 0,
      viewedOffset: TimeInterval? = nil,
      model: OpenCodeModelRef = Self.defaultModelRef,
      cost: Double? = nil
    ) -> OpenCodeSession {
      let updated = now.addingTimeInterval(offset)
      let viewed = now.addingTimeInterval(viewedOffset ?? offset)
      return OpenCodeSession(
        id: id,
        title: title,
        projectID: Self.projects[projectIndex].id,
        directory: Self.projects[projectIndex].directory,
        updatedAt: updated,
        idleMilliseconds: Int64(updated.timeIntervalSince1970 * 1000),
        viewedMilliseconds: Int64(viewed.timeIntervalSince1970 * 1000),
        model: model,
        cost: cost
      )
    }
    sessions = [
      session(id: Self.rootSessionID, title: "Transcript & Composer Tuning", cost: 0.42),
      session(id: "ses_pg_bloom", title: "Launch Bloom inhale & aperture", offset: -420),
      session(id: "ses_pg_plus", title: "Plus menu & Photos sheet morph", offset: -1_800, viewedOffset: -3_600),
      session(id: "ses_pg_drawer", title: "Drawer card spring & depth recede", projectIndex: 1, offset: -5_400, model: Self.secondaryModelRef),
    ]
    activeSessionParents = [Self.childSessionID: Self.rootSessionID]
    itemsBySession[Self.childSessionID] = [
      .userText(
        id: "msg_pg_child_prompt",
        text: "\(OpenCodePromptSource.subagentPreamble)\nVerify every row gap in TranscriptEntry.rowInsets.",
        source: .parentAgent
      ),
      .assistantMarkdown(
        id: "msg_pg_child_reply",
        blocks: OpenCodeMarkdownBlock.blocks(from: "Checked `TranscriptEntry.rowInsets`: flow rows sit 16 pt apart, user turns 20 pt, and compaction rules 24 pt.")
      ),
    ]
    earlierItemsBySession = [:]
    pendingRequestsBySession = [:]
    pendingInputsBySession = [:]
    shells = []
    activeSessionIDs = []

    switch preset {
    case .allRows:
      let built = Self.buildAllRowsScene(now: now)
      itemsBySession[Self.rootSessionID] = built.items
      earlierItemsBySession[Self.rootSessionID] = built.earlier
      pendingInputsBySession[Self.rootSessionID] = built.pending
      shells = built.shells
      activeSessionIDs = [Self.rootSessionID, Self.childSessionID]

    case .streaming:
      let built = Self.buildStreamingScene(now: now)
      itemsBySession[Self.rootSessionID] = built.items
      pendingInputsBySession[Self.rootSessionID] = built.pending
      shells = built.shells
      activeSessionIDs = [Self.rootSessionID, Self.childSessionID]

    case .markdown:
      itemsBySession[Self.rootSessionID] = Self.buildMarkdownScene(now: now)

    case .tools:
      itemsBySession[Self.rootSessionID] = Self.buildToolsScene(now: now)

    case .errors:
      let built = Self.buildErrorsScene(now: now)
      itemsBySession[Self.rootSessionID] = built.items
      earlierItemsBySession[Self.rootSessionID] = built.earlier

    case .draft:
      itemsBySession[Self.rootSessionID] = []
    }
  }

  static func buildAllRowsScene(now: Date) -> (
    items: [OpenCodeTranscriptItem],
    earlier: [OpenCodeTranscriptItem],
    pending: [OpenCodePendingInput],
    shells: [OpenCodeShell]
  ) {
    let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now) ?? now.addingTimeInterval(-86_400)
    let twoHoursAgo = now.addingTimeInterval(-7_500)
    let tenMinutesAgo = now.addingTimeInterval(-600)

    let earlier: [OpenCodeTranscriptItem] = [
      .userText(id: timestampID(date: yesterday.addingTimeInterval(-3600), counter: 1), text: "Can we inspect earlier paged history from the top of the transcript?"),
      .assistantMarkdown(
        id: timestampID(date: yesterday.addingTimeInterval(-3540), counter: 2),
        blocks: OpenCodeMarkdownBlock.blocks(from: "Yes — scrolling near the top triggers `historyPage` and prepends older turns while anchoring your reading position.")
      ),
    ]

    let pastedCode = (1...16).map { "line \($0): let sampleMetric\($0) = CGFloat(\($0 * 4))" }.joined(separator: "\n")
    let pastedFile = OpenCodeTranscriptFile(
      id: "msg_pg_attach-file-paste",
      name: PastedText.name,
      mime: "text/plain",
      text: pastedCode
    )
    let swiftFile = OpenCodeTranscriptFile(
      id: "msg_pg_attach-file-0",
      name: "SessionView.swift",
      mime: "text/x-swift",
      path: "\(directory)/OpenCode/SessionView.swift"
    )

    let longUserText = (1...15).map { index in
      "Line \(index): Checking that a user bubble longer than twelve lines folds cleanly behind Show More and expands on the disclosure spring without jumping."
    }.joined(separator: "\n")

    let voicePrompt = """
    Voice delegation. Instruction is the user's own spoken words since the previous delegation.
    {
      "instruction" : "measure the header blur and the composer capsule spacing",
      "transcript_delta" : [
        "user: measure the header blur and the composer capsule spacing"
      ],
      "voice" : "Measure the header blur and composer spacing"
    }
    """

    let richMarkdown = """
    # Transcript & Composer Showcase

    Here is **bold contrast**, *italic emphasis*, ~~strikethrough~~, and `inlineCode` inside `OpenCode/SessionView.swift:12`.

    ### Key layout invariants

    - **Row rhythm:** paragraphs and tool groups meet at `2 × flowHalf`
      - Nested bullet item on the secondary indent
    - [x] Header blur and wash tunable live
    - [ ] Bake the final compact composer proportions

    1. First numbered step in the sequence
    2. Second numbered step with inline math $A = \\pi r^2$ and Euler’s identity \\(e^{i\\pi} + 1 = 0\\)

    > **Note:** Blockquotes sit behind a vertical bar at the prose edge.

    ```swift
    struct TranscriptMetrics {
      static var flowHalf: CGFloat { TranscriptMetrics.flowHalf }
      static var turnHalf: CGFloat { TranscriptMetrics.turnHalf }
    }
    ```

    | Group | Default | Compact | Target |
    | --- | --- | --- | --- |
    | Bar height | 56 pt | 46 pt | ≥ 44 pt hit target |
    | Side margin | 20 pt | 38 pt | Responsive width |
    | Bubble radius | 18 pt | 15 pt | Continuous corners |

    $$
    \\sum_{n=0}^{4} 0.5 \\cdot 2^{n} = 15.5\\ \\text{s}
    $$

    ---

    ```mermaid
    flowchart LR
      Touch[Touch Down] --> Spring[Critically Damped Spring]
      Spring --> Settled[Pixel-Snapped Rest]
    ```

    See the spec in [drawer-spec.pdf](docs/drawer-spec.pdf) and the capture at `docs/session.png`.

    References:
    - [Add jittered backoff to upload retries](https://github.com/acme/widget/pull/1251)
    - [Upload retries forever on flaky networks](https://github.com/acme/widget/issues/1234)
    - [Example Dev on rubber-band scrolling](https://x.com/example_dev/status/1844000000000000001)
    - [Resilient uploads talk](https://www.youtube.com/watch?v=dQw4w9WgXcQ)
    - [Scroll physics guide](https://example.com/guides/scroll-physics)
    """

    let toolGroupItems: [OpenCodeTranscriptItem] = [
      .tool(
        id: "msg_pg_tools-tool-1",
        call: OpenCodeToolCall(
          callID: "call_pg_1",
          messageID: "msg_pg_tools",
          name: "execute",
          status: .completed,
          input: .object(["code": .string("await tools.slack.channels({ query: 'mooey' })")]),
          output: ["Found #mooey (C0C70GDV9MM)"],
          error: nil,
          metadata: [:]
        )
      ),
      .tool(
        id: "msg_pg_tools-tool-2",
        call: OpenCodeToolCall(
          callID: "call_pg_2",
          messageID: "msg_pg_tools",
          name: "read",
          status: .completed,
          input: .object(["path": .string("OpenCode/Tuning/Tunable.swift")]),
          output: ["Read 520 lines"],
          error: nil,
          metadata: [:]
        )
      ),
      .tool(
        id: "msg_pg_tools-tool-3",
        call: OpenCodeToolCall(
          callID: "call_pg_3",
          messageID: "msg_pg_tools",
          name: "read",
          status: .completed,
          input: .object(["path": .string("OpenCode/Tuning/TuningStore.swift")]),
          output: ["Read 533 lines"],
          error: nil,
          metadata: [:]
        )
      ),
      .tool(
        id: "msg_pg_tools-tool-4",
        call: OpenCodeToolCall(
          callID: "call_pg_4",
          messageID: "msg_pg_tools",
          name: "shell",
          status: .completed,
          input: .object([
            "command": .string("bun scripts/tune.ts list composer"),
            "description": .string("Inspect registered composer tunables"),
          ]),
          output: ["composer.size.barHeight  56  default 56  40…72  Bar height"],
          error: nil,
          metadata: [:]
        )
      ),
      .notice(
        id: "msg_pg_notice_explore",
        text: "Explore finished",
        isError: false,
        kind: TranscriptNoticeKind(source: .subagent, outcome: .finished)
      ),
      .notice(
        id: "msg_pg_notice_shell_fail",
        text: "Shell failed",
        isError: true,
        kind: TranscriptNoticeKind(source: .shell, outcome: .failed)
      ),
    ]

    let answeredQuestion = OpenCodeToolCall(
      callID: "call_pg_question",
      messageID: "msg_pg_q",
      name: "question",
      status: .completed,
      input: .object([
        "questions": .array([
          .object([
            "header": .string("Preset"),
            "question": .string("Which composer layout preset should we compare first?\n\n\"Compact (46 pt bar, 38 pt side margin)\"?"),
            "options": .array([
              .object(["label": .string("Compact (46 pt)"), "description": .string("Reference proportions")]),
              .object(["label": .string("Today (56 pt)"), "description": .string("Current shipping bar")]),
            ]),
          ]),
        ]),
      ]),
      output: ["Answered"],
      error: nil,
      metadata: [
        "answers": .array([.array([.string("Compact (46 pt)")])]),
      ]
    )

    let imageReadTool = OpenCodeToolCall(
      callID: "call_pg_images",
      messageID: "msg_pg_img_tool",
      name: "read",
      status: .completed,
      input: .object(["path": .string("screenshots/composer-comparison.png")]),
      output: ["Image read successfully"],
      error: nil,
      metadata: [:],
      images: [
        OpenCodeImageAttachment(id: "img_pg_tool_1", data: fixturePNG(index: 0, width: 420, height: 280)),
        OpenCodeImageAttachment(id: "img_pg_tool_2", data: fixturePNG(index: 1, width: 420, height: 280)),
      ]
    )

    let subagentCardTool = OpenCodeToolCall(
      callID: "call_pg_subagent",
      messageID: "msg_pg_sub",
      name: "subagent",
      status: .completed,
      input: .object([
        "agent": .string("explore"),
        "description": .string("Audit transcript row spacing"),
      ]),
      output: [],
      error: nil,
      metadata: ["sessionID": .string(childSessionID), "status": .string("running")]
    )

    let items: [OpenCodeTranscriptItem] = [
      // Yesterday's turn (triggers "Yesterday" day stamp)
      .userText(
        id: timestampID(date: yesterday, counter: 1),
        text: "Can we tune the transcript, session list, and composer live on the phone without a server?"
      ),
      .assistantMarkdown(
        id: timestampID(date: yesterday.addingTimeInterval(30), counter: 2),
        blocks: OpenCodeMarkdownBlock.blocks(from: "Yes — the playgrounds run against an in-process fixture engine with isolated in-memory storage, so every slider and dice roll updates the real views live.")
      ),
      // Completed expandable compaction boundary
      .compaction(
        id: "msg_pg_compaction_done",
        info: OpenCodeCompaction(
          status: .completed,
          isProvider: false,
          summary: OpenCodeMarkdownBlock.blocks(from: "**Compacted summary:** Agreed to reuse the production `SessionView` and `HomeView` over an in-memory `OpenCodeClient` fixture."),
          inputTokens: 142_800,
          outputTokens: 1_920
        )
      ),
      // Today's earlier turn (triggers "Today" day stamp)
      .userImages(
        id: "\(timestampID(date: twoHoursAgo, counter: 3))-images",
        images: [OpenCodeImageAttachment(id: "img_pg_user_1", data: fixturePNG(index: 2, width: 320, height: 220))]
      ),
      .userFiles(
        id: "\(timestampID(date: twoHoursAgo, counter: 3))-files",
        files: [swiftFile, pastedFile]
      ),
      .userText(
        id: timestampID(date: twoHoursAgo, counter: 3),
        text: "Here are the reference measurements and `SessionView.swift`."
      ),
      // Answered question row
      .tool(id: "msg_pg_q-tool-call_pg_question", call: answeredQuestion),
      // Used N tool group + notices
    ] + toolGroupItems + [
      // Tool image collage row
      .tool(id: "msg_pg_img_tool-tool-call_pg_images", call: imageReadTool),
      // Subagent card row
      .tool(id: "msg_pg_sub-tool-call_pg_subagent", call: subagentCardTool),
      // Rich Markdown reply with code, table, math, mermaid, files, and 5 links (3 shown + "2 more ⌄")
      .assistantMarkdown(
        id: timestampID(date: twoHoursAgo.addingTimeInterval(90), counter: 4),
        blocks: OpenCodeMarkdownBlock.blocks(from: richMarkdown)
      ),
      // Model switch divider before the newest turn (>1h later, so a time stamp also appears)
      .modelSwitch(
        id: "msg_pg_model_switch",
        model: defaultModelRef,
        previous: secondaryModelRef,
        name: "Cirrus 4"
      ),
      // Long foldable user bubble (>12 lines -> Show More)
      .userText(
        id: timestampID(date: tenMinutesAgo, counter: 5),
        text: longUserText
      ),
      // Voice delegation bubble with Call log attached caption
      .userFiles(
        id: "\(timestampID(date: tenMinutesAgo.addingTimeInterval(20), counter: 6))-files",
        files: [OpenCodeTranscriptFile(id: "voice-log-1", name: "voice-call-playground.json", mime: "application/json", path: "/tmp/voice-call-playground.json")]
      ),
      .userText(
        id: timestampID(date: tenMinutesAgo.addingTimeInterval(20), counter: 6),
        text: voicePrompt
      ),
      // Cross-session forwarded agent message
      .userText(
        id: timestampID(date: tenMinutesAgo.addingTimeInterval(40), counter: 7),
        text: "Forwarded from **Design Review**: Compact preset sets the composer bar to 46 pt and side margin to 38 pt.",
        source: .session(id: "ses_design_review")
      ),
      .assistantMarkdown(
        id: timestampID(date: tenMinutesAgo.addingTimeInterval(65), counter: 8),
        blocks: OpenCodeMarkdownBlock.blocks(from: "I’ve wired the `ComposerTunables` (`Size`, `Spacing`, `Controls`) and `TranscriptTunables` so you can compare **1 Today** and **2 Compact** live.")
      ),
    ]

    // Grouped steering run (2 consecutive `.steer` pending messages below Working) + 2 queued messages in the pill
    let pending: [OpenCodePendingInput] = [
      OpenCodePendingInput(
        id: "msg_pg_steer_1",
        text: "Keep the touch targets at 44 pt even when the visual bar shrinks to 46 pt.",
        delivery: .steer
      ),
      OpenCodePendingInput(
        id: "msg_pg_steer_2",
        text: "Also make sure the + button centre sits 23 pt from the leading edge in Compact.",
        delivery: .steer
      ),
      OpenCodePendingInput(
        id: "msg_pg_queue_1",
        text: "After this turn, run the UI test suite to verify the hit targets.",
        delivery: .queue
      ),
      OpenCodePendingInput(
        id: "msg_pg_queue_2",
        text: "Then record the synchronized dark showcase.",
        delivery: .queue
      ),
    ]

    let shells: [OpenCodeShell] = [
      OpenCodeShell(
        id: "sh_pg_dev",
        command: "nexus run opencode-ios-tune -- bun scripts/tune-server.ts",
        sessionID: rootSessionID,
        isListed: true,
        status: .running,
        startedAt: now.addingTimeInterval(-240)
      ),
      OpenCodeShell(
        id: "sh_pg_watch",
        command: "bun run test --watch",
        sessionID: rootSessionID,
        isListed: true,
        status: .running,
        startedAt: now.addingTimeInterval(-85)
      ),
    ]

    return (items, earlier, pending, shells)
  }

  static func buildStreamingScene(now: Date) -> (
    items: [OpenCodeTranscriptItem],
    pending: [OpenCodePendingInput],
    shells: [OpenCodeShell]
  ) {
    let items: [OpenCodeTranscriptItem] = [
      .userText(
        id: timestampID(date: now.addingTimeInterval(-120), counter: 1),
        text: "Stream a reply and promote the steering messages so we can tune the arrival spring."
      ),
      .assistantMarkdown(
        id: timestampID(date: now.addingTimeInterval(-90), counter: 2),
        blocks: OpenCodeMarkdownBlock.blocks(from: "Choose **Stream Reply**, **Steer & Promote**, or **Tool Burst** on the Mac tuning page to watch rows grow in while adjusting `transcript.motion.*`.")
      ),
    ]
    let pending: [OpenCodePendingInput] = [
      OpenCodePendingInput(
        id: "msg_pg_stream_steer_1",
        text: "Use the critically damped spring for arrivals.",
        delivery: .steer
      ),
      OpenCodePendingInput(
        id: "msg_pg_stream_steer_2",
        text: "Group consecutive steering bubbles under one Steering label.",
        delivery: .steer
      ),
      OpenCodePendingInput(
        id: "msg_pg_stream_queue_1",
        text: "Check Reduce Motion once the stream finishes.",
        delivery: .queue
      ),
    ]
    let shells: [OpenCodeShell] = [
      OpenCodeShell(
        id: "sh_pg_dev",
        command: "bun scripts/tune-server.ts",
        sessionID: rootSessionID,
        isListed: true,
        status: .running,
        startedAt: now.addingTimeInterval(-180)
      ),
      OpenCodeShell(
        id: "sh_pg_watch",
        command: "swift test --filter TuningTests",
        sessionID: rootSessionID,
        isListed: true,
        status: .running,
        startedAt: now.addingTimeInterval(-45)
      ),
    ]
    return (items, pending, shells)
  }

  static func buildMarkdownScene(now: Date) -> [OpenCodeTranscriptItem] {
    let start = now.addingTimeInterval(-3600)
    return [
      .userText(id: timestampID(date: start, counter: 1), text: "Show me how every Markdown block renders in the transcript."),
      .assistantMarkdown(
        id: timestampID(date: start.addingTimeInterval(20), counter: 2),
        blocks: OpenCodeMarkdownBlock.blocks(from: """
        # Heading 1 — Document Title
        ## Heading 2 — Section Overview
        ### Heading 3 — Section Label
        #### Heading 4 — Subsection

        Body prose keeps **bold phrases**, inline code like `TranscriptMetrics`, inline math like $E = mc^2$, and currency like $40 crisp on the baseline.

        > **Design note:** Use the Typography presets in the Tuning Panel to compare how quotes, headings, code, and prose read in place.

        - [x] Headings and paragraphs
        - [x] Code and table bands
        - [ ] Math and Mermaid diagrams

        ```swift
        let omega = DrawerTunables.cardOmega.value
        let barHeight = ComposerTunables.barHeight.value
        ```

        | Block | Style | Width |
        | --- | --- | --- |
        | Headings | System Bold | Prose column |
        | Quotes | Vertical bar | Prose column |
        | Code & Tables | Hairline band | Full width |
        """)
      ),
      .userText(id: timestampID(date: start.addingTimeInterval(2400), counter: 3), text: "🔥"),
      .assistantMarkdown(
        id: timestampID(date: start.addingTimeInterval(2420), counter: 4),
        blocks: OpenCodeMarkdownBlock.blocks(from: "🙌")
      ),
    ]
  }

  static func buildToolsScene(now: Date) -> [OpenCodeTranscriptItem] {
    let start = now.addingTimeInterval(-900)
    let longOutput = (1...30).map { "[\(String(format: "%02d", $0))] pass  OpenCodeTests/TuningTests.swift (\($0 * 2) ms)" }.joined(separator: "\n")
    return [
      .userText(id: timestampID(date: start, counter: 1), text: "Inspect the answered question and tool groups on the band."),
      .tool(
        id: "msg_pg_band_q",
        call: OpenCodeToolCall(
          callID: "call_pg_band_q",
          messageID: "msg_pg_band_q",
          name: "question",
          status: .completed,
          input: .object([
            "questions": .array([
              .object([
                "header": .string("Reply to Maya"),
                "question": .string("Send the updated build notes?\n\n\"TestFlight 334 is ready with the new playgrounds.\"?"),
                "options": .array([
                  .object(["label": .string("Send it"), "description": .string("Post in #mooey")]),
                  .object(["label": .string("Edit first"), "description": .string("Revise the draft")]),
                ]),
              ]),
            ]),
          ]),
          output: ["Sent"],
          error: nil,
          metadata: ["answers": .array([.array([.string("Send it")])])]
        )
      ),
      .tool(
        id: "msg_pg_band_1",
        call: OpenCodeToolCall(
          callID: "call_pg_band_1",
          name: "skill",
          status: .completed,
          input: .object(["id": .string("codebase-design")]),
          output: ["Loaded skill codebase-design"],
          error: nil,
          metadata: [:]
        )
      ),
      .tool(
        id: "msg_pg_band_2",
        call: OpenCodeToolCall(
          callID: "call_pg_band_2",
          name: "read",
          status: .completed,
          input: .object(["path": .string("OpenCode/SessionView.swift")]),
          output: ["Read 400 lines"],
          error: nil,
          metadata: [:]
        )
      ),
      .tool(
        id: "msg_pg_band_3",
        call: OpenCodeToolCall(
          callID: "call_pg_band_3",
          name: "read",
          status: .completed,
          input: .object(["path": .string("OpenCode/HomeView.swift")]),
          output: ["Read 350 lines"],
          error: nil,
          metadata: [:]
        )
      ),
      .tool(
        id: "msg_pg_band_4",
        call: OpenCodeToolCall(
          callID: "call_pg_band_4",
          name: "shell",
          status: .completed,
          input: .object(["command": .string("xcodebuild test -only-testing:OpenCodeTests/TuningTests")]),
          output: [longOutput],
          error: nil,
          metadata: [:]
        )
      ),
      .tool(
        id: "msg_pg_band_5",
        call: OpenCodeToolCall(
          callID: "call_pg_band_5",
          name: "shell",
          status: .error,
          input: .object(["command": .string("rm -rf /protected")]),
          output: [],
          error: OpenCodeToolCall.declinedMessage,
          errorType: "permission.rejected",
          metadata: [:]
        )
      ),
      .tool(
        id: "msg_pg_band_6",
        call: OpenCodeToolCall(
          callID: "call_pg_band_6",
          name: "edit",
          status: .error,
          input: .object(["path": .string("OpenCode/Tuning/Tunable.swift")]),
          output: [],
          error: "Could not find oldString in file",
          metadata: [:]
        )
      ),
      .assistantMarkdown(
        id: timestampID(date: start.addingTimeInterval(40), counter: 2),
        blocks: OpenCodeMarkdownBlock.blocks(from: "Tap **Used 5 tools** above to inspect `TranscriptBand` and `BandMotion`, then adjust their values on the Mac tuning page.")
      ),
    ]
  }

  static func buildErrorsScene(now: Date) -> (items: [OpenCodeTranscriptItem], earlier: [OpenCodeTranscriptItem]) {
    let start = now.addingTimeInterval(-1800)
    let earlier: [OpenCodeTranscriptItem] = [
      .userText(id: timestampID(date: start.addingTimeInterval(-600), counter: 1), text: "Earlier history page loaded from the top."),
    ]
    let items: [OpenCodeTranscriptItem] = [
      .compaction(id: "msg_pg_comp_running", info: OpenCodeCompaction(status: .running)),
      .compaction(
        id: "msg_pg_comp_done",
        info: OpenCodeCompaction(
          status: .completed,
          summary: OpenCodeMarkdownBlock.blocks(from: "Compacted 48 messages into a durable checkpoint."),
          inputTokens: 198_400,
          outputTokens: 2_410
        )
      ),
      .compaction(id: "msg_pg_comp_provider", info: OpenCodeCompaction(status: .completed, isProvider: true)),
      .compaction(id: "msg_pg_comp_cancelled", info: OpenCodeCompaction(status: .cancelled)),
      .compaction(
        id: "msg_pg_comp_failed",
        info: OpenCodeCompaction(status: .failed, errorMessage: "Couldn’t compact session: context window exceeded")
      ),
      .userText(id: timestampID(date: start, counter: 2), text: "Run the full benchmark suite across all workers."),
      .runError(
        id: "msg_pg_err_rate",
        error: OpenCodeRunError(type: "provider.rate-limit", message: "Rate limit exceeded (429)", status: 429)
      ),
      .userText(id: timestampID(date: start.addingTimeInterval(60), counter: 3), text: "Summarize the 400-page trace log."),
      .runError(
        id: "msg_pg_err_context",
        error: OpenCodeRunError(type: "provider.invalid-request", message: "Prompt is too long: maximum context length exceeded", status: 400)
      ),
      .userText(id: timestampID(date: start.addingTimeInterval(120), counter: 4), text: "Test the safety filter error row (offers Edit / Undo)."),
      .runError(
        id: "msg_pg_err_filter",
        error: OpenCodeRunError(type: "provider.content-filter", message: "Blocked by content filter", status: 400)
      ),
    ]
    return (items, earlier)
  }
}
