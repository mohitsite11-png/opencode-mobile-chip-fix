import Foundation

/// A window's part in the app, decided by `WindowRoster`.
@MainActor
protocol WindowRosterMember: AnyObject {
  /// The window's role changed after it joined.
  func rosterAssigned(_ role: WindowRoster.Role)
  /// The window gained or lost the app-wide work (`AppFeature.Action.isAppWide`),
  /// which `AppWideWork` runs.
  func rosterOwnsAppWideWork(_ owns: Bool)
}

/// Which window shows `OpenCodeApp.store` and which does the app's own work
/// (the system action inbox, shares, quick action publishing). Driven by
/// scenes connecting and disconnecting, never by a window's state going
/// away: SwiftUI may keep a window's state after its scene is gone, or make
/// new state for a scene that's still there (a reload).
///
/// - The **primary** shows `OpenCodeApp.store`. The first connected window
///   takes it; a window joining after the primary's scene disconnected
///   (an iPhone scene reclaimed in the background, an iPad window closed and
///   reopened) takes it over.
/// - On iPad every other window is **secondary**, with a store of its own.
///   An iPhone has one scene, so new window state is always that scene's and
///   takes over as the primary: one store, as ever.
/// - The **app-wide owner** is the connected primary, else the first
///   connected secondary, so that work always has a window.
@MainActor
final class WindowRoster {
  enum Role: Equatable, Sendable { case primary, secondary }

  private struct Entry {
    weak var member: (any WindowRosterMember)?
    var role: Role
    var connected = true
    var ownsAppWide = false
    var isConnectedPrimary: Bool { role == .primary && connected }
  }

  private var entries: [Entry] = []
  /// The device has several windows (iPad).
  let multipleWindows: Bool
  /// After every change, even one that leaves the owner where it was: the
  /// owner may show another store now (`AppWideWork`).
  var onSettle: (() -> Void)?

  init(multipleWindows: Bool) {
    self.multipleWindows = multipleWindows
  }

  var members: [any WindowRosterMember] { entries.compactMap(\.member) }
  /// Members whose scene is connected.
  var connectedMembers: [any WindowRosterMember] { entries.filter(\.connected).compactMap(\.member) }
  var primary: (any WindowRosterMember)? { entries.first(where: \.isConnectedPrimary)?.member }
  var appWideOwner: (any WindowRosterMember)? { entries.first(where: \.ownsAppWide)?.member }

  /// A window's root appeared. Its role is returned, not sent.
  @discardableResult
  func join(_ member: any WindowRosterMember) -> Role {
    purge()
    if let index = index(of: member) { return entries[index].role }
    // One scene: whatever was there is stale.
    if !multipleWindows { entries.removeAll() }
    let role: Role = primary != nil ? .secondary : .primary
    entries.append(Entry(member: member, role: role))
    settle()
    return role
  }

  /// The window's view is in a scene. Members that were in that scene
  /// already are stale (a reload made new state for it) and leave; their
  /// primary role passes to `member`.
  func attached(_ member: any WindowRosterMember, replacing stale: [any WindowRosterMember]) {
    purge()
    var inheritsPrimary = false
    for old in stale where old !== member {
      guard let index = index(of: old) else { continue }
      if entries[index].isConnectedPrimary { inheritsPrimary = true }
      entries.remove(at: index)
    }
    guard let index = index(of: member) else { return settle() }
    entries[index].connected = true
    let othersHavePrimary = entries.indices.contains { $0 != index && entries[$0].isConnectedPrimary }
    if inheritsPrimary {
      assign(.primary, at: index)
    } else if entries[index].role == .primary && othersHavePrimary {
      assign(.secondary, at: index)
    }
    settle()
  }

  /// The window's scene disconnected.
  func detached(_ member: any WindowRosterMember) {
    purge()
    guard let index = index(of: member), entries[index].connected else { return }
    entries[index].connected = false
    settle()
  }

  /// A window's state went away (its entry's member is gone).
  func left() {
    purge()
    settle()
  }

  // MARK: - Private

  private func index(of member: any WindowRosterMember) -> Int? {
    entries.firstIndex { $0.member === member }
  }

  private func purge() {
    entries.removeAll { $0.member == nil }
  }

  private func assign(_ role: Role, at index: Int) {
    guard entries[index].role != role else { return }
    entries[index].role = role
    entries[index].member?.rosterAssigned(role)
  }

  private func settle() {
    let owner = entries.firstIndex(where: \.isConnectedPrimary)
      ?? entries.firstIndex(where: \.connected)
    var changed: [(any WindowRosterMember, Bool)] = []
    for index in entries.indices {
      let owns = index == owner
      guard entries[index].ownsAppWide != owns else { continue }
      entries[index].ownsAppWide = owns
      if let member = entries[index].member { changed.append((member, owns)) }
    }
    // Losses first, so two windows never both think they own it.
    for (member, owns) in changed.sorted(by: { !$0.1 && $1.1 }) {
      member.rosterOwnsAppWideWork(owns)
    }
    onSettle?()
  }
}
