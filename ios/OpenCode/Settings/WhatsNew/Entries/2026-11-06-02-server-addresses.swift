nonisolated extension WhatsNewShipped {
  static let serverAddresses: WhatsNewEntry = .feature(
    id: "server-addresses", day: "2026-11-06", title: "Steadier Server Connections", symbol: "point.3.connected.trianglepath.dotted", tint: .green,
    summary: "OpenCode tries all of a server’s addresses at once and uses whichever answers first, so it reconnects when you leave home without you switching your VPN off and on.",
    details: [
      "An address that worked on your home network is no longer tried first everywhere else.",
      "A brief drop, unlocking your iPhone or pulling down Control Center no longer flashes a banner. Reconnecting appears after a few seconds, and Offline after about 12, or 4 when your iPhone has no network.",
    ],
    example: "With a session open on a server paired with Tailscale, turn off Wi-Fi and keep working"
  )
}
