import ComposableArchitecture
import Foundation
import Observation
import Testing
@testable import OpenCode

@MainActor
struct SyncReconciliationTests {
  @Test func unchangedMessageAndNoticeDoNotWriteTranscript() {
    let first = OpenCodeTranscriptItem.assistantMarkdown(id: "m-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "First"))
    let last = OpenCodeTranscriptItem.assistantMarkdown(id: "m-text-1", blocks: OpenCodeMarkdownBlock.blocks(from: "Last"))
    let notice = OpenCodeTranscriptItem.notice(id: "notice", text: "Finished")
    var state = syncState([.userText(id: "u", text: "Hi"), first, notice, last])
    let original = state.items
    let writes = LockIsolated(0)
    withObservationTracking { _ = state.items } onChange: { writes.withValue { $0 += 1 } }
    let feature = SessionFeature()
    feature.applyAuthoritativeMessage([first, last], messageID: "m", to: &state)
    #expect(writes.value == 0, "Equal REST settlement must not enter the observed items mutation accessor")
    #expect(state.items == original)
    #expect(sameStorage(state.items, original))
  }

  @Test func unchangedWindowRetainsStorageAndWritesNoTranscript() {
    let items = (0..<600).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "History") }
    let window = Array(items.suffix(30))
    let merged = SessionFeature.mergeTranscript(fetched: window, into: items)
    #expect(sameStorage(merged, items), "An identical window must reuse the loaded buffer, not rebuild history")
    var state = syncState(items)
    let writes = LockIsolated(0)
    withObservationTracking { _ = state.items } onChange: { writes.withValue { $0 += 1 } }
    SessionFeature().acceptWindow(window, into: &state)
    #expect(writes.value == 0)
    #expect(sameStorage(state.items, items))
  }

  @Test func equalPromptStillSettlesEchoBookkeeping() {
    let prompt = OpenCodeTranscriptItem.userText(id: "prompt", text: "Sent")
    var state = syncState([prompt])
    state.optimisticPromptIDs = ["prompt"]
    state.echoedPromptIDs = ["prompt"]
    let writes = LockIsolated(0)
    withObservationTracking { _ = state.items } onChange: { writes.withValue { $0 += 1 } }
    SessionFeature().applyAuthoritativeMessage([prompt], messageID: "prompt", to: &state)
    #expect(writes.value == 0)
    #expect(state.optimisticPromptIDs.isEmpty)
    #expect(state.echoedPromptIDs.isEmpty)
  }

  @Test func changedMessageAndInterleavedRowsKeepReplacementSemantics() {
    let a = OpenCodeTranscriptItem.assistantMarkdown(id: "m-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Old"))
    let b = OpenCodeTranscriptItem.assistantMarkdown(id: "m-text-1", blocks: OpenCodeMarkdownBlock.blocks(from: "Last"))
    let other = OpenCodeTranscriptItem.userText(id: "u", text: "Other")
    let fresh = OpenCodeTranscriptItem.assistantMarkdown(id: "m-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "New"))
    var state = syncState([a, other, b])
    SessionFeature().applyAuthoritativeMessage([fresh, b], messageID: "m", to: &state)
    #expect(state.items == [fresh, b, other])
  }

  @Test(arguments: [40, 600, 6_000])
  func historyMergeHasLinearIDWork(count: Int) {
    let existing = Array(0..<count)
    let page = (0..<30).flatMap { [-1 - $0, count - 30 + $0] }
    var reads = 0
    let merged = SessionFeature.mergeOlderPage(page, into: existing, before: nil, reachedLoadedItems: false) {
      reads += 1
      return $0
    }
    #expect(reads == existing.count + page.count, "Index every loaded/page ID once; never scan loaded history per page row")
    #expect(merged == legacyPage(page, into: existing, anchor: nil, reached: false))
  }

  @Test func historyMergeMatchesReverseScanAcrossGapsAndReorderedAnchors() {
    // Exhaust small pages, including duplicate new IDs and anchors in either
    // order: both are easy to mishandle with insertion buckets alone.
    let existing = [0, 2, 4]
    for anchor in [nil, 0, 2, 4, 99] as [Int?] {
      for reached in [false, true] {
        for encoding in 0..<1_296 {
          var value = encoding
          var page: [Int] = []
          for _ in 0..<4 { page.append(value % 6); value /= 6 }
          let actual = SessionFeature.mergeOlderPage(page, into: existing, before: anchor, reachedLoadedItems: reached, id: { $0 })
          #expect(actual == legacyPage(page, into: existing, anchor: anchor, reached: reached))
        }
      }
    }
  }

  @Test func contentBatchesKeepOneSleeperAndExactInactivityDeadline() async {
    let clock = TestClock()
    let sleeps = LockIsolated(0)
    let reads = LockIsolated(0)
    var initial = syncState([])
    initial.hasRenderedFirstContentFrame = true
    initial.isExternallyActive = true
    initial.streamIsHealthy = true
    initial.streamSupportsProjection = true
    let session = initial.session!
    let interval = 20 + abs(session.id.hashValue % 5)
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.continuousClock = CountingClock(base: clock, sleeps: sleeps)
      $0.sessionTimers.watchdog = true
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in reads.withValue { $0 += 1 }; return [] }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
    }
    // This test counts task starts/deadlines; the complete refresh state
    // transition is covered exhaustively by SessionFeatureTests.
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.contentBatch(sessionID: session.id, events: []))
    for _ in 0..<60 {
      await clock.advance(by: .seconds(1))
      await store.skipReceivedActions(strict: false)
      for _ in 0..<10 { await store.send(.contentBatch(sessionID: session.id, events: [])) }
    }
    #expect(store.state.watchdogGeneration == 1, "601 batches must not recreate the watchdog")
    #expect(sleeps.value <= 4, "Only inactivity-deadline wakes may re-arm the sleeper")
    #expect(reads.value == 0, "Continuous content must retain the previous inactivity behavior")
    await clock.advance(by: .seconds(interval) - .milliseconds(1))
    await store.skipReceivedActions(strict: false)
    #expect(reads.value == 0)
    await clock.advance(by: .milliseconds(1))
    await store.receive(\.refreshResponse)
    #expect(reads.value == 1)
    print("METRIC sync_watchdog_601_batches_starts=\(sleeps.value) cadence_generations=\(store.state.watchdogGeneration)")
    await store.skipReceivedActions(strict: false)
    await store.skipInFlightEffects()
  }

  @Test func staleWatchdogWakeCannotRefreshAnotherSession() async {
    let clock = TestClock()
    var initial = syncState([])
    initial.watchdogGeneration = 2
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.watchdog = true
    }
    await store.send(.watchdogElapsed(generation: 1))
    await store.finish()
  }

  private func sameStorage(_ lhs: [OpenCodeTranscriptItem], _ rhs: [OpenCodeTranscriptItem]) -> Bool {
    lhs.withUnsafeBufferPointer { a in rhs.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress } }
  }

  private func legacyPage(_ page: [Int], into existing: [Int], anchor: Int?, reached: Bool) -> [Int]? {
    var result = existing
    if page.contains(where: Set(existing).contains) {
      var insertion = anchor.flatMap { result.firstIndex(of: $0) }
      for item in page.reversed() {
        if let known = result.firstIndex(of: item) { insertion = known }
        else if let index = insertion { result.insert(item, at: index) }
      }
    } else if reached || existing.isEmpty {
      result.insert(contentsOf: page, at: anchor.flatMap { result.firstIndex(of: $0) } ?? 0)
    } else { return nil }
    return result
  }
}

private struct CountingClock<Base: Clock>: Clock {
  typealias Instant = Base.Instant
  let base: Base
  let sleeps: LockIsolated<Int>
  var now: Instant { base.now }
  var minimumResolution: Instant.Duration { base.minimumResolution }
  func sleep(until deadline: Instant, tolerance: Instant.Duration?) async throws {
    sleeps.withValue { $0 += 1 }
    try await base.sleep(until: deadline, tolerance: tolerance)
  }
}

@MainActor
struct SyncReconciliationBenchmarkTests {
  @Test(.enabled(if: ProcessInfo.processInfo.environment["SYNC_BENCH"] == "1"))
  func reconciliationCPU() {
    withDependencies {
      $0.sessionTimers.watchdog = true
      $0.continuousClock = TestClock()
    } operation: {
      let feature = SessionFeature()
      for count in [40, 600, 6_000] {
        let items = (0..<count).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
        let window = Array(items.suffix(30))
        let base = syncState(items)
        measure("sync_window_\(count)_100x_ms") {
          var checksum = 0
          for _ in 0..<100 { checksum += SessionFeature.mergeTranscript(fetched: window, into: items).count }
          return checksum
        }
        measure("sync_message_\(count)_100x_ms") {
          var state = base
          for _ in 0..<100 {
            feature.applyAuthoritativeMessage([items[count - 1]], messageID: "m\(count - 1)", to: &state)
          }
          return state.items.count
        }
        let page = (0..<30).flatMap { i in
          [OpenCodeTranscriptItem.userText(id: "gap\(i)", text: "Gap"), items[count - 30 + i]]
        }
        measure("sync_history_\(count)_100x_ms") {
          var checksum = 0
          for _ in 0..<100 {
            var state = base
            state.earlierHistory = .loading(cursor: "older", reachedLoadedItems: true)
            var passes = false
            _ = feature.reduceHistory(&state, .earlierHistoryResponse(
              sessionID: "ses_sync", generation: 0, cursor: "older", .success(.init(items: page, next: nil))
            ), &passes)
            checksum += state.items.count
          }
          return checksum
        }
      }
      measure("sync_watchdog_1000_batches_ms") {
        var state = syncState([])
        for _ in 0..<1_000 {
          var passes = false
          _ = feature.reduceStream(&state, .contentBatch(sessionID: "ses_sync", events: []), &passes)
        }
        return state.items.count
      }
    }
  }

  private func measure(_ name: String, operation: () -> Int) {
    _ = operation()
    var samples: [Double] = []
    var checksum = 0
    for _ in 0..<7 {
      let start = ContinuousClock.now
      checksum += operation()
      let elapsed = start.duration(to: .now).components
      samples.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)
    }
    samples.sort()
    let median = samples[3]
    let mad = samples.map { abs($0 - median) }.sorted()[3]
    print("METRIC \(name)=\(median) mad=\(mad) min=\(samples[0]) max=\(samples[6]) checksum=\(checksum)")
  }
}

@MainActor
private func syncState(_ items: [OpenCodeTranscriptItem]) -> SessionFeature.State {
  SessionFeature.State(
    server: OpenCodeServer(url: "http://localhost:9", username: "", password: ""),
    session: .init(id: "ses_sync", title: "Sync", projectID: "p", directory: "/project", updatedAt: .distantPast),
    cachedItems: items
  )
}
