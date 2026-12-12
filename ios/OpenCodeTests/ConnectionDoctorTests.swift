import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

struct ConnectionDoctorTests {
  private func wifiDevice(ip: String = "192.168.1.14", mask: String = "255.255.255.0", tailnet: String? = nil) -> DeviceNetworkStatus {
    DeviceNetworkStatus(
      isOffline: false, isWiFi: true, isCellular: false, isConstrained: false,
      hasTunnel: tailnet != nil, wifiIPv4: ip, wifiNetmask: mask, tailnetIPv4: tailnet
    )
  }

  private func cellularDevice(tailnet: String? = nil) -> DeviceNetworkStatus {
    DeviceNetworkStatus(
      isOffline: false, isWiFi: false, isCellular: true, isConstrained: false,
      hasTunnel: tailnet != nil, wifiIPv4: nil, wifiNetmask: nil, tailnetIPv4: tailnet
    )
  }

  private func offlineDevice() -> DeviceNetworkStatus {
    DeviceNetworkStatus(
      isOffline: true, isWiFi: false, isCellular: false, isConstrained: false,
      hasTunnel: false, wifiIPv4: nil, wifiNetmask: nil, tailnetIPv4: nil
    )
  }

  private func probe(
    endpoint: String,
    host: String,
    port: Int = 4096,
    route: ConnectionRoute = .localNetwork,
    dnsAddresses: [String]? = nil,
    isTailnetName: Bool = false,
    tailnetMismatch: Bool = false,
    tcp: CandidateProbe.TCPState = .notTested,
    http: CandidateProbe.HTTPState? = nil,
    httpStatus: Int? = nil,
    serverVersion: String? = nil,
    redirectHost: String? = nil
  ) -> CandidateProbe {
    let isIP = HostAddress(host: host)?.isIP == true
    return CandidateProbe(
      endpoint: endpoint, host: host, port: port, route: route.rawValue,
      isIPAddress: isIP, isTailnetName: isTailnetName,
      dnsAddresses: dnsAddresses ?? (isIP ? [host] : []),
      hasTailnetDNSMismatch: tailnetMismatch,
      tcp: tcp, tcpLatencyMs: tcp == .connected ? 11 : nil,
      http: http, httpStatus: httpStatus,
      serverVersion: serverVersion, redirectHost: redirectHost, urlErrorCode: nil
    )
  }

  @Test func passiveClassifiesOfflineCellularSubnetLoopbackAndTailscaleWithoutPackets() {
    let offline = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: ["http://192.168.1.42:4096"], errorMessage: "Offline", priorDetails: []),
      device: offlineDevice(),
      probes: [probe(endpoint: "http://192.168.1.42:4096", host: "192.168.1.42")],
      isActiveTest: false
    )
    #expect(offline.cause == .deviceOffline)

    let cellular = ConnectionDoctorEngine.classify(
      input: .init(phase: "Pair", candidateURLs: ["http://192.168.1.42:4096"], errorMessage: "Timed out", priorDetails: []),
      device: cellularDevice(),
      probes: [probe(endpoint: "http://192.168.1.42:4096", host: "192.168.1.42")],
      isActiveTest: false
    )
    #expect(cellular.cause == .cellularVsLAN)
    #expect(cellular.suggestedCommand == "opencode pair --remote")
    #expect(cellular.checks.last?.detail == "Not reachable over cellular")

    let subnet = ConnectionDoctorEngine.classify(
      input: .init(phase: "Pair", candidateURLs: ["http://192.168.1.42:4096"], errorMessage: "Timed out", priorDetails: []),
      device: wifiDevice(ip: "10.0.2.15", mask: "255.255.255.0"),
      probes: [probe(endpoint: "http://192.168.1.42:4096", host: "192.168.1.42")],
      isActiveTest: false
    )
    #expect(subnet.cause == .differentWiFiSubnet)

    let loopback = ConnectionDoctorEngine.classify(
      input: .init(phase: "Pair", candidateURLs: ["http://127.0.0.1:4096"], errorMessage: "Refused", priorDetails: []),
      device: wifiDevice(),
      probes: [probe(endpoint: "http://127.0.0.1:4096", host: "127.0.0.1", route: .loopback)],
      isActiveTest: false
    )
    #expect(loopback.cause == .loopbackAddress)

    let tsOff = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: ["https://mac.tail1234.ts.net"], errorMessage: "Timed out", priorDetails: []),
      device: cellularDevice(tailnet: nil),
      probes: [probe(endpoint: "https://mac.tail1234.ts.net:443", host: "mac.tail1234.ts.net", port: 443, route: .tailscale, dnsAddresses: ["100.64.0.9"], isTailnetName: true)],
      isActiveTest: false
    )
    #expect(tsOff.cause == .tailscaleInactive)

    let tsMismatch = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: ["https://mac.tail1234.ts.net"], errorMessage: "Timed out", priorDetails: []),
      device: wifiDevice(tailnet: "100.64.0.2"),
      probes: [probe(endpoint: "https://mac.tail1234.ts.net:443", host: "mac.tail1234.ts.net", port: 443, route: .tailscale, dnsAddresses: ["198.51.100.10"], isTailnetName: true, tailnetMismatch: true)],
      isActiveTest: false
    )
    #expect(tsMismatch.cause == .tailscaleDNSMismatch)
  }

  @Test func passiveInvitesOptInActiveTestWhenSameSubnetTimedOut() {
    let diag = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: ["http://192.168.1.42:4096"], errorMessage: "Timed out", priorDetails: []),
      device: wifiDevice(ip: "192.168.1.14", mask: "255.255.255.0"),
      probes: [probe(endpoint: "http://192.168.1.42:4096", host: "192.168.1.42", tcp: .timedOut)],
      isActiveTest: false
    )
    #expect(diag.cause == .unreachableNeedsTest)
    #expect(diag.primaryAction == .runActiveTest)
    #expect(!diag.isActiveTestResult)
  }

  @Test func activeProbesClassifyLocalNetworkRefusedFirewallRedirectTLSATSAndRecovery() {
    let localNet = ConnectionDoctorEngine.classify(
      input: .init(phase: "Pair", candidateURLs: ["http://192.168.1.42:4096"], errorMessage: "Failed", priorDetails: []),
      device: wifiDevice(),
      probes: [probe(endpoint: "http://192.168.1.42:4096", host: "192.168.1.42", tcp: .localNetworkDenied)],
      isActiveTest: true
    )
    #expect(localNet.cause == .localNetworkDenied)
    #expect(localNet.primaryAction == .openIOSSettings)

    let refused = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: ["http://192.168.1.42:4096"], errorMessage: "Refused", priorDetails: []),
      device: wifiDevice(),
      probes: [probe(endpoint: "http://192.168.1.42:4096", host: "192.168.1.42", tcp: .refused)],
      isActiveTest: true
    )
    #expect(refused.cause == .portNotListening)

    let firewall = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: ["http://192.168.1.42:4096"], errorMessage: "Timed out", priorDetails: []),
      device: wifiDevice(),
      probes: [probe(endpoint: "http://192.168.1.42:4096", host: "192.168.1.42", tcp: .timedOut)],
      isActiveTest: true
    )
    #expect(firewall.cause == .firewallOrAsleep)

    let redir = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: ["https://oc.example.com"], errorMessage: "Redirected", priorDetails: []),
      device: wifiDevice(),
      probes: [probe(endpoint: "https://oc.example.com:443", host: "oc.example.com", port: 443, route: .internet, dnsAddresses: ["1.2.3.4"], tcp: .connected, http: .redirected, httpStatus: 302, redirectHost: "example.cloudflareaccess.com")],
      isActiveTest: true
    )
    #expect(redir.cause == .proxyOrCaptivePortal)
    #expect(redir.explanation.contains("example.cloudflareaccess.com"))

    let tls = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: ["https://selfsigned.example.com"], errorMessage: "TLS", priorDetails: []),
      device: wifiDevice(),
      probes: [probe(endpoint: "https://selfsigned.example.com:443", host: "selfsigned.example.com", port: 443, route: .internet, dnsAddresses: ["1.2.3.4"], tcp: .connected, http: .tlsError)],
      isActiveTest: true
    )
    #expect(tls.cause == .tlsUntrusted)

    let ats = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: ["http://public.example.com"], errorMessage: "ATS", priorDetails: []),
      device: wifiDevice(),
      probes: [probe(endpoint: "http://public.example.com:80", host: "public.example.com", port: 80, route: .internet, dnsAddresses: ["1.2.3.4"], tcp: .connected, http: .atsBlocked)],
      isActiveTest: true
    )
    #expect(ats.cause == .atsBlocked)

    let recovered = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: ["http://192.168.1.42:4096"], errorMessage: "Timed out", priorDetails: []),
      device: wifiDevice(),
      probes: [probe(endpoint: "http://192.168.1.42:4096", host: "192.168.1.42", tcp: .connected, http: .ok, httpStatus: 200, serverVersion: "2.4.1")],
      isActiveTest: true
    )
    #expect(recovered.cause == .serverReachableNow)
  }

  @Test func classifiesExpiredPairingCodeOutdatedServerAuthAndDNS() {
    let prior401 = ConnectionFailureDetail(url: URL(string: "http://192.168.1.42:4096")!, error: OpenCodeClientError(message: "expired", statusCode: 401))
    let expired = ConnectionDoctorEngine.classify(
      input: .init(phase: "Pair", candidateURLs: ["http://192.168.1.42:4096"], errorMessage: "expired", priorDetails: [prior401]),
      device: wifiDevice(),
      probes: [probe(endpoint: "http://192.168.1.42:4096", host: "192.168.1.42", tcp: .connected, http: .ok, httpStatus: 200, serverVersion: "2.4.1")],
      isActiveTest: true
    )
    #expect(expired.cause == .pairingCodeExpired)
    #expect(expired.primaryAction == .scanNewQR)

    let outdated = ConnectionDoctorEngine.classify(
      input: .init(phase: "Pair", candidateURLs: ["http://192.168.1.42:4096"], errorMessage: "404", priorDetails: []),
      device: wifiDevice(),
      probes: [probe(endpoint: "http://192.168.1.42:4096", host: "192.168.1.42", tcp: .connected, http: .notFound, httpStatus: 404)],
      isActiveTest: true
    )
    #expect(outdated.cause == .serverOutdated)

    let authServer = OpenCodeServer(url: "https://box.example.com", username: "opencode", password: "secret")
    let auth = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: ["https://box.example.com"], errorMessage: "401", priorDetails: [], server: authServer),
      device: wifiDevice(),
      probes: [probe(endpoint: "https://box.example.com:443", host: "box.example.com", port: 443, route: .internet, dnsAddresses: ["1.2.3.4"], tcp: .connected, http: .authRequired, httpStatus: 401)],
      isActiveTest: true
    )
    #expect(auth.cause == .authRejected)

    let dns = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: ["http://studio.local:4096"], errorMessage: "Cannot find host", priorDetails: []),
      device: wifiDevice(),
      probes: [probe(endpoint: "http://studio.local:4096", host: "studio.local", dnsAddresses: [], tcp: .dnsFailed)],
      isActiveTest: true
    )
    #expect(dns.cause == .dnsFailed)
  }

  @Test func appFeatureLoadsInstantPassiveThenRunsOptInActiveTest() async {
    let server = OpenCodeServer(url: "http://192.168.1.42:4096", username: "opencode", password: "")
    let passive = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: [server.url], errorMessage: "Timed out", priorDetails: []),
      device: wifiDevice(),
      probes: [probe(endpoint: server.url, host: "192.168.1.42", tcp: .timedOut)],
      isActiveTest: false
    )
    let active = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: [server.url], errorMessage: "Timed out", priorDetails: []),
      device: wifiDevice(),
      probes: [probe(endpoint: server.url, host: "192.168.1.42", tcp: .localNetworkDenied)],
      isActiveTest: true
    )
    var state = AppFeature.State()
    state.connectionGeneration = 4
    state.connection = .failed(message: "Timed out", context: .init(server: server, phase: .connect, attempt: 4))

    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.connectionDoctor.instantDiagnose = { _ in passive }
      $0.connectionDoctor.runActiveTest = { _ in active }
      $0.haptics = .testValue
    }
    await store.send(.loadInstantDiagnosis) {
      $0.diagnosis = passive
    }
    #expect(store.state.diagnosis?.primaryAction == .runActiveTest)

    await store.send(.diagnosisFixTapped(.runActiveTest)) {
      $0.isDiagnosingConnection = true
    }
    await store.receive(.connectionDiagnosisLoaded(attemptID: 4, active)) {
      $0.isDiagnosingConnection = false
      $0.diagnosis = active
    }
    let report = store.state.errorReport(appVersion: "1.0", build: "1", generatedAt: Date(timeIntervalSince1970: 0))!
    #expect(report.contains("Diagnosis: Local Network access is off (localNetworkDenied)"))
    await store.finish()
  }

  @Test func duplicateNormalizedEndpointsNeverCrash() {
    let d1 = ConnectionFailureDetail(url: URL(string: "http://box.local")!, error: URLError(.timedOut))
    let d2 = ConnectionFailureDetail(url: URL(string: "http://box.local:80")!, error: URLError(.cannotConnectToHost))
    let d3 = ConnectionFailureDetail(url: URL(string: "HTTP://BOX.LOCAL:80")!, error: URLError(.timedOut))
    let input = ConnectionDoctorInput(
      phase: "Connect",
      candidateURLs: ["http://box.local", "http://box.local:80", "HTTP://BOX.LOCAL:80"],
      errorMessage: "Timed out",
      priorDetails: [d1, d2, d3]
    )
    let probes = ConnectionDoctorEngine.passiveProbes(from: input)
    #expect(!probes.isEmpty)
    let diag = ConnectionDoctorEngine.instantDiagnose(input)
    #expect(!diag.headline.isEmpty)
  }

  @Test func httpProbeUsesServerAuthorizeAnd503NeverMisclassifiesAsAuthRejected() async {
    let server = OpenCodeServer(
      url: "https://box.example.com",
      username: "opencode",
      password: "secret-password",
      headers: [.init(name: "CF-Access-Client-Id", value: "id-123")]
    )
    let req = ConnectionDoctorEngine.httpProbeRequest(for: "https://box.example.com:443", server: server)
    #expect(req?.value(forHTTPHeaderField: "Authorization") == server.basicAuthorization)
    #expect(req?.value(forHTTPHeaderField: "CF-Access-Client-Id") == "id-123")

    let http503 = await ConnectionDoctorEngine.probeHTTP("https://box.example.com:443", server: server) { sent in
      #expect(sent.value(forHTTPHeaderField: "Authorization") == server.basicAuthorization)
      let resp = HTTPURLResponse(url: sent.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
      return (Data(), resp)
    }
    #expect(http503.state == .httpError)
    #expect(http503.status == 503)

    let diag503 = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: [server.url], errorMessage: "HTTP 503", priorDetails: [], server: server),
      device: wifiDevice(),
      probes: [probe(endpoint: "https://box.example.com:443", host: "box.example.com", port: 443, route: .internet, dnsAddresses: ["1.2.3.4"], tcp: .connected, http: .httpError, httpStatus: 503)],
      isActiveTest: true
    )
    #expect(diag503.cause == .serverError)
    #expect(diag503.cause != .authRejected)
    #expect(diag503.headline == "Server returned HTTP 503")
  }

  @Test func lanHostUnreachableDoesNotMisclassifyAsLocalNetworkDenied() {
    let diag = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: ["http://192.168.1.42:4096"], errorMessage: "Host unreachable", priorDetails: []),
      device: wifiDevice(),
      probes: [probe(endpoint: "http://192.168.1.42:4096", host: "192.168.1.42", tcp: .unreachable)],
      isActiveTest: true
    )
    #expect(diag.cause == .firewallOrAsleep)
    #expect(diag.cause != .localNetworkDenied)
    #expect(diag.primaryAction == .retry)
  }

  @Test func preTest401DuringPairingMatchesExpiredHeadlineAndUsesIPadLabel() {
    let prior401 = ConnectionFailureDetail(
      url: URL(string: "http://192.168.1.42:4096")!,
      error: OpenCodeClientError(message: "expired", statusCode: 401)
    )
    let input = ConnectionDoctorInput(
      phase: "Pair",
      candidateURLs: ["http://192.168.1.42:4096"],
      errorMessage: "This pairing code expired",
      priorDetails: [prior401],
      deviceName: "iPad"
    )
    let diag = ConnectionDoctorEngine.classify(
      input: input,
      device: wifiDevice(),
      probes: ConnectionDoctorEngine.passiveProbes(from: input),
      isActiveTest: false
    )
    #expect(diag.cause == .pairingCodeExpired)
    #expect(diag.checks.first?.title == "iPad")
    #expect(diag.checks.first?.status.spokenLabel == "Passed")
    let serverRow = diag.checks.first(where: { $0.title == "Server" })
    #expect(serverRow?.detail.contains("Pairing code expired") == true)
    #expect(serverRow?.status == .warn)
  }

  @Test func connectClearsStaleDiagnosisAndCancelsInFlightActiveTest() async {
    let server = OpenCodeServer(url: "http://192.168.1.42:4096", username: "opencode", password: "")
    let oldDiag = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: [server.url], errorMessage: "404", priorDetails: []),
      device: wifiDevice(),
      probes: [probe(endpoint: server.url, host: "192.168.1.42", tcp: .connected, http: .notFound, httpStatus: 404)],
      isActiveTest: false
    )
    let freshDiag = ConnectionDoctorEngine.classify(
      input: .init(phase: "Connect", candidateURLs: [server.url], errorMessage: "Refused", priorDetails: []),
      device: wifiDevice(),
      probes: [probe(endpoint: server.url, host: "192.168.1.42", tcp: .refused)],
      isActiveTest: false
    )
    var state = AppFeature.State()
    state.connectionGeneration = 1
    state.connection = .failed(message: "404", context: .init(server: server, phase: .connect, attempt: 1))
    state.diagnosis = oldDiag
    state.isDiagnosingConnection = true

    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.connectionDoctor.instantDiagnose = { _ in freshDiag }
      $0.connectionDoctor.runActiveTest = { _ in
        try? await Task.sleep(for: .seconds(60))
        return oldDiag
      }
      $0.openCodeClient.health = { _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Refused")
      }
      $0.haptics = .testValue
    }

    // Start an in-flight active test, then retry connecting: must cancel active test & wipe old diagnosis.
    await store.send(.runActiveConnectionTestTapped)
    await store.send(.serverTapped(server)) {
      $0.load(server)
      $0.connection = .connecting
      $0.connectionGeneration = 2
      $0.connectionAttempt = .init(id: 2, server: server)
      $0.diagnosis = nil
      $0.isDiagnosingConnection = false
    }
    await store.receive(\.healthResponse) {
      $0.connectionAttempt = nil
      $0.connection = .failed(
        message: "Refused",
        context: .init(server: server, phase: .connect, attempt: 2, details: [])
      )
    }
    await store.send(.loadInstantDiagnosis) {
      $0.diagnosis = freshDiag
    }
    #expect(store.state.diagnosis?.cause == .portNotListening)
    await store.finish()
  }
}
