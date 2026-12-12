import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// `capture_app_screenshot`: Developer Mode only, the app's own window sent
/// as an image with a secret-free app state, and an honest result.
@MainActor
struct VoiceScreenshotToolTests {
  private let server = OpenCodeServer(url: "https://kit:hunter2@studio.example.ts.net:4096", username: "kit", password: "hunter2", name: "Studio")
  private let session = OpenCodeSession(id: "ses_voice", title: "OpenCode iOS", projectID: "p", directory: "/Users/kit/opencode-ios", updatedAt: .distantPast)
  private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02, 0xFF, 0xD9])

  private struct Sent: Sendable {
    var sessionID: String
    var text: String
    var attachments: [OpenCodeOutgoingAttachment]
    var files: [OpenCodeFileReference]
  }

  private func appState() -> VoiceAppState {
    var call = VoiceFeature.State(server: server, session: session)
    call.phase = .live
    return VoiceAppState(call, experiments: ["in-app-browser"], developerMode: true)
  }

  private func client(_ sent: LockIsolated<[Sent]>) -> OpenCodeClient {
    var client = OpenCodeClient.testValue
    client.getSession = { [session] _, _ in session }
    client.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    client.moveToBackground = { _, _ in }
    client.sendPrompt = { _, sessionID, text, attachments, files, _, _ in
      sent.withValue { $0.append(Sent(sessionID: sessionID, text: text, attachments: attachments, files: files)) }
    }
    client.uploadFile = { _, _, _, name in
      AsyncThrowingStream { continuation in
        continuation.yield(.finished(path: "/tmp/uploads/\(name)"))
        continuation.finish()
      }
    }
    return client
  }

  private func workspace(
    _ client: OpenCodeClient,
    developerMode: Bool = true,
    capture: @escaping @Sendable () async -> Result<VoiceScreenshotClient.Capture, VoiceScreenshotClient.Failure>,
    board: VoiceSessionBoard? = nil,
    callLog: VoiceCallLog? = nil,
    appLog: [String] = []
  ) -> VoiceDelegatorWorkspace {
    VoiceDelegatorWorkspace(
      client: client,
      start: .init(
        server: server,
        viewing: session,
        draftDirectory: session.directory,
        draftModel: nil,
        transcriptDelta: ["user: look at this"],
        explained: [],
        board: { board },
        callLogSnapshot: { callLog },
        developerMode: developerMode,
        appState: appState(),
        captureScreenshot: capture,
        appLog: { appLog },
        latency: .init(total: .seconds(5), optional: .milliseconds(200), upload: .milliseconds(500))
      ),
      effects: .init(open: { _ in }, explained: { _ in }, note: { _ in })
    )
  }

  private func object(_ workspace: VoiceDelegatorWorkspace, _ arguments: String) async throws -> [String: Any] {
    let output = await workspace.run(.init(callID: "c", name: "capture_app_screenshot", arguments: arguments))
    return try #require((try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any], "\(output)")
  }

  private func appStateJSON(_ text: String) throws -> [String: Any] {
    let json = try #require(text.firstIndex(of: "{").map { String(text[$0...]) })
    let body = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    return try #require(body["app_state"] as? [String: Any])
  }

  // MARK: Schema

  @Test func theToolIsInTheSchemaOnlyInDeveloperMode() {
    @Shared(.developerMode) var developerMode = false
    defer { $developerMode.withLock { $0 = false } }
    func names() -> [String] { VoiceDelegator.tools.compactMap { $0["name"] as? String } }
    func liveNames() -> [String] {
      guard case let .array(tools) = VoiceDelegator.liveTools else { return [] }
      return tools.compactMap { $0["name"]?.stringValue }
    }

    $developerMode.withLock { $0 = false }
    #expect(!names().contains("capture_app_screenshot"))
    #expect(!liveNames().contains("capture_app_screenshot"))
    #expect(!(VoiceDelegator.requestBody([], previousResponseID: nil)["tools"] as? [[String: Any]] ?? []).contains { $0["name"] as? String == "capture_app_screenshot" })

    $developerMode.withLock { $0 = true }
    #expect(names().last == "capture_app_screenshot")
    #expect(liveNames().last == "capture_app_screenshot")
    let tool = VoiceDelegator.tools.last
    let properties = (tool?["parameters"] as? [String: Any])?["properties"] as? [String: Any]
    #expect(Set(properties?.keys.map { $0 } ?? []) == ["text", "session_id", "attach_call_log", "attach_app_log"])
    #expect(VoiceDelegator.instructions.contains("only when its result has screenshot_attached true"))
  }

  // MARK: Workspace

  @Test func sendsTheScreenshotAppStateAndLogsInOneVoiceMessage() async throws {
    let sent = LockIsolated<[Sent]>([])
    let home = VoiceAppState.Home(drawerOpen: false, settingsShown: true, catchUpShown: false, composer: .init(
      draftCharacters: 12, dictation: "idle", images: 1, files: 0, pendingPermissions: 0, pendingQuestions: 1
    ))
    var board = VoiceSessionBoard(serverID: server.persistenceID, sessions: [session], busyIDs: [], attentionIDs: [], unreadIDs: [], pinnedIDs: [], attentionDirectories: [], isLive: true)
    board.home = home
    var log = VoiceCallLog(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_000), title: "Voice lab", engine: "gptLive")
    log.notes.append(.init(id: 1, t: 1, kind: .marker, text: "Marker one"))
    let capture = VoiceScreenshotClient.Capture(jpeg: jpeg, screen: "Settings › Voice", appearance: .init(style: "dark", dynamicType: "L"))
    let tools = workspace(
      client(sent),
      capture: { .success(capture) },
      board: board,
      callLog: log,
      appLog: ["2026-10-25T10:00:00Z info network: GET https://studio.example.ts.net:4096/api/info 200", "2026-10-25T10:00:01Z info voice: call live"]
    )

    let result = try await object(tools, #"{"text":"The voice row is misaligned.","attach_call_log":true,"attach_app_log":true}"#)

    #expect(result["screenshot_attached"] as? Bool == true)
    #expect(result["sent_to"] as? String == "OpenCode iOS")
    #expect(result["screen"] as? String == "Settings › Voice")
    #expect(result["call_log_attached"] as? Bool == true)
    #expect(result["app_log_attached"] as? Bool == true)
    #expect(sent.value.count == 1)
    let message = try #require(sent.value.first)
    #expect(message.sessionID == session.id)
    #expect(message.attachments.map(\.mime) == ["image/jpeg", "text/plain"])
    #expect(message.attachments.first?.data == jpeg)
    let appLog = String(decoding: try #require(message.attachments.last?.data), as: UTF8.self)
    #expect(appLog.contains("voice: call live"))
    #expect(!appLog.contains("studio.example"), "Addresses are masked")
    #expect(message.files.map(\.mime) == ["application/json"], "The call log rides its upload")

    let parsed = try #require(VoiceHandoff.parse(message.text))
    #expect(parsed.displayText == "The voice row is misaligned.")
    #expect(parsed.callLogAttached)
    let state = try appStateJSON(message.text)
    #expect(state["screen"] as? String == "Settings › Voice")
    #expect(state["server"] as? String == "Studio")
    #expect((state["home"] as? [String: Any])?["settingsShown"] as? Bool == true)
    #expect((state["appearance"] as? [String: Any])?["style"] as? String == "dark")
    #expect(message.text.contains(#""screenshot_attached" : true"#))
  }

  @Test func aRefusedCaptureSaysSoAndSendsNothing() async throws {
    let sent = LockIsolated<[Sent]>([])
    let tools = workspace(client(sent), capture: { .failure(.credentials) })

    let result = try await object(tools, #"{"text":"Look at this"}"#)

    #expect(result["screenshot_attached"] as? Bool == false)
    #expect(result["error"] as? String == VoiceScreenshotClient.Failure.credentials.message)
    #expect((result["error"] as? String)?.hasPrefix("Couldn’t take a screenshot") == true)
    #expect(sent.value.isEmpty)
  }

  @Test func withoutDeveloperModeTheToolNeverCaptures() async throws {
    let sent = LockIsolated<[Sent]>([])
    let captured = LockIsolated(0)
    let tools = workspace(client(sent), developerMode: false, capture: { [jpeg] in
      captured.withValue { $0 += 1 }
      return .success(.init(jpeg: jpeg))
    })

    let result = try await object(tools, #"{"text":"Look at this"}"#)

    #expect((result["error"] as? String)?.contains("Developer Mode") == true)
    #expect(result["screenshot_attached"] == nil)
    #expect(captured.value == 0)
    #expect(sent.value.isEmpty)
  }

  @Test func aFailedSendIsNotReportedAsSent() async throws {
    var client = client(LockIsolated([]))
    client.sendPrompt = { _, _, _, _, _, _, _ throws(OpenCodeClientError) in
      throw OpenCodeClientError(message: "Couldn’t reach the OpenCode server")
    }
    let tools = workspace(client, capture: { [jpeg] in .success(.init(jpeg: jpeg)) })

    let result = try await object(tools, #"{"text":"Look at this"}"#)

    #expect(result["error"] as? String == "Couldn’t reach the OpenCode server")
    #expect(result["screenshot_attached"] == nil)
  }

  // MARK: App state

  @Test func appStateCarriesNamesAndCountsButNoSecrets() throws {
    var home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: session, cachedItems: [])
    home.sessionDetail?.draft = "my secret plan for the launch"
    home.isSettingsShown = true
    var state = appState()
    state.home = home.voiceAppStateHome
    state.screen = "Settings"
    state.appearance = .init(style: "light", dynamicType: "AccessibilityXL")

    let json = state.json
    let decoded = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    #expect(Set(decoded.keys) == ["appVersion", "appearance", "build", "call", "developerMode", "device", "experiments", "home", "screen", "server", "session"])
    #expect(decoded["server"] as? String == "Studio")
    #expect((decoded["session"] as? [String: Any])?["id"] as? String == "ses_voice")
    #expect((decoded["session"] as? [String: Any])?["title"] as? String == "OpenCode iOS")
    #expect((decoded["call"] as? [String: Any])?["phase"] as? String == "live")
    #expect(decoded["experiments"] as? [String] == ["in-app-browser"])
    let composer = try #require((decoded["home"] as? [String: Any])?["composer"] as? [String: Any])
    #expect(composer["draftCharacters"] as? Int == "my secret plan for the launch".count)
    for secret in ["hunter2", "kit:", "studio.example", "ts.net", "4096", "https://", "secret plan"] {
      #expect(!json.contains(secret), "\(secret)")
    }
  }

  @Test func appLogMasksAddressesAndCredentialsAndKeepsTheNewest() throws {
    let lines = [
      "info network: GET https://kit:pw@studio.example.ts.net:4096/api/info 200",
      "info network: Authorization: Bearer abc.def-123 sent",
      "info network: password=hunter2 token: tok_9 host 100.64.0.7:4096 on mini.local",
      "info voice: call live",
    ]
    let attachment = try #require(VoiceAppLog.attachment(lines))
    let text = String(decoding: attachment.data, as: UTF8.self)
    #expect(attachment.name == VoiceAppLog.fileName)
    for secret in ["kit:pw", "studio.example", "abc.def-123", "hunter2", "tok_9", "100.64.0.7", "mini.local"] {
      #expect(!text.contains(secret), "\(secret)")
    }
    #expect(text.contains("GET <url> 200"))
    #expect(text.hasSuffix("info voice: call live\n"))

    let many = (0..<1_000).map { "info app: line \($0) " + String(repeating: "x", count: 200) }
    let bounded = try #require(VoiceAppLog.attachment(many))
    #expect(bounded.data.count <= VoiceAppLog.maxBytes)
    #expect(String(decoding: bounded.data, as: UTF8.self).contains("line 999 "))
    #expect(VoiceAppLog.attachment([]) == nil)
  }

  // MARK: Reducer

  @Test func theDelegatorSendsACapturedScreenshotThroughTheCall() async throws {
    @Shared(.developerMode) var developerMode = false
    $developerMode.withLock { $0 = true }
    defer { $developerMode.withLock { $0 = false } }
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.$apiKey.withLock { $0 = "sk-test" }
    defer { voice.$apiKey.withLock { $0 = nil } }
    _ = voice.tail.record(.user, "Look at this, the orb overlaps the composer", id: "u1")

    let sent = LockIsolated<[Sent]>([])
    let toolOutputs = LockIsolated<[String]>([])
    let schemas = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: { [jpeg] in
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceScreenshot.capture = { .success(.init(jpeg: jpeg, screen: "Session", appearance: .init(style: "dark", dynamicType: "L"))) }
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        schemas.withValue { $0.append(contentsOf: VoiceDelegator.tools.compactMap { $0["name"] as? String }) }
        if case let .toolOutput(_, output)? = input.first {
          toolOutputs.withValue { $0.append(output) }
          return .init(id: "r2", calls: [], text: "Took a screenshot and sent it to OpenCode iOS.")
        }
        return .init(id: "r1", calls: [
          .init(callID: "t1", name: "capture_app_screenshot", arguments: #"{"text":"The orb overlaps the composer."}"#),
        ], text: "")
      }
      $0.openCodeClient = client(sent)
      $0.voiceWork.awaitReply = { _, _, _ in nil }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.announce = { _, _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    await store.skipReceivedActions(strict: false)

    #expect(schemas.value.contains("capture_app_screenshot"))
    let output = try #require(toolOutputs.value.first)
    #expect(output.contains(#""screenshot_attached":true"#))
    let message = try #require(sent.value.first)
    #expect(message.attachments.map(\.data) == [jpeg])
    #expect(try appStateJSON(message.text)["screen"] as? String == "Session")
    #expect(try (appStateJSON(message.text)["call"] as? [String: Any])?["engine"] as? String == "gpt-live")
    await store.skipInFlightEffects(strict: false)
  }

  // MARK: Capture

  @Test func picksTheCallsSceneElseTheLastTouchedNeverAGuess() {
    typealias Scene = VoiceScreenshot.SceneCandidate
    let idle = Scene(isForegroundActive: true, hasCall: false, isTouched: false)
    let calling = Scene(isForegroundActive: true, hasCall: true, isTouched: false)
    let touched = Scene(isForegroundActive: true, hasCall: false, isTouched: true)
    let background = Scene(isForegroundActive: false, hasCall: true, isTouched: true)

    #expect(VoiceScreenshot.pickScene([idle]) == .success(0))
    #expect(VoiceScreenshot.pickScene([touched, calling]) == .success(1), "The call's window, even when another was touched last")
    #expect(VoiceScreenshot.pickScene([calling, touched]) == .success(0), "Whatever order the scenes come in")
    #expect(VoiceScreenshot.pickScene([idle, touched]) == .success(1))
    #expect(VoiceScreenshot.pickScene([calling, Scene(isForegroundActive: true, hasCall: true, isTouched: true)]) == .success(1))
    #expect(VoiceScreenshot.pickScene([background, idle]) == .success(1), "A background scene is never drawn")
    #expect(VoiceScreenshot.pickScene([idle, idle]) == .failure(.severalWindows))
    #expect(VoiceScreenshot.pickScene([calling, calling]) == .failure(.severalWindows))
    #expect(VoiceScreenshot.pickScene([background]) == .failure(.noWindow))
    #expect(VoiceScreenshot.pickScene([]) == .failure(.noWindow))
  }

  @Test func refusesAnyWindowShowingAPasswordFieldMarkedOrNot() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    func capture(_ content: some View, credentialSurfaces: Int = 0) -> Result<VoiceScreenshotClient.Capture, VoiceScreenshotClient.Failure> {
      let window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
      window.rootViewController = UIHostingController(rootView: content)
      window.isHidden = false
      defer {
        window.isHidden = true
        window.rootViewController = nil
      }
      window.layoutIfNeeded()
      return VoiceScreenshot.capture(window, credentialSurfaces: credentialSurfaces, afterScreenUpdates: true)
    }

    #expect(capture(SecureField("Password", text: .constant("hunter2"))) == .failure(.credentials), "An unmarked secure field")
    #expect(
      capture(TextField("Password", text: .constant("hunter2")).textContentType(.oneTimeCode)) == .failure(.credentials),
      "The server form's revealed password"
    )
    #expect(capture(TextField("Name", text: .constant("Studio")), credentialSurfaces: 1) == .failure(.credentials), "A marked surface")
    #expect((try? capture(TextField("Name", text: .constant("Studio"))).get()) != nil)
    #expect(
      (try? capture(
        VStack {
          TextField("Preset name", text: .constant("Clouds"))
          SecureField("Key", text: .constant("sk-1")).offset(x: 1000)
        }
      ).get()) != nil,
      "A settings page with a password field pushed off the window, like the orb page over the voice key"
    )
  }

  /// The false refusal from a call on the orb settings: a password field in
  /// the hierarchy that isn't on screen is no reason to refuse.
  @Test func onlyAPasswordFieldOnScreenRefuses() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
    let container = UIView(frame: window.bounds)
    window.addSubview(container)
    let field = UITextField(frame: CGRect(x: 10, y: 10, width: 100, height: 30))
    field.isSecureTextEntry = true
    container.addSubview(field)
    #expect(window.showsCredentialField, "On screen")

    field.isHidden = true
    #expect(!window.showsCredentialField, "Hidden")
    field.isHidden = false

    container.alpha = 0
    #expect(!window.showsCredentialField, "Inside a transparent view")
    container.alpha = 1

    field.frame = CGRect(x: 10, y: 10, width: 0, height: 0)
    #expect(!window.showsCredentialField, "Zero-sized")

    field.frame = CGRect(x: 400, y: 10, width: 100, height: 30)
    #expect(!window.showsCredentialField, "Off the window")

    field.frame = CGRect(x: 180, y: 10, width: 100, height: 30)
    #expect(window.showsCredentialField, "Partly on screen still refuses")

    field.isSecureTextEntry = false
    field.textContentType = .password
    #expect(window.showsCredentialField, "The revealed voice API key")
  }

  /// A revealed key fading or sliding out is still on screen until its
  /// animation ends, whatever its model layer already says.
  @Test func aPasswordFieldMidAnimationStillRefuses() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
    let row = UIView(frame: window.bounds)
    window.addSubview(row)
    let field = UITextField(frame: CGRect(x: 10, y: 10, width: 100, height: 30))
    field.textContentType = .password
    row.addSubview(field)

    row.alpha = 0
    #expect(!window.showsCredentialField, "Faded out, no animation")
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 1
    fade.toValue = 0
    fade.duration = 10
    row.layer.add(fade, forKey: "fade")
    #expect(window.showsCredentialField, "Fading out: the row's model alpha is already 0")
    row.layer.removeAllAnimations()
    row.alpha = 1

    field.frame.origin.x = 400
    #expect(!window.showsCredentialField, "Off the window, no animation")
    let slide = CABasicAnimation(keyPath: "position.x")
    slide.fromValue = 60
    slide.toValue = 450
    slide.duration = 10
    field.layer.add(slide, forKey: "slide")
    #expect(window.showsCredentialField, "Sliding out: its model frame is already off the window")
    field.layer.removeAllAnimations()
    #expect(!window.showsCredentialField)
  }

  @Test func settingsCredentialsAreMarkedForEveryScreenshot() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    func sheets(_ content: some View) -> Int {
      let before = CredentialSurface.marks.sheets
      let window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
      window.rootViewController = UIHostingController(rootView: content)
      window.isHidden = false
      window.layoutIfNeeded()
      RunLoop.main.run(until: Date().addingTimeInterval(0.05))
      let marked = CredentialSurface.marks.sheets - before
      window.isHidden = true
      window.rootViewController = nil
      RunLoop.main.run(until: Date().addingTimeInterval(0.05))
      return marked
    }
    #expect(sheets(Text("Paste the Code").hidesFromScreenshots(while: true)) == 1, "The OAuth code alert, while it's up")
    #expect(sheets(Text("Server Details").hidesFromScreenshots(while: false)) == 0)
  }

  /// Problem reports leave Kit's machines and keep main's policy; the voice
  /// tool sends to his own session and refuses only real credentials.
  @Test func problemReportsAndVoiceScreenshotsKeepSeparatePolicies() throws {
    typealias Marks = CredentialSurface.Marks
    let settings = Marks(sheets: 0, screens: 1)
    let serverSheet = Marks(sheets: 1, screens: 0)
    #expect(ScreenshotPolicy.problemReport.markedSurfaces(settings) == 1, "Settings stays out of problem reports")
    #expect(ScreenshotPolicy.voice.markedSurfaces(settings) == 0, "The voice tool can capture Settings' pages")
    #expect(ScreenshotPolicy.problemReport.markedSurfaces(serverSheet) == 1)
    #expect(ScreenshotPolicy.voice.markedSurfaces(serverSheet) == 1, "Every screenshot skips the server and pairing sheets")
    #expect(ScreenshotPolicy.problemReport.markedSurfaces(Marks(sheets: 1, screens: 1)) == 2)

    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
    let field = UITextField(frame: CGRect(x: 400, y: 10, width: 100, height: 30))
    field.isSecureTextEntry = true
    window.addSubview(field)
    #expect(ScreenshotPolicy.problemReport.refusesFields(in: window), "Problem reports refuse a password field anywhere")
    #expect(!ScreenshotPolicy.voice.refusesFields(in: window), "The voice tool ignores one off screen")
    field.frame.origin.x = 10
    #expect(ScreenshotPolicy.problemReport.refusesFields(in: window))
    #expect(ScreenshotPolicy.voice.refusesFields(in: window))
  }

  @Test func captureDrawsTheHostedWindowNotABlankImage() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 200, height: 400)
    let root = UIViewController()
    root.view.backgroundColor = .systemRed
    let lower = UIView(frame: CGRect(x: 0, y: 200, width: 200, height: 200))
    lower.backgroundColor = .systemBlue
    root.view.addSubview(lower)
    window.rootViewController = root
    window.isHidden = false
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }
    window.layoutIfNeeded()

    let data = try #require(VoiceScreenshot.jpeg(of: window, afterScreenUpdates: true))
    #expect(data.count <= VoiceScreenshot.maxBytes)
    let image = try #require(UIImage(data: data)?.cgImage)
    #expect(image.width >= 200 && image.height >= 400)
    let top = try pixel(image, x: image.width / 2, y: image.height / 4)
    let bottom = try pixel(image, x: image.width / 2, y: image.height * 3 / 4)
    #expect(top.red > 180 && top.blue < 120, "\(top)")
    #expect(bottom.blue > 180 && bottom.red < 120, "\(bottom)")
  }

  private func pixel(_ image: CGImage, x: Int, y: Int) throws -> (red: Int, green: Int, blue: Int) {
    var bytes = [UInt8](repeating: 0, count: 4)
    let context = try #require(CGContext(
      data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
    return (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
  }
}
