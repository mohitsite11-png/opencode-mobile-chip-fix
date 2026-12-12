import Synchronization
import UIKit

/// Runs a cache's purge on every memory warning for as long as the cache
/// keeps it: `private let memoryWarning = MemoryWarningObserver()`, then
/// `memoryWarning.start(center: center) { [weak self] in self?.purge() }` in
/// `init`. The purge runs on the posting thread (the main thread for the
/// system's warnings). Tests pass a private center, so another test's warning
/// can't empty a cache mid-check.
nonisolated final class MemoryWarningObserver: Sendable {
  private let observer = Mutex<(center: NotificationCenter, token: any NSObjectProtocol)?>(nil)

  init() {}

  func start(center: NotificationCenter = .default, purge: @escaping @Sendable () -> Void) {
    observer.withLock { observer in
      if let observer { observer.center.removeObserver(observer.token) }
      let token = center.addObserver(
        forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
      ) { _ in purge() }
      observer = (center, token)
    }
  }

  deinit {
    observer.withLock { observer in
      if let observer { observer.center.removeObserver(observer.token) }
    }
  }
}
