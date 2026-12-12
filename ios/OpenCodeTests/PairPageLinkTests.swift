import Foundation
import Testing
@testable import OpenCode

/// `https://opencode.ai/pair#<base64url {"code","urls"}>`, the link a pairing QR opens.
struct PairPageLinkTests {
  private static func link(_ json: String, padded: Bool = false) -> String {
    var payload = Data(json.utf8).base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
    if !padded { payload = payload.trimmingCharacters(in: CharacterSet(charactersIn: "=")) }
    return "https://opencode.ai/pair#\(payload)"
  }

  @Test
  func decodesThePayloadInTheFragment() {
    let json = #"{"code":"Ab3_x-9Q","urls":["https://abc.opentunnel.xyz","http://192.168.1.10:4096"]}"#
    let expected = OpenCodePairingLink(
      origin: "https://abc.opentunnel.xyz", code: "Ab3_x-9Q", alternateOrigins: ["http://192.168.1.10:4096"]
    )
    #expect(OpenCodePairingLink.decode(Self.link(json)) == expected)
    #expect(OpenCodePairingLink.decode(Self.link(json, padded: true)) == expected)
    #expect(OpenCodePairingLink.decode("  " + Self.link(json).replacingOccurrences(of: "/pair#", with: "/pair/#") + "\n") == expected)
    #expect(OpenCodePairingLink.shouldHandleOpenURL(URL(string: Self.link(json))!))
  }

  @Test
  func payloadsWithURLSafeCharactersDecode() {
    // `?>` in JSON encodes to `/` and `+` in plain base64, `_` and `-` in base64url.
    let json = #"{"code":"abc","urls":["https://box.example"],"note":"???>>>"}"#
    #expect(OpenCodePairingLink.decode(Self.link(json))?.code == "abc")
  }

  @Test(arguments: [
    "https://opencode.ai/pair",
    "https://opencode.ai/pair#",
    "https://opencode.ai/pair#not*base64",
    "https://opencode.ai/pair#bm90IGpzb24",
  ])
  func badBase64OrJSONIsRejectedButStillRoutedAsPairing(link: String) {
    #expect(OpenCodePairingLink.decode(link) == nil)
    // Still a pairing link, so the app says it's bad instead of opening it elsewhere.
    #expect(OpenCodePairingLink.isPairingEndpoint(link))
  }

  @Test(arguments: [
    #"{"urls":["https://box.example"]}"#,
    #"{"code":"abc"}"#,
    #"{"code":"abc","urls":[]}"#,
    #"{"code":"","urls":["https://box.example"]}"#,
    #"{"code":"abc","urls":["ftp://box.example"]}"#,
  ])
  func missingOrBadFieldsAreRejected(json: String) {
    #expect(OpenCodePairingLink.decode(Self.link(json)) == nil)
  }

  @Test
  func otherHostsPathsAndQueriesAreNotPairPages() {
    let json = #"{"code":"abc","urls":["https://box.example"]}"#
    let good = Self.link(json)
    #expect(OpenCodePairingLink.decode(good.replacingOccurrences(of: "opencode.ai", with: "evil.example")) == nil)
    #expect(OpenCodePairingLink.decode(good.replacingOccurrences(of: "https://", with: "http://")) == nil)
    #expect(OpenCodePairingLink.decode(good.replacingOccurrences(of: "/pair#", with: "/pairing#")) == nil)
    #expect(OpenCodePairingLink.decode(good.replacingOccurrences(of: "/pair#", with: "/pair?x=1#")) == nil)
    #expect(!OpenCodePairingLink.isPairPage("https://opencode.ai/download"))
  }

  @Test
  func todaysCodesStillDecode() {
    #expect(OpenCodePairingLink.decode(#"{"code":"abc","urls":["https://box.example"]}"#)?.origin == "https://box.example")
    #expect(OpenCodePairingLink.decode("https://abc.opentunnel.xyz/auth/connect/code")?.code == "code")
  }
}
