import ComposableArchitecture
#if DEBUG && canImport(HotReloadUI)
import HotReloadUI
#endif
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
extension SessionView {

  func composerLeadingControls(
    expanded composerExpanded: Bool,
    recording: Bool,
    fading: Animation
  ) -> some View {
      // 9 pt from the + leaves as much air after its ink as the mic leaves
      // before the trailing circle.
      HStack(alignment: .center, spacing: ComposerTunables.leadingSpacing.value) {
        // While dictating, the same + turns into the recording's ×.
        attachmentButton
          .composerFocusProbe(.plus)
          #if DEBUG
          .background {
            if ComposerExpandTrace.isEnabled {
              ComposerExpandProbeView(role: .plus)
            }
          }
          #endif

          HStack(alignment: .center, spacing: ComposerTunables.leadingSpacing.value) {
            ComposerAgentChip(store: store, isFolded: foldsComposerControls)
            OnePickerChip(
              store: store,
              controller: onePicker,
              isEnabled: composerExpanded && !onePicker.isOpen && !recording,
              onOpen: { if !composerTextTakesDoubleTap() { openOnePicker() } }
            )
            #if DEBUG
            .background {
              if ComposerExpandTrace.isEnabled {
                ComposerExpandProbeView(role: .model)
              }
            }
            #endif
            .composerHidden(foldsComposerControls)
            .composerFocusProbe(.model)
          }
          .modifier(ComposerKeyboardReveal(recording: recording, fading: fading))
          Spacer(minLength: 0)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
  }

  /// A chip tap that's really a double tap's second half on the text
  /// (`ImagePasteTextView.takesDoubleTap`).
  func composerTextTakesDoubleTap() -> Bool {
    (scrollEdgeBridge.sendTransition.input as? ImagePasteTextView)?.takesDoubleTap() == true
  }

  private var attachmentButton: some View {
    AttachmentPickerButton(
      isLoading: imageImporter.isLoading || fileImporter.isLoading,
      isOpen: attachmentMenu != .closed,
      anchors: attachmentMenuAnchors,
      press: attachmentMenuPress,
      rows: attachmentMenu == .menu && !photoSheet.isOpening ? attachmentMenuAnchors.rows : [:],
      dictation: store.dictationHold.map { hold -> AttachmentPickerButton.Dictation in
        let pose = dictationPose(hold)
        return .init(isCancelArmed: pose.cancelArmed, isEnabled: !pose.isFinishing)
      },
      onToggle: toggleAttachmentMenu,
      onChoose: chooseAttachment,
      onCancelDictation: { store.send(.micPressCancelled) },
      // Its ink as far from the glass's leading edge as from its top; the
      // expanded text inset starts on the same line.
      glyphOffset: ComposerTunables.plusInkOffset.value,
      peek: recentPeek,
      onTouchDown: plusPhotos.primeOnIntent,
      onHoldPeek: showRecentPhotos,
      onPeekChoose: { addLibraryPhotos([$0]) },
      popsOnClose: attachmentMenu == .menu && !photoSheet.isShown
    )
    // Sliding from + to the rows must not open the drawer; loading, or as
    // the recording's ×, it takes no slide.
    .excludedFromDrawerPan(isEnabled: !(imageImporter.isLoading || fileImporter.isLoading) && store.dictationHold == nil)
  }

  var requestMotion: Animation? { reducedMotion ? nil : .smooth(duration: 0.3) }

  /// The body font's line height, so an answer's first line centres on the controls.
  var bodyLineHeight: CGFloat {
    let font = UIFont.preferredFont(
      forTextStyle: ComposerTunables.textStyle.value.uiTextStyle,
      compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
    )
    return ceil(font.lineHeight + max(0, font.leading))
  }

  /// Answering a request, your own answer's mark takes +'s place. While
  /// dictating, + comes back as the recording's ×, as in the composer.
  func answerLeadingControls(_ bar: RequestBar, recording: Bool, fading: Animation) -> some View {
    let xFade = recording
      ? Motion.fadeStandard.easeOut(
        delay: reducedMotion ? 0 : Motion.contentDelay.value,
        reduceMotion: reducedMotion
      )
      : Motion.fadeFast.easeOut(reduceMotion: reducedMotion)
    return ZStack {
      attachmentButton
        // Hidden until a recording starts: then it fades in as the ×. The
        // fade sits outside the fold, so it runs on the remounted button.
        .composerHidden(!recording && settledRecording == false, fadesOnReveal: false)
        .animation(xFade) { $0.opacity(recording ? 1 : 0) }
        .allowsHitTesting(recording)
      if case let .answer(multiple, _, _, isCustom) = bar {
        Button {
          if store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            messageFieldFocused = true
          } else {
            store.send(.requestCustomMarkTapped, animation: requestMotion)
          }
        } label: {
          SelectionMark(selected: isCustom, multiple: multiple)
            // On the choices' marks, 20 pt in from the glass.
            .offset(x: RequestDockView.edge - 6 - (44 - SelectionMark.width) / 2)
            .frame(width: 44, height: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .animation(fading) { $0.opacity(recording ? 0 : 1) }
        .allowsHitTesting(!recording)
        .accessibilityHidden(recording)
        .accessibilityLabel("Your own answer")
        .accessibilityAddTraits(isCustom ? .isSelected : [])
        .accessibilityHint(store.draftShape.isEmpty ? "Type or dictate your own answer" : isCustom ? "Sets your words aside" : "Answers with your words")
        .accessibilityIdentifier("request-custom")
        .composerHidden(foldsComposerControls)
      }
    }
    .frame(width: 44, height: 44)
  }

  /// Answering a request: the composer's mic, then Send (quiet until the
  /// page has an answer, Retry after one that failed), Next on an earlier
  /// page, or Deny.
  func answerTrailingControls(_ bar: RequestBar) -> some View {
    let responding = store.dockRequestID.map { store.respondingRequestIDs.contains($0) } ?? false
    return HStack(spacing: 4) {
      secondaryMicButton
      switch bar {
      case let .decline(verb):
        Button {
          messageFieldFocused = false
          store.send(.sendTapped, animation: requestMotion)
        } label: {
          Group {
            if responding { ProgressView().controlSize(.small) } else { Text(verb.rawValue) }
          }
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
          .padding(.horizontal, 14)
          .frame(minWidth: 64, minHeight: 34)
          .background(Color(.tertiarySystemFill), in: .capsule)
          .frame(minHeight: 44)
          .contentShape(.rect)
          .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
        .buttonStyle(.plain)
        .contentShape(.accessibility, .rect)
        .padding(.trailing, 5)
        .accessibilityLabel(verb.rawValue)
        .accessibilityHint(store.draftShape.isEmpty ? "" : "Tells the agent what to do instead")
        .accessibilityIdentifier(verb == .deny ? "request-deny" : "request-decline")
        .composerHidden(foldsComposerControls)
      case .answer, .choose:
        let ready = bar.isReady
        let control = ComposerTrailingControl.send(enabled: ready)
        // The last send didn't reach the server: Send becomes Retry.
        let retries = bar.isLast && store.requestDock.dockReplyFailed
        // Settled on the server already: nothing more can send (× clears it).
        let settled = store.dockRequestID.flatMap { store.requestDock.requestFailures[$0] }?.isSettled == true
        Button {
          if bar.isLast { messageFieldFocused = false }
          store.send(.sendTapped, animation: requestMotion)
        } label: {
          ComposerControlLabel(
            systemImage: retries ? "arrow.clockwise" : bar.isLast ? "arrow.up" : "chevron.right",
            showsProgress: responding,
            font: .body.weight(.medium),
            foreground: control.foreground,
            background: ready ? control.background : AnyShapeStyle(Color(.secondarySystemFill)),
            reducedMotion: reducedMotion
          )
        }
        .buttonStyle(.plain)
        .contentShape(.accessibility, .rect)
        .disabled(!ready || responding || settled)
        .accessibilityLabel(retries ? "Retry" : bar.isLast ? "Send" : "Next")
        .accessibilityHint(ready ? "" : "Choose an answer or type your own")
        .accessibilityIdentifier(bar.isLast ? "request-send" : "request-next")
        .composerHidden(foldsComposerControls)
      }
    }
    .animation(reducedMotion ? nil : .easeOut(duration: 0.15), value: bar)
  }

  /// An agent's screen request or link came up: the keyboard and the
  /// composer's panels would stand over its card.
  func clearOverClientToolCard() {
    messageFieldFocused = false
    // Closing the + menu mustn't bring the keyboard back.
    attachmentMenuRestoresFocus = false
    showsBackgroundWork = false
    if attachmentMenu != .closed {
      withAnimation(AttachmentMenuMotion.close(reduceMotion: reducedMotion)) { attachmentMenu = .closed }
    }
    closeModelPanels()
  }

  /// A draft lists its recent projects above the composer until its first
  /// send leaves (or a call creates its session).
  var showsDraftProjects: Bool {
    store.canChooseProject && onCatchUpOpen == nil && !holdsClientToolCard
  }

  /// The first computer's starter prompts stand above the projects until
  /// the person starts composing.
  var showsStarterPrompts: Bool {
    !store.starterPrompts.isEmpty && !isComposingDraft
  }

  /// Composing, the list folds down to the chosen project, still above the
  /// composer; a call takes the composer's place, so the list stays whole.
  var isComposingDraft: Bool {
    guard store.voice == nil else { return false }
    return messageFieldFocused || store.hasPromptContent
      || store.dictationHold != nil || store.isDictating || store.isFinishingDictation
      || attachmentMenu != .closed || onePicker.isShown
  }
  var secondaryMicButton: some View {
    holdToDictateButton {
      ComposerControlLabel(
        systemImage: ComposerTunables.micSymbol,
        showsProgress: false,
        font: ComposerTunables.micFont,
        imageScale: ComposerTunables.micImageScale,
        foreground: .secondary,
        background: AnyShapeStyle(Color.clear),
        reducedMotion: reducedMotion
      )
    }
    .accessibilityLabel("Dictate message")
    .composerHidden(foldsHeldMic)
    // Expanded it sits in the leading group, collapsed beside Send: one
    // identity across both, so it glides between them instead of fading
    // out of one and into the other (Kit: “the microphone icon doesn't
    // smoothly move”).
    .matchedGeometryEffect(id: "composer-mic", in: composerMicNamespace)
    .composerFocusProbe(.mic)
  }

  /// The row has faded out under the dictation bar.
  private var foldsComposerControls: Bool {
    store.dictationHold != nil && settledRecording == true
  }

  /// A held mic owns its finger until it lifts; then it folds like the rest.
  private var foldsHeldMic: Bool {
    guard foldsComposerControls, let hold = store.dictationHold else { return false }
    return hold.isLocked || store.isFinishingDictation
  }

  /// A new recording's hold starts from nothing, before its bar mounts.
  func beginDictationHold() {
    DictationLatency.mark("press_began")
    if store.dictationHold == nil { heldComposerPresentation = composerPresentation }
    if store.dictationHold == nil || store.isFinishingDictation { dictationHoldVisuals.begin() }
    store.send(.micPressBegan)
    // Counted from the touch, not from when the bar mounts: a hold grows the
    // circle and offers the lock target about 0.1 s in, and a quick tap
    // usually locks before then and never shows them.
    holdGuides?.cancel()
    holdGuides = Task {
      try? await Task.sleep(for: .milliseconds(90))
      guard !Task.isCancelled, let hold = store.dictationHold, !hold.isLocked, !store.isFinishingDictation else { return }
      dictationHoldVisuals.showsGuides = true
    }
  }

  /// The mic's touch handling. While recording, the composer row is hidden
  /// under `DictationScopeBar`, but this view stays mounted beneath it
  /// because it owns the finger until it lifts.
  private func holdToDictateButton(@ViewBuilder label: () -> some View) -> some View {
    HoldToDictateButton(
      isEnabled: store.dictationHold?.isLocked != true,
      onBegan: { beginDictationHold() },
      onDrag: { dictationDrag = $0 },
      onArmed: { store.send(.micPressArmed($0)) },
      onReleased: { store.send(.micPressReleased) },
      onLocked: { store.send(.micPressLocked) },
      onInterrupted: { store.send(.micPressInterrupted) },
      label: label
    )
    // Sliding left to cancel must not open the drawer. Once a recording is
    // locked hands-free the mic's place is free for swipes again.
    .excludedFromDrawerPan(isEnabled: store.dictationHold?.isLocked != true)
    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(dictationRowSpace)) } action: { dictationMicFrame = $0 }
    .accessibilityAddTraits(.isButton)
    .accessibilityHint("Tap to dictate into your message, or touch and hold to record and send")
    .accessibilityAction {
      if store.isDictating {
        store.send(.dictationInsertTapped)
      } else {
        beginDictationHold()
        store.send(.micPressLocked)
      }
    }
  }

  func trailingButton(_ control: ComposerTrailingControl) -> some View {
    let steers = store.isRunning && control == .send(enabled: true)
    let persistentSend = control == .send(enabled: true) || control == .send(enabled: false)
    let visualOffset = (ComposerTunables.innerHorizontal.value + (44 - ComposerTunables.buttonDiameter.value) / 2)
      - ComposerTunables.trailingGap.value
    let label = Group {
      if persistentSend {
        ComposerSendLabel(
          enabled: control == .send(enabled: true),
          showsProgress: store.isWaitingForUploads,
          reducedMotion: reducedMotion, visualOffsetX: visualOffset
        )
      } else {
      ComposerControlLabel(
      systemImage: control.symbolName,
      showsProgress: store.isWaitingForUploads || (control == .stop && store.isInterrupting),
      font: control == .stop ? .caption.weight(.bold) : .body.weight(.medium),
      imageScale: control == .mic ? .large : .medium,
      foreground: control.foreground,
      background: control.background,
      reducedMotion: reducedMotion,
      visualOffsetX: visualOffset,
      // The mic's stand and base weigh its mass low: lifted, its blurred
      // optical centre sits on the end-cap's centre (OC-477).
      glyphRise: control == .mic ? ComposerTunables.micInkRise.value : 0
    )
      }
    }
    return Group {
      if steers {
        DeliveryMenu(onSend: { sendMessage($0 == .queue ? .queueTapped : .sendTapped) }) { label }
      } else if control == .mic {
        holdToDictateButton { label }
      } else if control == .stop {
        // Each control is its own view, so a press can't change meaning
        // when a run starts or ends under the finger.
        ComposerStopButton(onStop: { store.send(.interruptTapped) }) { label }
      } else {
        Button { sendMessage() } label: { label }
          // Faded White owns its disabled paint; avoid a second dimming pass.
          .modifier(UndimmedWhilePressed(isOn: persistentSend))
      }
    }
    .buttonStyle(.plain)
    .frame(minWidth: 44, minHeight: 44)
    .composerFocusProbe(.trailing)
    // Pins its accessibility frame to this 44 pt slot, so VoiceOver's focus
    // on it never covers the mic beside it. The request bar's Send, Next and
    // Deny do the same beside its mic.
    .contentShape(.accessibility, .rect)
    .accessibilityIdentifier(control.accessibilityLabel)
    .accessibilityLabel(
      store.isWaitingForUploads ? "Sending after uploads finish"
         : steers ? "Steer message" : persistentSend ? "Send" : control.accessibilityLabel
    )
    .accessibilityHint(
      steers ? "Steers at the next step. Touch and hold to queue after this response."
        : control == .mic ? "Touch and hold to record, then let go to send" : ""
    )
    .accessibilityValue(control == .stop && store.isInterrupting ? "Stopping" : "")
    .disabled((imageImporter.isLoading && control == .send(enabled: true)) || disablesTrailingButton(control))
    .composerHidden(control == .mic ? foldsHeldMic : foldsComposerControls)
    .animation(reducedMotion ? nil : .easeOut(duration: 0.15), value: control)
  }

  private func disablesTrailingButton(_ control: ComposerTrailingControl) -> Bool {
    switch control {
    case .stop, .mic: false
    case let .send(enabled): !enabled
    }
  }

  func dictationTrailingControls(_ controls: ComposerControls.DictationControls) -> some View {
    HStack(spacing: 4) {
      Button {
        messageFieldFocused = true
        store.send(.micTapped)
      } label: {
        ComposerControlLabel(
          systemImage: "stop.fill",
          showsProgress: controls.isFinishing,
          font: .caption.weight(.bold),
          foreground: .primary,
          background: AnyShapeStyle(Color(.tertiarySystemFill)),
          reducedMotion: reducedMotion
        )
      }
      .buttonStyle(.plain)
      .accessibilityLabel(controls.isFinishing ? "Finishing dictation" : "Stop dictation")
      .disabled(controls.isFinishing)

      Button {
        messageFieldFocused = true
        store.send(.dictationSendTapped)
      } label: {
        ComposerControlLabel(
          systemImage: "arrow.up",
          showsProgress: false,
          font: .body.weight(.medium),
          foreground: ThemePalette.sendButtonForeground,
          background: AnyShapeStyle(ThemePalette.sendButtonBackground),
          reducedMotion: reducedMotion
        )
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Send")
      .disabled(controls.isFinishing || !canSend || imageImporter.isLoading)
    }
  }

  var queuedMessages: [OpenCodeQueuedInput] {
    store.queuedInputRows.filter(\.waitsInQueuedPill)
  }

  var queuedActivity: some View {
    let count = queuedMessages.count
    return Button { showsQueuedMessages = true } label: {
      ComposerPillLabel(title: "\(count) queued", rolls: true) {
        Image(systemName: "text.bubble")
          .offset(y: ComposerTunables.queuedGlyphDrop.value)
      }
    }
    .buttonStyle(.plain)
    .passesDragsToTranscript(scrollEdgeBridge)
    .animation(reducedMotion ? BackgroundWorkMotion.fade : BackgroundWorkMotion.resize, value: count)
    .coveredByBackgroundWork()
    .matchedTransitionSource(id: "queued-messages", in: queuedMessagesZoom)
    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { scrollEdgeBridge.queuedPillFrame = $0 }
    .onDisappear { scrollEdgeBridge.queuedPillFrame = nil }
    .accessibilityIdentifier("queued-messages")
    .accessibilityLabel(count == 1 ? "1 queued message" : "\(count) queued messages")
    .accessibilityHint("Shows messages waiting for this response to finish")
    // Delivered or sent now, a message lifts out toward the transcript.
    .transition(.asymmetric(
      insertion: .scale(scale: 0.92).combined(with: .opacity),
      removal: .move(edge: .top).combined(with: .opacity)
    ))
  }

  var queuedMessagesSheet: some View {
    QueuedMessagesSheet(
      messages: queuedMessages,
      server: store.server,
      onSendNow: { store.send(.pendingInputSendNowTapped($0)) },
      onCopy: { store.send(.copyTextTapped($0)) },
      onCancel: { store.send(.pendingInputCancelTapped($0)) },
      onClose: { showsQueuedMessages = false }
    )
    .navigationTransition(.zoom(sourceID: "queued-messages", in: queuedMessagesZoom))
  }
}
