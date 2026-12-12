import ComposableArchitecture
import SwiftUI
import UIKit

/// Multiple Windows on iPad (OC-512): what a window shows, restored with
/// the window by its `WindowGroup(for:)` value. The first window's value
/// stays nil; it restores as the app always has (`lastViewedSessionIDs`).
nonisolated struct SessionWindowTarget: Codable, Hashable, Sendable {
  var serverID: String
  var sessionID: String

  static let activityType = "ai.opencode.mobilecode.session-window"

  init(serverID: String, sessionID: String) {
    self.serverID = serverID
    self.sessionID = sessionID
  }

  /// A dragged drawer row or Open in New Window asks for a window with this.
  init?(activity: NSUserActivity) {
    guard activity.activityType == Self.activityType,
          let serverID = activity.userInfo?["serverID"] as? String,
          let sessionID = activity.userInfo?["sessionID"] as? String
    else { return nil }
    self.init(serverID: serverID, sessionID: sessionID)
  }

  var userActivity: NSUserActivity {
    let activity = NSUserActivity(activityType: Self.activityType)
    activity.userInfo = ["serverID": serverID, "sessionID": sessionID]
    activity.targetContentIdentifier = "session-window/\(sessionID)"
    activity.isEligibleForHandoff = false
    activity.isEligibleForSearch = false
    return activity
  }
}

/// Opens session windows; inert where the device has one window (iPhone).
nonisolated struct WindowsClient: Sendable {
  var isAvailable: @MainActor @Sendable () -> Bool
  var open: @MainActor @Sendable (SessionWindowTarget) -> Void
}

nonisolated extension WindowsClient: DependencyKey {
  static let liveValue = WindowsClient(
    isAvailable: { SceneWindows.isSupported },
    open: { SceneWindows.open($0) }
  )
  static let testValue = WindowsClient(isAvailable: { false }, open: { _ in })
}

nonisolated extension DependencyValues {
  var windows: WindowsClient {
    get { self[WindowsClient.self] }
    set { self[WindowsClient.self] = newValue }
  }
}

/// The scene side of windows. `UIApplicationSupportsMultipleScenes` is in
/// Info.plist, so an iPad can open further windows; `WindowRoster` decides
/// what each one shows. An iPhone has one window and none of this changes
/// it: every multi-window path checks `isSupported`.
@MainActor
enum SceneWindows {
  static var isSupported: Bool { UIApplication.shared.supportsMultipleScenes }

  static let roster = WindowRoster(multipleWindows: isSupported)
  static let appWideWork = AppWideWork(roster: roster)

  /// The session a new window was asked to show, from its connection
  /// options, until that window's root claims it.
  private static var pendingTargets: [SessionWindowTarget] = []
  private static var observers: [any NSObjectProtocol] = []
  /// The window whose store has the live call; a call starts in one window
  /// at a time.
  private static var callOwner: UUID?

  private static var windows: [WindowStore] { roster.members.compactMap { $0 as? WindowStore } }

  static func install() {
    guard observers.isEmpty else { return }
    MultipleWindows.noteLaunch()
    observe(UIScene.didDisconnectNotification) { if let scene = $0 { disconnected(scene) } }
    observe(UIScene.didActivateNotification) { _ in trackTouches() }
#if DEBUG
    if ProcessInfo.processInfo.environment["OPENCODE_LAB_DISCONNECT_ON_BACKGROUND"] == "1" {
      observe(UIScene.didEnterBackgroundNotification) { if let scene = $0 { labDisconnect(scene) } }
      observe(UIScene.willEnterForegroundNotification) { _ in LabWindowReset.shared.rebuildIfPending() }
    }
#endif
  }

  private static func observe(_ name: Notification.Name, _ body: @escaping @MainActor (UIScene?) -> Void) {
    observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
      let scene = note.object as? UIScene
      MainActor.assumeIsolated { body(scene) }
    })
  }

  // MARK: Roles

  fileprivate static func join(_ window: WindowStore) -> WindowRoster.Role {
    if window.roster === roster { detachGoneScenes() }
    let role = window.roster.join(window)
    AppLog.app.notice("Window joined role=\(String(describing: role)) windows=\(window.roster.members.count)")
    return role
  }

  /// A window's view is in `scene`. State already there for that scene is
  /// stale (a reload), so this window takes over from it.
  fileprivate static func attached(_ window: WindowStore, to scene: UIWindowScene) {
    let stale = windows.filter { $0 !== window && $0.scene === scene }
    window.scene = scene
    window.sceneWindow.scene = scene
    roster.attached(window, replacing: stale)
    if isSupported { addTracker(to: scene) }
  }

  private static func disconnected(_ scene: UIScene) {
    for window in windows where window.scene === scene {
      AppLog.app.notice("Window scene disconnected role=\(String(describing: window.role))")
      roster.detached(window)
    }
  }

  /// Disconnections the notification may have missed: a window whose scene
  /// is no longer connected (or is gone) holds no role.
  private static func detachGoneScenes() {
    let connected = UIApplication.shared.connectedScenes
    for window in windows where window.wasAttached {
      if let scene = window.scene, connected.contains(scene) { continue }
      roster.detached(window)
    }
  }

  /// Does `window` (a store's `SceneWindow`) do the app-wide work? Every
  /// store does while no window owns it.
  static func ownsAppWideWork(_ window: SceneWindow) -> Bool {
    guard let owner = roster.appWideOwner as? WindowStore else { return true }
    return owner.sceneWindow === window
  }

  // MARK: The window in use

  /// On iPad every window notes touches, so window-dependent services use
  /// the window in use (`ActiveScene`). An iPhone tracks none.
  private static func trackTouches() {
    guard isSupported else { return }
    for case let scene as UIWindowScene in UIApplication.shared.connectedScenes { addTracker(to: scene) }
  }

  private static func addTracker(to scene: UIWindowScene) {
    for window in scene.windows where !(window.gestureRecognizers ?? []).contains(where: { $0 is ActiveSceneTracker }) {
      window.addGestureRecognizer(ActiveSceneTracker())
    }
  }

  // MARK: Routing

  /// Where a notification tap goes: the connected window already showing
  /// that session, else the connected window in use if it is on that
  /// server, else the store doing the app-wide work (with one window,
  /// always the first). A closed window's kept state never gets it.
  static func store(for destination: NotificationDestination, primary: StoreOf<AppFeature>) -> StoreOf<AppFeature> {
    store(for: destination, roster: roster, work: appWideWork, active: ActiveScene.current) ?? primary
  }

  static func store(
    for destination: NotificationDestination,
    roster: WindowRoster,
    work: AppWideWork,
    active: UIWindowScene?
  ) -> StoreOf<AppFeature>? {
    let owner = work.store ?? (roster.appWideOwner as? WindowStore)?.store
    guard roster.multipleWindows else { return owner }
    let onServer = roster.connectedMembers.compactMap { $0 as? WindowStore }.filter {
      $0.store?.home?.server.persistenceID == destination.serverKey
    }
    if let showing = onServer.first(where: { $0.store?.home?.sessionDetail?.session?.id == destination.sessionID })?.store {
      return showing
    }
    if let active, let inUse = onServer.first(where: { $0.scene === active })?.store {
      return inUse
    }
    return owner
  }

  static func callIsElsewhere(_ window: SceneWindow) -> Bool {
    guard let callOwner else { return false }
    return callOwner != window.id
  }

  static func noteCall(_ window: SceneWindow, active: Bool) {
    if active {
      if callOwner == nil { callOwner = window.id }
    } else if callOwner == window.id {
      callOwner = nil
    }
  }

  /// `NotificationAppDelegate.application(_:configurationForConnecting:options:)`.
  static func noteConnecting(_ activities: Set<NSUserActivity>) {
    guard isSupported else { return }
    pendingTargets += activities.compactMap(SessionWindowTarget.init(activity:))
  }

  static func open(_ target: SessionWindowTarget) {
    guard isSupported else { return }
    let options = UIWindowScene.ActivationRequestOptions()
    options.placement = UIWindowSceneStandardPlacement()
    UIApplication.shared.requestSceneSessionActivation(nil, userActivity: target.userActivity, options: options) { error in
      AppLog.app.error("Couldn’t open a window: \(OpenCodeClient.logDescription(error))")
    }
  }

  fileprivate static func takePendingTarget() -> SessionWindowTarget? {
    pendingTargets.isEmpty ? nil : pendingTargets.removeFirst()
  }

#if DEBUG
  /// Lab (`OPENCODE_LAB_DISCONNECT_ON_BACKGROUND=1`): a scene that goes to
  /// the background is disconnected while its window state is kept alive,
  /// the case where the system reclaims a scene and SwiftUI keeps its state.
  /// iOS won't destroy an iPhone's only scene (`UISceneErrorDomain` 0), so
  /// there it's marked gone as the notification would, and SwiftUI builds
  /// new window state when the app comes back.
  private static var labRetained: [WindowStore] = []

  private static func labDisconnect(_ scene: UIScene) {
    labRetained += windows.filter { $0.scene === scene }
    AppLog.app.notice("Lab: disconnecting a background scene, keeping its window state")
    guard isSupported else {
      disconnected(scene)
      LabWindowReset.shared.pending = true
      return
    }
    UIApplication.shared.requestSceneSessionDestruction(scene.session, options: nil) { error in
      AppLog.app.error("Lab: couldn’t disconnect the scene: \(OpenCodeClient.logDescription(error))")
    }
  }
#endif
}

/// One window's part: its role (`WindowRoster`) and the store it shows. The
/// primary shows `OpenCodeApp.store`; a secondary (iPad) makes its own.
/// Resolved on first use, then changed only by the roster: SwiftUI builds
/// and throws away `@State` initial values on every view update.
@MainActor
@Observable
final class WindowStore: WindowRosterMember {
  @ObservationIgnored private(set) var role: WindowRoster.Role?
  @ObservationIgnored private(set) var store: StoreOf<AppFeature>?
  /// The session the window was opened on, until its Home shows it.
  @ObservationIgnored var pendingTarget: SessionWindowTarget?
  /// This window's identity for its store's reducers: the primary's store
  /// uses the app's (`SceneWindow.liveValue`).
  @ObservationIgnored private(set) var sceneWindow = SceneWindow()
  @ObservationIgnored weak var scene: UIWindowScene? {
    didSet { if scene != nil { wasAttached = true } }
  }
  @ObservationIgnored private(set) var wasAttached = false
  @ObservationIgnored private var primaryStore: StoreOf<AppFeature>?
  @ObservationIgnored private var restoredTarget: SessionWindowTarget?
  @ObservationIgnored let roster: WindowRoster
  @ObservationIgnored private let appWideWork: AppWideWork
  @ObservationIgnored private let makeStore: @MainActor (SessionWindowTarget?, SceneWindow) -> StoreOf<AppFeature>
  /// Bumped after the roster changes the window, so its root redraws.
  private var revision = 0

  init(
    roster: WindowRoster = SceneWindows.roster,
    appWideWork: AppWideWork = SceneWindows.appWideWork,
    makeStore: @escaping @MainActor (SessionWindowTarget?, SceneWindow) -> StoreOf<AppFeature> = WindowStore.secondaryStore
  ) {
    self.roster = roster
    self.appWideWork = appWideWork
    self.makeStore = makeStore
  }

  static func secondaryStore(target: SessionWindowTarget?, window: SceneWindow) -> StoreOf<AppFeature> {
    Store(initialState: AppFeature.State(window: target)) {
      WindowAppFeature()
    } withDependencies: {
      $0.sceneWindow = window
      $0.openURL = .activeScene
    }
  }

  /// iPad: the window's value follows the session it shows. An iPhone's one
  /// window is the app exactly as it was.
  var follows: Bool { roster.multipleWindows }

  func resolve(target: SessionWindowTarget?, primary: StoreOf<AppFeature>) -> StoreOf<AppFeature> {
    _ = revision
    if role == nil {
      primaryStore = primary
      // Restored with a session, or opened by a drag or Open in New Window.
      restoredTarget = roster.multipleWindows ? target ?? SceneWindows.takePendingTarget() : nil
      apply(SceneWindows.join(self))
    }
    return store ?? primary
  }

  func rosterAssigned(_ role: WindowRoster.Role) {
    AppLog.app.notice("Window role=\(String(describing: role))")
    apply(role)
    redraw()
  }

  func rosterOwnsAppWideWork(_ owns: Bool) {
    if owns { AppLog.app.notice("Window took the app-wide work role=\(String(describing: role))") }
  }

  private func apply(_ role: WindowRoster.Role) {
    self.role = role
    let before = sceneWindow
    switch role {
    case .primary:
      if store !== primaryStore {
        store = primaryStore
        pendingTarget = restoredTarget
      }
      sceneWindow = SceneWindow.liveValue
    case .secondary:
      if store == nil || store === primaryStore {
        let window = SceneWindow()
        sceneWindow = window
        store = makeStore(restoredTarget, window)
        pendingTarget = restoredTarget
      }
    }
    if before !== sceneWindow, before !== SceneWindow.liveValue {
      SceneWindows.noteCall(before, active: false)
    }
    if let scene { sceneWindow.scene = scene }
    // The owner may show another store now.
    appWideWork.sync()
  }

  private func redraw() {
    DispatchQueue.main.async { [weak self] in self?.revision += 1 }
  }

  isolated deinit {
    if sceneWindow !== SceneWindow.liveValue { SceneWindows.noteCall(sceneWindow, active: false) }
    roster.left()
  }
}

/// Runs the app-wide tasks (draining the system action inbox, consuming
/// waiting shares) in the store of the window that owns them, the one place
/// that starts them. It moves at once, inside every roster change and store
/// swap, so while any scene is connected the owner's store is listening. It
/// follows the store, not the window: a window's state replaced in its scene
/// (a reload) hands over the primary store and the work carries on there
/// untouched; a closed primary hands it to a surviving window's store, and a
/// reopened one takes it back. Not tied to a view, so no view going away
/// strands it. With no owner (the only window's scene went) the work stays
/// where it is, so intents that run in the background are still handled.
@MainActor
final class AppWideWork {
  private let roster: WindowRoster
  /// The store listening to the inbox.
  private(set) weak var store: StoreOf<AppFeature>?
  private var task: StoreTask?

  init(roster: WindowRoster) {
    self.roster = roster
    roster.onSettle = { [weak self] in self?.sync() }
  }

  func sync() {
    guard let owner = (roster.appWideOwner as? WindowStore)?.store, owner !== store else { return }
    task?.cancel()
    store = owner
    AppLog.app.notice("App-wide work moved windows=\(self.roster.members.count)")
    // The inbox has one listener; this takes it from the store before.
    task = owner.send(.systemActionsTask)
    owner.send(.pendingSharesRequested)
  }
}

/// Each window's root: shows its store and, for a further window, keeps its
/// restorable value on the session it shows.
struct WindowRoot<Content: View>: View {
  @Binding var target: SessionWindowTarget?
  let primary: StoreOf<AppFeature>
  @ViewBuilder let content: (StoreOf<AppFeature>) -> Content
  @State private var window = WindowStore()

  var body: some View {
    let store = window.resolve(target: target, primary: primary)
    content(store)
      // Links, Spotlight and notifications go to a window that's open
      // rather than making a new one.
      .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
      .modifier(SessionWindowFollow(isActive: window.follows, store: store, window: window, target: $target))
      // Tells the roster which scene the window is in.
      .background { WindowSceneProbe(window: window) }
  }
}

/// On iPad, a window's value follows the session it shows, so the window
/// comes back on it after a relaunch.
private struct SessionWindowFollow: ViewModifier {
  let isActive: Bool
  let store: StoreOf<AppFeature>
  let window: WindowStore
  @Binding var target: SessionWindowTarget?

  private var shown: SessionWindowTarget? {
    guard let home = store.home, let id = home.sessionDetail?.session?.id else { return nil }
    return SessionWindowTarget(serverID: home.server.persistenceID, sessionID: id)
  }

  func body(content: Content) -> some View {
    if isActive {
      content
        .onChange(of: shown, initial: true) { _, shown in
          if let shown, shown != target { target = shown }
          if shown?.sessionID == window.pendingTarget?.sessionID { window.pendingTarget = nil }
        }
        // A session the cached list didn't have opens once Home is up.
        .task(id: store.home?.snapshotLoaded == true) {
          guard let pending = window.pendingTarget, store.home?.snapshotLoaded == true,
                store.home?.server.persistenceID == pending.serverID else { return }
          window.pendingTarget = nil
          store.send(.home(.sessionTapped(pending.sessionID)))
        }
        .onContinueUserActivity(SessionWindowTarget.activityType) { activity in
          guard let next = SessionWindowTarget(activity: activity), next != shown else { return }
          store.send(.home(.sessionTapped(next.sessionID)))
        }
    } else {
      content
    }
  }
}

/// Reports the scene a window's view is in to `SceneWindows`.
private struct WindowSceneProbe: UIViewRepresentable {
  let window: WindowStore

  func makeUIView(context: Context) -> ProbeView {
    let view = ProbeView()
    view.isUserInteractionEnabled = false
    view.windowStore = window
    return view
  }

  func updateUIView(_ uiView: ProbeView, context: Context) {
    uiView.windowStore = window
  }

  final class ProbeView: UIView {
    weak var windowStore: WindowStore?

    override func didMoveToWindow() {
      super.didMoveToWindow()
      guard let scene = window?.windowScene, let windowStore else { return }
      SceneWindows.attached(windowStore, to: scene)
    }
  }
}

#if DEBUG
/// Lab: makes SwiftUI build a window's root state again (see
/// `SceneWindows.labDisconnect`).
@MainActor
@Observable
private final class LabWindowReset {
  fileprivate static let shared = LabWindowReset()
  @ObservationIgnored var pending = false
  private(set) var generation = 0

  func rebuildIfPending() {
    guard pending else { return }
    pending = false
    generation += 1
  }
}

private struct LabWindowResetModifier: ViewModifier {
  let reset: LabWindowReset

  func body(content: Content) -> some View {
    content.id(reset.generation)
  }
}
#endif

extension View {
  /// Debug builds: the lab can rebuild the window's root state.
  func labResettableWindow() -> some View {
#if DEBUG
    modifier(LabWindowResetModifier(reset: .shared))
#else
    self
#endif
  }
}
