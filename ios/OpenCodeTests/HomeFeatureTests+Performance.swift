import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

extension HomeFeatureTests {
  /// Opt-in Release benchmark; each sample rebuilds projections from the same
  /// deterministic snapshot. No network, disk writes, or timing assertions.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["HOME_CPU_BENCH"] == "1"))
  func homeCPUPerformance() async {
    for count in [50, 500, 2_000] {
      let sessions = (0..<count).map { index in
        testSession(id: "root-\(index)", updatedAt: Date(timeIntervalSince1970: Double((index * 37) % count)))
      }
      let parents = Dictionary(uniqueKeysWithValues: (0..<16).flatMap {
        [("child-\($0)", "root-\($0)"), ("nested-\($0)", "child-\($0)")]
      })
      var state = HomeFeature.State(server: testServer, snapshot: .init(
        projects: [], sessions: sessions,
        activeSessionIDs: Set((0..<16).map { "nested-\($0)" }), activeSessionParents: parents
      ))
      state.sessionDetail = nil
      state.attentionSessionIDs = ["root-20"]
      // Keep the old calculation as a same-binary control for timing noise.
      func repeatedAncestrySort() -> [OpenCodeSession] {
        state.sessions.sorted { a, b in
          let aHot = state.attentionSessionIDs.contains(a.id) || state.busySessionIDs.contains(a.id)
          let bHot = state.attentionSessionIDs.contains(b.id) || state.busySessionIDs.contains(b.id)
          return aHot != bHot ? aHot : a.updatedAt > b.updatedAt
        }
      }
      #expect(state.sessionsByPriority() == repeatedAncestrySort())
      for operation in ["priority_repeated_ancestry", "priority", "indicators", "drawer"] {
        var samples: [Double] = []
        var checksum = 0
        for run in 0..<8 {
          let start = ContinuousClock.now
          checksum += autoreleasepool {
            switch operation {
            case "priority_repeated_ancestry": repeatedAncestrySort().reduce(0) { $0 + $1.id.utf8.count }
            case "priority": state.sessionsByPriority().reduce(0) { $0 + $1.id.utf8.count }
            case "indicators": state.sessionIndicators.values.filter { $0 == .running }.count
            default: state.pinnedSessions.count + state.recentSessions.count
            }
          }
          let elapsed = start.duration(to: .now).components
          if run > 0 { samples.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15) }
          await Task.yield()
        }
        let median = samples.sorted()[samples.count / 2]
        let mad = samples.map { abs($0 - median) }.sorted()[samples.count / 2]
        print("METRIC home_\(operation)_\(count)_ms=\(median) mad=\(mad) checksum=\(checksum)")
        #expect(checksum > 0)
      }
    }
  }

  /// Opt-in Release benchmark for session switching, subagent push/pop,
  /// Catch Up card transitions, drawer row preparation, and per-action
  /// `.onChange` overhead in `HomeFeature`.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["HOME_CPU_BENCH"] == "1" || ProcessInfo.processInfo.environment["SWITCH_CPU_BENCH"] == "1"))
  func switchingCPUPerformance() async {
    defer {
      @Shared(.pinnedSessionKeys) var pinnedSessionKeys
      $pinnedSessionKeys.withLock { $0 = [] }
      @Shared(.mutedSessionKeys) var mutedSessionKeys
      $mutedSessionKeys.withLock { $0 = [] }
      @Shared(.manuallyUnreadSessionKeys) var manuallyUnreadSessionKeys
      $manuallyUnreadSessionKeys.withLock { $0 = [] }
    }
    let projects = (0..<8).map {
      OpenCodeProject(id: "proj_\($0)", name: "Project \($0)", directory: "/tmp/proj_\($0)")
    }
    let sampleItems: [OpenCodeTranscriptItem] = (0..<20).map { index in
      index.isMultiple(of: 2)
        ? .userText(id: "u-\(index)", text: "Prompt \(index)")
        : .assistantMarkdown(id: "a-\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply \(index)"))
    }
    let counts = ProcessInfo.processInfo.environment["FULL_SWITCH_BENCH"] == "1" ? [50, 500] : [50]
    for count in counts {
      let sessions = (0..<count).map { index in
        OpenCodeSession(
          id: "root-\(index)",
          title: "Session title \(index) with detail",
          projectID: "proj_\(index % projects.count)",
          directory: "/tmp/proj_\(index % projects.count)",
          updatedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double((index * 37) % count) * 60),
          idleMilliseconds: Int64(1_700_000_000_000 + index * 1_000),
          viewedMilliseconds: index < 12 ? nil : Int64(1_700_000_000_000 + index * 1_000)
        )
      }
      let parents = Dictionary(uniqueKeysWithValues: (0..<16).flatMap {
        [("child-\($0)", "root-\($0)"), ("nested-\($0)", "child-\($0)")]
      })
      var base = HomeFeature.State(server: testServer, snapshot: .init(
        projects: projects,
        sessions: sessions,
        activeSessionIDs: Set((0..<16).map { "nested-\($0)" }),
        activeSessionParents: parents
      ))
      base.hasConnected = true
      base.noticeReadiness = .settled
      base.attentionSessionIDs = ["root-2", "root-5"]
      base.$pinnedSessionKeys.withLock {
        $0 = (0..<6).map { base.sessionKey("root-\($0)") }
      }
      base.$mutedSessionKeys.withLock {
        $0 = Set((6..<10).map { base.sessionKey("root-\($0)") })
      }
      for index in 0..<HomeFeature.transcriptMemoryLimit {
        let root = sessions[index]
        let child = OpenCodeSession(
          id: "sub-\(index)", title: "Subagent \(index)",
          projectID: root.projectID, directory: root.directory,
          updatedAt: root.updatedAt, parentID: root.id
        )
        base.transcriptCache[root.id] = sampleItems
        var detail = base.makeDetail(for: root, cachedItems: sampleItems)
        detail.familySessions = [root, child]
        detail.familyTranscriptCache[child.id] = sampleItems
        detail.hasRenderedFirstContentFrame = true
        detail.initialTranscriptIsFresh = true
        base.sessionDetail = detail
        base.rememberSession()
      }

      await withDependencies {
        $0.inAppNoticeSettings = .constant(.all)
        $0.date.now = Date(timeIntervalSince1970: 1_700_100_000)
        $0.homeSnapshotDate = .constant(Date(timeIntervalSince1970: 1_700_100_000))
      } operation: {
        let reducer = HomeFeature()
        let operations = [
          "switch_cached",
          "content_batch",
          "subagent_push_pop",
          "catch_up_cycle",
          "drawer_row_prep",
          "content_batch_selectors",
          "derived_keys_before",
          "derived_keys",
        ]
        for operation in operations {
          var samples: [Double] = []
          var checksum = 0
          for run in 0..<8 {
            var working = base
            let start = ContinuousClock.now
            checksum += autoreleasepool {
              switch operation {
              case "switch_cached":
                for step in 0..<10 {
                  let target = "root-\(step % HomeFeature.transcriptMemoryLimit)"
                  _ = reducer.reduce(into: &working, action: .sessionTapped(target))
                }
                return working.sessionDetail?.items.count ?? 0

              case "content_batch":
                let activeID = working.sessionDetail?.session?.id ?? "root-0"
                for step in 0..<20 {
                  _ = reducer.reduce(
                    into: &working,
                    action: .sessionDetail(.presented(.contentBatch(
                      sessionID: activeID,
                      events: [.textDelta(messageID: "live-msg", ordinal: 0, delta: "tok\(step) ")]
                    )))
                  )
                }
                return working.sessionDetail?.items.count ?? 0

              case "subagent_push_pop":
                guard let root = working.sessionDetail?.session else { return 0 }
                let child = OpenCodeSession(
                  id: "sub-push", title: "Subagent push",
                  projectID: root.projectID, directory: root.directory,
                  updatedAt: root.updatedAt, parentID: root.id
                )
                working.sessionDetail?.familySessions = [root, child]
                working.sessionDetail?.familyTranscriptCache[child.id] = sampleItems
                for _ in 0..<10 {
                  _ = reducer.reduce(into: &working, action: .sessionDetail(.presented(.delegate(.openSubagent(child)))))
                  _ = reducer.reduce(into: &working, action: .subagentsPopped(toDepth: 0))
                }
                return working.subagentStack.count + (working.sessionDetail?.items.count ?? 0)

              case "catch_up_cycle":
                _ = reducer.reduce(into: &working, action: .catchUpTapped)
                for _ in 0..<6 {
                  guard let front = working.catchUp?.queue.first else { break }
                  _ = reducer.reduce(into: &working, action: .catchUpCardDismissed(sessionID: front, .keepUnread))
                }
                _ = reducer.reduce(into: &working, action: .catchUpUndoTapped)
                _ = reducer.reduce(into: &working, action: .catchUpExitTapped)
                return working.sessionDetail?.items.count ?? 0

              case "content_batch_selectors":
                // What Home's `.onChange` selectors cost per action, read before
                // and after each of 20 streamed batches and compared, as
                // `onChange` does, with the transcript's own work left out.
                // Live context: a dependency left at its test value resolves
                // slowly on every read, and each `@Shared` read resolves one.
                var changed = 0
                withDependencies { $0.context = .live } operation: {
                  for _ in 0..<20 {
                    let notice = reducer.noticeInput(working)
                    let threads = working.viewedNotificationThreads
                    let badge = working.appBadgePublication
                    let share = working.shareTargetsPublication
                    let system = working.systemPublication
                    let board = working.voiceSessionBoardInput
                    changed += notice == reducer.noticeInput(working) ? 0 : 1
                    changed += threads == working.viewedNotificationThreads ? 0 : 1
                    changed += badge == working.appBadgePublication ? 0 : 1
                    changed += share == working.shareTargetsPublication ? 0 : 1
                    changed += system == working.systemPublication ? 0 : 1
                    changed += board == working.voiceSessionBoardInput ? 0 : 1
                  }
                }
                return 1 + changed

              case "derived_keys_before":
                // Same-binary control: what those selectors derived per action
                // before they compared their sources instead (each publication
                // rebuilt the merged parent links, the viewed threads, the
                // server's ID and name), read before and after 20 batches.
                // (`@Shared` reads, the same before and after, are left out.)
                var acc = 0
                for _ in 0..<20 {
                  let parents = working.knownParents, threads = working.viewedNotificationThreads
                  let id = working.server.persistenceID, name = working.server.displayName
                  acc += parents == working.knownParents ? 1 : 0  // In-App Notices
                  acc += parents == working.knownParents ? 1 : 0  // the icon badge
                  acc += threads == working.viewedNotificationThreads ? 1 : 0
                  acc += id == working.server.persistenceID ? 1 : 0
                  acc += name == working.server.displayName ? 1 : 0
                  acc += id == working.server.persistenceID ? 1 : 0  // Siri and Spotlight
                }
                return acc

              case "derived_keys":
                var acc = 0
                for _ in 0..<20 {
                  let parents = working.parentSources, viewing = working.viewing, server = working.server
                  acc += parents == working.parentSources ? 1 : 0
                  acc += parents == working.parentSources ? 1 : 0
                  acc += viewing == working.viewing ? 1 : 0
                  acc += server == working.server ? 1 : 0
                  acc += server == working.server ? 1 : 0
                  acc += server == working.server ? 1 : 0
                }
                return acc

              default:
                // Exact row-level work performed when HomeView renders the drawer.
                let status = working.statusSnapshot()
                let catchUpList = working.sessions.filter { status.needsCatchUp($0) }
                let canMarkAll = catchUpList.contains { status.indicator(for: $0) == .unread }
                let pinned = working.pinnedSessions
                let recents = working.recentSessions
                var acc = (canMarkAll ? 1 : 0) + catchUpList.count
                for session in pinned + recents {
                  let ind = status.indicator(for: session)
                  let muted = status.isMuted(session.id)
                  let unread = status.isUnread(session)
                  let time = DrawerTimestamp.text(for: session.updatedAt)
                  acc += time.utf8.count + (muted ? 1 : 0) + (unread ? 2 : 0) + (ind == .running ? 3 : 0)
                }
                return acc
              }
            }
            let elapsed = start.duration(to: .now).components
            if run > 0 { samples.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15) }
          }
          let sorted = samples.sorted()
          let median = sorted[sorted.count / 2]
          let mad = sorted.map { abs($0 - median) }.sorted()[sorted.count / 2]
          print("METRIC home_\(operation)_\(count)_ms=\(median) mad=\(mad) checksum=\(checksum)")
          #expect(checksum > 0)
        }
      }
    }

    // Real workload recording benchmark (651 sessions: 57 roots, 594 subagents, 236 projects, 45 message histories).
    let workloadURL = URL(fileURLWithPath: "/Users/kit/code/home/artifacts/workload-recordings/workload-2026-10-13-20m.json")
    if let rawData = try? Data(contentsOf: workloadURL),
       let rootObj = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
       let initial = rootObj["initial"] as? [String: Any],
       let messagesBySession = initial["messagesBySession"] as? [String: [[String: Any]]] {
      let sortedSessions = messagesBySession
        .map { (id: $0.key, messages: $0.value) }
        .sorted { $0.messages.count != $1.messages.count ? $0.messages.count > $1.messages.count : $0.id < $1.id }
      let top10 = Array(sortedSessions.prefix(10))
      let settledBySession = rootObj["settledMessagesBySession"] as? [String: [[String: Any]]] ?? messagesBySession
      let settledTop10 = settledBySession
        .map { (id: $0.key, messages: $0.value) }
        .sorted { $0.messages.count != $1.messages.count ? $0.messages.count > $1.messages.count : $0.id < $1.id }
        .prefix(10)
      let settledPages: [(String, Data)] = settledTop10.compactMap { entry in
        let desc = Array(entry.messages.suffix(40).reversed())
        guard let data = try? JSONSerialization.data(withJSONObject: ["data": desc]) else { return nil }
        return (entry.id, data)
      }
      let pages30: [(String, Data)] = top10.compactMap { entry in
        let desc = Array(entry.messages.suffix(30).reversed())
        guard let data = try? JSONSerialization.data(withJSONObject: ["data": desc]) else { return nil }
        return (entry.id, data)
      }
      let pages12: [(String, Data)] = top10.compactMap { entry in
        let desc = Array(entry.messages.suffix(12).reversed())
        guard let data = try? JSONSerialization.data(withJSONObject: ["data": desc]) else { return nil }
        return (entry.id, data)
      }

      var decodedBySession: [String: [OpenCodeTranscriptItem]] = [:]
      for (kind, pages) in [("decode_settled40", settledPages), ("decode_30", pages30), ("decode_12", pages12)] {
        var samples: [Double] = []
        var checksum = 0
        for run in 0..<8 {
          let start = ContinuousClock.now
          checksum += autoreleasepool {
            var count = 0
            for (sid, data) in pages {
              if let items = try? OpenCodeClient.decodeTranscript(data) {
                count += items.count
                if run == 0, kind == "decode_30" { decodedBySession[sid] = items }
              }
            }
            return count
          }
          let elapsed = start.duration(to: .now).components
          if run > 0 { samples.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15) }
        }
        let sorted = samples.sorted()
        let median = sorted[sorted.count / 2]
        let mad = sorted.map { abs($0 - median) }.sorted()[sorted.count / 2]
        print("METRIC workload_\(kind)_top10_ms=\(median) mad=\(mad) checksum=\(checksum)")
      }

      // Cold-launch disk cache encode & decode on top 10 real workload sessions
      var diskSnapshot = CachedTranscriptSnapshots()
      let entries = top10.enumerated().compactMap { idx, entry -> CachedTranscriptSnapshots.Entry? in
        guard let items = decodedBySession[entry.id] else { return nil }
        return .init(
          serverID: testServer.persistenceID,
          sessionID: entry.id,
          updatedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(idx)),
          items: Array(items.suffix(SessionFeature.initialFetchLimit))
        )
      }
      diskSnapshot.replaceEntries(for: testServer.persistenceID, with: entries)
      if let encoded = diskSnapshot.encodedForPersistence() {
        print("METRIC workload_disk_cache_bytes=\(encoded.count) entries=\(entries.count)")
        var decodeSamples: [Double] = []
        var decodeChecksum = 0
        for run in 0..<8 {
          let start = ContinuousClock.now
          decodeChecksum += autoreleasepool {
            (try? JSONDecoder().decode(CachedTranscriptSnapshots.self, from: encoded).entries.count) ?? 0
          }
          let elapsed = start.duration(to: .now).components
          if run > 0 { decodeSamples.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15) }
        }
        let sorted = decodeSamples.sorted()
        let median = sorted[sorted.count / 2]
        let mad = sorted.map { abs($0 - median) }.sorted()[sorted.count / 2]
        print("METRIC workload_cold_disk_decode_ms=\(median) mad=\(mad) checksum=\(decodeChecksum)")
      }

      // Real 651-session workload HomeFeature state (57 roots, 594 subagents, 236 projects, 22 active)
      let rawProjects = (rootObj["projects"] as? [[String: Any]] ?? []).compactMap { p -> OpenCodeProject? in
        guard let id = p["id"] as? String, let dir = p["canonical"] as? String else { return nil }
        return OpenCodeProject(id: id, name: (p["name"] as? String) ?? id, directory: dir)
      }
      let allSessionsDict = rootObj["sessions"] as? [String: [String: Any]] ?? [:]
      var wParents: [String: String] = [:]
      for (sid, sdict) in allSessionsDict {
        if let pid = sdict["parentID"] as? String { wParents[sid] = pid }
      }
      let rawRoots = (initial["sessions"] as? [[String: Any]] ?? []).compactMap { s -> OpenCodeSession? in
        guard let id = s["id"] as? String,
              let projectID = s["projectID"] as? String,
              let loc = s["location"] as? [String: Any],
              let dir = loc["directory"] as? String,
              let time = s["time"] as? [String: Any],
              let updated = time["updated"] as? Double
        else { return nil }
        return OpenCodeSession(
          id: id,
          title: (s["title"] as? String) ?? id,
          projectID: projectID,
          directory: dir,
          updatedAt: Date(timeIntervalSince1970: updated / 1_000),
          idleMilliseconds: (time["idle"] as? NSNumber)?.int64Value,
          viewedMilliseconds: (time["viewed"] as? NSNumber)?.int64Value,
          parentID: s["parentID"] as? String
        )
      }
      let activeIDs = Set(initial["activeSessionIDs"] as? [String] ?? [])
      let rootsOnly = rawRoots.filter { $0.parentID == nil }
      for (prefix, sessionList) in [("workload_50roots", rootsOnly), ("workload", rawRoots)] {
        var wState = HomeFeature.State(server: testServer, snapshot: .init(
          projects: rawProjects,
          sessions: sessionList,
          activeSessionIDs: activeIDs,
          activeSessionParents: wParents
        ))
        wState.hasConnected = true
        wState.noticeReadiness = .settled
        wState.$pinnedSessionKeys.withLock {
          $0 = sessionList.prefix(6).map { wState.sessionKey($0.id) }
        }
        let cachedRootIDs = sessionList.prefix(HomeFeature.transcriptMemoryLimit).map(\.id)
        for (idx, rootID) in cachedRootIDs.enumerated() {
          guard let root = sessionList.first(where: { $0.id == rootID }) else { continue }
          let items = decodedBySession[rootID] ?? decodedBySession[top10[idx % max(1, top10.count)].id] ?? sampleItems
          let bounded = Array(items.suffix(SessionFeature.initialFetchLimit))
          wState.transcriptCache[rootID] = bounded
          var detail = wState.makeDetail(for: root, cachedItems: bounded)
          detail.hasRenderedFirstContentFrame = true
          detail.initialTranscriptIsFresh = true
          wState.sessionDetail = detail
          wState.rememberSession()
        }

        await withDependencies {
          $0.inAppNoticeSettings = .constant(.all)
          $0.date.now = Date(timeIntervalSince1970: 1_791_875_311)
          $0.homeSnapshotDate = .constant(Date(timeIntervalSince1970: 1_791_875_311))
        } operation: {
          let reducer = HomeFeature()
          for op in ["\(prefix)_switch_cached", "\(prefix)_content_batch", "\(prefix)_drawer_row_prep"] {
            var samples: [Double] = []
            var checksum = 0
            for run in 0..<8 {
              var working = wState
              let start = ContinuousClock.now
              checksum += autoreleasepool {
                switch op {
                case "\(prefix)_switch_cached":
                  for step in 0..<10 {
                    let target = cachedRootIDs[step % cachedRootIDs.count]
                    _ = reducer.reduce(into: &working, action: .sessionTapped(target))
                  }
                  return working.sessionDetail?.items.count ?? 0
                case "\(prefix)_content_batch":
                  let activeID = working.sessionDetail?.session?.id ?? cachedRootIDs[0]
                  for step in 0..<20 {
                    _ = reducer.reduce(
                      into: &working,
                      action: .sessionDetail(.presented(.contentBatch(
                        sessionID: activeID,
                        events: [.textDelta(messageID: "live-w", ordinal: 0, delta: "tok\(step) ")]
                      )))
                    )
                  }
                  return working.sessionDetail?.items.count ?? 0
                default:
                  let status = working.statusSnapshot()
                  let catchUpList = working.sessions.filter { status.needsCatchUp($0) }
                  let canMarkAll = catchUpList.contains { status.indicator(for: $0) == .unread }
                  let pinned = working.pinnedSessions
                  let recents = working.recentSessions
                  var acc = (canMarkAll ? 1 : 0) + catchUpList.count
                  for session in pinned + recents {
                    let ind = status.indicator(for: session)
                    let muted = status.isMuted(session.id)
                    let unread = status.isUnread(session)
                    let time = DrawerTimestamp.text(for: session.updatedAt)
                    acc += time.utf8.count + (muted ? 1 : 0) + (unread ? 2 : 0) + (ind == .running ? 3 : 0)
                  }
                  return acc
                }
              }
              let elapsed = start.duration(to: .now).components
              if run > 0 { samples.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15) }
            }
            let sorted = samples.sorted()
            let median = sorted[sorted.count / 2]
            let mad = sorted.map { abs($0 - median) }.sorted()[sorted.count / 2]
            print("METRIC \(op)_ms=\(median) mad=\(mad) checksum=\(checksum)")
            #expect(checksum > 0)
          }
        }
      }
    }
  }
}
