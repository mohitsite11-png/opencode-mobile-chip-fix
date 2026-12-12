import ComposableArchitecture
#if DEBUG && canImport(HotReloadUI)
import HotReloadUI
#endif
import Metal
#if !APP_STORE
import ScrawlKit
#endif
import Sharing
import SwiftUI
import UIKit

@main
struct OpenCodeApp: App {
  @UIApplicationDelegateAdaptor(NotificationAppDelegate.self) private var appDelegate
  @Environment(\.scenePhase) private var scenePhase
  @Dependency(\.voiceCallLog) private var voiceCallLog

  static let store: StoreOf<AppFeature> = {
    LabMarks.mark("app_launch")
    PerfTimeline.appLaunched()
#if !APP_STORE
    Scrawl.shared.microphoneFailureObserver = { failure in
      AppLog.app.error("Scrawl microphone operation=\(failure.operation) code=\(failure.code)")
    }
    if PerfTimeline.isEnabled {
      Scrawl.shared.startupObserver = { event in
        AppLog.perf.info("Scrawl startup stage=\(event.stage) ms=\(event.milliseconds) main=\(event.onMainThread)")
      }
    }
#endif
#if PERF
    PerfFrameSampler.startIfRequested()
#endif
#if DEBUG
    OpenCodeApp.forgetLabServersIfRequested()
    let store = Store(initialState: AppFeature.State()) {
      WindowAppFeature(base: LabTapAuditReducer(base: AppFeature()))
    }
#else
    let store = Store(initialState: AppFeature.State()) { WindowAppFeature(base: AppFeature()) }
#endif
    LabMarks.mark("app_store_ready")
    return store
  }()

  init() {
    // The transcript cache (up to 16 sessions, 4 MB) decodes off the main
    // thread while UIKit connects the scene; the store's first read takes it.
    if !isTesting {
      @Dependency(\.transcriptCachePersistence) var transcriptCache
      transcriptCache.prefetch()
    }
    if !isTesting {
      let device = ProblemReportDevice.current
      AppLog.app.notice("Launch: \(AppVersion.current.label), \(device.distribution), \(device.model), \(device.system)")
    }
    Task { await VoiceLiveActivityClient.liveValue.endAll() }
    Task { await DictationLiveActivityClient.liveValue.endAll() }
    Task { await SessionLiveActivityClient.liveValue.endAll() }
    if !isTesting {
      Task.detached(priority: .utility) { await VoiceCallLogClient.liveValue.recoverInterrupted() }
      // The shapes images were read at before, off the main thread so the
      // first transcript's images open at their own shape without a file read
      // in a view body.
      AgentImageSizeCache.live.warm()
      // Metal's first device is slow to make (it loads its driver), and would
      // otherwise be made on the main thread when the drawer's Catch Up row
      // first draws, usually mid-scroll. Made here, once, off the main thread.
      Task.detached(priority: .utility) { _ = MTLCreateSystemDefaultDevice() }
    }
    _ = DrawerKeyboardMonitor.shared
    SceneWindows.install()
    AlertTextFields.install()
    if !isTesting {
      MetricKitClient.liveValue.start()
      SessionNotifications.shared.onOpen = { destination in
        SceneWindows.store(for: destination, primary: Self.store).send(.notificationOpened(destination))
      }
#if !APP_STORE
      TuningOverlay.shared.start()
      TouchProbe.startIfEnabled()
#endif
    }
#if DEBUG
    Self.installLabPasteboardImageIfRequested()
    Self.installLabPasteboardTextIfRequested()
    Self.resetLabModelPreferencesIfRequested()
    LabVoiceKeys.seed(ProcessInfo.processInfo.environment)
    AnimationTimeScale.installLabHooksIfRequested()
    LabTapAuditTrace.start()
#endif
  }

#if DEBUG
  /// UI-test-only: `-lab-reset-model-preferences` starts a lab launch with no
  /// favorite, recent, or hidden models, before anything reads them.
  private static func resetLabModelPreferencesIfRequested() {
    let process = ProcessInfo.processInfo
    guard process.arguments.contains("-lab-reset-model-preferences"),
          process.environment["OPENCODE_LAB_SERVER_URL"] != nil else { return }
    for name in ["favorite-models.json", "recent-models.json", "model-visibility.json"] {
      try? FileManager.default.removeItem(at: URL.documentsDirectory.appending(component: name))
    }
  }

  /// UI-test-only: `OPENCODE_LAB_FRESH_INSTALL=1` opens onboarding as on a
  /// new install. Lab launches leave their server in the simulator's keychain,
  /// which would otherwise skip onboarding. Runs before the store reads it.
  private static func forgetLabServersIfRequested() {
    guard ProcessInfo.processInfo.environment["OPENCODE_LAB_FRESH_INSTALL"] == "1" else { return }
    @Shared(.savedServer) var savedServer
    @Shared(.savedServers) var savedServers
    $savedServer.withLock { $0 = nil }
    $savedServers.withLock { $0 = [] }
  }

  /// UI-test-only bridge: the XCTest runner and app do not share a pasteboard
  /// process, so seed one only for an explicitly identified lab launch.
  private static func installLabPasteboardImageIfRequested() {
    let process = ProcessInfo.processInfo
    guard process.arguments.contains("-lab-pasteboard-image"),
          process.environment["OPENCODE_LAB_SERVER_URL"] != nil else { return }
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16))
    UIPasteboard.general.image = renderer.image { context in
      UIColor.systemIndigo.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
      UIColor.white.setFill()
      context.fill(CGRect(x: 4, y: 4, width: 8, height: 8))
    }
  }

  /// `-lab-pasteboard-text log` seeds a 40-line crash log (a card when
  /// pasted); `big` 5 MB on one line; `lines` 25,000 lines; `paragraph` a
  /// long single paragraph that pastes inline.
  private static func installLabPasteboardTextIfRequested() {
    guard ProcessInfo.processInfo.environment["OPENCODE_LAB_SERVER_URL"] != nil,
          let kind = UserDefaults.standard.string(forKey: "lab-pasteboard-text") else { return }
    switch kind {
    case "log":
      UIPasteboard.general.string = (0..<40).map { index in
        index == 0
          ? "Fatal error: Index out of range in UploadQueue.drain()"
          : "\(index)  UploadLab  0x\(String(0x100f0_0000 + index * 0x2c, radix: 16))  UploadQueue.drain(batch:) + \(index * 12)"
      }.joined(separator: "\n")
    case "big":
      // 5 MB on one line, as a minified bundle or a base64 blob pastes.
      UIPasteboard.general.string = "Fatal error: minified bundle " + String(repeating: "0123456789abcdef", count: 5 * 1024 * 1024 / 16)
    case "lines":
      UIPasteboard.general.string = (0..<25_000).map { "\($0)  UploadQueue.drain(batch:) retrying upload" }.joined(separator: "\n")
    case "paragraph":
      UIPasteboard.general.string = String(repeating: "When I pick three photos and send while the agent is still working, the first one uploads but the others wait at zero percent until I leave the app and come back. ", count: 5)
        .trimmingCharacters(in: .whitespaces)
    default:
      break
    }
  }
#endif

  var body: some Scene {
    // Each window's value is the session it shows (Multiple Windows on
    // iPad); the first window's is nil and it shows `store`.
    WindowGroup(for: SessionWindowTarget.self) { $target in
      WindowRoot(target: $target, primary: Self.store) { store in
#if DEBUG && canImport(HotReloadUI)
        AppView(store: store).task { HotReloadRuntime.start() }
#else
        AppView(store: store)
#endif
      }
      .labResettableWindow()
#if !APP_STORE
      // Inert until paired; also handles its own `opencode-ios://scrawl?…` setup links.
      .scrawl()
      .scrawlAppContext()
#endif
#if DEBUG
      .modifier(InjectionRedraw())
      .preferredColorScheme(labColorScheme)
      .transformEnvironment(\._accessibilityReduceMotion) { if labReducesMotion { $0 = true } }
#endif
    }
    .onChange(of: scenePhase) { _, phase in
      guard phase == .background else { return }
      let voiceCallLog = voiceCallLog
      Task { await voiceCallLog.persistOpenCalls() }
    }
  }

#if DEBUG
  @Shared(.appearanceColorScheme) private var appearanceColorScheme = .system

  private var labColorScheme: ColorScheme? {
    let _ = appearanceColorScheme
    return ColorScheme(ThemePalette.effectiveUserInterfaceStyle(for: ThemePalette.currentColorScheme))
  }

  private var labReducesMotion: Bool { OpenCodeLab.reducesMotion }
#endif
}

#if DEBUG
/// Devbox lanes inject InjectionLite into Debug builds (`scripts/lane`). It swaps
/// in recompiled code and posts this notification, but SwiftUI doesn't re-run
/// bodies by itself, so rebuild the view tree. Store state lives outside the
/// views and survives; view-local `@State` resets. Inert without InjectionLite.
private struct InjectionRedraw: ViewModifier {
  @State private var generation = 0

  func body(content: Content) -> some View {
    content
      .id(generation)
      .onReceive(NotificationCenter.default.publisher(for: Notification.Name("INJECTION_BUNDLE_NOTIFICATION"))) { _ in
        generation += 1
      }
  }
}

enum OpenCodeLab {
  /// `-lab-reduce-motion YES`: UI tests can't switch the system setting.
  static var reducesMotion: Bool {
    ProcessInfo.processInfo.environment["OPENCODE_LAB_SERVER_URL"] != nil && UserDefaults.standard.bool(forKey: "lab-reduce-motion")
  }

  /// `-lab-increase-contrast YES`: UI tests can't switch the system setting.
  static var increasesContrast: Bool {
    ProcessInfo.processInfo.environment["OPENCODE_LAB_SERVER_URL"] != nil && UserDefaults.standard.bool(forKey: "lab-increase-contrast")
  }
}
#endif

#if DEBUG
/// `OPENCODE_LAB_OPENAI_KEY` / `OPENCODE_LAB_XAI_KEY` (`NONE` or empty clears):
/// seeded at launch so the first frame of every Voice view already sees them.
enum LabVoiceKeys {
  static func seed(_ environment: [String: String]) {
    @Shared(.openAIAPIKey) var openAI: String?
    @Shared(.xaiAPIKey) var xAI: String?
    if let next = value(environment["OPENCODE_LAB_OPENAI_KEY"]), openAI != next { $openAI.withLock { $0 = next } }
    if let next = value(environment["OPENCODE_LAB_XAI_KEY"]), xAI != next { $xAI.withLock { $0 = next } }
  }

  private static func value(_ raw: String?) -> String?? {
    raw.map { $0.isEmpty || $0 == "NONE" ? nil : $0 }
  }
}
#endif
