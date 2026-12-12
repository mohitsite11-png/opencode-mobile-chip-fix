import ComposableArchitecture
import SwiftUI

/// A pending request's panel, grown up out of the composer on its glass
/// (D-31 B). The composer's own row below it is your answer: typing or
/// dictating there answers, and its Send sends (`RequestBar`). The panel
/// holds the header (with × for questions), the question, which scrolls on
/// its own, and the choices, which stay in reach; or a permission's action,
/// a one- or two-line summary that expands to the whole command or diff, and
/// Allow Once beside Always Allow (R-177, `RequestTunables`). Deny sits
/// in the bar beside “Tell it what to do instead”, so a reason costs no step.
struct RequestDockView: View {
  @Bindable var store: StoreOf<SessionFeature>
  /// The bar has the keyboard: the question and choices take less height.
  var isKeyboardUp: Bool
  /// The fold's drag, shared with the session's glass (`RequestPanelGesture`).
  var gesture: RequestPanelGesture? = nil
  /// The session's height limit for the panel (`RequestPanelCap`).
  var cap: CGFloat? = nil
  @State private var ownGesture = RequestPanelGesture()
  /// How far the docked question is folded to its bar: 0 open, 1 folded.
  @State private var collapse: CGFloat = 0
  /// The request and fold `collapse` was last set for; until it's the
  /// docked one's, the panel draws the reducer's fold (`fold`).
  @State private var collapseFor: CollapseTarget?
  @State private var drag: CollapseDrag?
  /// The action last sent, so only its button shows progress.
  @State private var sentAction: DockAction?
  /// The permission whose full command or diff is shown (R-177: folded by
  /// default to a one- or two-line summary).
  @State private var expandedPermissionID: String?
  /// The permission whose Always Allow scope is showing, to confirm.
  @State private var scopeShownForID: String?
  /// VoiceOver lands on a request when it arrives.
  @AccessibilityFocusState private var arrivalFocused: Bool
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @Dependency(\.haptics) private var haptics
  @Environment(\.colorScheme) private var colorScheme
  // Scaled down with small text, never up: at accessibility sizes the
  // dock grew past the header and pushed Allow and Deny off the screen
  // (OC-471). Larger text scrolls inside the caps instead.
  @ScaledMetric(relativeTo: .body) private var scaledQuestionCap: CGFloat = 220
  @ScaledMetric(relativeTo: .body) private var scaledRowsCap: CGFloat = 300
  @ScaledMetric(relativeTo: .body) private var scaledCommandCap: CGFloat = 300
  private var questionCap: CGFloat { min(scaledQuestionCap, 220) }
  private var rowsCap: CGFloat { min(scaledRowsCap, 300) }
  private var commandCap: CGFloat { min(scaledCommandCap, 300) }

  enum DockAction: Hashable { case once, always }

  struct CollapseDrag {
    var start: CGFloat
    var startedCollapsed: Bool
    var isPast = false
  }

  private var panelGesture: RequestPanelGesture { gesture ?? ownGesture }

  /// What a squeezed part still shows, at least (`requestPanelPart`): two
  /// lines of a question, about one choice, or three lines of a command.
  static let questionFloor: CGFloat = 44
  static let scrollFloor: CGFloat = 64

  /// One edge for the caption, the question, the marks, and the bands.
  static let edge: CGFloat = 20
  /// The composer's glass, which the panel shares.
  static let cornerRadius: CGFloat = 28
  /// × is a circle centred on the glass's top-trailing corner arc, so its
  /// edge runs concentric with the glass's corner: inset by the corner's
  /// radius less its own.
  static let closeSize: CGFloat = 34
  /// The header's row is centred on that arc too.
  static let headerTop = cornerRadius - 22
  /// How far a request's content rises out of the bar as it arrives.
  static let rise: CGFloat = 28

  /// What a change inside the panel moves on: pages, picks, errors.
  private var motion: Animation { Motion.layout.animation(reduceMotion: reducedMotion) }

  /// What the panel shows: the docked request, its answers and page.
  struct Shown: Equatable {
    var id: String
    var permission: OpenCodePermissionRequest?
    var form: OpenCodeFormRequest?
    var answers: [String: OpenCodeFormValue] = [:]
    var page = 0
    var call: OpenCodeToolCall?
  }

  /// The last request shown, kept on screen once it leaves while it fades
  /// and the glass folds over it: removed at once, it would be pinned to
  /// the folding glass's top edge instead of staying where it was.
  @State private var lastShown: Shown?
  /// The request whose content has sharpened in.
  @State private var arrivedID: String?

  /// Arrived and not yet leaving (`leave`).
  private func isShowing(_ shown: Shown) -> Bool {
    arrivedID == shown.id
  }

  private var live: Shown? {
    guard store.isAnsweringRequest, let id = store.dockRequestID else { return nil }
    if let permission = store.permissionRequests.first(where: { $0.id == id }) {
      return Shown(id: id, permission: permission, call: toolCall(for: permission))
    }
    if let form = store.formRequests.first(where: { $0.id == id }) {
      return Shown(id: id, form: form, answers: store.formAnswers[id] ?? [:], page: store.questionPageIndices[id] ?? 0)
    }
    return nil
  }

  var body: some View {
    let live = live
    ZStack {
      if let shown = live ?? lastShown {
        let showing = isShowing(shown)
        content(shown)
          .id(shown.id)
          .padding(.horizontal, Self.edge)
          .frame(maxWidth: .infinity, alignment: .leading)
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier(live == nil ? "request-dock-leaving" : "request-dock")
          // Escape dismisses at once, as × does (Deny, for a permission).
          .accessibilityAction(.escape) { store.send(.requestDismissTapped, animation: motion) }
          // Arriving it sharpens in as the glass grows; leaving it blurs away
          // in place just ahead of the glass folding over it (one motion).
          // Reduce Motion only fades.
          .opacity(showing ? 1 : 0)
          .blur(radius: reducedMotion || showing ? 0 : 8)
          // Rises out of the bar as the glass grows; sinks back into it leaving.
          .offset(y: reducedMotion || showing ? 0 : live == nil ? Self.rise / 2 : Self.rise)
          // Arriving it grows in on `panelOpen`; leaving brings its own
          // transaction on `microOut` (`leave`).
          .transaction(value: showing) { transaction in
            if showing { transaction.animation = Motion.panelOpen.animation(reduceMotion: reducedMotion) }
          }
          .allowsHitTesting(live != nil)
          .accessibilityHidden(live == nil)
          .transition(.identity)
      }
    }
    .onChange(of: store.session?.id) { old, new in
      if old == nil, new != nil, new == store.draftBecameSessionID { return }
      lastShown = live
      arrivedID = live?.id
    }
    .onChange(of: live, initial: true) { _, new in
      if let new { lastShown = new }
    }
    .task(id: live?.id) {
      // Mounted clear of blur only after its first frame, so it sharpens in.
      if let id = live?.id { arrivedID = id }
    }
    .onChange(of: live == nil) { _, gone in
      if gone { leave() }
    }
    .onChange(of: store.dockRequestID, initial: true) { _, id in
      sentAction = nil
      expandedPermissionID = nil
      scopeShownForID = nil
      // Only the live screen, never an inert Catch Up preview.
      guard id != nil, store.isVisible, UIAccessibility.isVoiceOverRunning else { return }
      Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(400))
        arrivalFocused = true
      }
    }
    .onChange(of: store.respondingRequestIDs.isEmpty) { _, idle in
      if idle, let id = store.dockRequestID, store.requestDock.requestFailures[id] == .reply { sentAction = nil }
    }
    .onChange(of: live?.id) {
      // Another request docked, or none: a drag or settle under way was
      // the last one's.
      drag = nil
      panelGesture.reset()
    }
    .onDisappear {
      drag = nil
      panelGesture.reset()
    }
    .onChange(of: collapseTarget, initial: true) { _, target in
      // `fold` already draws it; this only files it, so a drag starts there.
      guard target.id != nil, drag == nil else { return }
      let value: CGFloat = target.collapsed ? 1 : 0
      // A settle filed it already and is springing there.
      guard collapse != value || collapseFor != target else { return }
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) {
        collapse = value
        collapseFor = target
      }
    }
  }

  /// The fold as drawn: the view's own while a finger or a settle moves it,
  /// else the docked request's fold as the reducer holds it, from the very
  /// pass it changes: a mounting panel, another request, or a session coming
  /// back never lays out a pass open over a folded question (or folded over
  /// an open one). That pass's height reached the glass after the fold's and
  /// left it at the open panel's height (#359). A leaving request keeps its
  /// own while it fades.
  private var fold: CGFloat {
    let target = collapseTarget
    guard drag == nil, target.id != nil, collapseFor != target else { return collapse }
    return target.collapsed ? 1 : 0
  }

  /// The request left: it blurs and sinks away where it was, ahead of the
  /// glass folding over it, and is dropped once that fade is removed, unless
  /// another request docked meanwhile (cleared, so the same request docking
  /// again rises again).
  private func leave() {
    guard let leaving = lastShown else { return }
    withAnimation(Motion.microOut.animation(reduceMotion: reducedMotion), completionCriteria: .removed) {
      arrivedID = nil
    } completion: {
      if live == nil, lastShown?.id == leaving.id { lastShown = nil }
    }
  }

  private struct CollapseTarget: Equatable {
    var id: String?
    var collapsed: Bool
  }

  private var collapseTarget: CollapseTarget {
    let id = store.dockRequestID
    return CollapseTarget(id: id, collapsed: id.map(store.requestDock.collapsedRequestIDs.contains) ?? false)
  }

  @ViewBuilder
  private func content(_ shown: Shown) -> some View {
    if let permission = shown.permission {
      permissionPanel(permission, call: shown.call)
    } else if let form = shown.form {
      if form.fitsDock {
        formPanel(form, answers: shown.answers, storedPage: shown.page)
      } else {
        sheetPanel(form)
      }
    }
  }

  // MARK: Header

  private func header(
    _ caption: Text,
    spoken: String,
    closes: Bool,
    progress: (page: Int, count: Int)? = nil,
    onBack: (() -> Void)? = nil
  ) -> some View {
    // Top-aligned, each item centred in its own 44 pt, so × stays on the
    // corner arc however tall larger text makes the row.
    HStack(alignment: .top, spacing: 6) {
      if let onBack {
        Button(action: onBack) {
          Image(systemName: "chevron.left")
            .font(.body.weight(.medium))
            .foregroundStyle(.primary)
            .frame(width: 44, height: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.leading, -14)
        .padding(.trailing, -8)
        .accessibilityLabel("Back")
        .accessibilityIdentifier("request-back")
      }
      caption
        .font(.footnote.weight(.medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .accessibilityLabel("Needs your input, \(spoken)")
        .accessibilityAddTraits(.isHeader)
        .accessibilityFocused($arrivalFocused)
      if let progress, progress.count > 1 {
        RollingNumber(
          text: "\(progress.page + 1) of \(progress.count)",
          font: .textStyle(.footnote, monospacedDigits: true),
          alignment: .trailing,
          accessibilityLabel: "Question \(progress.page + 1) of \(progress.count)"
        )
        .foregroundStyle(.secondary)
        .frame(minHeight: 44)
      }
      if store.reviewRequestIDs.count > 1 { queueMenu }
      if closes { closeButton }
    }
    .frame(minHeight: 44)
    .padding(.top, Self.headerTop)
  }

  private var closeButton: some View {
    Button { store.send(.requestDismissTapped, animation: motion) } label: {
      Image(systemName: "xmark")
        .font(.footnote.weight(.bold))
        .foregroundStyle(.secondary)
        .frame(width: Self.closeSize, height: Self.closeSize)
        // The panel's container shape is the glass's (`requestPanel`).
        .background(Color(.tertiarySystemFill), in: ConcentricRectangle(corners: .concentric, isUniform: true))
        .frame(width: 44, height: 44)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    // Its centre on the corner arc's: `cornerRadius` in from the edge.
    .padding(.trailing, Self.cornerRadius - 22 - Self.edge)
    .accessibilityLabel("Dismiss")
    .accessibilityHint("Tells the agent what’s in your answer instead")
    .accessibilityIdentifier("request-dismiss")
    .disabled(!store.respondingRequestIDs.isEmpty)
  }

  /// A subagent's request names it, as the drawer does; a global or MCP form
  /// names its server when present instead of falling back to "Subagent".
  private func captionText(_ caption: String, sessionID: String, mcpServer: String? = nil) -> String {
    RequestDockAnswer.caption(
      caption,
      sessionID: sessionID,
      mcpServer: mcpServer,
      currentSessionID: store.session?.id,
      familySessions: store.familySessions
    )
  }

  private var queueMenu: some View {
    Menu {
      ForEach(store.formRequests) { form in
        Button(form.isQuestion ? (form.fields.first?.title?.nonEmpty ?? "Question") : form.title) {
          store.send(.reviewRequestSelected(form.id), animation: motion)
        }
      }
      ForEach(store.permissionRequests) { permission in
        Button(OpenCodeToolCall.displayName(for: permission.action)) {
          store.send(.reviewRequestSelected(permission.id), animation: motion)
        }
      }
    } label: {
      Label("\(store.reviewRequestIDs.count)", systemImage: "tray.full")
        .font(.footnote.monospacedDigit())
        .foregroundStyle(.secondary)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(.rect)
    }
    .tint(.secondary)
    .accessibilityLabel("Pending requests")
    .accessibilityValue("\(store.reviewRequestIDs.count)")
    .accessibilityIdentifier("request-queue")
    .disabled(!store.respondingRequestIDs.isEmpty)
  }

  // MARK: Questions and small forms

  private func formPanel(_ form: OpenCodeFormRequest, answers: [String: OpenCodeFormValue], storedPage: Int) -> some View {
    let fields = form.activeFields(answers: answers)
    let pageCount = form.isQuestion ? fields.count : 1
    let page = min(storedPage, max(pageCount - 1, 0))
    let field = fields[safe: page]
    let caption = captionText(
      form.isQuestion ? (field?.title?.nonEmpty ?? "Question") : form.title,
      sessionID: form.sessionID,
      mcpServer: form.mcpServer
    )
    let collapsed = store.requestDock.collapsedRequestIDs.contains(form.id)
    return RequestCollapseLayout(progress: fold, cap: cap, gesture: panelGesture) {
      openFormPanel(form, fields: fields, page: page, pageCount: pageCount, caption: caption, answers: answers)
        .modifier(RequestCollapseFade(progress: fold, isBar: false, gesture: panelGesture))
        .allowsHitTesting(!collapsed)
        .accessibilityHidden(collapsed)
        .accessibilityAction(named: "Collapse") { settleCollapse(form.id, collapsed: true, velocity: 0) }
      collapsedBar(form, caption: caption, answers: answers)
        .modifier(RequestCollapseFade(progress: fold, isBar: true))
        .allowsHitTesting(collapsed)
        .accessibilityHidden(!collapsed)
    }
    .clipShape(RequestCollapseClip(overhang: Self.edge))
    // Mid-spring the side being left may have faded past hit testing: the
    // whole panel still takes the drag that catches it, × and Back's
    // overhang included.
    .contentShape(RequestCollapseClip(overhang: Self.edge))
    .gesture(RequestCollapseGesture(isCollapsed: collapsed, gesture: panelGesture) { phase, translation, velocity in
      collapseDragged(form.id, phase: phase, translation: translation, velocity: velocity)
    })
    .onDisappear {
      // The panel went mid-drag: its drag's end won't come.
      drag = nil
      panelGesture.reset()
    }
  }

  private func openFormPanel(
    _ form: OpenCodeFormRequest,
    fields: [OpenCodeFormField],
    page: Int,
    pageCount: Int,
    caption: String,
    answers: [String: OpenCodeFormValue]
  ) -> some View {
    let field = fields[safe: page]
    return RequestPanelFallback {
      VStack(alignment: .leading, spacing: 0) {
        header(
          Text(caption), spoken: caption, closes: true,
          progress: (page, pageCount),
          onBack: page > 0 ? { changePage(form.id, to: page - 1) } : nil
        )
        // Each page measures afresh and slides in from the side it comes from.
        Group {
          if let field {
            fieldView(field, form: form, answers: answers, autoAdvance: form.isQuestion && page < pageCount - 1 ? page + 1 : nil)
          }
        }
        .id("\(form.id)/\(page)")
        .transition(pageTransition)
        // Short of room, the page gives it up, not the header.
        .layoutPriority(RequestPanelFit.Priority.page)
        errorLine(form.id, isForm: true, inline: field.flatMap { inlineValidation($0, answers: answers) })
      }
      .padding(.bottom, 6)
      .animation(motion, value: store.requestDock.requestFailures[form.id] == .reply)
    } footer: {
      EmptyView()
    }
    .disabled(responding(form.id))
  }

  /// The question folded down: its header, how many are left, and ×. A tap
  /// or a drag up brings it back.
  private func collapsedBar(_ form: OpenCodeFormRequest, caption: String, answers: [String: OpenCodeFormValue]) -> some View {
    let left = RequestCollapse.remaining(form, answers: answers)
    let count = form.isQuestion && left > 0 ? "\(left) \(left == 1 ? "question" : "questions") left" : nil
    return HStack(alignment: .top, spacing: 6) {
      Button {
        settleCollapse(form.id, collapsed: false, velocity: 0)
      } label: {
        HStack(spacing: 6) {
          Text(caption)
            .font(.footnote.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
          if let count {
            Text(count)
              .font(.footnote.monospacedDigit())
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .modifier(RequestCollapseFade(progress: fold, isBar: true, window: 0.7...1))
          }
        }
        .frame(minHeight: 44)
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Needs your input, \(caption)")
      .accessibilityValue(count ?? "")
      .accessibilityHint("Shows the question")
      .accessibilityIdentifier("request-expand")
      closeButton
    }
    .frame(minHeight: 44)
    .padding(.top, Self.headerTop)
    .padding(.bottom, 6)
  }

  /// A finger on the panel: the fold follows it, and let go it settles on
  /// the spring, carrying the finger's speed, folded or open.
  private func collapseDragged(_ formID: String, phase: RequestCollapsePhase, translation: CGFloat, velocity: CGFloat) {
    let gesture = panelGesture
    switch phase {
    case .changed:
      if drag == nil {
        drag = CollapseDrag(start: gesture.presented, startedCollapsed: store.requestDock.collapsedRequestIDs.contains(formID))
        gesture.isTracking = true
      }
      guard var current = drag else { return }
      let progress = RequestCollapse.progress(start: current.start, translation: translation, travel: gesture.travel)
      let past = RequestCollapse.isPast(progress, startedCollapsed: current.startedCollapsed, threshold: RequestCollapseTunables.threshold.value)
      if past != current.isPast {
        current.isPast = past
        drag = current
        haptics.play(.threshold)
      }
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) { collapse = progress }
    case .ended, .cancelled:
      guard let current = drag else { return }
      let collapsed = phase == .ended
        ? RequestCollapse.settlesCollapsed(
          progress: collapse, velocity: velocity, startedCollapsed: current.startedCollapsed,
          threshold: RequestCollapseTunables.threshold.value, flick: RequestCollapseTunables.flick.value
        )
        : current.startedCollapsed
      drag = nil
      settleCollapse(formID, collapsed: collapsed, velocity: phase == .ended ? velocity : 0)
    }
  }

  /// Folds or opens the docked question on the settle spring, which the
  /// session's glass rides too (`RequestPanelGesture.settling`).
  private func settleCollapse(_ formID: String, collapsed: Bool, velocity: CGFloat) {
    let gesture = panelGesture
    let target: CGFloat = collapsed ? 1 : 0
    // Let go, it carries the finger's speed on the release spring.
    let animation = Motion.release.animation(
      initialVelocity: RequestCollapse.settleVelocity(velocity, from: gesture.presented, to: target, travel: gesture.travel),
      reduceMotion: reducedMotion
    )
    gesture.isTracking = false
    if collapse != target { gesture.settling(to: target) }
    withAnimation(animation) {
      collapse = target
      // Filed before the reducer hears, so the spring, not its rest, draws it.
      collapseFor = CollapseTarget(id: formID, collapsed: collapsed)
    }
    store.send(.requestCollapseChanged(requestID: formID, collapsed: collapsed))
    UIAccessibility.post(notification: .layoutChanged, argument: nil)
  }

  /// The new page slides in on the frame the old one slides out; under
  /// Reduce Motion they only cross-fade.
  private var pageTransition: AnyTransition {
    let slide = MotionReduce.offset(24, reduceMotion: reducedMotion)
    return .asymmetric(
      insertion: .opacity.combined(with: .offset(x: slide)),
      removal: .opacity.combined(with: .offset(x: -slide))
    )
  }

  private func changePage(_ formID: String, to page: Int) {
    store.send(.questionPageChanged(requestID: formID, index: page), animation: motion)
    UIAccessibility.post(notification: .screenChanged, argument: nil)
  }

  @ViewBuilder
  private func fieldView(_ field: OpenCodeFormField, form: OpenCodeFormRequest, answers: [String: OpenCodeFormValue], autoAdvance: Int?) -> some View {
    let options = RequestDockAnswer.options(for: field)
    let multiple = field.type == .multiselect
    VStack(alignment: .leading, spacing: 0) {
      // A long question scrolls on its own; the choices stay in reach.
      FadingScroll(
        cap: isKeyboardUp ? questionCap / 2 : questionCap, floor: Self.questionFloor,
        priority: RequestPanelFit.Priority.question, identifier: "request-question"
      ) {
        Text(RequestDockAnswer.prompt(for: field, in: form))
          .font(.body)
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.bottom, options.isEmpty ? 10 : 4)
          .padding(.horizontal, RequestDockView.edge)
          .accessibilityAddTraits(.isHeader)
      }
      if !options.isEmpty {
        FadingScroll(
          cap: isKeyboardUp ? rowsCap / 2 : rowsCap, floor: Self.scrollFloor,
          priority: RequestPanelFit.Priority.choices, identifier: "request-options"
        ) {
          VStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
              if index > 0 { RequestOptionRow.divider }
              RequestOptionRow(
                title: option.label,
                description: option.description,
                selected: RequestDockAnswer.isSelected(option.value, in: answers[field.key]),
                multiple: multiple
              ) {
                pick(option.value, field: field, form: form, autoAdvance: autoAdvance)
              }
              .accessibilityIdentifier("request-option-\(index)")
            }
          }
          .padding(.horizontal, RequestDockView.edge)
        }
        if multiple {
          Text("Choose one or more")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.bottom, 4)
        }
      }
    }
  }

  /// A typed answer's problem, shown under the panel as you type.
  private func inlineValidation(_ field: OpenCodeFormField, answers: [String: OpenCodeFormValue]) -> String? {
    guard RequestDockAnswer.hasAnswer(answers[field.key]) else { return nil }
    return field.validationError(value: answers[field.key])
  }

  private func pick(_ value: String, field: OpenCodeFormField, form: OpenCodeFormRequest, autoAdvance: Int?) {
    let current = store.formAnswers[form.id]?[field.key]
    let next = RequestDockAnswer.pickedValue(value, for: field, current: current)
    if next != current { haptics.play(.selection) }
    store.send(.formValueChanged(formID: form.id, key: field.key, value: next), animation: motion)
    // A single choice on an earlier page moves on, as the desktop's does.
    guard field.type != .multiselect, let autoAdvance else { return }
    Task { @MainActor in
      // motion-allow: sleep-visual-timer -- a beat to see the pick before the page moves on
      try? await Task.sleep(for: .milliseconds(reducedMotion ? 120 : 280))
      // Only if the pick still stands and nothing is being dictated.
      guard store.dockRequestID == form.id, store.questionPageIndices[form.id] ?? 0 == autoAdvance - 1,
            !responding(form.id), !store.hasLiveDictation, store.dictationHold == nil,
            RequestDockAnswer.isSelected(value, in: store.formAnswers[form.id]?[field.key]) else { return }
      changePage(form.id, to: autoAdvance)
    }
  }

  /// A form too large for the panel opens the request sheet.
  private func sheetPanel(_ form: OpenCodeFormRequest) -> some View {
    let caption = captionText("", sessionID: form.sessionID, mcpServer: form.mcpServer)
    return VStack(alignment: .leading, spacing: 0) {
      header(Text(caption.isEmpty ? "Form" : caption), spoken: caption.isEmpty ? form.title : caption, closes: true)
      Text(form.title)
        .font(.body)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
      errorLine(form.id, isForm: true)
      Button("Review") { store.send(.requestSheetTapped(form.id)) }
        .openCodePrimaryButton()
        .tint(Color(.label))
        .foregroundStyle(Color(.systemBackground))
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.vertical, 10)
        .accessibilityIdentifier("request-review")
    }
    .disabled(responding(form.id))
  }

  // MARK: Permissions

  private func permissionPanel(_ permission: OpenCodePermissionRequest, call: OpenCodeToolCall?) -> some View {
    let name = OpenCodeToolCall.displayName(for: permission.action)
    // What it does, in the tool call's own words; an edit names its file.
    let description = call?.input.object?["description"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
      ?? permission.filePreview.map { ($0.file as NSString).lastPathComponent }.flatMap(\.nonEmpty)
    let owner = captionText(name, sessionID: permission.sessionID)
    let caption = description.map { Text("\(owner) · \(Text(verbatim: $0).foregroundStyle(.primary))") } ?? Text(owner)
    let spoken = description.map { "\(owner), \($0)" } ?? owner
    let command = call?.input.object?["command"]?.string?.nonEmpty
    let expanded = expandedPermissionID == permission.id
    return RequestPanelFallback {
      VStack(alignment: .leading, spacing: 0) {
        header(caption, spoken: spoken, closes: false)
        summaryRow(permission, command: command, expanded: expanded)
        if expanded {
          FadingScroll(
            cap: isKeyboardUp ? commandCap * 0.6 : commandCap, floor: Self.scrollFloor,
            priority: RequestPanelFit.Priority.command, identifier: "request-command"
          ) {
            PermissionPreview(permission: permission, command: command, colorScheme: colorScheme)
          }
          .transition(.opacity)
        }
        errorLine(permission.id, isForm: false)
      }
    } footer: {
      // Allow stays in reach: past the floors the rest scrolls above it.
      // Side by side, one size, while the titles fit; stacked at larger sizes.
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 8) { permissionButtons(permission) }
        VStack(spacing: 8) { permissionButtons(permission) }
      }
      .padding(.top, 10)
      .padding(.bottom, 10)
      // Pinned in a room as short as a small phone's with the keyboard up,
      // the actions stop growing at the first accessibility size, as the
      // drawer's controls do, so both always fit on screen.
      .dynamicTypeSize(...DynamicTypeSize.accessibility1)
      .disabled(responding(permission.id))
    }
  }

  /// What's asked, in a line or two (the command, the file, or what it
  /// reaches); tapping it shows the whole command or diff.
  private func summaryRow(
    _ permission: OpenCodePermissionRequest, command: String?, expanded: Bool
  ) -> some View {
    let summary = PermissionSummary(permission: permission, command: command)
    return Button {
      // Opens on `layout`, closes on `collapse`.
      withAnimation(Motion.layout.animation(expanded ? .exit : .enter, reduceMotion: reducedMotion)) {
        expandedPermissionID = expanded ? nil : permission.id
      }
    } label: {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(verbatim: summary.text)
          .font(summary.isCode ? TranscriptMetrics.toolFont : .subheadline)
          .foregroundStyle(.primary)
          .lineLimit(expanded ? 1 : 2)
          .truncationMode(.tail)
          .frame(maxWidth: .infinity, alignment: .leading)
        // It turns over; under Reduce Motion the glyph swaps instead.
        Image(systemName: reducedMotion && expanded ? "chevron.up" : "chevron.down")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
          .rotationEffect(MotionReduce.rotation(.degrees(expanded ? 180 : 0), reduceMotion: reducedMotion))
          .accessibilityHidden(true)
      }
      .padding(.vertical, 6)
      .frame(minHeight: 44)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(summary.text)
    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    .accessibilityHint(expanded ? "Hides the details" : "Shows the full \(summary.isCode ? "command" : "details")")
    .accessibilityIdentifier("request-summary")
  }

  @ViewBuilder
  private func permissionButtons(_ permission: OpenCodePermissionRequest) -> some View {
    Button {
      sentAction = .once
      store.send(.permissionReplyTapped(permission.id, .once), animation: motion)
    } label: {
      buttonLabel("Allow Once", sending: responding(permission.id) && sentAction == .once)
    }
    .requestPermissionButtonShape()
    .openCodeSecondaryButton()
    .accessibilityIdentifier("request-allow-once")
    if let save = permission.save, !save.isEmpty {
      let scope = save.joined(separator: ", ")
      // A tap shows what it covers; the popover's Always Allow gives it.
      Button {
        scopeShownForID = permission.id
      } label: {
        buttonLabel("Always Allow", sending: responding(permission.id) && sentAction == .always)
      }
      .requestPermissionButtonShape()
      .openCodePrimaryButton()
      .accessibilityLabel("Always Allow")
      .accessibilityValue(scope)
      .accessibilityIdentifier("request-always")
      .accessibilityHint("Shows what won’t ask again")
      .popover(isPresented: Binding(
        get: { scopeShownForID == permission.id },
        set: { if !$0 { scopeShownForID = nil } }
      )) {
        PermissionScopeConfirm(save: save) {
          scopeShownForID = nil
          sentAction = .always
          store.send(.permissionReplyTapped(permission.id, .always), animation: motion)
        }
        .presentationCompactAdaptation(.popover)
      }
    }
  }

  private func buttonLabel(_ title: String, sending: Bool) -> some View {
    ZStack {
      Text(title).font(.subheadline.weight(.semibold)).lineLimit(1).opacity(sending ? 0 : 1)
      if sending { ProgressView().accessibilityLabel("Sending") }
    }
    // With the glass's own padding, a 44 pt target.
    .frame(maxWidth: .infinity, minHeight: RequestTunables.labelHeight.value)
  }

  /// The tool call that asks, from this transcript or a subagent's.
  private func toolCall(for permission: OpenCodePermissionRequest) -> OpenCodeToolCall? {
    guard let source = permission.source else { return nil }
    // The asking call is the run's latest, so look from the end.
    func call(in items: [OpenCodeTranscriptItem]) -> OpenCodeToolCall? {
      for case let .tool(_, call) in items.reversed() where call.callID == source.id && call.messageID == source.messageID {
        return call
      }
      return nil
    }
    if let found = call(in: store.items) { return found }
    for items in store.familyTranscriptCache.values {
      if let found = call(in: items) { return found }
    }
    return nil
  }

  // MARK: Shared

  @ViewBuilder
  private func errorLine(_ id: String, isForm: Bool, inline: String? = nil) -> some View {
    if let error = store.requestErrors[id] {
      if let title = store.requestDock.replyFailureTitle(id, isForm: isForm) {
        // Send has become Retry (or × can go again), so a line is all it needs.
        RequestErrorLine(title, detail: error)
          .padding(.vertical, 6)
          .motionSwapTransition()
      } else if error != inline {
        RequestErrorLine(error).padding(.vertical, 6)
      }
    }
    if let inline { RequestErrorLine(inline).padding(.vertical, 6) }
  }

  private func responding(_ id: String) -> Bool {
    store.respondingRequestIDs.contains(id)
  }
}

/// Scrolls what's taller than `cap`, sized to what it holds; its edges fade
/// only where there's more, so nothing slides under a hard edge. In a panel
/// short of room (`RequestPanelCap`) it gives up height, down to `floor`, in
/// `priority` order.
private struct FadingScroll<Content: View>: View {
  var cap: CGFloat
  var floor: CGFloat
  var priority: Double
  var identifier: String
  @ViewBuilder var content: Content
  @State private var height: CGFloat = 0
  @State private var edges = Edges()
  /// Inside the panel's scrolling fallback: shown whole, the panel scrolls.
  @Environment(\.requestPanelScrolls) private var panelScrolls

  struct Edges: Equatable {
    var top = false
    var bottom = false
    /// Its content is taller than it shows (it may be squeezed below `cap`).
    var scrolls = false
  }

  var body: some View {
    ScrollView {
      content
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured in
          // The first measurement isn't a change: a new page mounts at its size.
          var transaction = Transaction()
          transaction.disablesAnimations = height == 0
          withTransaction(transaction) { height = measured }
        }
    }
    .scrollBounceBehavior(.basedOnSize)
    .scrollIndicators(.hidden)
    .onScrollGeometryChange(for: Edges.self) { geometry in
      let offset = geometry.contentOffset.y + geometry.contentInsets.top
      let range = geometry.contentSize.height - geometry.containerSize.height
      return Edges(top: offset > 1, bottom: range - offset > 1, scrolls: range > 1)
    } action: { _, edges in
      // A question that fits never fades, even mid-transition.
      self.edges = height <= cap && !edges.scrolls ? Edges() : edges
    }
    .mask {
      VStack(spacing: 0) {
        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
          .frame(height: edges.top ? 20 : 0)
        Rectangle()
        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
          .frame(height: edges.bottom ? 20 : 0)
      }
    }
    .requestPanelPart(natural: min(height, cap), floor: panelScrolls ? .infinity : floor, priority: priority)
    // Reaches the glass's edges, so bands inside run full width; content
    // pads itself to the panel's edge.
    .padding(.horizontal, -RequestDockView.edge)
    .accessibilityIdentifier(identifier)
  }
}

/// A choice: its mark on the title's baseline, the title 12 pt after it.
