import ComposableArchitecture
import Foundation
import Sharing
import Synchronization
import Testing
import UIKit
@testable import OpenCode

@Suite(.serialized)
struct TestIsolationGuardTests {
  @Test
  func catchesAndResetsLeakedDockedKeyboardFrame() async throws {
    let violations = await TestIsolationGuard.capturingViolations(in: "leakingKeyboardTest()") {
      let shown = CGRect(x: 0, y: 400, width: 390, height: 336)
      NotificationCenter.default.post(
        name: UIResponder.keyboardWillChangeFrameNotification,
        object: nil,
        userInfo: [
          UIResponder.keyboardFrameEndUserInfoKey: shown,
          UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
          UIResponder.keyboardAnimationCurveUserInfoKey: UIView.AnimationCurve.easeInOut.rawValue,
        ]
      )
    }
    #expect(violations.count == 1)
    let message = try #require(violations.first)
    #expect(message.contains("DockedKeyboard.frameInScreen"))
    #expect(message.contains("leakingKeyboardTest()"))
    #expect(message.contains("{{0, 400}, {390, 336}}"))
    #expect(DockedKeyboard.frameInScreen?.isEmpty != false)
  }

  @Test
  func catchesAndResetsDisabledAnimationsAndTimeScale() async {
    let violations = await TestIsolationGuard.capturingViolations(in: "leakingAnimationsTest()") {
      UIView.setAnimationsEnabled(false)
      AnimationTimeScale.shared.setScale(0.25)
    }
    #expect(violations.contains { $0.contains("UIView.areAnimationsEnabled") && $0.contains("false") })
    #expect(violations.contains { $0.contains("AnimationTimeScale.shared.scale") && $0.contains("0.25") })
    #expect(UIView.areAnimationsEnabled)
    #expect(AnimationTimeScale.shared.scale == 1.0)
  }

  @Test
  func catchesAndResetsLeakedWindowAndFirstResponder() async throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    var leakedWindow: UIWindow?
    let violations = await TestIsolationGuard.capturingViolations(in: "leakingWindowTest()") {
      let window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
      let controller = UIViewController()
      let field = UITextField(frame: CGRect(x: 0, y: 0, width: 100, height: 40))
      controller.view.addSubview(field)
      window.rootViewController = controller
      window.makeKeyAndVisible()
      window.layoutIfNeeded()
      _ = field.becomeFirstResponder()
      leakedWindow = window
    }
    #expect(violations.contains { $0.contains("UIKit.visibleTestWindows") && $0.contains("leakingWindowTest()") })
    #expect(violations.contains { $0.contains("UIKit.firstResponder") && $0.contains("UITextField") })
    #expect(leakedWindow?.isHidden == true)
  }

  @Test
  func catchesAndResetsAmbientSharedMutation() async {
    let violations = await TestIsolationGuard.capturingViolations(in: "leakingSharedPinTest()") {
      @Shared(.pinnedSessionKeys) var pins
      $pins.withLock { $0 = ["leaked-pin-key"] }
      @Shared(.developerMode) var devMode
      $devMode.withLock { $0 = true }
    }
    #expect(violations.contains { $0.contains("Shared.pinnedSessionKeys") && $0.contains("leaked-pin-key") })
    #expect(violations.contains { $0.contains("Shared.developerMode") && $0.contains("true") })
    @Shared(.pinnedSessionKeys) var afterPins
    #expect(afterPins.isEmpty)
    @Shared(.developerMode) var afterDevMode
    #expect(!afterDevMode)
  }

  @Test
  func blocksUnmockedNetworkRequestsWithHostOnlyAndAllowsWireFixtures() async throws {
    let violations = await TestIsolationGuard.capturingViolations(in: "unmockedNetworkTest()") {
      let url = URL(string: "https://secret-host.example.com:8443/api/session?token=super-secret-value")!
      let session = URLSession(configuration: .ephemeral)
      do {
        _ = try await session.data(from: url)
        Issue.record("Expected network request to be blocked")
      } catch {
        // Expected URLError(.cannotConnectToHost) from NetworkBlockURLProtocol.
      }
    }
    #expect(violations.count == 1)
    let message = try #require(violations.first)
    #expect(message.contains("unmockedNetworkTest()"))
    #expect(message.contains("secret-host.example.com"))
    #expect(!message.contains("super-secret-value"), "Must never log query strings or secrets")
    #expect(!message.contains("/api/session"), "Must log host only, never full path")

    let fixture = WireFixture { _ in .json(status: 200, body: #"{"ok":true}"#) }
    defer { fixture.close() }
    let (_, response) = try await URLSession.shared.data(from: URL(string: "\(fixture.server.url)/api/info")!)
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
  }

  @Test
  func seededOrderPermutesSuitesAndTestsDeterministically() {
    let locA = Testing.SourceLocation(
      fileID: "OpenCodeTests/AlphaTests.swift",
      filePath: "/tmp/AlphaTests.swift",
      line: 10,
      column: 1
    )
    let locB = Testing.SourceLocation(
      fileID: "OpenCodeTests/ZetaTests.swift",
      filePath: "/tmp/ZetaTests.swift",
      line: 20,
      column: 1
    )
    let seededA1 = TestIsolationGuard.seededSourceLocation(forName: "alpha()", location: locA, seed: 42)
    let seededA2 = TestIsolationGuard.seededSourceLocation(forName: "alpha()", location: locA, seed: 42)
    let seededAOtherSeed = TestIsolationGuard.seededSourceLocation(forName: "alpha()", location: locA, seed: 99)
    let seededB = TestIsolationGuard.seededSourceLocation(forName: "zeta()", location: locB, seed: 42)
    #expect(seededA1 == seededA2)
    #expect(seededA1 != seededAOtherSeed)
    #expect(seededA1 != seededB)
    #expect(seededA1.fileID.hasPrefix("OpenCodeTests/"))
    #expect(seededA1.fileID.hasSuffix("-AlphaTests.swift"))
  }

  @Test
  func interleavingAsyncScopesSerializeAndNestedScopesDoNotResetLiveState() async {
    let gate = TestIsolationGuard.ScopeGate()
    let timeline = Mutex<[String]>([])

    async let first: [String] = TestIsolationGuard.capturingViolations(
      in: "firstInterleavingAsyncTest()",
      gate: gate
    ) {
      timeline.withLock { $0.append("first:start") }
      AnimationTimeScale.shared.setScale(0.25)
      UIView.setAnimationsEnabled(false)
      try? await Task.sleep(for: .milliseconds(25))
      #expect(AnimationTimeScale.shared.scale == 0.25)
      #expect(!UIView.areAnimationsEnabled)
      AnimationTimeScale.shared.reset()
      UIView.setAnimationsEnabled(true)
      timeline.withLock { $0.append("first:end") }
    }

    async let second: [String] = TestIsolationGuard.capturingViolations(
      in: "secondInterleavingAsyncTest()",
      gate: gate
    ) {
      timeline.withLock { $0.append("second:start") }
      AnimationTimeScale.shared.setScale(0.5)
      try? await Task.sleep(for: .milliseconds(25))
      #expect(AnimationTimeScale.shared.scale == 0.5)
      AnimationTimeScale.shared.reset()
      timeline.withLock { $0.append("second:end") }
    }

    let (firstViolations, secondViolations) = await (first, second)
    #expect(firstViolations.isEmpty)
    #expect(secondViolations.isEmpty)
    let events = timeline.withLock { $0 }
    #expect(
      events == ["first:start", "first:end", "second:start", "second:end"]
        || events == ["second:start", "second:end", "first:start", "first:end"]
    )

    let outerViolations = await TestIsolationGuard.capturingViolations(in: "outerTestWithNestedScope()") {
      AnimationTimeScale.shared.setScale(0.4)
      let nested = TestIsolationGuard.beginTestSync(
        name: "nestedChildScope()",
        location: nil,
        isTopLevelScope: false
      )
      try? await Task.sleep(for: .milliseconds(10))
      let nestedViolations = TestIsolationGuard.endTestSync(nested)
      #expect(nestedViolations.isEmpty, "Nested scope must not check probes while outer scope is active")
      #expect(AnimationTimeScale.shared.scale == 0.4, "Nested scope must not reset live state under outer scope")
      AnimationTimeScale.shared.reset()
    }
    #expect(outerViolations.isEmpty)
  }

  @Test(arguments: [0.25, 0.75])
  func parameterizedAsyncCasesDoNotInterleaveAcrossSuspensionPoints(scale: Double) async throws {
    AnimationTimeScale.shared.setScale(scale)
    defer { AnimationTimeScale.shared.reset() }
    try await Task.sleep(for: .milliseconds(20))
    #expect(AnimationTimeScale.shared.scale == scale)
  }
}
