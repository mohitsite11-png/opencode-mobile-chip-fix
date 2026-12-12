import Foundation
import XCTest
@testable import OpenCode

/// Opt-in, real HTTP measurement. No URLProtocol, client replacement, or
/// injected reducer state. Supply environment through the xctestrun file.
nonisolated final class FamilyDiscoveryBenchmarkTests: XCTestCase {
  func testFamilyDiscoveryOverHTTP() async throws {
    let environment = ProcessInfo.processInfo.environment
    let address = environment["FAMILY_BENCHMARK_URL"] ?? ""
    try XCTSkipUnless(!address.isEmpty, "Set FAMILY_BENCHMARK_URL to the loopback family fixture")
    let components = try XCTUnwrap(URLComponents(string: address))
    // The fixture is synthetic and unauthenticated, never a production API.
    XCTAssertEqual(components.scheme, "http")
    XCTAssertEqual(components.host, "127.0.0.1")
    guard components.scheme == "http", components.host == "127.0.0.1" else { return }
    let baseURL = try XCTUnwrap(components.url)
    let expectedChildren = try XCTUnwrap(Int(environment["FAMILY_BENCHMARK_CHILDREN"] ?? "30"))
    XCTAssertTrue((0...98).contains(expectedChildren), "Use 0...98 children to avoid the existing traversal cap")
    guard (0...98).contains(expectedChildren) else { return }
    let server = OpenCodeServer(url: address, username: "", password: "")
    try await TestNetworkBlock.withRealNetworkAllowed {
      let rootSession = try await OpenCodeClient.liveValue.getSession(server, "root")
      let expectedIDs = ["root"] + (0..<expectedChildren).map { String(format: "child-%02d", $0 + 1) }
      var durations: [Double] = []
      for trial in 1...5 {
        let reset = try JSONDecoder().decode(FixtureMetrics.self, from:
          try await http(baseURL, path: "fixture/reset", method: "POST"))
        XCTAssertEqual(reset.config.children, expectedChildren)
        let start = ContinuousClock.now
        let family = try await OpenCodeClient.liveValue.sessionFamily(server, rootSession)
        let elapsed = start.duration(to: .now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        durations.append(seconds)
        XCTAssertEqual(family.sessions.map(\.id), expectedIDs)
        XCTAssertTrue(family.activeSessionIDs.isEmpty)
        let metrics = try JSONDecoder().decode(FixtureMetrics.self, from:
          try await http(baseURL, path: "fixture/metrics"))
        XCTAssertEqual(metrics.requestedParentIDs.count, expectedChildren + 1)
        XCTAssertEqual(Set(metrics.requestedParentIDs), Set(expectedIDs))
        XCTAssertEqual(metrics.activeCalls, 1)
        XCTAssertEqual(metrics.requestCount, expectedChildren + 2)
        try emit([
          "kind": "trial", "trial": trial, "seconds": seconds,
          "members": family.sessions.count, "children": expectedChildren,
          "injectedDelayMs": metrics.config.delayMs,
          "requestCount": metrics.requestCount, "activeCalls": metrics.activeCalls,
          "requestedParentIDs": metrics.requestedParentIDs,
          "maxConcurrency": metrics.maxConcurrency,
          "maxChildConcurrency": metrics.maxChildConcurrency,
        ])
      }
      try emit([
        "kind": "summary", "trials": durations.count, "children": expectedChildren,
        "medianSeconds": durations.sorted()[durations.count / 2],
        "trialSeconds": durations,
      ])
    }
  }

  private func http(_ baseURL: URL, path: String, method: String = "GET") async throws -> Data {
    var request = URLRequest(url: baseURL.appendingPathComponent(path))
    request.httpMethod = method
    request.timeoutInterval = 15
    let (data, response) = try await URLSession.shared.data(for: request)
    let http = try XCTUnwrap(response as? HTTPURLResponse)
    XCTAssertEqual(http.statusCode, 200, "Fixture endpoint failed: \(method) \(path)")
    guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
    return data
  }

  private func emit(_ value: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    print("FAMILY_BENCHMARK \(String(decoding: data, as: UTF8.self))")
  }

  private struct FixtureMetrics: Decodable {
    var config: Config
    var requestedParentIDs: [String]
    var activeCalls: Int
    var requestCount: Int
    var maxConcurrency: Int
    var maxChildConcurrency: Int
    struct Config: Decodable {
      var children: Int
      var delayMs: Double
    }
  }
}
