import ComposableArchitecture
import Foundation

// Each setter writes only a change: writing through `requestDock` tells every
// reader of the dock it changed, so an unchanged poll would redraw the screen.
extension SessionFeature.State {
    typealias RequestLoadAttempt = RequestDockFeature.State.LoadAttempt
    var permissionRequests: [OpenCodePermissionRequest] {
      get { requestDock.permissionRequests }
      set { if requestDock.permissionRequests != newValue { requestDock.permissionRequests = newValue } }
    }
    var formRequests: [OpenCodeFormRequest] {
      get { requestDock.formRequests }
      set { if requestDock.formRequests != newValue { requestDock.formRequests = newValue } }
    }
    var formAnswers: [String: [String: OpenCodeFormValue]] {
      get { requestDock.formAnswers }
      set { if requestDock.formAnswers != newValue { requestDock.formAnswers = newValue } }
    }
    var respondingRequestIDs: Set<String> {
      get { requestDock.respondingRequestIDs }
      set { if requestDock.respondingRequestIDs != newValue { requestDock.respondingRequestIDs = newValue } }
    }
    var questionPageIndices: [String: Int] {
      get { requestDock.questionPageIndices }
      set { if requestDock.questionPageIndices != newValue { requestDock.questionPageIndices = newValue } }
    }
    var requestLoadError: String? {
      get { requestDock.requestLoadError }
      set { if requestDock.requestLoadError != newValue { requestDock.requestLoadError = newValue } }
    }
    var requestLoadAttempt: RequestLoadAttempt? {
      get { requestDock.requestLoadAttempt }
      set { if requestDock.requestLoadAttempt != newValue { requestDock.requestLoadAttempt = newValue } }
    }
    var requestArrivalsAreLive: Bool {
      get { requestDock.requestArrivalsAreLive }
      set { if requestDock.requestArrivalsAreLive != newValue { requestDock.requestArrivalsAreLive = newValue } }
    }
    var requestFailureAwaitingReconnect: Bool {
      get { requestDock.requestFailureAwaitingReconnect }
      set { if requestDock.requestFailureAwaitingReconnect != newValue { requestDock.requestFailureAwaitingReconnect = newValue } }
    }
    var requestsConnectionIsAvailable: Bool {
      get { requestDock.requestsConnectionIsAvailable }
      set { if requestDock.requestsConnectionIsAvailable != newValue { requestDock.requestsConnectionIsAvailable = newValue } }
    }
    /// Timers may read the server: Home has heard from it, the app is in
    /// front and nothing covers the screen. Otherwise the event stream and
    /// Home's connection loop are what ask.
    var pollsServer: Bool { requestsConnectionIsAvailable && !isBackgrounded && !isPollingPaused }

    /// Nothing is going on here that a lost event would leave wrong for
    /// long: no run in the session or its family, nothing queued, no request
    /// waiting.
    var isSettled: Bool {
      !isRunning && activeFamilySessionIDs.isEmpty && queuedInputs.isEmpty && !hasPendingRequests
    }

    /// Settled on a healthy stream, the stream brings every change these read
    /// (requests, the inbox, the transcript): the timers are only a safety
    /// net for an event it lost (a global request, a reply it couldn't place).
    static let settledPendingWorkSeconds = 60
    static let settledWatchdogSeconds = 120

    /// Seconds between pending-work polls: every 2 s while the stream is
    /// unproven, 12 s while something is going on, else the safety net.
    var pendingWorkPollCadence: Int {
      guard streamIsHealthy else { return 2 }
      return isSettled ? Self.settledPendingWorkSeconds : 12
    }

    /// Seconds of quiet before the watchdog re-reads the transcript: 20 s on
    /// a stream projecting content, 3 s for a run it isn't projecting, 30 s
    /// otherwise, and the safety net once settled on a healthy stream.
    var watchdogSeconds: Int {
      if streamIsHealthy && isSettled { return Self.settledWatchdogSeconds }
      if streamIsHealthy && streamSupportsProjection { return 20 }
      return isRunning ? 3 : 30
    }

    struct TimedReadCadence: Equatable {
      var pendingWork: Int
      var watchdog: Int
    }

    var timedReadCadence: TimedReadCadence { .init(pendingWork: pendingWorkPollCadence, watchdog: watchdogSeconds) }
    var requestErrors: [String: String] {
      get { requestDock.requestErrors }
      set { if requestDock.requestErrors != newValue { requestDock.requestErrors = newValue } }
    }
    /// While a pending request docks, the composer is its answer, and what
    /// was typed for the session waits here (`RequestAnswer.swift`).
    var parkedComposer: DraftState? {
      get { requestDock.parkedComposer }
      set { if requestDock.parkedComposer != newValue { requestDock.parkedComposer = newValue } }
    }
    /// The bar's text for each question page or request it has answered
    /// ("form/field", or the request), so paging and switching keep it.
    var answerDrafts: [String: String] {
      get { requestDock.answerDrafts }
      set { if requestDock.answerDrafts != newValue { requestDock.answerDrafts = newValue } }
    }
    /// Whose words the bar holds now (an `answerTarget`).
    var answerShownTarget: String? {
      get { requestDock.answerShownTarget }
      set { if requestDock.answerShownTarget != newValue { requestDock.answerShownTarget = newValue } }
    }
    /// The bar's text as last loaded or applied: an edit that only adds or
    /// removes Return's newline isn't a new answer.
    var answerBarBaseline: String {
      get { requestDock.answerBarBaseline }
      set { if requestDock.answerBarBaseline != newValue { requestDock.answerBarBaseline = newValue } }
    }
    /// The pending request the dock shows; nil shows the first.
    var selectedRequestID: String? {
      get { requestDock.selectedRequestID }
      set { if requestDock.selectedRequestID != newValue { requestDock.selectedRequestID = newValue } }
    }
    // A successful reply must not become actionable again through an older poll.
    var completedRequestIDs: Set<String> {
      get { requestDock.completedRequestIDs }
      set { if requestDock.completedRequestIDs != newValue { requestDock.completedRequestIDs = newValue } }
    }
}
