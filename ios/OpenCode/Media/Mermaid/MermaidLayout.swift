import Foundation
import JavaScriptCore
import Synchronization
import UIKit

/// Pele's layout of a Mermaid source (its SVG and natural size), computed
/// with the bundled `pele.global.js` (1.7.0, MIT) in JavaScriptCore on one
/// serial background queue, never on the main actor. The Markdown parse
/// `warm`s each closed fence it finds (already off the main thread), so by
/// the time the card's row is laid out its natural size is a cache lookup
/// and the card takes its final aspect height on its first frame. A parse
/// that does run on the main thread only queues the work; the card then
/// holds its placeholder height until the size arrives.
nonisolated enum MermaidLayout {
  struct Prepared: Sendable, Equatable {
    let svg: String
    /// Points, including the card's 16 pt padding on each side.
    let size: CGSize
  }

  typealias Outcome = Result<Prepared, MermaidRenderError>

  /// The JS heap is dropped this long after the last layout.
  static let idleTimeout: TimeInterval = 30
  static let capacity = 64

  private struct Cache {
    var outcomes: [String: Outcome] = [:]
    var order: [String] = []
  }

  private static let cache = Mutex(Cache())
  private static let queue = DispatchQueue(label: "ai.opencode.mermaid-layout", qos: .userInitiated)
  /// Touched only on `queue`.
  private nonisolated(unsafe) static var context: JSContext?
  private nonisolated(unsafe) static var idleGeneration = 0
  /// Pele runs, for tests: a cached outcome never runs it again.
  private static let runs = Atomic<Int>(0)
  static var runCount: Int { runs.load(ordering: .relaxed) }

  /// What Pele made of `source`, if it's been laid out. Never runs it.
  static func cached(_ source: String) -> Outcome? {
    cache.withLock { $0.outcomes[source] }
  }

  /// From the Markdown parse: lays `source` out now, off the main thread, so
  /// the card has its size on its first frame. On the main thread it only
  /// queues the work.
  static func warm(_ source: String) {
    guard cached(source) == nil else { return }
    if Thread.isMainThread {
      queue.async { _ = compute(source) }
    } else {
      queue.sync { _ = compute(source) }
    }
  }

  /// The layout, computed on the background queue when it isn't cached.
  static func layout(_ source: String) async -> Outcome {
    if let cached = cached(source) { return cached }
    return await withCheckedContinuation { continuation in
      queue.async { continuation.resume(returning: compute(source)) }
    }
  }

  /// Under memory pressure: the JS heap goes; laid-out sizes stay, so
  /// cards on screen keep their height.
  static func purge() {
    queue.async { context = nil }
  }

  private static func compute(_ source: String) -> Outcome {
    dispatchPrecondition(condition: .onQueue(queue))
    if let cached = cached(source) { return cached }
    let outcome = run(source)
    // Only a missing bundle or a context that wouldn't start is worth trying again.
    if outcome != .failure(.unavailable) { remember(outcome, for: source) }
    scheduleIdle()
    return outcome
  }

  private static func run(_ source: String) -> Outcome {
    guard let context = readyContext(), let render = context.objectForKeyedSubscript("__renderPele") else {
      return .failure(.unavailable)
    }
    runs.add(1, ordering: .relaxed)
    context.exception = nil
    let value = render.call(withArguments: [source])
    guard context.exception == nil,
          let dict = value?.toDictionary(),
          let svg = dict["svg"] as? String,
          let width = (dict["width"] as? NSNumber)?.doubleValue,
          let height = (dict["height"] as? NSNumber)?.doubleValue,
          width > 0, height > 0
    else {
      context.exception = nil
      return .failure(.invalidDiagram)
    }
    let fit = min(1.0, 4000.0 / width, 4000.0 / height)
    return .success(Prepared(svg: svg, size: CGSize(width: ceil(width * fit + 32), height: ceil(height * fit + 32))))
  }

  private static func remember(_ outcome: Outcome, for source: String) {
    cache.withLock { cache in
      if cache.outcomes.updateValue(outcome, forKey: source) == nil { cache.order.append(source) }
      while cache.order.count > capacity {
        cache.outcomes[cache.order.removeFirst()] = nil
      }
    }
  }

  private static func scheduleIdle() {
    idleGeneration += 1
    let generation = idleGeneration
    queue.asyncAfter(deadline: .now() + idleTimeout) {
      guard generation == idleGeneration else { return }
      context = nil
    }
  }

  private static func readyContext() -> JSContext? {
    if let context { return context }
    guard let scriptURL = Bundle.main.url(forResource: "pele.global", withExtension: "js"),
          let script = try? String(contentsOf: scriptURL, encoding: .utf8),
          let fresh = JSContext()
    else { return nil }
    fresh.evaluateScript(script)
    fresh.evaluateScript(bootstrapScript)
    guard fresh.exception == nil else { return nil }
    context = fresh
    return fresh
  }

  private static let bootstrapScript = """
    var __peleCount = 0;
    function __renderPele(source) {
      __peleCount += 1;
      var result = pele.render(source, {
        idPrefix: 'mermaid-diagram-' + __peleCount,
        images: false,
        linkSchemes: ['http', 'https', 'mailto'],
        linkRel: 'noopener noreferrer',
      });
      if (!result || !result.svg || !(result.width > 0) || !(result.height > 0)) {
        throw new Error('No diagram');
      }
      return { svg: result.svg, width: result.width, height: result.height };
    }
    """
}
