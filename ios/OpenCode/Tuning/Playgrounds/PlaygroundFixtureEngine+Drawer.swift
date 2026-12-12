import ComposableArchitecture
import Foundation

@MainActor
extension PlaygroundFixtureEngine {
  // MARK: - Session List (Drawer) Scenarios

  struct DrawerConfiguration: Equatable {
    var preset: SessionListPlaygroundPreset = .richMix
    var shortcuts: DrawerShortcutsMode = .both
    var sections: DrawerSectionsMode = .both
    var longTitles = false
    var includesMuted = true
    var showsDeletionError = false
  }

  func buildDrawerHomeState(
    configuration: DrawerConfiguration,
    now: Date = .now
  ) -> (
    state: HomeFeature.State,
    pinnedKeys: [String],
    unreadKeys: Set<String>,
    mutedKeys: Set<String>,
    whatsNewSeenIDs: Set<String>,
    whatsNewEnabled: Bool
  ) {
    let baseTitles: [(String, String, Int, TimeInterval)] = [
      ("ses_pg_1", "Playgrounds for tuning the transcript and session list", 0, -120),
      ("ses_pg_2", "Add per-group dice roll with undo and Copy Values", 0, -540),
      ("ses_pg_3", "Bake Kit’s tuned drawer, header, and level values", 0, -1_800),
      ("ses_pg_4", "Consecutive steering messages group under one label", 0, -4_200),
      ("ses_pg_5", "Richer link previews (Open Graph, GitHub, X)", 1, -18_000),
      ("ses_pg_6", "Performance pass: big sessions, switching, drawer", 1, -90_000),
      ("ses_pg_7", "Low-level motion craft: rolling numbers and Metal", 2, -95_000),
      ("ses_pg_8", "Replay Kit’s real workload in the lab and catch jumps", 0, -180_000),
      ("ses_pg_9", "Voice: steering keeps the real result and answers first", 1, -260_000),
      ("ses_pg_10", "Browser voice lab for testing GPT-Live on the Mac", 4, -340_000),
      ("ses_pg_11", "Fleet slot scheduler and APFS CoW build cache", 3, -520_000),
      ("ses_pg_12", "Walkthrough reel for PR #52 with sequence diagram", 2, -780_000),
      ("ses_pg_13", "Drawer search finds older sessions without fan-out", 0, -1_200_000),
      ("ses_pg_14", "Day stamps over each day’s first message", 0, -1_800_000),
      ("ses_pg_15", "Compact composer gizmo and live control sizing", 0, -2_400_000),
    ]

    let count: Int = switch configuration.preset {
    case .empty: 0
    case .minimal: 3
    case .dense: 50
    case .richMix, .catchUp, .busyFleet, .offline: 15
    }

    var builtSessions: [OpenCodeSession] = []
    for index in 0..<count {
      let template = baseTitles[index % baseTitles.count]
      let id = index < baseTitles.count ? template.0 : "ses_pg_extra_\(index)"
      let project = Self.projects[template.2 % Self.projects.count]
      let baseTitle = index < baseTitles.count ? template.1 : "\(template.1) (#\(index + 1))"
      let title = configuration.longTitles
        ? "\(baseTitle) — verifying truncation, trailing status dot alignment, and rubber-band time reveal in the drawer"
        : baseTitle
      let updatedAt = now.addingTimeInterval(template.3 - Double(index) * 900)
      let idleMs = Int64(updatedAt.timeIntervalSince1970 * 1000)
      builtSessions.append(OpenCodeSession(
        id: id,
        title: title,
        projectID: project.id,
        directory: project.directory,
        updatedAt: updatedAt,
        idleMilliseconds: idleMs,
        viewedMilliseconds: idleMs,
        model: Self.defaultModelRef
      ))
    }

    var activeIDs: Set<String> = []
    var parents: [String: String] = [:]
    var attentionIDs: Set<String> = []
    var unreadIDs: Set<String> = []
    var mutedIDs: Set<String> = []
    var pinnedIDs: [String] = []

    if !builtSessions.isEmpty {
      let effectiveSections: DrawerSectionsMode = configuration.preset == .minimal && configuration.sections == .both
        ? .recentsOnly
        : configuration.sections
      switch effectiveSections {
      case .both:
        pinnedIDs = Array(builtSessions.prefix(min(3, builtSessions.count)).map(\.id))
      case .recentsOnly:
        pinnedIDs = []
      case .pinnedOnly:
        pinnedIDs = builtSessions.map(\.id)
      }

      if configuration.preset == .busyFleet {
        for s in builtSessions.prefix(6) { activeIDs.insert(s.id) }
        // One parent session running via a background subagent
        if builtSessions.count > 6 {
          let subID = "ses_pg_sub_busy"
          parents[subID] = builtSessions[6].id
          activeIDs.insert(subID)
        }
        for s in builtSessions.dropFirst(2).prefix(3) { attentionIDs.insert(s.id) }
        for s in builtSessions.dropFirst(5).prefix(4) { unreadIDs.insert(s.id) }
      } else if configuration.preset != .minimal {
        if builtSessions.count > 1 { activeIDs.insert(builtSessions[1].id) }
        if builtSessions.count > 4 {
          let subID = "ses_pg_sub_family"
          parents[subID] = builtSessions[4].id
          activeIDs.insert(subID)
        }
        if builtSessions.count > 2 { attentionIDs.insert(builtSessions[2].id) }
        if builtSessions.count > 5 { attentionIDs.insert(builtSessions[5].id) }
        for idx in [3, 6, 8, 10] where idx < builtSessions.count {
          unreadIDs.insert(builtSessions[idx].id)
        }
      }

      if configuration.includesMuted {
        for idx in [7, 11] where idx < builtSessions.count {
          mutedIDs.insert(builtSessions[idx].id)
        }
        // Also one muted session with a pending request so its orange dot still shows on the row
        if builtSessions.count > 9 {
          mutedIDs.insert(builtSessions[9].id)
          attentionIDs.insert(builtSessions[9].id)
        }
      }
    }

    // Apply shortcuts mode override
    let effectiveShortcuts: DrawerShortcutsMode = configuration.preset == .minimal || configuration.preset == .empty
      ? .none : configuration.shortcuts
    if effectiveShortcuts == .whatsNew || effectiveShortcuts == .none {
      attentionIDs.removeAll()
      unreadIDs.removeAll()
    } else if effectiveShortcuts == .catchUp || effectiveShortcuts == .both {
      if unreadIDs.isEmpty, let first = builtSessions.dropFirst().first {
        unreadIDs.insert(first.id)
      }
    }

    let showsWhatsNew = effectiveShortcuts == .both || effectiveShortcuts == .whatsNew
    let seenWhatsNew: Set<String> = showsWhatsNew ? [] : Set(WhatsNewEntry.all.map(\.id))

    // Mark unread sessions by clearing their viewedMilliseconds
    for index in builtSessions.indices where unreadIDs.contains(builtSessions[index].id) {
      builtSessions[index].viewedMilliseconds = nil
    }

    self.sessions = builtSessions
    self.activeSessionIDs = activeIDs
    self.activeSessionParents = parents
    self.seededAttentionIDs = attentionIDs
    self.isOffline = (configuration.preset == .offline)
    if let first = builtSessions.first, self.itemsBySession[first.id] == nil {
      self.itemsBySession[first.id] = Self.buildAllRowsScene(now: now).items
    }
    let markdownScene = Self.buildMarkdownScene(now: now)
    let toolsScene = Self.buildToolsScene(now: now)
    let streamingScene = Self.buildStreamingScene(now: now).items
    for (idx, session) in builtSessions.enumerated() where self.itemsBySession[session.id] == nil {
      switch idx % 3 {
      case 0: self.itemsBySession[session.id] = markdownScene
      case 1: self.itemsBySession[session.id] = toolsScene
      default: self.itemsBySession[session.id] = streamingScene
      }
    }

    let snapshot = OpenCodeHomeSnapshot(
      projects: Self.projects,
      sessions: builtSessions,
      activeSessionIDs: activeIDs,
      activeSessionParents: parents
    )
    var home = HomeFeature.State(
      server: Self.server,
      snapshot: snapshot,
      loaded: true
    )
    for session in builtSessions {
      if let items = self.itemsBySession[session.id] {
        home.transcriptCache[session.id] = items
      }
    }
    if let first = builtSessions.first {
      home.sessionDetail = home.makeDetail(for: first, cachedItems: self.itemsBySession[first.id])
    }
    home.hasConnected = true
    home.isEventStreamLive = configuration.preset != .offline
    home.connectionStatus = configuration.preset == .offline ? .disconnected : .connected
    home.attentionSessionIDs = attentionIDs
    if configuration.preset == .catchUp {
      let queue = home.catchUpSessions.map(\.id)
      home.isDrawerOpen = false
      home.catchUp = HomeFeature.CatchUp(
        queue: queue.isEmpty ? Array(builtSessions.prefix(4).map(\.id)) : queue,
        returnSessionID: builtSessions.first?.id
      )
      home.openCatchUpCard()
    } else {
      home.isDrawerOpen = true
    }
    if configuration.showsDeletionError {
      home.deletionError = "Couldn’t delete session"
    }

    let serverID = Self.server.persistenceID
    let pinnedKeys = pinnedIDs.map { "\(serverID)|\($0)" }
    let unreadKeys = Set(unreadIDs.map { "\(serverID)|\($0)" })
    let mutedKeys = Set(mutedIDs.map { "\(serverID)|\($0)" })

    return (home, pinnedKeys, unreadKeys, mutedKeys, seenWhatsNew, showsWhatsNew)
  }
}
