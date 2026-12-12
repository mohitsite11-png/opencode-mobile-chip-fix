import ComposableArchitecture
import SwiftUI

/// The tray a Server Details tile or banner opens: one job per tray, zooming
/// out of what was tapped.
struct ServerDetailsTray: View {
  let store: StoreOf<ServerDetailsFeature>
  let tray: ServerDetailsFeature.Tray

  var body: some View {
    NavigationStack {
      switch tray {
      case .mcp: MCPServersTray(store: store)
      case .accounts: AccountsTray(accounts: store.capabilities?.accounts ?? [])
      case .skills: SkillsTray(skills: store.capabilities?.skills ?? [])
      case let .server(name): MCPServerTray(store: store, name: name)
      }
    }
    .presentationDetents(detents)
    .presentationDragIndicator(.visible)
  }

  private var detents: Set<PresentationDetent> {
    switch tray {
    case .skills: [.large]
    default: [.medium, .large]
    }
  }
}

private struct CloseButton: ToolbarContent {
  @Environment(\.dismiss) private var dismiss

  var body: some ToolbarContent {
    ToolbarItem(placement: .topBarTrailing) {
      Button(role: .close) { dismiss() }
        .accessibilityIdentifier("server-details-tray-close")
    }
  }
}

// MARK: MCP servers

struct MCPServersTray: View {
  let store: StoreOf<ServerDetailsFeature>
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let servers = store.mcpServers
    let connected = servers.filter { $0.status == .connected }.count
    List {
      ForEach(servers) { mcp in
        NavigationLink(value: mcp.name) {
          MCPServerRow(mcp: mcp) {
            if let action = ServerDetailsFeature.Action.primaryAction(for: mcp) { store.send(action) }
          }
        }
        .accessibilityIdentifier("server-details-row-\(mcp.name)")
      }
    }
    .animation(Motion.layout.animation(reduceMotion: reduceMotion), value: servers)
    .navigationTitle("MCP Servers")
    .navigationSubtitle("\(connected) of \(servers.count) connected")
    .navigationBarTitleDisplayMode(.inline)
    .navigationDestination(for: String.self) { name in
      MCPServerTray(store: store, name: name)
    }
    .toolbar { CloseButton() }
  }
}

private struct MCPServerRow: View {
  let mcp: OpenCodeMCPServer
  let action: () -> Void

  var body: some View {
    let brand = ServerBrand.mcp(mcp.name)
    HStack(spacing: 12) {
      StatusRingTile(brand: brand, status: mcp.status)
      VStack(alignment: .leading, spacing: 1) {
        Text(brand.name)
          .font(.body.weight(.semibold))
        Text(mcp.status.title)
          .font(.subheadline)
          .foregroundStyle(mcp.status.tint)
          .contentTransition(.interpolate)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .combine)
      if case .pending = mcp.status {
        ProgressView()
          .controlSize(.small)
          .frame(minWidth: 44, minHeight: 44)
      } else {
        Button(MCPServerTray.actionTitle(mcp.status), action: action)
          .buttonStyle(CapsuleActionStyle(kind: MCPServerTray.actionKind(mcp.status)))
          .accessibilityIdentifier("server-details-row-action-\(mcp.name)")
      }
    }
    .padding(.vertical, 2)
  }
}

/// One MCP server: its status, the full error when it failed, and one action.
struct MCPServerTray: View {
  let store: StoreOf<ServerDetailsFeature>
  let name: String
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  static func actionTitle(_ status: OpenCodeMCPServer.Status) -> String {
    switch status {
    case .needsAuth: "Sign In"
    case .failed: "Retry"
    case .connected: "Disconnect"
    default: "Connect"
    }
  }

  static func actionKind(_ status: OpenCodeMCPServer.Status) -> CapsuleActionStyle.Kind {
    switch status {
    case .needsAuth: .prominent
    case .failed: .inverse
    case .connected: .neutral
    default: .tinted
    }
  }

  var body: some View {
    Group {
      if let mcp = store.mcpServers.first(where: { $0.name == name }) {
        detail(mcp)
      } else {
        ContentUnavailableView("Server Removed", systemImage: "server.rack")
      }
    }
    .navigationBarTitleDisplayMode(.inline)
    .toolbar { CloseButton() }
  }

  private func detail(_ mcp: OpenCodeMCPServer) -> some View {
    let brand = ServerBrand.mcp(mcp.name)
    return ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        HStack(spacing: 14) {
          StatusRingTile(brand: brand, status: mcp.status, size: 48)
          VStack(alignment: .leading, spacing: 2) {
            Text(brand.name)
              .font(.title2.bold())
            Text(mcp.status.title)
              .font(.subheadline.weight(.medium))
              .foregroundStyle(mcp.status.tint)
              .contentTransition(.interpolate)
          }
        }
        .accessibilityElement(children: .combine)

        switch mcp.status {
        case .failed:
          if let error = mcp.errorText {
            Text(error)
              .font(.footnote.monospaced())
              .foregroundStyle(.primary)
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(14)
              .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                  .fill(.red.opacity(0.1))
                  .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.red.opacity(0.25), lineWidth: 0.5))
              }
              .accessibilityIdentifier("server-details-error")
          }
        case .needsAuth:
          Text("Its tools work once you sign in. Sign In opens \(brand.name) in Safari.")
            .font(.body)
            .foregroundStyle(.secondary)
        default:
          EmptyView()
        }

        LabeledContent("Config Name") {
          Text(mcp.name).font(.subheadline.monospaced())
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)

        action(mcp)
      }
      .padding(.horizontal, 20)
      .padding(.top, 4)
      .padding(.bottom, 24)
    }
    .animation(Motion.layout.animation(reduceMotion: reduceMotion), value: mcp)
  }

  @ViewBuilder
  private func action(_ mcp: OpenCodeMCPServer) -> some View {
    switch mcp.status {
    case .pending:
      Button {} label: {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("Connecting…")
        }
        .frame(maxWidth: .infinity)
      }
      .openCodeSecondaryButton()
      .disabled(true)
    case .connected:
      Button { store.send(.disconnectTapped(mcp.name)) } label: {
        Text("Disconnect").frame(maxWidth: .infinity)
      }
      .openCodeSecondaryButton()
      .accessibilityIdentifier("server-details-action")
    default:
      Button {
        if let action = ServerDetailsFeature.Action.primaryAction(for: mcp) { store.send(action) }
      } label: {
        Text(Self.actionTitle(mcp.status)).frame(maxWidth: .infinity)
      }
      .openCodePrimaryButton()
      .accessibilityIdentifier("server-details-action")
    }
  }
}

// MARK: Accounts

struct AccountsTray: View {
  let accounts: [OpenCodeAccount]

  var body: some View {
    List(accounts) { account in
      let brand = ServerBrand.account(account)
      HStack(spacing: 12) {
        BrandTile(brand: brand, size: 36, round: true)
        VStack(alignment: .leading, spacing: 1) {
          Text(account.provider)
            .font(.body.weight(.semibold))
          if let subtitle = account.subtitle {
            Text(subtitle)
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        Text(account.methodTitle)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
          .background(Color(.tertiarySystemFill), in: .capsule)
      }
      .padding(.vertical, 2)
      .accessibilityElement(children: .combine)
    }
    .overlay {
      if accounts.isEmpty { ContentUnavailableView("No Accounts", systemImage: "person.crop.circle") }
    }
    .navigationTitle("Accounts")
    .navigationSubtitle("Sign-ins this server holds")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar { CloseButton() }
  }
}

extension OpenCodeAccount {
  var methodTitle: String {
    switch method {
    case .oauth: "Sign-In"
    case .key: "API Key"
    case .external: "External"
    case .environment: "Environment"
    }
  }

  /// A Console workspace, a key's variable, or nothing for “default”.
  var subtitle: String? {
    if method == .environment { return label.isEmpty ? nil : "Key from \(label)" }
    return label.isEmpty || label == "default" ? nil : label
  }
}

// MARK: Skills

struct SkillsTray: View {
  let skills: [OpenCodeAutocompleteSkill]
  @State private var query = ""

  private var shown: [OpenCodeAutocompleteSkill] {
    guard !query.isEmpty else { return skills }
    return skills.filter {
      $0.name.localizedCaseInsensitiveContains(query) || ($0.description ?? "").localizedCaseInsensitiveContains(query)
    }
  }

  var body: some View {
    List(shown) { skill in
      VStack(alignment: .leading, spacing: 3) {
        Text(skill.name)
          .font(.body.monospaced().weight(.medium))
        if let description = skill.description, !description.isEmpty {
          Text(description)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(3)
        }
      }
      .padding(.vertical, 2)
      .accessibilityElement(children: .combine)
    }
    .overlay {
      if shown.isEmpty {
        ContentUnavailableView(query.isEmpty ? "No Skills" : "No Results", systemImage: "book.closed")
      }
    }
    .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Skills")
    .navigationTitle("Skills")
    .navigationSubtitle("\(skills.count) on this server")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar { CloseButton() }
  }
}
