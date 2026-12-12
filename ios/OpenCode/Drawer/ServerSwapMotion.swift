import SwiftUI

/// The server the drawer shows, as the swap's motion needs it.
nonisolated struct ServerSwapTarget: Equatable, Sendable {
  /// Its persistence ID.
  var id: String
  var name: String
  /// Its place in the server menu: the name rolls the way the menu goes.
  var order: Int
  /// Not answered yet: the underline shimmers under the name.
  var isConnecting: Bool
}

extension ServerSwapTarget {
  /// The server picked, from the moment it's picked.
  init(current: OpenCodeServer, switchingTo: OpenCodeServer?, servers: [OpenCodeServer]) {
    let shown = switchingTo ?? current
    self.init(
      id: shown.persistenceID,
      name: shown.friendlyName,
      order: servers.firstIndex { $0.persistenceID == shown.persistenceID } ?? 0,
      isConnecting: switchingTo != nil
    )
  }
}

/// Title Leads (Server Flow, D-141): the drawer's name rolls to the server
/// picked and its rows hang off it like a chain, each springing after the
/// one above, the first after the name. Every spring keeps its velocity, so
/// picking again mid-swap turns everything round from where it is. Steps on
/// one display link; `DrawerTitle` reads the names, width and underline, and
/// `DrawerListController` places its rows from `rows(of:count:)` on
/// `onFrame`. Positions are in travel units: 0 at rest, ±1 a full travel.
///
/// The springs are roles: the name arrives on `Motion.panelOpen` (the person
/// picked it), the width, the rows and the underline's fill on `layout`,
/// everything leaving on `collapse`, and the underline fades on `dim`. Only
/// the chain's lag (`ServerFlowTunables.chainLag`) is its own. Under Reduce
/// Motion nothing travels, so each runs on `Motion.reduced`, a cross-fade.
@MainActor @Observable
final class ServerSwapMotion {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  struct NamePose: Identifiable, Equatable {
    let id: String
    var name: String
    var position: CGFloat
    var opacity: Double
  }

  struct RowPose: Equatable {
    var position: CGFloat
    var opacity: CGFloat
  }

  /// Every name on screen, the one shown last.
  private(set) var names: [NamePose] = []
  /// The title's width, springing to the shown name's.
  private(set) var width: CGFloat?
  /// The underline's presence and how far it has filled.
  private(set) var underline: CGFloat = 0
  private(set) var underlineFill: CGFloat = 0

  /// Called each frame the rows move.
  @ObservationIgnored var onFrame: (() -> Void)?

  private struct Entry {
    let id: String
    var name: String
    var position: SpringSolver
    /// The rows' fade: 0 once a server's list has left.
    var rows: SpringSolver
    var exiting = false

    var opacity: CGFloat { ServerSwapMotion.opacity(at: position.value) }
  }

  @ObservationIgnored private var entries: [Entry] = []
  @ObservationIgnored private var chains: [String: [SpringSolver]] = [:]
  @ObservationIgnored private var widths: [String: CGFloat] = [:]
  @ObservationIgnored private var widthSpring: SpringSolver?
  @ObservationIgnored private var cue = SpringSolver(.dim, positionEpsilon: 0.002, velocityEpsilon: 0.02)
  @ObservationIgnored private var fill = SpringSolver(.layout, positionEpsilon: 0.002, velocityEpsilon: 0.02)
  @ObservationIgnored private var reduceMotion = false
  @ObservationIgnored private(set) var shown: ServerSwapTarget?
  @ObservationIgnored private var link: MotionDisplayLink?

  /// A position this far from rest is fully faded.
  nonisolated static let fadeAt: CGFloat = 0.7

  nonisolated static func opacity(at position: CGFloat) -> CGFloat {
    min(max(1 - abs(position) / fadeAt, 0), 1)
  }

  init() {
    link = MotionDisplayLink(surface: "drawer.server-swap") { [weak self] tick in
      guard let self else { return .stop }
      return self.step(dt: tick.dt) ? .continue : .stop
    }
  }

  var isMoving: Bool { link?.isRunning ?? false }

  /// Shows a server. Idempotent: the title and the list both call it with
  /// what they're about to draw, whichever comes first.
  func sync(_ target: ServerSwapTarget, animated: Bool, reduceMotion: Bool) {
    guard target != shown else { return }
    let previous = shown
    shown = target
    self.reduceMotion = reduceMotion
    guard let previous, animated else {
      snap(to: target)
      return
    }
    if previous.id != target.id {
      let direction: CGFloat = target.order < previous.order ? -1 : 1
      if let index = entries.firstIndex(where: { $0.id == target.id }) {
        // Came back before it left: it turns round from where it is.
        entries[index].exiting = false
        entries[index].name = target.name
        entries[index].position.retarget(to: 0, role: .panelOpen, reduceMotion: reduceMotion)
        entries[index].rows.retarget(to: 1, role: .layout, reduceMotion: reduceMotion)
        entries.append(entries.remove(at: index))
      } else {
        entries.append(Entry(
          id: target.id, name: target.name,
          position: spring(.panelOpen, from: direction, to: 0),
          rows: spring(.layout, from: 1, to: 1)
        ))
        chains[target.id] = nil
      }
      for index in entries.indices where entries[index].id != target.id && !entries[index].exiting {
        entries[index].exiting = true
        entries[index].position.retarget(to: -direction, role: .collapse, reduceMotion: reduceMotion)
        entries[index].rows.retarget(to: 0, role: .collapse, reduceMotion: reduceMotion)
      }
      if let width = widths[target.id] { retargetWidth(width) }
    } else if let index = entries.firstIndex(where: { $0.id == target.id }) {
      entries[index].name = target.name
    }
    if target.isConnecting {
      if cue.target == 0 { fill = spring(.layout, from: 0, to: 0, epsilon: 0.002) }
      cue.retarget(to: 1, role: .dim, reduceMotion: reduceMotion)
    } else if cue.target != 0 {
      if previous.isConnecting, previous.id == target.id {
        // It answered: the underline fills, then fades.
        fill.retarget(to: 1, role: .layout, reduceMotion: reduceMotion)
        cue.retarget(to: 0, role: .dim, reduceMotion: reduceMotion)
      } else {
        cue.retarget(to: 0, role: .collapse, reduceMotion: reduceMotion)
      }
    }
    publish()
    link?.start()
  }

  /// A name's natural width, measured by the title.
  func measured(_ id: String, width: CGFloat) {
    guard widths[id] != width else { return }
    widths[id] = width
    guard id == shown?.id else { return }
    if self.width == nil || !isMoving {
      widthSpring = spring(.layout, from: width, to: width, epsilon: 0.1)
      self.width = width
    } else {
      retargetWidth(width)
    }
  }

  /// Where a server's first `count` rows are, extending its chain as rows
  /// appear (they start where the row above them is).
  func rows(of server: String, count: Int) -> [RowPose] {
    guard let entry = entries.first(where: { $0.id == server }) else {
      return Array(repeating: RowPose(position: 0, opacity: 1), count: count)
    }
    var chain = chains[server] ?? []
    while chain.count < count {
      let above = chain.last?.value ?? entry.position.value
      // Stepped toward the row above at the chain's lag (`step`).
      chain.append(spring(.layout, from: above, to: above))
    }
    chains[server] = chain
    let fade = min(max(entry.rows.value, 0), 1)
    return chain.prefix(count).map { RowPose(position: $0.value, opacity: Self.opacity(at: $0.value) * fade) }
  }

  /// Servers whose rows are still leaving.
  var leaving: [String] {
    entries.filter(\.exiting).map(\.id)
  }

  private func retargetWidth(_ width: CGFloat) {
    if widthSpring == nil {
      widthSpring = spring(.layout, from: width, to: width, epsilon: 0.1)
    }
    widthSpring?.retarget(to: width, role: .layout, reduceMotion: reduceMotion)
  }

  private func snap(to target: ServerSwapTarget) {
    link?.stop()
    entries = [Entry(
      id: target.id, name: target.name,
      position: spring(.panelOpen, from: 0, to: 0),
      rows: spring(.layout, from: 1, to: 1)
    )]
    chains = [:]
    if let width = widths[target.id] {
      widthSpring = spring(.layout, from: width, to: width, epsilon: 0.1)
    }
    cue = spring(.dim, from: target.isConnecting ? 1 : 0, to: target.isConnecting ? 1 : 0, epsilon: 0.002)
    fill = spring(.layout, from: 0, to: 0, epsilon: 0.002)
    publish()
    onFrame?()
  }

  /// Steps every spring; false once all have settled.
  private func step(dt: CGFloat) -> Bool {
    var moving = false
    for index in entries.indices {
      if !entries[index].position.step(dt: dt).isSettled { moving = true }
      if !entries[index].rows.step(dt: dt).isSettled { moving = true }
    }
    // Each row trails the one above by the chain's lag, critically damped;
    // under Reduce Motion the rows fade together with the name.
    let follow = reduceMotion
      ? MotionRole.reduced.curve().springParameters
      : SpringSolver.parameters(duration: ServerFlowTunables.chainLag.value, bounce: 0)
    for entry in entries {
      guard var chain = chains[entry.id] else { continue }
      var leader = entry.position.value
      for index in chain.indices {
        // Each row springs after the one above it; the first after the name.
        if !chain[index].step(toward: leader, omega: follow.omega, zeta: follow.zeta, dt: dt, snapWhenSettled: true).isSettled {
          moving = true
        }
        leader = chain[index].value
      }
      chains[entry.id] = chain
    }
    if var spring = widthSpring {
      if !spring.step(dt: dt).isSettled { moving = true }
      widthSpring = spring
    }
    if !cue.step(dt: dt).isSettled { moving = true }
    if !fill.step(dt: dt).isSettled { moving = true }
    // A name gone from sight takes its rows with it.
    let gone = Set(entries.filter { $0.exiting && $0.opacity < 0.01 && $0.rows.value < 0.01 }.map(\.id))
    if !gone.isEmpty {
      entries.removeAll { gone.contains($0.id) }
      for id in gone { chains[id] = nil }
    }
    publish()
    onFrame?()
    return moving
  }

  private func publish() {
    let poses = entries.map { NamePose(id: $0.id, name: $0.name, position: $0.position.value, opacity: Double($0.opacity)) }
    if poses != names { names = poses }
    if let spring = widthSpring, width != spring.value { width = spring.value }
    let presence = min(max(cue.value, 0), 1)
    if underline != presence { underline = presence }
    let filled = min(max(fill.value, 0), 1)
    if underlineFill != filled { underlineFill = filled }
  }

  private func spring(_ role: MotionRole, from value: CGFloat, to target: CGFloat, epsilon: CGFloat = 0.001) -> SpringSolver {
    SpringSolver(role, value: value, target: target, reduceMotion: reduceMotion, positionEpsilon: epsilon, velocityEpsilon: epsilon * 10)
  }
}
