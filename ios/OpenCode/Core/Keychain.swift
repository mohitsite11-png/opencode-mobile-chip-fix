import Dependencies
import Foundation
import Sharing

// Server credentials are secrets, so they live in the keychain rather than a
// JSON file in Documents. Implementing `SharedKey` (instead of hand-rolling a
// store) keeps every call site as a plain `@Shared` property.

extension SharedKey {
  static func keychain<Value: Codable & Sendable>(_ key: String) -> Self
  where Self == KeychainKey<Value> {
    KeychainKey(key)
  }
}

nonisolated struct KeychainKey<Value: Codable & Sendable>: SharedKey {
  private let key: String
  private let store: KeychainStorage

  init(_ key: String) {
    @Dependency(\.keychainStorage) var keychainStorage
    self.key = key
    store = keychainStorage
  }

  var id: KeychainKeyID { KeychainKeyID(key: key, store: store) }

  func load(context: LoadContext<Value>, continuation: LoadContinuation<Value>) {
    let decoded = store.data(for: key).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    continuation.resume(with: decoded, context: context)
  }

  func subscribe(
    context _: LoadContext<Value>,
    subscriber _: SharedSubscriber<Value>
  ) -> SharedSubscription {
    // Nothing else writes this keychain item, so there is nothing to observe.
    SharedSubscription {}
  }

  func save(_ value: Value, context _: SaveContext, continuation: SaveContinuation) {
    if let data = try? JSONEncoder().encode(value) {
      store.set(data, for: key)
    }
    continuation.resume()
  }
}

nonisolated extension LoadContinuation {
  func resume(with decoded: Value?, context: LoadContext<Value>) {
    switch context {
    case let .initialValue(initialValue):
      resume(returning: decoded ?? initialValue)
    case .userInitiated:
      if let decoded {
        resume(returning: decoded)
      } else {
        resumeReturningInitialValue()
      }
    }
  }
}

nonisolated struct KeychainKeyID: Hashable, Sendable {
  let key: String
  let store: KeychainStorage
}

nonisolated private enum KeychainStorageKey: DependencyKey {
#if APP_STORE
  /// The App Store build's own item (docs/releasing.md#app-store-build). On first
  /// use it copies the servers and notification callbacks a TestFlight install
  /// saved under the earlier item, so installing over TestFlight keeps them
  /// paired. The earlier item stays where it is, for TestFlight builds.
  static let liveValue: KeychainStorage = {
    let store = KeychainStorage.live(service: "ai.opencode.mobilecode.servers")
    store.adopt(KeychainStorage.carriedFromTestFlight, from: .live(service: "dev.kitlangton.opencode.servers"))
    return store
  }()
#else
  static var liveValue: KeychainStorage { .live(service: "dev.kitlangton.opencode.servers") }
#endif
  static var testValue: KeychainStorage { .inMemory() }
}

nonisolated extension DependencyValues {
  var keychainStorage: KeychainStorage {
    get { self[KeychainStorageKey.self] }
    set { self[KeychainStorageKey.self] = newValue }
  }
}
