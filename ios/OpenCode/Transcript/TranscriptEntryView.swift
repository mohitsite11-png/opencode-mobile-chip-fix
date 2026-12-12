import ComposableArchitecture
import SwiftUI

extension View {
  /// Centres the content at `TranscriptMetrics.readableColumnWidth` when
  /// the window is wider (iPad); on a phone it fills the width as before.
  func readableColumn() -> some View {
    frame(maxWidth: TranscriptMetrics.readableColumnWidth).frame(maxWidth: .infinity)
  }
}

extension TranscriptEntry {
  var rowInsets: (top: CGFloat, bottom: CGFloat) {
    switch self {
    case let .userGroup(_, _, startsTurn):
      (startsTurn ? TranscriptMetrics.turnHalf : 0, TranscriptMetrics.turnHalf)
    case .single(.compaction):
      (TranscriptMetrics.sectionHalf, TranscriptMetrics.sectionHalf)
    case .single(.modelSwitch):
      // Set apart from the reply above, close over the message it applied to.
      (TranscriptMetrics.sectionHalf, TranscriptMetrics.flowHalf)
    case let .single(.info(id, _)) where id.hasPrefix(TranscriptTimeStamps.prefix):
      // A time sits close over the message it dates.
      (TranscriptMetrics.sectionHalf, TranscriptMetrics.compact)
    case .single, .toolGroup:
      (TranscriptMetrics.flowHalf, TranscriptMetrics.flowHalf)
    case .replyEnd:
      // Belongs to the reply above it; the next row is a new turn.
      (TranscriptMetrics.flowHalf, TranscriptMetrics.turnHalf)
    }
  }
}

extension OpenCodeQueuedInput {
  var rowInsets: (top: CGFloat, bottom: CGFloat) {
    if isCompaction { return (TranscriptMetrics.sectionHalf, TranscriptMetrics.sectionHalf) }
    return (TranscriptMetrics.turnHalf, TranscriptMetrics.turnHalf)
  }
}

extension View {
  /// Keeps a quiet row's frame at its text's line box (so gaps around it
  /// match the paragraphs') while its target fills the row's own halves.
  /// `leading` keeps the reply copy target within the screen edge.
  func rowHitTarget(
    top: CGFloat = TranscriptMetrics.flowHalf,
    bottom: CGFloat = TranscriptMetrics.flowHalf,
    leading: CGFloat = TranscriptMetrics.flowHalf
  ) -> some View {
    padding(.top, top).padding(.bottom, bottom)
      .padding(.leading, leading).padding(.trailing, TranscriptMetrics.flowHalf)
      .contentShape(.rect)
      .padding(.top, -top).padding(.bottom, -bottom)
      .padding(.leading, -leading).padding(.trailing, -TranscriptMetrics.flowHalf)
  }

  /// A 44 × 44 pt target at least (or `side`), grown evenly about the view
  /// without moving it or anything beside it. `topReach` caps how far it
  /// grows upward; the rest goes below.
  func minimumHitTarget(side: CGFloat = MinimumHitRect.side, topReach: CGFloat = .infinity) -> some View {
    contentShape(MinimumHitRect(side: side, topReach: topReach))
  }
}

/// The view's own rectangle, grown evenly to 44 pt on a short side.
nonisolated struct MinimumHitRect: Shape {
  static let side: CGFloat = 44
  var side = Self.side
  var topReach: CGFloat = .infinity

  static func rect(_ rect: CGRect, side: CGFloat = side, topReach: CGFloat = .infinity) -> CGRect {
    let dx = max(0, (side - rect.width) / 2)
    let grow = max(0, side - rect.height)
    let up = min(grow / 2, topReach)
    return CGRect(x: rect.minX - dx, y: rect.minY - up, width: rect.width + 2 * dx, height: rect.height + grow)
  }

  func path(in rect: CGRect) -> Path {
    Path(Self.rect(rect, side: side, topReach: topReach))
  }
}

/// A labelled horizontal rule, like the TUI's compaction marker.
struct TranscriptRule<Label: View>: View {
  var lineStyle = AnyShapeStyle(.quaternary)
  var labelStyle: AnyShapeStyle
  @ViewBuilder var label: Label

  var body: some View {
    HStack(spacing: TranscriptMetrics.standard) {
      Rectangle().frame(height: 1).foregroundStyle(lineStyle)
      HStack(spacing: 6) { label }
        .font(.caption)
        .foregroundStyle(labelStyle)
        .fixedSize()
      Rectangle().frame(height: 1).foregroundStyle(lineStyle)
    }
    .frame(maxWidth: .infinity)
  }
}

extension EnvironmentValues {
  /// The transcript supplies viewport tracking for named-image previews.
  /// Other Markdown surfaces keep file cards because they have no image viewport.
  @Entry var imagePreviews = false
}

enum InlineRowMetrics {
  /// Above and below each row's line inside the band: a 28 pt pitch.
  static let rowPadding: CGFloat = 4
  /// The band's own padding, so a row's line box sits as far from the
  /// hairline as code's first line does.
  static let bandPadding = TranscriptBandStyle.verticalPadding - rowPadding
}

/// A running row's calm pulse on the `AmbientClock` breath, still under
/// Reduce Motion and paused while the transcript is covered or backgrounded.
/// Its own timeline rather than `AmbientTimelineView`: a hosted cell's
/// `scenePhase` reads `.background`, so the list's gate pauses it instead.
struct InlineRowPulse: ViewModifier {
  var isActive: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.transcriptTimelineGate) private var timelineGate
  @State private var idleRevision = 0

  func body(content: Content) -> some View {
    if isActive, !reduceMotion {
      let paused = timelineGate?.isPaused == true
      TimelineView(.animation(minimumInterval: AmbientRate.foreground.minimumInterval, paused: paused)) { context in
        content.opacity(0.45 + 0.55 * Self.level(at: context.date))
      }
      .id(idleRevision)
      .onChange(of: paused) { _, _ in idleRevision &+= 1 }
    } else {
      content
    }
  }

  /// 1…0 and back over one breath, in phase with every other breath on screen.
  static func level(at date: Date) -> Double {
    1 - AmbientClock.breath(at: AmbientClock.mediaTime(for: date))
  }
}

/// The collapsed Used N header: “Used 12 tools”, or a red “· 1 failed”.
private struct InlineToolGroupHeaderLabel: View {
  var header: InlineToolGroupHeader
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  var body: some View {
    if dynamicTypeSize.isAccessibilitySize {
      let title = Text(verbatim: header.title).foregroundStyle(.secondary)
      let fact: Text? = header.failed > 0
        ? Text(verbatim: " · \(header.failed) failed").foregroundStyle(.red)
        : nil
      let cue = header.cue.map { Text(verbatim: " · \($0)").foregroundStyle(.secondary) }
      // No empty text: it would be an accessibility element with no frame.
      let tail = [fact, cue].compactMap { $0 }.reduce(nil as Text?) { joined, next in joined.map { Text("\($0)\(next)") } ?? next }
      Group {
        if let tail { Text("\(title)\(tail)") } else { title }
      }
      .monospacedDigit()
    } else {
      let rollingFont = TranscriptMetrics.metaRollingFont
      HStack(alignment: .firstTextBaseline, spacing: 0) {
        ViewThatFits(in: .horizontal) {
          RollingNumber(
            text: header.title,
            font: rollingFont
          )
          Text(verbatim: header.title)
            .monospacedDigit()
            .lineLimit(1)
        }
        .foregroundStyle(.secondary)
        if header.failed > 0 {
          RollingNumber(
            text: " · \(header.failed) failed",
            numericValue: Double(header.failed),
            font: rollingFont
          )
          .foregroundStyle(.red)
        }
        if let cue = header.cue {
          Text(verbatim: " · \(cue)")
            .foregroundStyle(.secondary)
            .fixedSize()
        }
      }
    }
  }
}

/// Value projection of a subagent session for a transcript tool row, so cells
/// render from equatable values without observing `StoreOf<SessionFeature>`.
nonisolated struct TranscriptSubagent: Equatable, Sendable {
  var title: String?
  var agent: String?
  var isKnown: Bool
  var isRunning: Bool
  var needsInput: Bool
}

extension TranscriptEntry {
  var subagentSessionIDs: [String] {
    switch self {
    case let .single(.tool(_, call)) where call.name == "subagent" || call.name == "task":
      return call.metadata["sessionID"]?.string.map { [$0] } ?? []
    case let .toolGroup(_, tools):
      return tools.compactMap { item in
        guard case let .tool(_, call) = item, call.name == "subagent" || call.name == "task" else { return nil }
        return call.metadata["sessionID"]?.string
      }
    default:
      return []
    }
  }
}

struct TranscriptEntryView: View {
  let entry: TranscriptEntry
  /// The row's identity in the list (`TranscriptRowIdentityPlan`). It keys a
  /// Used N group's disclosure, so the group stays open when a member joins
  /// ahead of its first one and its entry ID changes.
  var rowID: String?
  let server: OpenCodeServer
  let sessionID: String?
  let directory: String?
  var runErrorActions: [OpenCodeRunError.Action] = []
  var subagents: [String: TranscriptSubagent] = [:]
  /// The running reply's last text row (`MarkdownBlocksView.isGrowing`).
  var isGrowing = false
  let onPreviewImage: (TranscriptImagePreview) -> Void
  var onOpenFile: (AgentFileReference) -> Void = { _ in }
  let disclosure: TranscriptDisclosureState
  let send: (SessionFeature.Action) -> Void
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  private var agentActivityScope: String { "\(server.persistenceID)|\(sessionID ?? "draft")|transcript" }

  var body: some View {
    Group {
      switch entry {
      case let .single(item):
        itemView(item)
      case .userGroup:
        EmptyView()
      case let .toolGroup(_, tools):
        inlineToolGroupView(tools: tools)
      case let .replyEnd(_, blocks):
        LinkPreviewReplyEnd(blocks: blocks, key: rowID ?? entry.id, entryID: entry.id, disclosure: disclosure) {
          ReplyActions(blocks: blocks) { send(.copyTextTapped($0)) }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    // Only a disclosure's own fade and arriving text animate inside a row.
    .transaction { if !$0.isDisclosure, !$0.isArrival { $0.animation = nil } }
  }

  /// A labelled rule like the TUI's: running, completed (with the request's
  /// own token usage), provider compaction, cancelled, or failed with its
  /// error. A completed local summary expands in place.
  @ViewBuilder
  private func compactionView(id: String, info: OpenCodeCompaction) -> some View {
    let expandable = info.status == .completed && !info.summary.isEmpty
    let isExpanded = expandable && disclosure.compactions.contains(id)
    let failed = info.status == .failed
    let title = switch info.status {
    case .running: "Compacting context"
    case .completed: info.isProvider ? "Provider compaction" : "Context compacted"
    case .cancelled: "Compaction cancelled"
    case .failed: "Compaction failed"
    }
    let usage = info.inputTokens.flatMap { input in
      info.outputTokens.map { "\(input.formatted()) in · \($0.formatted()) out" }
    }
    let rule = TranscriptRule(
      lineStyle: failed ? AnyShapeStyle(.red.opacity(0.5)) : AnyShapeStyle(.quaternary),
      labelStyle: failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)
    ) {
      if info.status == .running {
        ProgressView().controlSize(.mini)
      } else if failed {
        Image(systemName: "xmark.circle.fill").imageScale(.small)
      }
      Text(title)
      if let usage { Text("· \(usage)").monospacedDigit() }
    }
    let label = [title, usage].compactMap { $0 }.joined(separator: ", ")
    VStack(alignment: .leading, spacing: TranscriptMetrics.standard) {
      if expandable {
        Button {
          disclosure.toggle(\.compactions, id, in: entry.id)
        } label: {
          rule.rowHitTarget(top: TranscriptMetrics.sectionHalf, bottom: TranscriptMetrics.sectionHalf)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityHint("Shows the compaction summary")
        .accessibilityIdentifier("transcript-compaction")
      } else {
        rule
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(label)
          .accessibilityIdentifier("transcript-compaction")
      }

      if failed, let message = info.errorMessage {
        Text(message)
          .font(.footnote)
          .foregroundStyle(.red)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      if isExpanded {
        MarkdownBlocksView(
          blocks: info.summary,
          server: server,
          directory: directory,
          onPreviewImage: onPreviewImage,
          onOpenFile: onOpenFile
        )
        .foregroundStyle(.secondary)
        .padding(.leading, 16)
        .disclosedTransition()
      }
    }
  }

  /// The collapsed row's label and quiet cue. With tools, “Used 12 tools”;
  /// a lone notice says what it was (“Shell finished”), several of one kind
  /// are counted (“2 subagents finished”), and any other notices are Updates.
  static func toolGroupLabel(_ tools: [OpenCodeTranscriptItem]) -> (text: String, cue: String?) {
    let toolCount = tools.count { if case .tool = $0 { true } else { false } }
    if toolCount == 0 {
      let notices = tools.compactMap { item -> (heading: String, kind: TranscriptNoticeKind?)? in
        guard case let .notice(_, text, _, kind) = item else { return nil }
        return (TranscriptNoticeKind.heading(ofNotice: text), kind)
      }
      // The label already says what failed.
      if notices.count == 1 { return (notices[0].heading, nil) }
      if let kind = notices.first?.kind, notices.allSatisfy({ $0.kind == kind }) {
        return (kind.count(notices.count), nil)
      }
      return ("Updates", toolGroupFailedNotices(tools))
    }
    let denied = tools.contains { if case let .tool(_, call) = $0 { call.decline == .denied } else { false } }
    // A denied call is an answer: a quiet cue, like a failed notice's.
    return ("Used \(toolCount) \(toolCount == 1 ? "tool" : "tools")", toolGroupFailedNotices(tools) ?? (denied ? "Denied" : nil))
  }

  /// The collapsed row's quiet cue: what failed among the group's background
  /// shell and subagent notices ("Shell failed"), which the TUI and desktop
  /// keep in view.
  static func toolGroupFailedNotices(_ tools: [OpenCodeTranscriptItem]) -> String? {
    var headings: [String] = []
    for case let .notice(_, text, true, _) in tools {
      let heading = TranscriptNoticeKind.heading(ofNotice: text)
      if !headings.contains(heading) { headings.append(heading) }
    }
    return headings.isEmpty ? nil : headings.joined(separator: ", ")
  }

  @ViewBuilder
  private func itemView(_ item: OpenCodeTranscriptItem) -> some View {
    switch item {
    case .userImages, .userFiles, .userText, .sendFailure:
      EmptyView()

    case let .info(id, text) where id.hasPrefix(TranscriptTimeStamps.prefix):
      TranscriptTimeStamp(text: text)

    case let .assistantMarkdown(id, blocks, _):
      MarkdownBlocksView(
        // Appended PR cards belong in the finished reply's link stack.
        // Filter before layout so hidden cards leave no paragraph gaps.
        blocks: blocks.filter { if case .pullRequest = $0.kind { false } else { true } },
        server: server,
        directory: directory,
        onPreviewImage: onPreviewImage,
        onOpenFile: onOpenFile,
        revealItem: id,
        isGrowing: isGrowing,
        selectionItemID: id
      )
      .frame(maxWidth: .infinity, alignment: .leading)
      .environment(\.quoteText, QuoteTextHandler { [send] text in
        send(.quoteTextTapped(text))
      })

    case let .tool(id, call):
      toolView(id: id, call: call)

    case let .compaction(id, info):
      compactionView(id: id, info: info ?? .init(status: .completed))

    case let .modelSwitch(_, model, previous, name):
      ModelSwitchRule(label: ModelSwitchLabel(model: model, previous: previous, name: name), providerID: model.providerID)

    case let .info(_, text):
      Text(text).font(.footnote).foregroundStyle(.tertiary)
        .frame(maxWidth: .infinity, alignment: .center)
    case let .notice(_, text, isError, _):
      Text(text).font(.footnote)
        .foregroundStyle(isError ? Color.red : Color.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)

    case let .runError(id, error):
      RunErrorRow(
        id: id,
        error: error,
        actions: runErrorActions,
        perform: { send(.runErrorActionTapped($0)) },
        copy: { send(.copyTextTapped($0)) }
      )
      .environment(\.agentActivityScope, agentActivityScope)

    case .undone:
      UndoneRow(redo: { send(.redoTapped) })

    case .runRetry:
      EmptyView()
    }
  }

  @ViewBuilder
  private func toolView(id: String, call: OpenCodeToolCall) -> some View {
    if call.name == "subagent" || call.name == "task" {
      subagentToolView(call)
    } else if let questions = call.questions {
      inlineQuestionView(id: id, call: call, questions: questions)
    }
  }

  private func subagentToolView(_ call: OpenCodeToolCall) -> some View {
    let childID = call.metadata["sessionID"]?.string
    let child = childID.flatMap { subagents[$0] }
    let isKnown = child?.isKnown == true
    let name = AgentDisplayName.of(child?.agent ?? call.input.object?["agent"]?.string) ?? TranscriptNoticeKind.Source.subagent.title
    let running = call.status == .running || call.status == .streaming || child?.isRunning == true
    return Button {
      if let childID { send(.subagentTapped(childID)) }
    } label: {
      // Like the desktop card, the glyph alone says this subagent is
      // working; the session's own “Working…” line stays the main run's.
      HStack(alignment: .top, spacing: 10) {
        AgentActivityGlyph(source: .subagent(SubagentActivity(
          sessionID: childID,
          phase: call.status == .error ? .failed
            : running ? (call.status == .streaming || childID == nil ? .spawning : .running)
            : .done,
          needsInput: child?.needsInput == true
        )))
        .environment(\.agentActivityScope, agentActivityScope)
        .frame(width: 18, height: 20)
        .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: TranscriptMetrics.compact) {
          Text(child?.title ?? name).font(.subheadline.weight(.medium))
          if let description = call.input.object?["description"]?.string {
            Text(description).font(.subheadline).foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          if call.status == .error {
            Text("Failed").font(.caption.weight(.medium)).foregroundStyle(.red)
          }
        }
        Spacer(minLength: 0)
        if isKnown {
          Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            .accessibilityHidden(true)
        }
      }
      .padding(12)
      .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .disabled(!isKnown)
    .accessibilityIdentifier("subagent-task")
    .accessibilityValue(call.status == .error ? "Failed" : running ? "Running" : "Completed")
    .accessibilityHint(!isKnown ? "" : "Opens the subagent’s session")
  }

  // MARK: Inline Rows

  /// “Used 12 tools”, opening to one row per tool on the band code
  /// and tables use. Grouping, notices and counting are unchanged.
  private func inlineToolGroupView(tools: [OpenCodeTranscriptItem]) -> some View {
    let key = rowID ?? entry.id
    var isExpanded = disclosure.toolGroups.contains(key)
#if DEBUG
    if TranscriptDisclosureState.labExpandsTools { isExpanded = !isExpanded }
#endif
    let images = entry.toolImageAttachments
    let movies = entry.toolMovies
    let header = InlineToolGroupHeader(tools)
    let rows = InlineToolRow.rows(tools)
    let toggle = { disclosure.toggle(\.toolGroups, key, in: entry.id, crossFades: true) }
    return VStack(alignment: .leading, spacing: TranscriptMetrics.clustered) {
      Button(action: toggle) {
        InlineToolGroupHeaderLabel(header: header)
          .font(TranscriptMetrics.metaFont(dynamicTypeSize: dynamicTypeSize))
          .rowHitTarget()
      }
      .buttonStyle(.plain)
      .accessibilityLabel(header.spoken)
      .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

      if !images.isEmpty {
        ToolImageMosaic(images: images) { selectedID in
          if let preview = TranscriptImagePreview(attachments: images, selectedID: selectedID, label: "Tool image", server: server) {
            onPreviewImage(preview)
          }
        }
      }

      if !movies.isEmpty {
        TranscriptFileChips(files: movies, onOpen: onOpenFile)
      }

      if isExpanded {
        BandClock(disclosure: disclosure, id: key, opening: true) { toolBand(rows) }
          // The band draws its own way in and out (`BandClock`, `closingBand`).
          .transition(.identity)
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("inline-band")
      }
    }
    .closingBand(disclosure, id: key, isOpen: isExpanded) { toolBand(rows) }
    // The band draws its own motion; a SwiftUI animation here would only keep
    // a closed band in the tree (and the accessibility tree) while it "leaves".
    .transaction { $0.animation = nil }
  }

  private func toolBand(_ rows: [InlineToolRow]) -> some View {
    TranscriptBand(verticalPadding: InlineRowMetrics.bandPadding) {
      VStack(alignment: .leading, spacing: 0) {
        ForEach(rows) { row in inlineToolRow(row) }
      }
    }
  }

  @ViewBuilder
  private func inlineToolRow(_ row: InlineToolRow) -> some View {
    switch row.kind {
    case let .tool(call) where call.name == "subagent" || call.name == "task":
      // The subagent card stays a card, in the band.
      subagentToolView(call).padding(.vertical, InlineRowMetrics.rowPadding)
    case .notice:
      inlineRowLabel(row, expanded: false)
        .accessibilityElement(children: .combine)
    case let .tool(call):
      inlineRowDisclosure(row, bodies: [(row.id, call)])
    case let .reads(calls):
      inlineRowDisclosure(row, bodies: Array(zip(row.memberIDs, calls)))
    }
  }

  private func inlineRowDisclosure(_ row: InlineToolRow, bodies: [(String, OpenCodeToolCall)]) -> some View {
    let expanded = disclosure.tools.contains(row.id)
    return VStack(alignment: .leading, spacing: 0) {
      Button {
        disclosure.toggle(\.tools, row.id, in: entry.id, crossFades: true)
      } label: {
        inlineRowLabel(row, expanded: expanded)
      }
      .buttonStyle(.plain)
      .accessibilityValue([row.isFailed ? "Failed" : row.isRunning ? "Running" : nil, expanded ? "Expanded" : "Collapsed"]
        .compactMap { $0 }.joined(separator: ", "))
      .accessibilityHint(expanded ? "Hide tool input and output" : "Show tool input and output")
      if expanded {
        VStack(alignment: .leading, spacing: TranscriptMetrics.clustered) {
          ForEach(bodies, id: \.0) { id, call in toolBody(id: id, call: call) }
        }
        .padding(.top, TranscriptMetrics.compact)
        .disclosedTransition()
      }
    }
  }

  /// A regular-weight name and a muted detail; only commands are mono, and
  /// only failures are marked, in red.
  private func inlineRowLabel(_ row: InlineToolRow, expanded: Bool) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Text(row.name)
        .foregroundStyle(row.isFailed ? AnyShapeStyle(.red) : AnyShapeStyle(ThemePalette.text))
        .modifier(InlineRowPulse(isActive: row.isRunning))
        .layoutPriority(1)
      if let detail = row.detail {
        Text(detail)
          .font(row.detailIsCommand ? TranscriptMetrics.toolFont : .subheadline)
          .foregroundStyle(row.isFailed ? AnyShapeStyle(.red) : AnyShapeStyle(ThemePalette.secondaryText))
          .lineLimit(expanded || dynamicTypeSize.isAccessibilitySize ? nil : 1)
      }
      if row.isDenied {
        // Denying is an answer, not a failure.
        Text("Denied").foregroundStyle(ThemePalette.secondaryText)
      }
    }
    .font(.subheadline)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, InlineRowMetrics.rowPadding)
    .contentShape(.rect)
  }

  /// “Reply to Maya · Send it”, opening to the draft or question as a muted
  /// quote and the options as offered, yours primary with a ✓. The answer
  /// leaves the header as it opens, so it shows once.
  private func inlineQuestionView(
    id: String,
    call: OpenCodeToolCall,
    questions: [OpenCodeQuestion]
  ) -> some View {
    let expanded = disclosure.tools.contains(id)
    let summary = QuestionRowSummary(questions: questions, call: call)
    let (lead, value) = summary.parts
    let decided = value.map { Text(verbatim: " · \($0)").foregroundStyle(ThemePalette.text) }
    let lines = InlineQuestion.lines(
      questions: questions,
      options: InlineQuestion.options(in: call),
      answers: call.questionAnswers,
      dismissed: summary.decline != nil,
      reason: summary.reason
    )
    let toggle = { disclosure.toggle(\.tools, id, in: entry.id, crossFades: true) }
    return VStack(alignment: .leading, spacing: TranscriptMetrics.clustered) {
      Button(action: toggle) {
        Group {
          if dynamicTypeSize.isAccessibilitySize {
            let title = Text(verbatim: lead).foregroundStyle(ThemePalette.secondaryText)
            if !expanded, let decided { Text("\(title)\(decided)") } else { title }
          } else {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
              Text(verbatim: lead).foregroundStyle(ThemePalette.secondaryText).layoutPriority(1)
              if !expanded, let decided {
                decided.disclosedTransition()
              }
            }
            .lineLimit(1)
          }
        }
        .font(TranscriptMetrics.metaFont(dynamicTypeSize: dynamicTypeSize))
        .frame(maxWidth: .infinity, alignment: .leading)
        .rowHitTarget()
      }
      .buttonStyle(.plain)
      .accessibilityLabel(summary.spoken)
      .accessibilityValue(expanded ? "Expanded" : "Collapsed")
      .accessibilityHint(expanded ? "Hides the question" : "Shows the question and your answer")
      .accessibilityIdentifier("transcript-question")
      if expanded {
        BandClock(disclosure: disclosure, id: id, opening: true) { questionBand(lines) }
          // The band draws its own way in and out (`BandClock`, `closingBand`).
          .transition(.identity)
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("inline-band")
      }
    }
    .closingBand(disclosure, id: id, isOpen: expanded) { questionBand(lines) }
    // The band draws its own motion; a SwiftUI animation here would only keep
    // a closed band in the tree (and the accessibility tree) while it "leaves".
    .transaction { $0.animation = nil }
  }

  private func questionBand(_ lines: [InlineQuestion.Line]) -> some View {
    TranscriptBand(verticalPadding: InlineRowMetrics.bandPadding) {
      VStack(alignment: .leading, spacing: 0) {
        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in inlineQuestionLine(line) }
      }
    }
  }

  private func inlineQuestionLine(_ line: InlineQuestion.Line) -> some View {
    let style: Color = switch line.kind {
    case .chosen, .decision: ThemePalette.text
    case .header, .prompt, .note: ThemePalette.secondaryText
    case .unchosen: ThemePalette.tertiaryText
    }
    return HStack(alignment: .firstTextBaseline, spacing: 6) {
      Text(verbatim: line.text)
        .font(line.kind == .header ? .caption.weight(.semibold) : .subheadline)
        .foregroundStyle(style)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
      if line.kind == .chosen {
        Image(systemName: "checkmark")
          .font(.caption.weight(.semibold))
          .foregroundStyle(ThemePalette.secondaryText)
          .accessibilityLabel("Chosen")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, InlineRowMetrics.rowPadding)
    .accessibilityElement(children: .combine)
  }

  /// The desktop app's console block: what ran (command or arguments) above
  /// a hairline, then the wrapped result. Long output folds after a screenful.
  private func toolBody(id: String, call: OpenCodeToolCall) -> some View {
    let command = call.isShell ? call.input.object?["command"]?.string?.nonEmpty : nil
    let arguments = call.arguments
    let output = call.output.joined(separator: "\n").trimmingCharacters(in: .newlines)
    return VStack(alignment: .leading, spacing: 0) {
      if command != nil || !arguments.isEmpty {
        VStack(alignment: .leading, spacing: TranscriptMetrics.compact) {
          if let command { wrappedCode(command, style: ThemePalette.text) }
          ForEach(arguments, id: \.key) { argument in
            Text("\(Text(argument.key + "  ").foregroundStyle(ThemePalette.secondaryText))\(Text(argument.value).foregroundStyle(ThemePalette.text))")
              .font(TranscriptMetrics.toolFont)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .padding(TranscriptMetrics.standard)
      }
      if !output.isEmpty || (call.error != nil && (call.decline == nil || call.declineReason != nil)) {
        if command != nil || !arguments.isEmpty { Divider() }
        VStack(alignment: .leading, spacing: TranscriptMetrics.clustered) {
          if !output.isEmpty {
            let outputKey = "\(id)-output"
            let showsAllOutput = disclosure.tools.contains(outputKey)
            let outputLines = output.split(separator: "\n", omittingEmptySubsequences: false).count
            wrappedCode(output, style: ThemePalette.secondaryText)
              .lineLimit(showsAllOutput ? nil : Self.foldedOutputLines)
            if outputLines > Self.foldedOutputLines {
              Button(showsAllOutput ? "Show Less" : "Show All \(outputLines) Lines") {
                disclosure.toggle(\.tools, outputKey, in: entry.id)
              }
              .font(.footnote.weight(.medium))
              .buttonStyle(.plain)
              .foregroundStyle(ThemePalette.secondaryText)
              .frame(minHeight: 44)
              .contentShape(.rect)
            }
          }
          if call.decline != nil {
            if let reason = call.declineReason {
              Text(reason)
                .font(TranscriptMetrics.toolFont)
                .foregroundStyle(ThemePalette.secondaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            }
          } else if let error = call.error {
            Label(error, systemImage: "exclamationmark.circle.fill")
              .font(TranscriptMetrics.toolFont)
              .foregroundStyle(.red)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .padding(TranscriptMetrics.standard)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ThemePalette.userBubble.opacity(0.6))
      }
      if let file = call.fileReference, call.status != .running, call.status != .streaming {
        Divider()
        Button { onOpenFile(file) } label: {
          HStack(spacing: TranscriptMetrics.clustered) {
            Image(systemName: file.symbolName).foregroundStyle(ThemePalette.secondaryText).accessibilityHidden(true)
            Text("Open \(file.name)").foregroundStyle(ThemePalette.text).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(ThemePalette.tertiaryText)
              .accessibilityHidden(true)
          }
          .font(.footnote.weight(.medium))
          .padding(.horizontal, TranscriptMetrics.standard)
          .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .transcriptDragSource(
          .agentFile(file: file, server: server, directory: directory),
          cornerRadius: TranscriptMetrics.controlCornerRadius
        )
        .accessibilityIdentifier("tool-open-file")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .clipShape(.rect(cornerRadius: TranscriptMetrics.controlCornerRadius))
    .overlay {
      RoundedRectangle(cornerRadius: TranscriptMetrics.controlCornerRadius)
        .strokeBorder(ThemePalette.border, lineWidth: 0.5)
    }
    .padding(.trailing, TranscriptMetrics.compact)
    .padding(.bottom, TranscriptMetrics.clustered)
  }

  private static let foldedOutputLines = 16

  private func wrappedCode(_ text: String, style: Color) -> some View {
    Text(text)
      .font(TranscriptMetrics.toolFont)
      .foregroundStyle(style)
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
  }
}

/// The settled question row's words: the header, then the answer.
struct QuestionRowSummary {
  var questions: [OpenCodeQuestion]
  var answers: [[String]]
  var decline: OpenCodeToolCall.Decline?
  var reason: String?

  init(questions: [OpenCodeQuestion], call: OpenCodeToolCall) {
    self.questions = questions
    answers = call.questionAnswers
    decline = call.decline
    reason = call.declineReason
  }

  /// The leading, quieter part and the answer that follows it.
  var parts: (lead: String, value: String?) {
    let header = questions.first?.header.nonEmpty ?? "Question"
    if questions.count > 1 {
      return decline == nil ? ("Answered \(questions.count) questions", nil) : ("\(questions.count) questions", "Dismissed")
    }
    if decline != nil { return (header, "Dismissed") }
    return (header, answer(at: 0))
  }

  var spoken: String {
    let (lead, value) = parts
    return value.map { "\(lead), \($0)" } ?? lead
  }

  func answer(at index: Int) -> String {
    if decline != nil { return reason ?? "Dismissed" }
    let values = answers[safe: index] ?? []
    return values.isEmpty ? "No answer" : values.joined(separator: ", ")
  }
}

/// The reply's copy glyph in its 44 pt slot. The Working line draws the same
/// one in the same place, so its handoff to the reply's end lands exactly on
/// the button that replaces it.
struct ReplyCopyGlyph: View {
  var copied = false
  /// The glyph, not its tap target, lines up with the reply's text: its
  /// centre is 9 pt in from the text edge.
  static let leading: CGFloat = -13
  /// How far the Copy row's targets reach below their glyphs: at least
  /// 44 pt tall in all. The links chevron beside it shares it.
  static var targetBottom: CGFloat { max(TranscriptMetrics.turnHalf, 26) }
  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  var body: some View {
    // The copy glyph sizes the row; the checkmark is shorter, and a
    // shorter row would shrink the transcript while it shows.
    Image(systemName: "square.on.square")
      .hidden()
      .accessibilityHidden(true)
      .overlay {
        Image(systemName: copied ? "checkmark" : "square.on.square")
          .contentTransition(reducedMotion ? .opacity : .symbolEffect(.replace, options: .speed(2)))
          .animation(Motion.swap.animation(reduceMotion: reducedMotion), value: copied)
      }
      .font(.subheadline)
      .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
      .foregroundStyle(.secondary)
      .frame(width: 44)
  }
}

/// Under a finished reply: copy the whole reply as Markdown.
private struct ReplyActions: View {
  let blocks: [OpenCodeMarkdownBlock]
  var onCopy: (String) -> Void = { _ in }
  @State private var copied = false

  var body: some View {
    Button(action: copy) {
      // Its 44 pt slot already starts 13 pt out from the text, 3 pt from
      // the screen's edge; the target goes no further.
      ReplyCopyGlyph(copied: copied)
        .rowHitTarget(top: TranscriptMetrics.flowHalf, bottom: ReplyCopyGlyph.targetBottom, leading: 0)
    }
    .buttonStyle(.plain)
    .transcriptDragSource(
      .markdownBlocks(blocks),
      cornerRadius: 8
    )
    .padding(.leading, ReplyCopyGlyph.leading)
    .task(id: copied) {
      guard copied else { return }
      try? await Task.sleep(for: .seconds(1.5))
      copied = false
    }
    .accessibilityLabel(copied ? "Copied" : "Copy reply")
    .accessibilityShowsLargeContentViewer {
      Label(copied ? "Copied" : "Copy reply", systemImage: copied ? "checkmark" : "square.on.square")
    }
    .accessibilityIdentifier("reply-copy")
  }

  private func copy() {
    onCopy(OpenCodeMarkdownBlock.markdown(from: blocks))
    copied = true
  }
}

/// A centred time, the day a step heavier, like Messages.
struct TranscriptTimeStamp: View {
  static let font: Font = .caption.monospacedDigit()
  let text: String

  var body: some View {
    let parts = text.split(separator: "\t", maxSplits: 1).map(String.init)
    Group {
      if parts.count == 2 {
        Text(parts[0]).fontWeight(.semibold) + Text(" \(parts[1])")
      } else {
        Text(text)
      }
    }
    .font(Self.font)
    .monospacedDigit()
    .foregroundStyle(.secondary)
    .multilineTextAlignment(.center)
    .frame(maxWidth: .infinity, alignment: .center)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(TranscriptTimeStamps.accessibilityLabel(text))
    .accessibilityIdentifier("transcript-time-stamp")
  }
}
