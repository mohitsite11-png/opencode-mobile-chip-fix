import ComposableArchitecture
import Foundation

/// What’s New: a drawer row while some feature is unseen, the page it pushes
/// (like Settings), and Settings’ switch for the row. Smaller changes never
/// bring the row back. What’s new stays marked while you read; it’s seen once
/// the page you read it on closes.
@Reducer
struct WhatsNewFeature {
  @ObservableState
  struct State: Equatable {
    var entries: [WhatsNewEntry]
    @Shared(.whatsNewSeenIDs) var seenIDs: Set<String>
    @Shared(.whatsNewButtonEnabled) var isButtonEnabled: Bool
    /// The drawer’s row opened the page, over the drawer like Settings.
    var isPresented = false
    /// The list appeared since the page last closed; closing marks it seen.
    var wasViewed = false
    /// A Settings page pushed on What’s New’s stack, over the entry’s page
    /// whose action asked for it: an `open` action, or Voice’s settings for a
    /// call before Voice is set up.
    var settingsPage: SettingsPage?

    init(entries: [WhatsNewEntry] = WhatsNewEntry.all) {
#if DEBUG || PERF
      WhatsNewFeature.applyLabLaunchState()
#endif
      self.entries = entries
    }

    var features: [WhatsNewEntry] { entries.filter { $0.kind == .feature && $0.audience == .everyone } }
    var developerFeatures: [WhatsNewEntry] { entries.filter { $0.kind == .feature && $0.audience == .developer } }
    var smallerChanges: [WhatsNewEntry] { entries.filter { $0.kind == .smaller } }
    var unseenFeatures: [WhatsNewEntry] { features.filter { !seenIDs.contains($0.id) } }
    /// Read on every drawer build: stops at the first unseen feature,
    /// usually the newest, without copying the list.
    var showsButton: Bool {
      guard isButtonEnabled else { return false }
      let seen = seenIDs
      return entries.contains { $0.kind == .feature && $0.audience == .everyone && !seen.contains($0.id) }
    }

    /// A feature that came since the page was last read.
    func isNew(_ entry: WhatsNewEntry) -> Bool {
      entry.kind == .feature && !seenIDs.contains(entry.id)
    }

    func markAllSeen() {
      let ids = Set(entries.map(\.id))
      guard !ids.isSubset(of: seenIDs) else { return }
      $seenIDs.withLock { $0.formUnion(ids) }
    }
  }

  enum Action: BindableAction, Equatable {
    case binding(BindingAction<State>)
    case buttonTapped
    case hideTapped
    case buttonEnabledChanged(Bool)
    /// The list appeared, opened from the drawer or in Settings.
    case viewed
    /// The page it was read on closed (Home’s overlay left the screen).
    case closed
    /// The action on an entry’s page, by the entry’s ID. A Settings page
    /// pushes over that page; Home takes the rest to a session.
    case tryTapped(WhatsNewEntry.Destination, from: String)
    /// The pushed Settings page went back.
    case settingsPageClosed
  }

  struct SettingsPage: Equatable {
    let destination: WhatsNewEntry.SettingsDestination
    /// The entry whose page it pushes over.
    let entryID: String
  }

  var body: some Reducer<State, Action> {
    BindingReducer()
    Reduce { state, action in
      switch action {
      case .binding:
        return .none
      case .buttonTapped:
        state.isPresented = true
        return .none
      case .hideTapped:
        state.$isButtonEnabled.withLock { $0 = false }
        return .none
      case let .buttonEnabledChanged(enabled):
        state.$isButtonEnabled.withLock { $0 = enabled }
        return .none
      case .viewed:
        state.wasViewed = true
        return .none
      case .closed:
        state.isPresented = false
        state.settingsPage = nil
        if state.wasViewed { state.markAllSeen() }
        state.wasViewed = false
        return .none
      case let .tryTapped(.open(destination), entryID):
        state.settingsPage = SettingsPage(destination: destination, entryID: entryID)
        return .none
      case .tryTapped:
        return .none
      case .settingsPageClosed:
        state.settingsPage = nil
        return .none
      }
    }
  }

#if DEBUG || PERF
  /// UI tests launch with every entry seen so other suites' drawers stay as
  /// they were; `OPENCODE_LAB_WHATS_NEW=unseen` launches with all of them new.
  private static let labLaunchState: Void = {
    let environment = ProcessInfo.processInfo.environment
    guard environment["OPENCODE_LAB_SERVER_URL"] != nil else { return }
    @Shared(.whatsNewSeenIDs) var seenIDs
    @Shared(.whatsNewButtonEnabled) var isButtonEnabled
    let unseen = environment["OPENCODE_LAB_WHATS_NEW"] == "unseen"
    $seenIDs.withLock { $0 = unseen ? [] : Set(WhatsNewEntry.all.map(\.id)) }
    $isButtonEnabled.withLock { $0 = true }
  }()

  static func applyLabLaunchState() { labLaunchState }
#endif
}

extension SharedKey where Self == FileStorageKey<Set<String>>.Default {
  /// What’s New entries already shown, by ID.
  static var whatsNewSeenIDs: Self {
    Self[.fileStorage(.documentsDirectory.appending(component: "whats-new-seen.json")), default: []]
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// Settings → What’s New → Show in Drawer. Hiding the row turns it off.
  static var whatsNewButtonEnabled: Self {
    Self[.appStorage("whats-new-button-enabled"), default: true]
  }
}

/// What’s New on screen, or read, as one Home replaces another (a server
/// switched or added from its server page, a reconnect, leaving Home): a new
/// Home that keeps the push up keeps the page as it was, and otherwise what
/// was read is marked seen, as closing the page would have.
struct WhatsNewAcrossHomes<Base: Reducer>: Reducer where Base.State == AppFeature.State, Base.Action == AppFeature.Action {
  let base: Base

  func reduce(into state: inout AppFeature.State, action: AppFeature.Action) -> Effect<AppFeature.Action> {
    let before = state.home?.whatsNew
    let effect = base.reduce(into: &state, action: action)
    guard let before, before.isPresented || before.wasViewed else { return effect }
    // Closing the page settles it itself.
    if case .home(.whatsNew(.closed)) = action { return effect }
    let after = state.home?.whatsNew
    guard after.map({ !$0.isPresented && !$0.wasViewed }) ?? true else { return effect }
    if state.home?.isSettingsShown == true {
      state.home?.whatsNew.isPresented = before.isPresented
      state.home?.whatsNew.wasViewed = before.wasViewed
    } else {
      before.markAllSeen()
    }
    return effect
  }
}

extension Reducer where State == AppFeature.State, Action == AppFeature.Action {
  /// See `WhatsNewAcrossHomes`.
  func keepingWhatsNewAcrossHomes() -> WhatsNewAcrossHomes<Self> { WhatsNewAcrossHomes(base: self) }
}
