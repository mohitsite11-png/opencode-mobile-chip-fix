import ComposableArchitecture
#if DEBUG && canImport(HotReloadUI)
import HotReloadUI
#endif
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
extension SessionView {

  var headerEnvironment: SessionHeaderStyle.Environment {
    let os = ProcessInfo.processInfo.operatingSystemVersion
    return SessionHeaderStyle.Environment(
      osVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
      forceAppBlur: SessionHeaderStyle.labForcesAppBlur,
      reduceTransparency: reduceTransparency,
      increaseContrast: colorSchemeContrast == .increased,
      isDark: colorScheme == .dark,
      sizeCategory: String(describing: dynamicTypeSize),
      headerHeight: headerHeight
    )
  }

  var resolvedHeader: SessionHeaderStyle.Resolved {
    HeaderBlurTunables.resolved(for: headerEnvironment)
  }

  /// Tells notifications which session is on screen, so its own don't show.
  func markVisibleSession(_ visible: Bool) {
    guard !isTuningPlayground else { return }
    let shown = visible && store.isVisible && !store.isCovered
    sessionNotifications.setVisibleSession(shown, store.session?.id)
  }

  func handlePlaygroundCommand(_ command: ComposerPlaygroundBridge.Command) {
    #if DEBUG
    if MotionXRay.shared.isRecording {
      MotionXRay.shared.noteCommand(command)
    }
    #endif
    switch command {
    case let .setFocus(focused):
      if focused {
        focusComposer()
      } else {
        dismissComposerKeyboard()
      }
    case let .setAttachmentMenu(phase):
      switch phase {
      case .closed:
        closeAttachmentMenu()
      case .menu:
        if photoSheet.isOpening {
          backFromPhotoSheet()
        } else if attachmentMenu != .menu {
          keepingLocationRowWhileMenuCloses = false
          modelListFocusRestore.cancel()
          attachmentMenuRestoresFocus = messageFieldFocused
          withAnimation(AttachmentMenuMotion.open(reduceMotion: reducedMotion)) {
            attachmentMenu = .menu
          }
          attachmentMenuOpened()
        }
      case .photos:
        if attachmentMenu != .menu {
          keepingLocationRowWhileMenuCloses = false
          modelListFocusRestore.cancel()
          attachmentMenuRestoresFocus = messageFieldFocused
          withAnimation(AttachmentMenuMotion.open(reduceMotion: reducedMotion)) {
            attachmentMenu = .menu
          }
          attachmentMenuOpened()
          Task { @MainActor in
            // motion-allow: sleep-visual-timer -- lab command: the menu's first frame commits before its Photos row opens the sheet
            try? await Task.sleep(for: .milliseconds(120))
            guard attachmentMenu == .menu else { return }
            openPhotoSheet()
          }
        } else {
          openPhotoSheet()
        }
      }
    case let .setDrawer(open):
      composerPlaygroundBridge?.setDrawer(open)
    case let .setModelList(open), let .setLevelPanel(open):
      if open { openOnePicker() } else { closeOnePicker() }
    case let .setModelListDetent(detent):
      if onePicker.isOpen {
        onePicker.chooseDetent(detent)
      }
    case let .stepLevel(steps):
      guard let scale = store.currentLevelScale else { return }
      let nextLevel = scale.stepped(from: store.currentLevel, by: steps)
      if let model = store.currentModelInfo {
        store.send(.modelRowLevelChanged(model, nextLevel))
      } else {
        store.send(.variantPicked(nextLevel))
      }
    case let .setHoldGuides(shown):
      dictationHoldVisuals.showsGuides = shown
    case let .setBackgroundWorkPanel(shown):
      withAnimation(BackgroundWorkMotion.morph(opening: shown, reduceMotion: reducedMotion)) {
        showsBackgroundWork = shown
      }
    case let .sendSample(text):
      if store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        store.draft = text
      }
      sendMessage()
    case .toggleDisclosures:
      scrollEdgeBridge.onToggleSampleDisclosure?()
    case .jumpToLatest:
      scrollEdgeBridge.onScrollUpForJump?()
      Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(80))
        scrollEdgeBridge.jumpRequest += 1
      }
    case let .pickPhoto(index):
      Task { @MainActor in
        if plusPhotos.photos.isEmpty {
          await plusPhotos.load()
        }
        let id = plusPhotos.photos.indices.contains(index) ? plusPhotos.photos[index].id : "lab-photo-\(index)"
        plusPhotos.toggle(id)
      }
    case .commitPickedPhotos:
      addLibraryPhotos(plusPhotos.picks)
    case let .sheetStepLevel(steps):
      guard store.activePicker == .model, let model = store.currentModelInfo else { return }
      let scale = ModelLevelScale(variants: model.variants)
      guard scale.isAdjustable else { return }
      store.send(.modelLevelPicked(model, scale.stepped(from: store.rememberedLevel(for: model), by: steps)))
    case .sheetPickCurrent:
      guard store.activePicker == .model, let model = store.currentModelInfo else { return }
      store.send(.modelPickedWithLevel(model, store.rememberedLevel(for: model)))
    }
  }

  func headerControls(hostsSessionMenu: Bool) -> some View {
    HStack(spacing: 10) {
      if let onBack {
        backControl(onBack)
      } else if onCatchUpOpen == nil {
        drawerControl
          // Its label grows over the title.
          .zIndex(1)
      }
      // One capsule from the draft on: New Session over its project, then
      // the session's title, in place.
      headerTitle
      .background {
        if store.isDraft {
          Color.clear.onAppear { LabMarks.mark("draft_first_frame") }
        }
      }
      .steppingAside(noticeCoversTitle, reducedMotion: reducedMotion)
      // The title is centred on the header, not between the controls: the
      // side with less beside it gives up the difference, so a long title
      // grows evenly both ways until it meets the wider side's controls.
      .padding(.leading, max(0, titleCentring))
      .padding(.trailing, max(0, -titleCentring))
      // Fills the room between the controls, holding their edges even before
      // a draft has a title. A Spacer here would add the stack's spacing twice.
      .frame(maxWidth: .infinity)
      trailingHeaderControls(hostsSessionMenu: hostsSessionMenu)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { headerTrailingWidth = $0 }
    }
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { headerRowWidth = $0 }
    .padding(.horizontal, 12)
    .windowControlsClearance()
    .padding(.top, onCatchUpOpen == nil ? TranscriptMetrics.clustered : CatchUpMetrics.composerInset)
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .top)
    .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { headerHeight = $0 }
    .background {
      // The menu's rename, delete, and export prompts, while the sheet isn't
      // showing its own.
      if store.activePicker != .session, let sheet = store.scope(\.sessionSheet, action: \.sessionSheet) {
        Color.clear.modifier(SessionActionPresentations(sheet: sheet, title: store.session?.title))
      }
    }
  }

  /// What the header capsule reads: a draft's New Session, and once its
  /// session exists the session's title. The server's placeholder title
  /// reads the same as the draft's, so the first send changes nothing here;
  /// a real title blur-replaces it in the same capsule.
  private var headerTitleText: String? {
    guard let session = store.session else { return store.isDraft ? "New Session" : nil }
    let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
    if title.isEmpty || title.caseInsensitiveCompare("New session") == .orderedSame { return "New Session" }
    return session.title
  }

  /// The capsule's second line: the project, which a draft knows before
  /// the session list does.
  private var headerProjectName: String? {
    listContext.project?.name ?? (store.isDraft || store.session?.id == store.draftBecameSessionID ? store.draftProject?.name : nil)
  }

  static func headerProjectColor(for contrast: ColorSchemeContrast) -> Color {
    contrast == .increased ? .secondary : .primary.opacity(0.75)
  }

  /// The header's one title capsule. A draft and the session it becomes
  /// share it, so creating the session never replaces or moves it.
  @ViewBuilder
  private var headerTitle: some View {
    if let latestTitle = headerTitleText {
      let project = headerProjectName
      let projectStyle = Self.headerProjectColor(for: colorSchemeContrast)
      let isDraft = store.isDraft
      // A session just made from this draft reads New Session as the draft
      // did, without a resync's breathing.
      let isSyncing = !isDraft && !(store.session?.id == store.draftBecameSessionID && latestTitle == "New Session")
        && (store.isResyncing || store.sessionSheet?.operation == .autoRenaming)
      // Auto Rename's new title waits for the breath to ease back to full;
      // another session switched in place shows its own title at once.
      BreathingTitleHold(identity: transcriptIdentity, title: latestTitle, isBreathing: isSyncing) { title, animates in
        let titleView = VStack(spacing: 0) {
          HStack(spacing: 4) {
            SyncingSessionTitle(
              title: title,
              isSyncing: isSyncing,
              isLastKnown: !isDraft && store.refreshFailed,
              animates: animates
            )
            if onCatchUpOpen != nil {
              Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            }
          }
          if store.sessionSheet?.autoRenameFailed == true {
            Text("Couldn’t rename")
              .font(HeaderBlurTunables.projectFont.value.font)
              .foregroundStyle(projectStyle)
              .lineLimit(1)
              .motionSwapTransition()
          } else if let project {
            ProjectHeaderSubtitle(project: project)
              .font(HeaderBlurTunables.projectFont.value.font)
              .foregroundStyle(projectStyle)
              .lineLimit(1)
              .truncationMode(.tail)
              .motionSwapTransition()
          }
        }
        // A wider inset than the controls' 16 pt sets the text clear of the
        // capsule's rounded ends.
        .padding(.horizontal, HeaderBlurTunables.titleInset.value)
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 8 : 3)
        .frame(minHeight: HeaderBlurTunables.buttonSize.value)
        // A longer title is laid out at its full width at once while the
        // capsule grows to it: keep it inside the capsule's ends meanwhile.
        // (Taller than the capsule, so a blur drifting up isn't cut.)
        .mask { Capsule().padding(.vertical, -8) }
        // Title and directory sit on glass, like the controls beside them.
        .glassEffect(.regular.interactive(), in: .capsule) // tap-target: ok the title's Button below takes its whole capsule as a rect (`titleView.openCodeTapTarget()`)
        // The header doesn't carry the screen's transactions: the capsule
        // animates its own width when its words change.
        .animation(animates ? Motion.layout.animation(reduceMotion: reducedMotion) : nil, value: title)
        .animation(Motion.layout.animation(reduceMotion: reducedMotion), value: project)
        .animation(Motion.layout.animation(reduceMotion: reducedMotion), value: store.sessionSheet?.autoRenameFailed)
        Group {
          if let onCatchUpOpen {
            Button(action: onCatchUpOpen) { titleView.openCodeTapTarget() }
              .buttonStyle(.plain)
              .accessibilityHint("Opens the session and leaves Catch Up")
          } else {
            // A draft's capsule chooses its project; a session's shows its details.
            Button { if isDraft { store.send(.projectButtonTapped) } else { showSessionInfo() } } label: { titleView.openCodeTapTarget() }
              .buttonStyle(.plain)
              .accessibilityHint(isDraft ? (store.canChooseProject ? "Chooses where the session starts" : "") : "Shows session details")
          }
        }
        .accessibilityLabel(
          [title, store.sessionSheet?.autoRenameFailed == true ? "Couldn’t rename" : project].compactMap { $0 }.joined(separator: ", ")
        )
        .accessibilityShowsLargeContentViewer {
          VStack {
            Text(title)
            if store.sessionSheet?.autoRenameFailed == true {
              Text("Couldn’t rename")
            } else if let project {
              Text(project)
            }
          }
        }
        .accessibilityIdentifier(isDraft ? "draft-title" : "session-title")
        .accessibilityValue(
          isDraft ? "" : [store.isBusy ? "Running" : "Idle", store.isResyncing ? "Syncing" : store.refreshFailed ? "Last known" : nil]
            .compactMap { $0 }.joined(separator: ", ")
        )
      }
    }
  }

  /// A hung-up floating call's shape is still flying into the call button:
  /// the composer keeps the call's controls until it lands.
  var callLanding: Bool { floatingCallCenter.isLanding }

  var showsSessionMenu: Bool {
    onCatchUpOpen == nil && store.session != nil
  }

  /// A draft keeps the session menu's place, so the menu fading in as its
  /// session arrives moves nothing, the title least of all.
  var holdsSessionMenuSlot: Bool {
    onCatchUpOpen == nil && store.isDraft
  }

  /// Without `hostsSessionMenu`, the menu's slot stays empty for the caller
  /// to overlay the menu button there.
  private func trailingHeaderControls(hostsSessionMenu: Bool) -> some View {
    let size = HeaderBlurTunables.buttonSize.value
    return HStack(spacing: 8) {
      if let rootID = store.familyRootID, rootID != store.session?.id {
        floatingControl("arrow.uturn.backward", label: "Back to main session") {
          store.send(.familyPicked(rootID))
        }
      }
      if showsSessionMenu {
        if hostsSessionMenu {
          sessionMenuButton
            .transition(.opacity)
        } else {
          Color.clear
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        }
      } else if holdsSessionMenuSlot {
        Color.clear
          .frame(width: size, height: size)
          .accessibilityHidden(true)
      }
    }
    // The header doesn't carry the screen's transactions.
    .animation(Motion.microIn.animation(showsSessionMenu ? .enter : .exit, reduceMotion: reducedMotion), value: showsSessionMenu)
  }

  /// Session actions; the rim doubles as the context gauge.
  var sessionMenuButton: some View {
    let size = HeaderBlurTunables.buttonSize.value
    return Menu {
      sessionMenuItems
    } label: {
      Image(systemName: "ellipsis")
        .font(.body.weight(.semibold))
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .foregroundStyle(.primary)
        .openCodeGlassCircle(size)
        .overlay {
          if let fraction = store.contextFraction {
            SessionContextRing(fraction: fraction, lineWidth: 2, trackOpacity: 0)
              .padding(1)
              .transition(.opacity)
          }
        }
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    // The menu's button otherwise takes touches only inside the glass
    // circle, while the glass blooms for any touch in the square: a tap near
    // a corner pressed the button and fell through to the transcript.
    .contentShape(.rect)
    .accessibilityLabel("More")
    .accessibilityValue(store.contextUsage.map { SessionContextText.accessibilityValue(tokens: $0.tokens, limit: store.contextLimit) } ?? "")
    .accessibilityShowsLargeContentViewer {
      Label("More", systemImage: "ellipsis")
    }
    .accessibilityIdentifier("session-menu")
  }

  @ViewBuilder
  private var sessionMenuItems: some View {
    let title = store.session?.title ?? "Session"
    Section {
      if let isPinned = listContext.isPinned {
        Button(isPinned ? "Unpin" : "Pin", systemImage: isPinned ? "pin.slash" : "pin") {
          store.send(.sessionMenu(.pinTapped))
        }
      }
      Button("Rename", systemImage: "pencil") {
        store.send(.sessionMenu(.renameTapped(currentTitle: title)))
      }
      Button("Copy Session ID", systemImage: "square.on.square") {
        store.send(.sessionMenu(.copySessionIDTapped))
      }
      if listContext.isPinned != nil {
        Button(
          listContext.isUnread ? "Mark as Read" : "Mark as Unread",
          systemImage: listContext.isUnread ? "envelope.open" : "envelope.badge"
        ) {
          store.send(.sessionMenu(.readTapped))
        }
        Button(listContext.isMuted ? "Unmute" : "Mute", systemImage: listContext.isMuted ? "bell" : "bell.slash") {
          store.send(.sessionMenu(.muteTapped))
        }
        Toggle("Open at Launch", systemImage: "arrow.up.forward.app", isOn: Binding(
          get: { listContext.isOpenAtLaunch },
          set: { _ in store.send(.sessionMenu(.openAtLaunchTapped)) }
        ))
        .accessibilityIdentifier("session-menu-open-at-launch")
      }
    }
    Section {
      Button("Compact", systemImage: "rectangle.compress.vertical") { store.send(.sessionMenu(.compactTapped)) }
      Button("Fork", systemImage: "arrow.triangle.branch") { store.send(.sessionMenu(.forkTapped)) }
      Menu("Export", systemImage: "square.and.arrow.up") {
        Button("Markdown") { store.send(.sessionMenu(.exportTapped(.markdown, title: title))) }
        Button("JSON") { store.send(.sessionMenu(.exportTapped(.json, title: title))) }
      }
      Button("Media", systemImage: "photo.on.rectangle") { store.send(.sessionMediaTapped) }
        .accessibilityIdentifier("session-menu-media")
      Button("Session Info", systemImage: "info.circle") { showSessionInfo() }
      if FeedbackConfiguration.isAvailable {
        Button("Send Feedback", systemImage: "text.bubble") { store.send(.sendFeedbackTapped) }
          .accessibilityIdentifier("session-menu-feedback")
      }
#if !APP_STORE
      if developerMode {
        Button("Report a Problem", systemImage: "exclamationmark.bubble") {
          store.send(.reportProblemTapped)
        }
        .accessibilityIdentifier("session-menu-report-problem")
      }
#endif
    }
    if listContext.isPinned != nil {
      Section {
        Button("Archive", systemImage: "archivebox") {
          store.send(.sessionMenu(.archiveTapped))
        }
        .accessibilityIdentifier("session-menu-archive")
        Button("Delete Session", systemImage: "trash", role: .destructive) {
          store.send(.sessionMenu(.deleteTapped))
        }
      }
    }
  }

  func backControl(_ action: @escaping () -> Void) -> some View {
    let size = HeaderBlurTunables.buttonSize.value
    return Button(action: action) {
      Image(systemName: "chevron.backward")
        .font(.body.weight(.semibold))
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .foregroundStyle(.primary)
        .openCodeGlassCircle(size)
    }
    .buttonStyle(.plain)
    .keyboardShortcut("[", modifiers: .command)
    .accessibilityLabel("Back")
    .accessibilityShowsLargeContentViewer {
      Label("Back", systemImage: "chevron.backward")
    }
    .accessibilityIdentifier("subagent-back")
  }

  /// Matches the drawer button: the navigation bar is hidden on this screen.
  /// Beside a sidebar it's the sidebar's toggle instead (⌃⌘S, like iPadOS).
  var drawerControl: some View {
    let badge = sidebarShown == true ? nil : listContext.elsewhere
    let size = HeaderBlurTunables.buttonSize.value
    return Group {
      if sidebarShown != nil {
        Button(action: onOpenSessions) {
          Image(systemName: "sidebar.left")
            .font(.body.weight(.semibold))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .foregroundStyle(.primary)
            .openCodeGlassCircle(size)
            .overlay(alignment: .topTrailing) { DrawerBadgeDot(badge: badge) }
        }
        .buttonStyle(.plain)
        .keyboardShortcut(KeyboardShortcut("s", modifiers: [.command, .control]))
        .accessibilityLabel(sidebarShown == true ? "Hide sidebar" : "Show sidebar")
        .accessibilityValue(badge == .attention ? "A session needs your input" : badge == .unread ? "Unread sessions" : "")
        .accessibilityShowsLargeContentViewer {
          Label(sidebarShown == true ? "Hide sidebar" : "Show sidebar", systemImage: "sidebar.left")
        }
      } else {
        DrawerButton(
          badge: badge,
          notice: listContext.notice,
          maxWidth: max(size, headerRowWidth - headerTrailingWidth - 10),
          size: size,
          onOpenSessions: onOpenSessions,
          onNoticeTapped: onNoticeTapped
        )
      }
    }
  }

  /// How far the title capsule shifts to sit on the header's centre line:
  /// the difference between what each side holds beside it (its controls
  /// and the row's 10 pt spacing), positive towards the trailing edge.
  var titleCentring: CGFloat {
    guard !dynamicTypeSize.isAccessibilitySize else { return 0 }
    let buttonSize = HeaderBlurTunables.buttonSize.value
    let leading: CGFloat = onCatchUpOpen == nil ? buttonSize + 10 : 0
    // Known before it's measured (the first frame, the frame a draft becomes
    // a session): buttonSize controls, 8 pt apart.
    let back = store.familyRootID.map { $0 != store.session?.id } ?? false
    let count = (back ? 1 : 0) + (showsSessionMenu || holdsSessionMenuSlot ? 1 : 0)
    let controls = max(headerTrailingWidth, count == 0 ? 0 : CGFloat(count) * buttonSize + CGFloat(count - 1) * 8)
    let trailing = controls > 0 ? controls + 10 : 0
    return trailing - leading
  }

  /// While the drawer button's label shows, the title steps aside under it.
  var noticeCoversTitle: Bool { onBack == nil && sidebarShown == nil && listContext.notice != nil }

  func floatingControl(_ systemImage: String, label: String, action: @escaping () -> Void) -> some View {
    let size = HeaderBlurTunables.buttonSize.value
    return Button(action: action) {
      Image(systemName: systemImage)
        .font(.body.weight(.semibold))
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .foregroundStyle(.primary)
        .openCodeGlassCircle(size)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
    .accessibilityShowsLargeContentViewer {
      Label(label, systemImage: systemImage)
    }
  }
}

/// Lists the session screen's Tunables in the Tuning panel. A leaf of its own:
/// registering observes the tuning store, so this body runs again only when
/// tuning turns on or a value changes, never on the session's own renders.
struct SessionTunablesRegistration: View {
  var body: some View {
    let _ = Self.register()
    Color.clear
      .frame(width: 0, height: 0)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }

  static func register() {
    HeaderBlurTunables.register()
    ComposerTunables.register()
    OnePickerTunables.register()
    LaunchTunables.register()
    TranscriptTunables.register()
  }
}
