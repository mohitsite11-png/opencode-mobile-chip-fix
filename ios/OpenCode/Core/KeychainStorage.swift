import Foundation
import Security
import Synchronization

/// Either the real keychain (identified by its service name) or an in-memory
/// dictionary for tests, so a test run can never read or clobber real secrets.
nonisolated struct KeychainStorage: Hashable, Sendable {
  private let identity: String
  private let accessGroup: String?
  private let thisDeviceOnly: Bool
  private let memory: Memory?

  static func live(
    service: String,
    accessGroup: String? = nil,
    thisDeviceOnly: Bool = false
  ) -> Self {
    Self(identity: service, accessGroup: accessGroup, thisDeviceOnly: thisDeviceOnly, memory: nil)
  }

  static func deviceOnly(service: String, accessGroup: String?) -> Self {
    live(service: service, accessGroup: accessGroup, thisDeviceOnly: true)
  }

  static func inMemory() -> Self {
    Self(identity: "in-memory-\(UUID().uuidString)", accessGroup: nil, thisDeviceOnly: false, memory: Memory())
  }

  func data(for key: String) -> Data? {
    if let memory { return memory[key] }
    var query = baseQuery(key)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
    return result as? Data
  }

  func set(_ data: Data, for key: String) {
    if let memory {
      memory[key] = data
      return
    }
    // Update in place so a failed write never loses the stored credential.
    let update = [kSecValueData as String: data] as CFDictionary
    guard SecItemUpdate(baseQuery(key) as CFDictionary, update) == errSecItemNotFound else { return }
    var attributes = baseQuery(key)
    attributes[kSecValueData as String] = data
    attributes[kSecAttrAccessible as String] =
      thisDeviceOnly ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleAfterFirstUnlock
    SecItemAdd(attributes as CFDictionary, nil)
  }

  /// The items the App Store build copies from a TestFlight install: the
  /// servers, and the callbacks their notifications arrive through.
  static let carriedFromTestFlight = ["saved-server", "saved-servers", "session-notification-callbacks"]

  /// Copies each of `keys` this store lacks from `other`. What this store
  /// already holds stays, and `other` is left as it was.
  func adopt(_ keys: [String], from other: Self) {
    for key in keys where data(for: key) == nil {
      if let data = other.data(for: key) { set(data, for: key) }
    }
  }

  func remove(_ key: String) {
    if let memory {
      memory[key] = nil
      return
    }
    SecItemDelete(baseQuery(key) as CFDictionary)
  }

  private func baseQuery(_ key: String) -> [String: Any] {
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: identity,
      kSecAttrAccount as String: key,
    ]
    if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
    return query
  }

  static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }

  func hash(into hasher: inout Hasher) { hasher.combine(identity) }

  final class Memory: Sendable {
    private let storage = Mutex<[String: Data]>([:])

    subscript(key: String) -> Data? {
      get { storage.withLock { $0[key] } }
      set { storage.withLock { $0[key] = newValue } }
    }
  }
}
