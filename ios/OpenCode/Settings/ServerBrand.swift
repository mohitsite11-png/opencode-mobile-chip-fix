import SwiftUI

/// How an MCP server or provider account looks in Server Details: its brand
/// mark on its brand colour, or a monogram tile when the app doesn't know it.
/// The server sends no logos, so known names map to marks bundled in
/// `ProviderIcons.xcassets` (`mcp-*` from simple-icons, `provider-*`).
nonisolated struct ServerBrand: Equatable, Sendable {
  var name: String
  var asset: String?
  var fill: UInt32
  var glyph: UInt32
  var monogram: String

  private struct Known {
    let matches: [String]
    let name: String
    let asset: String
    let fill: UInt32
    var glyph: UInt32 = 0xFFFFFF
  }

  private static let knownMCP: [Known] = [
    Known(matches: ["github"], name: "GitHub", asset: "mcp-github", fill: 0x2B3137),
    Known(matches: ["linear"], name: "Linear", asset: "mcp-linear", fill: 0x5E6AD2),
    Known(matches: ["sentry"], name: "Sentry", asset: "mcp-sentry", fill: 0x40346B),
    Known(matches: ["figma"], name: "Figma", asset: "mcp-figma", fill: 0xF24E1E),
    Known(matches: ["notion"], name: "Notion", asset: "mcp-notion", fill: 0xF4F4F4, glyph: 0x111111),
    Known(matches: ["slack"], name: "Slack", asset: "mcp-slack", fill: 0x4A154B),
    Known(matches: ["stripe"], name: "Stripe", asset: "mcp-stripe", fill: 0x635BFF),
    Known(matches: ["supabase"], name: "Supabase", asset: "mcp-supabase", fill: 0x1C1C1C, glyph: 0x3ECF8E),
    Known(matches: ["cloudflare"], name: "Cloudflare", asset: "mcp-cloudflare", fill: 0xF38020),
    Known(matches: ["atlassian", "jira", "confluence"], name: "Atlassian", asset: "mcp-atlassian", fill: 0x0052CC),
    Known(matches: ["postgres"], name: "Postgres", asset: "mcp-postgresql", fill: 0x336791),
    Known(matches: ["docker"], name: "Docker", asset: "mcp-docker", fill: 0x2496ED),
    Known(matches: ["chrome"], name: "Chrome DevTools", asset: "mcp-googlechrome", fill: 0x1A73E8),
    Known(matches: ["playwright"], name: "Playwright", asset: "mcp-playwright", fill: 0x2EAD33),
  ]

  /// Provider fills for `provider-<integrationID>` marks; others sit on a neutral tile.
  private static let providerFills: [String: (UInt32, UInt32)] = [
    "openai": (0xFFFFFF, 0x0D0D0D),
    "anthropic": (0xD97757, 0x1D1007),
    "opencode": (0xF4F4F5, 0x121212),
    "opencode-go": (0xF4F4F5, 0x121212),
    "github-copilot": (0x2B3137, 0xFFFFFF),
    "google": (0xFFFFFF, 0x1A73E8),
    "xai": (0x111111, 0xFFFFFF),
    "openrouter": (0x6467F2, 0xFFFFFF),
  ]

  /// Muted tile colours for monograms, picked by a stable hash of the name.
  private static let monogramFills: [UInt32] = [0x46526A, 0x4F5D4A, 0x6A4A5E, 0x4A5F6A, 0x6A5A46, 0x584A6A]

  static func mcp(_ name: String, assetExists: (String) -> Bool = { UIImage(named: $0) != nil }) -> ServerBrand {
    let lower = name.lowercased()
    if let known = knownMCP.first(where: { $0.matches.contains(where: lower.contains) }), assetExists(known.asset) {
      return ServerBrand(name: known.name, asset: known.asset, fill: known.fill, glyph: known.glyph, monogram: monogram(name))
    }
    return monogramBrand(name)
  }

  static func account(_ account: OpenCodeAccount, assetExists: (String) -> Bool = { UIImage(named: $0) != nil }) -> ServerBrand {
    let asset = "provider-\(account.integrationID)"
    guard assetExists(asset) else { return monogramBrand(account.provider) }
    let (fill, glyph) = providerFills[account.integrationID] ?? (0x3A3A3C, 0xFFFFFF)
    return ServerBrand(name: account.provider, asset: asset, fill: fill, glyph: glyph, monogram: monogram(account.provider))
  }

  static func monogramBrand(_ name: String) -> ServerBrand {
    var hash: UInt32 = 5381
    for byte in name.utf8 { hash = (hash &* 33) &+ UInt32(byte) }
    return ServerBrand(name: name, asset: nil, fill: monogramFills[Int(hash % UInt32(monogramFills.count))], glyph: 0xFFFFFF, monogram: monogram(name))
  }

  /// “browser-control” → “BC”, “exa” → “Ex”.
  static func monogram(_ name: String) -> String {
    let words = name.split(whereSeparator: { "-_. /".contains($0) }).filter { !$0.isEmpty }
    if words.count >= 2 { return words.prefix(2).compactMap { $0.first.map { String($0).uppercased() } }.joined() }
    guard let word = words.first else { return "?" }
    return word.prefix(1).uppercased() + word.dropFirst().prefix(1).lowercased()
  }
}

extension Color {
  init(serverBrandHex hex: UInt32) {
    self.init(
      .sRGB,
      red: Double((hex >> 16) & 0xFF) / 255,
      green: Double((hex >> 8) & 0xFF) / 255,
      blue: Double(hex & 0xFF) / 255
    )
  }
}

/// A brand mark on its tile. Decorative: rows name the server themselves.
struct BrandTile: View {
  let brand: ServerBrand
  var size: CGFloat = 40
  var round = false
  var muted = false
  @Environment(\.colorScheme) private var colorScheme

  /// White and near-white brand fills vanish on a light card: sit them on the
  /// system fill there instead, with a firmer rim.
  private var isPale: Bool {
    let r = Double((brand.fill >> 16) & 0xFF), g = Double((brand.fill >> 8) & 0xFF), b = Double(brand.fill & 0xFF)
    return (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255 > 0.9
  }

  var body: some View {
    let shape = round ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
    ZStack {
      if isPale, colorScheme == .light {
        shape.fill(Color(.systemGray5))
      } else {
        shape.fill(Color(serverBrandHex: brand.fill).gradient)
      }
      if let asset = brand.asset {
        Image(asset)
          .renderingMode(.template)
          .resizable()
          .scaledToFit()
          .frame(width: size * 0.5, height: size * 0.5)
          .foregroundStyle(Color(serverBrandHex: brand.glyph))
      } else {
        Text(brand.monogram)
          .font(.system(size: size * 0.38, weight: .semibold, design: .rounded))
          .foregroundStyle(Color(serverBrandHex: brand.glyph))
      }
    }
    .frame(width: size, height: size)
    .overlay(shape.stroke(.primary.opacity(isPale && colorScheme == .light ? 0.16 : 0.1), lineWidth: 0.5))
    .saturation(muted ? 0 : 1)
    .opacity(muted ? 0.5 : 1)
    .accessibilityHidden(true)
  }
}

extension OpenCodeMCPServer.Status {
  var title: String {
    switch self {
    case .connected: "Connected"
    case .pending: "Connecting…"
    case .disabled: "Off"
    case .failed: "Couldn’t connect"
    case .needsAuth: "Needs sign-in"
    case let .unknown(raw): raw.capitalized
    }
  }

  var tint: Color {
    switch self {
    case .connected: .green
    case .pending: .blue
    case .needsAuth: .orange
    case .failed: .red
    case .disabled, .unknown: .secondary
    }
  }
}

extension OpenCodeMCPServer {
  var errorText: String? {
    switch status {
    case let .failed(error), let .needsAuth(error): error.isEmpty ? nil : error
    default: nil
    }
  }

  /// The error's first line without its transport preamble, for a banner.
  var shortError: String? {
    errorText?.split(separator: "\n").first.map { String($0).replacingOccurrences(of: "Connection closed: ", with: "") }
  }
}

/// A brand tile inside a ring that carries the server's status: green when
/// connected, dashed orange when it needs sign-in, red when it failed, a
/// travelling arc while connecting, and a faint rim when off.
struct StatusRingTile: View {
  let brand: ServerBrand
  let status: OpenCodeMCPServer.Status
  var size: CGFloat = 34
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var isOff: Bool { if case .disabled = status { true } else { false } }

  var body: some View {
    let outer = size + 8
    let ring = RoundedRectangle(cornerRadius: size * 0.28 + 4, style: .continuous)
    BrandTile(brand: brand, size: size, muted: isOff)
      .frame(width: outer, height: outer)
      .overlay {
        switch status {
        case .connected: ring.strokeBorder(.green, lineWidth: 2)
        case .needsAuth: ring.strokeBorder(.orange, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
        case .failed: ring.strokeBorder(.red, lineWidth: 2)
        case .disabled, .unknown: ring.strokeBorder(.quaternary, lineWidth: 2)
        case .pending:
          if reduceMotion {
            ring.strokeBorder(.blue, style: StrokeStyle(lineWidth: 2, dash: [3, 3]))
          } else {
            // A small spinner: one turn every half of the shared sweep.
            AmbientTimelineView { sample in
              let turn = (sample.sweep * 2).truncatingRemainder(dividingBy: 1)
              ring.strokeBorder(
                AngularGradient(
                  stops: [.init(color: .blue.opacity(0), location: 0), .init(color: .blue.opacity(0), location: 0.6), .init(color: .blue, location: 1)],
                  center: .center,
                  angle: .degrees(turn * 360)
                ),
                lineWidth: 2
              )
            }
          }
        }
      }
      .animation(Motion.swap.animation(reduceMotion: reduceMotion), value: status)
  }
}
