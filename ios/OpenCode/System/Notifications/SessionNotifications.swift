import Dependencies
import Foundation
import Sharing
import UIKit
import UserNotifications

/// Where a tapped notification leads: a saved server and one of its sessions.
nonisolated struct NotificationDestination: Equatable, Sendable {
  var serverKey: String
  var sessionID: String

  var isValid: Bool {
    !serverKey.isEmpty && serverKey.utf8.count <= 512
      && sessionID.hasPrefix("ses") && sessionID.utf8.count <= 200
      && sessionID.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 }
  }
}

nonisolated enum NotificationPermission: Equatable, Sendable {
  case notDetermined, disabled, enabled
}

nonisolated struct NotificationPermissionClient: Sendable {
  var status: @Sendable () async -> NotificationPermission
  var request: @Sendable () async -> NotificationPermission
  var openSettings: @Sendable () async -> Bool
}

nonisolated extension NotificationPermissionClient: DependencyKey {
  static let liveValue = Self(
    status: { await SessionNotifications.shared.permissionStatus() },
    request: { await SessionNotifications.shared.requestPermission() },
    openSettings: {
      await Task { @MainActor in
        // The page it opens is where the badge can be turned on: look again
        // when the person is back.
        SessionNotifications.shared.refreshBadgeAuthorization()
        guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return false }
        return await ActiveScene.open(url)
      }.value
    }
  )
  static let testValue = Self(status: { .enabled }, request: { .enabled }, openSettings: { true })
}

/// The callback URL a send attaches so the server's notify plugin can tell this
/// phone when the run ends. Nil means "send without one": notifications only
/// ever enhance a send and never delay or fail it.
nonisolated struct SessionNotificationsClient: Sendable {
  /// Whether this build has a relay and an APNs environment to offer at all.
  var isAvailable: Bool
  var callbackURL: @Sendable (OpenCodeServer) async -> URL?
  /// Mints ahead of the first send so Send rarely waits on the relay.
  var prepare: @Sendable (OpenCodeServer) async -> Void
  /// Drops a removed server's ref and callback (by persistence ID).
  var forget: @Sendable (String) async -> Void
  /// The random `ref` a server's pushes carry, made and saved the first time it's asked for.
  var ref: @MainActor @Sendable (String) -> String = { _ in "" }
  /// Adds the badge to a permission granted before the app asked for it.
  var includeBadges: @Sendable () async -> Void = {}
  /// Tells notifications which session is on screen so its own don't show.
  var setVisibleSession: @MainActor @Sendable (_ shown: Bool, _ sessionID: String?) -> Void = { _, _ in }
  /// Whether the drawer button can show In-App Notices' label.
  var setShowsDrawerLabel: @MainActor @Sendable (Bool) -> Void = { _ in }
}

nonisolated extension SessionNotificationsClient: DependencyKey {
  static let liveValue = Self(
    isAvailable: SessionNotifications.isAvailable,
    callbackURL: { await SessionNotifications.shared.callbackURL(for: $0) },
    prepare: { _ = await SessionNotifications.shared.callbackURL(for: $0) },
    forget: { await SessionNotifications.shared.forget(serverKey: $0) },
    ref: { SessionNotifications.shared.ref(forServerKey: $0) },
    includeBadges: { await SessionNotifications.shared.includeBadges() },
    setVisibleSession: { shown, sessionID in
      let id = shown ? sessionID : nil
      if shown || SessionNotifications.shared.visibleSessionID == sessionID {
        SessionNotifications.shared.visibleSessionID = id
      }
    },
    setShowsDrawerLabel: { SessionNotifications.shared.showsDrawerLabel = $0 }
  )
  static let testValue = Self(isAvailable: true, callbackURL: { _ in nil }, prepare: { _ in }, forget: { _ in })
}

/// The device's notification keys (`NotificationKeyStore`). Keychain reads
/// cross to securityd, so every call runs off the main actor.
nonisolated struct NotificationKeysClient: Sendable {
  /// This phone's public key for `ref`, made the first time.
  var prepare: @Sendable (_ ref: String) async throws -> String
  var establish: @Sendable (_ ref: String, _ serverPublicKey: String) async throws -> Void
  var remove: @Sendable (_ ref: String) async throws -> Void
  /// The authenticated payload, or nil when the box or key doesn't hold.
  var verify: @Sendable (NotificationContent.Envelope) async -> NotificationContent.Verified?
}

nonisolated extension NotificationKeysClient: DependencyKey {
  static let liveValue = Self(
    prepare: { ref in try await offMain { try NotificationKeyStore.live.prepare(ref: ref) } },
    establish: { ref, serverKey in try await offMain { try NotificationKeyStore.live.establish(ref: ref, serverPublicKey: serverKey) } },
    remove: { ref in try await offMain { try NotificationKeyStore.live.remove(ref: ref) } },
    verify: { envelope in await offMain { NotificationContent.verify(envelope) } }
  )

  @concurrent
  private static func offMain<T: Sendable>(_ work: @Sendable () throws -> T) async rethrows -> T {
    try work()
  }

  static let testValue = Self(
    prepare: { _ in throw NotificationKeyStore.Failure.missingKey },
    establish: { _, _ in throw NotificationKeyStore.Failure.missingKey },
    remove: { _ in },
    verify: { _ in nil }
  )
}

nonisolated extension DependencyValues {
  var notificationKeys: NotificationKeysClient {
    get { self[NotificationKeysClient.self] }
    set { self[NotificationKeysClient.self] = newValue }
  }

  var notificationPermission: NotificationPermissionClient {
    get { self[NotificationPermissionClient.self] }
    set { self[NotificationPermissionClient.self] = newValue }
  }

  var sessionNotifications: SessionNotificationsClient {
    get { self[SessionNotificationsClient.self] }
    set { self[SessionNotificationsClient.self] = newValue }
  }
}

/// Carries a send's callback URL down to the prompt body without widening
/// every client signature. Only sends that start on this phone set it.
nonisolated enum PromptNotification {
  @TaskLocal static var callbackURL: URL?
}

/// APNs registration and relay callback URLs.
///
/// Privacy: the relay is stateless. It seals the APNs token, the build's APNs
/// environment, and a random per-server `ref` into the callback URL itself, so
/// the OpenCode server never sees the token and the relay keeps nothing. The
/// `ref` exists only so a tap can find the saved server; it is random, never
/// derived from the server's address or credentials.
@MainActor
final class SessionNotifications {
  static let shared = SessionNotifications()

  /// The session on screen while the app is in the foreground. Its own
  /// "finished" notifications aren't shown: you're already looking at it.
  var visibleSessionID: String?
  /// Whether the drawer button can show In-App Notices' label; beside an
  /// iPad's sidebar it can't, and banners show as with it Off.
  var showsDrawerLabel = true

  @Dependency(\.notificationKeys) private var keys

  /// How a notification arriving in the foreground shows.
  func presentation(for envelope: NotificationContent.Envelope?) async -> UNNotificationPresentationOptions {
    var sessionID: String?
    if let envelope { sessionID = await keys.verify(envelope)?.payload.sessionID }
    return DeliveredNotifications.presentation(
      sessionID: sessionID,
      visibleSessionID: visibleSessionID,
      mode: InAppNoticeSettings.liveValue.mode().effective(showsDrawerLabel: showsDrawerLabel)
    )
  }

  /// The relay's origin from the build, or nil when this build has none.
  nonisolated static let relayURL: URL? = {
    guard let value = Bundle.main.object(forInfoDictionaryKey: "NotifyRelayURL") as? String,
          let url = URL(string: value.trimmingCharacters(in: .whitespaces)),
          url.scheme == "https", url.host() != nil else { return nil }
    return url
  }()

  // This value and aps-environment expand the same APNS_ENVIRONMENT build setting.
  nonisolated static let environment: String? = {
    let value = Bundle.main.object(forInfoDictionaryKey: "APNSEnvironment") as? String
    return value.flatMap { ["development", "production"].contains($0) ? $0 : nil }
  }()

  /// Whether this build can offer notifications at all.
  nonisolated static var isAvailable: Bool { relayURL != nil && environment != nil }

  var onOpen: (@MainActor (NotificationDestination) -> Void)? {
    didSet {
      if let onOpen, let pendingDestination {
        self.pendingDestination = nil
        onOpen(pendingDestination)
      }
    }
  }

  private var pendingDestination: NotificationDestination?
  private var confirmedToken: String?
  private var authorizationTask: Task<Bool, Never>?
  private var preparations: [String: Task<URL?, Never>] = [:]
  /// Retry transient enrollment failures without holding up every send. Reconfirm
  /// successful enrollment periodically and on each app launch (server storage can reset).
  private var pairChecks: [String: (callback: URL, retryAt: Date)] = [:]
  private var tokenWaiters: [UUID: CheckedContinuation<String?, Never>] = [:]
  @Shared(.keychain("session-notification-callbacks")) private var saved = Saved()

  nonisolated struct Saved: Codable, Equatable, Sendable {
    /// Server persistence ID → its random ref.
    var refs: [String: String] = [:]
    /// Server persistence ID → its current callback.
    var callbacks: [String: Callback] = [:]

    /// The server's ref, made now when it has none.
    mutating func ref(for key: String) -> String {
      if let ref = refs[key] { return ref }
      let ref = UUID().uuidString.lowercased()
      refs[key] = ref
      return ref
    }
  }

  nonisolated struct Callback: Codable, Equatable, Sendable {
    var url: URL
    var expiresAt: Date
    var token: String
    var environment: String
    /// Public only. If a backup restores the callback without its device-only key,
    /// mint a fresh callback rather than trying to rebind the existing one.
    var phonePublicKey: String?

    func isReusable(token: String, environment: String, publicKey: String?, relay: URL?, now: Date) -> Bool {
      self.token == token && self.environment == environment && expiresAt.timeIntervalSince(now) > 3 * 24 * 60 * 60
        && (publicKey == nil || phonePublicKey == nil || phonePublicKey == publicKey)
        && SessionNotifications.isEncryptedCallback(url, relay: relay)
    }
  }

  private init() {
    // A scene coming back active is the one hint that the person changed the
    // badge's permission in Settings: look at it again next time. The app's
    // one instance keeps its observer for good.
    _ = NotificationCenter.default.addObserver(
      forName: UIScene.didActivateNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in self?.badgeAuthorization.refresh() }
    }
  }

  func permissionStatus() async -> NotificationPermission {
    let settings = await UNUserNotificationCenter.current().notificationSettings()
    switch settings.authorizationStatus {
    case .notDetermined: return .notDetermined
    case .authorized, .provisional, .ephemeral: return .enabled
    default: return .disabled
    }
  }

  func requestPermission() async -> NotificationPermission {
    if await permissionStatus() == .notDetermined {
      if authorizationTask == nil {
        authorizationTask = Task { [weak self] in
          defer { self?.authorizationTask = nil }
          return (try? await UNUserNotificationCenter.current().requestAuthorization(options: Self.authorizationOptions)) == true
        }
      }
      _ = await authorizationTask?.value
    }
    let status = await permissionStatus()
    if status == .enabled { UIApplication.shared.registerForRemoteNotifications() }
    // A prompt was answered: the badge's remembered answer is out of date.
    badgeAuthorization.refresh()
    return status
  }

  /// Alerts and sounds for finished runs, and the icon's badge for what
  /// Catch Up holds.
  nonisolated static let authorizationOptions: UNAuthorizationOptions = [.alert, .sound, .badge]

  private lazy var badgeAuthorization = BadgeAuthorization(
    settings: {
      let settings = await UNUserNotificationCenter.current().notificationSettings()
      return (settings.authorizationStatus, settings.badgeSetting)
    },
    request: { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: SessionNotifications.authorizationOptions) }
  )

  /// Adds the badge to a permission granted before the app asked for it
  /// (`BadgeAuthorization`).
  func includeBadges() async {
    await badgeAuthorization.include()
  }

  /// The notification center's badge answer may have changed.
  func refreshBadgeAuthorization() {
    badgeAuthorization.refresh()
  }

  /// The random `ref` a server's pushes carry, made and saved the first time
  /// it's asked for, so the badge ledger and the callback minted later seal
  /// the same one.
  func ref(forServerKey key: String) -> String {
    $saved.withLock { $0.ref(for: key) }
  }

  /// A callback URL for `server`, minting one when the saved one is missing,
  /// stale, or for an older token. Nil whenever notifications are unavailable.
  func callbackURL(for server: OpenCodeServer) async -> URL? {
    guard Self.isAvailable, let environment = Self.environment,
          await permissionStatus() == .enabled, !Task.isCancelled else { return nil }
    UIApplication.shared.registerForRemoteNotifications()
    guard let token = await waitForToken(), !Task.isCancelled else { return nil }
    let key = server.persistenceID
    if let pending = preparations[key] { return await pending.value }
    let ref = ref(forServerKey: key)
    let task = Task { @MainActor () -> URL? in
      let publicKey = try? await keys.prepare(ref)
      // Forgotten while the key was made: don't leave it behind.
      guard saved.refs[key] == ref else {
        try? await keys.remove(ref)
        return nil
      }
      return await prepareCallback(server: server, key: key, ref: ref, publicKey: publicKey, token: token, environment: environment)
    }
    preparations[key] = task
    let url = await task.value
    if saved.refs[key] == ref { preparations.removeValue(forKey: key) }
    return url
  }

  private func prepareCallback(
    server: OpenCodeServer, key: String, ref: String, publicKey: String?, token: String, environment: String
  ) async -> URL? {
    var callback: Callback
    if let cached = saved.callbacks[key],
       cached.isReusable(token: token, environment: environment, publicKey: publicKey, relay: Self.relayURL, now: Date()) {
      callback = cached
    } else {
      guard let minted = await Self.mint(token: token, environment: environment, ref: ref),
            !Task.isCancelled, confirmedToken == token, saved.refs[key] == ref else { return nil }
      callback = Callback(url: minted.url, expiresAt: minted.expiresAt, token: token, environment: environment, phonePublicKey: publicKey ?? saved.callbacks[key]?.phonePublicKey)
    }
    guard !Task.isCancelled, confirmedToken == token, saved.refs[key] == ref else { return nil }
    if let publicKey { callback.phonePublicKey = publicKey }
    if saved.callbacks[key] != callback { $saved.withLock { $0.callbacks[key] = callback } }
    if let check = pairChecks[key], check.callback == callback.url, check.retryAt > Date() { return callback.url }

    // Only public keys cross the direct server connection. A missing plugin, locked
    // keychain or failed handshake can yield a generic v2 alert, never a v1 callback.
    var paired = false
    if let publicKey,
       let serverKey = try? await OpenCodeClient.pairNotificationPreview(
         server: server, callbackURL: callback.url, ref: ref, publicKey: publicKey
       ) {
      guard !Task.isCancelled, confirmedToken == token, saved.refs[key] == ref else { return nil }
      paired = (try? await keys.establish(ref, serverKey)) != nil
    }
    guard !Task.isCancelled, confirmedToken == token, saved.refs[key] == ref else { return nil }
    pairChecks[key] = (callback.url, Date().addingTimeInterval(paired ? 86_400 : 60))
    return callback.url
  }

  /// Forgets a removed server's ref and callback.
  func forget(serverKey: String) async {
    preparations.removeValue(forKey: serverKey)?.cancel()
    pairChecks.removeValue(forKey: serverKey)
    let ref = saved.refs[serverKey]
    $saved.withLock {
      $0.refs[serverKey] = nil
      $0.callbacks[serverKey] = nil
    }
    if let ref { try? await keys.remove(ref) }
  }

  func didRegister(deviceToken: Data) {
    guard !deviceToken.isEmpty else { return }
    let token = deviceToken.map { String(format: "%02x", $0) }.joined()
    confirmedToken = token
    finishTokenWaiters(with: token)
  }

  func registrationFailed() {
    confirmedToken = nil
    finishTokenWaiters(with: nil)
    AppLog.app.debug("Remote notification registration unavailable; sending without a callback.")
  }

  /// A push's authenticated payload, decrypted off the main actor.
  func verify(_ envelope: NotificationContent.Envelope) async -> NotificationContent.Verified? {
    await keys.verify(envelope)
  }

  /// Routes a tapped notification's `ref` to the server it was minted for.
  func open(ref: String, sessionID: String) {
    guard let serverKey = saved.refs.first(where: { $0.value == ref })?.key else { return }
    let destination = NotificationDestination(serverKey: serverKey, sessionID: sessionID)
    guard destination.isValid else { return }
    if let onOpen { onOpen(destination) } else { pendingDestination = destination }
  }

  private func waitForToken() async -> String? {
    if let confirmedToken { return confirmedToken }
    let id = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard !Task.isCancelled else {
          continuation.resume(returning: nil)
          return
        }
        tokenWaiters[id] = continuation
        Task { [weak self] in
          try? await Task.sleep(for: .milliseconds(1500))
          self?.tokenWaiters.removeValue(forKey: id)?.resume(returning: nil)
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in
        self?.tokenWaiters.removeValue(forKey: id)?.resume(returning: nil)
      }
    }
  }

  private func finishTokenWaiters(with token: String?) {
    let waiters = tokenWaiters.values
    tokenWaiters.removeAll()
    for waiter in waiters { waiter.resume(returning: token) }
  }

  /// Pin the whole origin and the v2 route for both minted URLs and cached entries:
  /// an old URL would make an old plugin POST the alert text to the relay.
  nonisolated static func isEncryptedCallback(_ url: URL, relay: URL? = relayURL) -> Bool {
    guard let relay, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
          parts.scheme == "https", parts.host?.lowercased() == relay.host()?.lowercased(),
          (parts.port ?? 443) == (relay.port ?? 443), parts.user == nil, parts.password == nil,
          parts.query == nil, parts.fragment == nil else { return false }
    let prefix = "/v2/notify/"
    guard parts.percentEncodedPath.hasPrefix(prefix) else { return false }
    let token = parts.percentEncodedPath.dropFirst(prefix.count).utf8
    return (1...1024).contains(token.count) && token.allSatisfy {
      (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
    }
  }

  /// `POST /v2/register` on the relay. Fails open within three seconds, never
  /// follows a redirect, and sends nothing but the token, environment, and ref.
  @concurrent
  nonisolated private static func mint(token: String, environment: String, ref: String) async -> (url: URL, expiresAt: Date)? {
    nonisolated struct Input: Encodable { var token: String; var environment: String; var ref: String }
    nonisolated struct Output: Decodable { var callbackURL: URL; var expiresAt: Date }
    guard let relayURL, let body = try? JSONEncoder().encode(Input(token: token, environment: environment, ref: ref))
    else { return nil }
    var request = URLRequest(url: relayURL.appending(path: "v2/register"), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForResource = 3
    configuration.waitsForConnectivity = false
    configuration.urlCredentialStorage = nil
    configuration.httpCookieStorage = nil
    let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    do {
      let (data, response) = try await session.data(for: request)
      guard let response = response as? HTTPURLResponse, response.statusCode == 200 else { return nil }
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601withFractionalSeconds
      let output = try decoder.decode(Output.self, from: data)
      guard isEncryptedCallback(output.callbackURL, relay: relayURL), output.expiresAt > Date() else { return nil }
      return (output.callbackURL, output.expiresAt)
    } catch {
      // Never log the token, the callback URL, or the response.
      AppLog.app.debug("Notification relay unavailable; sending without a callback.")
      return nil
    }
  }

  nonisolated private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping (URLRequest?) -> Void
    ) {
      completionHandler(nil)
    }
  }
}

nonisolated private extension JSONDecoder.DateDecodingStrategy {
  /// The relay writes `Date.toISOString()`, which carries milliseconds.
  static let iso8601withFractionalSeconds = custom { decoder in
    let value = try decoder.singleValueContainer().decode(String.self)
    if let date = try? Date(value, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)) { return date }
    if let date = try? Date(value, strategy: .iso8601) { return date }
    throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid date"))
  }
}

/// The notification center calls these on the main thread and its completion
/// handlers must be called there too: a `nonisolated async` variant finishes
/// on a background executor and UIKit aborts the launch (TestFlight 169).
/// Keychain work awaits off the main actor; the handlers still run on it.
final class NotificationAppDelegate: NSObject, UIApplicationDelegate, @preconcurrency UNUserNotificationCenterDelegate {
  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    UNUserNotificationCenter.current().delegate = self
    return true
  }

  /// A quick action that launched the app arrives here; one tapped while it
  /// runs reaches `SystemSceneDelegate`.
  func application(
    _ application: UIApplication,
    configurationForConnecting connectingSceneSession: UISceneSession,
    options: UIScene.ConnectionOptions
  ) -> UISceneConfiguration {
    if let action = options.shortcutItem?.systemAction {
      SystemActionInbox.shared.post(action)
    }
    // A window opened on a session (Multiple Windows on iPad).
    SceneWindows.noteConnecting(options.userActivities)
    let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
    configuration.delegateClass = SystemSceneDelegate.self
    return configuration
  }

  func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    SessionNotifications.shared.didRegister(deviceToken: deviceToken)
  }

  func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
    SessionNotifications.shared.registrationFailed()
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return completionHandler() }
    // The share sheet's "sent" notification opens the session it sent to,
    // through the same router as links and quick actions.
    let request = response.notification.request
    if !(request.trigger is UNPushNotificationTrigger), let share = ShareConversation.destination(in: request.content.userInfo) {
      SystemActionInbox.shared.post(SystemAction(serverKey: share.serverKey, destination: .session(share.sessionID)))
      return completionHandler()
    }
    guard let envelope = NotificationContent.Envelope(request.content.userInfo) else { return completionHandler() }
    Task { @MainActor in
      defer { completionHandler() }
      guard let verified = await SessionNotifications.shared.verify(envelope) else { return }
      SessionNotifications.shared.open(ref: verified.ref, sessionID: verified.payload.sessionID)
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    // The one on screen doesn't notify. Other sessions do, as a banner, or,
    // while In-App Notices is on, only in Notification Center.
    let envelope = NotificationContent.Envelope(notification.request.content.userInfo)
    Task { @MainActor in
      completionHandler(await SessionNotifications.shared.presentation(for: envelope))
    }
  }
}
