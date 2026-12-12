import ComposableArchitecture
import Foundation

@MainActor
extension PlaygroundFixtureEngine {
  // MARK: - Live Arrival Replays

  func makeTranscriptDetail(for session: OpenCodeSession) -> SessionFeature.State {
    var detail = SessionFeature.State(
      server: Self.server,
      session: session,
      cachedItems: itemsBySession[session.id] ?? [],
      initialTranscriptRequestIsExternal: false,
      isRunning: activeSessionIDs.contains(session.id)
    )
    detail.projects = Self.projects
    detail.initialTranscriptIsFresh = true
    detail.earlierHistory = (earlierItemsBySession[session.id]?.isEmpty == false)
      ? .paging(cursor: "cursor_earlier_1") : .exhausted
    return detail
  }

  /// Replays start from the selected fixture, not the previous replay's tail.
  /// A fresh detail also drops any SSE-only rows from an interrupted replay.
  func prepareTranscriptReplay(in store: StoreOf<HomeFeature>) {
    let previous = store.sessionDetail
    loadTranscriptPreset(transcriptPreset, now: currentFixtureDate)
    guard let session = sessions.first else { return }
    var detail = makeTranscriptDetail(for: session)
    detail.models = Self.modelCatalog.models
    detail.currentModel = Self.defaultModelRef
    detail.shells = shells
    detail.queuedInputs = pendingInputsBySession[session.id] ?? []
    detail.familySessions = previous?.familySessions ?? [session]
    detail.activeFamilySessionIDs = activeSessionIDs
    detail.contextUsage = previous?.contextUsage
    store.send(.playgroundSetSessionDetail(detail))
    isReplaying = true
    replayCounter += 1
  }

  private func runTranscriptReplay(
    in store: StoreOf<HomeFeature>,
    _ operation: @escaping @MainActor (PlaygroundFixtureEngine, Int) async -> Void
  ) -> Task<Void, Never> {
    prepareTranscriptReplay(in: store)
    let turn = replayCounter
    let task = Task { @MainActor [weak self] in
      guard let self, !Task.isCancelled else { return }
      defer { if !Task.isCancelled { self.isReplaying = false } }
      await operation(self, turn)
    }
    activeReplayTask = task
    return task
  }

  func deliver(_ input: OpenCodePendingInput) {
    pendingInputsBySession[Self.rootSessionID]?.removeAll { $0.id == input.id }
    itemsBySession[Self.rootSessionID, default: []].append(.userText(id: input.id, text: input.text))
    emit(.inputQueueChanged(sessionID: Self.rootSessionID, inputID: input.id))
    emit(.messageInvalidated(sessionID: Self.rootSessionID))
  }

  func settleTranscriptReplay() async {
    // Take every steer, one at a time, while Working remains below history.
    for input in pendingInputsBySession[Self.rootSessionID, default: []].filter({ $0.delivery == .steer }) {
      guard await pause(milliseconds: 350) else { return }
      deliver(input)
    }
    activeSessionIDs.remove(Self.rootSessionID)
    emit(.executionEnded(sessionID: Self.rootSessionID))

    // Queued messages belong to subsequent turns, not the running turn above.
    for input in pendingInputsBySession[Self.rootSessionID, default: []].filter({ $0.delivery == .queue }) {
      guard await pause(milliseconds: 350) else { return }
      activeSessionIDs.insert(Self.rootSessionID)
      emit(.executionStarted(sessionID: Self.rootSessionID))
      deliver(input)
      guard await pause(milliseconds: 350) else { return }
      activeSessionIDs.remove(Self.rootSessionID)
      emit(.executionEnded(sessionID: Self.rootSessionID))
    }
  }

  @discardableResult
  func playStreamReply(in store: StoreOf<HomeFeature>) -> Task<Void, Never> {
    runTranscriptReplay(in: store) { engine, turn in
      let messageID = "msg_pg_live_stream_\(turn)"
      let fullText = """
      ### Live Streamed Reply #\(turn)

      Streaming token deltas through `EventBatcher` into `SessionFeature`:

      - `TranscriptTextReveal` fades each arriving chunk over 0.2 s
      - `RowGrowth` eases the cell’s height while `BottomSpring` rides the tail

      ```swift
      let arrivalOmega = TranscriptTunables.arrivalOmega.value
      ```
      """

      engine.activeSessionIDs.insert(Self.rootSessionID)
      engine.emit(.executionStarted(sessionID: Self.rootSessionID))
      engine.emit(.contentBatch(sessionID: Self.rootSessionID, events: [
        .stepStarted(messageID: messageID),
        .textStarted(messageID: messageID, ordinal: 0),
      ]))

      let tokens = fullText.split(omittingEmptySubsequences: false, whereSeparator: { $0 == " " })
      var accumulated = ""
      var chunk = ""
      for (index, token) in tokens.enumerated() {
        let piece = (index == 0 ? "" : " ") + String(token)
        accumulated += piece
        chunk += piece
        if index % 3 == 2 || index == tokens.count - 1 {
          guard await engine.pause(milliseconds: 55) else { return }
          engine.emit(.contentBatch(sessionID: Self.rootSessionID, events: [
            .textDelta(messageID: messageID, ordinal: 0, delta: chunk),
          ]))
          chunk = ""
        }
      }

      guard await engine.pause(milliseconds: 120) else { return }
      engine.itemsBySession[Self.rootSessionID, default: []].append(
        .assistantMarkdown(id: "\(messageID)-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: accumulated))
      )
      engine.emit(.contentBatch(sessionID: Self.rootSessionID, events: [
        .textEnded(messageID: messageID, ordinal: 0, text: accumulated),
        .stepEnded(messageID: messageID),
      ]))
      await engine.settleTranscriptReplay()
    }
  }

  @discardableResult
  func playSteerAndPromote(in store: StoreOf<HomeFeature>) -> Task<Void, Never> {
    runTranscriptReplay(in: store) { engine, turn in
      let baseNow = engine.currentFixtureDate
      let firstID = Self.timestampID(date: baseNow, counter: 40 + turn * 2)
      let secondID = Self.timestampID(date: baseNow.addingTimeInterval(1), counter: 41 + turn * 2)
      let firstInput = OpenCodePendingInput(
        id: firstID,
        text: "Steer #\(turn): Promote this bubble past Working on PromotionMotion’s spring.",
        delivery: .steer
      )
      let secondInput = OpenCodePendingInput(
        id: secondID,
        text: "Second steer waiting in the run: takes the Steering label as the first promotes.",
        delivery: .steer
      )

      engine.activeSessionIDs.insert(Self.rootSessionID)
      engine.emit(.executionStarted(sessionID: Self.rootSessionID))
      guard await engine.pause(milliseconds: 180) else { return }

      engine.pendingInputsBySession[Self.rootSessionID, default: []].append(contentsOf: [firstInput, secondInput])
      engine.emit(.inputEnqueued(sessionID: Self.rootSessionID, input: firstInput))
      engine.emit(.inputEnqueued(sessionID: Self.rootSessionID, input: secondInput))

      guard await engine.pause(milliseconds: 650) else { return }
      await engine.settleTranscriptReplay()
    }
  }

  @discardableResult
  func playToolBurst(in store: StoreOf<HomeFeature>) -> Task<Void, Never> {
    runTranscriptReplay(in: store) { engine, turn in
      let messageID = "msg_pg_burst_\(turn)"
      let commands = [
        "rg -n 'TranscriptTunables' OpenCode/Transcript",
        "rg -n 'ComposerTunables' OpenCode",
        "swift test --filter TuningTests",
      ]

      engine.activeSessionIDs.insert(Self.rootSessionID)
      engine.emit(.executionStarted(sessionID: Self.rootSessionID))
      engine.emit(.contentBatch(sessionID: Self.rootSessionID, events: [
        .stepStarted(messageID: messageID),
      ]))

      for (index, command) in commands.enumerated() {
        let toolID = "call_\(messageID)_\(index)"
        let input: OpenCodeJSONValue = .object(["command": .string(command)])
        engine.emit(.contentBatch(sessionID: Self.rootSessionID, events: [
          .toolInputStarted(messageID: messageID, toolID: toolID, name: "shell"),
          .toolCalled(messageID: messageID, toolID: toolID, input: input),
        ]))
        guard await engine.pause(milliseconds: 280) else { return }
        let call = OpenCodeToolCall(
          callID: toolID,
          messageID: messageID,
          name: "shell",
          status: .completed,
          input: input,
          output: ["ok (\(index + 1)/\(commands.count))"],
          error: nil,
          metadata: [:]
        )
        engine.itemsBySession[Self.rootSessionID, default: []].append(
          .tool(id: "\(messageID)-tool-\(toolID)", call: call)
        )
        engine.emit(.contentBatch(sessionID: Self.rootSessionID, events: [
          .toolSucceeded(messageID: messageID, toolID: toolID, output: ["ok"], metadata: [:]),
        ]))
      }

      guard await engine.pause(milliseconds: 220) else { return }
      let imgToolID = "call_\(messageID)_img"
      let imgCall = OpenCodeToolCall(
        callID: imgToolID,
        messageID: messageID,
        name: "read",
        status: .completed,
        input: .object(["path": .string("screenshots/tuned-composer.png")]),
        output: ["Image read successfully"],
        error: nil,
        metadata: [:],
        images: [OpenCodeImageAttachment(id: "img_\(messageID)", data: Self.fixturePNG(index: turn, width: 400, height: 240))]
      )
      engine.itemsBySession[Self.rootSessionID, default: []].append(
        .tool(id: "\(messageID)-tool-\(imgToolID)", call: imgCall)
      )
      engine.emit(.messageInvalidated(sessionID: Self.rootSessionID))
      engine.emit(.contentBatch(sessionID: Self.rootSessionID, events: [
        .stepEnded(messageID: messageID),
      ]))
      await engine.settleTranscriptReplay()
    }
  }

  enum RequestKind { case permission, question, none }

  func setDockedRequest(_ kind: RequestKind, in store: StoreOf<HomeFeature>) {
    switch kind {
    case .none:
      pendingRequestsBySession[Self.rootSessionID] = OpenCodePendingRequests(permissions: [], forms: [])
    case .permission:
      let perm = OpenCodePermissionRequest(
        id: "perm_pg_1",
        sessionID: Self.rootSessionID,
        action: "bash",
        resources: ["bun scripts/tune.ts bake"],
        save: ["bun scripts/tune.ts *"],
        metadata: [
          "description": .string("Write tuned defaults into Swift source declarations"),
          "command": .string("bun scripts/tune.ts bake"),
        ]
      )
      pendingRequestsBySession[Self.rootSessionID] = OpenCodePendingRequests(permissions: [perm], forms: [])
    case .question:
      let form = OpenCodeFormRequest(
        id: "form_pg_1",
        sessionID: Self.rootSessionID,
        title: "Composer Proportions",
        fields: [
          OpenCodeFormField(
            key: "q0",
            type: .string,
            title: "Which bar height feels best on your phone?",
            description: " Layout",
            required: true,
            options: [
              OpenCodeFormOption(value: "Compact (46 pt)", label: "Compact (46 pt)", description: "Reference screenshot proportions"),
              OpenCodeFormOption(value: "Today (56 pt)", label: "Today (56 pt)", description: "Current shipping height"),
              OpenCodeFormOption(value: "Custom (50 pt)", label: "Custom (50 pt)", description: "Halfway between"),
            ],
            custom: true
          ),
          OpenCodeFormField(
            key: "q1",
            type: .string,
            title: "Should we bake the side margin too?",
            description: "Margin",
            required: true,
            options: [
              OpenCodeFormOption(value: "Yes, 38 pt", label: "Yes, 38 pt", description: "Matches Compact preset"),
              OpenCodeFormOption(value: "Keep 20 pt", label: "Keep 20 pt", description: "Wider composer bar"),
            ],
            custom: true
          ),
        ],
        metadata: ["kind": .string("question")]
      )
      pendingRequestsBySession[Self.rootSessionID] = OpenCodePendingRequests(permissions: [], forms: [form])
    }
    emit(.attentionChanged(askedSessionID: kind == .none ? nil : Self.rootSessionID))
    guard var detail = store.sessionDetail else { return }
    let reqs = pendingRequestsBySession[Self.rootSessionID] ?? OpenCodePendingRequests(permissions: [], forms: [])
    detail.permissionRequests = reqs.permissions
    detail.formRequests = reqs.forms
    detail.formAnswers = Dictionary(uniqueKeysWithValues: reqs.forms.map { ($0.id, $0.defaultAnswers) })
    detail.hasLoadedPendingRequests = true
    if detail.wantsRequestDock, !detail.isAnsweringRequest {
      detail.beginAnswering()
    } else if !detail.wantsRequestDock, detail.isAnsweringRequest {
      detail.endAnswering()
    }
    store.send(.playgroundSetSessionDetail(detail))
  }

  func showNewMessagesDivider(in store: StoreOf<HomeFeature>) {
    guard store.sessionDetail != nil else { return }
    store.send(.sessionDetail(.presented(.visibilityChanged(false))))
    // Append a fresh arrival while "away", then return so the New divider places above it.
    replayCounter += 1
    let newID = Self.timestampID(date: currentFixtureDate, counter: 80 + replayCounter)
    let newReplyID = "\(newID)-reply"
    itemsBySession[Self.rootSessionID, default: []].append(contentsOf: [
      .userText(id: newID, text: "Arrived while you were away — sits right under the New divider.", source: .session(id: "ses_other")),
      .assistantMarkdown(
        id: newReplyID,
        blocks: OpenCodeMarkdownBlock.blocks(from: "The **New** divider marks the first message not in `newMessagesBaseline` when you return.")
      ),
    ])
    emit(.messageInvalidated(sessionID: Self.rootSessionID))
    store.send(.sessionDetail(.presented(.visibilityChanged(true))))
  }
}
