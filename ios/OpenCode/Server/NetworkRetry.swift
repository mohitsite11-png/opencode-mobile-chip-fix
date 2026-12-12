import Dependencies
import Foundation
import Synchronization

// The app's one retry policy for talking to the OpenCode server. Rationale,
// parameters, and the audit of every call site: docs/network-resilience.md.

/// Whether a request can be sent twice without a second effect.
nonisolated enum RequestIdempotency: Sendable {
  /// Reads, PUT/PATCH, and POSTs the server dedupes by a client-made ID
  /// (a prompt's message ID, a session's ID).
  case idempotent
  /// A second copy could act twice (interrupt, fork, a permission reply).
  /// Tried again only when it provably never reached the server.
  case unsafe

  /// GET, HEAD, PUT, and OPTIONS are idempotent by HTTP's definition. PATCH,
  /// POST, and DELETE are not assumed to be: an inbox PATCH repeated after a
  /// lost response answers 409, an empty-title PATCH runs the title model
  /// again, and a DELETE answers 404. Call sites opt in explicitly, after
  /// checking the V2 handler (see docs/network-resilience.md).
  init(method: String) {
    switch method.uppercased() {
    case "GET", "HEAD", "PUT", "OPTIONS": self = .idempotent
    default: self = .unsafe
    }
  }
}

/// How a request failed before any HTTP status arrived.
nonisolated enum TransportFailure: String, Equatable, Sendable {
  /// No connection was ever made (offline, no route, DNS, refused), so the
  /// server can't have seen the request. Any request may be sent again.
  case notSent
  /// The connection broke after the request may have reached the server.
  case interrupted
  /// No answer in time; the server may still be working on it.
  case timedOut

  /// True when URL loading refused to send a request because Low Data Mode
  /// (`allowsConstrainedNetworkAccess = false`) is active on the current path.
  /// Constrained refusals are deliberate policy, never transient transport
  /// failures to retry.
  static func isConstrainedNetworkRefusal(_ error: any Error) -> Bool {
    if let urlError = error as? URLError, urlError.networkUnavailableReason == .constrained {
      return true
    }
    let nsError = error as NSError
    if let reason = nsError.userInfo[NSURLErrorNetworkUnavailableReasonKey] as? Int,
       URLError.NetworkUnavailableReason(rawValue: reason) == .constrained {
      return true
    }
    if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
      return isConstrainedNetworkRefusal(underlying)
    }
    return false
  }

  /// Nil for cancellation and for failures that sending again won't change
  /// (a bad URL, a rejected certificate, a constrained-network refusal).
  init?(_ error: URLError) {
    if Self.isConstrainedNetworkRefusal(error) { return nil }
    switch error.code {
    case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
         .internationalRoamingOff, .dataNotAllowed, .callIsActive, .secureConnectionFailed:
      self = .notSent
    case .networkConnectionLost, .badServerResponse, .cannotParseResponse, .resourceUnavailable,
         .backgroundSessionWasDisconnected, .zeroByteResource, .requestBodyStreamExhausted:
      self = .interrupted
    case .timedOut:
      self = .timedOut
    default:
      return nil
    }
  }

  /// URL loading's errors, and the socket errors it sometimes hands back
  /// unwrapped: after the app was suspended mid-request, a connection the
  /// system tore down can surface as POSIX 53 "Software caused connection
  /// abort" rather than `URLError.networkConnectionLost`.
  init?(_ error: any Error) {
    if Self.isConstrainedNetworkRefusal(error) { return nil }
    let error = error as NSError
    let direct: Self? = switch error.domain {
    // CFNetwork's codes are URL loading's.
    case NSURLErrorDomain, "kCFErrorDomainCFNetwork": Self(URLError(URLError.Code(rawValue: error.code)))
    case NSPOSIXErrorDomain: Self(posix: error.code)
    default: nil
    }
    if let direct {
      self = direct
      return
    }
    // A code that says nothing (`URLError.unknown`, another domain) may wrap
    // the socket error underneath. Cancellation stays cancellation.
    guard error.domain != NSURLErrorDomain || error.code != URLError.cancelled.rawValue,
          let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError,
          let failure = Self(underlying) else { return nil }
    self = failure
  }

  /// On the phone, URL loading can reject an already-working HTTP origin
  /// with -1022, then accept the very next request (OC-306, TestFlight 341).
  /// A first ATS rejection stays permanent. Only a successful response from
  /// this exact HTTP origin in this process proves ATS previously allowed it.
  /// Keep this ambiguous: ATS can reject a redirect after a mutation acted.
  init?(_ error: any Error, requestURL: URL, contact: ServerContact) {
    if let failure = Self(error) {
      self = failure
      return
    }
    let nsError = error as NSError
    guard [NSURLErrorDomain, "kCFErrorDomainCFNetwork"].contains(nsError.domain),
          nsError.code == URLError.appTransportSecurityRequiresSecureConnection.rawValue,
          contact.hasAnsweredHTTPOrigin(requestURL) else { return nil }
    // A rejected redirect to another origin isn't evidence of this failure.
    let failingURL = (nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
      ?? (nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap { URL(string: $0) }
    if let failingURL, ServerContact.httpOrigin(failingURL) != ServerContact.httpOrigin(requestURL) { return nil }
    self = .interrupted
  }

  private init?(posix code: Int) {
    switch POSIXErrorCode(rawValue: Int32(code)) {
    case .ENETDOWN?, .ENETUNREACH?, .EHOSTDOWN?, .EHOSTUNREACH?, .ECONNREFUSED?:
      self = .notSent
    case .ECONNABORTED?, .ECONNRESET?, .ENETRESET?, .ENOTCONN?, .EPIPE?:
      self = .interrupted
    case .ETIMEDOUT?:
      self = .timedOut
    default:
      return nil
    }
  }
}

/// Bounded exponential backoff with jitter, a retry window, and a wait for
/// the network instead of spending attempts while the phone is offline.
nonisolated struct RetryPolicy: Equatable, Sendable {
  /// Attempts in all, the first included; nil retries until cancelled.
  var maxAttempts: Int?
  /// The ceiling before the first retry; it doubles for each one after.
  var baseDelay: Duration
  /// No wait between attempts is longer than this.
  var maxDelay: Duration
  /// How long to keep trying once the first attempt failed (attempts and
  /// waits included). Nil: bounded by `maxAttempts` alone.
  var retryWindow: Duration?
  /// The longest a server's `Retry-After` is honoured. A longer ask, or one
  /// past the retry window, ends the retries: waiting that long silently is
  /// worse than saying so.
  var longestRetryAfter: Duration = .seconds(30)
  /// While the phone has no network path, wait for one (within the retry
  /// window) instead of spending attempts that can't succeed.
  var waitsForNetwork = true
  /// Keep retries responsive briefly, then resume exponential backoff.
  var fastWindow: Duration? = nil
  var fastMaxDelay: Duration = .seconds(2)

  /// Every request to the OpenCode server: five attempts over 7.5–15 s of
  /// waits (0.5–1, 1–2, 2–4, 4–8 s), within 30 s of the first failure.
  static let request = Self(maxAttempts: 5, baseDelay: .seconds(1), maxDelay: .seconds(8), retryWindow: .seconds(30))
  /// What the person sent (the outbox's messages, a composer upload): kept
  /// trying, at most 15 s apart, for five minutes of failures, so a Mac
  /// waking, a server restarting, or a tunnel finding its way back doesn't
  /// turn a message into a failed send. Waits end early when the server
  /// answers again; the outbox also starts the window over when the app
  /// comes back to the foreground. Stop and Delete end it at any time.
  static let send = Self(maxAttempts: nil, baseDelay: .seconds(1), maxDelay: .seconds(15), retryWindow: .seconds(300))
  /// One attempt: the caller owns retrying (the outbox, a long poll's loop),
  /// or a fast answer matters more (probing which address answers).
  static let once = Self(maxAttempts: 1, baseDelay: .zero, maxDelay: .zero, retryWindow: nil, waitsForNetwork: false)
  /// The event stream is also the recovery probe when no requests are in flight.
  /// Its waits stay within 2 s for the first 15 s, which covers a tunnel or
  /// Wi-Fi handoff, then double (4, 8, 16 … s) to five minutes, so a host
  /// that stays unreachable isn't sent a packet every second or two: some
  /// VPN clients stall the whole tunnel while packets to a dead peer queue.
  /// The stream's owner starts over at once when the route changes, the
  /// server answers, the app comes back, or the person taps Try Again.
  static let stream = Self(maxAttempts: nil, baseDelay: .seconds(1), maxDelay: .seconds(300), retryWindow: nil, fastWindow: .seconds(15))
  /// Local consumers falling behind need time, not another address or an
  /// early wake from network traffic. Keep this backoff across reconnects.
  static let streamOverflow = Self(maxAttempts: nil, baseDelay: .seconds(1), maxDelay: .seconds(15), retryWindow: nil, waitsForNetwork: false)
  /// Waiting for a session's run to settle: a long horizon (about seven
  /// minutes) before telling the user the server is gone.
  static let sessionWait = Self(maxAttempts: 30, baseDelay: .seconds(1), maxDelay: .seconds(16), retryWindow: nil)

  /// The longest wait before retry `n` (1 for the first retry): the base
  /// doubled for each earlier retry, capped at `maxDelay`.
  func ceiling(beforeRetry n: Int) -> Duration {
    guard n > 0, baseDelay > .zero else { return .zero }
    let doublings = min(n - 1, 30)
    let uncapped = baseDelay * Double(1 << doublings)
    return min(maxDelay, uncapped)
  }

  /// "Equal jitter": uniformly between half `ceiling` and `ceiling`.
  /// `unit` is a random value in 0..<1. Unlike full jitter, every wait is at
  /// least half its ceiling, so the retries are spread over a few seconds of
  /// dropout instead of possibly bunching at its start.
  static func jitter(_ ceiling: Duration, unit: Double) -> Duration {
    let unit = min(max(unit, 0), 1)
    return ceiling / 2 + (ceiling / 2) * unit
  }

  func delay(beforeRetry n: Int, unit: Double) -> Duration {
    Self.jitter(ceiling(beforeRetry: n), unit: unit)
  }
}

/// Whether a failed attempt should be sent again, and how soon at the earliest.
nonisolated enum RetryVerdict: Equatable, Sendable {
  case transient(retryAfter: Duration?)
  case permanent
}

nonisolated extension OpenCodeClientError {
  /// The one classification of failures for every retry loop. Retried:
  /// connection failures and timeouts, and 408, 429, 502, 503, 504. Never:
  /// any other 4xx (validation, auth, not found), other 5xx (a server bug
  /// answers the same way again), or a response the app can't decode. A
  /// request that isn't idempotent is retried only when the server provably
  /// didn't act on it: no connection was made, or it answered 408, 429, or
  /// 503.
  /// The request may have been carried out though no success came back: the
  /// connection broke or timed out after it was sent, or a proxy answered
  /// 502 or 504. A mutation that isn't repeatable reads the server's state
  /// to find out instead of guessing either way.
  var mayHaveReachedServer: Bool {
    if earlierAttemptMayHaveArrived { return true }
    if let transport { return transport != .notSent }
    return statusCode.map(Self.isGatewayFailure) ?? false
  }

  /// A proxy in front of the server couldn't get an answer from it: 502 and
  /// 504, and Cloudflare's origin errors (520–527 and 530: the origin down,
  /// unreachable, timed out, or its tunnel gone) for a server behind
  /// Cloudflare Access. The server may have acted before the proxy gave up.
  static func isGatewayFailure(_ status: Int) -> Bool {
    status == 502 || status == 504 || (520...527).contains(status) || status == 530
  }

  func retryVerdict(_ idempotency: RequestIdempotency) -> RetryVerdict {
    if isUnsupported { return .permanent }
    let retryAfter = retryAfter.map { Duration.milliseconds(Int(($0 * 1000).rounded())) }
    if let transport {
      return transport == .notSent || idempotency == .idempotent ? .transient(retryAfter: retryAfter) : .permanent
    }
    switch statusCode {
    case 408?, 429?, 503?: return .transient(retryAfter: retryAfter)
    case let status? where Self.isGatewayFailure(status):
      return idempotency == .idempotent ? .transient(retryAfter: retryAfter) : .permanent
    default: return .permanent
    }
  }
}

/// The pure decision of one retry loop: whether to try again after a
/// failure, and after how long. Holds no clock and no randomness.
nonisolated struct RetryBackoff: Equatable, Sendable {
  enum Decision: Equatable, Sendable {
    case retry(after: Duration)
    /// Offline: wait at most this long for a network path, then retry at once.
    case waitForNetwork(upTo: Duration?)
    case giveUp
  }

  let policy: RetryPolicy
  /// Failed attempts counted against `maxAttempts`. Failures while the
  /// phone was offline don't count.
  private(set) var failures = 0
  private var slowFailures = 0

  init(_ policy: RetryPolicy) { self.policy = policy }

  /// `elapsed` is the time since the first failure; `unit` a random value in 0..<1.
  mutating func decide(_ verdict: RetryVerdict, elapsed: Duration, offline: Bool, unit: Double) -> Decision {
    guard case let .transient(retryAfter) = verdict else { return .giveUp }
    let remaining = policy.retryWindow.map { $0 - elapsed }
    if let remaining, remaining <= .zero { return .giveUp }
    if offline, policy.waitsForNetwork {
      return .waitForNetwork(upTo: remaining)
    }
    failures += 1
    if let maxAttempts = policy.maxAttempts, failures >= maxAttempts { return .giveUp }
    var delay: Duration
    if let window = policy.fastWindow {
      let ceiling: Duration
      if elapsed <= window {
        ceiling = min(policy.fastMaxDelay, policy.ceiling(beforeRetry: failures))
      } else {
        slowFailures += 1
        ceiling = min(policy.maxDelay, policy.fastMaxDelay * Double(1 << min(slowFailures, 30)))
      }
      delay = RetryPolicy.jitter(ceiling, unit: unit)
    } else {
      delay = policy.delay(beforeRetry: failures, unit: unit)
    }
    if let retryAfter {
      guard retryAfter <= policy.longestRetryAfter else { return .giveUp }
      delay = max(delay, retryAfter)
    }
    if let remaining, delay > remaining { return .giveUp }
    return .retry(after: delay)
  }

  /// Whether to try again with no wait at all (the route is plainly back):
  /// a transient failure, within the window and the attempts.
  mutating func decideNow(_ verdict: RetryVerdict, elapsed: Duration) -> Bool {
    guard case .transient = verdict else { return false }
    if let window = policy.retryWindow, elapsed >= window { return false }
    failures += 1
    if let maxAttempts = policy.maxAttempts, failures >= maxAttempts { return false }
    return true
  }

  /// A healthy connection: the next failure starts over (the event stream).
  mutating func reset() {
    failures = 0
    slowFailures = 0
  }
}

/// What a retry loop needs from the world, so tests can script it.
nonisolated struct RetryEnvironment: Sendable {
  /// A random value in 0..<1.
  var random: @Sendable () -> Double
  /// True only when the phone is known to have no network path.
  var isOffline: @Sendable () -> Bool
  /// Returns once a network path is available (or at once if one is).
  var networkAvailable: @Sendable () async -> Void

  static let live = NetworkPathClient.liveValue.retryEnvironment

  /// Always online, with jitter fixed at `unit`.
  static func online(unit: Double = 0.5) -> Self {
    Self(random: { unit }, isOffline: { false }, networkAvailable: {})
  }
}

/// One retry loop's schedule: a `RetryBackoff` with a clock and the world.
nonisolated struct RetrySchedule: Sendable {
  private var backoff: RetryBackoff
  private let environment: RetryEnvironment
  private let sleep: @Sendable (Duration) async throws -> Void
  /// Starts a stopwatch. The clock is read only once something has failed.
  private let startStopwatch: @Sendable () -> @Sendable () -> Duration
  private var sinceFirstFailure: (@Sendable () -> Duration)?
  private let budget: RetryBudget?

  /// With a `budget`, the retry window is what's left of it when the first
  /// attempt fails, so time that attempt took counts too.
  init(_ policy: RetryPolicy, clock: any Clock<Duration>, environment: RetryEnvironment = NetworkRetry.environment, budget: RetryBudget? = nil) {
    backoff = RetryBackoff(policy)
    self.budget = budget
    self.environment = environment
    (sleep, startStopwatch) = Self.bind(clock)
  }

  private static func bind<C: Clock<Duration>>(
    _ clock: C
  ) -> (@Sendable (Duration) async throws -> Void, @Sendable () -> @Sendable () -> Duration) {
    (
      { try await clock.sleep(for: $0) },
      {
        let origin = clock.now
        return { origin.duration(to: clock.now) }
      }
    )
  }

  var failures: Int { backoff.failures }

  /// The pause before the next attempt, or nil to stop trying.
  mutating func next(after verdict: RetryVerdict) -> RetryPause? {
    if sinceFirstFailure == nil, let budget { backoff = RetryBackoff(budget.capping(backoff.policy)) }
    let elapsed = sinceFirstFailure ?? startStopwatch()
    sinceFirstFailure = elapsed
    let decision = backoff.decide(
      verdict,
      elapsed: elapsed(),
      offline: backoff.policy.waitsForNetwork && environment.isOffline(),
      unit: environment.random()
    )
    switch decision {
    case .giveUp: return nil
    case let .retry(after): return RetryPause(kind: .sleep(after), sleep: sleep, environment: environment)
    case let .waitForNetwork(limit): return RetryPause(kind: .network(limit), sleep: sleep, environment: environment)
    }
  }

  /// True to try again at once, with no pause, while the window lasts.
  mutating func retryNow(after verdict: RetryVerdict) -> Bool {
    if sinceFirstFailure == nil, let budget { backoff = RetryBackoff(budget.capping(backoff.policy)) }
    let elapsed = sinceFirstFailure ?? startStopwatch()
    sinceFirstFailure = elapsed
    return backoff.decideNow(verdict, elapsed: elapsed())
  }

  /// A connection that held: the next failure starts the schedule over.
  mutating func reset() {
    backoff.reset()
    sinceFirstFailure = nil
  }
}

/// The wait between two attempts.
nonisolated struct RetryPause: Sendable {
  enum Kind: Equatable, Sendable {
    case sleep(Duration)
    case network(Duration?)

    var waitsForNetwork: Bool {
      if case .network = self { true } else { false }
    }
  }

  let kind: Kind
  fileprivate let sleep: @Sendable (Duration) async throws -> Void
  fileprivate let environment: RetryEnvironment

  /// Waits it out. False if cancelled, or the network didn't come back in time.
  /// `wake` ends a sleep early (the event stream's network change).
  func run(wake: (@Sendable () async -> Void)? = nil) async -> Bool {
    switch kind {
    case let .sleep(delay):
      guard let wake else {
        do { try await sleep(delay) } catch { return false }
        return !Task.isCancelled
      }
      return await Self.first(
        { (try? await sleep(delay)) != nil },
        { await wake(); return !Task.isCancelled }
      )
    case let .network(limit):
      let available = environment.networkAvailable
      guard let limit else {
        await available()
        return !Task.isCancelled
      }
      return await Self.first(
        { await available(); return !Task.isCancelled },
        { try? await sleep(limit); return false }
      )
    }
  }

  private static func first(_ a: @escaping @Sendable () async -> Bool, _ b: @escaping @Sendable () async -> Bool) async -> Bool {
    await withTaskGroup(of: Bool.self) { group in
      group.addTask { await a() }
      group.addTask { await b() }
      let result = await group.next() ?? false
      group.cancelAll()
      return result && !Task.isCancelled
    }
  }
}

nonisolated enum NetworkRetry {
  /// Identity of the retry-owning operation, not a user/session identifier.
  struct Correlation: Equatable, Sendable {
    var operationID: String
    var attempt: Int

    init(operationID: String = UUID().uuidString, attempt: Int = 1) {
      self.operationID = operationID
      self.attempt = attempt
    }

    func identify(_ request: inout URLRequest, requestID: String) {
      request.setValue(operationID, forHTTPHeaderField: "X-OpenCode-Op")
      request.setValue(requestID, forHTTPHeaderField: "X-OpenCode-Req")
      request.setValue(String(attempt), forHTTPHeaderField: "X-OpenCode-Attempt")
    }
  }

  @TaskLocal static var correlation: Correlation?
  /// Observation owned by an existing manual retry loop. Advancing it never
  /// decides whether/when to retry and never changes a request's identity key.
  final class ManualOperation: Sendable {
    private struct State: Sendable {
      var correlation = Correlation()
      var hasStarted = false
    }
    private let identity = Mutex(State())
    var current: Correlation { identity.withLock { $0.correlation } }
    func started() { identity.withLock { $0.hasStarted = true } }
    func retried() {
      identity.withLock {
        if $0.hasStarted { $0.correlation.attempt += 1 }
        $0.hasStarted = false
      }
    }
  }
  @TaskLocal static var manualOperation: ManualOperation?
  @TaskLocal static var streamOperationID: String?
  /// Overrides the policy for `OpenCodeClient` requests made in this task.
  /// A loop with its own retries (the outbox, a long poll) sets `.once` so
  /// retries never nest. Unset in tests, requests aren't retried unless a
  /// test opts in, so a test that reaches the network fails fast.
  @TaskLocal static var policy: RetryPolicy?
  @TaskLocal static var environment: RetryEnvironment = .live
  @TaskLocal static var clock: (any Clock<Duration>)?
  /// The latency budget of the operation this task belongs to (a voice
  /// tool call): every request made inside retries within what's left of
  /// it, so its steps share one window instead of taking one each.
  @TaskLocal static var budget: RetryBudget?

  /// Runs `body` outside any retry scope: work it starts (a reducer's
  /// effects, for an action sent from inside a loop that owns its retries)
  /// gets the default policy, not the loop's `.once` or a budget that
  /// belongs to someone else's operation.
  static func outsideScope<R>(_ body: () throws -> R) rethrows -> R {
    try $manualOperation.withValue(nil) {
      try $streamOperationID.withValue(nil) {
        try $correlation.withValue(nil) {
          try $policy.withValue(nil) { try $budget.withValue(nil) { try body() } }
        }
      }
    }
  }

  static var currentPolicy: RetryPolicy { currentPolicy(default: .request) }

  /// The policy a task set, else `fallback` (requests are sent once under tests).
  static func currentPolicy(default fallback: RetryPolicy) -> RetryPolicy {
    policy ?? (isTesting ? .once : fallback)
  }

  /// Runs `operation` under `policy`, trying again after transient failures.
  /// The error it throws is the last attempt's, with `attempts` counting
  /// every attempt made, so the UI or voice can say it was retried.
  /// `reachable` returns once the server answers again: after a connection
  /// failure it ends the wait early, so the next attempt goes out as soon as
  /// the route is back. A wait after an HTTP status (a 503's backoff, a
  /// `Retry-After`) always runs its course.
  /// `label` names the request in the log ("POST /api/session/…/prompt").
  static func run<Value: Sendable>(
    _ policy: RetryPolicy = NetworkRetry.currentPolicy,
    idempotency: RequestIdempotency,
    label: String? = nil,
    clock: (any Clock<Duration>)? = nil,
    environment: RetryEnvironment = NetworkRetry.environment,
    reachable: (@Sendable () async -> Void)? = nil,
    operation: (_ attempt: Int) async throws(OpenCodeClientError) -> Value
  ) async throws(OpenCodeClientError) -> Value {
    let clock: any Clock<Duration> = clock ?? Self.clock ?? ContinuousClock()
    var schedule = RetrySchedule(policy, clock: clock, environment: environment, budget: budget)
    var attempt = 0
    var mayHaveArrived = false
    // A caller that owns retries runs its individual calls under .once.
    // Preserve that owner's identity; independent polls/reconnects start fresh.
    let inherited = policy.maxAttempts == 1 ? (correlation ?? manualOperation?.current) : nil
    let operationID = inherited?.operationID ?? UUID().uuidString
    while true {
      attempt += 1
      do {
        let identity = Correlation(operationID: operationID, attempt: inherited?.attempt ?? attempt)
        let result: Result<Value, OpenCodeClientError> = await $correlation.withValue(identity) {
          do throws(OpenCodeClientError) { return .success(try await operation(attempt)) }
          catch { return .failure(error) }
        }
        let value = try result.get()
        if attempt > 1, let label { AppLog.network.notice("\(label) succeeded on attempt \(attempt)") }
        return value
      } catch {
        var error = error
        error.attempts = attempt
        error.earlierAttemptMayHaveArrived = mayHaveArrived
        mayHaveArrived = error.mayHaveReachedServer
        let verdict = error.retryVerdict(idempotency)
        guard !Task.isCancelled else { throw error }
        // A loop that owns its retries logs its own decisions.
        let logs = label != nil && policy.maxAttempts != 1
        guard let pause = schedule.next(after: verdict) else {
          if logs, let label { AppLog.network.error("\(label) gave up: \(error.logSummary) (\(verdict.logSummary))") }
          throw error
        }
        if logs, let label { AppLog.network.notice("\(label) attempt \(attempt) failed: \(error.logSummary); \(pause.kind.logSummary)") }
        guard await pause.run(wake: error.transport == nil ? nil : reachable) else {
          if logs, let label { AppLog.network.error("\(label) gave up waiting: \(error.logSummary)") }
          throw error
        }
      }
    }
  }
}

/// One latency budget across the steps of an operation (a voice tool that
/// creates a session, sets its model, then sends to it), instead of a full
/// retry window for each. Required steps retry within what's left of it;
/// optional ones (enrichment the operation can do without) are sent once,
/// given a short deadline, and skipped when it passes. An attempt already
/// sent finishes or times out on its own: a mutation is never cut off midway.
nonisolated struct RetryBudget: Sendable {
  let total: Duration
  private let elapsed: @Sendable () -> Duration

  /// Measured on `NetworkRetry.clock` when a test sets one, so the budget
  /// and the retries it bounds share a clock.
  init(_ total: Duration, clock: (any Clock<Duration>)? = NetworkRetry.clock) {
    self.total = total
    let clock: any Clock<Duration> = clock ?? ContinuousClock()
    elapsed = Self.stopwatch(clock)
  }

  private static func stopwatch<C: Clock<Duration>>(_ clock: C) -> @Sendable () -> Duration {
    let origin = clock.now
    return { origin.duration(to: clock.now) }
  }

  var remaining: Duration { max(.zero, total - elapsed()) }

  /// The policy for a required step: the caller's, with its retry window cut
  /// to what's left. A loop that owns its retries (`.once`) is left alone.
  var policy: RetryPolicy { capping(NetworkRetry.currentPolicy) }

  /// `policy` with its retry window cut to what's left of the budget.
  func capping(_ policy: RetryPolicy) -> RetryPolicy {
    guard policy.maxAttempts != 1 else { return policy }
    var policy = policy
    let remaining = remaining
    policy.retryWindow = min(policy.retryWindow ?? remaining, remaining)
    return policy
  }

  /// Runs a whole operation on this budget: every request inside, whether
  /// or not it's marked `required`, retries within what's left of it.
  func scope<T>(
    isolation: isolated (any Actor)? = #isolation,
    _ operation: () async throws(OpenCodeClientError) -> T
  ) async throws(OpenCodeClientError) -> T {
    let result: Result<T, OpenCodeClientError> = await NetworkRetry.$budget.withValue(self, operation: {
      do throws(OpenCodeClientError) { return .success(try await operation()) } catch { return .failure(error) }
    }, isolation: isolation)
    return try result.get()
  }

  /// A step the operation can't do without, retried within what's left.
  func required<T>(
    isolation: isolated (any Actor)? = #isolation,
    _ operation: () async throws(OpenCodeClientError) -> T
  ) async throws(OpenCodeClientError) -> T {
    // Bound as the task's budget too (unless an enclosing one is tighter),
    // so the time a first attempt takes counts against it.
    let budget = NetworkRetry.budget.flatMap { $0.remaining <= remaining ? $0 : nil } ?? self
    let result: Result<T, OpenCodeClientError> = await NetworkRetry.$policy.withValue(policy, operation: {
      await NetworkRetry.$budget.withValue(budget, operation: {
        do throws(OpenCodeClientError) { return .success(try await operation()) } catch { return .failure(error) }
      }, isolation: isolation)
    }, isolation: isolation)
    return try result.get()
  }

  /// A step the operation can do without: sent once, nil if it fails or
  /// takes longer than `limit` (or what's left of the budget).
  func optional<T: Sendable>(
    _ limit: Duration,
    _ operation: @escaping @Sendable () async throws(OpenCodeClientError) -> T
  ) async -> T? {
    let limit = min(limit, remaining)
    guard limit > .zero else { return nil }
    return await Self.bounded(limit) {
      await NetworkRetry.$policy.withValue(.once) { try? await operation() }
    } ?? nil
  }

  /// The work's result, or nil if it takes longer than `limit` (wall time);
  /// the work is cancelled then.
  static func bounded<Value: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async -> Value) async -> Value? {
    await withTaskGroup(of: Value?.self) { group in
      group.addTask { await work() }
      group.addTask { try? await Task.sleep(for: limit); return nil }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
  }
}
