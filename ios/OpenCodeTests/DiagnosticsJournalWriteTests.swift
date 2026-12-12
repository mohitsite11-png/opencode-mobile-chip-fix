import Foundation
import Testing
@testable import OpenCode

/// The diagnostics journal writes events in batches, and at once when the app
/// may not come back to write them.
struct DiagnosticsJournalWriteTests {
  @Test func eventsAreWrittenInBatchesAndAtOnceOnBackground() throws {
    let directory = FileManager.default.temporaryDirectory
      .appending(component: "journal-batch-test-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = DiagnosticsJournal(directory: directory)
    journal.open(recording: true)
    for index in 0..<20 { journal.append(event("event_\(index)", at: Double(index))) }
    journal.flush()
    #expect(journal.writeBatches < 20, "twenty events, not twenty writes")
    #expect(journal.currentRunEvents().count == 20)

    // What's waiting goes at once when the app may not come back.
    for index in 20..<30 { journal.append(event("event_\(index)", at: Double(index))) }
    let written = journal.writeBatches
    journal.markBackground(waits: true)
    #expect(journal.writeBatches == written + 1)
    #expect(journal.currentRunEvents().map(\.name).last == "event_29")
  }

  private func event(_ name: String, at seconds: TimeInterval) -> DiagnosticsEvent {
    DiagnosticsEvent(
      id: UUID(), kind: .mark, monotonicSeconds: seconds,
      wallDate: Date(timeIntervalSince1970: 1_000), name: name
    )
  }
}
