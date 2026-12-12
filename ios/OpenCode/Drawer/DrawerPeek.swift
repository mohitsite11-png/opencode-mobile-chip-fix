import SwiftUI

/// A session's last activity as the drawer's time reveal shows it: the time
/// today, then Yesterday, the weekday within the week, and a short date.
enum DrawerTimestamp {
  /// A time's text depends only on its minute, today and the locale and
  /// calendar, so a row whose time was shown before costs one lookup: no
  /// calendar arithmetic and no key formatting (`DrawerListModel.build` asks
  /// for every listed session).
  private struct Key: Hashable {
    var minute: Int
    var today: TimeInterval
    var environment: Int
  }

  private static var texts: [Key: String] = [:]
  #if DEBUG
  /// Times worked out with the calendar, for `DrawerPerfGateTests`.
  static var formatted = 0
  #endif

  static func text(for date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .autoupdatingCurrent) -> String {
    Day(now: now, calendar: calendar, locale: locale).text(for: date)
  }

  /// Today, worked out once for a list of times (`DrawerListModel.build`).
  struct Day {
    let today: Date
    let calendar: Calendar
    let locale: Locale
    private let environment: Int

    init(now: Date, calendar: Calendar = .current, locale: Locale = .autoupdatingCurrent) {
      today = calendar.startOfDay(for: now)
      self.calendar = calendar
      self.locale = locale
      var hasher = Hasher()
      hasher.combine(locale.identifier)
      hasher.combine(locale == .autoupdatingCurrent ? Locale.current.hashValue : locale.hashValue)
      hasher.combine(calendar)
      hasher.combine(calendar.timeZone.identifier)
      environment = hasher.finalize()
    }

    func text(for date: Date) -> String {
      let key = Key(minute: Int(date.timeIntervalSince1970 / 60), today: today.timeIntervalSince1970, environment: environment)
      if let hit = texts[key] { return hit }
      #if DEBUG
      formatted += 1
      #endif
      let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: today).day ?? 0
      let text = uncachedText(for: date, today: today, days: days, calendar: calendar, locale: locale)
      if texts.count > 2_000 { texts.removeAll() }
      texts[key] = text
      return text
    }
  }

  private static func uncachedText(
    for date: Date,
    today: Date,
    days: Int,
    calendar: Calendar,
    locale: Locale
  ) -> String {
    func style(_ date: Date.FormatStyle.DateStyle, _ time: Date.FormatStyle.TimeStyle) -> Date.FormatStyle {
      Date.FormatStyle(date: date, time: time, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    }
    if days == 0, date >= today { return date.formatted(style(.omitted, .shortened)) }
    guard date < today else { return date.formatted(style(.numeric, .omitted)) }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: today), date >= yesterday {
      return String(localized: "Yesterday", locale: locale)
    }
    if let week = calendar.date(byAdding: .day, value: -6, to: today), date >= week {
      return date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).weekday(.wide))
    }
    return date.formatted(style(.numeric, .omitted))
  }
}

/// How far a sideways drag on the open drawer has slid the session rows,
/// uncovering their times. Only the rows read it, so a drag never
/// invalidates the drawer around them.
@MainActor @Observable
final class DrawerTimeReveal {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  /// The rows' slide; zero under Reduce Motion, where the times fade in place.
  var offset: CGFloat = 0
  /// The times' opacity.
  var progress: CGFloat = 0
  /// The furthest this drag reached, for `-lab-reveal-trace`.
  var peak: CGFloat = 0
  var peakProgress: CGFloat = 0

#if DEBUG || PERF
  static let isTraced = ProcessInfo.processInfo.arguments.contains("-lab-reveal-trace")
#else
  static let isTraced = false
#endif
  /// Between a time and the row it belongs to.
  nonisolated static let spacing: CGFloat = 8
  /// How far the card-edge fade's mask reaches before a row's leading edge,
  /// so the revealed time isn't masked off (`DrawerListSessionCell`).
  nonisolated static let fadeGutter: CGFloat = 160

  /// The rows follow the finger until the times are uncovered (`reach`),
  /// then rubber-band toward a little further.
  nonisolated static func offset(for translation: CGFloat, reach: CGFloat) -> CGFloat {
    guard translation > 0, reach > 0 else { return 0 }
    let followed = translation * 0.85
    guard followed > reach else { return followed }
    let limit = reach * 0.35
    let excess = followed - reach
    return reach + limit * (1 - 1 / (excess * 0.55 / limit + 1))
  }

  func update(_ phase: DrawerRevealPhase, reach: CGFloat, reducedMotion: Bool) {
    switch phase {
    case let .changed(translation):
      if translation <= 0, offset == 0, progress == 0 { return }
      if reducedMotion {
        offset = 0
        progress = min(max(translation / reach, 0), 1)
      } else {
        offset = Self.offset(for: translation, reach: reach)
        progress = min(offset / (reach * 0.8), 1)
      }
      peak = max(peak, offset)
      peakProgress = max(peakProgress, progress)
    case .began:
      peak = 0
      peakProgress = 0
    case .ended:
      // `DrawerListController` springs the rows back from where they are.
      offset = 0
      progress = 0
    }
  }
}

/// `-lab-reveal-trace`: the furthest the last reveal reached and where the
/// rows rest now, for UI tests.
#if DEBUG || PERF
struct DrawerRevealTrace: View {
  let reveal: DrawerTimeReveal

  var body: some View {
    Color.clear
      .frame(width: 1, height: 1)
      .accessibilityElement()
      .accessibilityIdentifier("drawer-time-reveal")
      .accessibilityValue(String(
        format: "peak=%.0f progress=%.2f offset=%.0f", reveal.peak, reveal.peakProgress, reveal.offset
      ))
  }
}
#endif

/// A drag on the open drawer that slides the rows to show their times.
enum DrawerRevealPhase: Equatable {
  case began
  case changed(CGFloat)
  case ended
}

/// Tracks whether a keyboard overlaps the screen so the drawer can replace
/// UIKit's bottom scroll-edge pocket—which `UIScrollView` clamps to the
/// keyboard's top edge, above `.safeAreaBar`, inverting the pocket mid-list—
/// with `DrawerFooterBackdrop` at the drawer's bottom while any keyboard is
/// on screen.
@MainActor @Observable
final class DrawerKeyboardMonitor {
  static let shared = DrawerKeyboardMonitor()

  private var isKeyboardVisible = false
  var isHoldingKeyboard = false
  var isKeyboardOnScreen: Bool { isKeyboardVisible || isHoldingKeyboard }
  private var hideGeneration = 0

  private init() {
    let center = NotificationCenter.default
    center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] notification in
      let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
      let screenHeight = (notification.object as? UIScreen)?.bounds.height
      MainActor.assumeIsolated { self?.update(endFrame: endFrame, screenHeight: screenHeight, didSettle: false) }
    }
    center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] notification in
      let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
      let screenHeight = (notification.object as? UIScreen)?.bounds.height
      MainActor.assumeIsolated { self?.update(endFrame: endFrame, screenHeight: screenHeight, didSettle: false) }
    }
    center.addObserver(forName: UIResponder.keyboardDidChangeFrameNotification, object: nil, queue: .main) { [weak self] notification in
      let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
      let screenHeight = (notification.object as? UIScreen)?.bounds.height
      MainActor.assumeIsolated { self?.update(endFrame: endFrame, screenHeight: screenHeight, didSettle: true) }
    }
    center.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.scheduleClear() }
    }
  }

  private func update(endFrame: CGRect?, screenHeight: CGFloat?, didSettle: Bool) {
    guard let endFrame else {
      if !didSettle {
        hideGeneration += 1
        isKeyboardVisible = true
      }
      return
    }
    let height = screenHeight
      ?? UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen.bounds.height }.first
      ?? 0
    let overlaps = endFrame.height > 0 && (height <= 0 || endFrame.minY < height - 1)
    if overlaps {
      hideGeneration += 1
      isKeyboardVisible = true
    } else if didSettle {
      scheduleClear()
    }
  }

  private func scheduleClear() {
    hideGeneration += 1
    let generation = hideGeneration
    DispatchQueue.main.async { [weak self] in
      guard let self, self.hideGeneration == generation else { return }
      self.isKeyboardVisible = false
    }
  }
}

/// `-lab-drawer-controls-trace`: where the drawer's New Session and Settings
/// have stood, for UI tests. `top` is the controls' resting top edge in the
/// drawer (the window's, unscaled by its depth), `highest` the highest it has
/// ever been laid out since launch, so a test can tell they never rose with
/// the keyboard, even for a frame.
#if DEBUG || PERF
@Observable
final class DrawerControlsTrace {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  static let isTraced = ProcessInfo.processInfo.arguments.contains("-lab-drawer-controls-trace")
  static let space = "drawer-controls-trace-space"
  var top: CGFloat = 0
  var bottom: CGFloat = 0
  var highest: CGFloat = .infinity

  func record(_ minY: CGFloat, maxY: CGFloat) {
    top = minY
    bottom = maxY
    highest = min(highest, minY)
  }
}

struct DrawerControlsTraceProbe: View {
  let trace: DrawerControlsTrace

  var body: some View {
    GeometryReader { proxy in
      let frame = proxy.frame(in: .named(DrawerControlsTrace.space))
      Color.clear
        .onChange(of: frame, initial: true) { _, rect in
          trace.record(rect.minY, maxY: rect.maxY)
        }
    }
  }
}

struct DrawerControlsTraceView: View {
  let trace: DrawerControlsTrace

  var body: some View {
    ZStack(alignment: .topLeading) {
      Color.clear
        .frame(width: 1, height: 1)
        .accessibilityElement()
        .accessibilityIdentifier("drawer-controls-trace")
        .accessibilityValue(String(format: "top=%.0f highest=%.0f", trace.top, trace.highest))
      DrawerBottomEdgeTraceInspector(trace: trace)
        .frame(width: 1, height: 1)
    }
  }
}

/// Publishes the drawer scroll view's public `bottomEdgeEffect.isHidden` and
/// `safeAreaInsets` alongside the footer's frame under `-lab-drawer-controls-trace`.
private struct DrawerBottomEdgeTraceInspector: UIViewRepresentable {
  let trace: DrawerControlsTrace

  func makeUIView(context: Context) -> InspectorView {
    let view = InspectorView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    view.trace = trace
    view.isUserInteractionEnabled = false
    view.isAccessibilityElement = true
    view.accessibilityIdentifier = "drawer-bottom-edge-trace"
    return view
  }

  func updateUIView(_ uiView: InspectorView, context: Context) {
    uiView.trace = trace
  }

  final class InspectorView: UIView {
    var trace: DrawerControlsTrace?

    override var accessibilityValue: String? {
      get { summary() }
      set {}
    }

    private func summary() -> String {
      guard let window else { return "no-window" }
      var root: UIView = self
      while let parent = root.superview, parent !== window {
        if String(describing: type(of: parent)).contains("HostingView") {
          root = parent
          break
        }
        root = parent
      }
      func findScrollView(_ view: UIView) -> UIScrollView? {
        if let scrollView = view as? UIScrollView { return scrollView }
        for subview in view.subviews {
          if let found = findScrollView(subview) { return found }
        }
        return nil
      }
      let kbOn = DrawerKeyboardMonitor.shared.isKeyboardOnScreen
      let top = Int((trace?.top ?? 0).rounded())
      let bottom = Int((trace?.bottom ?? 0).rounded())
      guard let scrollView = findScrollView(root) else {
        return "kbOn=\(kbOn) footer=\(top),\(bottom)"
      }
      let sa = scrollView.safeAreaInsets
      let saText = "\(Int(sa.top.rounded())),\(Int(sa.left.rounded())),\(Int(sa.bottom.rounded())),\(Int(sa.right.rounded()))"
      return "kbOn=\(kbOn) bHid=\(scrollView.bottomEdgeEffect.isHidden) sa=\(saText) footer=\(top),\(bottom)"
    }
  }
}
#endif
