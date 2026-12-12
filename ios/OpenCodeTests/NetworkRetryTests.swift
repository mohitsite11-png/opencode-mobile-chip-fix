import ComposableArchitecture
import Foundation
import Synchronization
import Testing
@testable import OpenCode

/// A clock whose sleeps return at once, advancing its time and recording
/// each wait, so a test can read the schedule a retry loop chose.
nonisolated final class ScriptedClock: Clock, @unchecked Sendable {
  struct Instant: InstantProtocol {
    var offset: Swift.Duration
    func advanced(by duration: Swift.Duration) -> Self { Self(offset: offset + duration) }
    func duration(to other: Self) -> Swift.Duration { other.offset - offset }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.offset < rhs.offset }
  }

  private let state = Mutex<(now: Swift.Duration, sleeps: [Swift.Duration])>((.zero, []))
  /// Sleeps longer than this never end on their own (only by cancellation),
  /// so a race against them goes to the other side.
  private let holdsSleepsLongerThan: Swift.Duration?

  init(holdsSleepsLongerThan: Swift.Duration? = nil) {
    self.holdsSleepsLongerThan = holdsSleepsLongerThan
  }

  var now: Instant { Instant(offset: state.withLock { $0.now }) }
  var minimumResolution: Swift.Duration { .zero }
  var sleeps: [Swift.Duration] { state.withLock { $0.sleeps } }

  /// Time passing inside an attempt (a request that takes a while to fail).
  func advance(by duration: Swift.Duration) { state.withLock { $0.now += duration } }

  func sleep(until deadline: Instant, tolerance: Swift.Duration?) async throws {
    try Task.checkCancellation()
    if let limit = holdsSleepsLongerThan, deadline.offset - state.withLock({ $0.now }) > limit {
      while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
      throw CancellationError()
    }
    state.withLock { state in
      state.sleeps.append(max(.zero, deadline.offset - state.now))
      state.now = max(state.now, deadline.offset)
    }
  }
}

enum RetryScopeProbe: Equatable {
  case start, next
}

@Suite struct NetworkCorrelationTests {
  @Test func retriesKeepOperationButNotTaskIdentity() async throws {
    let identities = Mutex<[NetworkRetry.Correlation]>([])
    let requests = Mutex<[String]>([])
    let _: Int = try await NetworkRetry.run(
      .request, idempotency: .idempotent, clock: ScriptedClock(),
      environment: .online(unit: 0)
    ) { attempt throws(OpenCodeClientError) in
      let identity = NetworkRetry.correlation!
      identities.withLock { $0.append(identity) }
      var request = URLRequest(url: URL(string: "https://example.invalid/api/info")!)
      identity.identify(&request, requestID: UUID().uuidString)
      requests.withLock { $0.append(request.value(forHTTPHeaderField: "X-OpenCode-Req")!) }
      #expect(request.value(forHTTPHeaderField: "X-OpenCode-Attempt") == String(attempt))
      if attempt < 3 { throw .unreachable(.notSent) }
      return attempt
    }
    let values = identities.withLock { $0 }
    #expect(Set(values.map(\.operationID)).count == 1)
    #expect(UUID(uuidString: values[0].operationID) != nil)
    #expect(values.map(\.attempt) == [1, 2, 3])
    #expect(Set(requests.withLock { $0 }).count == 3)
    #expect(NetworkRetry.correlation == nil)
  }

  @Test func onceInheritsOwnerButIndependentCallsAndEscapedWorkDoNot() async throws {
    let parent = NetworkRetry.Correlation(attempt: 4)
    try await NetworkRetry.$correlation.withValue(parent) {
      let _: Int = try await NetworkRetry.run(.once, idempotency: .idempotent) { _ in
        #expect(NetworkRetry.correlation == parent)
        NetworkRetry.outsideScope { #expect(NetworkRetry.correlation == nil) }
        return 1
      }
    }
    let first = try await NetworkRetry.run(.once, idempotency: .idempotent) { _ in NetworkRetry.correlation! }
    let second = try await NetworkRetry.run(.once, idempotency: .idempotent) { _ in NetworkRetry.correlation! }
    #expect(first.operationID != second.operationID)
    #expect(first.attempt == 1 && second.attempt == 1)
  }
}

@Suite struct RetryPolicyTests {
  private let notSent = OpenCodeClientError.unreachable(.notSent)
  private let lost = OpenCodeClientError.unreachable(.interrupted)

  @Test func ceilingsDoubleFromTheBaseUpToTheCap() {
    let policy = RetryPolicy.request
    #expect((1...6).map { policy.ceiling(beforeRetry: $0) } == [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(8), .seconds(8)])
    #expect(RetryPolicy.sessionWait.ceiling(beforeRetry: 30) == .seconds(16))
    #expect(RetryPolicy.once.ceiling(beforeRetry: 1) == .zero)
  }

  @Test(arguments: 1...8)
  func jitterStaysBetweenHalfTheCeilingAndTheCeiling(retry: Int) {
    let policy = RetryPolicy.request
    let ceiling = policy.ceiling(beforeRetry: retry)
    #expect(policy.delay(beforeRetry: retry, unit: 0) == ceiling / 2)
    #expect(policy.delay(beforeRetry: retry, unit: 0.999_999) <= ceiling)
    for _ in 0..<200 {
      let delay = policy.delay(beforeRetry: retry, unit: Double.random(in: 0..<1))
      #expect(delay >= ceiling / 2 && delay <= ceiling)
    }
    // Out-of-range randomness is clamped, never a longer wait.
    #expect(policy.delay(beforeRetry: retry, unit: 7) == ceiling)
  }

  @Test func classifiesFailuresOnce() {
    // Connection failures and the retryable statuses pass for idempotent requests.
    for error in [notSent, lost, .unreachable(.timedOut)] + [408, 429, 502, 503, 504].map({ OpenCodeClientError(message: "", statusCode: $0) }) {
      #expect(error.retryVerdict(.idempotent) == .transient(retryAfter: nil), "\(error)")
    }
    // Validation, auth, missing routes, server bugs, and unreadable replies never do.
    for error in [400, 401, 403, 404, 409, 422, 500, 501].map({ OpenCodeClientError(message: "", statusCode: $0) })
      + [OpenCodeClientError(message: "The transcript does not match the current OpenCode V2 contract."), .uploadsUnsupported] {
      #expect(error.retryVerdict(.idempotent) == .permanent, "\(error)")
      #expect(error.retryVerdict(.unsafe) == .permanent, "\(error)")
    }
    // A request that isn't idempotent goes again only if the server can't have acted on it.
    #expect(notSent.retryVerdict(.unsafe) == .transient(retryAfter: nil))
    #expect(lost.retryVerdict(.unsafe) == .permanent)
    #expect(OpenCodeClientError.unreachable(.timedOut).retryVerdict(.unsafe) == .permanent)
    #expect(OpenCodeClientError(message: "", statusCode: 503).retryVerdict(.unsafe) == .transient(retryAfter: nil))
    #expect(OpenCodeClientError(message: "", statusCode: 502).retryVerdict(.unsafe) == .permanent)
    #expect(OpenCodeClientError(message: "", statusCode: 429, retryAfter: 2.5).retryVerdict(.unsafe) == .transient(retryAfter: .milliseconds(2500)))
  }

  @Test func mapsURLErrorsByWhetherTheRequestCouldHaveArrived() {
    #expect(TransportFailure(URLError(.notConnectedToInternet)) == .notSent)
    #expect(TransportFailure(URLError(.cannotConnectToHost)) == .notSent)
    #expect(TransportFailure(URLError(.cannotFindHost)) == .notSent)
    #expect(TransportFailure(URLError(.dnsLookupFailed)) == .notSent)
    #expect(TransportFailure(URLError(.networkConnectionLost)) == .interrupted)
    #expect(TransportFailure(URLError(.timedOut)) == .timedOut)
    #expect(TransportFailure(URLError(.cancelled)) == nil)
    #expect(TransportFailure(URLError(.serverCertificateUntrusted)) == nil)
    #expect(TransportFailure(URLError(.badURL)) == nil)
    #expect(TransportFailure(CancellationError()) == nil)
  }

  @Test func anATSRejectionOnlyBecomesTransientForAnAlreadyWorkingHTTPOrigin() throws {
    let contact = ServerContact()
    let url = try #require(URL(string: "http://100.64.0.1:4096/api/session/ses_1/prompt"))
    let ats = URLError(.appTransportSecurityRequiresSecureConnection)
    #expect(TransportFailure(ats) == nil)
    #expect(TransportFailure(ats, requestURL: url, contact: contact) == nil)
    // Hearing from the saved server alone (its stream or another address)
    // doesn't prove this exact origin was accepted by ATS.
    contact.heard(from: "server")
    contact.heard(from: "server", at: URL(string: "http://peer.ts.net:4096/api/info")!)
    contact.heard(from: "server", at: URL(string: "https://100.64.0.1:4096/api/info")!)
    contact.heard(from: "server", at: URL(string: "http://100.64.0.1:4097/api/info")!)
    #expect(TransportFailure(ats, requestURL: url, contact: contact) == nil)

    contact.heard(from: "server", at: URL(string: "http://100.64.0.1:4096/api/info")!)
    let failure = try #require(TransportFailure(ats, requestURL: url, contact: contact))
    #expect(failure == .interrupted)
    #expect(OpenCodeClientError.unreachable(failure).retryVerdict(.idempotent) == .transient(retryAfter: nil))
    #expect(OpenCodeClientError.unreachable(failure).retryVerdict(.unsafe) == .permanent,
            "A redirect might have followed a mutation: don't assume it never left")
    for code in [URLError.Code.cancelled, .serverCertificateUntrusted, .userAuthenticationRequired, .badURL] {
      #expect(TransportFailure(URLError(code), requestURL: url, contact: contact) == nil)
    }
    let https = try #require(URL(string: "https://100.64.0.1:4096/api/info"))
    #expect(TransportFailure(ats, requestURL: https, contact: contact) == nil)

    let redirect = URLError(.appTransportSecurityRequiresSecureConnection, userInfo: [
      NSURLErrorFailingURLErrorKey: URL(string: "http://public.example/redirect")!,
    ])
    #expect(TransportFailure(redirect, requestURL: url, contact: contact) == nil)
    let sameOrigin = URLError(.appTransportSecurityRequiresSecureConnection, userInfo: [
      NSURLErrorFailingURLStringErrorKey: url.absoluteString,
    ])
    #expect(TransportFailure(sameOrigin, requestURL: url, contact: contact) == .interrupted)
  }

  /// A request the system tore down while the app was suspended can come
  /// back as a bare socket error. It used to be a permanent failure, so a
  /// send made just before leaving the app failed for good on return.
  @Test func mapsSocketErrorsLikeTheConnectionFailuresTheyAre() {
    func posix(_ code: POSIXErrorCode) -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(code.rawValue)) }
    #expect(TransportFailure(posix(.ECONNABORTED)) == .interrupted, "Software caused connection abort")
    #expect(TransportFailure(posix(.ECONNRESET)) == .interrupted)
    #expect(TransportFailure(posix(.ENOTCONN)) == .interrupted)
    #expect(TransportFailure(posix(.EPIPE)) == .interrupted)
    #expect(TransportFailure(posix(.ECONNREFUSED)) == .notSent)
    #expect(TransportFailure(posix(.ENETUNREACH)) == .notSent)
    #expect(TransportFailure(posix(.EHOSTUNREACH)) == .notSent)
    #expect(TransportFailure(posix(.ETIMEDOUT)) == .timedOut)
    #expect(TransportFailure(posix(.EACCES)) == nil)
    // CFNetwork shares URL loading's codes; other domains are read through
    // to the error underneath.
    #expect(TransportFailure(NSError(domain: "kCFErrorDomainCFNetwork", code: URLError.networkConnectionLost.rawValue)) == .interrupted)
    let wrapped = NSError(domain: "Network.NWError", code: 1, userInfo: [NSUnderlyingErrorKey: posix(.ECONNABORTED)])
    #expect(TransportFailure(wrapped) == .interrupted)
    #expect(TransportFailure(NSError(domain: "Network.NWError", code: 1)) == nil)
    #expect(TransportFailure(URLError(.requestBodyStreamExhausted)) == .interrupted)
    // A code that says nothing is read through to the socket error it wraps;
    // cancellation never is.
    let unknown = NSError(domain: NSURLErrorDomain, code: URLError.unknown.rawValue, userInfo: [NSUnderlyingErrorKey: posix(.ECONNRESET)])
    #expect(TransportFailure(unknown) == .interrupted)
    let cancelled = NSError(domain: NSURLErrorDomain, code: URLError.cancelled.rawValue, userInfo: [NSUnderlyingErrorKey: posix(.ECONNABORTED)])
    #expect(TransportFailure(cancelled) == nil)
  }

  /// Cloudflare's origin errors mean what 502 and 504 mean: the proxy
  /// couldn't get an answer from the server behind it.
  @Test func treatsCloudflaresOriginErrorsAsGatewayFailures() {
    for status in [520, 521, 522, 523, 524, 525, 526, 527, 530] {
      let error = OpenCodeClientError(message: "", statusCode: status)
      #expect(error.retryVerdict(.idempotent) == .transient(retryAfter: nil), "\(status)")
      #expect(error.retryVerdict(.unsafe) == .permanent, "\(status)")
      #expect(error.mayHaveReachedServer, "\(status)")
    }
    for status in [500, 528, 529, 531] {
      #expect(OpenCodeClientError(message: "", statusCode: status).retryVerdict(.idempotent) == .permanent, "\(status)")
    }
  }

  /// A send keeps trying for five minutes of failures, at most 15 s apart,
  /// where a request stops after five attempts.
  @Test func aSendKeepsTryingForItsWindow() {
    var backoff = RetryBackoff(.send)
    var elapsed = Duration.zero
    var waits: [Duration] = []
    while case let .retry(delay) = backoff.decide(.transient(retryAfter: nil), elapsed: elapsed, offline: false, unit: 1) {
      waits.append(delay)
      elapsed += delay
    }
    #expect(Array(waits.prefix(5)) == [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)])
    #expect(waits.allSatisfy { $0 <= .seconds(15) })
    #expect(waits.count > 20, "Far more than a request's five attempts")
    #expect(elapsed > .seconds(285) && elapsed <= .seconds(300))
    // A failure that sending again can't fix still ends it at once.
    var fresh = RetryBackoff(.send)
    #expect(fresh.decide(.permanent, elapsed: .zero, offline: false, unit: 0) == .giveUp)
    // Offline, it waits for the network with what's left of the window.
    #expect(fresh.decide(.transient(retryAfter: nil), elapsed: .seconds(100), offline: true, unit: 0) == .waitForNetwork(upTo: .seconds(200)))
  }

  @Test func succeedsAfterTransientFailures() async throws {
    let clock = ScriptedClock()
    let calls = Mutex(0)
    let value = try await NetworkRetry.run(.request, idempotency: .idempotent, clock: clock, environment: .online(unit: 0)) { attempt throws(OpenCodeClientError) in
      calls.withLock { $0 += 1 }
      if attempt < 3 { throw lost }
      return "ok"
    }
    #expect(value == "ok")
    #expect(calls.withLock { $0 } == 3)
    #expect(clock.sleeps == [.milliseconds(500), .seconds(1)])
  }

  @Test func exhaustsAfterFiveAttemptsAndReportsThem() async {
    let clock = ScriptedClock()
    let calls = Mutex(0)
    do {
      _ = try await NetworkRetry.run(.request, idempotency: .idempotent, clock: clock, environment: .online(unit: 1)) { _ throws(OpenCodeClientError) -> Int in
        calls.withLock { $0 += 1 }
        throw notSent
      }
      Issue.record("Expected the last error")
    } catch {
      #expect(error.message == OpenCodeClientError.unreachableMessage)
      #expect(error.attempts == 5)
      #expect(error.transport == .notSent)
    }
    #expect(calls.withLock { $0 } == 5)
    #expect(clock.sleeps == [.seconds(1), .seconds(2), .seconds(4), .seconds(8)])
  }

  @Test(arguments: [400, 401, 404, 409, 500])
  func permanentFailuresFailAtOnce(status: Int) async {
    let clock = ScriptedClock()
    let calls = Mutex(0)
    await #expect(throws: OpenCodeClientError.self) {
      try await NetworkRetry.run(.request, idempotency: .idempotent, clock: clock, environment: .online()) { _ throws(OpenCodeClientError) -> Int in
        calls.withLock { $0 += 1 }
        throw OpenCodeClientError(message: "HTTP \(status)", statusCode: status)
      }
    }
    #expect(calls.withLock { $0 } == 1)
    #expect(clock.sleeps.isEmpty)
  }

  @Test func anUnsafeRequestIsSentAgainOnlyWhenItNeverLeft() async {
    let clock = ScriptedClock()
    let calls = Mutex(0)
    await #expect(throws: OpenCodeClientError.self) {
      try await NetworkRetry.run(.request, idempotency: .unsafe, clock: clock, environment: .online()) { _ throws(OpenCodeClientError) -> Int in
        calls.withLock { $0 += 1 }
        throw lost
      }
    }
    #expect(calls.withLock { $0 } == 1, "A dropped connection may have delivered it")

    let retried = try? await NetworkRetry.run(.request, idempotency: .unsafe, clock: clock, environment: .online()) { attempt throws(OpenCodeClientError) in
      if attempt == 1 { throw notSent }
      return attempt
    }
    #expect(retried == 2)
  }

  @Test func honoursRetryAfter() async throws {
    let clock = ScriptedClock()
    _ = try await NetworkRetry.run(.request, idempotency: .idempotent, clock: clock, environment: .online(unit: 0)) { attempt throws(OpenCodeClientError) in
      if attempt == 1 { throw OpenCodeClientError(message: "Slow down", statusCode: 429, retryAfter: 3) }
      return attempt
    }
    #expect(clock.sleeps == [.seconds(3)], "Retry-After outranks a shorter backoff")

    // Asked to wait past the policy's patience: say so instead of waiting silently.
    let calls = Mutex(0)
    await #expect(throws: OpenCodeClientError.self) {
      try await NetworkRetry.run(.request, idempotency: .idempotent, clock: clock, environment: .online()) { _ throws(OpenCodeClientError) -> Int in
        calls.withLock { $0 += 1 }
        throw OpenCodeClientError(message: "Down for maintenance", statusCode: 503, retryAfter: 120)
      }
    }
    #expect(calls.withLock { $0 } == 1)
  }

  @Test func aConnectionFailureTriesAgainAsSoonAsTheServerAnswers() async throws {
    // The backoff's sleep never ends on its own: only the server answering
    // (another request, the event stream) lets the second attempt out.
    let clock = ScriptedClock(holdsSleepsLongerThan: .zero)
    let value = try await NetworkRetry.run(
      .request, idempotency: .idempotent, clock: clock, environment: .online(), reachable: {}
    ) { attempt throws(OpenCodeClientError) in
      if attempt == 1 { throw lost }
      return attempt
    }
    #expect(value == 2)
  }

  @Test func aStatusBackoffRunsItsCourseWhateverTheServerSays() async throws {
    let clock = ScriptedClock()
    let asked = Mutex(false)
    _ = try await NetworkRetry.run(
      .request, idempotency: .idempotent, clock: clock, environment: .online(unit: 0),
      reachable: { asked.withLock { $0 = true } }
    ) { attempt throws(OpenCodeClientError) in
      if attempt == 1 { throw OpenCodeClientError(message: "Busy", statusCode: 503) }
      return attempt
    }
    #expect(clock.sleeps == [.milliseconds(500)])
    #expect(!asked.withLock { $0 }, "A server that answered 503 is reachable already")
  }

  @Test func serverContactWakesOnlyThatServersWaiters() async {
    let contact = ServerContact()
    let woke = Mutex<[String]>([])
    let mine = contact.answers(from: "a")
    let other = contact.answers(from: "b")
    let waiters = Task {
      await withTaskGroup(of: Void.self) { group in
        group.addTask { for await _ in mine { woke.withLock { $0.append("a") }; return } }
        group.addTask { for await _ in other { woke.withLock { $0.append("b") }; return } }
        await group.next()
        group.cancelAll()
      }
    }
    contact.heard(from: "a")
    await waiters.value
    #expect(woke.withLock { $0 } == ["a"])
  }

  @Test func stopsAtTheRetryWindowEvenWithAttemptsLeft() async {
    let clock = ScriptedClock()
    let calls = Mutex(0)
    await #expect(throws: OpenCodeClientError.self) {
      try await NetworkRetry.run(.request, idempotency: .idempotent, clock: clock, environment: .online(unit: 1)) { _ throws(OpenCodeClientError) -> Int in
        calls.withLock { $0 += 1 }
        clock.advance(by: .seconds(10)) // Each attempt times out after 10 s.
        throw OpenCodeClientError.unreachable(.timedOut)
      }
    }
    // Failures at 10, 21, 33, and 47 s: the fourth is past 30 s after the first.
    #expect(calls.withLock { $0 } == 4)
    #expect(clock.sleeps == [.seconds(1), .seconds(2), .seconds(4)])
  }

  @Test func cancellationDuringBackoffEndsAtOnce() async {
    let clock = TestClock()
    let calls = Mutex(0)
    let failed = AsyncStream<Void>.makeStream()
    let task = Task {
      try await NetworkRetry.run(.request, idempotency: .idempotent, clock: clock, environment: .online()) { _ throws(OpenCodeClientError) -> Int in
        calls.withLock { $0 += 1 }
        failed.continuation.yield()
        throw lost
      }
    }
    for await _ in failed.stream { break }
    task.cancel()
    let result = await task.result
    #expect(throws: OpenCodeClientError.self) { try result.get() }
    #expect(calls.withLock { $0 } == 1, "No attempt after cancellation")
  }

  @Test func offlineFailuresWaitForTheNetworkWithoutSpendingAttempts() async {
    // The network comes back before the window's end.
    let clock = ScriptedClock(holdsSleepsLongerThan: .seconds(20))
    let offline = Mutex(3)
    let waits = Mutex(0)
    let environment = RetryEnvironment(
      random: { 0 },
      isOffline: { offline.withLock { $0 > 0 } },
      networkAvailable: {
        waits.withLock { $0 += 1 }
        offline.withLock { $0 -= 1 }
      }
    )
    let calls = Mutex(0)
    await #expect(throws: OpenCodeClientError.self) {
      try await NetworkRetry.run(.request, idempotency: .idempotent, clock: clock, environment: environment) { _ throws(OpenCodeClientError) -> Int in
        calls.withLock { $0 += 1 }
        throw notSent
      }
    }
    #expect(waits.withLock { $0 } == 3)
    #expect(calls.withLock { $0 } == 3 + 5, "Offline failures don't count toward the five attempts")
  }

  @Test func givesUpWhenTheNetworkStaysAwayPastTheWindow() async {
    let clock = ScriptedClock()
    let environment = RetryEnvironment(random: { 0 }, isOffline: { true }, networkAvailable: { await Self.never() })
    let calls = Mutex(0)
    await #expect(throws: OpenCodeClientError.self) {
      try await NetworkRetry.run(.request, idempotency: .idempotent, clock: clock, environment: environment) { _ throws(OpenCodeClientError) -> Int in
        calls.withLock { $0 += 1 }
        throw notSent
      }
    }
    #expect(calls.withLock { $0 } == 1)
    #expect(clock.sleeps == [.seconds(30)])
  }

  @Test func theStreamScheduleNeverEndsAndStartsOverAfterAConnection() {
    var backoff = RetryBackoff(.stream)
    let transient = RetryVerdict.transient(retryAfter: nil)
    let waits = (0..<10).map { _ in backoff.decide(transient, elapsed: .seconds(15), offline: false, unit: 1) }
    #expect(waits.first == .retry(after: .seconds(1)))
    #expect(waits.dropFirst().allSatisfy { $0 == .retry(after: .seconds(2)) })
    backoff.reset()
    #expect(backoff.decide(transient, elapsed: .zero, offline: false, unit: 1) == .retry(after: .seconds(1)))
    #expect(backoff.decide(transient, elapsed: .zero, offline: true, unit: 1) == .waitForNetwork(upTo: nil))
    backoff.reset()
    #expect(backoff.decide(transient, elapsed: .zero, offline: false, unit: 0) == .retry(after: .milliseconds(500)))
    #expect(backoff.decide(transient, elapsed: .seconds(15), offline: false, unit: 0) == .retry(after: .seconds(1)))
  }

  /// Fast for a handoff's worth of time, then doubling to five minutes, so
  /// a host that stays away isn't sent a packet every couple of seconds.
  @Test func streamBackoffSlowsAfterFifteenSecondsToFiveMinutesAndAConnectionResetsIt() async {
    let clock = TestClock()
    var schedule = RetrySchedule(.stream, clock: clock, environment: .online(unit: 1))
    let transient = RetryVerdict.transient(retryAfter: nil)
    #expect(schedule.next(after: transient)?.kind == .sleep(.seconds(1)))
    await clock.advance(by: .seconds(15))
    #expect(schedule.next(after: transient)?.kind == .sleep(.seconds(2)))
    await clock.advance(by: .seconds(1))
    for seconds in [4, 8, 16, 32, 64, 128, 256, 300, 300] {
      #expect(schedule.next(after: transient)?.kind == .sleep(.seconds(seconds)))
      await clock.advance(by: .seconds(seconds))
    }
    schedule.reset()
    #expect(schedule.next(after: transient)?.kind == .sleep(.seconds(1)))
    await clock.advance(by: .seconds(15))
    #expect(schedule.next(after: transient)?.kind == .sleep(.seconds(2)))
  }

  @Test func onceNeverRetries() async {
    let calls = Mutex(0)
    await #expect(throws: OpenCodeClientError.self) {
      try await NetworkRetry.run(.once, idempotency: .idempotent, clock: ScriptedClock(), environment: .online()) { _ throws(OpenCodeClientError) -> Int in
        calls.withLock { $0 += 1 }
        throw notSent
      }
    }
    #expect(calls.withLock { $0 } == 1)
  }

  @MainActor @Test func actionsALoopThatOwnsItsRetriesSendsStartEffectsOutsideIt() async {
    // An effect inherits its starter's task-locals: without care, everything
    // a reply wait's actions start would be sent once, never retried.
    // The loop runs inside an operation's budget; neither reaches them.
    let seen = LockIsolated<[String]>([])
    let scope: @Sendable () -> String = { "\(NetworkRetry.policy == .once ? "once" : "default"), \(NetworkRetry.budget == nil ? "no budget" : "budget")" }
    let store = TestStore(initialState: 0) {
      Reduce<Int, RetryScopeProbe> { state, action in
        switch action {
        case .start:
          return .runOwningRetries { send in
            seen.withValue { $0.append(scope()) }
            await send(.next)
          }
        case .next:
          state += 1
          return .run { _ in seen.withValue { $0.append(scope()) } }
        }
      }
    }
    await NetworkRetry.$budget.withValue(RetryBudget(.seconds(30))) { _ = await store.send(.start) }
    await store.receive(.next) { $0 = 1 }
    await store.finish()
    #expect(seen.value == ["once, budget", "default, no budget"])
  }

  @Test func aBudgetCutsEveryRequestsWindowToWhatsLeft() async {
    // Inside a budget's scope a request that isn't marked required still
    // stops when the budget does: 28 s are gone, so two tries, not five.
    let clock = ScriptedClock()
    let calls = Mutex(0)
    let budget = RetryBudget(.seconds(30), clock: clock)
    clock.advance(by: .seconds(28))
    await #expect(throws: OpenCodeClientError.self) {
      try await budget.scope { () throws(OpenCodeClientError) in
        try await NetworkRetry.run(.request, idempotency: .idempotent, clock: clock, environment: .online(unit: 1)) { _ throws(OpenCodeClientError) -> Int in
          calls.withLock { $0 += 1 }
          throw notSent
        }
      }
    }
    #expect(calls.withLock { $0 } == 2)
  }

  @Test func aBudgetCountsTheTimeTheFirstAttemptTook() async {
    // The first attempt takes 29.5 s of a 30 s budget to fail: no wait fits
    // in what's left, so it isn't tried again.
    let clock = ScriptedClock()
    let calls = Mutex(0)
    let budget = RetryBudget(.seconds(30), clock: clock)
    await #expect(throws: OpenCodeClientError.self) {
      try await budget.scope { () throws(OpenCodeClientError) in
        try await NetworkRetry.run(.request, idempotency: .idempotent, clock: clock, environment: .online(unit: 1)) { _ throws(OpenCodeClientError) -> Int in
          calls.withLock { $0 += 1 }
          clock.advance(by: .milliseconds(29_500))
          throw OpenCodeClientError.unreachable(.timedOut)
        }
      }
    }
    #expect(calls.withLock { $0 } == 1)
  }

  @Test func aRequestThatMayHaveLandedOnceSaysSoWhateverTheLastAttemptSays() async {
    // The first attempt broke after it went out; the rest never left.
    let attempts = Mutex(0)
    let failure = await #expect(throws: OpenCodeClientError.self) {
      try await NetworkRetry.run(.request, idempotency: .idempotent, clock: ScriptedClock(), environment: .online()) { _ throws(OpenCodeClientError) -> Int in
        let attempt = attempts.withLock { $0 += 1; return $0 }
        throw OpenCodeClientError.unreachable(attempt == 1 ? .interrupted : .notSent)
      }
    }
    #expect(failure?.transport == .notSent)
    #expect(failure?.attempts == 5)
    #expect(failure?.mayHaveReachedServer == true)
  }

  private static func never() async {
    while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
  }
}

/// The client's requests against a scripted server, through `URLProtocol`.
@Suite(.serialized) struct NetworkRetryWireTests {
  /// Requests under the shared policy, with an instant clock and fixed jitter.
  func retrying<T: Sendable>(_ clock: ScriptedClock = ScriptedClock(), _ operation: () async throws -> T) async rethrows -> T {
    try await NetworkRetry.$policy.withValue(.request) {
      try await NetworkRetry.$clock.withValue(clock) {
        try await NetworkRetry.$environment.withValue(.online()) {
          try await operation()
        }
      }
    }
  }

  @Test func aSendWhoseResponseWasLostIsRetriedUnderItsIDAndAdmittedOnce() async throws {
    // The server admits a message ID once, like V2's inbox (first admission wins).
    let admitted = LockIsolated<[String]>([])
    let posts = LockIsolated(0)
    let fixture = WireFixture { request in
      guard request.route == "POST /api/session/ses_1/prompt",
            let id = (try? request.json())?["id"] as? String else { return .status(404) }
      admitted.withValue { if !$0.contains(id) { $0.append(id) } }
      // The first reply never reaches the phone: the connection drops after the server acted.
      return posts.withValue { $0 += 1; return $0 } == 1 ? .failure(.networkConnectionLost) : .json(status: 200, body: #"{"data":{}}"#)
    }
    defer { fixture.close() }

    let messageID = try await retrying {
      try await OpenCodeClient.liveValue.sendDeliveredPrompt(fixture.server, "ses_1", "Run the tests", .steer)
    }

    let sentIDs = try fixture.requests.map { try #require($0.json()["id"] as? String) }
    #expect(sentIDs == [messageID, messageID], "The retry reuses the message ID")
    #expect(admitted.value == [messageID], "The server holds one message, not two")
    let headers = fixture.requests.map(\.headers)
    #expect(headers.map { $0["X-OpenCode-Attempt"] } == ["1", "2"])
    #expect(headers[0]["X-OpenCode-Op"] == headers[1]["X-OpenCode-Op"])
    #expect(headers[0]["X-OpenCode-Req"] != headers[1]["X-OpenCode-Req"])
  }

  @Test(arguments: ["http", "https"])
  func aFirstATSRejectionStaysPermanent(scheme: String) async {
    let fixture = WireFixture(scheme: scheme) { _ in .failure(.appTransportSecurityRequiresSecureConnection) }
    defer { fixture.close() }
    let error = await #expect(throws: OpenCodeClientError.self) {
      try await retrying { try await OpenCodeClient.liveValue.sendPrompt(fixture.server, "ses_1", "Hello", [], [], "msg_1", .steer) }
    }
    #expect(error?.transport == nil)
    #expect(fixture.requests.count == 1)
  }

  @Test func anATSFailureAfterAHealthyHTTPSResponseStaysPermanent() async throws {
    let fixture = WireFixture { request in
      request.path == "/api/info"
        ? .json(status: 200, body: #"{"version":"1","pid":1,"urls":[]}"#)
        : .failure(.appTransportSecurityRequiresSecureConnection)
    }
    defer { fixture.close() }
    _ = try await OpenCodeClient.liveValue.health(fixture.server)
    await #expect(throws: OpenCodeClientError.self) {
      try await retrying { try await OpenCodeClient.liveValue.sendPrompt(fixture.server, "ses_1", "Hello", [], [], "msg_1", .steer) }
    }
    #expect(fixture.requests.filter { $0.method == "POST" }.count == 1)
  }

  @Test func anATSRejectionOfAnUnsafeMutationIsNotRepeatedEvenOnAWorkingOrigin() async throws {
    let fixture = WireFixture(scheme: "http") { request in
      request.path == "/api/info"
        ? .json(status: 200, body: #"{"version":"1","pid":1,"urls":[]}"#)
        : .failure(.appTransportSecurityRequiresSecureConnection)
    }
    defer { fixture.close() }
    _ = try await OpenCodeClient.liveValue.health(fixture.server)
    await #expect(throws: OpenCodeClientError.self) {
      _ = try await retrying { try await OpenCodeClient.liveValue.interrupt(fixture.server, "ses_1") }
    }
    #expect(fixture.requests.filter { $0.method == "POST" }.count == 1)
  }

  @Test func anInterruptIsNotSentTwiceAfterAnAmbiguousFailure() async {
    let fixture = WireFixture { _ in .failure(.networkConnectionLost) }
    defer { fixture.close() }
    await #expect(throws: OpenCodeClientError.self) {
      _ = try await retrying { try await OpenCodeClient.liveValue.interrupt(fixture.server, "ses_1") }
    }
    #expect(fixture.requests.count == 1)
  }

  @Test func anInterruptThatNeverLeftIsSentAgain() async throws {
    let attempts = LockIsolated(0)
    let fixture = WireFixture { _ in
      attempts.withValue { $0 += 1; return $0 } < 3 ? .failure(.notConnectedToInternet) : .json(status: 200, body: #"{"interrupted":true}"#)
    }
    defer { fixture.close() }
    _ = try await retrying { try await OpenCodeClient.liveValue.interrupt(fixture.server, "ses_1") }
    #expect(fixture.requests.count == 3)
  }

  @Test func aReadRidesOutADropAndHonoursRetryAfter() async throws {
    let clock = ScriptedClock()
    let attempts = LockIsolated(0)
    let fixture = WireFixture { _ in
      switch attempts.withValue({ $0 += 1; return $0 }) {
      case 1: .failure(.networkConnectionLost)
      case 2: .json(status: 503, body: "{}", headers: ["Retry-After": "4"])
      default: .json(status: 200, body: #"{"data":{"id":"ses_1","title":"Ship it","projectID":"p","location":{"directory":"/p"},"time":{"created":1,"updated":2}}}"#)
      }
    }
    defer { fixture.close() }
    let session = try await retrying(clock) { try await OpenCodeClient.liveValue.getSession(fixture.server, "ses_1") }
    #expect(session.title == "Ship it")
    #expect(fixture.requests.count == 3)
    #expect(clock.sleeps == [.seconds(0.75), .seconds(4)])
  }

  @Test func aRejectedRequestFailsAtOnce() async {
    let fixture = WireFixture { _ in .json(status: 401, body: "{}") }
    defer { fixture.close() }
    do {
      _ = try await retrying { try await OpenCodeClient.liveValue.getSession(fixture.server, "ses_1") }
      Issue.record("Expected a rejection")
    } catch let error as OpenCodeClientError {
      #expect(error.statusCode == 401)
      #expect(error.attempts == 1)
    } catch {
      Issue.record("Unexpected \(error)")
    }
    #expect(fixture.requests.count == 1)
  }

  // MARK: Mutations that aren't repeatable

  nonisolated private static func inbox(_ delivery: String?) -> WireFixture.Reply {
    let rows = delivery.map { #"[{"id":"msg_q","type":"user","delivery":"\#($0)","payload":{"text":"Check it"}}]"# } ?? "[]"
    return .json(status: 200, body: #"{"data":\#(rows)}"#)
  }

  @Test func aDeliveryChangeWhoseResponseWasLostIsReadBackNotRepeated() async throws {
    // V2 changes the row only from the other delivery: a repeat of a change
    // that landed would answer 409. The first PATCH lands; its reply is lost.
    let delivery = LockIsolated("queue")
    let fixture = WireFixture { request in
      switch request.route {
      case "PATCH /api/session/ses_1/inbox/msg_q":
        guard delivery.value == "queue" else { return .json(status: 409, body: "{}") }
        delivery.setValue("steer")
        return .failure(.networkConnectionLost)
      case "GET /api/session/ses_1/inbox":
        return Self.inbox(delivery.value)
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }
    try await retrying { try await OpenCodeClient.liveValue.setPendingInputDelivery(fixture.server, "ses_1", "msg_q", .steer) }
    #expect(fixture.requests.map(\.route) == ["PATCH /api/session/ses_1/inbox/msg_q", "GET /api/session/ses_1/inbox"])
    #expect(delivery.value == "steer")
  }

  @Test func aDeliveryChangeThatDidntTakeStaysAFailure() async {
    // Lost, and the inbox shows it unchanged: a failure, never sent again.
    let unchanged = WireFixture { request in
      request.route == "GET /api/session/ses_1/inbox" ? Self.inbox("queue") : .failure(.timedOut)
    }
    defer { unchanged.close() }
    await #expect(throws: OpenCodeClientError.self) {
      try await retrying { try await OpenCodeClient.liveValue.setPendingInputDelivery(unchanged.server, "ses_1", "msg_q", .steer) }
    }
    #expect(unchanged.requests.filter { $0.method == "PATCH" }.count == 1)

    // A 409 for a row promoted meanwhile isn't success either.
    let promoted = WireFixture { request in
      request.route == "GET /api/session/ses_1/inbox" ? Self.inbox(nil) : .json(status: 409, body: #"{"message":"Pending input cannot change to queue"}"#)
    }
    defer { promoted.close() }
    do {
      try await retrying { try await OpenCodeClient.liveValue.setPendingInputDelivery(promoted.server, "ses_1", "msg_q", .queue) }
      Issue.record("A promoted row's 409 must stay a failure")
    } catch let error as OpenCodeClientError {
      #expect(error.statusCode == 409)
    } catch {
      Issue.record("Unexpected \(error)")
    }
    #expect(promoted.requests.filter { $0.method == "PATCH" }.count == 1)

    // A connection that never opened is safe to try again.
    let attempts = LockIsolated(0)
    let neverSent = WireFixture { _ in attempts.withValue { $0 += 1; return $0 } == 1 ? .failure(.cannotConnectToHost) : .status(204) }
    defer { neverSent.close() }
    try? await retrying { try await OpenCodeClient.liveValue.setPendingInputDelivery(neverSent.server, "ses_1", "msg_q", .steer) }
    #expect(neverSent.requests.map(\.route) == Array(repeating: "PATCH /api/session/ses_1/inbox/msg_q", count: 2))
  }

  @Test func autoRenameRunsTheTitleModelOnceButATypedTitleRidesOutADrop() async throws {
    let generate = WireFixture { _ in .failure(.networkConnectionLost) }
    defer { generate.close() }
    await #expect(throws: OpenCodeClientError.self) {
      try await retrying { try await OpenCodeClient.liveValue.renameSession(generate.server, "ses_1", "") }
    }
    #expect(generate.requests.count == 1, "A repeat would run (and bill) the title model again")

    let attempts = LockIsolated(0)
    let typed = WireFixture { _ in attempts.withValue { $0 += 1; return $0 } == 1 ? .failure(.networkConnectionLost) : .status(204) }
    defer { typed.close() }
    try await retrying { try await OpenCodeClient.liveValue.renameSession(typed.server, "ses_1", "Ship it") }
    #expect(typed.requests.count == 2)
  }

  @Test func archivingASessionPatchesArchivedAndRidesOutADrop() async throws {
    let attempts = LockIsolated(0)
    let fixture = WireFixture { _ in attempts.withValue { $0 += 1; return $0 } == 1 ? .failure(.networkConnectionLost) : .status(204) }
    defer { fixture.close() }
    try await retrying { try await OpenCodeClient.liveValue.archiveSession(fixture.server, "ses_1") }
    #expect(fixture.requests.map(\.route) == ["PATCH /api/session/ses_1", "PATCH /api/session/ses_1"])
    let body = try JSONSerialization.jsonObject(with: fixture.requests[0].body) as? [String: Bool]
    #expect(body == ["archived": true])
  }

  @Test func unarchivingASessionPatchesArchivedAndRidesOutADrop() async throws {
    let attempts = LockIsolated(0)
    let fixture = WireFixture { _ in attempts.withValue { $0 += 1; return $0 } == 1 ? .failure(.networkConnectionLost) : .status(204) }
    defer { fixture.close() }
    try await retrying { try await OpenCodeClient.liveValue.unarchiveSession(fixture.server, "ses_1") }
    #expect(fixture.requests.map(\.route) == ["PATCH /api/session/ses_1", "PATCH /api/session/ses_1"])
    let body = try JSONSerialization.jsonObject(with: fixture.requests[0].body) as? [String: Bool]
    #expect(body == ["archived": false])
  }

  @Test func cancellingAPendingMessageIsRepeatable() async throws {
    // V2 answers 204 for an item no longer pending.
    let attempts = LockIsolated(0)
    let fixture = WireFixture { _ in attempts.withValue { $0 += 1; return $0 } == 1 ? .failure(.networkConnectionLost) : .status(204) }
    defer { fixture.close() }
    try await retrying { try await OpenCodeClient.liveValue.cancelPendingInput(fixture.server, "ses_1", "msg_q") }
    #expect(fixture.requests.map(\.route) == ["DELETE /api/session/ses_1/inbox/msg_q", "DELETE /api/session/ses_1/inbox/msg_q"])
  }

  @Test(arguments: ["PATCH", "POST", "DELETE"])
  func mutationsArentRepeatableUnlessOptedIn(method: String) {
    #expect(RequestIdempotency(method: method) == .unsafe)
    #expect(RequestIdempotency(method: "PUT") == .idempotent)
    #expect(RequestIdempotency(method: "GET") == .idempotent)
  }

  // MARK: Uploads

  @Test func anUploadTriesAgainTheMomentTheServerAnswers() async throws {
    let writes = LockIsolated(0)
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/info":
        return .json(status: 200, body: #"{"version":"1","pid":1,"urls":[],"paths":{"tmp":"/srv/tmp"}}"#)
      case "POST /api/experimental/fs/write":
        return writes.withValue { $0 += 1; return $0 } == 1
          ? .failure(.networkConnectionLost)
          : .json(status: 200, body: #"{"data":{"path":"/srv/tmp/uploads/u/log.json"}}"#)
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }
    let url = FileManager.default.temporaryDirectory.appending(component: "\(UUID().uuidString).json")
    try Data("{}".utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    // The backoff never ends on its own: only the server answering lets it go.
    let clock = ScriptedClock(holdsSleepsLongerThan: .zero)
    let key = fixture.server.persistenceID
    let answering = Task {
      while !Task.isCancelled {
        ServerContact.shared.heard(from: key)
        try? await Task.sleep(for: .milliseconds(20))
      }
    }
    defer { answering.cancel() }
    var path: String?
    try await retrying(clock) {
      for try await event in OpenCodeClient.liveValue.uploadFile(fixture.server, nil, url, "log.json") {
        if case let .finished(finished) = event { path = finished }
      }
    }
    #expect(path == "/srv/tmp/uploads/u/log.json")
    #expect(writes.value == 2)
    let headers = fixture.requests.filter { $0.method == "POST" }.map(\.headers)
    #expect(headers.map { $0["X-OpenCode-Attempt"] } == ["1", "2"])
    #expect(headers[0]["X-OpenCode-Op"] == headers[1]["X-OpenCode-Op"])
    #expect(headers[0]["X-OpenCode-Req"] != headers[1]["X-OpenCode-Req"])
  }

  @Test func aSuccessfulUploadCountsAsHearingFromTheServer() async throws {
    // Listening from the moment the write arrives, after the info read's
    // own answer: only the upload's success can wake it.
    let afterInfo = LockIsolated<AsyncStream<Void>?>(nil)
    let key = LockIsolated("")
    let fixture = WireFixture { request in
      guard request.route != "GET /api/info" else {
        return .json(status: 200, body: #"{"version":"1","pid":1,"urls":[],"paths":{"tmp":"/srv/tmp"}}"#)
      }
      afterInfo.setValue(ServerContact.shared.answers(from: key.value))
      return .json(status: 200, body: #"{"data":{"path":"/srv/tmp/uploads/u/a.json"}}"#)
    }
    defer { fixture.close() }
    key.setValue(fixture.server.persistenceID)
    let url = FileManager.default.temporaryDirectory.appending(component: "\(UUID().uuidString).json")
    try Data("{}".utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    for try await _ in OpenCodeClient.liveValue.uploadFile(fixture.server, nil, url, "a.json") {}
    let answers = try #require(afterInfo.value)
    let heard = await RetryBudget.bounded(.seconds(2)) {
      for await _ in answers { return true }
      return false
    }
    #expect(heard == true)
  }

  @Test func theOutboxOwnsASendsRetriesSoTheyNeverNest() async {
    let fixture = WireFixture { _ in .failure(.notConnectedToInternet) }
    defer { fixture.close() }
    await #expect(throws: OpenCodeClientError.self) {
      try await retrying {
        try await NetworkRetry.$policy.withValue(.once) {
          try await OpenCodeClient.liveValue.sendPrompt(fixture.server, "ses_1", "hello", [], [], "msg_1", .steer)
        }
      }
    }
    #expect(fixture.requests.count == 1)
  }
}

/// The event stream reconnects on the shared backoff, at once on a network
/// change, and resyncs from REST each time it connects.
@MainActor @Suite(.serialized) struct EventStreamReconnectTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "", password: "")

  @Test(arguments: [false, true])
  func repeatedOverflowsBackOffOnTheSameAddressAndBoundRESTReloads(useAlternate: Bool) async {
    let clock = TestClock()
    let server = OpenCodeServer(url: "https://primary.example", username: "", password: "",
                                alternateURLs: ["https://alternate.example"])
    let expectedAddress = server.candidateURLs[useAlternate ? 1 : 0]
    let addresses = LockIsolated<[String]>([])
    let continuations = LockIsolated<[AsyncThrowingStream<OpenCodeServerEvent, any Error>.Continuation]>([])
    let snapshots = LockIsolated(0)
    let wakeListeners = LockIsolated(0)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    state.isStreaming = true
    state.sessionDetail = nil
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      // Only the expected address answers the race.
      $0.openCodeClient.health = { candidate throws(OpenCodeClientError) in
        if candidate.url != expectedAddress { throw OpenCodeClientError.unreachable(.notSent) }
      }
      $0.openCodeClient.events = { candidate in
        addresses.withValue { $0.append(candidate.url) }
        if candidate.url != expectedAddress {
          return AsyncThrowingStream { $0.finish(throwing: URLError(.cannotConnectToHost)) }
        }
        return AsyncThrowingStream { continuation in
          continuations.withValue { $0.append(continuation) }
          continuation.yield(.connected)
        }
      }
      $0.openCodeClient.homeSnapshot = { _ in
        snapshots.withValue { $0 += 1 }
        return .init(projects: [], sessions: [], activeSessionIDs: [])
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      // Even a stale offline path with an immediately available network, or
      // a REST answer ready to wake a retry, cannot bypass local backpressure.
      $0.networkPath.isOffline = { true }
      $0.networkPath.available = {}
      $0.networkPath.serverAnswered = { _ in wakeListeners.withValue { $0 += 1 } }
    }
    // Exercise real Home REST effects; assert their counts and the retry
    // timing rather than unrelated persistence and notice state transitions.
    store.exhaustivity = .off(showSkippedAssertions: false)
    let task = await store.send(.networkRerouted)
    for (index, ceiling) in [1_000, 2_000, 4_000, 8_000, 15_000, 15_000].enumerated() {
      let attempt = index + 1
      await store.receive(\.serverConnected)
      await store.receive(.serverEvent(.connected))
      await clock.advance(by: .milliseconds(250))
      await store.receive(\.snapshotRefreshed)
      await clock.advance(by: .milliseconds(150))
      await store.receive(\.attentionRefreshed)
      #expect(snapshots.value == attempt, "Exactly one authoritative Home reload per connection")

      continuations.value[index].finish(throwing: EventStreamOverflow())
      await store.receive(\.connectionLost)
      await clock.advance(by: .milliseconds(ceiling / 2 - 1))
      #expect(continuations.value.count == attempt, "No reconnect before the growing equal-jitter minimum")
      #expect(snapshots.value == attempt, "No REST reloads during overload backoff")
      #expect(wakeListeners.value == 0, "REST responses must not wake an overflow retry")
      if index < 5 { await clock.advance(by: .milliseconds(ceiling / 2 + 1)) }
    }
    // The race found the answering address, so no stream tried the other;
    // overflows reconnect to the same one.
    #expect(addresses.value == Array(repeating: expectedAddress, count: 6))
    await task.cancel()
    await clock.advance(by: .seconds(HomeFeature.lastKnownActivityLifetime))
    #expect(continuations.value.count == 6, "Cancellation during overflow backoff prevents further subscriptions")
    #expect(snapshots.value == 6)
    await store.finish()
  }

  @Test func aLongOutageKeepsRetriesBoundedAndAServerAnswerWakesOneAttempt() async {
    let clock = TestClock()
    let subscriptions = LockIsolated(0)
    let contact = ServerContact()
    let operations = LockIsolated<[String?]>([])
    let (listening, observer) = AsyncStream<Void>.makeStream()
    var listeners = listening.makeAsyncIterator()
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []), loaded: false)
    state.isStreaming = true
    state.connectionStatus = .disconnected
    state.sessionDetail = nil
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.events = { _ in
        subscriptions.withValue { $0 += 1 }
        operations.withValue { $0.append(NetworkRetry.streamOperationID) }
        return AsyncThrowingStream { $0.finish(throwing: OpenCodeClientError(message: "Outage", statusCode: 503)) }
      }
      $0.networkPath.serverAnswered = { server in
        let answers = contact.answers(from: server)
        observer.yield()
        for await _ in answers { return }
      }
    }

    let task = await store.send(.networkRerouted)
    await store.receive(\.connectionLost)
    // The first failure cancels the scheduled snapshot. No failed read may
    // replace durable state, and no health probe is needed to keep retrying.
    for attempt in 1...6 {
      await clock.advance(by: .milliseconds(attempt == 1 ? 400 : 800))
      #expect(subscriptions.value == attempt)
      for _ in 0..<(attempt == 1 ? 6 : 12) {
        if subscriptions.value > attempt { break }
        await clock.advance(by: .milliseconds(100))
      }
      await store.receive(\.connectionLost)
      #expect(subscriptions.value == attempt + 1)
    }
    for _ in 0..<7 { await listeners.next() }
    contact.heard(from: server.persistenceID)
    await store.receive(\.connectionLost)
    #expect(subscriptions.value == 8, "An answer wakes the waiting retry without advancing the clock")
    #expect(operations.value.count == 8)
    #expect(Set(operations.value.compactMap { $0 }).count == 1)
    #expect(operations.value.allSatisfy { $0 != nil })
    // The answer restarted the backoff: the next wait is its first (0.5–1 s).
    await clock.advance(by: .milliseconds(450))
    #expect(subscriptions.value == 8, "A single recovery cue cannot cause a retry storm")
    await task.cancel()
    await store.finish()
    observer.finish()
  }

  @Test func backgroundCancelsAnOutageWithoutHoldingBackgroundTime() async {
    let clock = TestClock()
    let subscriptions = LockIsolated(0)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    state.isStreaming = true
    state.connectionStatus = .disconnected
    state.sessionDetail = nil
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.events = { _ in
        subscriptions.withValue { $0 += 1 }
        return AsyncThrowingStream { $0.finish(throwing: URLError(.cannotConnectToHost)) }
      }
      $0.backgroundTime.hold = { _, _ in Issue.record("An outage must not hold background time") }
    }
    await store.send(.networkRerouted)
    await store.receive(\.connectionLost)
    await store.send(.sceneEnteredBackground) {
      $0.connection.isInBackground = true
      $0.appLeft(at: Date(timeIntervalSince1970: 0))
    }
    await clock.advance(by: .seconds(120))
    #expect(subscriptions.value == 1)
    await store.finish()
  }

  /// Each subscription says `.connected`; the first then drops, later ones stay open.
  private func store(
    clock: TestClock<Duration>,
    subscriptions: LockIsolated<Int>,
    snapshots: LockIsolated<Int>,
    reroutes: AsyncStream<Void>? = nil,
    answers: AsyncStream<Void>? = nil
  ) -> TestStoreOf<HomeFeature> {
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    state.isStreaming = true
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.events = { _ in
        let number = subscriptions.withValue { $0 += 1; return $0 }
        return AsyncThrowingStream { continuation in
          continuation.yield(.connected)
          if number == 1 { continuation.finish(throwing: URLError(.networkConnectionLost)) }
        }
      }
      $0.openCodeClient.homeSnapshot = { _ in
        snapshots.withValue { $0 += 1 }
        return .init(projects: [], sessions: [], activeSessionIDs: [])
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      if let reroutes {
        $0.networkPath.reroutes = { reroutes }
      }
      if let answers {
        $0.networkPath.serverAnswered = { _ in for await _ in answers { return } }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  @Test func aDroppedStreamReconnectsOnTheBackoffAndResyncs() async {
    let clock = TestClock()
    let subscriptions = LockIsolated(0)
    let snapshots = LockIsolated(0)
    let store = store(clock: clock, subscriptions: subscriptions, snapshots: snapshots)

    await store.send(.networkRerouted)
    await store.receive(\.serverConnected)
    await store.receive(\.connectionLost) { $0.connectionStatus = .reconnecting }
    #expect(subscriptions.value == 1)

    // The first reconnect waits 0.5–1 s, then the new stream rehydrates from REST.
    await clock.advance(by: .milliseconds(400))
    #expect(subscriptions.value == 1, "Not before half the first ceiling")
    await clock.advance(by: .milliseconds(600))
    await store.receive(\.serverConnected)
    #expect(subscriptions.value == 2)
    await clock.advance(by: .seconds(1))
    await store.receive(\.snapshotRefreshed)
    #expect(snapshots.value >= 1)
    await store.skipInFlightEffects()
  }

  @Test func aRequestReachingTheServerCutsTheBackoffShort() async {
    let clock = TestClock()
    let subscriptions = LockIsolated(0)
    let snapshots = LockIsolated(0)
    let (answers, answer) = AsyncStream<Void>.makeStream()
    let store = store(clock: clock, subscriptions: subscriptions, snapshots: snapshots, answers: answers)

    await store.send(.networkRerouted)
    await store.receive(\.serverConnected)
    await store.receive(\.connectionLost)
    // A read went through while the stream waited: the route is back.
    answer.yield()
    await store.receive(\.serverConnected)
    #expect(subscriptions.value == 2)
    await store.skipInFlightEffects()
  }

  @Test func aNetworkChangeCutsTheBackoffShort() async {
    let clock = TestClock()
    let subscriptions = LockIsolated(0)
    let snapshots = LockIsolated(0)
    let (reroutes, reroute) = AsyncStream<Void>.makeStream()
    let store = store(clock: clock, subscriptions: subscriptions, snapshots: snapshots, reroutes: reroutes)

    await store.send(.networkRerouted)
    await store.receive(\.serverConnected)
    await store.receive(\.connectionLost)
    // Cellular came back (or moved to Wi-Fi): reconnect without waiting out the backoff.
    reroute.yield()
    await store.receive(\.serverConnected)
    #expect(subscriptions.value == 2)
    await store.skipInFlightEffects()
  }
}
