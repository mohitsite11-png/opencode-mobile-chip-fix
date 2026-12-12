import ComposableArchitecture
#if DEBUG && canImport(HotReloadUI)
import HotReloadUI
#endif
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

#if DEBUG && canImport(HotReloadUI)
@HotReloadable
#endif
struct SessionView: View {
  @Bindable var store: StoreOf<SessionFeature>
  let onOpenSessions: () -> Void
  /// The drawer button's label (In-App Notices) was tapped.
  var onNoticeTapped: (InAppNotice.Target) -> Void = { _ in }
  /// Set while the session is a catch-up card: the title leaves Catch Up for the session.
  var onCatchUpOpen: (() -> Void)?
  var listContext = SessionListContext()
  /// Server Flow: the connection pill was acted on.
  var onConnectionAction: (ServerConnectionNotice.Action) -> Void = { _ in }
  /// Where a sidebar lists the sessions (iPad), whether it's showing: the
  /// sessions button becomes its toggle. `nil` with the phone's drawer.
  var sidebarShown: Bool?
  /// Set on a subagent pushed over its parent: the header trades the drawer
  /// button for Back, which goes to the parent.
  var onBack: (() -> Void)?
  /// A pushed subagent shows the call its root owns (and follows to here).
  var hostedCall: StoreOf<VoiceFeature>?
  @Environment(\.scenePhase) var scenePhase
  @Environment(\.accessibilityReduceMotion) var reducedMotion
  @Environment(\.accessibilityReduceTransparency) var reduceTransparency
  @Environment(\.colorScheme) var colorScheme
  @Environment(\.colorSchemeContrast) var colorSchemeContrast
  @Environment(\.dynamicTypeSize) var dynamicTypeSize
  @Environment(\.isTuningPlayground) var isTuningPlayground
  @Environment(\.playgroundPhotoLibrary) var playgroundPhotoLibrary
  /// The secondary mic, which moves between the composer's leading and trailing groups.
  @Namespace var composerMicNamespace
  @Environment(\.composerPlaygroundBridge) var composerPlaygroundBridge
  @Environment(\.raiseToEar) private var raiseToEar
  @Environment(\.floatingCallCenter) var floatingCallCenter
#if DEBUG
  @Environment(\.motionXRay) var motionXRay
#endif
  @Dependency(\.liveSocketWarmer) private var liveSocketWarmer
  @Dependency(\.sessionNotifications) var sessionNotifications
  @Dependency(\.diagnostics) private var diagnostics
  /// The header controls' laid-out height; the backdrop and pocket follow it.
  @State var headerHeight = SessionHeaderStyle.defaultHeaderHeight
  /// The header row's width and its trailing controls', so the drawer
  /// button's label stops short of the … button.
  @State var headerRowWidth: CGFloat = 0
  @State var headerTrailingWidth: CGFloat = 0
  @State var attachmentError: String?
  @ScaledMetric(relativeTo: .subheadline) var locationFooterHeight = SharedLocationCard.defaultCompactFooterHeight
  @State var showsQueuedMessages = false
  @State var showsBackgroundWork = false
  /// The queued-messages sheet zooms out of the pill that opens it.
  @Namespace var queuedMessagesZoom
  @State var imageImporter = ComposerImageImporter()
  @State var fileImporter = ComposerFileImporter()
  @State var showsFileImporter = false
  @State var showsAllPhotos = false
  @State var allPhotosSelection: [PhotosPickerItem] = []
  @State var allPhotosSeedIDs: Set<String> = []
  @State var isImageDropTargeted = false
  @State var largeUpload: LargeUpload?
  @State var messageFieldFocused = false
  /// The last `composerFocusRequest` acted on, and on which screen.
  @State private var handledFocusRequest: ComposerFocusRequest?
  /// Counts the proximity sensor covered: each restarts the warm window.
  @State private var warmNudges = 0
  /// The request panel's own height, which its glass grows to.
  @State var requestPanelHeight: CGFloat = 0
  /// The screen's height between the top safe area and the keyboard (or the
  /// bottom safe area), which the header and the composer share.
  /// The latest heights the request panel's cap needs, always kept but not
  /// observed (they change every frame the composer moves)…
  @State var requestPanelMeasures = RequestPanelFit.Measures()
  /// …and the ones the session lays out by, copied only while a request
  /// panel holds room, so nothing else re-renders the session for them.
  @State var requestPanelInputs = RequestPanelFit.Inputs()
  /// Which of the panel's height changes ease (`RequestPanelFit.Easing`).
  @State var requestPanelEasing = RequestPanelFit.Easing()
  /// The docked question's fold under a finger, which the glass follows.
  @State var requestPanelGesture = RequestPanelGesture()
  /// Reduce Motion: the leaving panel's glass keeps its height while it fades.
  @State var requestPanelLingers = false
  /// The session keeps the panel's room from its arrival until its glass
  /// has folded.
  @State var requestRoomHeld = false
  @State var requestPanelIdentity: SessionFeature.State.TaskIdentity?
  /// Counts requests docking and leaving: only the latest leave's fold
  /// releases its room (`requestPanelFolded`).
  @State var requestPanelFold = 0
  /// The held mic's finger travel, for the recording bar to follow.
  @State var dictationDrag = DictationDrag()
  @State var dictationMicFrame: CGRect = .zero
  @State var dictationBarFrame: CGRect = .zero
  @State var dictationRetention = DictationHoldRetention()
  /// Whether a recording is going, once the row's fade has finished; nil
  /// while it fades either way. Controls it hides leave only then, and come
  /// back at once (`composerHidden`).
  var settledRecording: Bool? {
    get {
      let recording = store.isPreparingDictation || store.isDictating || store.dictationHold != nil
      return dictationRetention.settledRecording(recording: recording, for: store.taskIdentity)
    }
    nonmutating set {
      let recording = store.isPreparingDictation || store.isDictating || store.dictationHold != nil
      dictationRetention.syncIdentity(store.taskIdentity, activeHold: store.dictationHold, recording: recording)
      dictationRetention.settledRecording = newValue
    }
  }
  @State var dictationCapsuleGeometry = ComposerMeasuredGeometry()
  @State var dictationHoldVisuals = DictationHoldVisuals()
  /// The composer's controls as a press began, kept until its recording
  /// ends so the mic under the finger never changes view.
  @State var heldComposerPresentation: (expanded: Bool, controls: ComposerControls)?
  @State var holdGuides: Task<Void, Never>?
  /// The last recording's hold, kept while its bar fades out.
  var leavingDictationHold: SessionFeature.State.DictationHold? {
    get { dictationRetention.leavingHold(for: store.taskIdentity) }
    nonmutating set {
      let recording = store.isPreparingDictation || store.isDictating || store.dictationHold != nil
      dictationRetention.syncIdentity(store.taskIdentity, activeHold: store.dictationHold, recording: recording)
      dictationRetention.leavingHold = newValue
    }
  }
  @Shared(.raiseToTalk) private var raiseToTalk = false
  @Shared(.voiceEngine) private var voiceEngine = .gptLive
  @Shared(.developerMode) var developerMode = false
  @State var autocompleteController = AutocompleteMotionController()
  @State var autocompleteBridge = ComposerAutocompleteTextBridge()
  @State var showsAttachmentCamera = false
  @State var attachmentMenu = AttachmentMenuPhase.closed
  @State var photoSelection = InlinePhotoSelection()
  @State var attachmentMenuAnchors = AttachmentMenuAnchors()
  @State var photoSheet = ComposerMorph()
  @State var photoSheetPresentation = PhotoSheetPresentation()
  @State var plusCamera = PlusCameraPresentation()
  /// The keyboard was up when a sheet over the composer opened (the model
  /// picker, the session sheet), so it comes back when the sheet closes.
  @State var sheetRestoresFocus = false
  /// Where the focused composer sat when the session sheet opened over it, so
  /// One Picker opened from the sheet's Model row hands the keyboard back there.
  @State var sessionSheetComposer: CGRect?
  /// The session sheet is leaving: the field can't take focus until it's gone,
  /// so a restore that fails meanwhile waits for the sheet's `onDismiss`.
  @State var sessionSheetDismissing = false
  @State var plusPhotos = PlusPhotoLibrary()
  /// Picked photos flying into the composer (New Plus Menu).
  @State var photoFlights = PhotoFlights()
  @State var recentPeek = RecentPhotoPeek()
  /// The composer's frame and column for the resting orb's room (`orbClearance`).
  @State var orbGeometry = OrbClearanceGeometry()
  /// One Picker: the composer's glass grown into the model list.
  @State var onePicker = OnePickerController()
  /// The message field taking the keyboard back as the model list folds.
  @State var modelListFocusRestore = ComposerFocusRestore()
  @State var capsuleSwipeOwnership = ComposerSwipeOwnership()
  @State var composerSwipeOwnership = ComposerSwipeOwnership()
  @State private var drawerPanExclusionSpace = DrawerPanExclusionSpace()
  @State var attachmentMenuPress = AttachmentMenuPress()
  /// Close the attachment menu into a focused field: it had focus when the
  /// menu opened, or something was attached.
  @State var attachmentMenuRestoresFocus = false
  @State var locationGate = PresenceGate()
  @State var keepingLocationRowWhileMenuCloses = false
  @State var scrollEdgeBridge = SessionScrollEdgeBridge()
  /// The call's rows, grown into the composer's glass.
  @State var callRowsPanel = VoiceCallRowsPanel()

  init(
    store: StoreOf<SessionFeature>,
    onOpenSessions: @escaping () -> Void = {},
    onNoticeTapped: @escaping (InAppNotice.Target) -> Void = { _ in },
    onCatchUpOpen: (() -> Void)? = nil,
    listContext: SessionListContext = SessionListContext(),
    onConnectionAction: @escaping (ServerConnectionNotice.Action) -> Void = { _ in },
    sidebarShown: Bool? = nil,
    onBack: (() -> Void)? = nil,
    hostedCall: StoreOf<VoiceFeature>? = nil
  ) {
    self.store = store
    self.onOpenSessions = onOpenSessions
    self.onNoticeTapped = onNoticeTapped
    self.onCatchUpOpen = onCatchUpOpen
    self.listContext = listContext
    self.onConnectionAction = onConnectionAction
    self.sidebarShown = sidebarShown
    self.onBack = onBack
    self.hostedCall = hostedCall
    LabMarks.markOnce("session_view_init", sessionID: store.session?.id)
  }

  /// The call on this screen: its own, or the one its root owns.
  var callStore: StoreOf<VoiceFeature>? {
    store.scope(\.voice, action: \.voice.presented) ?? hostedCall
  }

  /// Whether this screen's active call (its own or its root's `hostedCall`) owns audio.
  var callOwnsAudio: Bool {
    callStore.map { !$0.phase.showsCard } ?? false
  }

  var docksRequest: Bool { store.isAnsweringRequest }

  /// An agent's screen request or link is on its card above the composer:
  /// nothing else stands over it.
  var holdsClientToolCard: Bool { callStore?.holdsClientToolCard == true }

  /// The composer's side margins at rest.
  var composerSideMargin: CGFloat {
    onCatchUpOpen == nil ? ComposerTunables.horizontalMargin.value : CatchUpMetrics.composerClearance.left
  }

  /// The bottom safe area the composer's resting gap may reach into: none in
  /// Catch Up's card, which ignores the window's and keeps its own 12 pt
  /// clearance below the composer; nil reads the window's.
  var composerSafeBottom: CGFloat? {
    onCatchUpOpen == nil ? nil : 0
  }

  /// The composer's side margins with the keyboard up: wider, like the
  /// keyboard gap below it. Catch Up's card keeps its concentric clearance.
  var composerKeyboardSideMargin: CGFloat {
    onCatchUpOpen == nil ? ComposerTunables.keyboardHorizontalMargin.value : composerSideMargin
  }

  var hasCall: Bool { store.voice != nil || hostedCall != nil }

  /// Raise to Talk listens on the screen in front with the app active, and
  /// not on a Catch Up card. A call's own screen keeps listening under a
  /// subagent (the ear moves its audio); the subagent hosting it doesn't.
  var listensForRaise: Bool {
    guard raiseToTalk, store.isVoiceAvailable, scenePhase == .active, onCatchUpOpen == nil else { return false }
    if store.voice != nil { return true }
    return hostedCall == nil && !store.isCovered
  }

  /// A call could start here soon on this iPhone's GPT-Live key.
  var warmsPhoneConnection: Bool {
    !isTuningPlayground && onCatchUpOpen == nil && !store.isCovered && store.voiceRoute.warmsPhoneConnection
      && store.isVoiceAvailable && !hasCall && scenePhase == .active
  }

  /// The call's rows in the composer's glass: none while a pending
  /// request's panel holds the glass.
  var callRows: VoiceCallRows {
    guard !docksRequest else { return VoiceCallRows() }
    return VoiceCallRows(callStore)
  }

  /// The room the call's rows hold in the glass, as animated (none while a
  /// pending request's panel holds it), and whether they show, through
  /// their fold. The session makes the same room above the composer.
  func callRowsRoom(showsRequestPanel: Bool) -> (room: CGFloat, shows: Bool) {
    let room = showsRequestPanel ? 0 : callRowsPanel.room
    return (room, room > 0 || !callRowsPanel.shown.isEmpty)
  }

  /// A pushed subagent's way back to its parent, where the drawer button is
  /// on the root session: the same glass circle.

  /// The transcript's identity: the session on screen, as ever, except that
  /// a draft's transcript carries on into the session it became. Drafts
  /// (and that session) are told apart by their visit (`navigationID`),
  /// so one draft's transcript never carries into the next.
  var transcriptIdentity: TranscriptIdentity {
    let continues = store.session != nil && store.session?.id == store.draftBecameSessionID
    guard store.session == nil || continues else { return TranscriptIdentity(visit: 0, sessionID: store.session?.id) }
    return TranscriptIdentity(visit: store.navigationID, sessionID: nil)
  }

  private var sessionContent: some View {
    Group {
      if let message = store.errorMessage {
        ContentUnavailableView {
          Label("Couldn’t Load Session", systemImage: "exclamationmark.triangle")
        } description: {
          Text(message)
        } actions: {
          Button("Try Again") { store.send(.task) }
            .openCodeSecondaryButton()
        }
      } else {
        // Separate child view so composer keystrokes (draft changes) don't
        // re-evaluate the whole transcript render tree.
        SessionTranscriptView(
          store: store,
          scrollEdgeBridge: scrollEdgeBridge,
          dismissKeyboard: { dismissComposerKeyboard() },
          onPreviewImage: { preview in
            // The keyboard would stay up over the image.
            endTextFocus()
            presentViewer(preview)
          },
          onOpenFile: { file in
            endTextFocus()
            presentViewer(.init(file: file, server: store.server, directory: store.session?.directory))
          },
          top: resolvedHeader.transcriptTop,
          holdsWorking: listContext.connection != nil
        )
          // A draft's transcript carries on into the session it became, so
          // the first send's bubble and Working never remount mid-flight.
          .id(transcriptIdentity)
          // Under the model list or its stack and menu the transcript is
          // behind glass. Its UIKit list would otherwise answer VoiceOver's
          // touches (and XCUITest's hit tests) through the SwiftUI over it.
          .accessibilityHidden(onePicker.isOpen)
      }
    }
    .modifier(
      OnePickerGlassBackdropModifier(
        isEnabled: canPresentOnePickerMorph,
        controller: onePicker
      )
    )
  }

  var sessionScaffold: some View {
    sessionContent
    .task(id: listensForRaise) {
      guard listensForRaise else { return }
      await raiseToEar.monitor(
        {
          // The reducer decides; its `.send`s run before this returns.
          store.send(.raisedToEar)
          return store.voice != nil
        },
        { near in store.send(.atEarChanged(near)) },
        { store.voice != nil },
        // Covered on the way to the ear: warm the call's connection.
        { if warmsPhoneConnection { warmNudges &+= 1 } }
      )
    }
    // A GPT-Live connection kept warm (no session started, so free) for a
    // minute after a call could start here, and again whenever the sensor
    // is covered, so a call skips the connection setup. A nudge changes the
    // id, which restarts the window.
    .task(id: warmsPhoneConnection ? warmNudges : -1) {
      let nudge = warmNudges
      var stored = store.openAIAPIKey
#if DEBUG
      stored = stored ?? VoiceLabDemo.labAPIKey
#endif
      guard warmsPhoneConnection, let key = stored?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty
      else { return }
      let warmer = liveSocketWarmer
      await LiveSocketWarmer.warmWindow(clock: ContinuousClock()) { warmer.warm(key) }
      // The window ran out, the screen left or was covered: let it go cold.
      // Not for a nudge (the next window carries on) or a call (it takes it).
      if warmNudges == nudge, !hasCall { warmer.cool() }
    }
    .toolbar(.hidden, for: .navigationBar)
    .toolbar(.hidden, for: .bottomBar)
    .background { SessionTunablesRegistration() }
    .overlay(alignment: .top) {
      SessionHeaderBackdrop(backdrop: resolvedHeader.backdrop, appBlur: resolvedHeader.appBlur, bridge: scrollEdgeBridge)
    }
#if DEBUG
    .overlay(alignment: .bottomLeading) {
      if HeaderBlurProbe.isEnabled {
        HeaderBlurProbe.Element()
          .frame(width: 2, height: 2)
          .onAppear { HeaderBlurProbe.bridge = scrollEdgeBridge }
      }
    }
#endif
    .overlay(alignment: .top) {
      if let edge = resolvedHeader.systemEdge {
        // The container's height is the pocket UIKit fills on iOS 27.
        ScrollEdgeElementContainer(
          bridge: scrollEdgeBridge,
          interactiveHeight: headerHeight,
          trailingPassthroughWidth: showsSessionMenu ? HeaderBlurTunables.buttonSize.value + 16 : 0
        ) {
          headerControls(hostsSessionMenu: false)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .frame(height: max(headerHeight, edge.pocket))
        // A menu presented from inside the edge container gets the edge
        // effect's halo around every item, so the menu sits above it.
        .overlay(alignment: .topTrailing) {
          if showsSessionMenu {
            sessionMenuButton
              .padding(.trailing, 12)
              .padding(.top, TranscriptMetrics.clustered)
              .transition(.opacity)
          }
        }
        // It fades into the slot a draft kept for it.
        .animation(Motion.microIn.animation(showsSessionMenu ? .enter : .exit, reduceMotion: reducedMotion), value: showsSessionMenu)
      } else {
        headerControls(hostsSessionMenu: true)
      }
    }
    .onChange(of: headerEnvironment, initial: true) { diagnostics.recordHeader(headerEnvironment, resolvedHeader) }
    .onChange(of: resolvedHeader) { diagnostics.recordHeader(headerEnvironment, resolvedHeader) }
    .sheet(item: activeSheetPicker, onDismiss: {
      store.send(.projectPickerDismissed)
      sessionSheetDismissing = false
      if sheetRestoresFocus {
        sheetRestoresFocus = false
        // Not from inside `onDismiss`: the keyboard rising lays out the
        // hosting view, whose sheet bridge is still mid-update, and that
        // re-entry traps as an exclusivity conflict.
        let screen = store.taskIdentity
        Task { @MainActor in restoreFocusAfterModelList(screen: screen) }
      }
    }) { picker in
      switch picker {
      case .model: modelPicker
      case .project: projectPicker
      case .requests: RequestReviewView(store: store)
      case .session: SessionSheetView(store: store, context: listContext)
      case .media:
        if let media = store.scope(state: \.sessionMedia, action: \.sessionMedia.presented) {
          SessionMediaView(
            store: media,
            onOpenMedia: { presentSessionMedia($0, startID: $1) },
            onOpenFile: { presentViewer(.init(file: $0, server: store.server, directory: store.session?.directory)) }
          )
        }
      }
    }
    .onChange(of: store.activePicker) { previous, next in
      if next == .model, canPresentOnePickerMorph {
        store.activePicker = nil
        openOnePicker(restoringFocusTo: previous == .session ? sessionSheetComposer : nil)
      }
      if previous == .session, next != .session { sessionSheetDismissing = true }
      if next != .session { sessionSheetComposer = nil }
    }
    // Motion Watch watches the transcript under a sheet arriving or leaving,
    // which otherwise moves nothing that wakes it.
    .onChange(of: store.activePicker != nil) { TranscriptMotionTrace.sheetWillMove() }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      ComposerGeometryScope {
      VStack(spacing: 0) {
        if let voiceStore = callStore {
          if case let .failed(message) = voiceStore.phase {
            VoiceCallFailure(store: voiceStore, message: message)
              .padding(.horizontal, 12)
              .padding(.bottom, 6)
          }
          // A lost call says so in a pill above the composer (`VoiceCallStatusCapsule`).
        }
        composerArea
          .padding(.bottom, onCatchUpOpen == nil ? 0 : CatchUpMetrics.composerClearance.bottom)
      }
      // The column itself, not the pane: whether the call's card covers it.
      .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
        if orbGeometry.column != frame { orbGeometry.column = frame }
        if !store.isCovered { floatingCallCenter.noteComposerColumn(frame) }
      }
      .readableColumn()
      .modifier(ComposerKeyboardStepHold())
      // A floating call rests above the composer, and the transcript ends
      // above the orb (measured without its room, or the orb would climb).
      .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
        if orbGeometry.composer != frame { orbGeometry.composer = frame }
        if !store.isCovered { floatingCallCenter.noteComposer(frame, besideSidebar: sidebarShown == true) }
      }
      .modifier(OrbClearancePadding(clearance: orbClearance, reducedMotion: reducedMotion))
      .background(alignment: .top) {
        ComposerTopEdge(bridge: scrollEdgeBridge)
          .frame(height: 0)
          .accessibilityHidden(true)
      }
      // A row joining or leaving the column (the pill row, the connection
      // pill) moves its top, and the list riding it, on the row's own
      // curve: animated only inside the row, the top took the whole height
      // in one frame and Working jumped with it.
      .animation(composerColumnAnimation(opening: hasComposerPills), value: hasComposerPills)
      .animation(composerColumnAnimation(opening: listContext.connection != nil), value: listContext.connection != nil)
      .animation(composerColumnAnimation(opening: store.settledRequestLoadError != nil), value: store.settledRequestLoadError != nil)
      .onGeometryChange(for: CGFloat.self, of: \.size.height) { height in
        scrollEdgeBridge.composerHeight = height
        requestPanelMeasures.inputs.composer = height
        syncRequestPanelInputs()
      }
      // Once per call: the call keeps running while the drawer swaps sessions.
      .task(id: hasCall) {
        callStore?.send(.startIfNeeded)
      }
#if APP_STORE
      .sheet(item: Binding(
        get: { callStore?.pendingAIConsent },
        set: { if $0 == nil, callStore?.pendingAIConsent != nil { callStore?.send(.aiConsentAnswered(false)) } }
      )) { provider in
        VoiceAIConsentSheet(provider: provider) { callStore?.send(.aiConsentAnswered($0)) }
      }
#endif
      .onChange(of: callRows, initial: true) { _, rows in
        callRowsPanel.update(rows, reduceMotion: reducedMotion)
      }
      }
    }
    .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { room in
      requestPanelMeasures.inputs.room = room
      syncRequestPanelInputs()
    }
    // The model list opening out of the composer taps, like the attachment menu.
    .haptic(.tap, trigger: onePicker.isOpen) { _, open in open }
    .onChange(of: onePicker.isShown) { _, shown in
      if !shown {
        scrollEdgeBridge.releaseKeyboardPlace(expectingKeyboardReturn: false, animated: false)
        store.send(.modelListClosed)
      }
    }
    #if DEBUG
    .overlay(alignment: .topLeading) { debugGlassTraceOverlay }
    #endif
    .backgroundWork(store: store, isPresented: $showsBackgroundWork, isCovered: composerPanelCovers, transcript: scrollEdgeBridge) {
      modelListFocusRestore.cancel()
      endTextFocus()
      // The capsule draws above the menu's dismiss area: tapping it closes the menu.
      if attachmentMenu != .closed { closeAttachmentMenu() }
    }
    .environment(\.agentActivityScope, "\(store.server.persistenceID)|\(store.session?.id ?? "draft")")
    .environment(\.dotScopeCovered, store.isCovered)
    #if DEBUG
    .modifier(VoiceLabTriggers(store: store, isEnabled: onCatchUpOpen == nil))
    .modifier(DictationLabTriggers(isEnabled: onCatchUpOpen == nil, onHold: {
      DictationLatency.touchDown()
      beginDictationHold()
    }, onCancel: {
      store.send(.micPressCancelled)
    }))
    #endif
    .overlay { ComposerGeometryScope { attachmentMenuOverlay } }
    #if DEBUG
    .overlay(alignment: .topLeading) { ExpansionLatencyProbe() }
    #endif
    // A share or quote continued in OpenCode lands with the keyboard up. Catch Up's
    // cards never take it.
    // Keyed by the screen too: the drawer swaps sessions under this view,
    // and each new screen counts its requests from zero.
    .onChange(of: ComposerFocusRequest(screen: store.navigationID, count: store.composerFocusRequest), initial: true) { _, request in
      guard onCatchUpOpen == nil, request.count > 0, request != handledFocusRequest else { return }
      handledFocusRequest = request
      focusComposer()
    }
    .overlay {
      // Always mounted, so opening grows it from the composer.
      ComposerGeometryScope {
        #if DEBUG
        OnePickerSurface(
          store: store,
          controller: onePicker,
          ceiling: headerHeight + 8,
          liveComposer: attachmentMenuAnchors.composer,
          transcriptVisualOffset: { scrollEdgeBridge.currentTranscriptVisualOffsetY() },
          onHideKeyboard: dismissComposerKeyboard,
          onDismiss: closeOnePicker,
          onPickModelAndClose: pickOnePickerModel
        )
        #else
        OnePickerSurface(
          store: store,
          controller: onePicker,
          ceiling: headerHeight + 8,
          liveComposer: attachmentMenuAnchors.composer,
          onHideKeyboard: dismissComposerKeyboard,
          onDismiss: closeOnePicker,
          onPickModelAndClose: pickOnePickerModel
        )
        #endif
      }
    }
    .overlay {
      ComposerGeometryScope {
      Group {
        PlusMenuGlassSurface(
          anchors: attachmentMenuAnchors,
          isOpen: attachmentMenu == .menu && (!photoSheet.isShown || photoSheetMenuTakesBack),
          handsOff: photoSheet.isShown && !photoSheetMenuTakesBack,
          items: attachmentMenuItems, highlighted: attachmentMenuPress.highlighted,
          onChoose: tapAttachmentRow, onPaste: pasteAttachments, onDismiss: closeAttachmentMenu
        )
        #if DEBUG
        ComposerMorphTraceProbe(name: "plus-menu", generation: attachmentMenu == .menu ? 1 : 0)
        #endif
        photoSheetSurface
          .allowsHitTesting(!plusCamera.expanded)
          .accessibilityHidden(plusCamera.expanded)
        photoSheetKeyboardBand
        if !photoSheetDrawsOnKeys {
          PlusCameraSurface(presentation: plusCamera, sheet: photoSheet) { data in
            captureCameraPhoto(data)
          }
        }
        RecentPhotoPeekOverlay(peek: recentPeek, library: plusPhotos, flights: photoFlights)
        #if DEBUG
        PhotoFlightTraceProbe(flights: photoFlights)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          .allowsHitTesting(false)
        #endif
      }
      // At rest its full-screen layers would still take VoiceOver's touch
      // over the header and transcript beneath them.
      .accessibilityHidden(plusMenuRests)
      }
    }
    .coordinateSpace(.named(AttachmentMenuAnchors.space))
    .drawerPanExclusionSpace(drawerPanExclusionSpace)
  }

  #if DEBUG
  @ViewBuilder
  private var debugGlassTraceOverlay: some View {
    if ComposerExpandTrace.isEnabled || LocationAttachmentTrace.isEnabled {
      HStack(spacing: 0) {
        if ComposerExpandTrace.isEnabled {
          ComposerExpandTraceMarker {
            guard onCatchUpOpen == nil else { return }
            store.draft = "> fixture\n\n"
            store.composerFocusRequest += 1
          }
        }
        if LocationAttachmentTrace.isEnabled {
          LocationAttachmentTraceMarker()
        }
      }
    }
  }
  #endif

  // The body is three pieces so each type-checks quickly: as one chain of
  // modifiers it took the type checker over ten seconds.

  var body: some View {
    #if DEBUG
    let _ = PhotoReturnTrace.bodyChanges(Self.self)
    let _ = OnePickerPerfProbe.count(&OnePickerPerfProbe.sessionBodyEvaluations)
    #endif
    sessionWatchers
    .alert("Couldn’t Share Location", isPresented: Binding(
      get: { store.locationError != nil },
      set: { if !$0 { store.send(.locationErrorDismissed) } }
    )) {
      if store.locationError == LocationClientError.denied.localizedDescription {
        Button("Open Settings") {
          store.send(.locationSettingsTapped)
        }
      }
      Button("OK", role: .cancel) { store.send(.locationErrorDismissed) }
    } message: {
      Text(store.locationError ?? "")
    }
    .alert("Couldn’t Add Image", isPresented: Binding(
      get: { attachmentError != nil },
      set: { if !$0 { attachmentError = nil } }
    )) {
      Button("OK") { attachmentError = nil }
    } message: {
      Text(attachmentError ?? "")
    }
    .alert(
      largeUpload?.title ?? "",
      isPresented: Binding(get: { largeUpload != nil }, set: { if !$0 { largeUpload = nil } }),
      presenting: largeUpload
    ) { upload in
      Button("Upload") {
        store.send(.filesStaged(upload.files))
        upload.onStaged?()
        largeUpload = nil
      }
      Button("Cancel", role: .cancel) {
        upload.files.forEach { ComposerFileStaging.discard($0.url) }
        largeUpload = nil
      }
    } message: { upload in
      Text(upload.message)
    }
  }

  private func presentViewer(_ opening: TranscriptImagePreview) {
    let media = SessionVisualMedia(items: store.items, server: store.server, directory: store.session?.directory)
    let preview: TranscriptImagePreview = if let file = opening.pages.first(where: { $0.id == opening.id })?.file {
      media.preview(file: file) ?? opening
    } else {
      media.preview(opening: opening)
    }
    let add = drawingHandler()
    let viewer = Store(initialState: FullscreenViewerFeature.State(preview: preview, allowsDrawing: add != nil)) {
      FullscreenViewerFeature(addDrawing: add, sessionMedia: media)
    }
    FullscreenViewer.present(viewer, reducesMotion: reducedMotion)
  }

  /// Session Media's gallery: the session's images, video and audio as the
  /// shared viewer's pages, from the one tapped.
  private func presentSessionMedia(_ items: [SessionMediaItem], startID: String) {
    guard let preview = SessionMediaGalleryPlan.preview(
      items: items, startID: startID, server: store.server, directory: store.session?.directory
    ) else { return }
    let add = drawingHandler()
    let viewer = Store(initialState: FullscreenViewerFeature.State(preview: preview, allowsDrawing: add != nil)) {
      FullscreenViewerFeature(addDrawing: add)
    }
    FullscreenViewer.present(viewer, reducesMotion: reducedMotion)
  }
}

extension FullscreenViewer {
  static func present(_ store: StoreOf<FullscreenViewerFeature>, reducesMotion: Bool,
                      flightAccessories: (@MainActor (String) -> [MediaFlightAccessory])? = nil,
                      onDismiss: (() -> Void)? = nil) {
    MediaPresenter.present(sourceID: store.selectedID, isMedia: store.selectedPage?.file?.reference.kind.isMedia ?? true,
                           reducesMotion: reducesMotion, flightAccessories: flightAccessories, onDismiss: onDismiss) {
      FullscreenViewer(store: store, viewer: $0)
    }
  }
}
