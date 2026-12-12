import ComposableArchitecture
import SwiftUI
import UIKit

/// What Home knows about the open session that its screen shows.
struct SessionListContext: Equatable {
  /// The session's project, unless it has none (`global`).
  var project: OpenCodeProject?
  /// nil when the session isn't a list row (a subagent).
  var isPinned: Bool?
  var isUnread = false
  /// Kept out of Catch Up and unread badges.
  var isMuted = false
  /// Open at Launch: the app opens to it where it would open a new session.
  var isOpenAtLaunch = false
  /// Another session needs input or is unread: the drawer button shows it.
  var elsewhere: DrawerBadge?
  /// In-App Notices: what the drawer button says about another session.
  var notice: InAppNotice?
  /// Server Flow: the server dropped; a pill above the composer says so.
  var connection: ServerConnectionNotice?

  nonisolated static let globalProjectID = "global"

  static func project(for session: OpenCodeSession?, in projects: [OpenCodeProject]) -> OpenCodeProject? {
    guard let session, session.projectID != globalProjectID else { return nil }
    return projects.first { $0.id == session.projectID }
  }
}

nonisolated enum DrawerBadge: Equatable, Sendable {
  case attention, unread
}

/// Session details and actions, opened from the header's title or the … menu.
struct SessionSheetView: View {
  let store: StoreOf<SessionFeature>
  let context: SessionListContext

  var body: some View {
    if let sheet = store.scope(\.sessionSheet, action: \.sessionSheet) {
      SessionSheetContent(store: store, sheet: sheet, context: context)
    }
  }
}

private struct SessionSheetContent: View {
  let store: StoreOf<SessionFeature>
  @Bindable var sheet: StoreOf<SessionSheetFeature>
  let context: SessionListContext
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var colorSchemeContrast
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Dependency(\.sessionNotifications) private var sessionNotifications
  /// The content's height, so the sheet opens just tall enough for it.
  @State private var contentHeight: CGFloat = 420
  @ScaledMetric(relativeTo: .title2) private var orbSize: CGFloat = 22
  /// From the orb's centre down to the title's first baseline: half a cap height.
  @ScaledMetric(relativeTo: .title2) private var orbToBaseline: CGFloat = 8
  @ScaledMetric(relativeTo: .callout) private var providerIconSize: CGFloat = 18
  @ScaledMetric(relativeTo: .callout) private var ringSize: CGFloat = 16

  private var session: OpenCodeSession? { store.session }
  private var isBusy: Bool { sheet.operation != nil }
  private var isListRow: Bool { context.isPinned != nil }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        hero
        tiles
        detailsCard
        mediaCard
        if isListRow, sessionNotifications.isAvailable {
          alwaysNotifyCard
        }
        if isListRow {
          deleteRow
        }
      }
      .padding(.horizontal, 18)
      .padding(.top, 28)
      .padding(.bottom, 24)
      .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { contentHeight = $0 }
    }
    .scrollBounceBehavior(.basedOnSize)
    .modifier(SheetGlassBackground())
    .accessibilityIdentifier("session-sheet")
    // Inside the sheet's root, not around it: wrapping the scoped content
    // broke Fork's hand-off to the copy (OC-371).
    .screenName("Session Sheet")
    // Just tall enough for its content; drag up for the full height.
    .presentationDetents([.height(contentHeight), .large])
    .presentationDragIndicator(.visible)
    .modifier(SessionActionPresentations(sheet: sheet, title: session?.title))
  }

  // MARK: Hero: status orb, title, where it runs

  private enum Status {
    case working, waiting, idle
  }

  private var status: Status {
    if !store.permissionRequests.isEmpty || !store.formRequests.isEmpty { return .waiting }
    if store.isBusy { return .working }
    return .idle
  }

  private var hero: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        let toBaseline = orbToBaseline
        statusOrb
          .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + toBaseline }
        VStack(alignment: .leading, spacing: 3) {
          titleButton
          locationLine
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var statusText: String {
    switch status {
    case .working: "Working"
    case .waiting: "Needs your input"
    case .idle: "Idle"
    }
  }

  /// The session's own activity, drawn like a subagent's elsewhere.
  private var statusOrb: some View {
    let activity = SubagentActivity(
      sessionID: session?.id,
      phase: status == .idle ? .idle : .running,
      needsInput: status == .waiting
    )
    return AgentActivityGlyph(source: .subagent(activity), size: orbSize)
      .environment(\.agentActivityScope, "\(store.server.persistenceID)|\(session?.id ?? "draft")|sheet")
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Status")
      .accessibilityValue(statusText)
      .accessibilityIdentifier("session-sheet-status")
  }

  private var titleButton: some View {
    Button {
      sheet.send(.renameTapped(currentTitle: session?.title ?? ""))
    } label: {
      // Auto Rename's new title waits for the breath to ease back to full.
      BreathingTitleHold(
        identity: session?.id, title: session?.title ?? "", isBreathing: sheet.operation == .autoRenaming
      ) { title, animates in
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(title)
            .font(.title2.weight(.bold))
            .foregroundStyle(.primary)
            .multilineTextAlignment(.leading)
            .lineLimit(3)
            .titleBreathing(sheet.operation == .autoRenaming)
            .id(title)
            .transition(.titleRoll(reduceMotion: reduceMotion))
          if sheet.operation == .renaming {
            ProgressView().controlSize(.small)
          }
        }
        .animation(animates ? Motion.swap.animation(reduceMotion: reduceMotion) : nil, value: title)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      // A one-line title is 25 pt tall. The sheet's grabber takes touches
      // down to the title's first line, so its target grows only downward,
      // over the location line, to 50 pt: 48 as the sheet draws it (0.96),
      // 44 or more of it below the grabber's reach. Nothing moves.
      .minimumHitTarget(side: 50, topReach: 0)
    }
    .buttonStyle(.plain)
    .disabled(isBusy)
    .accessibilityLabel("Rename Session")
    .accessibilityValue([session?.title, sheet.autoRenameFailed ? "Couldn’t rename" : nil].compactMap { $0 }.joined(separator: ", "))
    .accessibilityIdentifier("session-sheet-title")
  }

  @ViewBuilder
  private var locationLine: some View {
    if let session {
      let name = context.project?.name ?? URL(fileURLWithPath: session.directory).lastPathComponent
      VStack(alignment: .leading, spacing: 3) {
        if sheet.autoRenameFailed {
          Text("Couldn’t rename")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        HStack(alignment: .firstTextBaseline, spacing: 7) {
          Text(name)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .layoutPriority(1)
          Text(SessionSheetFormat.displayPath(session.directory))
            .font(.footnote)
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .truncationMode(.head)
        }
      }
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("session-sheet-location")
      // The title's 44 pt target reaches over it.
      .allowsHitTesting(false)
    }
  }

  // MARK: Tiles

  /// Six across; at accessibility sizes they wrap into rows of three, then two.
  private func tileColumns(count: Int) -> [GridItem] {
    let across = dynamicTypeSize >= .accessibility3 ? 2 : dynamicTypeSize.isAccessibilitySize ? 3 : count
    return Array(repeating: GridItem(.flexible(), spacing: 0, alignment: .top), count: min(count, across))
  }

  private var tiles: some View {
    LazyVGrid(columns: tileColumns(count: isListRow ? 6 : 3), spacing: 4) {
      if isListRow {
        toggleTile("Pin", onTitle: "Pinned", systemImage: "pin", onImage: "pin.fill",
                   isOn: context.isPinned == true, id: "pin") { sheet.send(.pinTapped) }
        toggleTile("Unread", onTitle: "Unread", systemImage: "envelope.open", onImage: "envelope.badge.fill",
                   isOn: context.isUnread, id: "read") { sheet.send(.readTapped) }
        toggleTile("Mute", onTitle: "Muted", systemImage: "bell", onImage: "bell.slash.fill",
                   isOn: context.isMuted, id: "mute") { sheet.send(.muteTapped) }
      }
      actionTile("Compact", systemImage: "rectangle.compress.vertical", inFlight: sheet.operation == .compacting, id: "compact") {
        sheet.send(.compactTapped)
      }
      actionTile("Fork", systemImage: "arrow.triangle.branch", inFlight: sheet.operation == .forking, id: "fork") {
        sheet.send(.forkTapped)
      }
      exportTile
    }
    .padding(.horizontal, -6)
  }

  /// Pin, Unread and Mute: the caption may read as the state (Pinned), but
  /// VoiceOver hears one name with its value.
  private func toggleTile(
    _ title: String,
    onTitle: String,
    systemImage: String,
    onImage: String,
    isOn: Bool,
    id: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      SessionSheetTile(title: isOn ? onTitle : title, systemImage: isOn ? onImage : systemImage, isOn: isOn)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(title)
    .accessibilityValue(isOn ? "On" : "Off")
    .accessibilityInputLabels(title == onTitle ? [title] : [title, onTitle])
    .accessibilityIdentifier("session-sheet-\(id)")
  }

  private func actionTile(
    _ title: String,
    systemImage: String,
    inFlight: Bool,
    id: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      SessionSheetTile(title: title, systemImage: systemImage, inFlight: inFlight, dimmed: isBusy && !inFlight)
    }
    .buttonStyle(.plain)
    .disabled(isBusy)
    .accessibilityLabel(title)
    .accessibilityIdentifier("session-sheet-\(id)")
  }

  private var exportTile: some View {
    let inFlight: Bool = if case .exporting = sheet.operation { true } else { false }
    return Menu {
      ForEach(OpenCodeExportFormat.allCases, id: \.self) { format in
        Button(format == .markdown ? "Markdown" : "JSON") {
          sheet.send(.exportTapped(format, title: session?.title ?? "Session"))
        }
      }
    } label: {
      SessionSheetTile(title: "Export", systemImage: "square.and.arrow.up", inFlight: inFlight, dimmed: isBusy && !inFlight)
    }
    .menuStyle(.borderlessButton)
    .buttonStyle(.plain)
    .tint(.primary)
    .disabled(isBusy)
    .accessibilityLabel("Export")
    .accessibilityIdentifier("session-sheet-export")
  }

  // MARK: Model, context, cost

  private var cardFill: AnyShapeStyle {
    switch (colorScheme, colorSchemeContrast) {
    case (.dark, .increased): AnyShapeStyle(.fill.tertiary)
    case (.dark, _): AnyShapeStyle(.fill.quaternary)
    case (_, .increased): AnyShapeStyle(Color.primary.opacity(0.1))
    default: AnyShapeStyle(Color.primary.opacity(0.05))
    }
  }

  private var detailsCard: some View {
    VStack(spacing: 0) {
      modelRow
      Divider().padding(.leading, 16)
      contextRow
      Divider().padding(.leading, 16)
      costRow
    }
    .background(cardFill, in: .rect(cornerRadius: 20, style: .continuous))
  }

  /// Key and value on one line; stacked at accessibility sizes so the value keeps its room.
  private func detailRow<Value: View>(_ key: String, @ViewBuilder value: () -> Value) -> some View {
    let layout = dynamicTypeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
      : AnyLayout(HStackLayout(spacing: 10))
    return layout {
      Text(key)
        .foregroundStyle(.secondary)
        .layoutPriority(1)
      if !dynamicTypeSize.isAccessibilitySize {
        Spacer(minLength: 8)
      }
      value()
    }
    .font(.callout)
    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
    .padding(.horizontal, 16)
    .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 10 : 0)
    .contentShape(.rect)
  }

  /// The current reasoning level, when the model has levels and one is chosen.
  private var currentLevel: (variants: [String], level: String)? {
    guard let level = store.currentModel?.variant, level != "default",
          let model = store.currentModelInfo, !model.variants.isEmpty else { return nil }
    return (ModelVariant.sorted(model.variants), level)
  }

  private var modelRow: some View {
    Button {
      store.send(.modelButtonTapped)
    } label: {
      detailRow("Model") {
        HStack(spacing: 7) {
          if let providerID = store.currentModel?.providerID,
             ProviderIcon.showsInlineMark(for: providerID) {
            ProviderIcon(providerID: providerID, canonical: store.currentModelInfo?.canonicalProviderID)
              .frame(width: providerIconSize, height: providerIconSize)
              .foregroundStyle(.primary)
          }
          Text(store.currentModelName)
            .lineLimit(1)
          if let currentLevel {
            ModelLevelBars(variants: currentLevel.variants, level: currentLevel.level)
              .foregroundStyle(.primary)
              .padding(.leading, 3)
            Text(ModelVariant.label(currentLevel.level))
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          Image(systemName: "chevron.right")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.tertiary)
        }
      }
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Model")
    .accessibilityValue(store.currentModelLabel)
    .accessibilityAddTraits(.isButton)
    .accessibilityIdentifier("session-sheet-model")
  }

  private var contextRow: some View {
    let usage = store.contextUsage
    let alignment: HorizontalAlignment = dynamicTypeSize.isAccessibilitySize ? .leading : .trailing
    return detailRow("Context") {
      if let fraction = store.contextFraction {
        let pct = SessionContextRing.percent(fraction)
        HStack(spacing: 6) {
          SessionContextRing(fraction: fraction, lineWidth: 2.2)
            .frame(width: ringSize, height: ringSize)
          RollingNumber(
            text: "\(pct)%",
            font: .textStyle(.callout, monospacedDigits: true),
            alignment: alignment
          )
        }
        .animation(Motion.layout.animation(reduceMotion: reduceMotion), value: pct)
      } else if let usage {
        RollingNumber(
          text: "\(usage.tokens.formatted()) tokens",
          font: .textStyle(.callout, monospacedDigits: true),
          alignment: alignment
        )
      } else {
        Text("—").foregroundStyle(.secondary)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Context")
    .accessibilityValue(usage.map { SessionContextText.accessibilityValue(tokens: $0.tokens, limit: store.contextLimit) } ?? "Unknown")
    .accessibilityIdentifier("session-sheet-context")
  }

  private var costRow: some View {
    let cost = store.sessionCost
    let alignment: HorizontalAlignment = dynamicTypeSize.isAccessibilitySize ? .leading : .trailing
    return detailRow("Cost") {
      if let cost {
        RollingNumber(
          text: cost.formatted(.currency(code: "USD")),
          font: .textStyle(.callout, monospacedDigits: true),
          alignment: alignment
        )
      } else {
        Text("—").foregroundStyle(.secondary)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Cost")
    .accessibilityValue(cost.map { $0.formatted(.currency(code: "USD")) } ?? "Unknown")
    .accessibilityIdentifier("session-sheet-cost")
  }

  // MARK: Media

  /// Session Media: the images, files and links the session shared.
  private var mediaCard: some View {
    Button {
      store.send(.sessionMediaTapped)
    } label: {
      detailRow("Media") {
        HStack(spacing: 7) {
          Text("Files and Links")
            .foregroundStyle(.secondary)
            .lineLimit(1)
          Image(systemName: "chevron.right")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.tertiary)
        }
      }
    }
    .buttonStyle(.plain)
    .disabled(session == nil)
    .background(cardFill, in: .rect(cornerRadius: 20, style: .continuous))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Media")
    .accessibilityValue("Files and links")
    .accessibilityAddTraits(.isButton)
    .accessibilityIdentifier("session-sheet-media")
  }

  // MARK: Always Notify

  private var alwaysNotifyCard: some View {
    let isOn = sheet.alwaysNotifyPending ?? session?.alwaysNotify ?? false
    return VStack(alignment: .leading, spacing: 8) {
      Toggle("Always Notify", isOn: Binding(get: { isOn }, set: { sheet.send(.alwaysNotifyToggled($0)) }))
        .font(.callout)
        .disabled(sheet.alwaysNotifyPending != nil)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 10 : 0)
        .background(cardFill, in: .rect(cornerRadius: 20, style: .continuous))
        .accessibilityIdentifier("session-sheet-always-notify")
      Text("Notify this \(ThisDevice.name) whenever a reply finishes, even ones you didn’t send from here.")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
    }
  }

  // MARK: Delete

  private var deleteRow: some View {
    Button(role: .destructive) {
      sheet.send(.deleteTapped)
    } label: {
      Text("Delete Session")
        .font(.callout)
        .foregroundStyle(.red)
        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 10 : 0)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .disabled(isBusy)
    .background(cardFill, in: .rect(cornerRadius: 20, style: .continuous))
    .accessibilityIdentifier("session-sheet-delete")
  }
}

/// One of the sheet's quiet tiles: a monochrome glyph over its caption, no
/// fill. A toggle that's on shows its filled glyph and a semibold caption.
private struct SessionSheetTile: View {
  var title: String
  var systemImage: String
  var isOn = false
  var inFlight = false
  /// Another action is running.
  var dimmed = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @ScaledMetric(relativeTo: .caption) private var iconSize: CGFloat = 22

  var body: some View {
    VStack(spacing: 6) {
      ZStack {
        if inFlight {
          ProgressView()
        } else {
          Image(systemName: systemImage)
            .font(.system(size: iconSize))
            .symbolRenderingMode(.monochrome)
            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
        }
      }
      .frame(height: iconSize + 4)
      .foregroundStyle(.primary)
      Text(title)
        .font(.caption.weight(isOn ? .semibold : .regular))
        .foregroundStyle(isOn ? .primary : .secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }
    .frame(maxWidth: .infinity, minHeight: 44)
    .padding(.top, 8)
    .padding(.bottom, 6)
    .opacity(dimmed ? 0.35 : 1)
    .contentShape(.rect)
  }
}

/// The model picker's level bars: one rising bar per reasoning level, filled
/// up to the chosen one.
struct ModelLevelBars: View {
  var variants: [String]
  var level: String
  @ScaledMetric(relativeTo: .callout) private var height: CGFloat = 13

  /// Bars filled for `level`: its place among `variants`, counting from one.
  static func filled(variants: [String], level: String) -> Int {
    variants.firstIndex(of: level).map { $0 + 1 } ?? 0
  }

  /// Each bar's height as a share of the tallest: from 5/13 up to the full height.
  static func heights(count: Int) -> [Double] {
    (0..<count).map { i in (5 + 8 * Double(i) / Double(max(1, count - 1))) / 13 }
  }

  var body: some View {
    let unit = height / 13
    let filled = Self.filled(variants: variants, level: level)
    HStack(alignment: .bottom, spacing: 2 * unit) {
      ForEach(Array(Self.heights(count: variants.count).enumerated()), id: \.offset) { index, share in
        RoundedRectangle(cornerRadius: 1.2 * unit)
          .opacity(index < filled ? 1 : 0.28)
          .frame(width: 3 * unit, height: height * share)
      }
    }
    .frame(height: height, alignment: .bottom)
    .accessibilityHidden(true)
  }
}

/// How the sheet writes what it shows.
enum SessionSheetFormat {
  /// A home directory reads as `~`: `/Users/kit/code/app` is `~/code/app`.
  static func displayPath(_ directory: String) -> String {
    let parts = directory.split(separator: "/", omittingEmptySubsequences: false)
    let homeDepth: Int? = switch (parts.count > 1 ? parts[1] : "") {
    case "Users", "home": parts.count > 2 && !parts[2].isEmpty ? 3 : nil
    case "root": 2
    default: nil
    }
    guard let homeDepth else { return directory }
    let rest = parts.dropFirst(homeDepth).joined(separator: "/")
    return rest.isEmpty ? "~" : "~/" + rest
  }
}

/// Sheets are Liquid Glass at partial height; a grouped list's opaque
/// backdrop would hide it unless transparency is reduced.
struct SheetGlassBackground: ViewModifier {
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  func body(content: Content) -> some View {
    if !reduceTransparency {
      content.scrollContentBackground(.hidden)
    } else {
      content
    }
  }
}

/// Presents the system share sheet for a file from within a sheet or a
/// full-screen viewer.
struct ActivitySharePresenter: UIViewControllerRepresentable {
  let file: URL?
  let onDismiss: () -> Void

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

  func updateUIViewController(_ controller: UIViewController, context: Context) {
    context.coordinator.onDismiss = onDismiss
    guard let file, context.coordinator.presented != file else { return }
    context.coordinator.presented = file
    let activity = UIActivityViewController(activityItems: [file], applicationActivities: nil)
    activity.popoverPresentationController?.sourceView = controller.view
    activity.completionWithItemsHandler = { [coordinator = context.coordinator] _, _, _, _ in
      coordinator.presented = nil
      coordinator.onDismiss()
    }
    DispatchQueue.main.async { controller.present(activity, animated: true) }
  }

  final class Coordinator {
    var presented: URL?
    var onDismiss: () -> Void = {}
  }
}

/// Rename, failure, delete confirmation, and export sharing for the Session
/// sheet's actions, wherever they were started: the sheet or the header menu.
struct SessionActionPresentations: ViewModifier {
  @Bindable var sheet: StoreOf<SessionSheetFeature>
  let title: String?

  func body(content: Content) -> some View {
    content
      .alert("Rename Session", isPresented: $sheet.isRenaming) {
        TextField("Title", text: $sheet.renameDraft)
          .submitLabel(.done)
        Button("Cancel", role: .cancel) {}
        Button("Auto Rename") { sheet.send(.autoRenameTapped) }
        Button("Rename") { sheet.send(.renameSubmitted) }
      }
      .alert(
        sheet.failure?.title ?? "",
        isPresented: Binding(get: { sheet.failure != nil }, set: { if !$0 { sheet.send(.failureDismissed) } }),
        presenting: sheet.failure
      ) { _ in
        Button("OK") { sheet.send(.failureDismissed) }
      } message: { failure in
        Text(failure.message)
      }
      .confirmationDialog(
        "Delete “\(title ?? "Session")”?",
        isPresented: $sheet.confirmsDeletion,
        titleVisibility: .visible
      ) {
        Button("Delete", role: .destructive) { sheet.send(.deleteConfirmed) }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("This removes the session from the server for all clients.")
      }
      .background {
        ActivitySharePresenter(file: sheet.exportedFile?.url) { sheet.send(.exportDismissed) }
      }
  }
}
