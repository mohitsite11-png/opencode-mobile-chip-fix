import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The badge writes the ledger and sets the icon's count only on a change.
@MainActor
struct AppIconBadgeChurnTests {
  /// Counts what the badge writes to the App Group.
  nonisolated final class CountingDefaults: UserDefaults {
    let writes = LockIsolated(0)

    override func set(_ value: Any?, forKey defaultName: String) {
      writes.withValue { $0 += 1 }
      super.set(value, forKey: defaultName)
    }
  }

  private func ledger(_ sessionIDs: [String], viewing: [String]) -> AppBadgeLedger {
    AppBadgeLedger(serverKey: "0123456789ab", ref: nil, sessionIDs: sessionIDs, mutedSessionIDs: [], viewingSessionIDs: viewing)
  }

  @Test
  func switchingSessionsWritesWhatsOnScreenButSetsNoBadge() async throws {
    let name = "app-badge-churn-\(UUID().uuidString)"
    let defaults = try #require(CountingDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let counts = LockIsolated<[Int]>([])
    let badge = AppIconBadge(defaults: defaults) { count in counts.withValue { $0.append(count) } }
    await withDependencies {
      $0.sessionNotifications.ref = { _ in "ref" }
    } operation: {
      await badge.publish(ledger([], viewing: ["a"]), persistenceID: "p")
      for id in ["b", "c", "d", "e", "a"] {
        await badge.publish(ledger([], viewing: [id]), persistenceID: "p")
      }
      #expect(counts.value == [0])
      // The notification service extension still learns what's on screen.
      #expect(defaults.writes.value == 6)
      #expect(AppBadgeLedger.load(from: defaults)?.viewingSessionIDs == ["a"])

      // The same ledger again (leaving with nothing changed) writes nothing.
      await badge.publish(ledger([], viewing: ["a"]), persistenceID: "p")
      #expect(defaults.writes.value == 6)
      #expect(counts.value == [0])

      await badge.publish(ledger(["b"], viewing: ["a"]), persistenceID: "p")
      #expect(counts.value == [0, 1])
      #expect(defaults.writes.value == 7)

      // Leaving or coming back: the extension may have changed both.
      badge.resync()
      await badge.publish(ledger(["b"], viewing: ["a"]), persistenceID: "p")
      #expect(counts.value == [0, 1, 1])
      #expect(defaults.writes.value == 8)
    }
  }

  @Test
  func aCountThatFailedToSetIsSetAgain() async {
    let attempts = LockIsolated<[Int]>([])
    let fails = LockIsolated(true)
    let badge = AppIconBadge(defaults: nil) { count in
      attempts.withValue { $0.append(count) }
      if fails.value { throw CancellationError() }
    }
    await badge.publish(ledger(["a"], viewing: []), persistenceID: "p")
    fails.setValue(false)
    await badge.publish(ledger(["a"], viewing: []), persistenceID: "p")
    await badge.publish(ledger(["a"], viewing: []), persistenceID: "p")
    #expect(attempts.value == [1, 1])
  }
}
