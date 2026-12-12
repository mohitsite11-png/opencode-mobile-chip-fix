import CryptoKit
import Foundation

/// The v2 wire format. Neither the relay nor APNs receives these fields in clear.
nonisolated enum NotificationCrypto {
  static let context = "OpenCode mobile notifications v2"
  static let maximumBoxBytes = 2700

  enum Failure: Error {
    case invalidRef, invalidPublicKey, invalidBox, invalidPayload
  }

  struct Payload: Codable, Equatable, Sendable {
    var title: String
    var body: String
    var sessionID: String
    var status: String

    var isValid: Bool {
      !title.isEmpty && !body.isEmpty && NotificationCrypto.isValid(sessionID: sessionID)
        && ["succeeded", "failed", "interrupted"].contains(status)
    }
  }

  static func isValid(sessionID: String) -> Bool {
    sessionID.hasPrefix("ses") && (4...200).contains(sessionID.utf8.count)
      && sessionID.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 }
  }

  static func validate(ref: String) throws {
    guard UUID(uuidString: ref)?.uuidString.lowercased() == ref else { throw Failure.invalidRef }
  }

  static func sharedKey(
    privateKey: P256.KeyAgreement.PrivateKey, publicKey: String, ref: String
  ) throws -> SymmetricKey {
    try validate(ref: ref)
    guard let data = Data(base64Encoded: publicKey), data.count == 65, data.first == 4,
          data.base64EncodedString() == publicKey else { throw Failure.invalidPublicKey }
    let peer = try P256.KeyAgreement.PublicKey(x963Representation: data)
    return try privateKey.sharedSecretFromKeyAgreement(with: peer).hkdfDerivedSymmetricKey(
      using: SHA256.self, salt: Data(ref.utf8), sharedInfo: Data(context.utf8), outputByteCount: 32
    )
  }

  static func open(box: String, ref: String, key: SymmetricKey) throws -> Payload {
    try validate(ref: ref)
    guard box.utf8.count <= ((maximumBoxBytes + 2) / 3) * 4,
          let data = Data(base64Encoded: box), (29...maximumBoxBytes).contains(data.count),
          data.base64EncodedString() == box else { throw Failure.invalidBox }
    let sealed = try AES.GCM.SealedBox(combined: data)
    let plaintext = try AES.GCM.open(sealed, using: key, authenticating: Data("\(context):\(ref)".utf8))
    guard String(data: plaintext, encoding: .utf8) != nil else { throw Failure.invalidPayload }
    let payload = try JSONDecoder().decode(Payload.self, from: plaintext)
    guard payload.isValid else { throw Failure.invalidPayload }
    return payload
  }
}
