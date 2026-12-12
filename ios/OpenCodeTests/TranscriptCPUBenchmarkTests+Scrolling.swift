import Combine
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
import XCTest
@testable import OpenCode

extension TranscriptCPUBenchmarkTests {
  @MainActor
  func testMultiSessionStreamingScrollBenchmark() async throws {
    guard ProcessInfo.processInfo.environment["OPENCODE_RUN_BENCHMARKS"] == "1" else {
      throw XCTSkip("Set OPENCODE_RUN_BENCHMARKS=1 to run CPU benchmarks.")
    }
    try await Self.runMultiSessionStreamingScrollBenchmarks()
  }

  @MainActor
  func testDrawerScrollAndStreamingBenchmark() async throws {
    guard ProcessInfo.processInfo.environment["OPENCODE_RUN_Drawer_BENCH"] == "1"
      || ProcessInfo.processInfo.environment["OPENCODE_RUN_BENCHMARKS"] == "1" else {
      throw XCTSkip("Set OPENCODE_RUN_BENCHMARKS=1 to run CPU benchmarks.")
    }
    try await Self.runDrawerScrollAndStreamingBenchmarks()
  }

  @MainActor
  private static func runMultiSessionStreamingScrollBenchmarks() async throws {
    let baseTime = benchBaseTime
    let section = """
    ## Streaming response

    Keep **stable identities** while the reply grows. Read `Sources/Session.swift` and [the spec](docs/spec.pdf).
    """
    let blocks = OpenCodeMarkdownBlock.blocks(from: section)
    let session500Items = makeSession500Items(blocks: blocks, includeBackgroundShellAtTurn120: true)
    // Encode a realistic 80-message JSON payload (~120 KB) for transcript decodes.
    let wirePayloadData: Data = {
      let messages: [[String: Any]] = (0..<40).flatMap { turn -> [[String: Any]] in
        let t = Double((85 + turn) * 900)
        let uID = openCodeID(t, counter: 1)
        let aID = openCodeID(t + 15, counter: 2)
        return [
          [
            "id": uID,
            "sessionID": "ses_0",
            "type": "user",
            "text": "Inspect section \(turn) and update the implementation",
          ],
          [
            "id": aID,
            "sessionID": "ses_0",
            "type": "assistant",
            "content": [
              [
                "id": "call_\(turn)",
                "type": "tool",
                "name": "read",
                "state": [
                  "status": "completed",
                  "input": ["path": "OpenCode/SessionFeature.swift"],
                  "content": [["type": "text", "text": "M OpenCode/SessionFeature.swift"]],
                ],
              ],
              [
                "type": "text",
                "text": section + "\n\nMore detail for turn \(turn): `let x = \(turn)` and **bold summary**.",
              ],
            ],
          ],
        ]
      }
      return (try? JSONSerialization.data(withJSONObject: ["data": messages])) ?? Data("{\"data\":[]}".utf8)
    }()

    let streamSteps = 64
    let streamDeltas = makeOpenCodeStreamDeltas(sections: 2, lines: 128, steps: streamSteps)

    guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
      throw XCTSkip("No UIWindowScene available for scroll benchmark")
    }

    for sessionCount in [1, 3, 6] {
      let bgCount = sessionCount - 1
      let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
      let allProjects: [OpenCodeProject] = (0..<max(sessionCount, 6)).map { idx in
        OpenCodeProject(
          id: "proj_\(idx)",
          name: "worktree-\(idx)",
          directory: "/Users/kit/code/worktree-\(idx)"
        )
      }
      let allSessions: [OpenCodeSession] = (0..<24).map { idx in
        OpenCodeSession(
          id: "ses_\(idx)",
          title: "Session \(idx) streaming work",
          projectID: "proj_\(idx % allProjects.count)",
          directory: "/Users/kit/code/worktree-\(idx % allProjects.count)",
          updatedAt: baseTime.addingTimeInterval(Double(-idx * 30))
        )
      }
      let openSession = allSessions[0]
      let streamMessageID = openCodeID(Double(125 * 900 + 30), counter: 3)

      // Run 5 iterations (1 warmup + 4 measured)
      var frameTotals: [[Double]] = []
      var lastSummary: [String: Double] = [:]

      for run in 0..<5 {
        await Task.yield()
        OpenCodeMarkdownBlock.InlineCache.shared.clear()

        var sseDecodeOpenMs = 0.0
        var sseDecodeBgMs = 0.0
        var reducerOpenMs = 0.0
        var reducerBgMs = 0.0
        var restDecodeOpenMs = 0.0
        var restDecodeBgMs = 0.0
        var chromeDrawerMs = 0.0
        var projectionMs = 0.0
        var collectionApplyMs = 0.0
        var scrollLayoutMs = 0.0

        var openActions = 0
        var bgActions = 0
        var transcriptGetsOpen = 0
        var transcriptGetsBg = 0
        var permFormGets = 0
        var familyActiveGets = 0
        var snapshotAppliesOpen = 0
        var snapshotAppliesBg = 0
        var chromeReevals = 0
        var drawerReevals = 0

        var homeState = withDependencies {
          $0.date = .constant(baseTime)
          $0.homeSnapshotDate = .constant(baseTime)
        } operation: {
          var s = HomeFeature.State(
            server: server,
            snapshot: OpenCodeHomeSnapshot(
              projects: allProjects,
              sessions: allSessions,
              activeSessionIDs: Set((0..<sessionCount).map { "ses_\($0)" })
            )
          )
          s.hasConnected = true
          s.connectionStatus = .connected
          s.isEventStreamLive = true
          // Populate transcriptCache & disk cache for open + background sessions
          for idx in 0..<sessionCount {
            let sid = "ses_\(idx)"
            s.transcriptCache[sid] = Array(session500Items.suffix(80))
          }
          s.persistTranscriptCache(including: "ses_0")
          var detail = s.makeDetail(for: openSession, cachedItems: session500Items, reason: "bench")
          detail.visibleLimit = 500
          detail.browsingWindowStartID = session500Items[0].id
          detail.isVisible = true
          detail.hasRenderedFirstContentFrame = true
          detail.initialTranscriptIsFresh = true
          detail.shells = [
            OpenCodeShell(id: "sh_bg_1", command: "bun dev", sessionID: openSession.id, isUserCommand: false, isListed: true, startedAt: baseTime),
          ]
          s.noticeReadiness = .settled
          s.isEventStreamLive = true
          s.sessionDetail = detail
          return s
        }

        var appState = withDependencies {
          $0.continuousClock = ImmediateClock()
          $0.date = .constant(baseTime)
          $0.homeSnapshotDate = .constant(baseTime)
        } operation: {
          var app = AppFeature.State()
          app.load(server)
          app.connection = .connected
          app.home = homeState
          return app
        }
        let appFeature = withDependencies {
          $0.continuousClock = ImmediateClock()
          $0.date = .constant(baseTime)
          $0.homeSnapshotDate = .constant(baseTime)
        } operation: {
          AppFeature()
        }

        // Set up controller + view projection in a window
        let store = Store(initialState: appState.home!.sessionDetail!) {
          Reduce<SessionFeature.State, SessionFeature.Action> { _, _ in .none }
        }
        let bridge = SessionScrollEdgeBridge()
        let projectionCache = SessionTranscriptView.ProjectionCache()
        let transcriptView = SessionTranscriptView(
          store: store,
          scrollEdgeBridge: bridge,
          dismissKeyboard: {},
          onPreviewImage: { _ in },
          onOpenFile: { _ in },
          top: .init()
        )
        let initialConfig = transcriptView.configuration(using: projectionCache)
        let controller = TranscriptListViewController(
          configuration: initialConfig,
          composerHeight: 80,
          scrollEdgeBridge: bridge,
          top: .init(),
          reduceMotion: true,
          setShowsJumpButton: { _ in },
          dismissKeyboard: {},
          onPreviewImage: { _ in },
          send: { _ in }
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        defer { window.isHidden = true }

        guard let scrollView = controller.view as? UICollectionView else { continue }
        controller.isAssistiveScrolling = { true }
        let startBottom = max(0, scrollView.contentSize.height - scrollView.bounds.height)
        scrollView.contentOffset.y = max(0, startBottom - 600)
        controller.view.layoutIfNeeded()

        var prevHomeStatusKey = (
          appState.home!.sessions,
          appState.home!.activeSessionIDs,
          appState.home!.activeSessionParents,
          appState.home!.attentionSessionIDs,
          appState.home!.transcriptCache.count
        )
        var bgRefreshStartedStep: [Int: Int] = [:]
        var chromeNeedsRearm = true
        func armChromeObservation() {
          guard chromeNeedsRearm, let d = appState.home?.sessionDetail else { return }
          chromeNeedsRearm = false
          withObservationTracking {
            _ = d.errorMessage
            _ = d.isTranscriptLoading
            _ = d.hasBackgroundWork
            _ = d.backgroundShells
            _ = d.canChooseProject
          } onChange: {
            MainActor.assumeIsolated {
              chromeNeedsRearm = true
            }
          }
        }
        armChromeObservation()

        struct BenchBatcher {
          var pending: [String: [OpenCodeLiveContentEvent]] = [:]
          mutating func append(_ event: OpenCodeServerEvent) -> [OpenCodeServerEvent] {
            guard case let .contentBatch(sessionID, events) = event else {
              var out: [OpenCodeServerEvent]
              if let targetSessionID = event.targetSessionID {
                if let batch = pending.removeValue(forKey: targetSessionID), !batch.isEmpty {
                  out = [.contentBatch(sessionID: targetSessionID, events: batch)]
                } else {
                  out = []
                }
              } else {
                out = flush()
              }
              out.append(event)
              return out
            }
            pending[sessionID, default: []].appendCoalescingDeltas(events)
            if (pending[sessionID]?.count ?? 0) >= 256 {
              if let batch = pending.removeValue(forKey: sessionID), !batch.isEmpty {
                return [.contentBatch(sessionID: sessionID, events: batch)]
              }
            }
            if pending.values.reduce(0, { $0 + $1.count }) >= 256 {
              return flush()
            }
            return []
          }
          mutating func flush() -> [OpenCodeServerEvent] {
            guard !pending.isEmpty else { return [] }
            let batches = pending
            pending.removeAll(keepingCapacity: true)
            return batches.compactMap { sessionID, events in
              events.isEmpty ? nil : .contentBatch(sessionID: sessionID, events: events)
            }
          }
        }
        func isEffectNone<A>(_ effect: Effect<A>) -> Bool {
          guard let op = Mirror(reflecting: effect).children.first?.value else { return true }
          return Mirror(reflecting: op).children.isEmpty
        }
        func hasJustPublisher(_ root: Any) -> Bool {
          var cur = root
          for _ in 0..<24 {
            if cur is AnyJustPublisher {
              return true
            }
            if let binary = cur as? AnyBinaryMergePublisher {
              return hasJustPublisher(binary.firstPublisher) || hasJustPublisher(binary.secondPublisher)
            }
            if let mergeMany = cur as? AnyMergeManyPublisher {
              return mergeMany.publishersList.contains { hasJustPublisher($0) }
            }
            if let wrapper = cur as? AnyUpstreamPublisher {
              cur = wrapper.makeInnerPublisher()
              continue
            }
            let children = Mirror(reflecting: cur).children
            if let next = children.first(where: { $0.label == "upstream" || $0.label == "base" })?.value
              ?? children.first?.value {
              cur = next
            } else {
              break
            }
          }
          return cur is AnyJustPublisher
        }
        func effectContainsJust<A>(_ effect: Effect<A>) -> Bool {
          guard let op = Mirror(reflecting: effect).children.first?.value,
                let first = Mirror(reflecting: op).children.first,
                first.label == "publisher"
          else { return false }
          return hasJustPublisher(first.value)
        }
        func countPublishers(_ root: Any) -> Int {
          var cur = root
          for _ in 0..<24 {
            if let binary = cur as? AnyBinaryMergePublisher {
              return countPublishers(binary.firstPublisher) + countPublishers(binary.secondPublisher)
            }
            if let mergeMany = cur as? AnyMergeManyPublisher {
              return mergeMany.publishersList.reduce(0) { $0 + countPublishers($1) }
            }
            if let wrapper = cur as? AnyUpstreamPublisher {
              cur = wrapper.makeInnerPublisher()
              continue
            }
            let children = Mirror(reflecting: cur).children
            if let next = children.first(where: { $0.label == "upstream" || $0.label == "base" })?.value
              ?? children.first?.value {
              cur = next
            } else {
              break
            }
          }
          return 1
        }
        func mergedPublisherCount<A>(_ effect: Effect<A>) -> Int {
          guard let op = Mirror(reflecting: effect).children.first?.value,
                let first = Mirror(reflecting: op).children.first
          else { return 0 }
          guard first.label == "publisher" else { return 1 }
          return countPublishers(first.value)
        }
        var batcher = BenchBatcher()
        let jsonDecoder = JSONDecoder()
        var perFrameMs: [Double] = []
        perFrameMs.reserveCapacity(streamSteps)

        for step in 0..<streamSteps {
          let frameStart = ContinuousClock.now
          autoreleasepool {
            // 1. SSE frame decode + EventBatcher for open session + bg sessions
            var producedEvents: [(isOpen: Bool, event: OpenCodeServerEvent)] = []
            let tDecode0 = ContinuousClock.now
            let openFrame = Data(#"{"type":"session.text.delta","data":{"sessionID":"ses_0","assistantMessageID":"\#(streamMessageID)","ordinal":0,"delta":\#(String(decoding: (try? JSONEncoder().encode(streamDeltas[step])) ?? Data("\"\"".utf8), as: UTF8.self))}}"#.utf8)
            if let decoded = try? OpenCodeClient.decodeStreamFrame(openFrame, decoder: jsonDecoder) {
              for out in batcher.append(decoded) {
                let isOpen: Bool = if case let .contentBatch(sid, _) = out { sid == "ses_0" } else { false }
                producedEvents.append((isOpen, out))
              }
            }
            sseDecodeOpenMs += ms(tDecode0.duration(to: .now))

            if bgCount > 0 {
              let tDecodeBg = ContinuousClock.now
              for bgIdx in 1...bgCount {
                let bgSID = "ses_\(bgIdx)"
                let bgMsgID = "msg_bg_\(bgIdx)"
                let bgFrame = Data(#"{"type":"session.text.delta","data":{"sessionID":"\#(bgSID)","assistantMessageID":"\#(bgMsgID)","ordinal":0,"delta":\#(String(decoding: (try? JSONEncoder().encode(streamDeltas[step])) ?? Data("\"\"".utf8), as: UTF8.self))}}"#.utf8)
                if let decoded = try? OpenCodeClient.decodeStreamFrame(bgFrame, decoder: jsonDecoder) {
                  for out in batcher.append(decoded) {
                    let isOpen: Bool = if case let .contentBatch(sid, _) = out { sid == "ses_0" } else { false }
                    producedEvents.append((isOpen, out))
                  }
                }
                // Every 8 steps, a background session emits a durable tool boundary or step boundary
                if (step + bgIdx).isMultiple(of: 8) {
                  let boundaryFrame = Data(#"{"type":"session.tool.called","data":{"sessionID":"\#(bgSID)","assistantMessageID":"\#(bgMsgID)","id":"tool_\#(step)","input":{},"executed":false}}"#.utf8)
                  if let decoded = try? OpenCodeClient.decodeStreamFrame(boundaryFrame, decoder: jsonDecoder) {
                    for out in batcher.append(decoded) {
                      let isOpen: Bool = if case let .contentBatch(sid, _) = out { sid == "ses_0" } else { false }
                      producedEvents.append((isOpen, out))
                    }
                  }
                }
                // Every 16 steps, a background session finishes a step/spawns a subagent, then resumes 4 steps later
                if (step + bgIdx * 3).isMultiple(of: 16) {
                  for out in batcher.append(.executionEnded(sessionID: bgSID)) {
                    let isOpen: Bool = if case let .contentBatch(sid, _) = out { sid == "ses_0" } else { false }
                    producedEvents.append((isOpen, out))
                  }
                  for out in batcher.append(.sessionCreated(sessionID: "ses_sub_\(bgIdx)_\(step)", parentID: bgSID)) {
                    let isOpen: Bool = if case let .contentBatch(sid, _) = out { sid == "ses_0" } else { false }
                    producedEvents.append((isOpen, out))
                  }
                } else if (step + bgIdx * 3 + 12).isMultiple(of: 16) {
                  for out in batcher.append(.executionStarted(sessionID: bgSID)) {
                    let isOpen: Bool = if case let .contentBatch(sid, _) = out { sid == "ses_0" } else { false }
                    producedEvents.append((isOpen, out))
                  }
                }
              }
              sseDecodeBgMs += ms(tDecodeBg.duration(to: .now))
            }

            let tFlush = ContinuousClock.now
            for out in batcher.flush() {
              let isOpen: Bool = if case let .contentBatch(sid, _) = out { sid == "ses_0" } else { false }
              producedEvents.append((isOpen, out))
            }
            sseDecodeOpenMs += ms(tFlush.duration(to: .now))

            // 2. Dispatch events through AppFeature -> HomeFeature -> SessionFeature reducers
            var configDirtyFromOpen = false
            var configDirtyFromBg = false
            let beforeSubagents = appState.home?.sessionDetail?.transcriptSubagents
            appState.home?.sessionDetail?.familyReadAt = baseTime

            withDependencies {
              $0.continuousClock = ImmediateClock()
              $0.date = .constant(baseTime)
              $0.homeSnapshotDate = .constant(baseTime)
            } operation: {
              for (isOpen, ev) in producedEvents {
                if isOpen {
                  let t0 = ContinuousClock.now
                  if case let .contentBatch(sid, events) = ev {
                    _ = appFeature._reduce(into: &appState, action: .home(.serverEvent(ev)))
                    _ = appFeature._reduce(into: &appState, action: .home(.sessionDetail(.presented(.contentBatch(sessionID: sid, events: events)))))
                    openActions += 2
                    configDirtyFromOpen = true
                  }
                  reducerOpenMs += ms(t0.duration(to: .now))
                } else {
                  let t0 = ContinuousClock.now
                  let wasRefreshing = appState.home!.refreshingTranscripts
                  let evEffect = appFeature._reduce(into: &appState, action: .home(.serverEvent(ev)))
                  reducerBgMs += ms(t0.duration(to: .now))
                  bgActions += 1

                  switch ev {
                  case let .sessionCreated(_, parentID) where parentID != nil:
                    // If HomeFeature invalidated open session's familyReadAt, it triggered .familyRefreshRequested on open session:
                    if appState.home?.sessionDetail?.familyReadAt == nil {
                      familyActiveGets += 2
                      appState.home?.sessionDetail?.familyReadAt = baseTime
                    }
                  case let .executionStarted(sid):
                    if effectContainsJust(evEffect) {
                      let t1 = ContinuousClock.now
                      _ = appFeature._reduce(into: &appState, action: .home(.sessionDetail(.presented(.familyRunStateChanged(sessionID: sid, isRunning: true)))))
                      reducerBgMs += ms(t1.duration(to: .now))
                      bgActions += 1
                    }
                  case let .executionEnded(sid):
                    let t1 = ContinuousClock.now
                    let forwardedFamilyRun = effectContainsJust(evEffect)
                    if forwardedFamilyRun {
                      _ = appFeature._reduce(into: &appState, action: .home(.sessionDetail(.presented(.familyRunStateChanged(sessionID: sid, isRunning: false)))))
                      bgActions += 1
                      familyActiveGets += 2
                    }
                    // Simulate the resulting snapshotRefreshed when executionEnded triggers refreshSnapshot
                    let snap = OpenCodeHomeSnapshot(
                      projects: allProjects,
                      sessions: allSessions,
                      activeSessionIDs: appState.home!.activeSessionIDs,
                      activeSessionParents: appState.home!.activeSessionParents
                    )
                    let prevAttnDirs = HomeFeature.attentionDirectories(appState.home!)
                    let snapEffect = appFeature._reduce(into: &appState, action: .home(.snapshotRefreshed(snap)))
                    reducerBgMs += ms(t1.duration(to: .now))
                    bgActions += 1
                    let attnDirs = HomeFeature.attentionDirectories(appState.home!)
                    if prevAttnDirs != attnDirs || mergedPublisherCount(snapEffect) >= 4 {
                      permFormGets += attnDirs.count * 2
                    }
                  case let .contentBatch(bgSID, _):
                    // Track when HomeFeature starts or debounces a cached transcript refresh for bgSID:
                    let bgIdx = Int(bgSID.dropFirst(4)) ?? 1
                    if !wasRefreshing.contains(bgSID) || !isEffectNone(evEffect),
                       appState.home!.refreshingTranscripts.contains(bgSID) {
                      bgRefreshStartedStep[bgIdx] = step
                    }
                    if let startStep = bgRefreshStartedStep[bgIdx],
                       appState.home!.refreshingTranscripts.contains(bgSID),
                       step - startStep >= 16 {
                      bgRefreshStartedStep[bgIdx] = nil
                      transcriptGetsBg += 1
                      let td0 = ContinuousClock.now
                      let decodedItems = (try? OpenCodeClient.decodeTranscriptPage(wirePayloadData).items) ?? []
                      restDecodeBgMs += ms(td0.duration(to: .now))
                      let tr0 = ContinuousClock.now
                      _ = appFeature._reduce(into: &appState, action: .home(.cachedTranscriptRefreshed(sessionID: bgSID, items: decodedItems)))
                      reducerBgMs += ms(tr0.duration(to: .now))
                      bgActions += 1
                    }
                  default:
                    break
                  }
                }
              }
            }

            if appState.home?.sessionDetail?.transcriptSubagents != beforeSubagents {
              configDirtyFromBg = true
            }

            // 3. Evaluate SwiftUI chrome & drawer invalidations caused by state changes
            let tChrome = ContinuousClock.now
            if chromeNeedsRearm {
              chromeReevals += 1
              armChromeObservation()
              if let detail = appState.home?.sessionDetail {
                _ = detail.workingRunSignal
              }
            }
            let currentHome = appState.home!
            let nextHomeStatusKey = (
              currentHome.sessions,
              currentHome.activeSessionIDs,
              currentHome.activeSessionParents,
              currentHome.attentionSessionIDs,
              currentHome.transcriptCache.count
            )
            if nextHomeStatusKey.0 != prevHomeStatusKey.0
              || nextHomeStatusKey.1 != prevHomeStatusKey.1
              || nextHomeStatusKey.2 != prevHomeStatusKey.2
              || nextHomeStatusKey.3 != prevHomeStatusKey.3 {
              prevHomeStatusKey = nextHomeStatusKey
              _ = currentHome.drawerBadge(excluding: openSession.id)
              // When drawer is closed (`!isDrawerOpen`), check if drawer body still re-evaluates:
              if currentHome.isDrawerOpen {
                let status = currentHome.statusSnapshot()
                _ = currentHome.pinnedSessions
                _ = currentHome.recentSessions.map { status.indicator(for: $0) }
                drawerReevals += 1
              }
            }
            chromeDrawerMs += ms(tChrome.duration(to: .now))

            // 4. Transcript projection (SessionTranscriptView.ProjectionCache)
            let tProj = ContinuousClock.now
            let d = appState.home!.sessionDetail!
            let visible = projectionCache.resolveVisibleItems(
              items: d.items,
              visibleLimit: d.visibleLimit,
              browsingWindowStartID: d.browsingWindowStartID,
              revertMessageID: d.session?.revertMessageID,
              compute: { d.visibleItems }
            )
            let (entries, newMessages) = projectionCache.resolveEntries(
              visibleItems: visible,
              allItems: d.items,
              showsWorking: d.isRunning,
              failedFinale: false,
              models: d.models,
              sentNow: d.isDraft || d.draftBecameSessionID != nil ? true : nil,
              mark: d.newMessages,
              now: baseTime
            )
            var config = initialConfig
            config.entries = entries
            config.newMessages = newMessages
            config.subagents = d.transcriptSubagents
            config.isLoading = d.isTranscriptLoading
            config.showsEmptyState = d.showsEmptyState
            config.isRunning = d.isRunning
            config.hasPendingRequests = d.hasPendingRequests
            config.showsMoveToBackground = d.showsMoveToBackground
            projectionMs += ms(tProj.duration(to: .now))

            // 5. Collection view update / diff / snapshot_apply
            let tApply = ContinuousClock.now
            controller.update(
              configuration: config,
              composerHeight: 80,
              top: .init(),
              reduceMotion: true,
              jumpRequest: 0
            )
            if configDirtyFromOpen { snapshotAppliesOpen += 1 }
            if configDirtyFromBg { snapshotAppliesBg += 1 }
            collectionApplyMs += ms(tApply.duration(to: .now))

            // 6. Scripted scroll step up (steps 0..<32) and down (steps 32..<64) + layoutIfNeeded
            let tScroll = ContinuousClock.now
            let deltaY: CGFloat = step < 32 ? -45 : 45
            scrollView.contentOffset.y = max(0, scrollView.contentOffset.y + deltaY)
            controller.view.layoutIfNeeded()
            scrollLayoutMs += ms(tScroll.duration(to: .now))
          }
          perFrameMs.append(ms(frameStart.duration(to: .now)))
        }

        if run > 0 {
          frameTotals.append(perFrameMs)
          let totalMs = perFrameMs.reduce(0, +)
          let sortedFrames = perFrameMs.sorted()
          let p95 = sortedFrames[Int(Double(sortedFrames.count - 1) * 0.95)]
          let maxFrame = sortedFrames.last ?? 0
          let hitch120 = Double(perFrameMs.filter { $0 > 8.33 }.count) / Double(perFrameMs.count) * 100.0
          let hitch60 = Double(perFrameMs.filter { $0 > 16.67 }.count) / Double(perFrameMs.count) * 100.0
          lastSummary = [
            "total_ms": totalMs,
            "mean_frame_ms": totalMs / Double(streamSteps),
            "p95_frame_ms": p95,
            "max_frame_ms": maxFrame,
            "hitch_120hz_pct": hitch120,
            "hitch_60hz_pct": hitch60,
            "sse_decode_open_ms": sseDecodeOpenMs,
            "sse_decode_bg_ms": sseDecodeBgMs,
            "reducer_open_ms": reducerOpenMs,
            "reducer_bg_ms": reducerBgMs,
            "rest_decode_open_ms": restDecodeOpenMs,
            "rest_decode_bg_ms": restDecodeBgMs,
            "chrome_drawer_ms": chromeDrawerMs,
            "projection_ms": projectionMs,
            "collection_apply_ms": collectionApplyMs,
            "scroll_layout_ms": scrollLayoutMs,
            "open_actions": Double(openActions),
            "bg_actions": Double(bgActions),
            "transcript_gets_open": Double(transcriptGetsOpen),
            "transcript_gets_bg": Double(transcriptGetsBg),
            "perm_form_gets": Double(permFormGets),
            "family_active_gets": Double(familyActiveGets),
            "snapshot_applies_open": Double(snapshotAppliesOpen),
            "snapshot_applies_bg": Double(snapshotAppliesBg),
            "chrome_reevals": Double(chromeReevals),
            "drawer_reevals": Double(drawerReevals),
          ]
        }
      }

      let allMeans = frameTotals.map { $0.reduce(0, +) / Double(streamSteps) }.sorted()
      let medianMeanFrame = allMeans[allMeans.count / 2]
      print(String(
        format: "MULTISESSION_BENCH sessions=%d median_frame_ms=%.3f total_ms=%.2f p95_frame_ms=%.2f max_frame_ms=%.2f hitch120_pct=%.1f hitch60_pct=%.1f | projection_ms=%.2f collection_apply_ms=%.2f scroll_layout_ms=%.2f reducer_open_ms=%.2f reducer_bg_ms=%.2f rest_decode_bg_ms=%.2f chrome_drawer_ms=%.2f sse_open_ms=%.2f sse_bg_ms=%.2f | open_actions=%d bg_actions=%d bg_transcript_gets=%d perm_form_gets=%d family_gets=%d snap_open=%d snap_bg=%d chrome_reevals=%d drawer_reevals=%d",
        sessionCount,
        medianMeanFrame,
        lastSummary["total_ms"] ?? 0,
        lastSummary["p95_frame_ms"] ?? 0,
        lastSummary["max_frame_ms"] ?? 0,
        lastSummary["hitch_120hz_pct"] ?? 0,
        lastSummary["hitch_60hz_pct"] ?? 0,
        lastSummary["projection_ms"] ?? 0,
        lastSummary["collection_apply_ms"] ?? 0,
        lastSummary["scroll_layout_ms"] ?? 0,
        lastSummary["reducer_open_ms"] ?? 0,
        lastSummary["reducer_bg_ms"] ?? 0,
        lastSummary["rest_decode_bg_ms"] ?? 0,
        lastSummary["chrome_drawer_ms"] ?? 0,
        lastSummary["sse_decode_open_ms"] ?? 0,
        lastSummary["sse_decode_bg_ms"] ?? 0,
        Int(lastSummary["open_actions"] ?? 0),
        Int(lastSummary["bg_actions"] ?? 0),
        Int(lastSummary["transcript_gets_bg"] ?? 0),
        Int(lastSummary["perm_form_gets"] ?? 0),
        Int(lastSummary["family_active_gets"] ?? 0),
        Int(lastSummary["snapshot_applies_open"] ?? 0),
        Int(lastSummary["snapshot_applies_bg"] ?? 0),
        Int(lastSummary["chrome_reevals"] ?? 0),
        Int(lastSummary["drawer_reevals"] ?? 0)
      ))
      XCTAssertGreaterThan(medianMeanFrame, 0)
    }
  }

  @MainActor
  private static func pumpMainRunLoop(_ seconds: TimeInterval) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
  }

  @MainActor
  private static func findDrawerScrollView(in root: UIView) -> UIScrollView? {
    if let scroll = root as? UIScrollView,
       scroll.accessibilityIdentifier != "transcript-list",
       scroll.bounds.width > 100,
       scroll.bounds.width <= 360 {
      return scroll
    }
    for subview in root.subviews {
      if let found = findDrawerScrollView(in: subview) {
        return found
      }
    }
    return nil
  }

  @MainActor
  private static func runDrawerScrollAndStreamingBenchmarks() async throws {
    guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
      throw XCTSkip("No UIWindowScene available for drawer scroll benchmark")
    }

    let baseTime = benchBaseTime
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
    let projects: [OpenCodeProject] = (0..<8).map { idx in
      OpenCodeProject(
        id: "proj_\(idx)",
        name: "project-\(idx)",
        directory: "/Users/kit/code/project-\(idx)"
      )
    }
    let sessions: [OpenCodeSession] = (0..<60).map { idx in
      // Spread updatedAt across Today, Yesterday, this week, and older dates
      let ageSeconds: Double = switch idx {
      case 0..<15: Double(-idx * 180)
      case 15..<30: Double(-86_400 - (idx - 15) * 600)
      case 30..<45: Double(-86_400 * 3 - (idx - 30) * 1_800)
      default: Double(-86_400 * 14 - (idx - 45) * 3_600)
      }
      let updatedAt = baseTime.addingTimeInterval(ageSeconds)
      let idleMs = Int64(updatedAt.timeIntervalSince1970 * 1_000)
      // Mark some sessions unread and some read
      let viewedMs: Int64? = (idx % 5 == 2) ? (idleMs - 5_000) : idleMs
      return OpenCodeSession(
        id: "ses_\(idx)",
        title: "Session \(idx): Drawer scroll performance investigation and streaming load",
        projectID: projects[idx % projects.count].id,
        directory: projects[idx % projects.count].directory,
        updatedAt: updatedAt,
        idleMilliseconds: idleMs,
        viewedMilliseconds: viewedMs
      )
    }
    let activeIDs: Set<String> = [
      "ses_0", "ses_1", "ses_2", "ses_3", "ses_4", "ses_5",
      "ses_sub_1", "ses_sub_2", "ses_sub_3", "ses_sub_4",
    ]
    let activeParents: [String: String] = [
      "ses_sub_1": "ses_1",
      "ses_sub_2": "ses_2",
      "ses_sub_3": "ses_3",
      "ses_sub_4": "ses_4",
    ]
    let initialItems: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_u1", text: "Profile the drawer scroll at 60 sessions"),
      .assistantMarkdown(
        id: "msg_a1-text-0",
        blocks: OpenCodeMarkdownBlock.blocks(from: "Streaming response with **bold** and `inline code`.")
      ),
    ]

    // 1. Micro-benchmarks of individual culprits across 64 frames x 60 sessions
    var microState = withDependencies {
      $0.date = .constant(baseTime)
      $0.homeSnapshotDate = .constant(baseTime)
    } operation: {
      var s = HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: projects,
          sessions: sessions,
          activeSessionIDs: activeIDs,
          activeSessionParents: activeParents
        )
      )
      s.hasConnected = true
      s.connectionStatus = .connected
      s.isEventStreamLive = true
      s.isDrawerOpen = true
      s.attentionSessionIDs = ["ses_6", "ses_7"]
      s.$pinnedSessionKeys.withLock {
        $0 = (0..<6).map { s.sessionKey("ses_\($0)") }
      }
      s.$mutedSessionKeys.withLock {
        $0 = Set(["ses_10", "ses_20"].map { s.sessionKey($0) })
      }
      return s
    }
    defer {
      microState.$pinnedSessionKeys.withLock { $0 = [] }
      microState.$mutedSessionKeys.withLock { $0 = [] }
    }

    await benchmarkMainActor("drawer_culprit4_timestamp_60x_64f_ms") {
      var acc = 0
      for _ in 0..<64 {
        for session in sessions {
          let t = DrawerTimestamp.text(for: session.updatedAt, now: baseTime)
          acc &+= t.utf8.count
        }
      }
      return acc
    }

    await benchmarkMainActor("drawer_culprit4_status_and_lists_60x_64f_ms") {
      var acc = 0
      for _ in 0..<64 {
        let status = microState.statusSnapshot()
        let catchUp = microState.sessions.filter { status.needsCatchUp($0) }
        let pinned = microState.pinnedSessions
        let recent = microState.recentSessions
        for session in pinned + recent {
          let ind = status.indicator(for: session)
          let muted = status.isMuted(session.id)
          let unread = status.isUnread(session)
          let proj = OpenCodeProject.resolved(for: session, in: microState.projects)
          acc &+= proj.name.utf8.count &+ (ind == .running ? 3 : 0) &+ (muted ? 1 : 0) &+ (unread ? 2 : 0) &+ catchUp.count
        }
      }
      return acc
    }

    await benchmarkMainActor("drawer_culprit5_backdrop_blur_stops_64f_ms") {
      var acc = 0
      let bg = Color(.systemBackground)
      for step in 0..<64 {
        let scrolled = CGFloat(step) * 22.0
        let revealed = Double(min(scrolled / 19.0, 1.0))
        let strengths = DrawerEdgeBlur.strengths(fadeStart: 108.0 / 127.0, curve: .smoothstep, edge: .top)
        let stops = DrawerHeaderBackdrop.stops(
          background: bg,
          safeStop: 59.0 / 127.0,
          washStop: 95.0 / 127.0,
          washOpacity: 0.88,
          curve: .smoothstep
        )
        acc &+= strengths.count &+ stops.count &+ Int(revealed * 10)
      }
      return acc
    }

    // 2. End-to-end UIWindow + HomeView + open drawer List scroll benchmarks:
    //    - "scroll_only": 64 scroll frames across 60 sessions (6 running spinners + subagents)
    //    - "scroll_plus_streaming": 64 scroll frames + 64 streaming batches across open + 5 bg sessions
    //    - "pre_streaming_perf_sim": 64 scroll frames + 64 streaming batches + un-debounced bg REST decode / uncached reducer rebuilds (simulating ad5c8b20~1)
    let wirePayloadData: Data = {
      let messages: [[String: Any]] = (0..<30).flatMap { turn -> [[String: Any]] in
        [
          ["id": "msg_u_\(turn)", "sessionID": "ses_1", "type": "user", "text": "Prompt \(turn)"],
          [
            "id": "msg_a_\(turn)",
            "sessionID": "ses_1",
            "type": "assistant",
            "content": [["type": "text", "text": "Reply \(turn) with **markdown** and `code`."]],
          ],
        ]
      }
      return (try? JSONSerialization.data(withJSONObject: ["data": messages])) ?? Data("{\"data\":[]}".utf8)
    }()

    for mode in ["scroll_only", "scroll_plus_streaming", "pre_streaming_perf_sim"] {
      let steps = 64
      var runFrameTotals: [[Double]] = []
      var lastScrollMs = 0.0
      var lastStreamMs = 0.0
      var lastHomeEvals = 0
      var lastDrawerEvals = 0
      var lastRowEvals = 0
      var lastBackdropEvals = 0

      for run in 0..<4 {
        await Task.yield()
        var initialHome = withDependencies {
          $0.date = .constant(baseTime)
          $0.homeSnapshotDate = .constant(baseTime)
        } operation: {
          var s = HomeFeature.State(
            server: server,
            snapshot: OpenCodeHomeSnapshot(
              projects: projects,
              sessions: sessions,
              activeSessionIDs: activeIDs,
              activeSessionParents: activeParents
            )
          )
          s.hasConnected = true
          s.connectionStatus = .connected
          s.isEventStreamLive = true
          s.isDrawerOpen = true
          s.noticeReadiness = .settled
          s.attentionSessionIDs = ["ses_6", "ses_7"]
          s.$pinnedSessionKeys.withLock {
            $0 = (0..<6).map { s.sessionKey("ses_\($0)") }
          }
          s.$mutedSessionKeys.withLock {
            $0 = Set(["ses_10", "ses_20"].map { s.sessionKey($0) })
          }
          for idx in 0..<6 {
            s.transcriptCache["ses_\(idx)"] = initialItems
          }
          var detail = s.makeDetail(for: sessions[0], cachedItems: initialItems, reason: "bench")
          detail.isVisible = true
          detail.hasRenderedFirstContentFrame = true
          detail.initialTranscriptIsFresh = true
          detail.streamIsHealthy = true
          s.sessionDetail = detail
          return s
        }
        defer {
          initialHome.$pinnedSessionKeys.withLock { $0 = [] }
          initialHome.$mutedSessionKeys.withLock { $0 = [] }
        }

        let homeFeature = HomeFeature()
        let store = Store(initialState: initialHome) {
          Reduce<HomeFeature.State, HomeFeature.Action> { state, action in
            switch action {
            case .task,
                 .notificationSettingsRequested,
                 .systemPublishRequested,
                 .sessionDetail(.presented(.task)):
              return .none
            default:
              _ = homeFeature._reduce(into: &state, action: action)
              return .none
            }
          }
        } withDependencies: {
          $0.continuousClock = ImmediateClock()
          $0.date = .constant(baseTime)
          $0.homeSnapshotDate = .constant(baseTime)
        }

        let host = UIHostingController(rootView: HomeView(store: store, initiallyOpenDrawer: true))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        pumpMainRunLoop(0.02)
        host.view.layoutIfNeeded()
        defer {
          window.rootViewController = nil
          window.isHidden = true
          pumpMainRunLoop(0.01)
        }

        guard let drawerScroll = findDrawerScrollView(in: host.view) else {
          XCTFail("Could not find drawer UIScrollView in HomeView hierarchy")
          return
        }
        drawerScroll.contentOffset.y = -drawerScroll.adjustedContentInset.top
        drawerScroll.layoutIfNeeded()
        window.layoutIfNeeded()
        pumpMainRunLoop(0.005)

        DrawerPerfProbe.reset()
        DrawerPerfProbe.isEnabled = true
        defer { DrawerPerfProbe.isEnabled = false }

        var perFrameMs: [Double] = []
        perFrameMs.reserveCapacity(steps)
        var scrollMs = 0.0
        var streamMs = 0.0

        for step in 0..<steps {
          let frameStart = ContinuousClock.now
          autoreleasepool {
            if mode != "scroll_only" {
              let tStream = ContinuousClock.now
              // Open session streaming delta
              store.send(.serverEvent(.contentBatch(
                sessionID: "ses_0",
                events: [.textDelta(messageID: "msg_a1", ordinal: 0, delta: " tok\(step)")]
              )))
              store.send(.sessionDetail(.presented(.contentBatch(
                sessionID: "ses_0",
                events: [.textDelta(messageID: "msg_a1", ordinal: 0, delta: " tok\(step)")]
              ))))
              // Background session streaming delta
              let bgIdx = (step % 5) + 1
              let bgSID = "ses_\(bgIdx)"
              store.send(.serverEvent(.contentBatch(
                sessionID: bgSID,
                events: [.textDelta(messageID: "msg_bg_\(bgIdx)", ordinal: 0, delta: " bg\(step)")]
              )))
              // Every 8 steps, a subagent starts/stops or a background cached transcript refreshes
              if step.isMultiple(of: 8) {
                let subID = "ses_sub_dyn_\(step)"
                store.send(.serverEvent(.sessionCreated(sessionID: subID, parentID: bgSID)))
                store.send(.serverEvent(.executionStarted(sessionID: subID)))
                store.send(.cachedTranscriptRefreshed(sessionID: bgSID, items: initialItems))
              }
              if mode == "pre_streaming_perf_sim", step.isMultiple(of: 4) {
                // Simulate ad5c8b20~1 un-debounced background transcript decode + uncached reducer rebuild
                _ = try? OpenCodeClient.decodeTranscriptPage(wirePayloadData).items
                _ = HomeFeature().body
              }
              pumpMainRunLoop(0.0001)
              host.view.layoutIfNeeded()
              streamMs += ms(tStream.duration(to: .now))
            }

            let tScroll = ContinuousClock.now
            let topOffset = -drawerScroll.adjustedContentInset.top
            // Scroll down 0 -> 1344 pt over first 32 steps, then back up 1344 -> 0 pt over steps 32..<64
            let progressSteps = step < 32 ? (step + 1) : (63 - step)
            drawerScroll.contentOffset.y = topOffset + CGFloat(progressSteps) * 42.0
            drawerScroll.setNeedsLayout()
            drawerScroll.layoutIfNeeded()
            host.view.layoutIfNeeded()
            pumpMainRunLoop(0.0001)
            host.view.layoutIfNeeded()
            scrollMs += ms(tScroll.duration(to: .now))
          }
          perFrameMs.append(ms(frameStart.duration(to: .now)))
        }

        if run > 0 {
          runFrameTotals.append(perFrameMs)
          lastScrollMs = scrollMs
          lastStreamMs = streamMs
          lastHomeEvals = DrawerPerfProbe.homeBodyEvaluations
          lastDrawerEvals = DrawerPerfProbe.drawerBodyEvaluations
          lastRowEvals = DrawerPerfProbe.rowBodyEvaluations
          lastBackdropEvals = DrawerPerfProbe.headerBackdropEvaluations
        }
      }

      let sortedRuns = runFrameTotals.sorted {
        $0.reduce(0, +) < $1.reduce(0, +)
      }
      let medianRun = sortedRuns[sortedRuns.count / 2]
      let sortedFrames = medianRun.sorted()
      let totalMs = medianRun.reduce(0, +)
      let meanMs = totalMs / Double(steps)
      let p50Ms = sortedFrames[sortedFrames.count / 2]
      let p95Ms = sortedFrames[Int(Double(sortedFrames.count - 1) * 0.95)]
      let maxMs = sortedFrames.last ?? 0
      let hitch120 = Double(medianRun.filter { $0 > 8.33 }.count) / Double(steps) * 100.0
      let hitch60 = Double(medianRun.filter { $0 > 16.67 }.count) / Double(steps) * 100.0

      print(String(
        format: "DRAWER_SCROLL_BENCH mode=%@ mean_frame_ms=%.3f p50_frame_ms=%.3f p95_frame_ms=%.3f max_frame_ms=%.3f total_ms=%.2f hitch120_pct=%.1f hitch60_pct=%.1f | scroll_layout_ms=%.2f stream_reducer_ms=%.2f | home_evals=%d drawer_evals=%d row_evals=%d backdrop_evals=%d",
        mode,
        meanMs,
        p50Ms,
        p95Ms,
        maxMs,
        totalMs,
        hitch120,
        hitch60,
        lastScrollMs,
        lastStreamMs,
        lastHomeEvals,
        lastDrawerEvals,
        lastRowEvals,
        lastBackdropEvals
      ))
      XCTAssertGreaterThan(totalMs, 0)
    }
  }

  /// Regression guard for OC-480: scrolling the drawer past the header fade,
  /// streaming deltas, and subagent churn under an already-busy root session
  /// must not re-evaluate `HomeView`, `sessionDrawer`, or unchanged rows;
  /// changing one visible session's status must re-evaluate only that row.
  @MainActor
  func testDrawerScrollAndStreamingDoesNotInvalidateUnchangedRows() async throws {
    guard let scene = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene })
      .first else {
      throw XCTSkip("No UIWindowScene available in test host")
    }

    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
    let baseTime = Date(timeIntervalSince1970: 1_760_000_000)
    let projects: [OpenCodeProject] = (0..<8).map { idx in
      OpenCodeProject(id: "proj_\(idx)", name: "proj-\(idx)", directory: "/Users/kit/code/proj-\(idx)")
    }
    let sessions: [OpenCodeSession] = (0..<60).map { idx in
      let proj = projects[idx % projects.count]
      return OpenCodeSession(
        id: "ses_\(idx)",
        title: "Session \(idx): Drawer scroll regression check",
        projectID: proj.id,
        directory: proj.directory,
        updatedAt: baseTime.addingTimeInterval(-Double(idx) * 300),
        idleMilliseconds: idx < 2 ? nil : Int64((idx + 1) * 1000),
        viewedMilliseconds: idx < 15 ? nil : Int64((idx + 2) * 1000),
        parentID: idx == 4 ? "ses_1" : nil
      )
    }
    let activeIDs: Set<String> = ["ses_0", "ses_1", "ses_sub_0", "ses_sub_1"]
    let activeParents: [String: String] = [
      "ses_sub_0": "ses_0",
      "ses_sub_1": "ses_1",
      "ses_4": "ses_1",
    ]
    let initialItems: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_u1", text: "Hello"),
      .assistantMarkdown(
        id: "msg_a1-text-0",
        blocks: OpenCodeMarkdownBlock.blocks(from: "Streaming reply")
      ),
    ]

    var initialHome = withDependencies {
      $0.date = .constant(baseTime)
      $0.homeSnapshotDate = .constant(baseTime)
    } operation: {
      var s = HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: projects,
          sessions: sessions,
          activeSessionIDs: activeIDs,
          activeSessionParents: activeParents
        )
      )
      s.hasConnected = true
      s.connectionStatus = .connected
      s.isEventStreamLive = true
      s.isDrawerOpen = true
      s.noticeReadiness = .settled
      s.attentionSessionIDs = ["ses_6"]
      s.$pinnedSessionKeys.withLock {
        $0 = (0..<6).map { s.sessionKey("ses_\($0)") }
      }
      s.transcriptCache["ses_1"] = initialItems
      var detail = s.makeDetail(for: sessions[0], cachedItems: initialItems, reason: "test")
      let openChild = OpenCodeSession(
        id: "ses_open_child",
        title: "Open child",
        projectID: projects[0].id,
        directory: projects[0].directory,
        updatedAt: baseTime,
        parentID: sessions[0].id
      )
      let openGrandchild = OpenCodeSession(
        id: "ses_open_grandchild",
        title: "Open grandchild",
        projectID: projects[0].id,
        directory: projects[0].directory,
        updatedAt: baseTime,
        parentID: openChild.id
      )
      detail.familySessions = [sessions[0], openChild, openGrandchild]
      detail.isVisible = true
      detail.hasRenderedFirstContentFrame = true
      detail.initialTranscriptIsFresh = true
      detail.streamIsHealthy = true
      s.sessionDetail = detail
      return s
    }
    defer {
      initialHome.$pinnedSessionKeys.withLock { $0 = [] }
      initialHome.$mutedSessionKeys.withLock { $0 = [] }
    }

    let homeFeature = HomeFeature()
    let store = Store(initialState: initialHome) {
      Reduce<HomeFeature.State, HomeFeature.Action> { state, action in
        switch action {
        case .task,
             .notificationSettingsRequested,
             .systemPublishRequested,
             .sessionDetail(.presented(.task)):
          return .none
        default:
          _ = homeFeature._reduce(into: &state, action: action)
          return .none
        }
      }
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(baseTime)
      $0.homeSnapshotDate = .constant(baseTime)
    }

    let host = UIHostingController(rootView: HomeView(store: store, initiallyOpenDrawer: true))
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    window.rootViewController = host
    window.makeKeyAndVisible()
    host.view.layoutIfNeeded()
    Self.pumpMainRunLoop(0.02)
    host.view.layoutIfNeeded()
    defer {
      window.rootViewController = nil
      window.isHidden = true
      Self.pumpMainRunLoop(0.01)
    }

    let drawerScroll = try XCTUnwrap(Self.findDrawerScrollView(in: host.view))
    let topOffset = -drawerScroll.adjustedContentInset.top
    // Move past the 19 pt top header fade first and settle.
    drawerScroll.contentOffset.y = topOffset + 24
    drawerScroll.setNeedsLayout()
    drawerScroll.layoutIfNeeded()
    host.view.layoutIfNeeded()

    // Let the deferred scroll-geometry and `.task(id:)` callbacks land: settled is
    // two quiet ticks in a row.
    DrawerPerfProbe.isEnabled = true
    defer { DrawerPerfProbe.isEnabled = false }
    DrawerPerfProbe.pumpUntilQuiet(host.view)
    DrawerPerfProbe.reset()

    // 1. Scrolling within the list below the top fade must not re-evaluate HomeView,
    //    sessionDrawer, or DrawerHeaderBackdrop.
    for step in 1...8 {
      drawerScroll.contentOffset.y = topOffset + 24 + CGFloat(step) * 8
      drawerScroll.setNeedsLayout()
      drawerScroll.layoutIfNeeded()
      host.view.layoutIfNeeded()
      Self.pumpMainRunLoop(0.001)
      host.view.layoutIfNeeded()
    }
    XCTAssertEqual(DrawerPerfProbe.homeBodyEvaluations, 0, "Scrolling the drawer must not re-evaluate HomeView.body")
    XCTAssertEqual(DrawerPerfProbe.drawerBodyEvaluations, 0, "Scrolling the drawer must not re-evaluate sessionDrawer")
    XCTAssertEqual(DrawerPerfProbe.headerBackdropEvaluations, 0, "Scrolling past the top fade must not re-evaluate DrawerHeaderBackdrop")

    // 2. Streaming deltas on the open session and background sessions, plus
    //    subagent creation/start under an already-busy root session, must not
    //    re-evaluate HomeView, sessionDrawer, or configure any drawer cell.
    DrawerPerfProbe.reset()
    store.send(.serverEvent(.contentBatch(
      sessionID: "ses_0",
      events: [.textDelta(messageID: "msg_a1", ordinal: 0, delta: " more")]
    )))
    store.send(.sessionDetail(.presented(.contentBatch(
      sessionID: "ses_0",
      events: [.textDelta(messageID: "msg_a1", ordinal: 0, delta: " more")]
    ))))
    store.send(.serverEvent(.contentBatch(
      sessionID: "ses_1",
      events: [.textDelta(messageID: "msg_bg", ordinal: 0, delta: " bg")]
    )))
    store.send(.serverEvent(.sessionCreated(sessionID: "ses_sub_dyn", parentID: "ses_1")))
    store.send(.serverEvent(.executionStarted(sessionID: "ses_sub_dyn")))
    store.send(.serverEvent(.executionStarted(sessionID: "ses_open_grandchild")))
    store.send(.transcriptPrefetched(sessionID: "ses_3", items: initialItems))
    store.send(.cachedTranscriptRefreshed(sessionID: "ses_1", items: initialItems))
    Self.pumpMainRunLoop(0.002)
    host.view.layoutIfNeeded()

    XCTAssertEqual(DrawerPerfProbe.homeBodyEvaluations, 0, "Streaming and subagent churn must not re-evaluate HomeView.body")
    XCTAssertEqual(DrawerPerfProbe.drawerBodyEvaluations, 0, "Subagent churn under an already-busy root must not re-evaluate sessionDrawer")
    XCTAssertEqual(DrawerPerfProbe.rowBodyEvaluations, 0, "Unchanged drawer rows must not re-evaluate during streaming")

    // 3. Starting execution on one visible idle pinned session ("ses_2") must
    //    reconfigure only that single row's cell, not all 60 rows.
    DrawerPerfProbe.reset()
    store.send(.serverEvent(.executionStarted(sessionID: "ses_2")))
    DrawerPerfProbe.pump(until: { DrawerPerfProbe.rowBodyEvaluations >= 1 }, view: host.view)

    XCTAssertLessThanOrEqual(DrawerPerfProbe.drawerBodyEvaluations, 1, "Status change on one root session evaluates sessionDrawer at most once")
    XCTAssertEqual(DrawerPerfProbe.rowBodyEvaluations, 1, "Only the single changed row's cell is reconfigured")

    // 4. The drawer lists only roots (#204): subagent "ses_4" starting reconfigures no row.
    DrawerPerfProbe.reset()
    store.send(.serverEvent(.executionStarted(sessionID: "ses_4")))
    Self.pumpMainRunLoop(0.05)
    host.view.layoutIfNeeded()

    XCTAssertLessThanOrEqual(DrawerPerfProbe.drawerBodyEvaluations, 1, "Subagent status change evaluates sessionDrawer at most once")
    XCTAssertEqual(DrawerPerfProbe.rowBodyEvaluations, 0, "A subagent under a busy parent reconfigures no drawer row")
  }
}

private protocol AnyUpstreamPublisher {
  func makeInnerPublisher() -> Any
}

extension Deferred: AnyUpstreamPublisher {
  func makeInnerPublisher() -> Any { createPublisher() }
}

extension Publishers.HandleEvents: AnyUpstreamPublisher {
  func makeInnerPublisher() -> Any { upstream }
}

extension Publishers.PrefixUntilOutput: AnyUpstreamPublisher {
  func makeInnerPublisher() -> Any { upstream }
}

extension Publishers.Map: AnyUpstreamPublisher {
  func makeInnerPublisher() -> Any { upstream }
}

private protocol AnyMergeManyPublisher {
  var publishersList: [Any] { get }
}

extension Publishers.MergeMany: AnyMergeManyPublisher {
  var publishersList: [Any] { publishers.map { $0 as Any } }
}

private protocol AnyBinaryMergePublisher {
  var firstPublisher: Any { get }
  var secondPublisher: Any { get }
}

extension Publishers.Merge: AnyBinaryMergePublisher {
  var firstPublisher: Any { a }
  var secondPublisher: Any { b }
}

private protocol AnyJustPublisher {}

extension Just: AnyJustPublisher {}
