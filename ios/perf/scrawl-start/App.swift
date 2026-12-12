import ScrawlKit
import SwiftUI

// A hermetic SDK host: no session data, enrollment, deliveries, or speaker output.
// Starts at the same synchronous boundary as the recognized gesture (Scrawl.toggle).
@main
struct ScrawlStartApp: App {
  var body: some Scene {
    WindowGroup {
      VStack(spacing: 24) {
        Text("Scrawl Startup").font(.largeTitle)
        Text("A synthetic screen for measuring the recorder")
        ForEach(0..<8) { i in
          HStack { Image(systemName: "square.stack"); Text("Fixture row \(i + 1)"); Spacer() }
        }
      }
      .padding(30)
      .preferredColorScheme(.dark)
      .scrawl()
      .task { await benchmark() }
    }
  }

  @MainActor private func benchmark() async {
    guard let count = Int(ProcessInfo.processInfo.environment["SCRAWL_BENCH_COUNT"] ?? "") else { return }
    let scrawl = Scrawl.shared
    // Loopback deliberately has no server; captures are discarded, never sent.
    scrawl.serverURLs = [URL(string: "http://127.0.0.1:1")!]
    scrawl.token = "fixture"
    scrawl.sharesWhenDone = false
    try? await Task.sleep(for: .seconds(1))
    var runs: [[ScrawlStartupEvent]] = []
    for _ in 0..<count {
      let events = Events()
      scrawl.startupObserver = { events.append($0) }
      if ProcessInfo.processInfo.environment["SCRAWL_BENCH_PREWARM"] == "1" {
        scrawl.prepareToStart()
        try? await Task.sleep(for: .milliseconds(500))
      }
      scrawl.toggle()
      try? await Task.sleep(for: .seconds(3))
      runs.append(events.snapshot())
      scrawl.discard()
      // Wait out the undo window and slowest exit, so both revisions begin without a window.
      try? await Task.sleep(for: .seconds(8))
    }
    let url = URL.documentsDirectory.appending(path: "startup.json")
    try? JSONEncoder().encode(runs).write(to: url)
    exit(0)
  }
}

final class Events: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [ScrawlStartupEvent] = []
  func append(_ event: ScrawlStartupEvent) { lock.lock(); values.append(event); lock.unlock() }
  func snapshot() -> [ScrawlStartupEvent] { lock.lock(); defer { lock.unlock() }; return values }
}
