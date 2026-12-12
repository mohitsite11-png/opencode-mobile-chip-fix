#if DEBUG
import ComposableArchitecture
import Synchronization
import UIKit

/// The tap-target audit's two lab hooks (`TapTargetAuditTests`), DEBUG only
/// and inert unless a lab launch passes `-lab-tap-audit`.
///
/// **Tap log.** Every control's action reaches the root store, so the audit
/// needs nothing in the controls themselves: the root reducer records each
/// action named in `OPENCODE_LAB_TAP_ACTIONS` (by its innermost case name,
/// `sendTapped`) and drops it, so a test can tap Send at five points without
/// sending five messages. The log is the `lab-tap-log` trace element's value.
///
/// **Hit sweep.** The Darwin notification `ai.opencode.lab.hit-sweep` walks
/// every accessibility element with the button trait, hit-tests a 3 × 3 grid
/// inside its frame (insets 10 %, 50 %, 90 %), and reports the points UIKit
/// sends somewhere else: another hosting view or scroll view drawn under or
/// over the control (an invisible layer, or the transcript answering through
/// an overlay), plus buttons whose accessibility frames overlap. The report is
/// the `lab-hit-sweep` trace element's value: `<sequence>` then one finding
/// per line.
enum LabTapLog {
  static let isEnabled: Bool = {
    let process = ProcessInfo.processInfo
    return process.arguments.contains("-lab-tap-audit") && process.environment["OPENCODE_LAB_SERVER_URL"] != nil
  }()

  private static let recorded = names("OPENCODE_LAB_TAP_ACTIONS")
  /// Recorded until the Darwin notification `ai.opencode.lab.tap-release`,
  /// then left to run (a question's choice, before its typed answer).
  private static let releasable = names("OPENCODE_LAB_TAP_ACTIONS_RELEASABLE")
  private static let released = Atomic<Bool>(false)

  private static func names(_ key: String) -> Set<String> {
    guard isEnabled, let raw = ProcessInfo.processInfo.environment[key] else { return [] }
    return Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
  }

  static func release() { released.store(true, ordering: .relaxed) }

  private static let log = Mutex<[String]>([])

  /// Records and drops `action` when the audit names it.
  static func swallows(_ action: Any) -> Bool {
    // Any case on the path: `.permissionReplyTapped(id, .once)` ends in `once`.
    guard isEnabled, !recorded.isEmpty || !releasable.isEmpty else { return false }
    let names = released.load(ordering: .relaxed) ? recorded : recorded.union(releasable)
    guard let leaf = caseNames(action).last(where: names.contains) else { return false }
    let value = log.withLock { entries in
      entries.append(leaf)
      return "\(entries.count) " + entries.suffix(40).joined(separator: " ")
    }
    DispatchQueue.main.async { LabTapAuditTrace.publish(log: value) }
    return true
  }

  /// The enum case names along an action's path, payloads left out:
  /// `.home(.session(.sendTapped))` is `["home", "session", "sendTapped"]`.
  static func caseNames(_ value: Any) -> [String] {
    var names: [String] = []
    var current: Any = value
    for _ in 0..<12 {
      let mirror = Mirror(reflecting: current)
      guard mirror.displayStyle == .enum else { break }
      guard let child = mirror.children.first, let label = child.label else {
        names.append(String(describing: current))
        break
      }
      names.append(label)
      let payload = Mirror(reflecting: child.value)
      if payload.displayStyle == .enum {
        current = child.value
      } else if payload.displayStyle == .tuple,
                let next = payload.children.first(where: { $0.label == "action" })
                  ?? payload.children.first(where: { Mirror(reflecting: $0.value).displayStyle == .enum }) {
        current = next.value
      } else {
        break
      }
    }
    return names
  }
}

/// The root reducer under `-lab-tap-audit`: drops the actions the audit records.
struct LabTapAuditReducer<Base: Reducer>: Reducer {
  typealias State = Base.State
  typealias Action = Base.Action
  let base: Base

  // Deprecated itself so it may run the base reducer, as a store does:
  // a lab-only wrapper at the root, never called directly.
  @available(*, deprecated, message: "The store runs it; never call it directly")
  func reduce(into state: inout Base.State, action: Base.Action) -> Effect<Base.Action> {
    if LabTapLog.swallows(action) { return .none }
    return base.reduce(into: &state, action: action)
  }
}

@MainActor
enum LabTapAuditTrace {
  private static var tapLog = LabTraceWindow(identifier: "lab-tap-log", label: "Lab tap log")
  private static var sweepReport = LabTraceWindow(identifier: "lab-hit-sweep", label: "Lab hit sweep")
  private static var sweeps = 0

  static func publish(log value: String) {
    tapLog.install(in: WindowSnapshot.keyWindow)
    tapLog.value = value
  }

  /// Installs both trace elements and listens for sweep requests.
  static func start() {
    guard LabTapLog.isEnabled else { return }
    LabDarwinNotifications.observe(["ai.opencode.lab.hit-sweep"]) { _ in LabTapAuditTrace.sweep() }
    // Straight from the callback, not via the main queue: the release must land before the tap it precedes.
    CFNotificationCenterAddObserver(
      CFNotificationCenterGetDarwinNotifyCenter(), nil,
      { _, _, _, _, _ in LabTapLog.release() },
      "ai.opencode.lab.tap-release" as CFString, nil, .deliverImmediately
    )
    Task { @MainActor in
      for _ in 0..<100 {
        if let window = WindowSnapshot.keyWindow {
          tapLog.install(in: window, initialValue: "0")
          sweepReport.install(in: window, initialValue: "0")
          return
        }
        try? await Task.sleep(for: .milliseconds(100))
      }
    }
  }

  static func sweep() {
    sweeps += 1
    let findings = LabHitSweep.run()
    sweepReport.install(in: WindowSnapshot.keyWindow)
    sweepReport.value = ([String(sweeps)] + findings).joined(separator: "\n")
  }
}

@MainActor
enum LabHitSweep {
  struct Target {
    let name: String
    let frame: CGRect
    let owner: UIView
  }

  static func run() -> [String] {
    let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      .filter { $0.activationState == .foregroundActive }
      .flatMap(\.windows)
      .filter { !$0.isHidden && $0.isUserInteractionEnabled && $0.alpha > 0.01 }
    // Topmost first, as touches are delivered.
    let ordered = windows.enumerated().sorted {
      $0.element.windowLevel != $1.element.windowLevel ? $0.element.windowLevel > $1.element.windowLevel : $0.offset > $1.offset
    }.map(\.element)
    var targets: [Target] = []
    for window in windows { collect(window, into: &targets) }
    var findings: [String] = []
    for target in targets {
      for point in grid(target.frame) {
        guard let hit = hitView(at: point, in: ordered) else { continue }
        switch reach(hit, target.owner, at: point) {
        case .reaches, .covered: continue
        case .blocked: findings.append("blocked \(target.name) at \(Int(point.x)),\(Int(point.y)) by \(describe(hit))")
        }
      }
    }
    for (i, a) in targets.enumerated() {
      for b in targets[(i + 1)...] where a.owner === b.owner {
        let overlap = a.frame.intersection(b.frame)
        guard !overlap.isNull, overlap.width > 4, overlap.height > 4 else { continue }
        findings.append("overlap \(a.name) \(rect(a.frame)) with \(b.name) \(rect(b.frame))")
      }
    }
    return findings
  }

  private static func grid(_ frame: CGRect) -> [CGPoint] {
    let fractions: [CGFloat] = [0.1, 0.5, 0.9]
    return fractions.flatMap { y in fractions.map { x in
      CGPoint(x: frame.minX + frame.width * x, y: frame.minY + frame.height * y)
    } }
  }

  private static func hitView(at screenPoint: CGPoint, in windows: [UIWindow]) -> UIView? {
    for window in windows {
      let point = window.convert(screenPoint, from: window.screen.coordinateSpace)
      if let hit = window.hitTest(point, with: nil) { return hit }
    }
    return nil
  }

  enum Reach { case reaches, covered, blocked }

  /// Views drawn over controls on purpose, which take the touch themselves:
  /// the open drawer's cover closes it.
  private static let covers: Set<String> = ["DrawerCoverView"]

  /// Whether a touch at the point reaches the control. It does when it
  /// lands in the control's view without passing through another hosting
  /// view or scroll view nested inside it (the transcript under a SwiftUI
  /// overlay, say); a representable's UIKit view (a row's touch handler) is
  /// the control's own. It's covered, not blocked, when scrolling content
  /// passes under chrome drawn above it (the header, the composer), when a
  /// cover in `covers` takes it, or when it falls outside the control's
  /// cell into its own scroll view (a row target reaching past its cell,
  /// which takes nothing from anything else). Inside the cell, a touch the
  /// scroll view gets is a dead spot.
  private static func reach(_ hit: UIView, _ owner: UIView, at screenPoint: CGPoint) -> Reach {
    var view: UIView? = hit
    while let current = view {
      if current === owner { return .reaches }
      if covers.contains(where: NSStringFromClass(type(of: current)).hasSuffix) { return .covered }
      if current is UIScrollView || isHostingView(current) { break }
      view = current.superview
    }
    guard let scroll = enclosingScrollView(owner) else { return .blocked }
    if !hit.isDescendant(of: scroll) { return .covered }
    let inOwner = owner.window.map { owner.bounds.contains(owner.convert(screenPoint, from: $0.screen.coordinateSpace)) } ?? false
    return hit === scroll && !inOwner ? .covered : .blocked
  }

  private static func enclosingScrollView(_ view: UIView) -> UIScrollView? {
    var current = view.superview
    while let candidate = current {
      if let scroll = candidate as? UIScrollView { return scroll }
      current = candidate.superview
    }
    return nil
  }

  private static func isHostingView(_ view: UIView) -> Bool {
    NSStringFromClass(type(of: view)).contains("HostingView")
  }

  private static func collect(_ element: NSObject, into targets: inout [Target], depth: Int = 0) {
    guard depth < 80 else { return }
    if let view = element as? UIView {
      guard !view.isHidden, view.alpha > 0.01 else { return }
    }
    if element.isAccessibilityElement {
      if element.accessibilityTraits.contains(.button), !element.accessibilityElementsHidden,
         let owner = owningView(element) {
        let frame = element.accessibilityFrame
        if frame.width >= 1, frame.height >= 1, owner.window?.bounds.intersects(owner.window!.convert(frame, from: nil)) == true {
          targets.append(Target(name: name(element), frame: frame, owner: owner))
        }
      }
      if element is UIView { return }
    }
    if let children = element.accessibilityElements, !children.isEmpty {
      for child in children { if let child = child as? NSObject { collect(child, into: &targets, depth: depth + 1) } }
    } else if let view = element as? UIView {
      for subview in view.subviews { collect(subview, into: &targets, depth: depth + 1) }
    } else {
      let count = element.accessibilityElementCount()
      guard count != NSNotFound, count > 0 else { return }
      for index in 0..<count {
        if let child = element.accessibilityElement(at: index) as? NSObject { collect(child, into: &targets, depth: depth + 1) }
      }
    }
  }

  private static func owningView(_ element: NSObject) -> UIView? {
    var current: Any? = element
    for _ in 0..<40 {
      if let view = current as? UIView { return view }
      guard let object = current as? NSObject, object.responds(to: Selector(("accessibilityContainer"))) else { return nil }
      current = object.perform(Selector(("accessibilityContainer")))?.takeUnretainedValue()
    }
    return nil
  }

  private static func name(_ element: NSObject) -> String {
    let identifier = (element as? UIAccessibilityIdentification)?.accessibilityIdentifier ?? ""
    let label = identifier.isEmpty ? (element.accessibilityLabel ?? "?") : identifier
    return "“\(label.prefix(40))”"
  }

  private static func describe(_ view: UIView) -> String {
    var name = NSStringFromClass(type(of: view))
    if let generic = name.firstIndex(of: "<") { name = String(name[..<generic]) }
    if let identifier = view.accessibilityIdentifier, !identifier.isEmpty { name += "#\(identifier)" }
    return name
  }

  private static func rect(_ frame: CGRect) -> String {
    "\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))×\(Int(frame.height))"
  }
}
#endif
