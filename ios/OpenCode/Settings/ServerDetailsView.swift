import ComposableArchitecture
import SwiftUI

/// Settings › Developer's Server Details row.
struct ServerDetailsSettingsSection: View {
  let server: OpenCodeServer

  var body: some View {
    Section {
      NavigationLink {
        // A new server is a new page: no reads or actions reach the old one.
        ServerDetailsView(server: server)
          .id(server.persistenceID)
      } label: {
        SettingsRow("Server Details", symbol: "server.rack", color: .teal)
      }
      .accessibilityIdentifier("settings-server-details")
    }
  }
}

/// Server Details (D-125 Overview Tiles): problems as banners with their
/// action, then three tiles (MCP servers, Accounts, Skills) that each open a
/// tray with the full list. Values on a 4 pt grid; radii 26 tiles, 22 banners.
struct ServerDetailsView: View {
  @State private var store: StoreOf<ServerDetailsFeature>
  @State private var code = ""
  @Namespace private var zoom
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  init(server: OpenCodeServer) {
    _store = State(initialValue: Store(initialState: ServerDetailsFeature.State(server: server)) {
      ServerDetailsFeature()
    })
  }

  var body: some View {
    ScrollView {
      content
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 32)
    }
    .background(Color(.systemGroupedBackground))
    .navigationTitle("Server Details")
    .screenName("Settings › Server Details")
    .navigationBarTitleDisplayMode(.inline)
    .task { store.send(.task) }
    .onDisappear { store.send(.disappeared) }
    .refreshable { await store.send(.refreshPulled).finish() }
    .sheet(item: Binding(get: { store.tray }, set: { store.send(.trayChanged($0)) })) { tray in
      ServerDetailsTray(store: store, tray: tray)
        .navigationTransition(.zoom(sourceID: tray.id, in: zoom))
    }
    .alert(
      "Paste the Code",
      isPresented: Binding(get: { store.awaitingCode }, set: { if !$0, store.awaitingCode { store.send(.codeCancelled) } })
    ) {
      TextField("Code", text: $code)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
      Button("Cancel", role: .cancel) { store.send(.codeCancelled) }
      Button("Sign In") {
        store.send(.codeSubmitted(code))
        code = ""
      }
    } message: {
      Text(store.signIn?.attempt.instructions ?? "")
    }
    // The pasted authorization code shows in a plain field.
    .hidesFromScreenshots(while: store.awaitingCode)
  }

  @ViewBuilder
  private var content: some View {
    if let capabilities = store.capabilities {
      VStack(spacing: 12) {
        if let error = store.mcpError {
          Label(error, systemImage: "exclamationmark.circle.fill")
            .font(.footnote.weight(.medium))
            .foregroundStyle(.red)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .motionMicroTransition()
        }
        ForEach(store.problems) { mcp in
          ProblemBanner(mcp: mcp) {
            if let action = ServerDetailsFeature.Action.primaryAction(for: mcp) { store.send(action) }
          }
            .matchedTransitionSource(id: ServerDetailsFeature.Tray.server(mcp.name).id, in: zoom)
            .onTapGesture { store.send(.trayChanged(.server(mcp.name))) }
            .motionSwapTransition()
        }
        mcpTile
        HStack(alignment: .top, spacing: 12) {
          accountsTile(capabilities.accounts)
          skillsTile(capabilities.skills)
        }
      }
      .animation(Motion.layout.animation(reduceMotion: reduceMotion), value: store.mcpServers)
      .animation(Motion.layout.animation(store.mcpError == nil ? .exit : .enter, reduceMotion: reduceMotion), value: store.mcpError)
    } else if let error = store.error {
      ContentUnavailableView {
        Label("Couldn’t Load Server Details", systemImage: "exclamationmark.triangle")
      } description: {
        Text(error)
      } actions: {
        Button("Try Again") { store.send(.refreshPulled) }
      }
      .padding(.top, 80)
    } else {
      ProgressView()
        .frame(maxWidth: .infinity, minHeight: 240)
    }
  }

  // MARK: Tiles

  private var mcpTile: some View {
    let servers = store.mcpServers
    let connected = servers.filter { $0.status == .connected }.count
    let shown = servers.count > 6 ? Array(servers.prefix(5)) : servers
    return overviewTile(
      tray: .mcp,
      title: "MCP Servers",
      value: "\(connected) of \(servers.count) connected",
      id: "server-details-mcp",
      bottomPadding: 20
    ) {
      HStack(alignment: .top, spacing: 12) {
        VStack(alignment: .leading, spacing: 0) {
          TileLabel(title: "MCP Servers")
          BigCount(value: connected, total: servers.count)
            .padding(.top, 8)
          Text(servers.isEmpty ? "No MCP servers" : "connected")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(42), spacing: 12), count: 3), spacing: 12) {
          ForEach(shown) { mcp in
            StatusRingTile(brand: .mcp(mcp.name), status: mcp.status)
          }
          if servers.count > 6 {
            Text("+\(servers.count - 5)")
              .font(.subheadline.weight(.semibold).monospacedDigit())
              .foregroundStyle(.secondary)
              .frame(width: 42, height: 42)
              .background(.quaternary, in: .rect(cornerRadius: 13.5, style: .continuous))
          }
        }
        .fixedSize()
        .padding(.top, 6)
      }
    }
  }

  private func accountsTile(_ accounts: [OpenCodeAccount]) -> some View {
    overviewTile(tray: .accounts, title: "Accounts", value: "\(accounts.count)", id: "server-details-accounts") {
      VStack(alignment: .leading, spacing: 0) {
        TileLabel(title: "Accounts")
        BigCount(value: accounts.count)
          .padding(.top, 8)
        HStack(spacing: -8) {
          ForEach(accounts.prefix(5)) { account in
            BrandTile(brand: .account(account), size: 30, round: true)
              .padding(2.5)
              .background(Color(.secondarySystemGroupedBackground), in: .circle)
          }
        }
        .padding(.top, 8)
        .padding(.leading, -2.5)
        .frame(height: 35, alignment: .leading)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func skillsTile(_ skills: [OpenCodeAutocompleteSkill]) -> some View {
    overviewTile(tray: .skills, title: "Skills", value: "\(skills.count)", id: "server-details-skills") {
      VStack(alignment: .leading, spacing: 0) {
        TileLabel(title: "Skills")
        BigCount(value: skills.count)
          .padding(.top, 8)
        VStack(alignment: .leading, spacing: 1) {
          ForEach(skills.prefix(2)) { skill in
            Text(skill.name)
          }
        }
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mask(TrailingFade())
        .padding(.top, 8)
        .frame(height: 35, alignment: .bottomLeading)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func overviewTile<Content: View>(
    tray: ServerDetailsFeature.Tray,
    title: String,
    value: String,
    id: String,
    bottomPadding: CGFloat = 18,
    @ViewBuilder content: () -> Content
  ) -> some View {
    Button {
      store.send(.trayChanged(tray))
    } label: {
      content()
        .padding(EdgeInsets(top: 16, leading: 18, bottom: bottomPadding, trailing: 18))
        .serverDetailsCard()
    }
    .openCodePressStyle()
    .matchedTransitionSource(id: tray.id, in: zoom)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(title)
    .accessibilityValue(value)
    .accessibilityAddTraits(.isButton)
    .accessibilityIdentifier(id)
  }
}

// MARK: Pieces

/// A problem on top of the page: the server, what's wrong, and its action.
struct ProblemBanner: View {
  let mcp: OpenCodeMCPServer
  let action: () -> Void

  private var needsAuth: Bool { if case .needsAuth = mcp.status { true } else { false } }

  var body: some View {
    let brand = ServerBrand.mcp(mcp.name)
    let tone = mcp.status.tint
    let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
    HStack(spacing: 12) {
      BrandTile(brand: brand, size: 36)
      VStack(alignment: .leading, spacing: 1) {
        Text(needsAuth ? "\(brand.name) needs you to sign in" : "\(brand.name) couldn’t connect")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
          .lineLimit(2)
        if !needsAuth, let error = mcp.shortError {
          Text(error)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, alignment: .leading)
            .mask(TrailingFade())
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      Button(needsAuth ? "Sign In" : "Retry", action: action)
        .buttonStyle(CapsuleActionStyle(kind: needsAuth ? .prominent : .inverse))
        .accessibilityIdentifier("server-details-banner-action-\(mcp.name)")
    }
    .padding(.vertical, 10)
    .padding(.leading, 12)
    .padding(.trailing, 10)
    .background {
      shape
        .fill(Color(.secondarySystemGroupedBackground))
        .overlay(shape.fill(tone.opacity(0.13)))
        .overlay(shape.strokeBorder(tone.opacity(0.3), lineWidth: 0.5))
    }
    .contentShape(shape)
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("server-details-banner-\(mcp.name)")
  }
}

/// A capsule action in a row or banner: Sign In, Retry, Connect, Disconnect.
struct CapsuleActionStyle: ButtonStyle {
  enum Kind { case prominent, inverse, tinted, neutral }
  let kind: Kind

  func makeBody(configuration: Configuration) -> some View {
    let (fill, text): (Color, Color) = switch kind {
    case .prominent: (.blue, .white)
    case .inverse: (Color(.label), Color(.systemBackground))
    case .tinted: (.blue.opacity(0.15), .blue)
    case .neutral: (Color(.tertiarySystemFill), .primary)
    }
    configuration.label
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(text)
      .padding(.horizontal, 14)
      .frame(height: 32)
      .background(fill, in: .capsule)
      .motionPressEffect(configuration.isPressed)
      .frame(minHeight: 44)
      .contentShape(.rect)
  }
}

private struct TileLabel: View {
  let title: String

  var body: some View {
    HStack(spacing: 4) {
      Text(title)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.secondary)
      Image(systemName: "chevron.right")
        .font(.caption2.weight(.bold))
        .foregroundStyle(.tertiary)
    }
  }
}

private struct BigCount: View {
  let value: Int
  var total: Int?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 1) {
      Text("\(value)")
        .font(.system(size: 44, weight: .bold, design: .rounded))
        // Under Reduce Motion the digits cross-fade instead of rolling.
        .contentTransition(reduceMotion ? .opacity : .numericText(value: Double(value)))
      if let total {
        Text("/\(total)")
          .font(.system(size: 24, weight: .semibold, design: .rounded))
          .foregroundStyle(.tertiary)
      }
    }
    .monospacedDigit()
    .foregroundStyle(.primary)
    .animation(Motion.layout.animation(reduceMotion: reduceMotion), value: value)
  }
}

/// Soft right edge for text that runs past its tile (no hard crops).
struct TrailingFade: View {
  var body: some View {
    LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.82), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing)
  }
}

extension View {
  fileprivate func serverDetailsCard() -> some View {
    let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
    return background {
      shape
        .fill(Color(.secondarySystemGroupedBackground))
        .overlay(shape.strokeBorder(.primary.opacity(0.06), lineWidth: 0.5))
    }
    .contentShape(shape)
  }
}
