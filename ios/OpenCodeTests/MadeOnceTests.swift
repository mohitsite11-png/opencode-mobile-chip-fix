import Testing
@testable import OpenCode

/// A view's value is built once, however often SwiftUI rebuilds the view.
@MainActor
struct MadeOnceTests {
  @Test func theValueIsBuiltOnceForTheViewsLifetime() {
    final class Probe { var builds = 0 }
    let probe = Probe()
    let made = MadeOnce<[Int]>()
    for _ in 0..<10 {
      let value = made.make {
        probe.builds += 1
        return [1, 2, 3]
      }
      #expect(value == [1, 2, 3])
    }
    #expect(probe.builds == 1, "nine rebuilds of the view build nothing")
  }
}
