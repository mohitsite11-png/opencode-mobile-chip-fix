import ComposableArchitecture
import Foundation

extension HomeFeature {
  /// How long the app stays in the background before coming back opens a
  /// new session instead of the last one viewed.
  nonisolated static let newSessionAfterAway: TimeInterval = labNewSessionAfterAway ?? 60 * 60

  /// Lab runs shorten it with `OPENCODE_LAB_NEW_SESSION_AFTER_AWAY=<seconds>`,
  /// so a recording can leave and come back without waiting an hour.
  #if DEBUG
  nonisolated private static let labNewSessionAfterAway =
    ProcessInfo.processInfo.environment["OPENCODE_LAB_NEW_SESSION_AFTER_AWAY"].flatMap(TimeInterval.init)
  #else
  nonisolated private static let labNewSessionAfterAway: TimeInterval? = nil
  #endif
}

nonisolated extension DependencyValues {
  /// Times leaving the app and coming back. Fixed in tests, so a return
  /// there never reads as a long absence unless a test sets it.
  var appAwayDate: DateGenerator {
    get { self[AppAwayDateKey.self] }
    set { self[AppAwayDateKey.self] = newValue }
  }
}

nonisolated private enum AppAwayDateKey: DependencyKey {
  static let liveValue = DateGenerator { Date() }
  static let testValue = DateGenerator.constant(Date(timeIntervalSince1970: 0))
}

extension HomeFeature.State {
  func wasAwayLongEnoughForNewSession(now: Date) -> Bool {
    guard let appLeftAt else { return false }
    return now.timeIntervalSince(appLeftAt) >= HomeFeature.newSessionAfterAway
  }

  mutating func appLeft(at date: Date) {
    detailGenerationWhenLeft = detailGeneration
    $appLeftAt.withLock { $0 = date }
  }

  /// Back from the background: after `newSessionAfterAway`, a session on
  /// screen gives way to Open at Launch's choice: a new one, the chosen
  /// session (returned for the reducer to open, `HomeFeature.returnToApp`),
  /// or, under Last Session, nothing changes. A live
  /// call or recording keeps its screen, and anything opened on the way back
  /// (a notification, a link) wins.
  @discardableResult
  mutating func returnedToApp(now: Date) -> OpenCodeSession? {
    let leftGeneration = detailGenerationWhenLeft
    let leftAt = appLeftAt
    let awayLongEnough = wasAwayLongEnoughForNewSession(now: now)
    forgetAppLeft()
    guard awayLongEnough, let leftAt,
          leftGeneration == detailGeneration,
          selectedTranscriptFetch == nil,
          pendingSubagentPush == nil,
          let detail = sessionDetail,
          detail.voice.map({ !$0.phase.isTerminal }) != true,
          detail.carriedDictation == nil else { return nil }
    if let launchSession = openAtLaunchSession() {
      // Already there, or words waiting in a new session: it stays.
      guard detail.session?.id != launchSession.id, !(detail.isDraft && detail.hasPromptContent) else { return nil }
      AppLog.app.info("away \(Int(now.timeIntervalSince(leftAt)))s opens the open at launch session")
      leaveCatchUp()
      return launchSession
    }
    guard openAtLaunch == .newSession, !detail.isDraft else { return nil }
    AppLog.app.info("away \(Int(now.timeIntervalSince(leftAt)))s opens a new session")
    leaveCatchUp()
    sessionDetail = makeDraft(reason: "you came back after a while")
    return nil
  }

  mutating func forgetAppLeft() {
    detailGenerationWhenLeft = nil
    if appLeftAt != nil { $appLeftAt.withLock { $0 = nil } }
  }
}
