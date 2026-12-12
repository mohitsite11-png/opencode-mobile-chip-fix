import SwiftUI

/// The drawer's title with Server Flow on (OC-582): the server picked shows
/// at once. Its name rolls in the way the menu goes (`ServerSwapMotion`), the
/// title's width springs to it, and an underline shimmers under it until
/// the server answers, then fills and fades. The menu checks the server
/// shown and gives every server it knows about a status glyph and word.
struct ServerFlowTitle: View {
  let current: OpenCodeServer
  /// In the menu's order.
  let servers: [OpenCodeServer]
  let status: HomeFeature.State.ConnectionStatus
  var credentialsRejected = false
  var switchingTo: OpenCodeServer?
  var reachability: [String: ServerReachability] = [:]
  let motion: ServerSwapMotion
  let onSwitch: (OpenCodeServer) -> Void
  let onRetry: () -> Void
  let onEdit: () -> Void
  let onManage: () -> Void

  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @State private var available: CGFloat = 0
  /// The chevron and its gap, measured: it grows with Dynamic Type.
  @State private var chevronWidth: CGFloat = 20

  private var shown: OpenCodeServer { switchingTo ?? current }

  private var target: ServerSwapTarget {
    ServerSwapTarget(current: current, switchingTo: switchingTo, servers: servers)
  }

  /// A switch speaks for itself: the server it left has nothing to offer.
  private var presentation: DrawerTitle.Presentation {
    DrawerTitle.Presentation(
      serverCount: servers.count,
      status: switchingTo == nil ? status : .connected,
      credentialsRejected: credentialsRejected
    )
  }

  private static let chevronGap: CGFloat = 6

  var body: some View {
    let presentation = presentation
    OfferedWidth {
      if presentation.hasMenu {
        menu(presentation)
      } else {
        label(presentation, chevron: false)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(shown.friendlyName)
          .accessibilityValue(accessibilityValue(presentation))
          .accessibilityAddTraits(.isHeader)
          .accessibilityIdentifier("drawer-title")
      }
    }
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
    .onChange(of: target, initial: true) { old, new in
      motion.sync(new, animated: old != new, reduceMotion: reducedMotion)
    }
    .animation(Motion.swap.animation(reduceMotion: reducedMotion), value: presentation)
  }

  private func accessibilityValue(_ presentation: DrawerTitle.Presentation) -> String {
    switchingTo == nil ? presentation.accessibilityValue : "Connecting"
  }

  private func menu(_ presentation: DrawerTitle.Presentation) -> some View {
    Menu {
      if presentation.listsServers {
        Section {
          ForEach(servers, id: \.persistenceID) { server in
            let isShown = server.persistenceID == shown.persistenceID
            let serverStatus = ServerMenuStatus.of(
              server, current: current, status: status, credentialsRejected: credentialsRejected,
              switchingTo: switchingTo, reachability: reachability
            )
            Toggle(isOn: Binding(get: { isShown }, set: { if $0, !isShown { onSwitch(server) } })) {
              if let serverStatus {
                Label(server.friendlyName, systemImage: serverStatus.systemImage)
                Text(serverStatus.title)
              } else {
                Text(server.friendlyName)
              }
            }
          }
        }
      }
      if presentation.offersTryAgain {
        Button("Try Again", systemImage: "arrow.clockwise", action: onRetry)
      }
      if presentation.offersEdit {
        Button("Edit Server…", systemImage: "key", action: onEdit)
      }
      Section {
        Button("Manage Servers…", systemImage: "gearshape", action: onManage)
      }
    } label: {
      label(presentation, chevron: true)
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .accessibilityLabel(shown.friendlyName)
    .accessibilityValue(accessibilityValue(presentation))
    .accessibilityHint(presentation.accessibilityHint ?? "")
    .accessibilityAddTraits(.isHeader)
    .accessibilityIdentifier("drawer-title")
  }

  private func label(_ presentation: DrawerTitle.Presentation, chevron: Bool) -> some View {
    let limit = max(available - (chevron ? chevronWidth : 0), 40)
    return HStack(spacing: Self.chevronGap) {
      names(presentation, limit: limit)
      if chevron {
        Image(systemName: "chevron.down")
          .font(.footnote.weight(.bold))
          .foregroundStyle(presentation.isDimmed && contrast != .increased ? .tertiary : .secondary)
          .fixedSize()
          .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { chevronWidth = $0 + Self.chevronGap }
          .accessibilityHidden(true)
      }
    }
    .frame(minHeight: 44)
    .contentShape(.rect)
  }

  private func names(_ presentation: DrawerTitle.Presentation, limit: CGFloat) -> some View {
    let travel = reducedMotion ? 0 : ServerFlowTunables.titleTravel.value
    let blur = reducedMotion ? 0 : ServerFlowTunables.blur.value
    let width = motion.width.map { min($0, limit) }
    return ZStack(alignment: .leading) {
      ForEach(motion.names) { pose in
        name(pose.name, presentation, limit: limit)
          .offset(y: pose.position * travel)
          .opacity(pose.opacity)
          .blur(radius: abs(pose.position) * blur)
      }
      if motion.names.isEmpty {
        name(shown.friendlyName, presentation, limit: limit)
      }
    }
    // Names lay out at full width and never truncate as the box springs;
    // a longer name leaving fades out past its edge.
    .frame(width: width == nil ? nil : limit, alignment: .leading)
    .frame(width: width, alignment: .leading)
    .mask(alignment: .leading) {
      LinearGradient(
        stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.9), .init(color: .clear, location: 1)],
        startPoint: .leading, endPoint: .trailing
      )
      .frame(width: (width ?? limit) * 1.1 + 4, height: 120)
    }
    .background(alignment: .leading) {
      // The shown name's width, truncated to the room, which the title
      // springs to, so the chevron sits right after a truncated name.
      nameText(shown.friendlyName, presentation)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { [id = shown.persistenceID] in
          motion.measured(id, width: $0)
        }
        .frame(width: limit, alignment: .leading)
        .hidden()
        .accessibilityHidden(true)
    }
    .overlay(alignment: .bottomLeading) {
      ServerFlowUnderline(presence: motion.underline, fill: motion.underlineFill, reducedMotion: reducedMotion)
        .frame(width: width)
        .offset(y: 2)
    }
  }

  private func name(_ text: String, _ presentation: DrawerTitle.Presentation, limit: CGFloat) -> some View {
    nameText(text, presentation)
      .frame(maxWidth: limit, alignment: .leading)
  }

  private func nameText(_ text: String, _ presentation: DrawerTitle.Presentation) -> some View {
    Text(text)
      .font(DrawerTunables.titleFont.value.font.weight(.bold))
      .foregroundStyle(presentation.isDimmed ? .secondary : .primary)
      .lineLimit(1)
      .truncationMode(.middle)
  }
}

/// Takes the width it's offered, whatever its content asks for, and lays the
/// content out from its leading edge. The title measures its room from this:
/// measured off a flexible frame, a name wider than the room widened the room,
/// the wider room let the name grow, and a long name never truncated, pushing
/// itself past the drawer's leading edge and the search button off its trailing one.
private struct OfferedWidth: Layout {
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let size = subviews.first?.sizeThatFits(proposal) ?? .zero
    let offered = proposal.width.flatMap { $0.isFinite ? $0 : nil }
    return CGSize(width: offered ?? size.width, height: size.height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(
      at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
      proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
    )
  }
}

/// The line under the name while a server connects: a sweep runs along it
/// once per `Motion.sweepPeriod` (`AmbientClock`, in step with every other
/// sweep), and it fills when the server answers. Reduce Motion holds the sweep.
struct ServerFlowUnderline: View {
  let presence: CGFloat
  let fill: CGFloat
  let reducedMotion: Bool

  var body: some View {
    if presence > 0.001 {
      AmbientTimelineView(isActive: fill < 1) { sample in
        GeometryReader { proxy in
          let width = proxy.size.width
          let eased = UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.4, y: 0), endControlPoint: UnitPoint(x: 0.2, y: 1)).value(at: sample.sweep)
          ZStack(alignment: .leading) {
            Capsule().fill(.quaternary)
            if !reducedMotion, !sample.isSettled {
              Capsule()
                .fill(.secondary)
                .frame(width: width * 0.32)
                .offset(x: width * 0.32 * (-1 + 4.2 * eased))
            }
            Capsule()
              .fill(.secondary)
              .scaleEffect(x: max(fill, 0.0001), anchor: .leading)
          }
          .clipShape(.capsule)
        }
      }
      .frame(height: 2)
      .opacity(presence)
      .accessibilityHidden(true)
      .allowsHitTesting(false)
    }
  }
}
