import ComposableArchitecture
import CryptoKit
import Foundation
import Testing
import UserNotifications
@testable import OpenCode

/// The app icon's badge counts what Catch Up holds on the server in use.
@MainActor
struct AppIconBadgeTests {
  let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  func session(_ id: String, idle: Int64 = 1_000, viewed: Int64 = 1_000) -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: id, projectID: "p", directory: "/project",
      updatedAt: Date(timeIntervalSince1970: 10), idleMilliseconds: idle, viewedMilliseconds: viewed
    )
  }

  /// `unread` and `muted` have news, `waiting` will need input once the
  /// attention read lands, and `read` has nothing new. The list has loaded;
  /// its attention read hasn't.
  func home(server: OpenCodeServer? = nil) -> HomeFeature.State {
    let sessions = [
      session("unread", idle: 2_000),
      session("read"),
      session("waiting"),
      session("muted", idle: 2_000),
    ]
    var state = HomeFeature.State(server: server ?? self.server, snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: []))
    state.hasConnected = true
    state.noticeReadiness = .listed
    let key = state.sessionKey("muted")
    state.$mutedSessionKeys.withLock { _ = $0.insert(key) }
    state.sessionDetail = state.makeDraft()
    state.sessionDetail?.isVisible = true
    return state
  }

  func store(
    _ state: HomeFeature.State,
    published: LockIsolated<[AppBadgeLedger]>,
    attention: LockIsolated<Set<String>> = .init(["waiting"])
  ) -> TestStoreOf<HomeFeature> {
    let listed = state.sessions
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(Date(timeIntervalSince1970: 100))
      $0.appIconBadge = .init(
        publish: { ledger, persistenceID in
          #expect(persistenceID == state.server.persistenceID)
          published.withValue { $0.append(ledger) }
        },
        forget: { _ in }
      )
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.homeAttention = { _, _, _ in attention.value }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        .init(projects: [], sessions: listed, activeSessionIDs: [])
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  @Test func countsWhatCatchUpHoldsOnceTheAttentionReadLands() async {
    let published = LockIsolated<[AppBadgeLedger]>([])
    let store = store(home(), published: published)
    defer { store.state.$mutedSessionKeys.withLock { $0 = [] } }
    #expect(store.state.appBadgeLedger == nil, "Not before the attention read")

    await store.send(.attentionRefreshed(["waiting"]))
    let ledger = published.value.last
    #expect(ledger?.sessionIDs == ["unread", "waiting"])
    #expect(ledger?.count == store.state.catchUpSessions.count)
    #expect(ledger?.mutedSessionIDs == ["muted"])
    // A hash of the server's identity, never its username or address.
    #expect(ledger?.serverKey == ShareConversation.serverKey(for: server.persistenceID))
    #expect(ledger.map { AppBadgeLedger.isHashedKey($0.serverKey) } == true)
    #expect(ledger?.serverKey.contains("localhost") == false)
    await store.skipInFlightEffects()
  }

  @Test func mutingAndUnmutingChangeTheCount() async {
    let published = LockIsolated<[AppBadgeLedger]>([])
    let store = store(home(), published: published)
    defer { store.state.$mutedSessionKeys.withLock { $0 = [] } }
    await store.send(.attentionRefreshed(["waiting"]))

    await store.send(.toggleMute("unread"))
    #expect(published.value.last?.sessionIDs == ["waiting"])
    #expect(published.value.last?.mutedSessionIDs == ["muted", "unread"])

    // A muted session that needs input still never counts.
    await store.send(.toggleMute("waiting"))
    #expect(published.value.last?.count == 0)

    await store.send(.toggleMute("muted"))
    #expect(published.value.last?.sessionIDs == ["muted"])
    #expect(published.value.last?.count == store.state.catchUpSessions.count)
    await store.skipInFlightEffects()
  }

  @Test func markAllAsReadLeavesWaitingSessionsThenAnsweringClearsTheBadge() async {
    let published = LockIsolated<[AppBadgeLedger]>([])
    let store = store(home(), published: published)
    defer { store.state.$mutedSessionKeys.withLock { $0 = [] } }
    await store.send(.attentionRefreshed(["waiting"]))

    await store.send(.catchUpMarkAllReadTapped)
    #expect(published.value.last?.sessionIDs == ["waiting"])

    await store.send(.attentionRefreshed([]))
    #expect(published.value.last?.count == 0, "Everything read clears the badge")
    #expect(store.state.catchUpSessions.isEmpty)
    await store.skipInFlightEffects()
  }

  @Test func openingASessionReadsItAndMarksItAsOnScreen() async {
    let published = LockIsolated<[AppBadgeLedger]>([])
    var state = home()
    defer { state.$mutedSessionKeys.withLock { $0 = [] } }
    state.transcriptCache = ["unread": []]
    let store = store(state, published: published)
    await store.send(.attentionRefreshed(["waiting"]))

    await store.send(.sessionTapped("unread"))
    #expect(published.value.last?.sessionIDs == ["waiting"])
    #expect(published.value.last?.viewingSessionIDs == ["unread"])
    await store.skipInFlightEffects()
  }

  @Test func anOutageKeepsTheLastCountUntilTheServerAnswersAgain() async {
    let published = LockIsolated<[AppBadgeLedger]>([])
    let attention = LockIsolated<Set<String>>(["waiting"])
    let store = store(home(), published: published, attention: attention)
    defer { store.state.$mutedSessionKeys.withLock { $0 = [] } }
    await store.send(.attentionRefreshed(["waiting"]))
    let before = published.value.count

    await store.send(.connectionLost)
    await store.send(.connectionLost)
    // Offline once the grace has passed with two failed attempts.
    await store.receive(\.offlineGraceElapsed)
    #expect(store.state.connectionStatus == .disconnected)
    #expect(store.state.appBadgeLedger == nil)
    #expect(published.value.count == before, "Disconnected sessions read as none; the badge holds")

    // Back: the waiting session was answered elsewhere meanwhile.
    attention.setValue([])
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: store.state.sessions, activeSessionIDs: [])))
    await store.receive(\.attentionRefreshed)
    #expect(published.value.count > before)
    #expect(published.value.last?.sessionIDs == ["unread"])
    await store.skipInFlightEffects()
  }

  @Test func leavingTheAppPublishesWithNothingOnScreen() async {
    let published = LockIsolated<[AppBadgeLedger]>([])
    var state = home()
    defer { state.$mutedSessionKeys.withLock { $0 = [] } }
    state.transcriptCache = ["read": []]
    let store = store(state, published: published)
    await store.send(.attentionRefreshed(["waiting"]))
    await store.send(.sessionTapped("read"))
    #expect(published.value.last?.viewingSessionIDs == ["read"])

    await store.send(.sessionDetail(.presented(.visibilityChanged(false))))
    await store.send(.sceneEnteredBackground)
    #expect(published.value.last?.viewingSessionIDs == [])
    #expect(published.value.last?.sessionIDs == ["unread", "waiting"])
    await store.skipInFlightEffects()
  }

  @Test func eachServerCountsOnlyItsOwnSessions() async {
    let other = OpenCodeServer(url: "http://localhost:10", username: "", password: "")
    let published = LockIsolated<[AppBadgeLedger]>([])
    let state = home(server: other)
    defer { state.$mutedSessionKeys.withLock { $0 = [] } }
    // The same session ID muted on the first server doesn't mute it here.
    let elsewhere = "\(server.persistenceID)|unread"
    state.$mutedSessionKeys.withLock { _ = $0.insert(elsewhere) }
    let store = store(state, published: published)
    await store.send(.attentionRefreshed(["waiting"]))
    let ledger = published.value.last
    #expect(ledger?.serverKey == ShareConversation.serverKey(for: other.persistenceID))
    #expect(ledger?.serverKey != ShareConversation.serverKey(for: server.persistenceID))
    #expect(ledger?.sessionIDs == ["unread", "waiting"])
    #expect(ledger?.mutedSessionIDs == ["muted"])
    await store.skipInFlightEffects()
  }

  @Test func allowingNotificationsShowsTheCountAlreadyPublished() async {
    let published = LockIsolated<[AppBadgeLedger]>([])
    var state = home()
    defer { state.$mutedSessionKeys.withLock { $0 = [] } }
    state.notificationPermission = .notDetermined
    let store = store(state, published: published)
    await store.send(.attentionRefreshed(["waiting"]))
    let before = published.value.count

    await store.send(.notificationPermissionLoaded(.enabled))
    #expect(published.value.count == before + 1)
    #expect(published.value.last?.sessionIDs == ["unread", "waiting"])

    // Reading the same permission again publishes nothing.
    await store.send(.notificationPermissionLoaded(.enabled))
    #expect(published.value.count == before + 1)
    await store.skipInFlightEffects()
  }

  // MARK: Pushes while the app isn't live

  // Node crypto ECDH/HKDF/AES-GCM vector: private scalars 1 and 2, nonce 00…0b.
  // Synthetic keys only; this also pins UTF-8, padded base64 and wire ordering.
  private let encryptedRef = "12345678-1234-1234-1234-123456789abc"
  private let encryptedBox = "AAECAwQFBgcICQoLC4dJyQruN1/zqsh/R/xDql8IOBGM6LrqRHv2TWWhg6SckoCRnM4Via3Ut8PuKBcnmgv5Cdv/yeOoUC/38P5ewf6O/jRfz49VMw8i4VvesvFmd8H8cN/N/YKJw2fd/yHT3bVOTwVKrJEpuEP3ljI3"

  private func notificationKey() throws -> SymmetricKey {
    let privateKey = try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 0, count: 31) + Data([1]))
    return try NotificationCrypto.sharedKey(
      privateKey: privateKey,
      publicKey: "BHzyexiNA09+ilI4AwS1GsPAiWnid/IbNaYLSPxHZpl4B3dVENuO0EApPZrGn3Qw27p9reY86YIpngS3nSJ4c9E=",
      ref: encryptedRef
    )
  }

  @Test func deviceBoundNotificationKeySurvivesRepeatingEnrollmentAndIsForgotten() throws {
    let ref = UUID().uuidString.lowercased()
    let store = NotificationKeyStore.live
    defer { try? store.remove(ref: ref) }
    let phone: String
    do {
      phone = try store.prepare(ref: ref)
    } catch NotificationKeyStore.Failure.keychain(-34018) where ProcessInfo.processInfo.environment["OPENCODE_UNSIGNED_TEST_HOST"] == "1" {
      withKnownIssue("Unsigned test hosts have no shared notification keychain entitlement") {
        Issue.record("Signed host required for this keychain round trip")
      }
      return
    }
    #expect(try store.prepare(ref: ref) == phone)
    let sender = P256.KeyAgreement.PrivateKey()
    try store.establish(ref: ref, serverPublicKey: sender.publicKey.x963Representation.base64EncodedString())
    let peer = try NotificationCrypto.sharedKey(privateKey: sender, publicKey: phone, ref: ref)
    #expect(try store.sharedKey(ref: ref) == peer)
    let message = NotificationCrypto.Payload(title: "Ready", body: "Review the change", sessionID: "ses_device", status: "succeeded")
    let encrypted = try AES.GCM.seal(JSONEncoder().encode(message), using: peer, authenticating: Data("\(NotificationCrypto.context):\(ref)".utf8))
    let box = try #require(encrypted.combined).base64EncodedString()
    let remote: [AnyHashable: Any] = ["opencode": ["v": 2, "ref": ref, "box": box] as [String: Any]]
    #expect(NotificationContent.verifiedPayload(in: remote)?.payload == message)
    // Pairing again replaces the cached key.
    let resender = P256.KeyAgreement.PrivateKey()
    try store.establish(ref: ref, serverPublicKey: resender.publicKey.x963Representation.base64EncodedString())
    #expect(try store.sharedKey(ref: ref) == NotificationCrypto.sharedKey(privateKey: resender, publicKey: phone, ref: ref))
    #expect(NotificationContent.verifiedPayload(in: remote) == nil)
    try store.remove(ref: ref)
    #expect(NotificationContent.verifiedPayload(in: remote) == nil)
    #expect(throws: NotificationKeyStore.Failure.self) { try store.sharedKey(ref: ref) }
  }

  @Test func encryptedNotificationMatchesNodeCrypto() throws {
    let payload = try NotificationCrypto.open(box: encryptedBox, ref: encryptedRef, key: notificationKey())
    #expect(payload == .init(title: "Ready ✓", body: "A private result.", sessionID: "ses_interop", status: "succeeded"))
  }

  @Test func encryptedNotificationRejectsWrongKeyRefAndTampering() throws {
    let key = try notificationKey()
    #expect(throws: (any Error).self) {
      try NotificationCrypto.open(box: encryptedBox, ref: encryptedRef, key: SymmetricKey(size: .bits256))
    }
    #expect(throws: (any Error).self) {
      try NotificationCrypto.open(box: encryptedBox, ref: "12345678-1234-1234-1234-123456789abd", key: key)
    }
    var tampered = try #require(Data(base64Encoded: encryptedBox))
    tampered[tampered.count - 1] ^= 1
    #expect(throws: (any Error).self) {
      try NotificationCrypto.open(box: tampered.base64EncodedString(), ref: encryptedRef, key: key)
    }
    for box in ["", "not base64", Data(repeating: 0, count: 27).base64EncodedString(), String(repeating: "A", count: 3604)] {
      #expect(throws: (any Error).self) { try NotificationCrypto.open(box: box, ref: encryptedRef, key: key) }
    }
    #expect(throws: (any Error).self) { try NotificationCrypto.validate(ref: encryptedRef.uppercased()) }
  }

  @Test func notificationBoxLimitCountsDecodedBytes() throws {
    let key = try notificationKey()
    var payload = NotificationCrypto.Payload(title: "Ready", body: "x", sessionID: "ses_limit", status: "succeeded")
    let overhead = try JSONEncoder().encode(payload).count - 1
    payload.body = String(repeating: "x", count: 2700 - 28 - overhead)
    let aad = Data("\(NotificationCrypto.context):\(encryptedRef)".utf8)
    let sealed = try AES.GCM.seal(JSONEncoder().encode(payload), using: key, authenticating: aad)
    let bytes = try #require(sealed.combined)
    #expect(bytes.count == 2700)
    #expect(bytes.base64EncodedString().utf8.count == 3600)
    #expect(try NotificationCrypto.open(box: bytes.base64EncodedString(), ref: encryptedRef, key: key) == payload)
    payload.body += "x"
    let oversized = try AES.GCM.seal(JSONEncoder().encode(payload), using: key, authenticating: aad)
    let box = try #require(oversized.combined).base64EncodedString()
    #expect(throws: (any Error).self) { try NotificationCrypto.open(box: box, ref: encryptedRef, key: key) }
  }

  @Test func onlyAuthenticatedFieldsRenderAndTheEnvelopeStaysEncrypted() throws {
    let original = UNMutableNotificationContent()
    original.title = "Untrusted title"
    original.threadIdentifier = "untrusted thread"
    original.badge = 99
    original.userInfo = [
      "opencode": ["v": 2, "ref": encryptedRef, "box": encryptedBox, "sessionID": "ses_forged", "status": "failed"],
      "opencode-share": ["sessionID": "ses_forged"],
    ]
    let key = try notificationKey()
    let verified = try #require(NotificationContent.verifiedPayload(in: original.userInfo, sharedKey: { _ in key }))
    #expect(verified.ref == encryptedRef)
    #expect(verified.payload.sessionID == "ses_interop")
    let content = NotificationContent.content(original, verified: verified)
    #expect(content.title == "Ready ✓")
    #expect(content.body == "A private result.")
    #expect(content.threadIdentifier == "\(encryptedRef):ses_interop")
    #expect(content.badge == nil)
    #expect(content.userInfo["opencode-share"] == nil)
    let envelope = try #require(content.userInfo["opencode"] as? [String: Any])
    #expect(Set(envelope.keys) == ["v", "ref", "box"])
    #expect(envelope["box"] as? String == encryptedBox)
    #expect(NotificationContent.verifiedPayload(in: content.userInfo, sharedKey: { _ in key })?.payload == verified.payload)
  }

  @Test func unavailableKeysMissingBoxesAndTimeoutStayGeneric() throws {
    let original = UNMutableNotificationContent()
    original.title = "Unverified title"
    original.badge = 99
    original.userInfo = ["opencode": ["v": 2, "ref": encryptedRef, "box": encryptedBox, "sessionID": "ses_forged"]]
    let blocked = NotificationContent.verifiedPayload(in: original.userInfo, sharedKey: { _ in
      throw NotificationKeyStore.Failure.missingKey
    })
    #expect(blocked == nil)
    // The same fallback is delivered on timeout; the app can retry the box later.
    let fallback = NotificationContent.content(original, verified: blocked)
    #expect(fallback.title == "OpenCode")
    #expect(fallback.body == "New activity")
    #expect(fallback.threadIdentifier.isEmpty)
    #expect(fallback.badge == nil)
    let envelope = try #require(fallback.userInfo["opencode"] as? [String: Any])
    #expect(envelope["sessionID"] == nil)
    #expect(envelope["box"] as? String == encryptedBox)
    let key = try notificationKey()
    #expect(NotificationContent.verifiedPayload(in: ["opencode": ["v": 2, "ref": encryptedRef, "sessionID": "ses_forged"]], sharedKey: { _ in key }) == nil)
  }

  @Test func notificationKeysAreReadOnceUntilTheKeyChanges() {
    let cache = NotificationKeyCache()
    var loads = 0
    func key() -> SymmetricKey {
      cache.key(ref: encryptedRef) {
        loads += 1
        return SymmetricKey(data: Data(repeating: UInt8(loads), count: 32))
      }
    }
    let first = key()
    #expect(key() == first)
    #expect(loads == 1)
    cache.invalidate(ref: encryptedRef)
    #expect(key() != first)
    #expect(loads == 2)
    // A read that overlaps a rewrite may hold the old key, so it isn't kept.
    let stale = cache.key(ref: encryptedRef + "x") {
      cache.invalidate(ref: encryptedRef + "x")
      return first
    }
    #expect(stale == first)
    let fresh = cache.key(ref: encryptedRef + "x") { SymmetricKey(size: .bits256) }
    #expect(fresh != first)
  }

  @Test func clearingReadsTheVerifiedThreadWithoutTheKeychain() throws {
    func content(thread: String, ref: String? = nil) -> UNMutableNotificationContent {
      let content = UNMutableNotificationContent()
      content.threadIdentifier = thread
      content.userInfo = ["opencode": ["v": 2, "ref": ref ?? encryptedRef, "box": encryptedBox]]
      return content
    }
    let verified = content(thread: "\(encryptedRef):ses_interop")
    #expect(NotificationContent.threadSessionID(of: verified) == "ses_interop")
    #expect(DeliveredNotifications.sessionID(of: verified) == "ses_interop")
    #expect(!DeliveredNotifications.isNeedsInput(verified))
    // Only a thread the extension wrote for this envelope's ref counts.
    #expect(NotificationContent.threadSessionID(of: content(thread: "ses_interop")) == nil)
    #expect(NotificationContent.threadSessionID(of: content(thread: "12345678-1234-1234-1234-123456789abd:ses_interop")) == nil)
    #expect(NotificationContent.threadSessionID(of: content(thread: "\(encryptedRef):not-a-session")) == nil)
    #expect(NotificationContent.threadSessionID(of: content(thread: "\(encryptedRef):")) == nil)
    let v1 = UNMutableNotificationContent()
    v1.threadIdentifier = "\(encryptedRef):ses_interop"
    v1.userInfo = ["opencode": ["sessionID": "ses_v1"]]
    #expect(NotificationContent.threadSessionID(of: v1) == nil)
    #expect(DeliveredNotifications.sessionID(of: v1) == "ses_v1")
  }

  func ledger() -> AppBadgeLedger {
    AppBadgeLedger(serverKey: "0123456789ab", ref: "ref", sessionIDs: ["a"], mutedSessionIDs: ["m"], viewingSessionIDs: ["v"])
  }

  @Test func aPushCountsItsSessionOnce() {
    var ledger = ledger()
    #expect(ledger.badge(afterPushFor: "b", ref: "ref") == 2)
    #expect(ledger.badge(afterPushFor: "b", ref: "ref") == 2)
    #expect(ledger.badge(afterPushFor: "a", ref: "ref") == 2, "Already counted")
    #expect(ledger.sessionIDs == ["a", "b"])
  }

  @Test func pushesThatDontCountLeaveTheBadge() {
    var ledger = ledger()
    #expect(ledger.badge(afterPushFor: "b", ref: "another server") == nil)
    #expect(ledger.badge(afterPushFor: "m", ref: "ref") == nil, "Muted")
    #expect(ledger.badge(afterPushFor: "v", ref: "ref") == nil, "On screen")
    ledger.ref = nil
    #expect(ledger.badge(afterPushFor: "b", ref: "ref") == nil, "No ref minted yet")
    #expect(ledger.sessionIDs == ["a"])
  }

  // MARK: Storage

  func defaults() -> UserDefaults {
    let name = "app-badge-tests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
  }

  @Test func theLedgerIsSavedUnderAHashOnly() throws {
    let defaults = defaults()
    let persistenceID = "kit|http://192.168.1.20:4096|https://box.tailnet.ts.net"
    var ledger = ledger()
    ledger.serverKey = AppBadgeLedger.serverKey(for: persistenceID)
    ledger.save(to: defaults)
    let stored = try #require(defaults.data(forKey: AppBadgeLedger.key))
    let text = String(decoding: stored, as: UTF8.self)
    #expect(!text.contains("kit|") && !text.contains("192.168") && !text.contains("tailnet"))
    #expect(AppBadgeLedger.load(from: defaults) == ledger)

    // A plaintext key is never written.
    var plaintext = ledger
    plaintext.serverKey = persistenceID
    AppBadgeLedger.remove(from: defaults)
    plaintext.save(to: defaults)
    #expect(defaults.data(forKey: AppBadgeLedger.key) == nil)
  }

  @Test func aLedgerLeftWithAPlaintextKeyIsRemovedOnLoad() throws {
    let defaults = defaults()
    var legacy = ledger()
    legacy.serverKey = "kit|http://192.168.1.20:4096"
    defaults.set(try JSONEncoder().encode(legacy), forKey: AppBadgeLedger.key)
    #expect(AppBadgeLedger.load(from: defaults) == nil)
    #expect(defaults.data(forKey: AppBadgeLedger.key) == nil, "Migrated by clearing")
  }

  @Test func withoutAnAppGroupTheLedgerIsNeitherReadNorWritten() {
    // An unsigned simulator build (lab-compare's default) has no App Group.
    #expect(AppBadgeLedger.groupDefaults(groupAvailable: false) == nil)
    #expect(AppBadgeLedger.groupDefaults(groupAvailable: true) != nil)
    ledger().save(to: nil)
    AppBadgeLedger.remove(from: nil)
    #expect(AppBadgeLedger.load(from: nil) == nil)
  }

  // MARK: Refs

  @Test func aServersRefIsMadeOnceAndKept() {
    var saved = SessionNotifications.Saved()
    let first = saved.ref(for: "server")
    #expect(saved.refs["server"] == first, "Saved as soon as it's made, before any relay registration")
    #expect(saved.ref(for: "server") == first, "The callback minted later seals the same one")
    #expect(saved.ref(for: "other") != first)
    #expect(UUID(uuidString: first) != nil)
  }

  // MARK: Permission

  @Test func badgesAreAddedOnlyToAFullGrantWithoutThem() {
    #expect(BadgeAuthorization.needsBadge(status: .authorized, badge: .notSupported))
    #expect(!BadgeAuthorization.needsBadge(status: .authorized, badge: .disabled), "Turned off by the person")
    #expect(!BadgeAuthorization.needsBadge(status: .authorized, badge: .enabled))
    #expect(!BadgeAuthorization.needsBadge(status: .notDetermined, badge: .notSupported))
    #expect(!BadgeAuthorization.needsBadge(status: .denied, badge: .notSupported))
    #expect(!BadgeAuthorization.needsBadge(status: .provisional, badge: .notSupported))
  }

  @Test func aPermissionGrantedLaterInTheSameRunStillGetsBadges() async {
    let status = LockIsolated(UNAuthorizationStatus.notDetermined)
    let checks = LockIsolated(0)
    let requests = LockIsolated(0)
    let authorization = BadgeAuthorization(
      settings: {
        checks.withValue { $0 += 1 }
        return (status.value, .notSupported)
      },
      request: { requests.withValue { $0 += 1 } }
    )
    await authorization.include()
    #expect(requests.value == 0, "Nothing to add to yet")
    await authorization.include()
    #expect(checks.value == 1, "Remembered for the run: a badge update never asks again")

    status.setValue(.authorized)
    authorization.refresh()
    await authorization.include()
    #expect(checks.value == 2, "Looked again")
    #expect(requests.value == 1)
  }

  @Test func badgeUpdatesDontAskTheNotificationCenterEachTime() async {
    let checks = LockIsolated(0)
    let authorization = BadgeAuthorization(
      settings: {
        checks.withValue { $0 += 1 }
        return (.authorized, .enabled)
      },
      request: {}
    )
    for _ in 0..<20 { await authorization.include() }
    #expect(checks.value == 1)
    authorization.refresh()
    await authorization.include()
    #expect(checks.value == 2)
  }

  @Test func callsWhileOneRunsShareIt() async {
    let gate = AsyncStream<Void>.makeStream()
    let checks = LockIsolated(0)
    let authorization = BadgeAuthorization(
      settings: {
        checks.withValue { $0 += 1 }
        for await _ in gate.stream { break }
        return (.authorized, .enabled)
      },
      request: {}
    )
    let first = Task { await authorization.include() }
    let second = Task { await authorization.include() }
    while checks.value == 0 { await Task.yield() }
    for _ in 0..<20 { await Task.yield() }
    gate.continuation.yield()
    gate.continuation.finish()
    await first.value
    await second.value
    #expect(checks.value == 1)
  }

  // MARK: Forgetting an identity

  @Test func removingTheServerForgetsItsBadge() async {
    let saved = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "")
    let forgotten = LockIsolated<[String]>([])
    var initialState = AppFeature.State()
    initialState.$savedServers.withLock { $0 = [saved] }
    let store = TestStore(initialState: initialState) { AppFeature() } withDependencies: {
      $0.appIconBadge = .init(publish: { _, _ in }, forget: { key in forgotten.withValue { $0.append(key) } })
    }
    store.exhaustivity = .off
    await store.send(.serverDeleted(saved))
    await store.finish()
    #expect(forgotten.value == [saved.persistenceID])
  }

  struct Forgotten {
    let badges = LockIsolated<[String]>([])
    let notifications = LockIsolated<[String]>([])
    let system = LockIsolated<[String]>([])
  }

  func forgetting(_ forgotten: Forgotten) -> (inout DependencyValues) -> Void {
    { values in
      values.appIconBadge = .init(publish: { _, _ in }, forget: { id in forgotten.badges.withValue { $0.append(id) } })
      values.sessionNotifications.forget = { id in forgotten.notifications.withValue { $0.append(id) } }
      values.systemIntegration.removeServer = { key in forgotten.system.withValue { $0.append(key) } }
    }
  }

  @Test func rePairingForgetsTheOldIdentityEvenWhenItsSessionsFailToLoad() async {
    let old = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "old")
    let repaired = OpenCodeServer(url: old.url, username: "kit", password: "new")
    let forgotten = Forgotten()
    var initialState = AppFeature.State()
    initialState.load(repaired)
    initialState.$savedServers.withLock { $0 = [old] }
    let store = TestStore(initialState: initialState) { AppFeature() } withDependencies: {
      forgetting(forgotten)(&$0)
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Sessions unavailable") }
    }
    store.exhaustivity = .off
    await store.send(.connectButtonTapped)
    await store.receive(\.healthResponse)
    await store.receive(\.homeResponse)
    await store.finish()
    #expect(store.state.savedServers == [repaired])
    #expect(forgotten.badges.value == [old.persistenceID])
    #expect(forgotten.notifications.value == [old.persistenceID])
    #expect(forgotten.system.value == [ShareConversation.serverKey(for: old.persistenceID)])
  }

  func makeEditedServerStore(
    _ original: OpenCodeServer,
    forgotten: Forgotten,
    homeSnapshot: @escaping @Sendable (OpenCodeServer) async throws(OpenCodeClientError) -> OpenCodeHomeSnapshot
  ) -> TestStoreOf<AppFeature> {
    let state = AppFeature.State()
    state.$savedServer.withLock { $0 = original }
    state.$savedServers.withLock { $0 = [original] }
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      forgetting(forgotten)(&$0)
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = homeSnapshot
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  @Test func anEditSavedUnderANewIdentityForgetsTheOldOne() async {
    let original = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "secret")
    let forgotten = Forgotten()
    let store = makeEditedServerStore(original, forgotten: forgotten) { _ in
      .init(projects: [], sessions: [], activeSessionIDs: [])
    }
    await store.send(.editServerTapped(original))
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed("https://box.tailnet.ts.net:4096")))
    await store.send(.connectButtonTapped)
    await store.receive(\.healthResponse)
    await store.receive(\.homeResponse)
    #expect(store.state.savedServer?.persistenceID != original.persistenceID)
    #expect(forgotten.badges.value == [original.persistenceID])
    #expect(forgotten.notifications.value == [original.persistenceID])
  }

  @Test func anEditWhoseSessionsFailKeepsTheOriginalsState() async {
    let original = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "secret")
    let forgotten = Forgotten()
    let store = makeEditedServerStore(original, forgotten: forgotten) { _ throws(OpenCodeClientError) in
      throw OpenCodeClientError(message: "Sessions unavailable")
    }
    await store.send(.editServerTapped(original))
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed("https://box.tailnet.ts.net:4096")))
    await store.send(.connectButtonTapped)
    await store.receive(\.healthResponse)
    await store.receive(\.homeResponse)
    await store.finish()
    // The original is still the saved server under its own identity.
    #expect(store.state.savedServer == original)
    #expect(forgotten.badges.value.isEmpty)
    #expect(forgotten.notifications.value.isEmpty)
  }
}
