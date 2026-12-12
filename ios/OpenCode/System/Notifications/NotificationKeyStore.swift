import CryptoKit
import Foundation
import LocalAuthentication
import Security
import Synchronization

/// Dedicated to app + notification extension; never shared with widgets or Share.
/// Unlike KeychainStorage, every unavailable read and failed write is an error:
/// enrollment must not send a public key whose private key wasn't saved.
nonisolated struct NotificationKeyStore: Sendable {
  // Matches the existing signing prefix (also used by ControlDirectoryStore).
  static let accessGroup = "5NZ4Q7NXJ4.ai.opencode.mobilecode.notification-keys"
  /// The app is the only writer, so its own establish/remove/prepare keep its
  /// cache true. The extension can't see the app pair again, so it reads fresh.
  static let live = Self(cache: Bundle.main.bundleURL.pathExtension == "appex" ? nil : NotificationKeyCache())

  private let cache: NotificationKeyCache?

  init(cache: NotificationKeyCache? = nil) {
    self.cache = cache
  }

  enum Failure: Error {
    case keychain(OSStatus), missingKey, invalidKey
  }

  private struct Record: Codable {
    var privateKey: Data
    var sharedKey: Data?
  }

  /// Return the same device public key on retries, including after app restarts.
  func prepare(ref: String) throws -> String {
    try NotificationCrypto.validate(ref: ref)
    if let record = try read(ref: ref) { return try publicKey(record) }
    // After the write: a read that overlapped it is dropped, not kept.
    defer { cache?.invalidate(ref: ref) }
    let record = Record(privateKey: P256.KeyAgreement.PrivateKey().rawRepresentation)
    var attributes = query(ref: ref)
    attributes[kSecValueData as String] = try JSONEncoder().encode(record)
    attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let status = SecItemAdd(attributes as CFDictionary, nil)
    // A concurrent enrollment may have won the insert. Read its key, not ours.
    guard status == errSecSuccess || status == errSecDuplicateItem else { throw Failure.keychain(status) }
    guard let stored = try read(ref: ref) else { throw Failure.missingKey }
    return try publicKey(stored)
  }

  /// Call only with the public key returned by the authenticated server RPC.
  func establish(ref: String, serverPublicKey: String) throws {
    try NotificationCrypto.validate(ref: ref)
    defer { cache?.invalidate(ref: ref) }
    guard var record = try read(ref: ref) else { throw Failure.missingKey }
    let key = try NotificationCrypto.sharedKey(
      privateKey: P256.KeyAgreement.PrivateKey(rawRepresentation: record.privateKey),
      publicKey: serverPublicKey, ref: ref
    )
    record.sharedKey = key.withUnsafeBytes { Data($0) }
    let data = try JSONEncoder().encode(record)
    let status = SecItemUpdate(query(ref: ref) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    guard status == errSecSuccess else { throw Failure.keychain(status) }
    // Fail closed if persistence was lost; the caller must not cache a callback.
    guard try read(ref: ref)?.sharedKey == record.sharedKey else { throw Failure.invalidKey }
  }

  func sharedKey(ref: String) throws -> SymmetricKey {
    try NotificationCrypto.validate(ref: ref)
    let load = {
      guard let data = try read(ref: ref)?.sharedKey else { throw Failure.missingKey }
      guard data.count == 32 else { throw Failure.invalidKey }
      return SymmetricKey(data: data)
    }
    return try cache?.key(ref: ref, load: load) ?? load()
  }

  func remove(ref: String) throws {
    try NotificationCrypto.validate(ref: ref)
    defer { cache?.invalidate(ref: ref) }
    let status = SecItemDelete(query(ref: ref) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain(status) }
  }

  private func publicKey(_ record: Record) throws -> String {
    try P256.KeyAgreement.PrivateKey(rawRepresentation: record.privateKey).publicKey.x963Representation.base64EncodedString()
  }

  private func read(ref: String) throws -> Record? {
    var attributes = query(ref: ref)
    attributes[kSecReturnData as String] = true
    attributes[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(attributes as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess else { throw Failure.keychain(status) }
    guard let data = result as? Data else { throw Failure.invalidKey }
    return try JSONDecoder().decode(Record.self, from: data)
  }

  private func query(ref: String) -> [String: Any] {
    // Always set the dedicated group; a missing entitlement must fail, not
    // silently create an item only one of the two targets can read.
    let authentication = LAContext()
    authentication.interactionNotAllowed = true
    return [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "ai.opencode.mobilecode.notification-keys.v2",
      kSecAttrAccount as String: ref,
      kSecAttrAccessGroup as String: Self.accessGroup,
      kSecAttrSynchronizable as String: false,
      kSecUseAuthenticationContext as String: authentication,
    ]
  }
}

/// Each keychain read builds an `LAContext` and crosses to securityd, so a
/// derived key is read once per ref. A read that overlaps an invalidation
/// isn't kept: it may hold the key that was just replaced or removed.
nonisolated final class NotificationKeyCache: Sendable {
  private let state = Mutex<(keys: [String: SymmetricKey], generation: UInt64)>(([:], 0))

  func key(ref: String, load: () throws -> SymmetricKey) rethrows -> SymmetricKey {
    let (cached, generation) = state.withLock { ($0.keys[ref], $0.generation) }
    if let cached { return cached }
    let key = try load()
    state.withLock { if $0.generation == generation { $0.keys[ref] = key } }
    return key
  }

  func invalidate(ref: String) {
    state.withLock {
      $0.keys[ref] = nil
      $0.generation &+= 1
    }
  }
}
