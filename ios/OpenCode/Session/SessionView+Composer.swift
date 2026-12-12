import ComposableArchitecture
#if DEBUG && canImport(HotReloadUI)
import HotReloadUI
#endif
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
extension SessionView {

  var composerArea: some View {
    ComposerKeyboardMorph(
      focused: messageFieldFocused || onePicker.searchFocused,
      expanded: composerPresentation.expanded,
      pinned: composerPinnedExpanded,
      reducedMotion: reducedMotion
    ) {
      composerAreaContent
    }
  }

  private var composerAreaContent: some View {
    #if DEBUG
    OnePickerPerfProbe.count(&OnePickerPerfProbe.composerEvaluations)
    #endif
    let pillGap = ComposerTunables.pillGap.value
    let horizontalMargin = onCatchUpOpen == nil ? ComposerTunables.horizontalMargin.value : CatchUpMetrics.composerClearance.left
    return VStack(spacing: pillGap) {
      composerPills
        .hiddenUnderComposerPanel(composerPanelCovers)
      if let error = store.settledRequestLoadError {
        ComposerBanner(
          systemImage: "exclamationmark.triangle.fill",
          iconStyle: .orange,
          title: "Couldn’t Load Requests",
          detail: error,
          action: "Retry"
        ) { store.send(.refreshRequestsTapped) }
        .accessibilityIdentifier("request-load-error")
        .motionMicroTransition()
        .hiddenUnderComposerPanel(composerPanelCovers)
      }
      if let connection = listContext.connection {
        ServerConnectionPill(notice: connection, onAction: onConnectionAction)
          .motionMicroTransition()
            .hiddenUnderComposerPanel(composerPanelCovers)
      }
      composerCapsule
        .hiddenUnderFloatingCall(floatingCallCovers)
        .environment(\.composerGlassOwnedByOnePicker, composerGlassOwnedByOnePicker)
        .background {
          OnePickerComposerProbe(controller: onePicker)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .modifier(OnePickerComposerFade(motion: onePicker.motion))
        #if DEBUG
        .background { if ComposerMorphTrace.isEnabled { PhotoReturnComposerProbe() } }
        #endif
        .handsGlassOver(
          to: photoSheet, reduceMotion: reducedMotion,
          isEnabled: true, returnsImmediately: true,
          sinksUnderSheet: true,
          pulledDown: { [photoSheetPresentation, photoSheet] in
            max(0, photoSheetPresentation.detent.top + photoSheet.drag - photoSheetPresentation.detent.compactTop)
          }
        )
        // The photo sheet grows over where the composer stands.
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
          scrollEdgeBridge.composerFrame = frame
          photoFlights.composer(frame)
        }
    }
      .frame(maxWidth: .infinity)
      // Without pills, the jump button floats where their row would be, so
      // showing it never changes the transcript's insets.
      .overlay(alignment: .topTrailing) {
        if !hasComposerPills {
          jumpToLatestButton(isShown: scrollEdgeBridge.showsJumpButton && !holdsClientToolCard)
            .hiddenUnderComposerPanel(composerPanelCovers)
            // Above a resting orb too, which stands where the pills would.
            .modifier(OrbClearanceLift(clearance: orbClearance, base: 44 + pillGap))
        }
      }
      // A draft's recent projects stand above the composer as an overlay,
      // like the jump button: folding them, or their leaving on the first
      // send, never changes the transcript's insets, so nothing in it moves.
      .overlay(alignment: .top) {
        // A zero-height edge at the area's top that the list stands on.
        Color.clear
          .frame(height: 0)
          .overlay(alignment: .bottom) {
            if showsDraftProjects {
              VStack(spacing: StarterPromptTunables.listGap.value) {
                if showsStarterPrompts {
                  StarterPromptList(prompts: store.starterPrompts) { store.send(.starterPromptTapped($0)) }
                    .transition(.opacity)
                }
                DraftProjectList(
                  identity: store.taskIdentity,
                  projects: store.recentProjects,
                  chosen: store.draftProject,
                  isComposing: isComposingDraft,
                  onPick: { store.send(.draftProjectTapped($0)) },
                  onAll: { store.send(.projectButtonTapped) }
                )
              }
              .transition(.opacity)
                    .hiddenUnderComposerPanel(composerPanelCovers)
            }
          }
          // A stack's spacing above whatever comes first, and the resting
          // orb's room: it stands over the area's top.
          .modifier(OrbClearanceLift(clearance: orbClearance, base: pillGap))
      }
      .animation(Motion.microIn.animation(scrollEdgeBridge.showsJumpButton ? .enter : .exit, reduceMotion: reducedMotion), value: scrollEdgeBridge.showsJumpButton)
      // The list leaving, and folding down to its chosen row and back. The
      // keyboard carries the whole area up on its own quick curve (about
      // 0.25 s to settle, and it starts a few frames before focus reaches
      // here); the chosen row's glide onto the composer folds on `collapse`,
      // so the two add up to one motion that never overshoots and sinks.
      .animation(composerColumnAnimation(opening: showsDraftProjects), value: showsDraftProjects)
      .animation(composerColumnAnimation(opening: !isComposingDraft), value: isComposingDraft)
      .animation(composerColumnAnimation(opening: listContext.connection != nil), value: listContext.connection != nil)
      .animation(composerColumnAnimation(opening: store.settledRequestLoadError != nil), value: store.settledRequestLoadError != nil)
      .padding(.top, 6)
      // `safeAreaInset` supplies the home-indicator clearance when the
      // keyboard is hidden; with the keyboard up the pill needs its own
      // breathing room so it doesn't sit flush against the keys, and the
      // area widens to the same small margin at its sides.
      .modifier(ComposerKeyboardSpacing(sides: (composerSideMargin, composerKeyboardSideMargin), safeBottom: composerSafeBottom))
      .sheet(isPresented: $showsQueuedMessages) { queuedMessagesSheet }
  }

  private var composerPills: some View {
    composerPillStack
      .animation(composerColumnAnimation(opening: !queuedMessages.isEmpty), value: queuedMessages.map(\.id))
      .animation(composerColumnAnimation(opening: store.hasBackgroundWork), value: store.hasBackgroundWork)
      .animation(composerColumnAnimation(opening: callCapsuleStatus != nil), value: callCapsuleStatus)
  }

  /// A row joining or leaving the composer's column (the pill row, the
  /// connection pill, a draft's projects): its height and the column's top
  /// move on one spring, `layout` opening and `collapse` closing, wherever
  /// the change is animated. Reduce Motion fades.
  func composerColumnAnimation(opening: Bool) -> Animation {
    Motion.layout.animation(opening ? .enter : .exit, reduceMotion: reducedMotion)
  }

  /// A panel grown out of the composer, or the Living Orb's card, stands over what sits above it.
  var composerPanelCovers: Bool {
    onePicker.isOpen || autocompleteController.isOpen
      || floatingCallCovers
  }

  /// A touch another control owns (a held mic, the attachment menu's press,
  /// the level's hold and scrub) or a panel grown out of the composer: a
  /// downward drag there is that control's, never the keyboard's dismissal.
  /// Read once as each drag first reports (`ComposerSwipeOwnership`), not
  /// as it ends; and a drag that starts on the level or + is theirs by
  /// place, since a quick flick can reach here before their own gestures.
  static func composerSwipeYields(
    dictationHold: SessionFeature.State.DictationHold? = nil,
    attachmentMenu: AttachmentMenuPhase = .closed,
    attachmentMenuTouching: Bool = false,
    photoSheetShown: Bool = false,
    recentPeekShown: Bool = false,
    plusCameraExpanded: Bool = false,
    showsBackgroundWork: Bool = false,
    autocompleteShown: Bool = false,
    requestPanelTracking: Bool = false,
    requestPanelBottom: CGFloat? = nil,
    start: CGPoint? = nil,
    controlFrames: [CGRect] = []
  ) -> Bool {
    let covered = dictationHold != nil || attachmentMenu != .closed || attachmentMenuTouching
      || photoSheetShown || recentPeekShown || plusCameraExpanded
      || showsBackgroundWork || autocompleteShown
      || requestPanelTracking
    guard !covered else { return true }
    guard let start else { return false }
    // A docked request's panel sits above the composer: its drags fold it.
    if let requestPanelBottom, requestPanelBottom > 0, start.y < requestPanelBottom { return true }
    return controlFrames.filter { $0 != .zero }.contains { $0.insetBy(dx: -4, dy: -4).contains(start) }
  }

  var composerSwipeYields: Bool { composerSwipeYields(from: nil) }

  func composerSwipeYields(from start: CGPoint?) -> Bool {
    onePicker.isShown || Self.composerSwipeYields(
      dictationHold: store.dictationHold,
      attachmentMenu: attachmentMenu,
      attachmentMenuTouching: attachmentMenuPress.isTouching,
      photoSheetShown: photoSheet.isShown,
      recentPeekShown: recentPeek.isShown,
      plusCameraExpanded: plusCamera.expanded,
      showsBackgroundWork: showsBackgroundWork,
      autocompleteShown: autocompleteController.isShown,
      requestPanelTracking: requestPanelGesture.isTracking,
      requestPanelBottom: docksRequest ? attachmentMenuAnchors.composer.minY : nil,
      start: start,
      controlFrames: [onePicker.chipFrame, attachmentMenuAnchors.button]
    )
  }

  var hasComposerPills: Bool {
    store.hasBackgroundWork || !queuedMessages.isEmpty || callCapsuleStatus != nil
  }

  /// The call's status pill: reconnecting, or a lost call.
  var callCapsuleStatus: VoiceCallStatus? { callStore?.composerStatus }

  /// The jump button in the pill rows.
  private var showsPillJump: Bool { scrollEdgeBridge.showsJumpButton && !holdsClientToolCard }

  /// The pill rows' layout and where Jump to latest stands: `ComposerPillRows`.
  @ViewBuilder private var composerPillStack: some View {
    let hasActivity = store.hasBackgroundWork
    let hasQueued = !queuedMessages.isEmpty
    let callStatus = callCapsuleStatus
    if hasActivity || hasQueued || callStatus != nil {
      ComposerPillRows(
        hasActivity: hasActivity,
        hasCall: callStatus != nil,
        hasQueued: hasQueued,
        activity: { backgroundActivity },
        activityProbe: { BackgroundWorkCapsuleSpace(
          agents: store.activeSubagents.count, shells: store.backgroundShells.count, scripts: store.backgroundScripts.count
        ) },
        call: {
          if let callStatus {
            VoiceCallStatusCapsule(status: callStatus) { callStore?.send($0.action) }
            .motionMicroTransition()
          }
        },
        queued: { queuedActivity },
        queuedProbe: {
          ComposerPillLabel(title: "\(queuedMessages.count) queued", rolls: true) { Image(systemName: "text.bubble") }
            .environment(\.isRollingNumberSizingOnly, true)
        },
        rowJump: { jumpToLatestButton(isShown: showsPillJump, collapsesSlot: $0) },
        floatingJump: {
          // Above a resting orb too.
          jumpToLatestButton(isShown: showsPillJump)
            .modifier(OrbClearanceLift(clearance: orbClearance, base: 44 + ComposerTunables.pillGap.value))
        }
      )
    }
  }

  private func jumpToLatestButton(isShown: Bool, collapsesSlot: Bool = false) -> some View {
    JumpToLatestPill(isShown: isShown, collapsesSlot: collapsesSlot) { scrollEdgeBridge.jumpRequest += 1 }
      .passesDragsToTranscript(scrollEdgeBridge, isEnabled: isShown)
  }

  /// The capsule's place in the pill row. The capsule itself, its glass,
  /// tap and accessibility, is drawn by `backgroundWork` above, in the glass
  /// container it morphs into the panel in.
  private var backgroundActivity: some View {
    BackgroundWorkCapsuleSpace(
      agents: store.activeSubagents.count, shells: store.backgroundShells.count, scripts: store.backgroundScripts.count
    )
      .backgroundActivityAnchor()
      .transition(.identity)
  }

  func sendMessage(_ action: SessionFeature.Action = .sendTapped) {
    if case .returnKeyTapped = action, !canSend {
      store.send(action)
      return
    }
    guard store.canSendPrompt, !store.hasPendingRequests else { return }
    // A send that waits for uploads lands later; the flight would snapshot now.
    let flies = !store.isUploadingFiles && (store.session != nil || store.draftProject != nil)
    if flies { scrollEdgeBridge.sendTransition.prepare(reduceMotion: reducedMotion, attachments: store.pendingAttachments) }
    if !store.pendingAttachments.isEmpty {
      SentImageFlight.probe("send flies=\(flies) uploading=\(store.isUploadingFiles) attachments=\(store.pendingAttachments.count)")
    }
    // The list lands it: on its bubble, its dim steering row, or the pill.
    let generation = store.sendGeneration
    #if DEBUG
    ComposerExpandTrace.shared.textInput = scrollEdgeBridge.sendTransition.input
    ComposerExpandTrace.shared.begin("send")
    #endif
    if scrollEdgeBridge.sendTransition.images.isActive {
      // The attachment row leaves under the same critical spring as its copies.
      // sendImageDuration is the 99.5% time; SwiftUI's duration is 2π / omega.
      // motion-allow: raw-spring -- signature Send: the row clears on its flying copies' own spring
      let clears: Animation = .spring(duration: TranscriptTunables.sendImageDuration.value * 2 * .pi / 7.43, bounce: 0)
      withAnimation(reducedMotion ? Motion.reduced.animation(reduceMotion: true) : clears) { store.send(action) }
    } else {
      // A multiline draft's clear shrinks the composer on the flight's spring.
      let input = scrollEdgeBridge.sendTransition.input as? ImagePasteTextView
      withAnimation(input?.sendShrinkAnimation(reduceMotion: reducedMotion)) { store.send(action) }
    }
    // Nothing went (a failed upload): the snapshot mustn't linger.
    if flies, store.sendGeneration == generation { scrollEdgeBridge.sendTransition.cancelPrepared() }
  }

  /// Mid-run sends steer at the next step unless explicitly queued from the menu.
  /// Send stays available while files upload: the message goes once they land.
  /// Earlier sends still on their way never disable it: the outbox delivers
  /// them in order.
  var canSend: Bool {
    store.hasPromptContent && !store.pendingFiles.contains(where: \.isFailed)
  }

  var wantsLocationAttachment: Bool {
    store.pendingLocation != nil || store.isLocating
  }

  private var hasNonLocationComposerAttachments: Bool {
    !store.pendingAttachments.isEmpty || !store.pendingFiles.isEmpty
      || !photoFlights.reservedAttachments.isEmpty
  }

  /// What sets the row's height: reserved photos held for their first
  /// frame (`PhotoFlights.holdsReservedRow`) mount but don't open it yet.
  private var opensNonLocationAttachments: Bool {
    !store.pendingAttachments.isEmpty || !store.pendingFiles.isEmpty
      || (!photoFlights.reservedAttachments.isEmpty && !photoFlights.holdsReservedRow)
  }

  private var hasComposerAttachments: Bool {
    hasNonLocationComposerAttachments || wantsLocationAttachment || locationGate.isMounted
  }

  var composerPresentation: (expanded: Bool, controls: ComposerControls) {
    // A held mic keeps the composer exactly as it was: the touch belongs to
    // the mic button, which must stay mounted in place until it lifts. A run
    // starting or ending meanwhile would otherwise move the mic between
    // Send's place and the place beside it, a new view mid-press.
    let holding = store.dictationHold != nil
    if holding, let heldComposerPresentation { return heldComposerPresentation }
    let dictationActive = (store.isDictating || store.isFinishingDictation) && !holding
    // Answering a request, the field stays on the control row (`ComposerLayout.inline`);
    // a draft keeps its control row showing, so the model is at hand.
    // The model controls live in the expanded composer: it stays expanded
    // while their panels are drawn, so the glass shrinks back onto it.
    let expanded = !store.isAnsweringRequest && (store.isDraft || messageFieldFocused || dictationActive || !store.draftShape.isEmpty
      || hasComposerAttachments || store.dictationError != nil || onePicker.isShown
      || (attachmentMenu != .closed && attachmentMenuRestoresFocus)
      || (photoSheet.isShown && photoSheetRestoresFocus) || photoFlights.isFlying)
    let hasReservedPhotos = !photoFlights.reservedAttachments.isEmpty
    let canSendWithReserved = canSend || (hasReservedPhotos && !store.pendingFiles.contains(where: \.isFailed))
    var controls = ComposerControls.make(
      isDictating: store.isDictating && !holding,
      isFinishing: store.isFinishingDictation && !holding,
      isRunning: store.isRunning,
      canSend: canSendWithReserved,
      expanded: expanded,
      keepsSendVisible: true
    )
    // A floating call holds the mic: the composer offers only typing.
    if callOwnsAudio || callLanding, controls.trailing == .mic || controls.secondaryMic != .none {
      if controls.trailing == .mic { controls.trailing = .send(enabled: false) }
      controls.secondaryMic = .none
    }
    return (expanded, controls)
  }

  private var composerPinnedExpanded: Bool {
    if store.dictationHold != nil, let heldComposerPresentation { return heldComposerPresentation.expanded }
    return !store.isAnsweringRequest && (store.isDraft || !store.draftShape.isEmpty || hasComposerAttachments
      || store.isDictating || store.isFinishingDictation || store.dictationError != nil
      || onePicker.isShown
      || (attachmentMenu != .closed && attachmentMenuRestoresFocus)
      || (photoSheet.isShown && photoSheetRestoresFocus) || photoFlights.isFlying)
  }

  /// The composer's swipe, from either the expanded capsule or the folded bar.
  /// A swipe down over the focused field drops the keyboard; a swipe up from
  /// the closed band raises it. `endsOwnership` releases the drag the control
  /// was holding; `usesPredictedEnd` lets a short, fast fling count (the folded
  /// bar only reads the travelled distance).
  private func composerSwipe(
    _ value: DragGesture.Value,
    ownership: ComposerSwipeOwnership,
    endsOwnership: Bool = false,
    usesPredictedEnd: Bool
  ) {
    let textView = scrollEdgeBridge.sendTransition.input as? ImagePasteTextView
    let beganFocused = ownership.beganFocused(startLocation: value.startLocation, isFocused: messageFieldFocused)
    let yields = ownership.yields(
      startLocation: value.startLocation,
      isFocused: messageFieldFocused,
      textClaims: textView?.isSwipeYieldedToText == true,
      yieldsNow: composerSwipeYields(from: value.startLocation)
        || composerSelectionClaims(value.startLocation)
        || (messageFieldFocused ? textView?.isScrollingUp == true : textView?.isScrollingDown == true)
    )
    if beganFocused {
      let dismisses = ComposerSwipeDown.shouldDismissKeyboard(
        translation: value.translation,
        predictedEndTranslation: usesPredictedEnd ? value.predictedEndTranslation : .zero,
        isFocused: messageFieldFocused,
        isHoldingMic: yields,
        isScrollingUp: textView?.isScrollingUp == true
      )
      if dismisses { dismissComposerKeyboard() }
    } else if composerSwipeUpBandContains(value.startLocation),
              ComposerSwipeDown.shouldFocusKeyboard(
                translation: value.translation,
                predictedEndTranslation: value.predictedEndTranslation,
                isFocused: messageFieldFocused,
                isHoldingMic: yields || textView?.isSwipeYieldedToHold == true,
                isScrollingDown: textView?.isScrollingDown == true
              ) {
      focusComposerFromSwipe()
    }
    if endsOwnership { ownership.ended() }
  }

  /// Keep the field and controls mounted while layout changes, preserving focus,
  /// selection, and attachment-picker state through the expansion animation.
  /// A call's rows grow out of the same glass.
  private var composerCapsule: some View {
    let docksRequest = docksRequest
    let showsRequestPanel = holdsRequestPanelRoom || lingersRequestPanel
    let (callRoom, showsCallRows) = callRowsRoom(showsRequestPanel: showsRequestPanel)
    let showsAutocomplete = !showsRequestPanel && !showsCallRows
    let autocompleteExtent = showsCallRows ? callRoom : showsAutocomplete ? autocompleteController.glassExtent : 0
    let base = ZStack(alignment: .bottom) {
      // A pending request's panel grows up out of the composer on its
      // glass, and the composer's row below it becomes your own answer.
      composer
        .composerSwap(reducedMotion: reducedMotion)
    }
    .composerSurface(
      panel: composerSurfacePanel(docksRequest: docksRequest, showsRequestPanel: showsRequestPanel, showsCallRows: showsCallRows),
      // Laid out from its arrival until its glass has folded.
      panelExtent: showsRequestPanel ? activeRequestPanelHeight : autocompleteExtent,
      // Under Reduce Motion the glass keeps its reach while it fades.
      panelReveal: lingersRequestPanel ? activeRequestPanelHeight : autocompleteExtent,
      panelShown: docksRequest || callRoom > 0 || (showsAutocomplete && (reducedMotion ? autocompleteController.isOpen : autocompleteController.isShown)),
      controlsTakeTouches: composerPresentation.expanded, panelHidden: floatingCallCovers
    )
    .simultaneousGesture(
      DragGesture(minimumDistance: 10, coordinateSpace: .named(AttachmentMenuAnchors.space))
        .onChanged { value in
          composerSwipe(value, ownership: capsuleSwipeOwnership, usesPredictedEnd: true)
        }
        .onEnded { value in
          composerSwipe(value, ownership: capsuleSwipeOwnership, endsOwnership: true, usesPredictedEnd: true)
        }
    )
    .background { ComposerKeyboardDismissal(input: { scrollEdgeBridge.sendTransition.input }) }
    // The panel is drawn above the bar's frame; the session makes room for
    // it as it grows and keeps it until the glass has folded, so nothing
    // under the panel moves while it shows. A call's bar never leaves it.
    // With and without the panel's room, as laid out frame by frame (the
    // room animates): their difference is the room, exactly, mid-animation too.
    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bar in
      requestPanelMeasures.inputs.bar = bar
      syncRequestPanelInputs()
    }
    .padding(.top, requestPanelRoom + callRoom)
    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { capsule in
      requestPanelMeasures.inputs.capsule = capsule
      syncRequestPanelInputs()
    }
    .onChange(of: docksRequest) { syncRequestPanelInputs() }
    // The glass grows and folds on the panel's springs. A leaving request's
    // room is released once its fold has landed (`requestPanelFolded`): the
    // fold's own completion, so slow motion and a retargeted fold hold it.
    .transaction(value: docksRequest) { [fold = requestPanelFold] transaction in
      transaction.animation = RequestPanelReveal.animation(opening: docksRequest, reducedMotion: reducedMotion)
      guard !docksRequest else { return }
      // `requestPanelLeft` counts this leave once the change lands.
      transaction.addAnimationCompletion { requestPanelFolded(fold: fold &+ 1) }
    }
    .onAppear {
      if docksRequest {
        requestPanelIdentity = store.taskIdentity
        requestRoomHeld = true
      }
    }
    .onChange(of: docksRequest) { _, docked in
      // The keyboard never carries over: the message's into an answer, or
      // an answer's back into the message.
      messageFieldFocused = false
      requestPanelFold &+= 1
      guard docked else { return requestPanelLeft() }
      requestPanelIdentity = store.taskIdentity
      requestPanelLingers = false
      withAnimation(RequestPanelReveal.animation(opening: true, reducedMotion: reducedMotion)) { requestRoomHeld = true }
      // Back before its leave was over, the panel is still drawn, and what
      // changed it meanwhile (its fold, a page) wasn't followed: its height
      // may never change again, so the glass takes it as laid out now.
      if let height = requestPanelGesture.laidOut { followRequestPanel(height: height) }
      showsBackgroundWork = false
      // The call's card makes way in `floatingCallCoverage`.
      if attachmentMenu != .closed {
        withAnimation(AttachmentMenuMotion.close(reduceMotion: reducedMotion)) { attachmentMenu = .closed }
      }
      closeModelPanels()
    }
    .onChange(of: holdsClientToolCard) { _, held in if held { clearOverClientToolCard() } }
    .background {
      // Behind the composer, so its × stays reachable: a tap anywhere else
      // or a downward drag dismisses the menu or the photo card.
      switch ComposerDismissTarget.current(
        attachmentMenuOpen: attachmentMenu != .closed,
        autocompleteOpen: store.autocomplete.isOpen,
        autocompleteDrawn: showsAutocomplete && !floatingCallCovers
      ) {
      case .attachmentMenu:
        AttachmentMenuDismissArea(onDismiss: closeAttachmentMenu, extent: 4_000)
      case .autocomplete:
        AttachmentMenuDismissArea(onDismiss: { store.send(.autocomplete(.dismissed)) }, extent: 4_000)
      case nil:
        EmptyView()
      }
    }
    // Above the glass, so its rim never crosses the hold circle.
    .overlay(alignment: .bottom) {
      if let hold = shownDictationHold {
        DictationHoldLayer(
          pose: dictationPose(hold),
          micFrame: dictationMicFrame,
          barFrame: dictationBarFrame,
          capsuleHeight: dictationCapsuleGeometry.height
        )
        .modifier(DictationBarPresence(isLeaving: store.dictationHold == nil, reducedMotion: reducedMotion, onLeft: dictationBarLeft))
        .transition(DictationBarTransition.appearing(reducedMotion: reducedMotion))
      }
    }
    .animation(dictationFoldAnimation(recording: store.dictationHold != nil), value: store.dictationHold != nil)
    // Keyed on what's drawn, not the words each hypothesis changes.
    .onChange(of: store.dictationHold?.pose) { _, _ in
      let hold = store.dictationHold
      let recording = store.isPreparingDictation || store.isDictating || hold != nil
      dictationRetention.holdChanged(to: hold, identity: store.taskIdentity, recording: recording)
      if hold == nil {
        dictationHoldVisuals.end()
        heldComposerPresentation = nil
      }
    }
    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dictationCapsuleGeometry.height = $0 }
    #if DEBUG
    .background { if ComposerExpandTrace.isEnabled { ComposerExpandProbeView(role: .capsule) } }
    #endif
    .coordinateSpace(.named(dictationRowSpace))
    // The inline photo picker can't stay under a call's transcript.
    .onChange(of: hasCall) { _, hasCall in
      guard hasCall, attachmentMenu != .closed else { return }
      withAnimation(AttachmentMenuMotion.close(reduceMotion: reducedMotion)) { attachmentMenu = .closed }
    }
    return attachComposerAutocomplete(to: base)
  }

  private var holdsRequestPanelRoom: Bool {
    docksRequest || (requestRoomHeld && requestPanelIdentity == store.taskIdentity)
  }

  private var composerGlassOwnedByOnePicker: Bool {
    guard canPresentOnePickerMorph,
          !holdsRequestPanelRoom, !lingersRequestPanel else { return false }
    return onePicker.isShown
  }

  private var lingersRequestPanel: Bool {
    docksRequest || (requestPanelLingers && requestPanelIdentity == store.taskIdentity)
  }

  /// The room the session makes above the bar for the request panel.
  var requestPanelRoom: CGFloat {
    holdsRequestPanelRoom || lingersRequestPanel ? activeRequestPanelHeight : 0
  }

  /// The tallest the request panel may be so the composer stays under the
  /// header. A tall request with the keyboard up on a smaller phone would
  /// overflow the room, and SwiftUI centres the overflow, carrying the
  /// pills over the header and its container off its own buttons (OC-471).
  var requestPanelMaxHeight: CGFloat? {
    let inputs = requestPanelInputs
    return RequestPanelFit.panelCap(
      room: inputs.room,
      header: headerHeight,
      chrome: RequestPanelFit.chrome(composer: inputs.composer, capsule: inputs.capsule, bar: inputs.bar)
    )
  }

  /// Copies the latest heights for the cap while a request panel holds room
  /// (or is docking), and only when they changed.
  func syncRequestPanelInputs() {
    guard docksRequest || requestPanelRoom > 0 else { return }
    let inputs = requestPanelMeasures.inputs
    if inputs != requestPanelInputs { requestPanelInputs = inputs }
  }

  /// The panel's room: its measured height, never more than the cap the
  /// panel is laid out under in this same pass, so as the keyboard rises the
  /// room shrinks with the panel and never leaves it reaching past the header.
  private var activeRequestPanelHeight: CGFloat {
    let height = docksRequest || requestPanelIdentity == store.taskIdentity ? requestPanelHeight : 0
    return RequestPanelFit.room(measured: height, cap: requestPanelMaxHeight)
  }

  @ViewBuilder
  private func composerSurfacePanel(docksRequest: Bool, showsRequestPanel: Bool, showsCallRows: Bool) -> some View {
    if showsRequestPanel || docksRequest {
      requestPanel(isShown: docksRequest)
    } else if showsCallRows, let callStore {
      VoiceCallRowsPanelContent(store: callStore, panel: callRowsPanel, live: callRows)
    } else {
      ComposerAutocompletePanel(controller: autocompleteController) { rowID in
        store.send(.autocomplete(.rowChosen(rowID)))
      }
    }
  }

  /// The pending request's panel, set on the bar by the composer's glass
  /// (`composerSurface(panel:panelExtent:panelReveal:panelShown:)`), which reveals it
  /// from the bar up and folds back over it while a leaving request fades
  /// in place (`RequestDockView.lastShown`).
  private func requestPanel(isShown: Bool) -> some View {
    RequestPanelCap(cap: requestPanelMaxHeight, gesture: requestPanelGesture) {
      RequestDockView(store: store, isKeyboardUp: messageFieldFocused, gesture: requestPanelGesture, cap: requestPanelMaxHeight)
    }
      // The glass's shape, for controls concentric with its corners.
      .containerShape(.rect(cornerRadius: RequestDockView.cornerRadius))
      .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { delivered in
        // A leaving panel keeps its height while the glass folds over it.
        guard isShown else { return }
        // The height laid out now, not the one delivered: a callback can
        // land a pass late, after the height it reports has changed back,
        // and that change's own never comes (#359).
        followRequestPanel(height: requestPanelGesture.laidOut ?? delivered)
      }
      .onDisappear { requestPanelGesture.laidOut = nil }
      .frame(maxWidth: .infinity)
  }

  /// The glass takes the docked panel's height.
  private func followRequestPanel(height: CGFloat) {
    guard store.dockRequestID != nil, height > 0 else { return }
    requestPanelIdentity = store.taskIdentity
    // Arriving, and as pages and choices change, the glass follows; a
    // change the keyboard made (the cap, or the parts' shorter caps)
    // follows at once, as the panel itself did.
    let animates = requestPanelEasing.eases(to: height, cap: requestPanelMaxHeight, keyboardUp: messageFieldFocused)
    // A question folding, under a finger or springing to rest: the
    // glass follows its height frame by frame.
    if requestPanelGesture.takeFollows() {
      var transaction = Transaction(animation: nil)
      transaction.disablesAnimations = true
      return withTransaction(transaction) { requestPanelHeight = height }
    }
    let follows = requestPanelHeight == 0
      ? RequestPanelReveal.animation(opening: true, reducedMotion: reducedMotion)
      : Motion.layout.animation(height > requestPanelHeight ? .enter : .exit, reduceMotion: reducedMotion)
    withAnimation(animates ? follows : nil) {
      requestPanelHeight = height
    }
  }

  /// The request left (answered, withdrawn, or a call took the composer's
  /// place): once the glass has folded
  /// (or, under Reduce Motion, faded) the next request grows from nothing.
  private func requestPanelLeft() {
    guard holdsRequestPanelRoom || lingersRequestPanel || activeRequestPanelHeight > 0 else { return }
    requestPanelIdentity = store.taskIdentity
    if reducedMotion { requestPanelLingers = true }
  }

  /// The leaving request's fold has landed (`fold`: the leave it was).
  /// Unless another request docked or this one returned meanwhile, its room
  /// goes in one step (the transcript glides by itself), so the glass and
  /// its frame never part mid-animation.
  private func requestPanelFolded(fold: Int) {
    guard fold == requestPanelFold, !docksRequest, requestPanelIdentity == store.taskIdentity else { return }
    var transaction = Transaction(animation: nil)
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      requestPanelLingers = false
      requestRoomHeld = false
      requestPanelHeight = 0
    }
  }

  func resetRequestPanel() {
    requestPanelGesture.reset()
    requestPanelFold &+= 1
    requestPanelIdentity = docksRequest ? store.taskIdentity : nil
    requestPanelLingers = false
    var transaction = Transaction(animation: nil)
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      requestRoomHeld = docksRequest
      if !docksRequest { requestPanelHeight = 0 }
    }
  }

  func resetDictationPresentation() {
    let recording = store.isPreparingDictation || store.isDictating || store.dictationHold != nil
    dictationRetention.syncIdentity(store.taskIdentity, activeHold: store.dictationHold, recording: recording)
    if store.dictationHold == nil {
      dictationHoldVisuals.end()
      heldComposerPresentation = nil
    }
  }

  /// The composer folding to its control row as a recording starts
  /// (`collapse`), and opening again as it ends (`layout`).
  func dictationFoldAnimation(recording: Bool) -> Animation {
    Motion.layout.animation(recording ? .exit : .enter, reduceMotion: reducedMotion)
  }

  /// The fold toward `recording` has landed: the controls it hides leave,
  /// unless the recording changed again meanwhile.
  private func dictationFoldLanded(recording: Bool) {
    guard (store.dictationHold != nil) == recording, settledRecording != recording else { return }
    settledRecording = recording
  }

  /// The last recording's bar has faded out: it leaves the tree.
  private func dictationBarLeft() {
    guard store.dictationHold == nil, leavingDictationHold != nil else { return }
    leavingDictationHold = nil
  }

  /// The recording's hold, or the last one while its bar fades out.
  private var shownDictationHold: SessionFeature.State.DictationHold? {
    dictationRetention.shownHold(active: store.dictationHold, for: store.taskIdentity)
  }

  func dictationPose(_ hold: SessionFeature.State.DictationHold) -> DictationBarPose {
    DictationBarPose(
      hold: hold,
      phase: store.dictationPhase,
      drag: dictationDrag,
      reducedMotion: reducedMotion,
      visuals: dictationHoldVisuals
    )
  }

  /// A tap on the composer away from its controls (its glass, or the
  /// text's reach above the row) focuses the text. The second half of a
  /// double tap on the text, drifted below it, selects the word instead, as
  /// on the model chip (`takesDoubleTap`).
  func composerTapped(recording: Bool) {
    guard !recording, !composerTextTakesDoubleTap() else { return }
    let textView = scrollEdgeBridge.sendTransition.input as? ImagePasteTextView
    guard textView?.isSuppressingFocusAfterSwipe != true else { return }
    if attachmentMenu != .closed { closeAttachmentMenu() }
    if let textView, textView.window != nil, textView.isReachable(ignoringFade: false) {
      _ = textView.becomeFirstResponder()
    }
    if !messageFieldFocused {
      withAnimation(composerFocusAnimation) {
        messageFieldFocused = true
      }
    }
  }

  var composer: some View {
    let (composerExpanded, composerControls) = composerPresentation
    let recording = store.dictationHold != nil
    // Answering a pending request: the row is your own answer (D-31 B).
    let bar = store.requestBar
    // Dictating folds the composer to its control row: what sits above it
    // stays where it is while the edge glides down over it and it fades.
    let rowFade = recording
      ? Motion.swap.animation(.exit, reduceMotion: reducedMotion)
      : Motion.swap.animation(reduceMotion: reducedMotion, delay: Motion.contentDelay.value)
    let attachmentRevealProgress = ComposerFoldLayout.attachmentRevealProgress(
      locationMounted: locationGate.isMounted,
      locationPresented: locationGate.isPresented,
      hasNonLocationAttachments: opensNonLocationAttachments,
      reduceMotion: reducedMotion
    )
    return ComposerFoldLayout(isFolded: recording, attachmentRevealProgress: attachmentRevealProgress) {
        if hasComposerAttachments {
          pendingAttachmentsRow(composerExpanded: composerExpanded)
            #if DEBUG
            .background { if ComposerMorphTrace.isEnabled { PhotoReturnComposerProbe(isAttachment: true) } }
            #endif
            .modifier(SentImageDeparture(flight: scrollEdgeBridge.sendTransition.images))
            .transition(.asymmetric(insertion: .identity, removal: scrollEdgeBridge.sendTransition.images.isActive
              // motion-allow: linear-on-spatial -- gone in the send's first frame: its flying copies carry the images
              // motion-allow: literal-timing -- a zero-length removal, not a duration
              ? .opacity.animation(.linear(duration: 0))
              : AttachmentRemoval.transition(reduceMotion: reducedMotion)))
            .animation(rowFade) { $0.opacity(recording ? 0 : 1) }
            .allowsHitTesting(!recording && !scrollEdgeBridge.sendTransition.images.isSending)
            .accessibilityHidden(recording || scrollEdgeBridge.sendTransition.images.isSending)
            .composerFolds()
        }

        KeyboardDrivenComposerLayout(inline: bar.map { bar in
          ComposerLayout.Inline(hasLeading: { if case .answer = bar { true } else { false } }(), lineHeight: bodyLineHeight)
        }) {
          KeyboardDrivenTextInset(inline: bar != nil) { expansion in
            ZStack(alignment: .topLeading) {
              ZStack(alignment: .topLeading) {
                // One placeholder at a time: the message's and an answer's
                // blur-replace each other in turn, never drawn over each other.
                // Hidden without animation when the draft has text so a
                // programmatic insert (Quote, Share, paste) never cross-fades
                // "Message" over the new words while the composer expands.
                Text(bar?.placeholder ?? "Message")
                  .font(ComposerTunables.textStyle.value.font)
                  .lineLimit(1)
                  .foregroundStyle(Color(.placeholderText))
                  .composerFocusProbe(.placeholder)
                  .id(bar?.placeholder ?? "Message")
                  .transition(RequestBarSwap.transition(reducedMotion: reducedMotion))
                  #if DEBUG
                  .background { if ComposerExpandTrace.isEnabled { ComposerExpandProbeView(role: .placeholder) } }
                  #endif
              }
              .padding(.top, ComposerTextInput.expandedTopInset * expansion)
              .opacity(store.draftShape.isEmpty && !scrollEdgeBridge.sendTransition.images.isSending ? 1 : 0)
              .animation(nil, value: store.draftShape.isEmpty)
              .animation(scrollEdgeBridge.sendTransition.images.isSending ? nil : Motion.swap.animation(reduceMotion: reducedMotion),
                         value: scrollEdgeBridge.sendTransition.images.isSending)
              .allowsHitTesting(false)
              .accessibilityHidden(true)
              // Its own scope: every keystroke updates the field, not the composer.
              ComposerFieldScope(store: store) {
                ComposerTextInput(
                  // Folded while dictating: keys typed into the hidden field
                  // don't reach the draft (or end the recording).
                  text: recording ? .constant(store.draft) : $store.draft,
                  currentText: { store.draft },
                  onEdit: recording ? nil : { text, caret in
                    store.send(.autocomplete(.textEdited(text, caret: caret)))
                  },
                  isFocused: $messageFieldFocused,
                  expanded: composerExpanded,
                  textStyle: ComposerTunables.textStyle.value.uiTextStyle,
                  topInset: ComposerTextInput.expandedTopInset,
                  topInsetFraction: expansion,
                  onImagePaste: { providers in
                    // An answer or a reason takes text, never an attachment.
                    guard store.takesPasteAttachments else { return }
                    startImageImport(providers.map(ComposerImageSource.itemProvider))
                  },
                  // Nil while answering a request: the paste goes in as text.
                  onLongTextPaste: store.takesPasteAttachments ? { (text: String) in
                    withAnimation(Motion.layout.animation(reduceMotion: reducedMotion)) {
                      _ = store.send(.attachmentAdded(PastedText.attachment(text)))
                    }
                  } : nil,
                  onFileDrop: store.takesPasteAttachments ? { providers in
                    startFileImport(providers.map(ComposerFileSource.itemProvider))
                  } : nil,
                  onDismissKeyboard: dismissComposerKeyboard,
                  onFocusKeyboard: focusComposerFromSwipe,
                  onCommandReturn: {
                    guard !recording else { return }
                    if store.isAnsweringRequest {
                      store.send(.commandReturnTapped, animation: requestMotion)
                    } else if !imageImporter.isLoading {
                      sendMessage(.commandReturnTapped)
                    }
                  },
                  onNonSendNewline: {
                    guard !recording else { return }
                    store.send(.nonSendNewlineInserted($0))
                  },
                  onDropTargetedChange: { isImageDropTargeted = $0 },
                  refusesFocus: { [onePicker, covered = floatingCallCovers] in onePicker.isOpen || covered },
                  returnKeySends: store.returnKeySends,
                  sendTransition: scrollEdgeBridge.sendTransition,
                  autocompleteBridge: configuredAutocompleteBridge,
                  lineLimit: bar == nil ? nil : 4,
                  accessibilityLabel: bar?.fieldLabel ?? "Message",
                  focusRequest: store.composerFocusRequest
                )
              }
            }
            .composerTextReach((ComposerLayout.expandedRowGap + ComposerLayout.pickerTargetDrop) * expansion) {
              composerTapped(recording: recording)
            }
          }
          // Hidden, not removed: the field keeps its focus and selection.
          #if DEBUG
          .background { if ComposerExpandTrace.isEnabled { ComposerExpandProbeView(role: .input) } }
          #endif
          .animation(rowFade) { $0.opacity(recording ? 0 : 1) }
          .accessibilityHidden(recording)
          // In a leaf of its own: only it observes every keystroke.
          .modifier(ComposerDraftWatch(store: store) { old, new in
            // The photo sheet rests on the keyboard over the field: typing
            // folds it away so the text shows where it lands.
            if photoSheet.isOpen, old != new { closePhotoSheet() }
            // Vertical-axis fields swallow the send key as a newline; a single
            // appended "\n" is the return key (pastes never match this shape).
            guard store.returnKeySends,
                  store.nonSendNewlineDraft != new,
                  new == old + "\n" else { return }
            if store.isAnsweringRequest { store.send(.returnKeyTapped, animation: requestMotion) } else { sendMessage(.returnKeyTapped) }
          })

          // While dictating, + stays as the recording's ×. Answering, the
          // mark and +, like everything else in the row, blur-replace.
          ZStack(alignment: .leading) {
            if let bar {
              answerLeadingControls(bar, recording: recording, fading: rowFade)
                .transition(RequestBarSwap.transition(reducedMotion: reducedMotion))
            } else {
              composerLeadingControls(
                expanded: composerExpanded,
                recording: recording,
                fading: rowFade
              )
              .transition(RequestBarSwap.transition(reducedMotion: reducedMotion))
            }
          }
          // `ComposerLayout` places exactly three subviews, so everything at the
          // trailing edge travels as one group: Send/Stop rightmost, dictation
          // to its left.
          ZStack(alignment: .trailing) {
            if let dictation = composerControls.dictation {
              dictationTrailingControls(dictation)
            } else if let bar {
              answerTrailingControls(bar)
                .transition(RequestBarSwap.transition(reducedMotion: reducedMotion))
            } else {
              HStack(spacing: ComposerTunables.trailingSpacing.value) {
                if composerControls.secondaryMic != .none {
                  // Collapsed mid-run: the trailing control is Stop, so dictation
                  // keeps a home beside it instead of disappearing.
                  secondaryMicButton
                    #if DEBUG
                    .background { if ComposerExpandTrace.isEnabled { ComposerExpandProbeView(role: .mic) } }
                    #endif
                }
                trailingButton(composerControls.trailing)
                  #if DEBUG
                  .background { if ComposerExpandTrace.isEnabled { ComposerExpandProbeView(role: .send) } }
                  #endif
              }
              .transition(RequestBarSwap.transition(reducedMotion: reducedMotion))
            }
          }
          .animation(rowFade) { $0.opacity(recording ? 0 : 1) }
          // The bar replaces these, the run's Stop included, so its own ■
          // (Stop recording) is the only Stop while dictating.
          .accessibilityHidden(recording)
        }
        .overlay(alignment: .bottom) {
          if let hold = shownDictationHold {
            DictationScopeBar(
              pose: dictationPose(hold),
              // The bar's ↑ answers the request; it never steers.
              isRunning: store.isRunning && bar == nil,
              micCenter: dictationMicFrame == .zero || dictationBarFrame == .zero ? nil : CGPoint(
                x: dictationMicFrame.midX - dictationBarFrame.minX,
                y: dictationMicFrame.midY - dictationBarFrame.minY
              ),
              // The words land in the draft; the keyboard stays as it was.
              onStop: { store.send(.dictationInsertTapped) },
              onSend: { store.send($0 == .queue ? .dictationQueueTapped : .dictationSendTapped) }
            )
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(dictationRowSpace)) } action: { dictationBarFrame = $0 }
            #if DEBUG
            .background { if ComposerExpandTrace.isEnabled { ComposerExpandProbeView(role: .bar) } }
            #endif
            .modifier(DictationBarPresence(isLeaving: !recording, reducedMotion: reducedMotion, onLeft: dictationBarLeft))
            .transition(DictationBarTransition.appearing(reducedMotion: reducedMotion))
          }
        }

        if store.isPreparingDictation, !recording {
          HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Preparing dictation…").font(.footnote).foregroundStyle(.secondary)
          }
          .padding(.horizontal, 14)
          .composerFolds()
        } else if let dictationError = store.dictationError {
          Text(dictationError).font(.footnote).foregroundStyle(.red)
            .padding(.horizontal, 14)
            .composerFolds()
        }
      }
    .padding(.horizontal, ComposerTunables.innerHorizontal.value)
    .padding(.bottom, ComposerTunables.innerVertical.value)
    .modifier(ComposerKeyboardSpacing(top: true, recording: recording))
    .frame(maxWidth: .infinity, alignment: .leading)
    // The edge folding down passes over what's above the row.
    .clipShape(.rect(cornerRadius: ComposerTunables.cornerRadius.value))
    // Controls the row hides leave once the fold has landed (`settledRecording`):
    // the fold's own completion, so slow motion and a reversal mid-fold hold it.
    .transaction(value: recording) { transaction in
      transaction.animation = dictationFoldAnimation(recording: recording)
      transaction.addAnimationCompletion { dictationFoldLanded(recording: recording) }
    }
    .onChange(of: DictationFoldKey(identity: store.taskIdentity, recording: recording), initial: true) { old, id in
      // First drawn, or another screen's composer: nothing is folding.
      if old == id || old.identity != id.identity {
        settledRecording = id.recording
      } else if id.recording != settledRecording {
        settledRecording = nil
      }
    }
    #if DEBUG
    .onChange(of: recording) { _, recording in
      ComposerExpandTrace.dictationFolded(recording)
    }
    #endif
    .attachmentMenuAnchor(\.composer, in: attachmentMenuAnchors)
    .composerFocusProbe(.capsule)
    .contentShape(.rect(cornerRadius: ComposerTunables.cornerRadius.value))
    // Folded, the field is out of sight: a tap beside the bar mustn't raise
    // the keyboard under it.
    .onTapGesture(coordinateSpace: .named(AttachmentMenuAnchors.space)) { point in
      // The UIKit + press also reaches this ancestor's tap. It owns that
      // touch: opening or closing its menu must not change text focus.
      guard !attachmentMenuAnchors.button.contains(point) else { return }
      composerTapped(recording: recording)
    }
    .simultaneousGesture(
      DragGesture(minimumDistance: 12, coordinateSpace: .named(AttachmentMenuAnchors.space))
        .onChanged { value in
          composerSwipe(value, ownership: composerSwipeOwnership, usesPredictedEnd: false)
        }
        .onEnded { _ in composerSwipeOwnership.ended() },
      including: messageFieldFocused ? .subviews : .all
    )
    .overlay {
      RoundedRectangle(cornerRadius: ComposerTunables.cornerRadius.value, style: .continuous)
        .stroke(Color.accentColor, lineWidth: 2)
        .opacity(isImageDropTargeted ? 1 : 0) // tap-target: ok the drop highlight is decoration and takes no touches below
        .allowsHitTesting(false)
    }
    .modifier(ComposerPasteDestination { images in
      startImageImport(images.map(ComposerImageSource.transferable))
    })
    .onDrop(
      of: TranscriptComposerDrop.acceptedTypes,
      isTargeted: $isImageDropTargeted
    ) { providers in
      handleComposerDrop(providers)
    }
    #if DEBUG
    .background {
      if ComposerExpandTrace.isEnabled {
        ComposerExpandProbeView(role: .composer)
      }
      if motionXRay.isRecording {
        let _ = motionXRay.recordComposerState(
          handsGlassOverOpen: onePicker.handsComposerGlass || photoSheet.isOpen,
          closeDelay: Motion.panelClose.curve().duration * 0.62,
          composerRect: attachmentMenuAnchors.composer,
          reservedAttachmentCount: photoFlights.reservedAttachments.count,
          presentAttachmentCount: store.pendingFiles.count,
          foldsToComposer: photoSheetFoldsToComposer
        )
      }
    }
    #endif
    .animation(Motion.swap.animation(isImageDropTargeted ? .enter : .exit, reduceMotion: reducedMotion), value: isImageDropTargeted)
    // Under the Living Orb's card the composer is behind its glass: its
    // container would otherwise take VoiceOver's and XCUITest's touches.
    // Only added while hidden, and inside the container: an explicit `false`
    // unhid every hidden view inside (the hold layer over Stop), and after
    // the container it stretched its frame over them (the menu's 4,000 pt
    // dismiss area). Not for the model list: the composer fades out to
    // nothing under it (`OnePickerComposerFade`), which hides it from
    // VoiceOver too, and hiding it here while its glass turned to `.identity`
    // left Send's accessibility frame stretched over the whole composer once
    // the list closed, so VoiceOver and XCTest lost Send after every pick.
    .accessibilityHidden(true, isEnabled: floatingCallCovers)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("session-composer")
    // Answering, escape from the bar's controls dismisses as the panel's
    // × does (Deny, for a permission), with the bar's words.
    .accessibilityAction(.escape) {
      if store.isAnsweringRequest { store.send(.requestDismissTapped, animation: requestMotion) }
    }
    .fileImporter(
      isPresented: $showsFileImporter,
      allowedContentTypes: [.item],
      allowsMultipleSelection: true
    ) { result in
      guard case let .success(urls) = result, !urls.isEmpty else { return }
      importPickedFiles(urls)
    }
    .fullScreenCover(isPresented: $showsAttachmentCamera) {
      AttachmentCameraView(
        onCapture: { data in
          showsAttachmentCamera = false
          startImageImport([.data(data)], onAdded: focusComposer)
        },
        onBack: { showsAttachmentCamera = false }
      )
      .background(Color.black, ignoresSafeAreaEdges: .all)
      .environment(\.colorScheme, .dark)
    }
  }
}

/// Runs `onChange` as the draft changes. A modifier of its own, so the
/// draft is observed here alone: typing never redraws the composer around
/// it or `SessionView`.
struct ComposerDraftWatch: ViewModifier {
  let store: StoreOf<SessionFeature>
  let onChange: (_ old: String, _ new: String) -> Void

  func body(content: Content) -> some View {
    content.onChange(of: store.draft, onChange)
  }
}

/// Hosts the message field in an observation scope of its own: it reads
/// the draft, so a keystroke re-runs only this and the field's update, and
/// text set in code (Quote, dictation, a send's clear) still reaches the
/// field when nothing around it redraws.
struct ComposerFieldScope<Content: View>: View {
  let store: StoreOf<SessionFeature>
  @ViewBuilder let content: () -> Content

  var body: some View {
    let _ = store.draft
    content()
  }
}

