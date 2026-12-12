import SwiftUI
import UIKit

/// What the drawer's collection view shows, built from Home's state in one
/// pass. Cells get these values, never a store.
nonisolated enum DrawerListSection: Hashable, Sendable {
  case top, pinned, recents
}

nonisolated enum DrawerListItem: Hashable, Sendable {
  case catchUp
  case whatsNew
  case deletionError
  case header(DrawerSectionHeaderKind)
  case session(String)
  case empty
  /// Under the last row while more sessions can be read (`DrawerListFooter`).
  case footer
  /// After every row is read: opens the Archived page.
  case archived
  /// Server Flow: a row's place while the server picked answers.
  case ghost(Int)
  /// Server Flow: a switch went back on its own.
  case serverNote
}

/// One session row, compared to decide which cells to reconfigure.
struct DrawerListRow: Equatable {
  var session: OpenCodeSession
  var isPinnedSection: Bool
  var selected: Bool
  var indicator: HomeFeature.State.Indicator
  var muted: Bool
  /// Hidden from the list; it shows only in search results.
  var hidden = false
  var unread: Bool
  var isLifted: Bool
  var time: String
  var project: OpenCodeProject?
  var server: OpenCodeServer
  var reducedMotion: Bool
  var increasedContrast: Bool
  var style: DrawerListStyle

  var accessibilityValue: String {
    var parts: [String] = []
    if isPinnedSection { parts.append("Pinned") }
    if muted { parts.append("Muted") }
    if hidden { parts.append("Hidden") }
    let status = switch indicator {
    case .attention: "Needs your input"
    case .running: "Working"
    case .unread: "Unread"
    case .none: ""
    }
    if !status.isEmpty { parts.append(status) }
    if !time.isEmpty { parts.append(time) }
    return parts.joined(separator: ", ")
  }
}

/// A session row's tunables.
struct DrawerRowStyleSnapshot: Equatable {
  var rowGap: CGFloat = DrawerTunables.rowGap.value
  var selection: DrawerSelectionStyle = DrawerTunables.selection.value
  var selectionOpacity: Double = DrawerTunables.selectionOpacity.value
  var projectIconGap: CGFloat = DrawerTunables.projectIconGap.value
  var projectIconSize: CGFloat = DrawerTunables.projectIconSize.value
  var projectTile = DrawerProjectTileStyle()
  var rowFont: DrawerTextStyle = DrawerTunables.rowFont.value
  var titleFade: CGFloat = DrawerTunables.titleFade.value
  var statusGap: CGFloat = DrawerTunables.statusGap.value
  var revealFadeRamp: CGFloat = DrawerTunables.revealFadeRamp.value
  /// Multiple Windows (iPad): rows drag out into windows of their own.
  var opensWindows: Bool = SceneWindows.isSupported
}

/// Every tunable the list draws with, snapshotted once per update so cells
/// never read `TuningStore` while scrolling.
struct DrawerListStyle: Equatable {
  var row = DrawerRowStyleSnapshot()
  var rowHeight = DrawerMetrics.rowHeight
  var rowEdge = DrawerMetrics.rowEdge
  var textInset = DrawerMetrics.textInset
  var trailingInset = DrawerMetrics.trailingInset
  var cornerRadius = DrawerMetrics.rowCornerRadius
  var unreadWeight = DrawerTunables.unreadWeight.value
  var readWeight = DrawerTunables.readWeight.value
  var readOpacity = DrawerTunables.readOpacity.value
  var unreadTone = DrawerTunables.unreadTone.value
  var sectionBreak = DrawerTunables.sectionBreak.value
  var sectionAbove = DrawerTunables.sectionAbove.value
  var sectionHeight = DrawerTunables.sectionHeight.value
  var sectionBelow = DrawerTunables.sectionBelow.value
  var sectionGap = DrawerTunables.sectionGap.value
  var sectionFont = DrawerTunables.sectionFont.value
  var sectionTone = DrawerTunables.sectionTone.value
  var headerWeight = DrawerTunables.headerWeight.value
  var headerCase = DrawerTunables.headerCase.value
  var headerTracking = DrawerTunables.headerTracking.value
  var shortcutsTop = DrawerTunables.shortcutsTop.value
  var shortcutsGap = DrawerTunables.shortcutsGap.value
  var shortcutsBelow = DrawerTunables.shortcutsBelow.value
}

/// What the list shows besides its rows.
struct DrawerListShortcuts: Equatable {
  var catchUpCount = 0
  /// Catch Up just finished with nothing left: the row reads All Caught Up.
  /// The finish's identity (`CatchUpFeature.State.finishes`), played once.
  var catchUpFinish: Int?
  var canMarkAllRead = false
  var showsWhatsNew = false
  var catchUpMounted = false
  var whatsNewMounted = false

  var catchUpFinished: Bool { catchUpFinish != nil }
  var showsCatchUp: Bool { catchUpCount > 0 || catchUpFinished }
}

struct DrawerListModel: Equatable {
  var sections: [DrawerListSection: [DrawerListItem]] = [:]
  var rows: [String: DrawerListRow] = [:]
  var headerFollows: [DrawerSectionHeaderKind: Bool] = [:]
  var shortcuts = DrawerListShortcuts()
  /// A failed Delete or Archive, above the sections.
  var deletionError: String?
  var serverNote: ServerSwitchNote?
  var search = ""
  var footer: DrawerListFooter?
  /// Page answers read: each one checks the footer again.
  var pagesRead = 0
  var serverID = ""
  var reducedMotion = false
  var style = DrawerListStyle()

  static let order: [DrawerListSection] = [.top, .pinned, .recents]
  static let ghostCount = 5
}

/// What the list needs from `HomeView` beyond Home's state: its view-local
/// values (selection, environment, insets), compared before any work.
struct DrawerListInputs: Equatable {
  var selectedSessionID: String?
  var reducedMotion: Bool
  var increasedContrast: Bool
  var isDrawerVisible: Bool
  /// Hides the system's bottom soft edge (`DrawerFooterBackdrop` draws one).
  var customBottom: Bool
  var hardBottomEdge: Bool
  /// Room under the title and above New Session and Settings, beyond the
  /// safe area the header and controls take.
  var topGap: CGFloat
  var bottomGap: CGFloat
  /// How far the footer's glass controls rise above `.safeAreaBar`
  /// (`drawerControlsReach`). Added to `safeArea.bottom` so the list turns
  /// away touches across the buttons' entire height, not just their lower half.
  var footerReach: CGFloat = 0
  var style: DrawerListStyle
  /// Bumped as Catch Up hands back to the drawer: VoiceOver lands on its row.
  var catchUpFocusRequests = 0
  /// Server Flow: the server the drawer shows, which may still be connecting.
  var serverSwap: ServerSwapTarget?
}

/// What the list does that only `HomeView` can: its navigation and menus.
struct DrawerListActions {
  var select: (String) -> Void
  var menu: (OpenCodeSession, Bool) -> UIMenu
  var openCatchUp: () -> Void
  var openWhatsNew: () -> Void
  /// A tap in the footer band that `DrawerListCollectionView` turned away and
  /// that reached the list's container view instead of the SwiftUI buttons:
  /// `x` from the leading edge (flipped in RTL), `y` up from the list's bottom.
  var footerTapped: (CGPoint) -> Void = { _ in }
}

/// Which footer control sits at a drawer-relative point (`x` from the leading
/// edge, `y` up from the drawer's bottom edge). Used when a tap in the footer
/// band reaches `DrawerListController.view` rather than the SwiftUI buttons.
enum DrawerFooterHitTarget: Equatable {
  case newSession
  case call
  case settings

  static func target(
    at point: CGPoint,
    drawerWidth: CGFloat,
    rowEdge: CGFloat,
    rowBottom: CGFloat,
    controlsHeight: CGFloat,
    newSessionWidth: CGFloat,
    trailingSlotWidth: CGFloat,
    showsCall: Bool
  ) -> DrawerFooterHitTarget? {
    guard point.y >= rowBottom, point.y <= rowBottom + controlsHeight else { return nil }
    if newSessionWidth > 0, point.x >= rowEdge, point.x <= rowEdge + newSessionWidth {
      return .newSession
    }
    let settingsMaxX = drawerWidth - rowEdge
    let settingsMinX = settingsMaxX - trailingSlotWidth
    if point.x >= settingsMinX, point.x <= settingsMaxX {
      return .settings
    }
    if showsCall {
      let callMinX = settingsMinX - trailingSlotWidth
      if point.x >= callMinX, point.x < settingsMinX {
        return .call
      }
    }
    return nil
  }
}

extension DrawerListModel {
  /// Home's state as the drawer shows it: shortcuts, then Pinned and Recents
  /// with their headers.
  @MainActor
  static func build(
    state: HomeFeature.State,
    inputs: DrawerListInputs,
    liftedID: String?,
    catchUpMounted: Bool,
    whatsNewMounted: Bool
  ) -> DrawerListModel {
    var model = DrawerListModel()
    let style = inputs.style
    model.style = style
    model.reducedMotion = inputs.reducedMotion
    model.search = state.search
    model.serverID = state.server.persistenceID
    model.deletionError = state.deletionError ?? state.inboxSidebarStatus.archiveError
    if let swap = inputs.serverSwap {
      model.serverID = swap.id
      if swap.isConnecting {
        // Ghost rows hold the other server's place until it answers.
        model.headerFollows[.recents] = false
        model.sections = [.top: [], .pinned: [], .recents: [.header(.recents)] + (0..<ghostCount).map(DrawerListItem.ghost)]
        return model
      }
      model.serverNote = state.serverSwitchNote
    }
    let status = state.statusSnapshot()
    let catchUpSessions = state.sessions.filter { status.needsCatchUp($0) }
    let catchUpCount = catchUpSessions.count
    let showsWhatsNew = state.whatsNew.showsButton
    var shortcuts = DrawerListShortcuts()
    shortcuts.catchUpCount = catchUpCount
    if state.catchUpState.justFinished, catchUpCount == 0 {
      shortcuts.catchUpFinish = state.catchUpState.finishes
    }
    shortcuts.canMarkAllRead = catchUpSessions.contains { status.indicator(for: $0) == .unread }
    shortcuts.showsWhatsNew = showsWhatsNew
    if state.search.isEmpty {
      shortcuts.catchUpMounted = catchUpMounted
      shortcuts.whatsNewMounted = whatsNewMounted
    }
    model.shortcuts = shortcuts
    let showsShortcuts = shortcuts.catchUpMounted || shortcuts.whatsNewMounted

    var top: [DrawerListItem] = []
    if model.serverNote != nil, state.search.isEmpty { top.append(.serverNote) }
    if shortcuts.catchUpMounted { top.append(.catchUp) }
    if shortcuts.whatsNewMounted { top.append(.whatsNew) }
    if model.deletionError != nil { top.append(.deletionError) }

    // Once per build, not per row: the sessions, the projects by ID and
    // folder, and today.
    let (pinned, recents) = state.drawerSessions
    let projects = OpenCodeProject.Lookup(state.projects)
    let day = DrawerTimestamp.Day(now: .now)
    let hiddenIDs = state.hiddenSessionIDs
    func row(_ session: OpenCodeSession, pinned: Bool) -> DrawerListRow {
      // Every row has a project: a session in the home folder or at the
      // server's root gets one derived from its directory, so its tile is
      // stable from the first frame.
      let project = projects.resolved(for: session)
      return DrawerListRow(
        session: session,
        isPinnedSection: pinned,
        selected: inputs.selectedSessionID == session.id,
        indicator: status.indicator(for: session),
        muted: status.isMuted(session.id),
        hidden: !hiddenIDs.isEmpty && hiddenIDs.contains(session.id),
        unread: status.isUnread(session),
        isLifted: liftedID == session.id,
        time: day.text(for: session.updatedAt),
        project: project,
        server: state.server,
        reducedMotion: inputs.reducedMotion,
        increasedContrast: inputs.increasedContrast,
        style: style
      )
    }

    func header(_ kind: DrawerSectionHeaderKind, follows: Bool) -> [DrawerListItem] {
      model.headerFollows[kind] = follows
      return style.sectionBreak == .header || follows ? [.header(kind)] : []
    }

    var pinnedItems: [DrawerListItem] = []
    if !pinned.isEmpty {
      pinnedItems = header(.pinned, follows: showsShortcuts)
      for session in pinned {
        model.rows[session.id] = row(session, pinned: true)
        pinnedItems.append(.session(session.id))
      }
    }
    var recentItems: [DrawerListItem] = []
    if !recents.isEmpty {
      recentItems = header(.recents, follows: !pinned.isEmpty || showsShortcuts)
      for session in recents where model.rows[session.id] == nil {
        model.rows[session.id] = row(session, pinned: false)
        recentItems.append(.session(session.id))
      }
    } else if pinned.isEmpty && (!state.search.isEmpty || state.hasConnected) && state.drawerListFooter == nil {
      recentItems = [.empty]
    }
    if let footer = state.drawerListFooter {
      model.footer = footer
      model.pagesRead = state.sessionPages.pagesRead
      recentItems.append(.footer)
    } else if state.search.isEmpty, state.hasConnected {
      recentItems.append(.archived)
    }
    model.sections = [.top: top, .pinned: pinnedItems, .recents: recentItems]
    return model
  }

  /// The inputs `DrawerShortcutMotion.sync` takes, derived from the built model.
  func shortcutInputs(isSettingsShown: Bool, isDrawerVisible: Bool) -> DrawerShortcutInputs {
    DrawerShortcutInputs(
      showsCatchUp: shortcuts.showsCatchUp,
      catchUpCount: shortcuts.catchUpCount,
      catchUpFinish: shortcuts.catchUpFinish,
      canMarkAllRead: shortcuts.canMarkAllRead,
      showsWhatsNew: shortcuts.showsWhatsNew,
      searchIsEmpty: search.isEmpty,
      serverID: serverID,
      isSettingsShown: isSettingsShown,
      isDrawerVisible: isDrawerVisible,
      reducedMotion: reducedMotion
    )
  }
}
