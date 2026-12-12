import Dependencies
import Foundation
import UIKit

/// What the app showed when the voice delegator took a screenshot
/// (`capture_app_screenshot`, Developer Mode only), sent with it so the
/// session can tell what the user meant. Names, flags and counts only: never
/// a server address, credentials, pairing codes, or message or draft text.
nonisolated struct VoiceAppState: Codable, Equatable, Sendable {
  /// The screen's name (`.screenName`), at the capture.
  var screen: String?
  /// The server's friendly name, never its address.
  var server: String
  var session: Session
  var appVersion: String
  var build: String
  var experiments: [String]
  var developerMode: Bool
  var call: Call
  /// Home's drawer and composer, while it publishes them.
  var home: Home?
  var appearance: Appearance?
  var device: Device

  struct Session: Codable, Equatable, Sendable {
    /// Nil on a new session draft.
    var id: String?
    var title: String
    var draft: Bool
  }

  struct Call: Codable, Equatable, Sendable {
    var engine: String?
    var phase: String
    /// The floating call: orb, card, or full.
    var stage: String
    var muted: Bool
  }

  struct Home: Codable, Equatable, Sendable {
    var drawerOpen: Bool
    var settingsShown: Bool
    var catchUpShown: Bool
    /// The top session screen's composer; nil without one.
    var composer: Composer?
  }

  struct Composer: Codable, Equatable, Sendable {
    /// The draft's length, never its text.
    var draftCharacters: Int
    var dictation: String
    var images: Int
    var files: Int
    var pendingPermissions: Int
    var pendingQuestions: Int
  }

  struct Appearance: Codable, Equatable, Sendable {
    /// "dark" or "light".
    var style: String
    /// The Dynamic Type size ("L", "AccessibilityXL").
    var dynamicType: String

    @MainActor init(_ traits: UITraitCollection) {
      style = traits.userInterfaceStyle == .dark ? "dark" : "light"
      dynamicType = traits.preferredContentSizeCategory.rawValue
        .replacingOccurrences(of: "UICTContentSizeCategory", with: "")
    }

    init(style: String, dynamicType: String) {
      self.style = style
      self.dynamicType = dynamicType
    }
  }

  struct Device: Codable, Equatable, Sendable {
    var model: String
    var system: String
  }

  /// Pretty, sorted JSON for the message.
  var json: String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
  }
}

extension VoiceAppState {
  /// What the call knows when the delegator starts a request. The screen,
  /// appearance and Home's part are filled in at the capture.
  init(_ call: VoiceFeature.State, experiments: [String], developerMode: Bool, device: ProblemReportDevice = .current) {
    self.init(
      screen: nil,
      server: call.target.server.friendlyName,
      session: Session(id: call.target.sessionID, title: call.sessionTitle, draft: call.isOnDraft),
      appVersion: device.appVersion,
      build: device.build,
      experiments: experiments,
      developerMode: developerMode,
      call: Call(
        engine: call.activeEngine?.rawValue,
        phase: Self.phase(call.phase),
        stage: "\(call.floatingStage.stage)",
        muted: call.isMuted
      ),
      home: nil,
      appearance: nil,
      device: Device(model: device.model, system: device.system)
    )
  }

  private static func phase(_ phase: VoiceFeature.State.Phase) -> String {
    switch phase {
    case .connecting: "connecting"
    case .live: "live"
    case .endingAfterGoodbye: "ending"
    case .ended: "ended"
    case .failed: "failed"
    case .dropped: "dropped"
    }
  }
}

extension HomeFeature.State {
  /// The drawer and the top session's composer, for a call's screenshots.
  var voiceAppStateHome: VoiceAppState.Home {
    VoiceAppState.Home(
      drawerOpen: isDrawerOpen,
      settingsShown: isSettingsShown,
      catchUpShown: catchUp != nil,
      composer: topDetail.map { detail in
        VoiceAppState.Composer(
          draftCharacters: detail.draft.count,
          dictation: "\(detail.dictation.phase)",
          images: detail.composerAttachments.pendingAttachments.count,
          files: detail.composerAttachments.pendingFiles.count,
          pendingPermissions: detail.requestDock.permissionRequests.count,
          pendingQuestions: detail.requestDock.formRequests.count
        )
      }
    )
  }
}

/// Recent `AppLog` lines for a screenshot's message: the newest, bounded,
/// with anything address- or credential-shaped masked as a second line of
/// defence behind the logging rules.
nonisolated enum VoiceAppLog {
  static let maxLines = 300
  static let maxBytes = 60_000
  static let fileName = "app-log.txt"

  static func attachment(_ lines: [String]) -> OpenCodeOutgoingAttachment? {
    var kept: [String] = []
    var bytes = 0
    for line in lines.suffix(maxLines).reversed() {
      let clean = scrubbed(line)
      bytes += clean.utf8.count + 1
      guard bytes <= maxBytes else { break }
      kept.append(clean)
    }
    guard !kept.isEmpty else { return nil }
    return OpenCodeOutgoingAttachment(data: Data((kept.reversed().joined(separator: "\n") + "\n").utf8), mime: "text/plain", name: fileName)
  }

  private static let masks: [(NSRegularExpression, String)] = [
    (#"[A-Za-z][A-Za-z0-9+.-]*://[^\s"'<>]+"#, "<url>"),
    (#"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]+"#, "$1 <redacted>"),
    (#"(?i)\b(password|passwd|token|secret|api[_-]?key|authorization)\s*[=:]\s*[^\s,;&]+"#, "$1=<redacted>"),
    (#"\b\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?\b"#, "<ip>"),
    (#"\b[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.(?:ts\.net|local)\b"#, "<host>"),
  ].compactMap { pattern, template in
    (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
  }

  static func scrubbed(_ line: String) -> String {
    masks.reduce(line) { line, mask in
      mask.0.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line), withTemplate: mask.1)
    }
  }
}

/// The app's own window as a JPEG, for the voice delegator's
/// `capture_app_screenshot`: the call's scene's window, never the device
/// screen, another app, or another of the app's windows. The floating call
/// has a window of its own, so it isn't in the picture.
nonisolated struct VoiceScreenshotClient: Sendable {
  struct Capture: Equatable, Sendable {
    var jpeg: Data
    var screen: String?
    var appearance: VoiceAppState.Appearance?
  }

  enum Failure: Error, Equatable, Sendable {
    case noWindow
    case background
    case credentials
    case severalWindows
    case tooLarge

    var message: String {
      switch self {
      case .noWindow: "Couldn’t take a screenshot: the app has no window on screen."
      case .background: "Couldn’t take a screenshot: the app isn’t in the foreground."
      case .credentials: "Couldn’t take a screenshot: a password or pairing screen is showing."
      case .severalWindows: "Couldn’t take a screenshot: more than one OpenCode window is open."
      case .tooLarge: "Couldn’t take a screenshot: the image came out too large."
      }
    }
  }

  var capture: @Sendable () async -> Result<Capture, Failure>
  /// The same window for an agent the person shared it with
  /// (`ios_voice_request_screen`), under problem reports' stricter rule:
  /// Settings and What's New are refused too.
  var captureShared: @Sendable () async -> Result<Capture, Failure> = { .failure(.noWindow) }
}

nonisolated extension VoiceScreenshotClient: DependencyKey {
  static let liveValue = Self(
    capture: { await ScreenCaptureFeedback.capture(in: VoiceScreenshot.scene()) { VoiceScreenshot.capture() } },
    captureShared: { await ScreenCaptureFeedback.capture(in: VoiceScreenshot.scene()) { VoiceScreenshot.capture(policy: .problemReport) } }
  )
  static let testValue = Self(capture: { .failure(.noWindow) })
}

nonisolated extension DependencyValues {
  var voiceScreenshot: VoiceScreenshotClient {
    get { self[VoiceScreenshotClient.self] }
    set { self[VoiceScreenshotClient.self] = newValue }
  }
}

@MainActor
enum VoiceScreenshot {
  static let maxBytes = 900_000

  static func capture(policy: ScreenshotPolicy = .voice) -> Result<VoiceScreenshotClient.Capture, VoiceScreenshotClient.Failure> {
    // Drawing in the background touches the GPU and gets the app killed.
    guard UIApplication.shared.applicationState == .active else { return .failure(.background) }
    switch pickedScene() {
    case let .failure(failure): return .failure(failure)
    case let .success(scene):
      guard let window = appWindow(in: scene) else { return .failure(.noWindow) }
      return capture(window, credentialSurfaces: policy.markedSurfaces(CredentialSurface.marks), policy: policy)
    }
  }

  /// The scene `capture()` draws, for its flash (`ScreenCaptureFeedback`);
  /// nil when it would refuse.
  static func scene() -> UIWindowScene? {
    guard case let .success(scene) = pickedScene() else { return nil }
    return scene
  }

  private static func pickedScene() -> Result<UIWindowScene, VoiceScreenshotClient.Failure> {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return pickScene(scenes.map { scene in
      SceneCandidate(
        isForegroundActive: scene.activationState == .foregroundActive,
        hasCall: scene.windows.contains { !$0.isHidden && ($0 as? FloatingCallWindow)?.content.call != nil },
        isTouched: scene === ActiveScene.current
      )
    }).map { scenes[$0] }
  }

  /// One window's picture, refused while a credential shows
  /// (`ScreenshotPolicy.voice`): a credential sheet (`hidesFromScreenshots`),
  /// or a password field on screen, so a screen nobody marked still can't
  /// leak one. Settings' problem-report mark refuses it only under
  /// `.problemReport`.
  static func capture(
    _ window: UIWindow,
    credentialSurfaces: Int,
    policy: ScreenshotPolicy = .voice,
    afterScreenUpdates: Bool = false
  ) -> Result<VoiceScreenshotClient.Capture, VoiceScreenshotClient.Failure> {
    guard window.bounds.width > 0, window.bounds.height > 0 else { return .failure(.noWindow) }
    guard WindowSnapshot.isAllowed(
      applicationState: .active,
      credentialSurfaces: credentialSurfaces,
      firstResponder: window.firstResponder
    ), !policy.refusesFields(in: window) else { return .failure(.credentials) }
    guard let jpeg = jpeg(of: window, afterScreenUpdates: afterScreenUpdates) else { return .failure(.tooLarge) }
    return .success(.init(jpeg: jpeg, screen: VisibleScreen.current, appearance: .init(window.traitCollection)))
  }

  struct SceneCandidate: Equatable {
    var isForegroundActive: Bool
    var hasCall: Bool
    var isTouched: Bool
  }

  /// The scene to draw, the same one however `connectedScenes` is ordered:
  /// among foreground scenes, the one floating the call, else the one last
  /// touched, else the only one. Several left with nothing to tell them
  /// apart refuse rather than guess another session's window.
  static func pickScene(_ scenes: [SceneCandidate]) -> Result<Int, VoiceScreenshotClient.Failure> {
    var indices = scenes.indices.filter { scenes[$0].isForegroundActive }
    guard !indices.isEmpty else { return .failure(.noWindow) }
    let withCall = indices.filter { scenes[$0].hasCall }
    if !withCall.isEmpty { indices = withCall }
    if indices.count > 1, let touched = indices.first(where: { scenes[$0].isTouched }) { return .success(touched) }
    return indices.count == 1 ? .success(indices[0]) : .failure(.severalWindows)
  }

  /// The scene's app window: its key window, or its visible normal-level
  /// one, never the floating call's or the tuning panel's.
  private static func appWindow(in scene: UIWindowScene) -> UIWindow? {
    let windows = scene.windows.filter { !$0.isHidden && $0.windowLevel == .normal && !($0 is FloatingCallWindow) }
    return windows.first(where: \.isKeyWindow) ?? windows.first
  }

  /// The window with its sheets, at most 2×, within `maxBytes`: lower
  /// quality first, then 1×.
  static func jpeg(of window: UIWindow, maxBytes: Int = maxBytes, afterScreenUpdates: Bool = false) -> Data? {
    let bounds = window.bounds
    for scale in [min(2, window.traitCollection.displayScale), 1] {
      let format = UIGraphicsImageRendererFormat(for: window.traitCollection)
      format.scale = scale
      let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
        window.drawHierarchy(in: bounds, afterScreenUpdates: afterScreenUpdates)
      }
      for quality in [0.7, 0.5, 0.3] {
        if let data = image.jpegData(compressionQuality: quality), data.count <= maxBytes { return data }
      }
    }
    return nil
  }
}
