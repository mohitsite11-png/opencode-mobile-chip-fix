@testable import OpenCode

extension Tunable {
  func read(_ store: TuningStore) -> Value { store.value(of: self) }
}
