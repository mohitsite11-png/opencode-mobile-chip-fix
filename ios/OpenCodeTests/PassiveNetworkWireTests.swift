import Foundation
import Testing
@testable import OpenCode

/// These catch missing identity on the transport paths that bypass perform.
struct PassiveNetworkWireTests {
  @Test(arguments: [true, false])
  func finalImageResponseOriginNeverEstablishesUnrelatedServerContact(serverRead: Bool) async throws {
    let final = try #require(URL(string: "http://redirect-\(UUID().uuidString.lowercased()).invalid/image.png"))
    let fixture = WireFixture(scheme: "http", responseURL: final) { _ in .json(status: 200, body: "not an image") }
    defer { fixture.close() }
    let original = try #require(URL(string: "http://\(fixture.host)/api/fs/read/image.png"))
    #expect(!ServerContact.shared.hasAnsweredHTTPOrigin(original))
    #expect(!ServerContact.shared.hasAnsweredHTTPOrigin(final))
    _ = await OpenCodeClient.liveValue.markdownImage(
      fixture.server, serverRead ? "/project" : nil, serverRead ? "image.png" : original.absoluteString, nil
    )
    #expect(fixture.requests.count == 1)
    #expect(ServerContact.shared.hasAnsweredHTTPOrigin(original) == serverRead)
    #expect(!ServerContact.shared.hasAnsweredHTTPOrigin(final), "A final response URL is never remembered as first-party contact")
  }

  @Test(arguments: ["https", "HTTPS"])
  func explicitImageURLsStayExternalEvenOnTheServerOrigin(scheme: String) async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: "not an image") }
    defer { fixture.close() }
    _ = await OpenCodeClient.liveValue.markdownImage(
      fixture.server, nil, "\(scheme)://\(fixture.host)/api/fs/read/private.png", nil
    )
    let headers = try #require(fixture.requests.first).headers
    #expect(headers["X-OpenCode-Op"] == nil && headers["X-OpenCode-Req"] == nil)
    #expect(headers["Authorization"] == nil)
  }

  @Test func serverMarkdownReadsCarryTaskIdentity() async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: "not an image") }
    defer { fixture.close() }
    _ = await OpenCodeClient.liveValue.markdownImage(fixture.server, "/test", "picture.png", nil)
    let headers = try #require(fixture.requests.first).headers
    #expect(UUID(uuidString: try #require(headers["X-OpenCode-Op"])) != nil)
    #expect(UUID(uuidString: try #require(headers["X-OpenCode-Req"])) != nil)
    #expect(headers["X-OpenCode-Attempt"] == "1")
  }

  @Test func streamConnectionsHaveIndependentIdentityNotInventedRetryNumbers() async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: "data: {\"type\":\"server.connected\"}\n\n") }
    defer { fixture.close() }
    for _ in 0..<2 {
      do {
        for try await _ in OpenCodeClient.liveValue.events(fixture.server) {}
      } catch { /* EOF is the stream's expected terminal error. */ }
    }
    let requests = fixture.requests
    try #require(requests.count == 2)
    #expect(requests.allSatisfy { $0.headers["X-OpenCode-Attempt"] == nil })
    #expect(requests[0].headers["X-OpenCode-Op"] != requests[1].headers["X-OpenCode-Op"])
    #expect(requests[0].headers["X-OpenCode-Req"] != requests[1].headers["X-OpenCode-Req"])
  }

  @Test func anExternalImageWithAServerShapedPathGetsNoCorrelationHeaders() async throws {
    let server = WireFixture { _ in .status(404) }
    let external = WireFixture { _ in .json(status: 200, body: "not an image") }
    defer { server.close(); external.close() }
    _ = await OpenCodeClient.liveValue.markdownImage(
      server.server, nil, "https://\(external.host)/api/fs/read/private.png", nil
    )
    let headers = try #require(external.requests.first).headers
    #expect(headers["X-OpenCode-Op"] == nil && headers["X-OpenCode-Req"] == nil)
    #expect(headers["Authorization"] == nil)
  }
}
