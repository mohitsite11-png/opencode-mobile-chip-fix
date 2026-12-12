import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct HomeChildFeatureTests {
  private let server = OpenCodeServer(url: "https://home.example", username: "", password: "")

  /// Automatic also asks the connected server's voice models, so a call
  /// knows before it starts whether the server or this iPhone takes it.
  @Test func settingsChecksSupportForItsScopedServer() async {
    @Shared(.serverVoiceSupportByServer) var support: [String: ServerVoiceSupport]
    @Shared(.voiceModelsByServer) var models: [String: ServerVoiceModelsAnswer]
    defer {
      $support.withLock { $0 = [:] }
      $models.withLock { $0 = [:] }
    }
    let server = server
    let gptLive = ServerVoiceModel(model: "gpt-live-1", provider: "openai", available: true)
    let store = TestStore(initialState: HomeSettingsFeature.State(server: server)) {
      HomeSettingsFeature()
    } withDependencies: {
      $0.serverVoice.models = { requested in
        #expect(requested == server)
        return [gptLive]
      }
      $0.serverVoice.checkSupport = { requested in
        #expect(requested == server)
        return .supported
      }
    }
    await store.send(.checkServerVoiceSupport)
    await store.receive(.voiceModelsLoaded(serverID: server.persistenceID, asked: 0, .listed([gptLive])))
    await store.receive(.serverVoiceSupportLoaded(serverID: server.persistenceID, .supported))
    #expect(support[server.persistenceID] == .supported)
    #expect(models[server.persistenceID] == .listed([gptLive]))
    await store.finish()
  }

  @Test(arguments: [NotificationPermission.enabled, .disabled, .notDetermined])
  func notificationPermissionDecisionIsOwnedByChild(_ permission: NotificationPermission) async {
    var state = HomeNotificationsFeature.State(server: server)
    state.status.notificationPermission = .notDetermined
    let prepared = LockIsolated<[OpenCodeServer]>([])
    let store = TestStore(initialState: state) { HomeNotificationsFeature() } withDependencies: {
      $0.notificationPermission.request = { permission }
      $0.sessionNotifications.prepare = { server in prepared.withValue { $0.append(server) } }
    }
    await store.send(.enableNotificationsTapped) { $0.status.isRequestingNotifications = true }
    await store.receive(.notificationPermissionRequested(permission)) {
      $0.status.isRequestingNotifications = false
      if permission == .notDetermined {
        $0.status.notificationSetupError = "Couldn’t request permission. Try again."
      }
    }
    if permission == .notDetermined {
      await store.receive(.notificationPermissionLoaded(permission))
    } else {
      await store.receive(.notificationPermissionLoaded(permission)) {
        $0.status.notificationPermission = permission
      }
    }
    await store.finish()
    #expect(prepared.value == (permission == .enabled ? [server] : []))
  }

  @Test func notificationPluginCheckCancelsThePreviousRead() async {
    let clock = TestClock()
    let calls = LockIsolated(0)
    let store = TestStore(initialState: HomeNotificationsFeature.State(server: server)) {
      HomeNotificationsFeature()
    } withDependencies: {
      $0.openCodeClient.notifyPluginStatus = { _ throws(OpenCodeClientError) in
        let call = calls.withValue { $0 += 1; return $0 }
        do {
          try await clock.sleep(for: .seconds(call == 1 ? 2 : 1))
        } catch {
          throw OpenCodeClientError(message: "Cancelled")
        }
        return call == 1 ? .missing : .active
      }
    }
    await store.send(.notifyPluginCheckRequested) { $0.status.notifyPlugin = .checking }
    await store.send(.notifyPluginCheckRequested)
    await clock.advance(by: .seconds(1))
    await store.receive(.notifyPluginChecked(.active)) { $0.status.notifyPlugin = .checked(.active) }
    await clock.advance(by: .seconds(1))
    await store.finish()
    #expect(calls.value == 2)
  }

  @Test func connectionRetriesReplaceThePreviousTimerWithoutDisconnecting() async {
    let clock = TestClock()
    var state = HomeConnectionFeature.State(server: server)
    state.isEventStreamLive = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = clock
    }
    await store.send(.snapshotFailed) { $0.snapshotFailures = 1 }
    await store.send(.snapshotFailed) { $0.snapshotFailures = 2 }
    await clock.advance(by: .seconds(1))
    await clock.advance(by: .seconds(1))
    await store.receive(.snapshotRetryRequested)
    await store.finish()
    #expect(store.state.isConnected)
    #expect(store.state.isEventStreamLive)
  }

  @Test func connectionLossKeepsOneLastKnownDeadlineAcrossRepeatedFailures() async {
    let clock = TestClock()
    let now = Date(timeIntervalSince1970: 100)
    var state = HomeConnectionFeature.State(server: server)
    state.isEventStreamLive = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.homeSnapshotDate = .constant(now)
    }
    await store.send(.connectionLost) {
      $0.connectionStatus = .reconnecting
      $0.isEventStreamLive = false
      $0.lastKnownActivityDeadline = now.addingTimeInterval(HomeFeature.lastKnownActivityLifetime)
      $0.isRecovering = true
      $0.recoveryFailures = 1
    }
    // A second failure inside the grace stays Reconnecting.
    await store.send(.connectionLost) { $0.recoveryFailures = 2 }
    await clock.advance(by: .seconds(2.5))
    await store.receive(.reconnectingGraceElapsed) { $0.showsRecovery = true }
    await clock.advance(by: .seconds(9.5))
    await store.receive(.offlineGraceElapsed(pathDown: false)) {
      $0.connectionStatus = .disconnected
      $0.isRecovering = false
      $0.showsRecovery = false
      $0.recoveryFailures = 0
    }
    await clock.advance(by: .seconds(HomeFeature.lastKnownActivityLifetime - 12))
    await store.receive(.lastKnownActivityExpired) { $0.lastKnownActivityDeadline = nil }
    await store.finish()
  }

  @Test func backgroundingAnOutageCancelsTheChildStream() async {
    let clock = TestClock()
    let subscriptions = LockIsolated(0)
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    state.connectionStatus = .disconnected
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.events = { _ in
        subscriptions.withValue { $0 += 1 }
        return AsyncThrowingStream { $0.finish(throwing: URLError(.cannotConnectToHost)) }
      }
      $0.backgroundTime.hold = { _, _ in Issue.record("An outage must not hold background time") }
    }
    await store.send(.networkRerouted)
    await store.receive(.connectionLost)
    await store.send(.sceneEnteredBackground) { $0.isInBackground = true }
    await clock.advance(by: .seconds(120))
    await store.finish()
    #expect(subscriptions.value == 1)
  }

  @Test func rejectedCredentialsDoNotRestartTheChildStream() async {
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    state.isEventStreamLive = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() }
    await store.send(.eventStreamFailed(.init(message: "Sign-in failed", statusCode: 401))) {
      $0.connectionErrorMessage = "Sign-in failed"
      $0.credentialsRejected = true
      $0.connectionStatus = .disconnected
      $0.isEventStreamLive = false
    }
    await store.send(.networkRerouted)
    await store.send(.retryConnectionTapped)
    await store.finish()
  }

  /// Only a 401 is a credential problem; any other failure leaves Try Again
  /// working, and a later 401 still stops the stream.
  @Test func otherStreamFailuresStillRetry() async {
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    state.isEventStreamLive = true
    let subscriptions = LockIsolated(0)
    let rejected = OpenCodeClientError(message: "Sign-in failed", statusCode: 401)
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.openCodeClient.events = { _ in
        subscriptions.withValue { $0 += 1 }
        return AsyncThrowingStream {
          $0.yield(.connected)
          $0.finish(throwing: rejected)
        }
      }
    }
    await store.send(.eventStreamFailed(.init(message: "The server had a problem", statusCode: 500))) {
      $0.connectionErrorMessage = "The server had a problem"
      $0.connectionStatus = .disconnected
      $0.isEventStreamLive = false
    }
    // Try Again shows Reconnecting at once: the person asked.
    await store.send(.retryConnectionTapped) {
      $0.connectionStatus = .reconnecting
      $0.showsRecovery = true
      $0.isRecovering = true
    }
    await store.receive(.serverConnected(server)) {
      $0.connectionErrorMessage = nil
      $0.hasConnected = true
      $0.isEventStreamLive = true
      $0.showsRecovery = false
      $0.isRecovering = false
    }
    await store.receive(.eventStreamFailed(rejected)) {
      $0.connectionErrorMessage = "Sign-in failed"
      $0.credentialsRejected = true
      $0.connectionStatus = .disconnected
      $0.isEventStreamLive = false
    }
    await store.send(.retryConnectionTapped)
    await store.finish()
    #expect(subscriptions.value == 1)
  }

  @Test func reconnectingClearsRejectedCredentials() async {
    var state = HomeConnectionFeature.State(server: server)
    state.connectionStatus = .disconnected
    state.connectionErrorMessage = "Sign-in failed"
    state.credentialsRejected = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() }
    await store.send(.serverConnected(server)) {
      $0.connectionStatus = .reconnecting
      $0.connectionErrorMessage = nil
      $0.credentialsRejected = false
      $0.hasConnected = true
      $0.isEventStreamLive = true
    }
  }

  @Test func overflowResubscribesAndEmitsConnectedAgain() async {
    let clock = TestClock()
    let subscriptions = LockIsolated(0)
    let second = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
    let now = Date(timeIntervalSince1970: 100)
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.homeSnapshotDate = .constant(now)
      $0.openCodeClient.events = { _ in
        if subscriptions.withValue({ $0 += 1; return $0 }) > 1 { return second.stream }
        let first = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        first.continuation.yieldRecoverably(.connected)
        first.continuation.yieldRecoverably(.connected)
        return first.stream
      }
    }
    await store.send(.networkRerouted)
    await store.receive(.serverConnected(server)) {
      $0.hasConnected = true
      $0.isEventStreamLive = true
    }
    await store.receive(.connectionLost) {
      $0.connectionStatus = .reconnecting
      $0.isEventStreamLive = false
      $0.lastKnownActivityDeadline = now.addingTimeInterval(HomeFeature.lastKnownActivityLifetime)
      $0.isRecovering = true
      $0.recoveryFailures = 1
    }
    await clock.advance(by: .seconds(1))
    second.continuation.yield(.connected)
    await store.receive(.serverConnected(server)) {
      $0.isEventStreamLive = true
      $0.isRecovering = false
      $0.recoveryFailures = 0
    }
    #expect(subscriptions.value == 2)
    await store.send(.connectionLost) {
      $0.isEventStreamLive = false
      $0.isRecovering = true
      $0.recoveryFailures = 1
    }
    await store.send(.sceneEnteredBackground) {
      $0.isInBackground = true
      $0.isRecovering = false
      $0.recoveryFailures = 0
    }
    await clock.advance(by: .seconds(HomeFeature.lastKnownActivityLifetime))
    await store.receive(.lastKnownActivityExpired) { $0.lastKnownActivityDeadline = nil }
    await store.finish()
  }
}
