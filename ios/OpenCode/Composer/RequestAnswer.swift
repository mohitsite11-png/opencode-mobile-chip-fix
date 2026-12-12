import ComposableArchitecture
import Foundation

@Reducer
struct RequestDockFeature {
  @ObservableState
  struct State: Equatable {
    enum LoadAttempt: Equatable { case initial, reconnect, manual }

    /// How a request's last reply ended, when its dock has to say so.
    enum RequestFailure: Equatable {
      /// The reply didn't reach the server: Send reads Retry, and the line
      /// reads “Couldn’t send …”.
      case reply
      /// Dismissing it didn't reach the server: its line says so, Send stays Send.
      case dismissal
      /// The server had already settled it, or no longer has it: nothing to
      /// retry or send, and × clears it here.
      case settled
      /// Settled, found by a dismissal: its line still says the dismissal failed.
      case settledDismissal

      var isSettled: Bool { self == .settled || self == .settledDismissal }
    }

    var permissionRequests: [OpenCodePermissionRequest] = []
    var formRequests: [OpenCodeFormRequest] = []
    var formAnswers: [String: [String: OpenCodeFormValue]] = [:]
    var respondingRequestIDs: Set<String> = []
    var questionPageIndices: [String: Int] = [:]
    /// Docked questions dragged down to their bar; tapping or dragging the
    /// bar up brings them back.
    var collapsedRequestIDs: Set<String> = []
    var requestLoadError: String?
    var requestLoadAttempt: LoadAttempt?
    var requestFailureAwaitingReconnect = false
    var requestsConnectionIsAvailable = true
    /// A snapshot since the screen opened or reconnected is the baseline:
    /// requests new after it arrived live (an event's reread, a later poll).
    var requestArrivalsAreLive = false
    var requestErrors: [String: String] = [:]
    /// While a pending request docks, the composer is its answer, and what
    /// was typed for the session waits here (`RequestAnswer.swift`).
    var parkedComposer: SessionFeature.State.DraftState?
    /// The bar's text for each question page or request it has answered
    /// ("form/field", or the request), so paging and switching keep it.
    var answerDrafts: [String: String] = [:]
    /// Whose words the bar holds now (an `answerTarget`).
    var answerShownTarget: String?
    /// The bar's text as last loaded or applied: an edit that only adds or
    /// removes Return's newline isn't a new answer.
    var answerBarBaseline = ""
    /// The pending request the dock shows; nil shows the first.
    var selectedRequestID: String?
    /// How each request's last reply ended, when its dock has to say so.
    var requestFailures: [String: RequestFailure] = [:]
    // A successful reply must not become actionable again through an older poll.
    var completedRequestIDs: Set<String> = []

    var isAnswering: Bool { parkedComposer != nil }

    /// The docked request's last reply didn't reach the server: Send reads Retry.
    var dockReplyFailed: Bool { dockRequestID.flatMap { requestFailures[$0] } == .reply }

    /// What the request's error line leads with when its last reply or
    /// dismissal failed; nil when its error is something else.
    func replyFailureTitle(_ id: String, isForm: Bool) -> String? {
      switch requestFailures[id] {
      case .dismissal, .settledDismissal: return "Couldn’t dismiss request"
      case .reply, .settled: return isForm ? "Couldn’t send answer" : "Couldn’t send reply"
      case nil: return nil
      }
    }

    /// The reply or dismissal is going again (or the answer changed):
    /// last time's failure no longer stands.
    mutating func clearReplyFailure(_ id: String) {
      requestErrors[id] = nil
      requestFailures[id] = nil
    }

    var hasPendingRequests: Bool {
      !permissionRequests.isEmpty || !formRequests.isEmpty
    }

    var reviewRequestIDs: [String] { formRequests.map(\.id) + permissionRequests.map(\.id) }

    var waitingSessionIDs: Set<String> {
      Set(formRequests.map(\.sessionID).filter { $0 != "global" } + permissionRequests.map(\.sessionID))
    }

    var dockRequestID: String? {
      if let selectedRequestID, reviewRequestIDs.contains(selectedRequestID) { return selectedRequestID }
      return reviewRequestIDs.first
    }

    func isOnlyReturn(_ text: String) -> Bool {
      guard isAnswering else { return false }
      return text == answerBarBaseline + "\n"
    }

    var dockedFormPage: (form: OpenCodeFormRequest, field: OpenCodeFormField?, page: Int, count: Int)? {
      guard let id = dockRequestID, let form = formRequests.first(where: { $0.id == id }) else { return nil }
      let fields = form.activeFields(answers: formAnswers[form.id] ?? [:])
      let count = form.isQuestion ? fields.count : min(fields.count, 1)
      let page = min(questionPageIndices[form.id] ?? 0, max(count - 1, 0))
      return (form, fields[safe: page], page, count)
    }

    var answerTarget: String? {
      guard let id = dockRequestID else { return nil }
      if let (form, field, _, _) = dockedFormPage, form.fitsDock, let field { return "\(form.id)/\(field.key)" }
      return id
    }

    func requestBar(draft: String) -> RequestBar? {
      guard isAnswering, let id = dockRequestID else { return nil }
      if permissionRequests.contains(where: { $0.id == id }) { return .decline(.deny) }
      guard let (form, field, page, count) = dockedFormPage else { return nil }
      guard form.fitsDock, let field else { return .decline(.dismiss) }
      let value = formAnswers[form.id]?[field.key]
      let isLast = page >= count - 1
      let ready = RequestDockAnswer.hasAnswer(value)
      let options = RequestDockAnswer.options(for: field)
      guard options.isEmpty || field.custom == true else { return .choose(isLast: isLast, ready: ready) }
      return .answer(
        multiple: field.type == .multiselect, isLast: isLast, ready: ready,
        isCustom: RequestDockAnswer.isCustom(draft, in: value)
      )
    }

    func answerText(for target: String?) -> String {
      guard let target else { return "" }
      if let text = answerDrafts[target] { return text }
      guard let (form, field, _, _) = dockedFormPage, let field, "\(form.id)/\(field.key)" == target else { return "" }
      let value = formAnswers[form.id]?[field.key]
      if case let .number(number) = value { return number.formatted() }
      return RequestDockAnswer.customText(value, options: RequestDockAnswer.options(for: field))
    }

    mutating func applyBarEdit(draft: String) {
      guard isAnswering, case .answer = requestBar(draft: draft), let page = dockedFormPage, let field = page.field,
            !respondingRequestIDs.contains(page.form.id) else { return }
      let form = page.form
      answerBarBaseline = draft
      setCustomAnswer(draft, field: field, formID: form.id)
    }

    @discardableResult
    mutating func toggleCustomAnswer(draft: String) -> Bool {
      let before = dockedFormPage.map { formAnswers[$0.form.id] }
      guard case let .answer(_, _, _, isCustom) = requestBar(draft: draft), let page = dockedFormPage, let field = page.field,
            !respondingRequestIDs.contains(page.form.id) else { return false }
      let form = page.form
      if !isCustom {
        setCustomAnswer(draft, field: field, formID: form.id)
      } else {
        let value: OpenCodeFormValue? = field.type == .multiselect
          ? .strings(RequestDockAnswer.knownValues(formAnswers[form.id]?[field.key], for: field))
          : nil
        setFormAnswer(formID: form.id, key: field.key, value: value)
      }
      return dockedFormPage.map({ formAnswers[$0.form.id] }) != before
    }

    mutating func setFormAnswer(formID: String, key: String, value: OpenCodeFormValue?) {
      guard formAnswers[formID] != nil else { return }
      formAnswers[formID]?[key] = value
      // A settled request's error stays: no answer can take now.
      if requestFailures[formID]?.isSettled != true { clearReplyFailure(formID) }
    }

    private mutating func setCustomAnswer(_ text: String, field: OpenCodeFormField, formID: String) {
      let value: OpenCodeFormValue? = switch field.type {
      case .multiselect:
        .strings(RequestDockAnswer.knownValues(formAnswers[formID]?[field.key], for: field)
          + (text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [text]))
      case .number, .integer:
        .typedNumber(text)
      default:
        .string(text)
      }
      setFormAnswer(formID: formID, key: field.key, value: value)
    }

    mutating func changeQuestionPage(requestID: String, index: Int) {
      guard !respondingRequestIDs.contains(requestID) else { return }
      let count = formRequests.first(where: { $0.id == requestID })?.activeFields(answers: formAnswers[requestID] ?? [:]).count ?? 0
      guard (0..<count).contains(index) else { return }
      questionPageIndices[requestID] = index
    }

    /// Whether `prune` would leave everything as it is. Read first, since
    /// pruning writes the dock, and a write tells every reader it changed.
    func pruneChangesNothing(
      removing shouldRemove: (any PendingRequest) -> Bool,
      keepingSelection: Set<String>
    ) -> Bool {
      guard !permissionRequests.contains(where: { shouldRemove($0) }),
            !formRequests.contains(where: { shouldRemove($0) }) else { return false }
      let live = Set(reviewRequestIDs)
      return formAnswers.keys.allSatisfy(live.contains)
        && questionPageIndices.keys.allSatisfy(live.contains)
        && requestErrors.keys.allSatisfy(live.contains)
        && collapsedRequestIDs.isSubset(of: live)
        && requestFailures.keys.allSatisfy(live.contains)
        && selectedRequestID.map { live.contains($0) || keepingSelection.contains($0) } ?? true
    }

    /// Removes requests matching `shouldRemove` and drops state for requests no
    /// longer in the review list. Returns true when a selected request was
    /// cleared so the caller can close the requests sheet if open.
    @discardableResult
    mutating func prune(
      removing shouldRemove: (any PendingRequest) -> Bool = { _ in false },
      keepingSelection: Set<String> = []
    ) -> Bool {
      let hadSelection = selectedRequestID != nil
      permissionRequests.removeAll { shouldRemove($0) }
      formRequests.removeAll { shouldRemove($0) }
      let live = Set(reviewRequestIDs)
      SessionFeature.prune(&formAnswers, to: live)
      SessionFeature.prune(&questionPageIndices, to: live)
      SessionFeature.prune(&requestErrors, to: live)
      if !collapsedRequestIDs.isSubset(of: live) { collapsedRequestIDs.formIntersection(live) }
      if !Set(requestFailures.keys).isSubset(of: live) {
        requestFailures = requestFailures.filter { live.contains($0.key) }
      }
      if let selected = selectedRequestID, !live.contains(selected), !keepingSelection.contains(selected) {
        selectedRequestID = nil
      }
      return hadSelection && selectedRequestID == nil
    }
  }

  enum Action: Equatable {
    case permissionReplyTapped(String, OpenCodePermissionReply, message: String? = nil)
    case responseFinished(sessionID: String, requestID: String, OpenCodeClientError?, dismissal: Bool = false)
    case reviewRequestSelected(String)
    /// Opens the form in the review sheet instead of the dock.
    case sheetTapped(String)
    case refreshTapped
    case autoRetry
    case questionPageChanged(requestID: String, index: Int)
    /// The docked question was dragged down to its bar, or brought back.
    case collapseChanged(requestID: String, collapsed: Bool)
    case formValueChanged(formID: String, key: String, value: OpenCodeFormValue?)
    case formSubmitTapped(String)
    /// Dismisses a pending form with `DELETE /api/form/{id}` so the agent's
    /// question tool receives a dismissal instead of hanging.
    case formCancelTapped(String, message: String? = nil)
    /// Dismisses whichever request is in the dock: cancels a form/question or
    /// rejects a permission, carrying the bar's words as the reason.
    case dismissTapped
    /// Your own answer's mark in the bar: picks or sets aside the bar's text.
    case customMarkTapped
    /// Dictation into the answer bar finished and is ready to send for the
    /// request it was recorded for.
    case barSent(requestID: String)
  }

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case let .reviewRequestSelected(id):
        guard state.reviewRequestIDs.contains(id), state.respondingRequestIDs.isEmpty else { return .none }
        state.selectedRequestID = id
        return .none

      case let .questionPageChanged(requestID, index):
        state.changeQuestionPage(requestID: requestID, index: index)
        return .none

      case let .collapseChanged(requestID, collapsed):
        guard state.formRequests.contains(where: { $0.id == requestID }),
              state.collapsedRequestIDs.contains(requestID) != collapsed else { return .none }
        if collapsed { state.collapsedRequestIDs.insert(requestID) } else { state.collapsedRequestIDs.remove(requestID) }
        return .none

      case let .formValueChanged(formID, key, value):
        guard !state.respondingRequestIDs.contains(formID) else { return .none }
        state.setFormAnswer(formID: formID, key: key, value: value)
        return .none

      case .permissionReplyTapped,
           .responseFinished,
           .sheetTapped,
           .refreshTapped,
           .autoRetry,
           .formSubmitTapped,
           .formCancelTapped,
           .dismissTapped,
           .customMarkTapped,
           .barSent:
        return .none
      }
    }
  }
}

/// What the composer's bar does while a pending request docks above it
/// (D-31 B): its text is your own answer, or the reason a decline carries.
enum RequestBar: Equatable {
  /// The bar's text answers the page: typing or dictating there picks it.
  case answer(multiple: Bool, isLast: Bool, ready: Bool, isCustom: Bool)
  /// Only the choices answer; the bar's text goes with × as a reason.
  case choose(isLast: Bool, ready: Bool)
  /// Deny (a permission) or Dismiss (a form for the sheet), carrying the
  /// bar's text as what to do instead.
  case decline(Verb)

  enum Verb: String, Equatable {
    case deny = "Deny"
    case dismiss = "Dismiss"
  }

  var placeholder: String {
    switch self {
    case let .answer(multiple, _, _, _): multiple ? "Add your own" : "Answer in your own words"
    case .choose, .decline: "Tell it what to do instead"
    }
  }

  /// The field's accessibility label.
  var fieldLabel: String {
    if case .answer = self { "Your answer" } else { "Reason" }
  }

  var isReady: Bool {
    switch self {
    case let .answer(_, _, ready, _), let .choose(_, ready): ready
    case .decline: true
    }
  }

  var isLast: Bool {
    switch self {
    case let .answer(_, isLast, _, _), let .choose(isLast, _): isLast
    case .decline: true
    }
  }
}

extension SessionFeature.State {
  /// The composer is a pending request's answer.
  var isAnsweringRequest: Bool { requestDock.isAnswering }

  /// A long paste becomes a Pasted Text card, and a pasted image an
  /// attachment, only in a message: an answer or a reason takes text.
  var takesPasteAttachments: Bool { !isAnsweringRequest }

  /// A pending request takes the composer once any dictation into the
  /// message has finished. A floating call leaves the composer, so the
  /// request docks there: “Needs your input” always has the request.
  var wantsRequestDock: Bool {
    guard hasPendingRequests, !dictationSendPending else { return false }
    // A message still recording, or finalizing to send, goes as a message.
    return isAnsweringRequest || (!hasLiveDictation && dictationHold == nil && sendingDictation == nil)
  }

  /// The draft differs from the bar's last answer only by Return's newline.
  func isOnlyReturn(_ text: String) -> Bool {
    returnKeySends && nonSendNewlineDraft != text && requestDock.isOnlyReturn(text)
  }

  /// The docked form's current page: the form, its active fields, and the page.
  var dockedFormPage: (form: OpenCodeFormRequest, field: OpenCodeFormField?, page: Int, count: Int)? {
    requestDock.dockedFormPage
  }

  /// Where the bar's text belongs: the docked page's field, or the request.
  var answerTarget: String? {
    requestDock.answerTarget
  }

  var requestBar: RequestBar? {
    // The draft only matters to an answer: reading it otherwise would have
    // the composer observe every keystroke.
    guard requestDock.isAnswering else { return nil }
    return requestDock.requestBar(draft: draft)
  }

  /// The bar's text for `target`: what it held there, or the field's own
  /// typed answer.
  func answerText(for target: String?) -> String {
    requestDock.answerText(for: target)
  }

  /// The person typed or dictated in the bar: on an answer page, the
  /// words become the answer (beside the choices picked, for several).
  mutating func applyBarEdit() {
    // Not for every keystroke: an in-place mutation of `requestDock` notifies
    // its observers even if it changes nothing.
    if requestDock.isAnswering { requestDock.applyBarEdit(draft: draft) }
    clearEditedUndoDraft()
  }

  mutating func clearEditedUndoDraft() {
    let current = parkedComposer?.text ?? draft
    if let restored = undoSnapshot?.restoredDraft, current != restored {
      undoSnapshot = nil
    }
  }

  /// Your own answer's mark: it takes the bar's words as the answer, or
  /// sets them aside for the choices.
  @discardableResult
  mutating func toggleCustomAnswer() -> Bool {
    requestDock.toggleCustomAnswer(draft: draft)
  }

  /// The session's own composer, parked while a request takes its place.
  var sessionComposer: DraftState {
    parkedComposer ?? composerWithoutDictation
  }

  mutating func setSessionComposer(_ composer: DraftState) {
    if parkedComposer != nil { parkedComposer = composer } else { draftState = composer }
  }

  /// The composer becomes the answer: what was typed waits, and the bar
  /// shows what was written for the docked page.
  mutating func beginAnswering() {
    guard parkedComposer == nil else { return }
    autocomplete.closePopover()
    parkedComposer = draftState
    draftState = .init()
    loadAnswerTarget()
  }

  /// The docked page or request changed: the bar keeps what it held for
  /// the last one and shows what it holds for this one.
  mutating func moveAnswer() {
    if let shown = answerShownTarget { answerDrafts[shown] = draft }
    loadAnswerTarget()
  }

  private mutating func loadAnswerTarget() {
    answerShownTarget = answerTarget
    draft = answerText(for: answerTarget)
    answerBarBaseline = draft
  }

  /// The composer is the session's again, as it was before the request.
  /// Anything attached meanwhile stays.
  mutating func endAnswering() {
    guard var parked = parkedComposer else { return }
    parked.attachments.append(contentsOf: pendingAttachments)
    parked.files.append(contentsOf: pendingFiles)
    if parked.location == nil { parked.location = pendingLocation }
    parkedComposer = nil
    answerDrafts = [:]
    answerShownTarget = nil
    answerBarBaseline = ""
    draftState = parked
  }

  struct AnswerContext: Equatable {
    var wants: Bool
    var target: String?
  }

  var answerContext: AnswerContext { .init(wants: wantsRequestDock, target: answerTarget) }
}

extension RequestDockAnswer {
  /// Whether the bar's words are the answer, rather than set aside for a choice.
  static func isCustom(_ text: String, in value: OpenCodeFormValue?) -> Bool {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
    switch value {
    case let .string(answer): return answer == text
    case let .strings(values): return values.contains(text)
    case .number: return true
    default: return false
    }
  }
}
