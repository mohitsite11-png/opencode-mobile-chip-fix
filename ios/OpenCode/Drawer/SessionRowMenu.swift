import ComposableArchitecture
import SwiftUI
import UIKit

/// A session row's press-and-hold menu, defined once for both lists: the
/// drawer's (a `UIMenu` from `DrawerRowInteraction`) and the Inbox
/// Sidebar's (a SwiftUI `contextMenu`), so they can't drift apart.
nonisolated enum SessionRowMenuItem: Equatable, Sendable {
  /// Multiple Windows (iPad): the session in a window of its own.
  case openInNewWindow
  case pin(isPinned: Bool)
  case read(isUnread: Bool)
  case mute(isMuted: Bool)
  case hide(isHidden: Bool)
  case archive
  case delete

  var title: String {
    switch self {
    case .openInNewWindow: "Open in New Window"
    case let .pin(isPinned): isPinned ? "Unpin" : "Pin"
    case let .read(isUnread): isUnread ? "Mark as Read" : "Mark as Unread"
    case let .mute(isMuted): isMuted ? "Unmute" : "Mute"
    case let .hide(isHidden): isHidden ? "Unhide" : "Hide"
    case .archive: "Archive"
    case .delete: "Delete"
    }
  }

  var systemImage: String {
    switch self {
    case .openInNewWindow: "macwindow.badge.plus"
    case let .pin(isPinned): isPinned ? "pin.slash" : "pin"
    case let .read(isUnread): isUnread ? "envelope.open" : "envelope.badge"
    case let .mute(isMuted): isMuted ? "bell" : "bell.slash"
    case let .hide(isHidden): isHidden ? "eye" : "eye.slash"
    case .archive: "archivebox"
    case .delete: "trash"
    }
  }

  var isDestructive: Bool { self == .delete }

  /// What Home does for it. Open in New Window is the scene's, not Home's.
  func action(for session: OpenCodeSession) -> HomeFeature.Action? {
    switch self {
    case .openInNewWindow: nil
    case .pin: .togglePin(session.id)
    case let .read(isUnread): isUnread ? .markRead(session.id) : .markUnread(session.id)
    case .mute: .toggleMute(session.id)
    case .hide: .toggleHidden(session.id)
    case .archive: .inboxSidebar(.archiveTapped(sessionID: session.id, title: session.title))
    case .delete: .deleteSessionTapped(session.id)
    }
  }
}

extension HomeFeature.State {
  /// The menu's sections, in order. `isPinned` is nil where the list has no
  /// pins (the Inbox Sidebar), which leaves Pin out.
  func sessionRowMenu(_ session: OpenCodeSession, isPinned: Bool?, opensWindows: Bool) -> [[SessionRowMenuItem]] {
    var items: [SessionRowMenuItem] = []
    if let isPinned { items.append(.pin(isPinned: isPinned)) }
    items += [
      .read(isUnread: isUnread(session)),
      .mute(isMuted: isMuted(session.id)),
      .hide(isHidden: isHidden(session.id)),
      .archive,
      .delete,
    ]
    return opensWindows ? [[.openInNewWindow], items] : [items]
  }
}

/// Builds the menu for one session and runs its items.
@MainActor
struct SessionRowMenu {
  let store: StoreOf<HomeFeature>
  let session: OpenCodeSession
  let isPinned: Bool?

  private var windows: WindowsClient {
    @Dependency(\.windows) var windows
    return windows
  }

  var sections: [[SessionRowMenuItem]] {
    store.state.sessionRowMenu(session, isPinned: isPinned, opensWindows: windows.isAvailable())
  }

  func perform(_ item: SessionRowMenuItem) {
    if item == .openInNewWindow {
      windows.open(SessionWindowTarget(serverID: store.server.persistenceID, sessionID: session.id))
    } else if let action = item.action(for: session) {
      store.send(action)
    }
  }

  /// The drawer's: every section but the last inline, the last flat.
  var uiMenu: UIMenu {
    let sections = sections
    func action(_ item: SessionRowMenuItem) -> UIAction {
      UIAction(
        title: item.title,
        image: UIImage(systemName: item.systemImage),
        attributes: item.isDestructive ? .destructive : []
      ) { _ in perform(item) }
    }
    let leading: [UIMenuElement] = sections.dropLast().map { UIMenu(options: .displayInline, children: $0.map(action)) }
    return UIMenu(children: leading + (sections.last ?? []).map(action))
  }
}

/// The Inbox Sidebar's: the same items as SwiftUI buttons, built only when
/// the menu is.
struct SessionRowMenuItems: View {
  let menu: SessionRowMenu

  var body: some View {
    let sections = menu.sections
    ForEach(sections.indices, id: \.self) { index in
      Section {
        ForEach(sections[index], id: \.title) { item in
          Button(item.title, systemImage: item.systemImage, role: item.isDestructive ? .destructive : nil) {
            menu.perform(item)
          }
        }
      }
    }
  }
}
