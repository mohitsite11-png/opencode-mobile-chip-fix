import ComposableArchitecture
import CoreSpotlight
#if DEBUG && canImport(HotReloadUI)
import HotReloadUI
#endif
import SwiftUI

#if DEBUG && canImport(HotReloadUI)
@HotReloadable
#endif
struct AppView: View {
  @Bindable var store: StoreOf<AppFeature>
  @Environment(\.tuningOverlay) private var tuningOverlay
  private var tuning: StoreOf<TuningFeature> { tuningOverlay.store }
  @State private var revealsPassword = false
  @State private var didCopyErrorReport = false
  @State private var serverPendingRemoval: OpenCodeServer?
  @Shared(.experimental(.welcomePreview)) private var welcomePreview
  @Shared(.experimental(.shareScreenWithAgents)) private var shareScreenWithAgents
  @FocusState private var focusedCredentialField: CredentialField?
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// The setup steps and their buttons stay phone-width, centred, on an iPad.
  private static let columnWidth: CGFloat = 520

  var body: some View {
    Group {
      if TuningAccess.isAvailable, let playground = tuning.activePlayground {
        TuningPlaygroundView(
          playground: playground,
          onSelectPlayground: { tuningOverlay.openPlayground($0) },
          onClose: { tuningOverlay.openPlayground(nil) }
        )
        .transition(.opacity)
      } else if let homeStore = store.scope(\.home, action: \.home) {
        HomeView(store: homeStore)
      } else if store.savedServers.isEmpty, ExperimentalFeature.welcomePreview.isActive(welcomePreview) {
        WelcomeView(
          store: store.scope(state: \.welcome, action: \.welcome),
          progress: store.connectionProgressLabel,
          problem: store.errorMessage,
          diagnosis: store.diagnosis,
          isDiagnosing: store.isDiagnosingConnection,
          onLoadInstantDiagnosis: { store.send(.loadInstantDiagnosis) },
          onFixAction: { store.send(.diagnosisFixTapped($0)) }
        )
      } else {
        connectionView
      }
    }
    // The playground and the app swap on the same frame.
    .animation(Motion.swap.animation(reduceMotion: reduceMotion), value: TuningAccess.isAvailable && tuning.activePlayground != nil)
    .launchBloomColdStart(
      isContentReady: isColdLaunchContentReady,
      isPlaygroundMode: TuningAccess.isAvailable && tuning.activePlayground != nil
    )
    .applyAppAppearance()
    // Over Home too: the drawer adds and edits servers without leaving it.
    .sheet(isPresented: $store.isEditingServer) {
      NavigationStack {
        ScrollViewReader { proxy in
          ScrollView {
            credentialForm
              .id("credential-form-top")
          }
          .scrollDismissesKeyboard(.interactively)
          .onChange(of: store.errorContext?.attempt) { _, attempt in
            guard attempt != nil else { return }
            withAnimation(Motion.layout.animation(reduceMotion: reduceMotion)) {
              proxy.scrollTo("credential-form-top", anchor: .top)
            }
          }
        }
        .navigationTitle(store.editingSavedServer == nil ? "New Server" : "Edit Server")
        .screenName(store.editingSavedServer == nil ? "New Server" : "Edit Server")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { store.send(.cancelEditingTapped) }
          }
        }
      }
      // Its password and headers, out of problem reports and voice screenshots.
      .hidesFromScreenshots()
    }
    .sheet(isPresented: $store.isScanningPairingCode) {
      PairingScannerView(
        onScanned: { store.send(.pairingCodeScanned($0)) },
        onCancel: { store.send(.scannerDismissed) }
      )
      .hidesFromScreenshots()
    }
    .errorAlert("Couldn’t Add Shared Items", message: $store.shareError)
    .errorAlert("Couldn’t Open Session", message: $store.notificationError)
    .errorAlert("Couldn’t Open Session", message: $store.systemActionError)
    .errorAlert(
      "Couldn’t Pair with Server",
      message: Binding(
        get: { store.pairingError },
        set: { if $0 == nil { store.send(.pairingErrorDismissed) } }
      )
    )
    .alert(
      store.pendingPairing?.title ?? "",
      isPresented: Binding(
        get: { store.pendingPairing != nil },
        set: {
          if !$0, let id = store.pendingPairing?.id {
            store.send(.pairingCancelled(id: id))
          }
        }
      ),
      presenting: store.pendingPairing
    ) { pending in
      Button("Pair") { store.send(.pairingConfirmed(id: pending.id)) }
      Button("Cancel", role: .cancel) { store.send(.pairingCancelled(id: pending.id)) }
    } message: { pending in
      Text(pending.message)
    }
    .task {
      store.send(.task)
      store.send(.pendingSharesRequested)
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { store.send(.pendingSharesRequested) }
    }
    // A pairing link opened from the camera, Messages, Safari or an opencode://pair deep link.
    .onOpenURL { url in
      LaunchBloomController.completeColdLaunch()
#if !APP_STORE
      // ScrawlKit's `.scrawl()` (OpenCodeApp) owns its setup links.
      let host = url.host?.lowercased()
      if host == "scrawl" || host == "tether" { return }
#endif
      // Continue in OpenCode: the share waiting in the App Group says where
      // to go. Opened from a share sheet over this app, it's already active.
      if ShareConversation.isContinueURL(url) {
        store.send(.pendingSharesRequested)
        return
      }
#if !APP_STORE
      if tuningOverlay.open(url) { return }
#endif
      if let action = SystemAction(url: url) {
        store.send(.systemActionReceived(action))
        return
      }
      guard OpenCodePairingLink.shouldHandleOpenURL(url) else { return }
      store.send(.pairingURLOpened(url))
    }
    // A session tapped in Spotlight.
    .onContinueUserActivity(CSSearchableItemActionType) { activity in
      LaunchBloomController.completeColdLaunch()
      guard let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
            let action = SystemAction(spotlightIdentifier: identifier) else { return }
      store.send(.systemActionReceived(action))
    }
    .onChange(of: store.pendingPairing != nil || store.pairingError != nil, initial: true) { _, hasPairingPrompt in
      if hasPairingPrompt {
        LaunchBloomController.completeColdLaunch()
      }
    }
    .onChange(of: scenePhase != .background, initial: true) { _, isInForeground in
      store.send(.foregroundChanged(isInForeground))
    }
    .onChange(of: clientTools, initial: true) { _, tools in
      store.send(.clientTools(.toolsChanged(tools)))
    }
    .onChange(of: store.errorMessage) { didCopyErrorReport = false }
  }

  /// The phone's client tools: links and audio always, the screen while
  /// its experiment is on.
  private var clientTools: Set<ClientTool> {
    var tools: Set<ClientTool> = [.voiceOpenURL, .voicePlayAudio, .voiceAudioControl]
#if !APP_STORE
    if ExperimentalFeature.shareScreenWithAgents.isActive(shareScreenWithAgents) { tools.insert(.voiceRequestScreen) }
#endif
    return tools
  }

  var isColdLaunchContentReady: Bool {
    Self.coldLaunchContentReady(store, launch: .coldLaunchController)
  }

  /// Readiness reads the open session's rows, so the root observes them only while
  /// a cold launch can still use the answer. Afterwards every streamed delta would
  /// re-render the whole root.
  static func coldLaunchContentReady(_ store: StoreOf<AppFeature>, launch: LaunchBloomController) -> Bool {
    guard launch.needsContentReadiness else { return true }
    return store.isColdLaunchContentReady
  }

  private var connectionView: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 28) {
          VStack(alignment: .leading, spacing: 14) {
            Image("OpenCodeWordmark")
              .resizable()
              .scaledToFit()
              .frame(width: 200, height: 36, alignment: .leading)
              .accessibilityLabel("OpenCode")
            Text(store.savedServers.isEmpty
                 ? "Keep your coding sessions moving from your \(ThisDevice.casualName)."
                 : "Pick up where you left off, or pair another computer.")
              .font(.body)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          .padding(.top, store.savedServers.isEmpty ? 24 : 0)

          if let message = store.errorMessage {
            connectionErrorCard(message: message)
          }

          if store.savedServers.isEmpty {
            setupSteps
          } else {
            savedServerList
          }

          if dynamicTypeSize.isAccessibilitySize {
            pairingActionsButtons
          }
        }
        .frame(maxWidth: Self.columnWidth, alignment: .leading)
        .padding(24)
        .frame(maxWidth: .infinity)
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        if !dynamicTypeSize.isAccessibilitySize {
          pairingActions
        }
      }
      // Without a navigation bar, scrolled content would run under the clock.
      .safeAreaInset(edge: .top, spacing: 0) {
        if store.savedServers.isEmpty {
          Color.clear
            .frame(height: 0)
            .background(Color(.systemBackground).ignoresSafeArea(edges: .top))
        }
      }
      .background(Color(.systemBackground))
      .navigationTitle(store.savedServers.isEmpty ? "" : "Servers")
      .screenName("Servers")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar(store.savedServers.isEmpty ? .hidden : .visible, for: .navigationBar)
      .toolbar {
        if store.returnServer != nil, store.connectionProgressLabel == nil {
          ToolbarItem(placement: .topBarLeading) {
            Button("Back", systemImage: "chevron.backward") { store.send(.returnToServerTapped) }
              .accessibilityLabel("Back to \(store.returnServer?.displayName ?? "server")")
          }
        }
      }
    }
  }

  /// What a new user needs on their computer before the scan can work.
  private var setupSteps: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("On your computer, open OpenCode and go to Settings → Pairing, or run opencode pair --remote in a terminal. Then scan the code with this \(ThisDevice.casualName).")
        .font(.body)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 16)
      Divider()
      setupSection(title: "Don’t have OpenCode yet?") {
        CopyCommandButton(command: "curl -fsSL https://opencode.ai/v2/install | bash") {
          store.send(.copyTextTapped($0))
        }
        Link(destination: URL(string: "https://opencode.ai/download")!) {
          Text("Other ways to install")
            .font(.footnote)
            .underline()
        }
        .foregroundStyle(.secondary)
      }
      Divider()
      setupSection(title: "Or run this in a terminal") {
        CopyCommandButton(command: "opencode pair --remote") {
          store.send(.copyTextTapped($0))
        }
        Text("It works from any network.")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        pasteRow
      }
    }
    .accessibilityElement(children: .contain)
  }

  /// Paste for a copied pairing link; a failed paste says why in place of the prompt.
  @ViewBuilder private var pasteRow: some View {
    let pasteButton = Button {
      store.send(.pastePairingCodeTapped)
    } label: {
      Label("Paste", systemImage: "doc.on.clipboard")
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }
    .openCodeSecondaryButton()
    .disabled(store.connectionProgressLabel != nil)
    let promptText = Group {
      if let pasteError = store.pasteError {
        Text(pasteError).foregroundStyle(.orange)
      } else {
        Text("Or copy the link it prints, then").foregroundStyle(.secondary)
      }
    }
      .font(.footnote)
      .fixedSize(horizontal: false, vertical: true)
    if dynamicTypeSize.isAccessibilitySize {
      VStack(alignment: .leading, spacing: 10) {
        promptText
        pasteButton
      }
    } else {
      HStack(spacing: 10) {
        promptText
        pasteButton
      }
    }
  }

  private func setupSection<Detail: View>(title: String, @ViewBuilder detail: () -> Detail) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title)
        .font(.headline)
        .fixedSize(horizontal: false, vertical: true)
      detail()
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, 16)
    .accessibilityElement(children: .combine)
  }

  private var errorTitle: String {
    switch store.errorPhase {
    case .pair: "Couldn’t Pair"
    case .loadSessions: "Couldn’t Load Sessions"
    case .connect, nil: "Couldn’t connect to \(store.errorContext?.friendlyName ?? "server")"
    }
  }

  /// Local messages format commands as `code`; render that instead of backticks.
  private func formatted(_ message: String) -> AttributedString {
    (try? AttributedString(
      markdown: message,
      options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    )) ?? AttributedString(message)
  }

  private var appVersion: String {
    AppVersion.current.version
  }

  private var appBuild: String {
    AppVersion.current.build
  }

  private func connectionErrorCard(message: String) -> some View {
    ConnectionDiagnosisCard(
      title: errorTitle,
      fallbackMessage: message,
      errorContext: store.errorContext,
      diagnosis: store.diagnosis,
      isDiagnosing: store.isDiagnosingConnection,
      appVersion: appVersion,
      appBuild: appBuild,
      didCopyReport: didCopyErrorReport,
      onPrimaryFix: { store.send(.diagnosisFixTapped($0)) },
      onCopyCommand: { store.send(.copyTextTapped($0)) },
      onCopyErrorReport: {
        guard let report = store.state.errorReport(
          appVersion: appVersion, build: appBuild, generatedAt: .now
        ) else { return }
        store.send(.copyTextTapped(report))
        didCopyErrorReport = true
      },
      onRunActiveTest: { store.send(.runActiveConnectionTestTapped) }
    )
    .task(id: store.errorContext?.attempt) {
      store.send(.loadInstantDiagnosis)
    }
  }

  private var pairingActionsButtons: some View {
    VStack(spacing: 12) {
      Button {
        store.send(.addServerTapped)
      } label: {
        Text("Enter a Server Manually")
          .pairingActionLabel(prominent: false)
      }
      .buttonStyle(.plain)

      Button {
        store.send(.scanPairingCodeTapped)
      } label: {
        HStack(spacing: 10) {
          if let progress = store.connectionProgressLabel {
            ProgressView()
              .tint(Color(.systemBackground))
            Text(progress)
          } else {
            Image(systemName: "qrcode.viewfinder")
              .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            Text("Scan Pairing Code")
          }
        }
        .pairingActionLabel(prominent: true)
      }
      .buttonStyle(.plain)
      .disabled(store.connectionProgressLabel != nil)
    }
  }

  private var pairingActions: some View {
    pairingActionsButtons
      .frame(maxWidth: Self.columnWidth)
      .frame(maxWidth: .infinity)
      .padding(.horizontal, 24)
      .padding(.top, 12)
      .padding(.bottom, 16)
      .background(Color(.systemBackground))
  }

  private var savedServerList: some View {
    VStack(spacing: 12) {
      ForEach(store.savedServers, id: \.persistenceID) { server in
        HStack(spacing: 14) {
          Button {
            store.send(.serverTapped(server))
          } label: {
            HStack(spacing: 14) {
              Image(systemName: server.isSecure ? "lock.fill" : "server.rack")
                .font(.subheadline)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(.secondary)
                .frame(width: 22)

              VStack(alignment: .leading, spacing: 2) {
                Text(server.displayName)
                  .font(.headline)
                  .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                  .truncationMode(.middle)
                if store.connectingServerID == server.id, let progress = store.connectionProgressLabel {
                  Text(progress)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                } else if let detail = serverRowDetail(server) {
                  Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .truncationMode(.middle)
                }
              }
              Spacer(minLength: 8)
            }
            .contentShape(.rect)
          }
          .buttonStyle(.plain)

          if store.connectingServerID == server.id {
            ProgressView()
              .accessibilityLabel(store.connectionProgressLabel ?? "Connecting")
          } else {
            Button {
              store.send(.editServerTapped(server))
            } label: {
              Image(systemName: "pencil")
                .font(.subheadline)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Edit \(server.displayName)")
            .accessibilityShowsLargeContentViewer {
              Label("Edit \(server.displayName)", systemImage: "pencil")
            }

            Button {
              serverPendingRemoval = server
            } label: {
              Image(systemName: "trash")
                .font(.subheadline)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(server.displayName)")
            .accessibilityShowsLargeContentViewer {
              Label("Remove \(server.displayName)", systemImage: "trash")
            }
          }
        }
        .padding(16)
        .openCodeGlass(in: .rect(cornerRadius: 20), interactive: true) // tap-target: ok the server list's card, not a control: its rows own their targets
      }
    }
    .confirmationDialog(
      "Remove \(serverPendingRemoval?.displayName ?? "server")?",
      isPresented: Binding(get: { serverPendingRemoval != nil }, set: { if !$0 { serverPendingRemoval = nil } }),
      titleVisibility: .visible,
      presenting: serverPendingRemoval
    ) { server in
      Button("Remove Server", role: .destructive) { store.send(.serverDeleted(server)) }
    } message: { _ in
      Text("This forgets the address and password on this \(ThisDevice.name). Sessions on the server are not affected.")
    }
  }

  /// The address when the name doesn't say it, a username other than the
  /// default, and whether it's the server in use.
  private func serverRowDetail(_ server: OpenCodeServer) -> String? {
    var parts: [String] = []
    if server.displayName != server.host { parts.append(server.host) }
    if server.username != "opencode" { parts.append(server.username) }
    if store.savedServer?.persistenceID == server.persistenceID { parts.append("last used") }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  private var credentialForm: some View {
    VStack(alignment: .leading, spacing: 16) {
      if let message = store.errorMessage {
        connectionErrorCard(message: message)
      }

      field(label: "Name", field: .name) {
        // Blank keeps the name the address gives, shown as the prompt.
        TextField("Name", text: $store.serverName, prompt: placeholder(store.credentialNamePrompt))
          .textInputAutocapitalization(.words)
          .autocorrectionDisabled()
          .submitLabel(.next)
          .onSubmit { focusedCredentialField = CredentialField.name.next }
          .accessibilityLabel("Name")
      }

      field(label: "Server address", field: .address) {
        TextField("Server address", text: $store.serverURL, prompt: placeholder("http://192.168.1.20:4096"))
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .keyboardType(.URL)
          .textContentType(.URL)
          .submitLabel(.next)
          .onSubmit { focusedCredentialField = CredentialField.address.next }
          .accessibilityLabel("Server address")
      }

      field(label: "Username", field: .username) {
        // No username/password content types: these are server credentials,
        // and iOS would offer to save even a rejected password to Keychain.
        TextField("Username", text: $store.username, prompt: placeholder("opencode"))
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .submitLabel(.next)
          .onSubmit { focusedCredentialField = CredentialField.username.next }
          .accessibilityLabel("Username")
      }

      field(label: "Password", field: .password) {
        HStack {
          Group {
            if revealsPassword {
              TextField("Password", text: $store.password, prompt: placeholder("Password"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            } else {
              SecureField("Password", text: $store.password, prompt: placeholder("Password"))
            }
          }
          // Opts out of iOS's "Save Password?" heuristic for secure fields.
          .textContentType(.oneTimeCode)
          .submitLabel(.go)
          .accessibilityLabel("Password")
          .onSubmit {
            guard !isConnectDisabled else { return }
            focusedCredentialField = nil
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            store.send(.connectButtonTapped)
          }

          Button { revealsPassword.toggle() } label: {
            Image(systemName: revealsPassword ? "eye.slash" : "eye")
              .font(.body)
              .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
              .foregroundStyle(.secondary)
              .frame(width: 44, height: 44)
              .contentShape(.rect)
          }
          .buttonStyle(.plain)
          .accessibilityLabel(revealsPassword ? "Hide Password" : "Show Password")
          .accessibilityShowsLargeContentViewer {
            Label(revealsPassword ? "Hide Password" : "Show Password", systemImage: revealsPassword ? "eye.slash" : "eye")
          }
        }
      }

      headerFields

      Button {
        focusedCredentialField = nil
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        store.send(.connectButtonTapped)
      } label: {
        HStack {
          if store.connectionProgressLabel != nil {
            ProgressView()
              .tint(.secondary)
          }
          Text(store.connectionProgressLabel ?? (store.editingSavedServer == nil ? "Connect" : "Save and connect"))
          Spacer()
          Image(systemName: "arrow.right")
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        .font(.headline)
        .frame(maxWidth: .infinity)
        .foregroundStyle(isConnectDisabled ? Color.secondary : Color(.systemBackground))
      }
      .openCodePrimaryButton()
      .tint(isConnectDisabled ? Color(.tertiarySystemFill) : Color(.label))
      .disabled(isConnectDisabled)

      Text(formatted(editHint))
        .font(.footnote)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(24)
    .onChange(of: store.errorContext?.attempt) { _, attempt in
      if attempt != nil {
        focusedCredentialField = nil
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
      }
    }
  }

  private func field<Content: View>(
    label: String,
    field: CredentialField,
    @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 7) {
      Text(label)
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
      content()
        .focused($focusedCredentialField, equals: field)
        .padding(.horizontal, 14)
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 6 : 0)
        .frame(minHeight: 50)
        .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 14))
    }
  }

  private var editHint: String {
    guard let editing = store.editingSavedServer else {
      return "Paste the link `opencode pair --remote` prints to pair, or use the address and password your OpenCode server runs with. The username is usually opencode."
    }
    return editing.usesPairingToken
      ? "Changes are saved once this server connects. This server was paired, so its password is a session token; scan a new pairing code instead of changing it."
      : "Changes are saved once this server connects."
  }

  private var isConnectDisabled: Bool {
    store.connectionProgressLabel != nil
      || store.serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || store.headerProblem != nil
  }

  /// Custom headers: rows of name and value, sent with every request.
  private var headerFields: some View {
    VStack(alignment: .leading, spacing: 7) {
      Text("Headers")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
      ForEach(store.headers.indices, id: \.self) { index in
        let nameField = TextField("Header name", text: headerBinding(index, \.name), prompt: placeholder("Name"))
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .padding(.horizontal, 14)
          .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 6 : 0)
          .frame(minHeight: 50)
          .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 14))
          .accessibilityLabel("Header \(index + 1) name")
        let valueField = TextField("Header value", text: headerBinding(index, \.value), prompt: placeholder("Value"))
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .privacySensitive()
          .padding(.horizontal, 14)
          .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 6 : 0)
          .frame(minHeight: 50)
          .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 14))
          .accessibilityLabel("Header \(index + 1) value")
        let removeButton = Button {
          var headers = store.headers
          guard headers.indices.contains(index) else { return }
          headers.remove(at: index)
          $store.headers.wrappedValue = headers
        } label: {
          Image(systemName: "minus.circle.fill")
            .font(.body)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .foregroundStyle(.red)
            .frame(width: 44, height: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove Header \(index + 1)")
        .accessibilityShowsLargeContentViewer {
          Label("Remove Header \(index + 1)", systemImage: "minus.circle.fill")
        }
        if dynamicTypeSize.isAccessibilitySize {
          VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
              nameField
              removeButton
            }
            valueField
          }
        } else {
          HStack(spacing: 8) {
            nameField
            valueField
            removeButton
          }
        }
      }
      Button {
        $store.headers.wrappedValue = store.headers + [.init(name: "", value: "")]
      } label: {
        Label("Add Header", systemImage: "plus")
          .font(.subheadline.weight(.medium))
          .frame(minHeight: 44)
      }
      .buttonStyle(.plain)
      .foregroundStyle(.secondary)
      Text(store.headerProblem ?? "Sent with every request, for a proxy in front of the server such as Cloudflare Access.")
        .font(.footnote)
        .foregroundStyle(store.headerProblem == nil ? Color.secondary : Color.red)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  /// A row edit that can't land on a row just removed.
  private func headerBinding(_ index: Int, _ field: WritableKeyPath<OpenCodeServer.Header, String>) -> Binding<String> {
    Binding(
      get: { store.headers.indices.contains(index) ? store.headers[index][keyPath: field] : "" },
      set: { value in
        var headers = store.headers
        guard headers.indices.contains(index) else { return }
        headers[index][keyPath: field] = value
        $store.headers.wrappedValue = headers
      }
    )
  }

  private func placeholder(_ text: String) -> Text {
    Text(text).foregroundStyle(Color(.placeholderText))
  }
}

private extension View {
  /// Peer pairing actions share one shape; prominence is carried by the fill alone.
  func pairingActionLabel(prominent: Bool) -> some View {
    font(.headline)
      .multilineTextAlignment(.center)
      .fixedSize(horizontal: false, vertical: true)
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .frame(maxWidth: .infinity, minHeight: 52)
      .foregroundStyle(prominent ? Color(.systemBackground) : Color.primary)
      .background(prominent ? Color.primary : Color(.tertiarySystemFill), in: .rect(cornerRadius: 16))
      .contentShape(.rect(cornerRadius: 16))
  }

  func errorAlert(_ title: String, message: Binding<String?>) -> some View {
    alert(title, isPresented: Binding(
      get: { message.wrappedValue != nil },
      set: { if !$0 { message.wrappedValue = nil } }
    )) {
      Button("OK") { message.wrappedValue = nil }
    } message: {
      Text(message.wrappedValue ?? "")
    }
  }
}

/// A terminal command shown in the setup steps; tapping copies it.
private struct CopyCommandButton: View {
  let command: String
  var onCopy: (String) -> Void = { _ in }
  @State private var copied = false
  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  var body: some View {
    Button {
      onCopy(command)
      withAnimation(Motion.swap.animation(reduceMotion: reducedMotion)) { copied = true }
      Task {
        try? await Task.sleep(for: .seconds(1.5)) // motion-allow: sleep-visual-timer -- the Copied checkmark's dwell
        withAnimation(Motion.swap.animation(reduceMotion: reducedMotion)) { copied = false }
      }
    } label: {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(command)
          .font(.custom("BerkeleyMonoVariable-Regular", size: 15, relativeTo: .callout))
          .foregroundStyle(.primary)
          .multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)
        Image(systemName: copied ? "checkmark" : "square.on.square")
          .font(.footnote.weight(.medium))
          .foregroundStyle(.secondary)
          .contentTransition(reducedMotion ? .opacity : .symbolEffect(.replace))
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 8))
      .frame(minHeight: 44)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Copy \(command)")
    .accessibilityValue(copied ? "Copied" : "")
  }
}

nonisolated enum CredentialField: Hashable, Sendable, CaseIterable {
  case name
  case address
  case username
  case password

  var next: Self? {
    switch self {
    case .name: .address
    case .address: .username
    case .username: .password
    case .password: nil
    }
  }
}

/// The device the app runs on, as its copy names it.
enum ThisDevice {
  static let isPad = UIDevice.current.userInterfaceIdiom == .pad
  /// “this iPhone”, “this iPad”.
  static let name = isPad ? "iPad" : "iPhone"
  /// “your phone”, “your iPad”.
  static let casualName = isPad ? "iPad" : "phone"
}
