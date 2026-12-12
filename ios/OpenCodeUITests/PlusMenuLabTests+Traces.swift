import XCTest

extension PlusMenuLabTests {
  var flightTrace: XCUIElement { app.descendants(matching: .any)["photo-flight-trace"] }
  func attachment(_ index: Int) -> XCUIElement { app.descendants(matching: .any)["pending-attachment-\(index)"] }

  /// One audited batch of flights: `batch=1 flights=2 frames=71 findings=0|land 0: x,y,w,h|…`.
  struct FlightBatch {
    let raw: String
    let flights: Int
    let frames: Int
    let findings: Int
    let landings: [Int: CGRect]
  }

  func flightBatch(_ number: Int) async throws -> FlightBatch {
    try await waitUntil(timeout: 8) { (self.flightTrace.value as? String ?? "").hasPrefix("batch=\(number) ") }
    let raw = flightTrace.value as? String ?? ""
    print("PHOTOFLIGHT \(raw)")
    let parts = raw.split(separator: "|")
    var fields: [String: Int] = [:]
    for field in parts[0].split(separator: " ") {
      let pair = field.split(separator: "=")
      if pair.count == 2 { fields[String(pair[0])] = Int(pair[1]) }
    }
    var landings: [Int: CGRect] = [:]
    for part in parts.dropFirst() where part.hasPrefix("land ") {
      let body = part.dropFirst("land ".count).split(separator: ":")
      guard body.count == 2, let index = Int(body[0]) else { continue }
      let n = body[1].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
      if n.count == 4 { landings[index] = CGRect(x: n[0], y: n[1], width: n[2], height: n[3]) }
    }
    return FlightBatch(raw: raw, flights: fields["flights"] ?? 0, frames: fields["frames"] ?? 0, findings: fields["findings"] ?? -1, landings: landings)
  }

  /// Capture geometry for manual comparison with the recorded landing.
  func recordLandings(_ batch: FlightBatch, on indexes: [Int], _ label: String) async throws {
    try await waitUntilStill([composer], timeout: 6)
    for index in indexes {
      let thumbnail = attachment(index).frame
      print("PHOTOFLIGHT landing \(index) (\(label)): \(String(describing: batch.landings[index])) thumbnail: \(thumbnail)")
    }
  }

  struct LocationTraceSample {
    var scale: CGFloat
    var opacity: CGFloat
    var height: CGFloat
    var resolvedProgress: CGFloat
    var ms: Double
  }

  static func parseLocationSamples(_ summary: String) -> [LocationTraceSample] {
    guard let range = summary.range(of: "open: ") else { return [] }
    let body = summary[range.upperBound...].split(separator: "|", maxSplits: 1).first ?? ""
    return body.split(separator: " ").compactMap { token -> LocationTraceSample? in
      let parts = token.split(separator: "@")
      guard parts.count == 2, let ms = Double(parts[1]) else { return nil }
      let nums = parts[0].split(separator: ",").compactMap { Double($0) }
      guard nums.count == 4 else { return nil }
      return LocationTraceSample(
        scale: CGFloat(nums[0]),
        opacity: CGFloat(nums[1]),
        height: CGFloat(nums[2]),
        resolvedProgress: CGFloat(nums[3]),
        ms: ms
      )
    }
  }

  static func maxLocationHeightJump(_ samples: [LocationTraceSample]) -> CGFloat {
    guard samples.count >= 2 else { return 0 }
    var worst: CGFloat = 0
    for idx in 1..<samples.count {
      let step = abs(samples[idx].height - samples[idx - 1].height)
      if step > worst { worst = step }
    }
    return worst
  }
}
