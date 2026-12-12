import Darwin
import Dependencies
import Foundation
import Network
import Synchronization

/// Passive device network snapshot read from `NWPathMonitor` and `getifaddrs()`.
/// Sends zero packets. Never log raw IPs into `AppLog`.
nonisolated struct DeviceNetworkStatus: Equatable, Codable, Sendable {
  var isOffline: Bool
  var isWiFi: Bool
  var isCellular: Bool
  var isConstrained: Bool
  var hasTunnel: Bool
  var wifiIPv4: String?
  var wifiNetmask: String?
  var tailnetIPv4: String?

  var summary: String {
    if isOffline { return "Offline" }
    var parts: [String] = []
    if isWiFi {
      parts.append(wifiIPv4.map { "Wi-Fi (\($0))" } ?? "Wi-Fi")
    } else if isCellular {
      parts.append("Cellular")
    } else {
      parts.append("Connected")
    }
    if let tailnetIPv4 {
      parts.append("Tailscale (\(tailnetIPv4))")
    } else if hasTunnel {
      parts.append("VPN active")
    }
    if isConstrained { parts.append("Low Data Mode") }
    return parts.joined(separator: " · ")
  }

  func isOnSameWiFiSubnet(_ ipString: String) -> Bool? {
    guard let wifiIPv4, let wifiNetmask,
          let localIP = Self.ipv4(wifiIPv4),
          let mask = Self.ipv4(wifiNetmask),
          let targetIP = Self.ipv4(ipString)
    else { return nil }
    return (localIP & mask) == (targetIP & mask)
  }

  private static func ipv4(_ str: String) -> UInt32? {
    var addr = in_addr()
    return inet_pton(AF_INET, str, &addr) == 1 ? UInt32(bigEndian: addr.s_addr) : nil
  }
}

nonisolated struct CandidateProbe: Equatable, Codable, Sendable {
  enum TCPState: String, Equatable, Codable, Sendable {
    case notTested, connected, refused, localNetworkDenied, unreachable, timedOut, dnsFailed, failed
  }

  enum HTTPState: String, Equatable, Codable, Sendable {
    case ok, authRequired, notFound, redirected, tlsError, atsBlocked, httpError, networkError
  }

  var endpoint: String
  var host: String
  var port: Int
  var route: String
  var isIPAddress: Bool
  var isTailnetName: Bool
  var dnsAddresses: [String]
  var hasTailnetDNSMismatch: Bool
  var tcp: TCPState
  var tcpLatencyMs: Int?
  var http: HTTPState?
  var httpStatus: Int?
  var serverVersion: String?
  var redirectHost: String?
  var urlErrorCode: Int?
}

nonisolated struct ConnectionDiagnosis: Equatable, Codable, Sendable {
  enum CheckStatus: String, Equatable, Codable, Sendable {
    case pass, warn, fail

    var spokenLabel: String {
      switch self {
      case .pass: "Passed"
      case .warn: "Warning"
      case .fail: "Failed"
      }
    }
  }

  struct Check: Equatable, Codable, Sendable, Identifiable {
    var id: String { title }
    var title: String
    var detail: String
    var status: CheckStatus
  }

  enum Action: Equatable, Codable, Sendable {
    case runActiveTest
    case openIOSSettings
    case scanNewQR
    case retry
    case editServer
  }

  enum Cause: String, Equatable, Codable, Sendable {
    case deviceOffline
    case localNetworkDenied
    case cellularVsLAN
    case differentWiFiSubnet
    case loopbackAddress
    case tailscaleInactive
    case tailscaleDNSMismatch
    case dnsFailed
    case portNotListening
    case firewallOrAsleep
    case pairingCodeExpired
    case serverOutdated
    case serverError
    case authRejected
    case proxyOrCaptivePortal
    case tlsUntrusted
    case atsBlocked
    case serverReachableNow
    case unreachableNeedsTest
    case unknown
  }

  var cause: Cause
  var headline: String
  var explanation: String
  var steps: [String]
  var suggestedCommand: String?
  var primaryAction: Action
  var checks: [Check]
  var isActiveTestResult: Bool
  var device: DeviceNetworkStatus

  var reportText: String {
    var lines = [
      "Diagnosis: \(headline) (\(cause.rawValue))",
      explanation,
      "Device network: \(device.summary)",
    ]
    for check in checks {
      let tag = check.status == .pass ? "OK" : (check.status == .warn ? "WARN" : "FAIL")
      lines.append("  [\(tag)] \(check.title): \(check.detail)")
    }
    return lines.joined(separator: "\n")
  }
}

nonisolated struct ConnectionDoctorInput: Equatable, Sendable {
  var phase: String
  var candidateURLs: [String]
  var errorMessage: String
  var priorDetails: [ConnectionFailureDetail]
  /// Optional server for attaching saved credentials/headers via `OpenCodeServer.authorize`
  /// during an opt-in active HTTP probe. Never serialized into diagnosis output or logs.
  var server: OpenCodeServer? = nil
  /// "iPhone" or "iPad" (supplied by `ThisDevice.name` on the main actor).
  var deviceName: String = "iPhone"
}

nonisolated struct ConnectionDoctorClient: Sendable {
  /// Instant, zero-packet classification using local interfaces and already-captured error details.
  var instantDiagnose: @Sendable (ConnectionDoctorInput) -> ConnectionDiagnosis
  /// Opt-in active probes (DNS + raw NWConnection TCP + non-destructive GET /api/info).
  var runActiveTest: @Sendable (ConnectionDoctorInput) async -> ConnectionDiagnosis
}

nonisolated extension ConnectionDoctorClient: DependencyKey {
  static let liveValue = Self(
    instantDiagnose: { ConnectionDoctorEngine.instantDiagnose($0) },
    runActiveTest: { await ConnectionDoctorEngine.runActiveTest($0) }
  )

  static let testValue = Self(
    instantDiagnose: { input in
      ConnectionDoctorEngine.classify(
        input: input,
        device: DeviceNetworkStatus(
          isOffline: false, isWiFi: true, isCellular: false, isConstrained: false,
          hasTunnel: false, wifiIPv4: "192.168.1.50", wifiNetmask: "255.255.255.0", tailnetIPv4: nil
        ),
        probes: ConnectionDoctorEngine.passiveProbes(from: input),
        isActiveTest: false
      )
    },
    runActiveTest: { input in
      ConnectionDoctorEngine.classify(
        input: input,
        device: DeviceNetworkStatus(
          isOffline: false, isWiFi: true, isCellular: false, isConstrained: false,
          hasTunnel: false, wifiIPv4: "192.168.1.50", wifiNetmask: "255.255.255.0", tailnetIPv4: nil
        ),
        probes: ConnectionDoctorEngine.passiveProbes(from: input),
        isActiveTest: true
      )
    }
  )
}

nonisolated extension DependencyValues {
  var connectionDoctor: ConnectionDoctorClient {
    get { self[ConnectionDoctorClient.self] }
    set { self[ConnectionDoctorClient.self] = newValue }
  }
}

nonisolated enum ConnectionDoctorEngine {

  // MARK: - Passive (0 packets)

  static func instantDiagnose(_ input: ConnectionDoctorInput) -> ConnectionDiagnosis {
    classify(input: input, device: deviceStatus(), probes: passiveProbes(from: input), isActiveTest: false)
  }

  static func passiveProbes(from input: ConnectionDoctorInput) -> [CandidateProbe] {
    let byEndpoint = Dictionary(
      input.priorDetails.map { detail in
        let key = parseEndpoint(detail.endpoint)?.endpoint.lowercased() ?? detail.endpoint.lowercased()
        return (key, detail)
      },
      uniquingKeysWith: { first, _ in first }
    )
    return uniqueEndpoints(from: input).compactMap { raw in
      guard let parsed = parseEndpoint(raw) else { return nil }
      let prior = byEndpoint[parsed.endpoint.lowercased()]
      let isIP = HostAddress(host: parsed.host)?.isIP == true
      let isTailnet = parsed.host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")).hasSuffix(".ts.net")
      let addrs = prior?.addresses ?? (isIP ? [parsed.host] : [])
      let mismatch = prior?.hasTailnetDNSMismatch ?? false

      var httpState: CandidateProbe.HTTPState?
      if let status = prior?.statusCode {
        switch status {
        case 200..<300: httpState = .ok
        case 300..<400: httpState = .redirected
        case 401, 403: httpState = .authRequired
        case 404: httpState = .notFound
        default: httpState = .httpError
        }
      } else if let code = prior?.urlErrorCode {
        switch URLError.Code(rawValue: code) {
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
          httpState = .tlsError
        case .appTransportSecurityRequiresSecureConnection:
          httpState = .atsBlocked
        default:
          break
        }
      }

      var tcp: CandidateProbe.TCPState = .notTested
      if let code = prior?.urlErrorCode {
        switch URLError.Code(rawValue: code) {
        case .cannotFindHost, .dnsLookupFailed: tcp = .dnsFailed
        case .timedOut: tcp = .timedOut
        default: break
        }
      }

      return CandidateProbe(
        endpoint: parsed.endpoint,
        host: parsed.host,
        port: parsed.port,
        route: ConnectionRoute(url: parsed.endpoint).rawValue,
        isIPAddress: isIP,
        isTailnetName: isTailnet,
        dnsAddresses: addrs,
        hasTailnetDNSMismatch: mismatch,
        tcp: tcp,
        tcpLatencyMs: nil,
        http: httpState,
        httpStatus: prior?.statusCode,
        serverVersion: nil,
        redirectHost: nil,
        urlErrorCode: prior?.urlErrorCode
      )
    }
  }

  // MARK: - Opt-in Active Probes (DNS + Raw TCP + GET /api/info)

  static func runActiveTest(_ input: ConnectionDoctorInput) async -> ConnectionDiagnosis {
    let device = deviceStatus()
    let targets = Array(uniqueEndpoints(from: input).prefix(4))
    let server = input.server
    let probes: [CandidateProbe] = await withTaskGroup(of: (Int, CandidateProbe?).self) { group in
      for (index, raw) in targets.enumerated() {
        group.addTask { await (index, activeProbe(raw, server: server)) }
      }
      var results: [(Int, CandidateProbe)] = []
      for await (idx, probe) in group {
        if let probe { results.append((idx, probe)) }
      }
      return results.sorted { $0.0 < $1.0 }.map(\.1)
    }
    return classify(input: input, device: device, probes: probes, isActiveTest: true)
  }

  private static func activeProbe(_ raw: String, server: OpenCodeServer?) async -> CandidateProbe? {
    guard let parsed = parseEndpoint(raw) else { return nil }
    let isIP = HostAddress(host: parsed.host)?.isIP == true
    let isTailnet = parsed.host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")).hasSuffix(".ts.net")

    let addresses = isIP ? [parsed.host] : await ConnectionFailureDetail.resolve(parsed.host)
    let mismatch = isTailnet && !addresses.isEmpty && !addresses.contains(where: ConnectionFailureDetail.isTailnetAddress)

    let (tcpState, tcpMs): (CandidateProbe.TCPState, Int?) =
      (!isIP && addresses.isEmpty) ? (.dnsFailed, nil) : await probeTCP(host: parsed.host, port: parsed.port)

    var httpState: CandidateProbe.HTTPState?
    var httpStatus: Int?
    var serverVersion: String?
    var redirectHost: String?
    var urlErrorCode: Int?

    if tcpState == .connected {
      let http = await probeHTTP(parsed.endpoint, server: server)
      httpState = http.state
      httpStatus = http.status
      serverVersion = http.version
      redirectHost = http.redirectHost
      urlErrorCode = http.urlErrorCode
    }

    return CandidateProbe(
      endpoint: parsed.endpoint,
      host: parsed.host,
      port: parsed.port,
      route: ConnectionRoute(url: parsed.endpoint).rawValue,
      isIPAddress: isIP,
      isTailnetName: isTailnet,
      dnsAddresses: addresses,
      hasTailnetDNSMismatch: mismatch,
      tcp: tcpState,
      tcpLatencyMs: tcpMs,
      http: httpState,
      httpStatus: httpStatus,
      serverVersion: serverVersion,
      redirectHost: redirectHost,
      urlErrorCode: urlErrorCode
    )
  }

  // MARK: - Device Network Inspection (getifaddrs + NWPathMonitor)

  static func deviceStatus() -> DeviceNetworkStatus {
    var wifiIPv4: String?
    var wifiNetmask: String?
    var tailnetIPv4: String?

    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    if getifaddrs(&ifaddr) == 0, let first = ifaddr {
      defer { freeifaddrs(first) }
      var ptr: UnsafeMutablePointer<ifaddrs>? = first
      while let current = ptr {
        let flags = Int32(current.pointee.ifa_flags)
        let isUp = (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0
        if isUp, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
          let name = String(cString: current.pointee.ifa_name)
          if let ip = numericHost(addr) {
            if name == "en0" {
              wifiIPv4 = ip
              wifiNetmask = current.pointee.ifa_netmask.flatMap { numericHost($0) }
            } else if name.hasPrefix("utun"), ConnectionFailureDetail.isTailnetAddress(ip) {
              tailnetIPv4 = ip
            }
          }
        }
        ptr = current.pointee.ifa_next
      }
    }

    let snap = NetworkPathMonitor.shared.current ?? NetworkPathMonitor.Snapshot(
      status: wifiIPv4 != nil ? .satisfied : .requiresConnection,
      interfaces: []
    )
    let firstType = snap.interfaces.first?.type
    let isCellular = firstType == "cellular"
    let isWiFi = firstType == "wifi" || (!snap.isOffline && !isCellular && wifiIPv4 != nil)
    let hasTunnel = tailnetIPv4 != nil || snap.interfaces.contains { $0.type == "other" }

    return DeviceNetworkStatus(
      isOffline: snap.isOffline,
      isWiFi: isWiFi,
      isCellular: isCellular,
      isConstrained: snap.isConstrained,
      hasTunnel: hasTunnel,
      wifiIPv4: wifiIPv4,
      wifiNetmask: wifiNetmask,
      tailnetIPv4: tailnetIPv4
    )
  }

  private static func numericHost(_ addr: UnsafePointer<sockaddr>) -> String? {
    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
    return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }

  // MARK: - Raw TCP Probe (NWConnection)

  private static func probeTCP(host: String, port: Int, timeoutMs: Int = 2500) async -> (CandidateProbe.TCPState, Int?) {
    let clean = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    guard !clean.isEmpty, port > 0, port <= 65535, let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
      return (.failed, nil)
    }
    let start = ContinuousClock.now

    return await withCheckedContinuation { continuation in
      let queue = DispatchQueue(label: "ai.opencode.doctor.tcp", qos: .userInitiated)
      let conn = NWConnection(host: NWEndpoint.Host(clean), port: nwPort, using: .tcp)
      let done = Mutex<Bool>(false)

      @Sendable func finish(_ state: CandidateProbe.TCPState) {
        guard done.withLock({ if $0 { return false }; $0 = true; return true }) else { return }
        conn.stateUpdateHandler = nil
        conn.cancel()
        let ms = max(1, Int(((ContinuousClock.now - start) / .milliseconds(1)).rounded()))
        continuation.resume(returning: (state, ms))
      }

      conn.stateUpdateHandler = { state in
        switch state {
        case .ready:
          finish(.connected)
        case let .waiting(error), let .failed(error):
          if conn.currentPath?.unsatisfiedReason == .localNetworkDenied {
            finish(.localNetworkDenied)
            return
          }
          switch error {
          case let .posix(code) where code == .ECONNREFUSED:
            finish(.refused)
          case let .posix(code) where code == .EPERM:
            finish(.localNetworkDenied)
          case let .posix(code) where code == .EHOSTUNREACH || code == .ENETUNREACH:
            finish(.unreachable)
          case let .posix(code) where code == .ETIMEDOUT:
            finish(.timedOut)
          case .dns:
            finish(.dnsFailed)
          default:
            if case .failed = state { finish(.failed) }
          }
        default:
          break
        }
      }

      conn.start(queue: queue)
      queue.asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) {
        finish(conn.currentPath?.unsatisfiedReason == .localNetworkDenied ? .localNetworkDenied : .timedOut)
      }
    }
  }

  // MARK: - Non-Destructive HTTP Probe (GET /api/info, no redirects)

  private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) { completionHandler(nil) }
  }

  static func httpProbeRequest(for endpoint: String, server: OpenCodeServer? = nil) -> URLRequest? {
    guard var comps = URLComponents(string: endpoint) else { return nil }
    comps.path = "/api/info"
    guard let url = comps.url else { return nil }
    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3.5)
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    if let server {
      server.authorize(&req)
    }
    return req
  }

  static func probeHTTP(
    _ endpoint: String,
    server: OpenCodeServer? = nil,
    send: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil
  ) async -> (state: CandidateProbe.HTTPState, status: Int?, version: String?, redirectHost: String?, urlErrorCode: Int?) {
    guard let req = httpProbeRequest(for: endpoint, server: server) else { return (.networkError, nil, nil, nil, nil) }

    do {
      let (data, response): (Data, URLResponse) = try await NetworkRetry.$policy.withValue(.once) {
        if let send {
          return try await send(req)
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3.5
        config.timeoutIntervalForResource = 4.0
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await session.data(for: req)
      }
      guard let http = response as? HTTPURLResponse else { return (.networkError, nil, nil, nil, nil) }
      switch http.statusCode {
      case 200..<300:
        struct Info: Decodable { var version: String? }
        let ver = (try? JSONDecoder().decode(Info.self, from: data))?.version
        return (.ok, http.statusCode, ver, nil, nil)
      case 300..<400:
        let loc = http.value(forHTTPHeaderField: "Location")
        let host = loc.flatMap { URL(string: $0)?.host } ?? loc
        return (.redirected, http.statusCode, nil, host, nil)
      case 401, 403:
        return (.authRequired, http.statusCode, nil, nil, nil)
      case 404:
        return (.notFound, http.statusCode, nil, nil, nil)
      default:
        return (.httpError, http.statusCode, nil, nil, nil)
      }
    } catch {
      let ns = error as NSError
      let code = ns.domain == NSURLErrorDomain ? ns.code : nil
      if let code {
        switch URLError.Code(rawValue: code) {
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
          return (.tlsError, nil, nil, nil, code)
        case .appTransportSecurityRequiresSecureConnection:
          return (.atsBlocked, nil, nil, nil, code)
        default: break
        }
      }
      return (.networkError, nil, nil, nil, code)
    }
  }

  // MARK: - Root-Cause Classifier

  static func classify(
    input: ConnectionDoctorInput,
    device: DeviceNetworkStatus,
    probes: [CandidateProbe],
    isActiveTest: Bool
  ) -> ConnectionDiagnosis {
    let isPairing = input.phase.lowercased().contains("pair")
    let deviceName = input.deviceName
    let priorStatuses = Set(input.priorDetails.compactMap(\.statusCode))
    let primary = probes.first(where: { $0.tcp == .connected }) ?? probes.first
    let onlyLAN = !probes.isEmpty && probes.allSatisfy { $0.route == ConnectionRoute.localNetwork.rawValue }
    let hasTailscale = probes.contains { $0.route == ConnectionRoute.tailscale.rawValue || $0.isTailnetName }
    let hasSavedAuth = input.server.map { !$0.password.isEmpty || !$0.headers.isEmpty } ?? false

    func make(
      _ cause: ConnectionDiagnosis.Cause,
      _ headline: String,
      _ explanation: String,
      steps: [String],
      command: String? = nil,
      action: ConnectionDiagnosis.Action
    ) -> ConnectionDiagnosis {
      ConnectionDiagnosis(
        cause: cause, headline: headline, explanation: explanation,
        steps: steps, suggestedCommand: command, primaryAction: action,
        checks: buildChecks(
          cause: cause,
          device: device,
          deviceName: deviceName,
          probe: primary,
          isPairing: isPairing,
          priorStatuses: priorStatuses
        ),
        isActiveTestResult: isActiveTest, device: device
      )
    }

    if device.isOffline {
      return make(.deviceOffline, "This \(deviceName) is offline",
        "No Wi-Fi or cellular connection is active.",
        steps: ["Turn off Airplane Mode or join Wi-Fi, then try again."],
        action: .retry)
    }

    if isPairing && (priorStatuses.contains(401) || input.errorMessage.lowercased().contains("expired")) {
      let note = primary?.tcp == .connected
        ? "Your computer is reachable on \(primary?.endpoint ?? "the network") — only the one-time QR code expired or was already used."
        : "Pairing codes are single-use and expire quickly."
      return make(.pairingCodeExpired, "Pairing code expired", note,
        steps: ["Generate a fresh QR code in OpenCode Desktop or run `opencode pair --remote`.", "Scan the new code right away."],
        command: "opencode pair --remote", action: .scanNewQR)
    }

    if priorStatuses.contains(404) || probes.contains(where: { $0.http == .notFound }) {
      return make(.serverOutdated, "OpenCode on your computer needs an update",
        "A server answered on \(primary?.endpoint ?? "that port"), but it doesn’t support V2 pairing.",
        steps: ["Update OpenCode Desktop or CLI to the latest V2 release, then scan a new QR code."],
        command: "curl -fsSL https://opencode.ai/v2/install | bash", action: .scanNewQR)
    }

    if !probes.isEmpty && probes.allSatisfy({ $0.route == ConnectionRoute.loopback.rawValue }) {
      return make(.loopbackAddress, "Computer is only listening locally",
        "The address is loopback (127.0.0.1), which another device can’t reach.",
        steps: ["Run `opencode pair --remote` on your computer to create a reachable link."],
        command: "opencode pair --remote", action: .scanNewQR)
    }

    if let redir = probes.first(where: { $0.http == .redirected }) {
      return make(.proxyOrCaptivePortal, "A proxy or Wi-Fi login intercepted the request",
        "\(redir.endpoint) redirected to \(redir.redirectHost ?? "another page") instead of answering as OpenCode.",
        steps: ["Finish any hotel/public Wi-Fi sign-in in Safari, or add proxy auth headers in Edit Server."],
        action: .editServer)
    }

    if let tls = probes.first(where: { $0.http == .tlsError }) {
      return make(.tlsUntrusted, "HTTPS certificate isn’t trusted",
        "iOS rejected the TLS certificate for \(tls.host).",
        steps: ["Use a trusted HTTPS certificate (such as Tailscale HTTPS or Let’s Encrypt), or run `opencode pair --remote`."],
        command: "opencode pair --remote", action: .editServer)
    }

    if let ats = probes.first(where: { $0.http == .atsBlocked }) {
      return make(.atsBlocked, "iOS requires HTTPS for this address",
        "App Transport Security blocked plain HTTP on \(ats.host).",
        steps: ["Change the server address to `https://`, or use a LAN or Tailscale address."],
        action: .editServer)
    }

    if let serverErr = probes.first(where: { $0.http == .httpError && ($0.httpStatus ?? 0) >= 500 }) {
      let status = serverErr.httpStatus ?? 500
      return make(.serverError, "Server returned HTTP \(status)",
        "Your \(deviceName) reached \(serverErr.host), but the server answered HTTP \(status).",
        steps: ["Wait a moment and tap Retry, or check OpenCode’s logs on your computer."],
        action: .retry)
    }

    if !isPairing && (priorStatuses.contains(401) || priorStatuses.contains(403)
      || (hasSavedAuth && probes.contains(where: { $0.http == .authRequired }))) {
      return make(.authRejected, "Server rejected the saved credentials",
        "Your \(deviceName) reached \(primary?.host ?? "the server"), so the network is fine — the password or header was refused.",
        steps: ["Update the password or headers in Edit Server, or scan a fresh pairing code."],
        action: .editServer)
    }

    if probes.contains(where: { $0.tcp == .localNetworkDenied }) && device.isWiFi {
      return make(.localNetworkDenied, "Local Network access is off",
        "iOS blocked OpenCode from reaching local Wi-Fi devices like \(primary?.host ?? "your computer").",
        steps: ["Open iOS Settings and enable Local Network for OpenCode, then try again."],
        action: .openIOSSettings)
    }

    if device.isCellular && onlyLAN {
      return make(.cellularVsLAN, "Connected to cellular, not Wi-Fi",
        "This server only has a local Wi-Fi address (\(primary?.host ?? "LAN")), which isn’t reachable over 5G or LTE.",
        steps: ["Join the same Wi-Fi network as your computer, or run `opencode pair --remote` to connect from anywhere."],
        command: "opencode pair --remote", action: .scanNewQR)
    }

    if device.isWiFi && onlyLAN, let lan = primary, device.isOnSameWiFiSubnet(lan.host) == false {
      return make(.differentWiFiSubnet, "Different Wi-Fi network than your computer",
        "This \(deviceName) is on \(device.wifiIPv4 ?? "another subnet"), while your computer is on \(lan.host) (such as Guest Wi-Fi).",
        steps: ["Switch both devices to the same Wi-Fi network, or run `opencode pair --remote`."],
        command: "opencode pair --remote", action: .scanNewQR)
    }

    if let mismatch = probes.first(where: { $0.hasTailnetDNSMismatch }) {
      return make(.tailscaleDNSMismatch, "Tailscale DNS is overridden",
        "\(mismatch.host) resolved outside Tailscale’s range (\(mismatch.dnsAddresses.joined(separator: ", "))).",
        steps: ["Enable Use Tailscale DNS Settings in the Tailscale app, and turn off iCloud Private Relay or custom DNS profiles."],
        action: .retry)
    }

    if hasTailscale && !device.hasTunnel && probes.allSatisfy({ $0.tcp != .connected }) {
      return make(.tailscaleInactive, "Tailscale isn’t connected",
        "The address (\(primary?.host ?? "tailnet")) is on Tailscale, but no VPN tunnel is active on this \(deviceName).",
        steps: ["Open the Tailscale app and turn it on, then try again."],
        action: .retry)
    }

    if !probes.isEmpty && probes.allSatisfy({ $0.tcp == .dnsFailed }) {
      return make(.dnsFailed, "Couldn’t resolve “\(primary?.host ?? "")”",
        "DNS returned no IP address for \(primary?.host ?? "this hostname").",
        steps: ["Check the hostname spelling and verify your VPN or local network is active."],
        action: .editServer)
    }

    if let refused = probes.first(where: { $0.tcp == .refused }) {
      return make(.portNotListening, "Nothing is listening on port \(refused.port)",
        "Your computer (\(refused.host)) answered on the network, but refused port \(refused.port).",
        steps: ["Make sure OpenCode is running on your computer, or run `opencode pair --remote`."],
        command: "opencode pair --remote", action: isPairing ? .scanNewQR : .retry)
    }

    if let ok = probes.first(where: { $0.http == .ok }) {
      let ms = ok.tcpLatencyMs.map { " (\($0) ms)" } ?? ""
      return make(.serverReachableNow, "Server is reachable now\(ms)",
        "\(ok.endpoint) answered cleanly\(ok.serverVersion.map { " (v\($0))" } ?? "").",
        steps: [isPairing ? "Scan a fresh QR code to finish pairing." : "Tap Retry to reconnect."],
        action: isPairing ? .scanNewQR : .retry)
    }

    // Passive-only path couldn't tell firewall vs. Local Network permission vs. port refused -> invite user to run active test!
    if !isActiveTest {
      return make(.unreachableNeedsTest, "Couldn’t reach \(primary?.host ?? "the server")",
        input.errorMessage,
        steps: ["Run a quick connection test to check DNS, Local Network permission, and port \(primary.map { String($0.port) } ?? "reachability")."],
        action: .runActiveTest)
    }

    if let blocked = probes.first(where: { $0.tcp == .timedOut || $0.tcp == .unreachable }) {
      let isLAN = blocked.route == ConnectionRoute.localNetwork.rawValue
      let isUnreachable = blocked.tcp == .unreachable
      let headline = if isLAN {
        isUnreachable ? "Computer isn’t reachable on Wi-Fi" : "Firewall or Wi-Fi is blocking port \(blocked.port)"
      } else {
        "Server timed out on port \(blocked.port)"
      }
      let explanation = if isLAN {
        "\(blocked.host):\(blocked.port) didn’t answer. On a Mac, this is usually sleep, macOS Firewall, or Wi-Fi client isolation."
      } else {
        "\(blocked.host):\(blocked.port) didn’t respond within 2.5 seconds."
      }
      return make(.firewallOrAsleep, headline, explanation,
        steps: isLAN
          ? ["Allow OpenCode in macOS System Settings → Network → Firewall.", "Make sure your computer is awake, or run `opencode pair --remote`."]
          : ["Make sure your computer is awake and running OpenCode, or run `opencode pair --remote`."],
        command: "opencode pair --remote", action: .retry)
    }

    return make(.unknown, "Couldn’t reach \(primary?.host ?? "the server")",
      input.errorMessage,
      steps: ["Make sure OpenCode is running on your computer, or run `opencode pair --remote`."],
      command: "opencode pair --remote", action: .retry)
  }

  private static func buildChecks(
    cause: ConnectionDiagnosis.Cause,
    device: DeviceNetworkStatus,
    deviceName: String,
    probe: CandidateProbe?,
    isPairing: Bool,
    priorStatuses: Set<Int>
  ) -> [ConnectionDiagnosis.Check] {
    var checks: [ConnectionDiagnosis.Check] = [
      .init(title: deviceName, detail: device.summary, status: device.isOffline ? .fail : .pass),
    ]
    guard let probe else { return checks }

    if probe.isIPAddress {
      checks.append(.init(title: "Address", detail: "\(probe.host) · \(probe.route)", status: .pass))
    } else if probe.hasTailnetDNSMismatch {
      checks.append(.init(title: "DNS", detail: "Resolved outside Tailscale (\(probe.dnsAddresses.joined(separator: ", ")))", status: .fail))
    } else if probe.tcp == .dnsFailed {
      checks.append(.init(title: "DNS", detail: "Couldn’t resolve \(probe.host)", status: .fail))
    } else if let ip = probe.dnsAddresses.first {
      checks.append(.init(title: "DNS", detail: ip, status: .pass))
    }

    switch probe.tcp {
    case .notTested:
      if cause == .cellularVsLAN {
        checks.append(.init(title: "Port \(probe.port)", detail: "Not reachable over cellular", status: .fail))
      } else if cause == .differentWiFiSubnet {
        checks.append(.init(title: "Port \(probe.port)", detail: "Different Wi-Fi subnet", status: .fail))
      } else if cause == .tailscaleInactive {
        checks.append(.init(title: "Port \(probe.port)", detail: "Tailscale tunnel inactive", status: .fail))
      }
    case .connected:
      checks.append(.init(title: "Port \(probe.port)", detail: probe.tcpLatencyMs.map { "Connected · \($0) ms" } ?? "Connected", status: .pass))
    case .localNetworkDenied:
      checks.append(.init(title: "Port \(probe.port)", detail: "Blocked by Local Network permission", status: .fail))
    case .refused:
      checks.append(.init(title: "Port \(probe.port)", detail: "Refused — nothing listening", status: .fail))
    case .timedOut:
      let detail = cause == .cellularVsLAN
        ? "Not reachable over cellular"
        : cause == .differentWiFiSubnet
          ? "Different Wi-Fi subnet"
          : "No response (firewall or asleep)"
      checks.append(.init(title: "Port \(probe.port)", detail: detail, status: .fail))
    case .dnsFailed:
      checks.append(.init(title: "Port \(probe.port)", detail: "Skipped (DNS failed)", status: .warn))
    case .unreachable, .failed:
      checks.append(.init(title: "Port \(probe.port)", detail: "Unreachable", status: .fail))
    }

    if let http = probe.http {
      switch http {
      case .ok:
        let expired = priorStatuses.contains(401)
        let detail = expired ? "Reachable · pairing code expired" : (probe.serverVersion.map { "OpenCode v\($0)" } ?? "OpenCode answered")
        checks.append(.init(title: "Server", detail: detail, status: expired ? .warn : .pass))
      case .authRequired:
        if isPairing {
          checks.append(.init(title: "Server", detail: "Pairing code expired or already used (HTTP \(probe.httpStatus ?? 401))", status: .warn))
        } else {
          checks.append(.init(title: "Server", detail: "Authentication required (HTTP \(probe.httpStatus ?? 401))", status: .fail))
        }
      case .notFound:
        checks.append(.init(title: "Server", detail: "HTTP 404 on /api/info (update needed)", status: .fail))
      case .redirected:
        checks.append(.init(title: "Server", detail: "Redirected to \(probe.redirectHost ?? "login page")", status: .fail))
      case .tlsError:
        checks.append(.init(title: "Server", detail: "Untrusted TLS certificate", status: .fail))
      case .atsBlocked:
        checks.append(.init(title: "Server", detail: "Plain HTTP blocked by iOS", status: .fail))
      case .httpError, .networkError:
        checks.append(.init(title: "Server", detail: probe.httpStatus.map { "HTTP \($0)" } ?? "No response", status: .fail))
      }
    }

    return checks
  }

  private static func uniqueEndpoints(from input: ConnectionDoctorInput) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for raw in input.candidateURLs + input.priorDetails.map(\.endpoint) {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
      out.append(trimmed)
    }
    return out
  }

  private static func parseEndpoint(_ raw: String) -> (endpoint: String, host: String, port: Int)? {
    let normalized = raw.contains("://") ? raw : "http://\(raw)"
    guard let url = URL(string: normalized),
          let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
          let host = url.host, !host.isEmpty else { return nil }
    let port = url.port ?? (scheme == "https" ? 443 : 80)
    let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    return ("\(scheme)://\(formattedHost):\(port)", host, port)
  }
}
