import Foundation
import Testing
@testable import OpenCode

/// The pairing response's optional `device: { name }` names a newly paired computer.
struct PairingDeviceNameTests {
  private func decode(_ json: String) throws -> OpenCodeClient.PairingSessionPayload {
    try JSONDecoder().decode(OpenCodeClient.PairingSessionPayload.self, from: Data(json.utf8))
  }

  @Test
  func readsTheDeviceNameWhenTheServerReportsOne() throws {
    #expect(try decode(#"{"token":"t","device":{"name":"  Kit’s MacBook Pro "}}"#).deviceName == "Kit’s MacBook Pro")
  }

  @Test(arguments: [
    #"{"token":"t"}"#,
    #"{"token":"t","device":null}"#,
    #"{"token":"t","device":{}}"#,
    #"{"token":"t","device":{"name":""}}"#,
    #"{"token":"t","device":{"name":42}}"#,
    #"{"token":"t","device":"mac"}"#,
  ])
  func todaysServersAndOddDevicesStillPair(json: String) throws {
    let payload = try decode(json)
    #expect(payload.token == "t")
    #expect(payload.deviceName == nil)
  }

  @Test
  func aNameTheUserGaveWinsOverTheReportedOne() {
    let saved = OpenCodeServer(url: "https://abc.opentunnel.xyz", username: "opencode", password: "1780000000.old", name: "Desk")
    var paired = OpenCodeServer(url: saved.url, username: "opencode", password: "1790000000.new")
    paired.name = "Kit’s MacBook Pro"
    #expect(paired.keepingLocalSettings(of: [saved]).name == "Desk")
    var unnamed = saved
    unnamed.name = nil
    #expect(paired.keepingLocalSettings(of: [unnamed]).name == "Kit’s MacBook Pro")
    #expect(paired.keepingLocalSettings(of: []).name == "Kit’s MacBook Pro")
  }
}
