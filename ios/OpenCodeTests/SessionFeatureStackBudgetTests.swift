import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Devices give the main thread a 1 MB stack, and an action reaches
/// `SessionFeature` under App, Home and often a SwiftUI update, so the
/// session reducer gets a fraction of it. Unoptimized (Debug) frames of the
/// big `reduceX` switches run 3–32 KB each; when each helper's `default`
/// called the next, a history page stacked all of them and overflowed the
/// phone (Debug build 582a95488, crash on send).
@MainActor
struct SessionFeatureStackBudgetTests {
  /// Debug simulator: 582 KB with nested helpers, 187 KB run one by one.
  static let budget = 300 * 1024

  @Test func historyPageThroughTheSessionReducerFitsItsStackBudget() {
    var state = SessionFeature.State(
      server: OpenCodeServer(url: "http://localhost:9", username: "", password: ""),
      session: .init(id: "ses_stack", title: "Stack", projectID: "p", directory: "/project", updatedAt: .distantPast),
      cachedItems: [.userText(id: "u1", text: "Hi")]
    )
    state.earlierHistory = .loading(cursor: "older", reachedLoadedItems: true)
    let feature = SessionFeature()
    let page = SessionFeature.Action.earlierHistoryResponse(
      sessionID: "ses_stack", generation: 0, cursor: "older",
      .success(.init(items: [.userText(id: "u0", text: "Earlier")], next: nil))
    )
    let used = StackHighWater.measure {
      _ = feature.reduce(into: &state, action: page)
    }
    print("SessionFeatureStackBudgetTests: history page used \(used / 1024) KB of stack")
    #expect(used < Self.budget, "A history page used \(used / 1024) KB of stack (budget \(Self.budget / 1024) KB)")
  }
}

/// Paints the unused stack below the caller, runs `body`, and reports how far
/// down it wrote.
enum StackHighWater {
  private static let paint: UInt8 = 0xA5
  private static let depth = 768 * 1024
  /// Room for this function's own calls while it paints and scans.
  private static let margin = 32 * 1024

  @inline(never)
  static func measure(_ body: () -> Void) -> Int {
    var anchor: UInt8 = 0
    let top = withUnsafeMutablePointer(to: &anchor) { UInt(bitPattern: $0) }
    let low = top - UInt(depth)
    let count = depth - margin
    guard let region = UnsafeMutableRawPointer(bitPattern: low) else { return 0 }
    region.initializeMemory(as: UInt8.self, repeating: paint, count: count)
    body()
    let bytes = region.assumingMemoryBound(to: UInt8.self)
    var untouched = 0
    while untouched < count, bytes[untouched] == paint { untouched += 1 }
    return depth - untouched
  }
}
