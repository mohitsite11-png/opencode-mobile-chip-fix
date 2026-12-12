import Dependencies
import Foundation
import UIKit
import UserNotifications

/// The app icon's badge: how many sessions Catch Up holds on the server in
/// use. iOS shows it only while notifications may badge the icon.
nonisolated struct AppIconBadgeClient: Sendable {
  /// Shows the ledger's count on the icon and leaves the ledger for the
  /// notification service extension, with the `ref` of the server named by
  /// `persistenceID` filled in.
  var publish: @Sendable (_ ledger: AppBadgeLedger, _ persistenceID: String) async -> Void
  /// Clears the badge if it counts this server (by persistence ID), which is
  /// no longer saved under it.
  var forget: @Sendable (_ persistenceID: String) async -> Void
}

nonisolated extension AppIconBadgeClient: DependencyKey {
  static let liveValue = Self(
    publish: { await AppIconBadge.shared.publish($0, persistenceID: $1) },
    forget: { await AppIconBadge.shared.forget(persistenceID: $0) }
  )
  static let testValue = Self(publish: { _, _ in }, forget: { _ in })
}

nonisolated extension DependencyValues {
  var appIconBadge: AppIconBadgeClient {
    get { self[AppIconBadgeClient.self] }
    set { self[AppIconBadgeClient.self] = newValue }
  }
}

/// Writes the ledger and sets the icon's count only when they change: a
/// session switch moves what's on screen but rarely the count.
@MainActor
final class AppIconBadge {
  fileprivate static let shared = AppIconBadge()

  private let defaults: UserDefaults?
  private let setBadgeCount: @Sendable (Int) async throws -> Void
  private var generation = 0
  /// The count the icon shows as far as this run knows; nil when it may not
  /// (around leaving and coming back, or after setting failed).
  private var shownCount: Int?
  /// The ledger as last saved, `ref` included.
  private var savedLedger: AppBadgeLedger?
  /// The server the badge last counted, for builds without an App Group.
  private var countedKey: String?

  /// Without an App Group (an unsigned simulator build, nil `defaults`)
  /// nothing reads the ledger, so it isn't written; the icon still shows
  /// the count.
  init(
    defaults: UserDefaults? = AppBadgeLedger.groupDefaults,
    setBadgeCount: @escaping @Sendable (Int) async throws -> Void = { try await UNUserNotificationCenter.current().setBadgeCount($0) }
  ) {
    self.defaults = defaults
    self.setBadgeCount = setBadgeCount
    // The notification service extension badges pushes and updates the
    // ledger, so leaving and coming back write both again, as they always
    // did. The app's one instance keeps its observers for good.
    for name in [UIScene.willDeactivateNotification, UIScene.didActivateNotification] {
      _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.resync() }
      }
    }
  }

  func publish(_ ledger: AppBadgeLedger, persistenceID: String) async {
    @Dependency(\.sessionNotifications) var sessionNotifications
    generation += 1
    let current = generation
    countedKey = ledger.serverKey
    if let defaults {
      var ledger = ledger
      ledger.ref = sessionNotifications.ref(persistenceID)
      if ledger != savedLedger {
        ledger.save(to: defaults)
        savedLedger = ledger
      }
    }
    await sessionNotifications.includeBadges()
    // A later publish has the newer count.
    guard current == generation else { return }
    await setCount(ledger.count)
  }

  func forget(persistenceID: String) async {
    let key = AppBadgeLedger.serverKey(for: persistenceID)
    // Load drops a ledger an early build left with a plaintext key.
    guard countedKey == key || AppBadgeLedger.load(from: defaults)?.serverKey == key else { return }
    generation += 1
    countedKey = nil
    AppBadgeLedger.remove(from: defaults)
    savedLedger = nil
    await setCount(0)
  }

  /// The extension may have changed the badge or the ledger: the next
  /// publish writes both.
  func resync() {
    shownCount = nil
    savedLedger = nil
  }

  private func setCount(_ count: Int) async {
    guard shownCount != count else { return }
    AppLog.app.info("App badge count=\(count)")
    // Taken before the call, so a publish meanwhile compares with this one.
    shownCount = count
    do {
      try await setBadgeCount(count)
    } catch {
      if shownCount == count { shownCount = nil }
      AppLog.app.debug("App badge not set")
    }
  }
}

extension AppBadgeLedger {
  /// The hashed key a server's ledger is saved under, as the system's
  /// session IDs use (`SessionDirectory.serverKey(for:)`).
  nonisolated static func serverKey(for persistenceID: String) -> String {
    ShareConversation.serverKey(for: persistenceID)
  }
}

/// Adds the badge to a notification permission granted before the app asked
/// for it. Asking again once granted never prompts; anything short of a full
/// grant (undetermined, denied, provisional) is left alone, and so is a badge
/// the person turned off.
///
/// The notification center's answer is remembered for the run, so a badge
/// update never waits on it: `refresh()` looks again when the answer could
/// have changed (a scene came back active, or a prompt was answered).
@MainActor
final class BadgeAuthorization {
  var settings: @Sendable () async -> (status: UNAuthorizationStatus, badge: UNNotificationSetting)
  var request: @Sendable () async -> Void
  private var running: Task<Void, Never>?
  /// What the notification center last said, until `refresh()`.
  private var looked: (status: UNAuthorizationStatus, badge: UNNotificationSetting)?

  init(
    settings: @escaping @Sendable () async -> (status: UNAuthorizationStatus, badge: UNNotificationSetting),
    request: @escaping @Sendable () async -> Void
  ) {
    self.settings = settings
    self.request = request
  }

  nonisolated static func needsBadge(status: UNAuthorizationStatus, badge: UNNotificationSetting) -> Bool {
    status == .authorized && badge == .notSupported
  }

  /// Looks again next time: a scene became active, or a prompt was answered.
  func refresh() {
    looked = nil
  }

  func include() async {
    if let running { return await running.value }
    guard looked == nil else { return }
    let task = Task { [settings, request] in
      let current = await settings()
      self.looked = current
      guard Self.needsBadge(status: current.status, badge: current.badge) else { return }
      await request()
    }
    running = task
    await task.value
    if running == task { running = nil }
  }
}

extension HomeFeature.State {
  /// What the icon's badge counts: the sessions Catch Up holds (unread or
  /// needing input, never muted), matching its row in the drawer. Nil until
  /// the list and its attention read have landed on a live connection, so
  /// a reconnect, an outage, or the app leaving keeps the last count rather
  /// than clearing it.
  var appBadgeLedger: AppBadgeLedger? {
    appBadgePublication.ledger
  }

  /// Cheap change-detection key for `appBadgeLedger`; collections compare by
  /// COW buffer identity first so high-frequency transcript actions short-circuit.
  var appBadgePublication: AppBadgePublication {
    let isReady = isConnected && snapshotLoaded && noticeReadiness == .settled
    guard isReady else { return .notReady }
    return AppBadgePublication(
      isReady: true,
      server: server,
      sessions: sessions,
      activeSessionIDs: activeSessionIDs,
      parents: parentSources,
      attentionSessionIDs: attentionSessionIDs,
      sessionReadDates: sessionReadDates,
      manuallyUnreadSessionKeys: manuallyUnreadSessionKeys,
      mutedSessionKeys: mutedSessionKeys,
      viewing: viewing
    )
  }
}

struct AppBadgePublication: Equatable {
  var isReady: Bool
  var server: OpenCodeServer?
  var sessions: [OpenCodeSession]
  var activeSessionIDs: Set<String>
  var parents: HomeFeature.State.ParentSources
  var attentionSessionIDs: Set<String>
  var sessionReadDates: [String: Date]
  var manuallyUnreadSessionKeys: Set<String>
  var mutedSessionKeys: Set<String>
  var viewing: HomeFeature.State.Viewing

  static let notReady = Self(
    isReady: false, server: nil, sessions: [], activeSessionIDs: [],
    parents: .empty, attentionSessionIDs: [],
    sessionReadDates: [:], manuallyUnreadSessionKeys: [], mutedSessionKeys: [],
    viewing: .init()
  )

  var ledger: AppBadgeLedger? {
    guard isReady, let server else { return nil }
    let serverID = server.persistenceID
    let status = HomeFeature.State.StatusSnapshot(
      serverID: serverID,
      showsActivity: true,
      busy: parents.busy(activeSessionIDs),
      attention: attentionSessionIDs,
      mutedKeys: mutedSessionKeys,
      manuallyUnreadKeys: manuallyUnreadSessionKeys,
      readDates: sessionReadDates
    )
    let counted = sessions.filter { status.needsCatchUp($0) }
    let prefix = serverID + "|"
    let muted = mutedSessionKeys.isEmpty ? [] : mutedSessionKeys.compactMap { key in
      key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : nil
    }
    return AppBadgeLedger(
      serverKey: AppBadgeLedger.serverKey(for: serverID),
      ref: nil,
      sessionIDs: counted.map(\.id).sorted(),
      mutedSessionIDs: muted.sorted(),
      viewingSessionIDs: viewing.threads.sorted()
    )
  }
}
