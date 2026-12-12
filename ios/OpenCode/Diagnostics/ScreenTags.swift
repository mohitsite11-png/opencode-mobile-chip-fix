#if !APP_STORE
import ScrawlKit
#endif
import Sharing
import SwiftUI

#if APP_STORE
/// The App Store build has no recorder (docs/releasing.md#app-store-build):
/// screens still name themselves, for the voice screenshot's summary only.
extension View {
  func screenName(_ name: String) -> some View {
    modifier(VisibleScreenTag(name: name))
  }

  func screenContext(_ key: String, _ value: String?) -> some View { self }
}

private struct VisibleScreenTag: ViewModifier {
  let name: String
  @State private var token = UUID()

  func body(content: Content) -> some View {
    content
      .onAppear { VisibleScreen.set(name, token: token, promote: true) }
      .onChange(of: name) { _, name in VisibleScreen.set(name, token: token, promote: false) }
      .onDisappear { VisibleScreen.set(nil, token: token, promote: false) }
  }
}
#else
/// What Scrawl recordings say about where they were made: the screen on top
/// (`.screenName`) and a few app values (`.scrawlAppContext`). ScrawlKit sends
/// them only from a paired device. Never message text, session titles,
/// addresses, credentials, or pairing codes: screens are fixed names, and
/// sessions go by ID.
extension View {
  /// Names this screen in Scrawl recordings while it's visible; the most
  /// recently shown one wins. Playgrounds name themselves, so the real
  /// screens they host stay quiet.
  func screenName(_ name: String) -> some View {
    modifier(ScrawlScreenTag(name: name))
  }

  /// A context value for Scrawl recordings while this view is visible (nil
  /// leaves it to enclosing views). Quiet inside playgrounds, like
  /// `screenName`.
  func screenContext(_ key: String, _ value: String?) -> some View {
    modifier(ScrawlContextTag(key: key, value: value))
  }

  /// App-wide values: Developer Mode and the experiments turned on.
  func scrawlAppContext() -> some View {
    modifier(ScrawlAppContext())
  }
}

#endif

/// The screen `.screenName` names on top now, as Scrawl sees it, for the
/// voice delegator's screenshots: the most recently shown one still visible.
@MainActor
enum VisibleScreen {
  private static var screens: [(token: UUID, name: String)] = []

  static var current: String? { screens.last?.name }

  static func set(_ name: String?, token: UUID, promote: Bool) {
    let index = screens.firstIndex { $0.token == token }
    guard let name else {
      if let index { screens.remove(at: index) }
      return
    }
    if let index, !promote {
      screens[index].name = name
    } else {
      if let index { screens.remove(at: index) }
      screens.append((token, name))
    }
  }
}

#if !APP_STORE
private struct ScrawlScreenTag: ViewModifier {
  let name: String
  @Environment(\.isTuningPlayground) private var isTuningPlayground
  @State private var token = UUID()

  func body(content: Content) -> some View {
    if isTuningPlayground {
      content
    } else {
      content.scrawlScreen(name)
        .onAppear { VisibleScreen.set(name, token: token, promote: true) }
        .onChange(of: name) { _, name in VisibleScreen.set(name, token: token, promote: false) }
        .onDisappear { VisibleScreen.set(nil, token: token, promote: false) }
    }
  }
}

private struct ScrawlContextTag: ViewModifier {
  let key: String
  let value: String?
  @Environment(\.isTuningPlayground) private var isTuningPlayground

  func body(content: Content) -> some View {
    if isTuningPlayground {
      content
    } else {
      content.scrawlContext(key, value)
    }
  }
}

private struct ScrawlAppContext: ViewModifier {
  @Shared(.developerMode) private var developerMode = false
  private let experiments = ExperimentalFeature.allCases.map { feature in
    (feature, Shared(.experimental(feature)))
  }

  func body(content: Content) -> some View {
    let enabled = experiments
      .filter { feature, stored in feature.isActive(stored.wrappedValue) }
      .map(\.0.rawValue)
      .joined(separator: ",")
    content
      .scrawlContext("developerMode", developerMode ? "on" : "off")
      .scrawlContext("experiments", enabled.isEmpty ? nil : enabled)
  }
}
#endif
