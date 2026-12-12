import ComposableArchitecture
@_spi(Internals) import Dependencies
import Foundation
import ObjectiveC
import Sharing
import Synchronization
import Testing
import UIKit
import XCTest
@testable import OpenCode

// MARK: - Swift Testing global hook

@_silgen_name("$s7Testing4TestV7__store_4into8asTypeAtSbACyYaYbc_SvSVtFZ")
nonisolated private func _swiftTestingStoreTest(
  _ generator: @escaping @concurrent @Sendable () async -> Testing.Test,
  into sectionBegin: UnsafeMutableRawPointer,
  asTypeAt typeMetadataAddress: UnsafeRawPointer
) -> CBool

nonisolated private func _serializedTrait<T: Trait>(_ trait: T = .serialized) -> any Trait {
  trait
}

nonisolated extension Testing.Test {
  @safe public static func __store(
    _ generator: @escaping @concurrent @Sendable () async -> Testing.Test,
    into outValue: UnsafeMutableRawPointer,
    asTypeAt typeAddress: UnsafeRawPointer
  ) -> CBool {
    TestIsolationGuard.installIfNeeded()
    let wrapped: @concurrent @Sendable () async -> Testing.Test = {
      var test = await generator()
      if !TestIsolationGuard.isDisabled {
        test.traits.append(_serializedTrait())
        if !test.isSuite {
          test.traits.append(TestIsolationGuardTrait(originalLocation: test.sourceLocation))
        }
      }
      TestIsolationGuard.applySeededOrderIfNeeded(&test)
      return test
    }
    return _swiftTestingStoreTest(wrapped, into: outValue, asTypeAt: typeAddress)
  }
}

nonisolated struct TestIsolationGuardTrait: TestTrait, TestScoping, Sendable {
  let originalLocation: Testing.SourceLocation

  @concurrent
  func provideScope(
    for test: Testing.Test,
    testCase: Testing.Test.Case?,
    performing function: @concurrent @Sendable () async throws -> Void
  ) async throws {
    try await TestIsolationGuard.runScopedTest(
      name: test.name,
      location: originalLocation,
      performing: function
    )
  }
}

// MARK: - XCTest global hook

nonisolated final class TestIsolationBootstrap: XCTestCase {
  override class var defaultTestSuite: XCTestSuite {
    TestIsolationGuard.installIfNeeded()
    return XCTestSuite(name: "TestIsolationBootstrap")
  }
}

nonisolated private final class TestIsolationXCTestObserver: NSObject, XCTestObservation, @unchecked Sendable {
  static let shared = TestIsolationXCTestObserver()
  private let lock = NSLock()
  private var contexts: [ObjectIdentifier: TestIsolationGuard.TestContext] = [:]

  func testCaseWillStart(_ testCase: XCTestCase) {
    let typeName = String(reflecting: type(of: testCase))
    guard typeName.hasPrefix("OpenCodeTests."),
          type(of: testCase) !== TestIsolationBootstrap.self else { return }
    let name = testCase.name
    let context = MainActor.assumeIsolated {
      TestIsolationGuard.beginTestSync(name: name, location: nil)
    }
    lock.withLock {
      contexts[ObjectIdentifier(testCase)] = context
    }
  }

  func testCaseDidFinish(_ testCase: XCTestCase) {
    let context = lock.withLock {
      contexts.removeValue(forKey: ObjectIdentifier(testCase))
    }
    guard let context else { return }
    MainActor.assumeIsolated {
      let violations = TestIsolationGuard.endTestSync(context)
      for violation in violations {
        XCTFail(violation)
      }
    }
  }
}

// MARK: - Network Block

nonisolated enum TestNetworkBlock {
  @TaskLocal private static var taskAllowsRealNetwork = false

  private struct State {
    var realNetworkDepth = 0
    var mockHosts: Set<String> = []
    var recentContextByHost: [String: TestIsolationGuard.TestContext] = [:]
  }

  private static let state = Mutex(State())

  static func registerMockHost(_ host: String) {
    let normalized = host.lowercased()
    state.withLock { _ = $0.mockHosts.insert(normalized) }
  }

  static func unregisterMockHost(_ host: String) {
    let normalized = host.lowercased()
    state.withLock {
      _ = $0.mockHosts.remove(normalized)
      _ = $0.recentContextByHost.removeValue(forKey: normalized)
    }
  }

  static func registeredMockHosts() -> Set<String> {
    state.withLock { $0.mockHosts }
  }

  static func clearMockHosts() {
    state.withLock {
      $0.mockHosts.removeAll()
      $0.recentContextByHost.removeAll()
    }
  }

  static func withRealNetworkAllowed<R: Sendable>(
    _ operation: () async throws -> R
  ) async rethrows -> R {
    state.withLock { $0.realNetworkDepth += 1 }
    defer { state.withLock { $0.realNetworkDepth -= 1 } }
    return try await $taskAllowsRealNetwork.withValue(true) {
      try await operation()
    }
  }

  static func withRealNetworkAllowedSync<R>(
    _ operation: () throws -> R
  ) rethrows -> R {
    state.withLock { $0.realNetworkDepth += 1 }
    defer { state.withLock { $0.realNetworkDepth -= 1 } }
    return try $taskAllowsRealNetwork.withValue(true) {
      try operation()
    }
  }

  fileprivate static func shouldAllow(_ request: URLRequest) -> Bool {
    if taskAllowsRealNetwork { return true }
    let host = request.url?.host?.lowercased() ?? ""
    return state.withLock { state in
      if state.realNetworkDepth > 0 { return true }
      if !host.isEmpty, state.mockHosts.contains(host) { return true }
      return false
    }
  }

  fileprivate static func rememberContext(for host: String, context: TestIsolationGuard.TestContext?) {
    guard let context, !host.isEmpty else { return }
    state.withLock { $0.recentContextByHost[host.lowercased()] = context }
  }

  fileprivate static func context(for host: String) -> TestIsolationGuard.TestContext? {
    state.withLock { $0.recentContextByHost[host.lowercased()] }
  }
}

nonisolated final class NetworkBlockURLProtocol: URLProtocol, @unchecked Sendable {
  private static let swizzleOnce: Void = {
    URLProtocol.registerClass(NetworkBlockURLProtocol.self)
    swizzleSessionConfiguration(selector: #selector(getter: URLSessionConfiguration.default))
    swizzleSessionConfiguration(selector: #selector(getter: URLSessionConfiguration.ephemeral))
  }()

  static func install() {
    _ = swizzleOnce
  }

  private static func swizzleSessionConfiguration(selector: Selector) {
    guard let metaClass = object_getClass(URLSessionConfiguration.self),
          let method = class_getClassMethod(URLSessionConfiguration.self, selector) else { return }
    typealias Getter = @convention(c) (AnyObject, Selector) -> URLSessionConfiguration
    let originalIMP = method_getImplementation(method)
    let original = unsafeBitCast(originalIMP, to: Getter.self)
    let block: @convention(block) (AnyObject) -> URLSessionConfiguration = { receiver in
      let configuration = original(receiver, selector)
      var classes = configuration.protocolClasses ?? []
      if !classes.contains(where: { $0 === NetworkBlockURLProtocol.self }) {
        classes.insert(NetworkBlockURLProtocol.self, at: 0)
        configuration.protocolClasses = classes
      }
      return configuration
    }
    method_setImplementation(method, imp_implementationWithBlock(block))
    _ = metaClass
  }

  override class func canInit(with request: URLRequest) -> Bool {
    guard let scheme = request.url?.scheme?.lowercased(),
          scheme == "http" || scheme == "https" || scheme == "ws" || scheme == "wss" else {
      return false
    }
    if TestNetworkBlock.shouldAllow(request) {
      return false
    }
    let host = request.url?.host ?? "<no-host>"
    let context = TestIsolationGuard.currentContext ?? TestIsolationGuard.latestActiveContext()
    TestNetworkBlock.rememberContext(for: host, context: context)
    return true
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let scheme = request.url?.scheme?.lowercased() ?? "http"
    let host = request.url?.host ?? "<no-host>"
    let method = request.httpMethod ?? "GET"
    let context = TestIsolationGuard.currentContext
      ?? TestNetworkBlock.context(for: host)
      ?? TestIsolationGuard.latestActiveContext()
    TestIsolationGuard.recordBlockedNetworkRequest(
      scheme: scheme,
      host: host,
      method: method,
      context: context
    )
    let error = URLError(
      .cannotConnectToHost,
      userInfo: [
        NSLocalizedDescriptionKey: "Blocked unmocked network request (\(method) \(scheme)://\(host)) in unit test"
      ]
    )
    client?.urlProtocol(self, didFailWithError: error)
  }

  override func stopLoading() {}
}

// MARK: - Leak Guard & Probe Registry

nonisolated enum TestIsolationGuard {
  enum StorageKind: Sendable {
    case none
    case userDefaults
    case fileStorage
    case inMemoryStorage
  }

  struct Probe: Sendable {
    let name: String
    let expected: String
    let storageKind: StorageKind
    let isDirty: @MainActor @Sendable () -> Bool
    let snapshot: @MainActor @Sendable () -> String
    let reset: @MainActor @Sendable () -> Void

    init(
      name: String,
      expected: String,
      storageKind: StorageKind = .none,
      isDirty: @escaping @MainActor @Sendable () -> Bool,
      snapshot: @escaping @MainActor @Sendable () -> String,
      reset: @escaping @MainActor @Sendable () -> Void
    ) {
      self.name = name
      self.expected = expected
      self.storageKind = storageKind
      self.isDirty = isDirty
      self.snapshot = snapshot
      self.reset = reset
    }
  }

  final class ScopeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init() {}

    func acquire() async {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let acquiredImmediately = lock.withLock { () -> Bool in
          if !isLocked {
            isLocked = true
            return true
          }
          waiters.append(continuation)
          return false
        }
        if acquiredImmediately {
          continuation.resume()
        }
      }
    }

    func release() {
      let next = lock.withLock { () -> CheckedContinuation<Void, Never>? in
        if waiters.isEmpty {
          isLocked = false
          return nil
        }
        return waiters.removeFirst()
      }
      next?.resume()
    }
  }

  final class TestContext: @unchecked Sendable {
    let id = UUID()
    let name: String
    let location: Testing.SourceLocation?
    let userDefaultsWriteCountAtStart: UInt64
    let isTopLevelScope: Bool
    let isCapturingScope: Bool
    private let lock = NSLock()
    private var networkViolations: [String] = []

    init(
      name: String,
      location: Testing.SourceLocation?,
      userDefaultsWriteCountAtStart: UInt64,
      isTopLevelScope: Bool = true,
      isCapturingScope: Bool = false
    ) {
      self.name = name
      self.location = location
      self.userDefaultsWriteCountAtStart = userDefaultsWriteCountAtStart
      self.isTopLevelScope = isTopLevelScope
      self.isCapturingScope = isCapturingScope
    }

    func addNetworkViolation(_ message: String) {
      lock.withLock {
        if !networkViolations.contains(message) {
          networkViolations.append(message)
        }
      }
    }

    func drainNetworkViolations() -> [String] {
      lock.withLock {
        let items = networkViolations
        networkViolations.removeAll()
        return items
      }
    }
  }

  @TaskLocal static var currentContext: TestContext?
  static let topLevelScopeGate = ScopeGate()

  private struct RuntimeState {
    var installed = false
    var baselinesInitialized = false
    var seed: UInt64?
    var userDefaultsWriteCount: UInt64 = 0
    var lastChangedUserDefaults: UncheckedSendable<UserDefaults>?
    var activeContexts: [TestContext] = []
    var baselineWindowIDs: Set<ObjectIdentifier> = []
  }

  static let isDisabled: Bool = {
    let env = ProcessInfo.processInfo.environment
    let raw = env["OPENCODE_DISABLE_TEST_ISOLATION_GUARD"]
      ?? env["TEST_RUNNER_OPENCODE_DISABLE_TEST_ISOLATION_GUARD"]
    return raw == "1" || raw?.lowercased() == "true"
  }()

  private static let state = Mutex(RuntimeState())

  /// Windows that existed before the first test, which probes leave alone.
  static var baselineWindowIDs: Set<ObjectIdentifier> { state.withLock { $0.baselineWindowIDs } }

  static func installIfNeeded() {
    guard !isDisabled else { return }
    let shouldInstall = state.withLock { state -> Bool in
      guard !state.installed else { return false }
      state.installed = true
      let env = ProcessInfo.processInfo.environment
      let rawSeed = env["OPENCODE_TEST_SEED"] ?? env["TEST_RUNNER_OPENCODE_TEST_SEED"]
      if let rawSeed, let parsed = UInt64(rawSeed.trimmingCharacters(in: .whitespacesAndNewlines)) {
        state.seed = parsed
        srandom(UInt32(truncatingIfNeeded: parsed))
      }
      return true
    }
    guard shouldInstall else { return }
    NetworkBlockURLProtocol.install()
    _ = NotificationCenter.default.addObserver(
      forName: UserDefaults.didChangeNotification,
      object: nil,
      queue: nil
    ) { notification in
      guard let defaults = notification.object as? UserDefaults else { return }
      state.withLock {
        $0.userDefaultsWriteCount &+= 1
        if defaults !== UserDefaults.standard {
          $0.lastChangedUserDefaults = UncheckedSendable(defaults)
        }
      }
    }
    if Thread.isMainThread {
      MainActor.assumeIsolated {
        XCTestObservationCenter.shared.addTestObserver(TestIsolationXCTestObserver.shared)
      }
    } else {
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          XCTestObservationCenter.shared.addTestObserver(TestIsolationXCTestObserver.shared)
        }
      }
    }
  }

  static func configuredSeed() -> UInt64? {
    state.withLock { $0.seed }
  }

  static func applySeededOrderIfNeeded(_ test: inout Testing.Test) {
    guard let seed = state.withLock({ $0.seed }) else { return }
    test.sourceLocation = seededSourceLocation(
      forName: test.name,
      location: test.sourceLocation,
      seed: seed
    )
  }

  static func seededSourceLocation(
    forName name: String,
    location loc: Testing.SourceLocation,
    seed: UInt64
  ) -> Testing.SourceLocation {
    var hash = seed ^ 0x9E37_79B9_7F4A_7C15
    for byte in name.utf8 {
      hash ^= UInt64(byte)
      hash &*= 0x1000_0000_01B3
    }
    for byte in loc.fileID.utf8 {
      hash ^= UInt64(byte)
      hash &*= 0x1000_0000_01B3
    }
    hash ^= UInt64(bitPattern: Int64(loc.line)) &* 0x517C_C1B7_2722_0A95
    hash ^= (hash >> 30)
    hash &*= 0xBF58_476D_1CE4_E5B9
    hash ^= (hash >> 27)
    hash &*= 0x94D0_49BB_1331_11EB
    hash ^= (hash >> 31)
    let rank = String(format: "%08llx", hash & 0xFFFF_FFFF)
    let fileSuffix = loc.fileID.split(separator: "/", maxSplits: 1).last.map(String.init) ?? loc.fileID
    let syntheticLine = Int((hash >> 32) % 900_000) + 1
    return Testing.SourceLocation(
      fileID: "OpenCodeTests/\(rank)-\(fileSuffix)",
      filePath: loc.filePath,
      line: syntheticLine,
      column: loc.column
    )
  }

  static func latestActiveContext() -> TestContext? {
    state.withLock { $0.activeContexts.last }
  }

  @concurrent
  static func runScopedTest(
    name: String,
    location: Testing.SourceLocation?,
    gate: ScopeGate = topLevelScopeGate,
    performing function: @concurrent @Sendable () async throws -> Void
  ) async throws {
    let isTopLevelScope = (currentContext == nil)
    if isTopLevelScope {
      await gate.acquire()
    }
    defer {
      if isTopLevelScope {
        gate.release()
      }
    }
    let context = await beginTest(
      name: name,
      location: location,
      isTopLevelScope: isTopLevelScope
    )
    do {
      try await $currentContext.withValue(context) {
        try await function()
      }
      await endTest(context)
    } catch {
      await endTest(context)
      throw error
    }
  }

  static func recordBlockedNetworkRequest(
    scheme: String,
    host: String,
    method: String,
    context: TestContext?
  ) {
    let targetContext = context ?? state.withLock { $0.activeContexts.last }
    let testName = targetContext?.name ?? "<unknown-test>"
    let message = "TestIsolationGuard [network]: \(testName) made unmocked network request (\(method) \(scheme)://\(host))"
    if let targetContext {
      targetContext.addNetworkViolation(message)
    } else {
      Issue.record(Comment(rawValue: message))
    }
  }

  /// Runs `body` while capturing leak/network violation messages instead of
  /// failing the current test, so `TestIsolationGuardTests` can prove a
  /// deliberately leaking test is caught and cleaned up.
  @MainActor
  static func capturingViolations(
    in testName: String = "deliberateLeakSample()",
    gate: ScopeGate? = nil,
    _ body: @MainActor () async throws -> Void
  ) async rethrows -> [String] {
    if let gate {
      await gate.acquire()
    }
    defer {
      gate?.release()
    }
    let context = beginTestSync(
      name: testName,
      location: nil,
      isTopLevelScope: false,
      isCapturingScope: true
    )
    try await $currentContext.withValue(context) {
      try await body()
    }
    return endTestSync(context)
  }

  static func beginTest(
    name: String,
    location: Testing.SourceLocation?,
    isTopLevelScope: Bool = true
  ) async -> TestContext {
    let needsInit = state.withLock { !$0.baselinesInitialized }
    if needsInit {
      await MainActor.run {
        ensureBaselinesInitialized()
      }
    }
    return state.withLock { state in
      let context = TestContext(
        name: name,
        location: location,
        userDefaultsWriteCountAtStart: state.userDefaultsWriteCount,
        isTopLevelScope: isTopLevelScope && state.activeContexts.isEmpty
      )
      state.activeContexts.append(context)
      return context
    }
  }

  @MainActor
  static func beginTestSync(
    name: String,
    location: Testing.SourceLocation?,
    isTopLevelScope: Bool = true,
    isCapturingScope: Bool = false
  ) -> TestContext {
    ensureBaselinesInitialized()
    return state.withLock { state in
      let context = TestContext(
        name: name,
        location: location,
        userDefaultsWriteCountAtStart: state.userDefaultsWriteCount,
        isTopLevelScope: isTopLevelScope && state.activeContexts.isEmpty,
        isCapturingScope: isCapturingScope
      )
      state.activeContexts.append(context)
      return context
    }
  }

  @MainActor
  static func endTest(_ context: TestContext) {
    let violations = endTestSync(context)
    for violation in violations {
      if let location = context.location {
        Issue.record(Comment(rawValue: violation), sourceLocation: location)
      } else {
        Issue.record(Comment(rawValue: violation))
      }
    }
  }

  @MainActor
  static func endTestSync(_ context: TestContext) -> [String] {
    let (wroteUserDefaults, lastDefaultsBox, shouldCheckProbes, isOutermost) = state.withLock {
      state -> (Bool, UncheckedSendable<UserDefaults>?, Bool, Bool) in
      state.activeContexts.removeAll { $0.id == context.id }
      let outermost = state.activeContexts.isEmpty
      let shouldCheck = context.isCapturingScope || (context.isTopLevelScope && outermost)
      guard shouldCheck else {
        return (false, nil, false, outermost)
      }
      let wrote = state.userDefaultsWriteCount != context.userDefaultsWriteCountAtStart
      let box = state.lastChangedUserDefaults
      return (wrote, box, true, outermost)
    }
    guard shouldCheckProbes else {
      let pendingNetwork = context.drainNetworkViolations()
      if !pendingNetwork.isEmpty {
        state.withLock { state in
          for message in pendingNetwork {
            state.activeContexts.last?.addNetworkViolation(message)
          }
        }
      }
      return []
    }
    let userDefaultsChanged = wroteUserDefaults && (
      (lastDefaultsBox.map { hasTrackedAppStorageKey(in: $0.wrappedValue) } ?? false)
        || hasTrackedAppStorageKey(in: .standard)
    )
    let (hasFileStorage, hasInMemoryStorage) = activeStorageKinds()
    var violations = context.drainNetworkViolations()
    for probe in probes {
      switch probe.storageKind {
      case .none:
        break
      case .userDefaults:
        if !userDefaultsChanged { continue }
      case .fileStorage:
        if !hasFileStorage { continue }
      case .inMemoryStorage:
        if !hasInMemoryStorage { continue }
      }
      guard probe.isDirty() else { continue }
      let after = probe.snapshot()
      let message = "TestIsolationGuard [\(probe.name)]: \(context.name) leaked state '\(after)' (expected '\(probe.expected)')"
      violations.append(message)
      probe.reset()
    }
    if isOutermost && !context.isCapturingScope {
      DependencyValues._current.cachedValues.resetCache()
    }
    return violations
  }

  private static func activeStorageKinds() -> (fileStorage: Bool, inMemoryStorage: Bool) {
    let cachedValues = DependencyValues._current.cachedValues
    return cachedValues.lock.withLock {
      if cachedValues.cached.isEmpty {
        return (false, false)
      }
      var hasFile = false
      var hasInMemory = false
      for entry in cachedValues.cached.values {
        guard let base = Mirror(reflecting: entry).children.first?.value else { continue }
        if base is FileStorage {
          hasFile = true
        } else if base is InMemoryStorage {
          hasInMemory = true
        }
        if hasFile && hasInMemory {
          break
        }
      }
      return (hasFile, hasInMemory)
    }
  }

  static func loadSharedValue<K: SharedReaderKey>(_ key: K.Default) -> K.Value {
    let loaded = Mutex<K.Value?>(nil)
    key.load(
      context: .userInitiated,
      continuation: LoadContinuation("TestIsolationGuard") { result in
        if case .success(.some(let value)) = result {
          loaded.withLock { $0 = value }
        }
      }
    )
    return loaded.withLock { $0 } ?? key.initialValue
  }

  @MainActor
  private static func ensureBaselinesInitialized() {
    let alreadyInitialized = state.withLock { $0.baselinesInitialized }
    guard !alreadyInitialized else { return }
    for key in trackedAppStorageKeys {
      UserDefaults.standard.removeObject(forKey: key)
    }
    DockedKeyboard.observe()
    _ = DrawerKeyboardMonitor.shared
    let windowIDs = currentSceneWindows().map(ObjectIdentifier.init)
    state.withLock {
      $0.baselineWindowIDs = Set(windowIDs)
      $0.baselinesInitialized = true
    }
    for probe in probes where probe.storageKind == .none && probe.isDirty() {
      probe.reset()
    }
    DependencyValues._current.cachedValues.resetCache()
  }

  @MainActor
  static func currentSceneWindows() -> [UIWindow] {
    UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap(\.windows)
  }

  @MainActor
  static func currentTestWindows(excluding baselineIDs: Set<ObjectIdentifier>) -> [UIWindow] {
    currentSceneWindows().filter { window in
      guard !baselineIDs.contains(ObjectIdentifier(window)),
            !window.isHidden,
            window.windowScene != nil else {
        return false
      }
      let className = NSStringFromClass(type(of: window))
      if className.contains("TextEffects") || className.contains("Keyboard") || className.contains("StatusBar") {
        return false
      }
      return true
    }
  }

  private static let trackedAppStorageKeys = [
    "appearance-theme",
    "appearance-color-scheme",
    "return-key-sends",
    "new-session-start",
    "voice-call-uploads",
    "developer-motion-watch",
    "diagnostics-touch-probe",
    "voice-demo-mode",
    "voice-mode-enabled",
    "raise-to-talk",
  ]

  private static func hasTrackedAppStorageKey(in defaults: UserDefaults) -> Bool {
    if let v = defaults.string(forKey: "appearance-theme"), v != "system" { return true }
    if let v = defaults.string(forKey: "appearance-color-scheme"), v != "system" { return true }
    if defaults.bool(forKey: "return-key-sends") { return true }
    if let v = defaults.string(forKey: "new-session-start"), v != "default-directory" { return true }
    if defaults.bool(forKey: "voice-call-uploads") { return true }
    if defaults.bool(forKey: "developer-motion-watch") { return true }
    if defaults.bool(forKey: "diagnostics-touch-probe") { return true }
    if defaults.bool(forKey: "voice-demo-mode") { return true }
    if defaults.bool(forKey: "voice-mode-enabled") { return true }
    if defaults.bool(forKey: "raise-to-talk") { return true }
    return false
  }

  @MainActor
  private static let windowFirstResponderSelector = Selector(("firstResponder"))

  @MainActor
  static func firstResponder(in window: UIWindow) -> UIResponder? {
    if window.responds(to: windowFirstResponderSelector) {
      return window.perform(windowFirstResponderSelector)?.takeUnretainedValue() as? UIResponder
    }
    return findFirstResponder(in: window)
  }

  @MainActor
  private static func findFirstResponder(in view: UIView) -> UIResponder? {
    if view.isFirstResponder { return view }
    for subview in view.subviews {
      if let found = findFirstResponder(in: subview) {
        return found
      }
    }
    return nil
  }
}
