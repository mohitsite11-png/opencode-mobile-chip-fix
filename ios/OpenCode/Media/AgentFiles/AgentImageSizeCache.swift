import CryptoKit
import Foundation
import Synchronization
import UIKit

/// Shapes of images read before, so a preview opens at its own shape
/// before anything is read again. Keyed by a hash of the server and path.
///
/// The file is read once, off the main thread, when the cache is made: a view
/// body asks `size(for:)` while it draws, and that only ever reads memory.
nonisolated final class AgentImageSizeCache: Sendable {
  /// Lab runs that keep no transcript on disk keep no shapes either, so one
  /// run never opens with another's.
  static let live = AgentImageSizeCache(
    url: LabTranscriptDiskCache.isDisabled ? nil
      : FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "AgentImageSizes.json")
  )
  static let limit = 600

  private struct Stored: Codable {
    var sizes: [String: [Double]] = [:]
    var order: [String] = []
    /// The ETag each shape was read under, to revalidate it with.
    var tags: [String: String]? = [:]
  }

  private struct State {
    var stored = Stored()
    /// The file's shapes are in `stored`: until then `size(for:)` answers nil
    /// rather than reading it.
    var warmed = false
  }

  private let url: URL?
  private let state = Mutex(State())
  private let reading = Mutex<Task<Void, Never>?>(nil)
  private let pendingSave = Mutex(false)

  init(url: URL?) {
    self.url = url
    warm()
  }

  static var inMemory: AgentImageSizeCache { AgentImageSizeCache(url: nil) }

  /// Reads the shapes remembered on disk, on a utility task, once.
  @discardableResult
  func warm() -> Task<Void, Never>? {
    reading.withLock { reading in
      if let reading { return reading }
      guard url != nil else { return nil }
      let task = Task.detached(priority: .utility) { [self] in readFromDisk() }
      reading = task
      return task
    }
  }

  private static func hash(_ key: AgentImagePreviews.Key) -> String {
    SHA256.hash(data: Data("\(key.server)|\(key.path)".utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
  }

  func size(for key: AgentImagePreviews.Key) -> CGSize? {
    state.withLock { state in
      guard let pair = state.stored.sizes[Self.hash(key)], pair.count == 2, pair[0] > 0, pair[1] > 0 else { return nil }
      return CGSize(width: pair[0], height: pair[1])
    }
  }

  func store(_ size: CGSize, for key: AgentImagePreviews.Key) {
    let changed = state.withLock { state -> Bool in
      let hash = Self.hash(key)
      let value = [Double(size.width), Double(size.height)]
      guard state.stored.sizes[hash] != value else { return false }
      if state.stored.sizes[hash] == nil { state.stored.order.append(hash) }
      state.stored.sizes[hash] = value
      while state.stored.order.count > Self.limit, let oldest = state.stored.order.first {
        state.stored.order.removeFirst()
        state.stored.sizes[oldest] = nil
        state.stored.tags?[oldest] = nil
      }
      return true
    }
    if changed { save() }
  }

  func entityTag(for key: AgentImagePreviews.Key) -> String? {
    state.withLock { $0.stored.tags?[Self.hash(key)] }
  }

  /// The ETag the stored shape belongs to (nil forgets it).
  func store(entityTag: String?, for key: AgentImagePreviews.Key) {
    let changed = state.withLock { state -> Bool in
      let hash = Self.hash(key)
      guard state.stored.sizes[hash] != nil, state.stored.tags?[hash] != entityTag else { return false }
      if state.stored.tags == nil { state.stored.tags = [:] }
      state.stored.tags?[hash] = entityTag
      return true
    }
    if changed { save() }
  }

  /// The file's shapes arrive under whatever was stored while it was read. The
  /// file is read and decoded outside the lock, so a body asking `size(for:)`
  /// while the launch warm runs never waits on the disk.
  private func readFromDisk() {
    let started = state.withLock { state -> Bool in
      guard !state.warmed else { return false }
      state.warmed = true
      return true
    }
    guard started else { return }
    let disk = url.flatMap { try? Data(contentsOf: $0) }
      .flatMap { try? JSONDecoder().decode(Stored.self, from: $0) } ?? Stored()
    let merged = state.withLock { state -> Bool in
      let pending = state.stored
      guard !(pending.sizes.isEmpty && pending.order.isEmpty) else {
        state.stored = disk
        return false
      }
      var merged = disk
      merged.order.removeAll { pending.sizes[$0] != nil }
      merged.order += pending.order
      merged.sizes.merge(pending.sizes) { _, newer in newer }
      if let newer = pending.tags {
        var tags = merged.tags ?? [:]
        for (hash, tag) in newer { tags[hash] = tag }
        merged.tags = tags
      }
      state.stored = merged
      return true
    }
    // Shapes stored before the file was read are in the file it now holds.
    if merged { save() }
  }

  private func save() {
    guard let url else { return }
    // Before the file is read, a save would write away the shapes it holds.
    guard state.withLock({ $0.warmed }) else { return }
    let scheduled = pendingSave.withLock { pending -> Bool in
      defer { pending = true }
      return !pending
    }
    guard scheduled else { return }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [self] in
      pendingSave.withLock { $0 = false }
      let snapshot = state.withLock { $0.stored }
      guard let data = try? JSONEncoder().encode(snapshot) else { return }
      try? data.write(to: url, options: .atomic)
    }
  }
}
