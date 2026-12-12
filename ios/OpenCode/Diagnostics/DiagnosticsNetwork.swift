import Darwin
import Foundation
import Synchronization

nonisolated enum DiagnosticsFailurePhase: String, Codable, Sendable {
  case dns, tcp, tls, requestWrite, ttfb, bodyRead, httpStatus, decode, cancelled
}

nonisolated enum DiagnosticsInterfaceKind: String, Codable, Sendable {
  case wifi, cellular, wired, loopback, other
}

nonisolated enum DiagnosticsAddressFamily: String, Codable, Sendable { case ipv4, ipv6 }
nonisolated enum DiagnosticsPathScope: String, Codable, Sendable { case loopback, tailnet, lan, wan }

/// Reduces socket addresses to enums immediately. Never retains the input.
nonisolated struct DiagnosticsNetworkAddress: Equatable, Sendable {
  var family: DiagnosticsAddressFamily
  var scope: DiagnosticsPathScope

  init?(_ address: String?) {
    guard let address else { return nil }
    guard let part = address.split(separator: "%", maxSplits: 1).first else { return nil }
    let host = String(part)
    var v4 = in_addr()
    if inet_pton(AF_INET, host, &v4) == 1 {
      family = .ipv4
      scope = Self.scope(withUnsafeBytes(of: v4) { Array($0) })
      return
    }
    var v6 = in6_addr()
    guard inet_pton(AF_INET6, host, &v6) == 1 else { return nil }
    family = .ipv6
    let bytes = withUnsafeBytes(of: v6) { Array($0) }
    if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255 {
      scope = Self.scope(Array(bytes.suffix(4)))
    } else if bytes.dropLast().allSatisfy({ $0 == 0 }), bytes[15] == 1 {
      scope = .loopback
    } else if Array(bytes.prefix(6)) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] {
      scope = .tailnet
    } else if bytes[0] & 0xfe == 0xfc || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80) {
      scope = .lan
    } else {
      scope = .wan
    }
  }

  private static func scope(_ bytes: [UInt8]) -> DiagnosticsPathScope {
    if bytes[0] == 127 { return .loopback }
    if bytes[0] == 100 && bytes[1] & 0xc0 == 64 { return .tailnet }
    if bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1]))
      || (bytes[0] == 192 && bytes[1] == 168) || (bytes[0] == 169 && bytes[1] == 254) { return .lan }
    return .wan
  }
}

/// Timestamp evidence only; a missing phase stays unknown. TLS is nested in
/// connect, so an unfinished handshake takes precedence over unfinished TCP.
nonisolated struct DiagnosticsNetworkPhases: Sendable {
  var dnsStart: Date?, dnsEnd: Date?
  var connectStart: Date?, connectEnd: Date?
  var tlsStart: Date?, tlsEnd: Date?
  var requestStart: Date?, requestEnd: Date?
  var responseStart: Date?, responseEnd: Date?

  var unfinished: DiagnosticsFailurePhase? {
    if dnsStart != nil && dnsEnd == nil { return .dns }
    if tlsStart != nil && tlsEnd == nil { return .tls }
    if connectStart != nil && connectEnd == nil { return .tcp }
    if requestStart != nil && requestEnd == nil { return .requestWrite }
    if requestEnd != nil && responseStart == nil { return .ttfb }
    if responseStart != nil && responseEnd == nil { return .bodyRead }
    return nil
  }
}

/// Counts active transport calls, independent of recorder opt-in. No IDs or
/// request content is retained here; defer balances success and cancellation.
nonisolated enum DiagnosticsNetworkActivity {
  private static let count = Mutex(0)
  static func begin() -> Int { count.withLock { $0 += 1; return $0 } }
  static func end() { count.withLock { $0 = max(0, $0 - 1) } }
}

nonisolated extension Duration {
  var diagnosticsMilliseconds: Double {
    let value = components
    return max(0, Double(value.seconds) * 1_000 + Double(value.attoseconds) / 1e15)
  }
}

nonisolated enum DiagnosticsStreamName: String, Sendable {
  case connectStart = "sse_connect_start", connected = "sse_connected"
  case disconnected = "sse_disconnected", resumed = "sse_resumed", stalled = "sse_stalled"
}

/// Counts only observed UTF-8 line content; AsyncBytes.lines strips framing.
/// This is deliberately not a wire-byte estimate. No per-line recorder events.
nonisolated struct DiagnosticsStreamProgress: Sendable {
  var startedAt: TimeInterval
  var connectedAt: TimeInterval?
  var lastLineAt: TimeInterval?
  var lineBytes: Int64 = 0
  var lines = 0

  mutating func receiveLine(byteCount: Int, now: TimeInterval) -> Bool {
    let resumed = lastLineAt.map { now - $0 >= 30 } ?? false
    lineBytes += Int64(max(0, byteCount))
    lines += 1
    lastLineAt = now
    return resumed
  }
}
