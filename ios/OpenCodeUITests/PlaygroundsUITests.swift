import Network
import Synchronization
import XCTest

/// A real tune socket beside the app, without an external fixture server.
final class InProcessTuneSocketServer: @unchecked Sendable {
  let code = "PGTEST"
  private let listener: NWListener
  private let queue = DispatchQueue(label: "ai.opencode.tests.tune-ws")
  private let state = Mutex<(connections: [NWConnection], messages: [Data])>(([], []))

  init() throws {
    let parameters = NWParameters(tls: nil)
    let options = NWProtocolWebSocket.Options()
    options.autoReplyPing = true
    options.maximumMessageSize = 1 << 20
    parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
    listener = try NWListener(using: parameters, on: .any)
  }

  func start() async throws -> Int {
    let ready = AsyncThrowingStream<Int, Error> { continuation in
      listener.stateUpdateHandler = { [weak self] state in
        switch state {
        case .ready:
          if let port = self?.listener.port?.rawValue {
            continuation.yield(Int(port))
            continuation.finish()
          }
        case let .failed(error): continuation.finish(throwing: error)
        default: break
        }
      }
    }
    listener.newConnectionHandler = { [weak self] connection in
      guard let self else { return }
      self.state.withLock { $0.connections.append(connection) }
      connection.start(queue: self.queue)
      self.receiveNext(on: connection)
    }
    listener.start(queue: queue)
    for try await port in ready { return port }
    throw URLError(.cannotConnectToHost)
  }

  func stop() {
    let connections = state.withLock { state in
      defer { state.connections.removeAll() }
      return state.connections
    }
    for connection in connections { connection.cancel() }
    listener.cancel()
  }

  func receivedMessages() -> [[String: Any]] {
    state.withLock { $0.messages }.compactMap {
      (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any]
    }
  }

  var status: [String: Any] {
    receivedMessages().last { $0["playgroundStatus"] != nil }?["playgroundStatus"] as? [String: Any] ?? [:]
  }

  func send(_ object: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: object)
    let context = NWConnection.ContentContext(identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
    for connection in state.withLock({ $0.connections }) {
      connection.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }
  }

  func command(_ action: String, value: String) throws {
    try send(["type": "playgroundCommand", "command": ["action": action, "value": value]])
  }

  private func receiveNext(on connection: NWConnection) {
    connection.receiveMessage { [weak self] data, _, _, error in
      guard let self else { return }
      if let data, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
        self.state.withLock { $0.messages.append(data) }
        if object["type"] as? String == "hello" { try? self.send(["type": "welcome", "name": "Test Mac", "capabilities": ["values"]]) }
      }
      if error == nil { self.receiveNext(on: connection) }
    }
  }
}

@MainActor
final class PlaygroundsUITests: FixtureUITestCase {
  private var proofAppearance = "dark"
  /// The composer playground lists recent photos: the lab library keeps the
  /// system's Photos prompt from covering the screen on a fresh simulator.
  override var additionalLaunchArguments: [String] { interfaceStyleArguments(proofAppearance) + ["-lab-photo-fixture"] }
  private var panel: XCUIElement { app.descendants(matching: .any)["tuning-panel"].firstMatch }
  private var pill: XCUIElement { app.descendants(matching: .any)["tuning-pill"].firstMatch }
  private var tab: XCUIElement { app.descendants(matching: .any)["tuning-tab"].firstMatch }

  private func assertNoDeck(file: StaticString = #filePath, line: UInt = #line) {
    for id in ["playground-control-deck", "playground-switch-transcript", "playground-slowmo", "playground-close", "playground-replay-stream"] {
      XCTAssertFalse(app.descendants(matching: .any)[id].exists, id, file: file, line: line)
    }
  }

  /// The secret three-finger double tap, on a line of text as in the other
  /// tuning tests: XCTest can't place three touches on the session title
  /// (nor on the whole host), so it fails before the app sees anything.
  /// The drawer title in the Session List; a transcript line otherwise.
  private func summonTuning(on playground: String) {
    let host = app.descendants(matching: .any)["playground-host-\(playground)"].firstMatch
    let text = playground == "sessionList"
      ? app.staticTexts["Playground Mac"].firstMatch
      // A message's text, clear of the header and the composer.
      : host.staticTexts.allElementsBoundByIndex.first { text in
        text.frame.height >= 30 && text.frame.minY > 140 && text.frame.maxY < host.frame.midY && text.isHittable
      }
    guard let text, text.waitForExistence(timeout: 5) else { return XCTFail("No line of text to tap") }
    text.tap(withNumberOfTaps: 2, numberOfTouches: 3)
  }

  private func exitThroughTuningMenu() async throws {
    try await waitUntil(timeout: 5) { self.panel.exists || self.pill.exists || self.tab.exists }
    if tab.exists { tap(tab) }
    if pill.exists { tap(pill) }
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    tap(app.buttons["tuning-more"])
    // A menu's items lose their identifiers (UIMenu): find them by title.
    let exit = app.buttons["Exit Playground"]
    XCTAssertTrue(exit.waitForExistence(timeout: 3))
    XCTAssertFalse(app.buttons["Transcript Playground"].exists)
    try await waitUntilStill([exit])
    // tap-target: ok over the composer playground XCTest at times calls a menu item unhittable though it takes touches
    exit.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
  }

  private func replay(_ name: String, using server: InProcessTuneSocketServer) async throws {
    let before = server.receivedMessages().count
    try server.command("replay", value: name)
    try await waitUntil(timeout: 15) {
      let updates = server.receivedMessages().dropFirst(before).compactMap { $0["playgroundStatus"] as? [String: Any] }
      guard let running = updates.firstIndex(where: { $0["isReplaying"] as? Bool == true }) else { return false }
      return updates.dropFirst(running + 1).contains { $0["isReplaying"] as? Bool == false }
    }
  }

  func testPlaygroundsTuneTranscriptDrawerAndComposerWithNoServer() async throws {
    for (argument, name) in [("transcript", "transcript"), ("session-list", "sessionList"), ("composer", "composer")] {
      launch(arguments: ["-tuning-enabled", "YES", "-tuning-playground", argument], environment: [:])
      let host = app.descendants(matching: .any)["playground-host-\(name)"].firstMatch
      XCTAssertTrue(host.waitForExistence(timeout: 8))
      try await markSyncPoint(.now)
      assertNoDeck()
      summonTuning(on: name)
      try await exitThroughTuningMenu()
      try await waitUntil(timeout: 5) { !host.exists }
    }
  }

  /// The Composer playground shows the Custom Model Picker when the Pickers
  /// card picks it (`pickers.model.playgroundPicker`), whatever the
  /// Experimental switch says (off here), registers its knobs, and the Mac's
  /// Open Picker and Pick Level replays play the list and the level picker.
  func testComposerPlaygroundForcesTheNewPickerAndReplaysIt() async throws {
    let server = try InProcessTuneSocketServer()
    defer { server.stop() }
    let port = try await server.start()
    let link = "opencode://tune?u=ws://127.0.0.1:\(port)/phone&c=\(server.code)"
    launch(arguments: ["-tuning-enabled", "YES", "-tuning-playground", "composer", "-tuning-link", link], environment: [:])
    let host = app.descendants(matching: .any)["playground-host-composer"].firstMatch
    XCTAssertTrue(host.waitForExistence(timeout: 8))
    try await waitUntil(timeout: 8) {
      try? server.send(["type": "set", "key": "pickers.model.playgroundPicker", "value": "custom"])
      return server.status["usesNewModelPicker"] as? Bool == true
    }
    // Registered with the hello's schema or one by one as the playground lists them.
    try await waitUntil(timeout: 8) {
      server.receivedMessages().contains { message in
        let keys = ((message["schema"] as? [[String: Any]]) ?? [message["descriptor"] as? [String: Any]].compactMap { $0 })
          .compactMap { $0["key"] as? String }
        return keys.contains { $0.hasPrefix("modelPicker.") }
      }
    }

    let list = host.descendants(matching: .any)["model-list"].firstMatch
    try server.command("replay", value: "picker")
    XCTAssertTrue(list.waitForExistence(timeout: 6), "Open Picker grows the new model list")
    try await waitUntil(timeout: 15) { !list.exists && server.status["isReplaying"] as? Bool == false }

    try server.command("replay", value: "level")
    XCTAssertTrue(host.descendants(matching: .any)["level-panel"].firstMatch.waitForExistence(timeout: 6), "Pick Level opens the level picker")
    try await waitUntil(timeout: 15) { server.status["isReplaying"] as? Bool == false }
  }

  func testTuneSocketDrivesPlaygroundSlowMoAndStreamsJumpEvents() async throws {
    let server = try InProcessTuneSocketServer()
    defer { server.stop() }
    let port = try await server.start()
    let link = "opencode://tune?u=ws://127.0.0.1:\(port)/phone&c=\(server.code)"
    // No tweaks from an earlier run: a value already set sends no echo.
    launch(arguments: ["-tuning-enabled", "YES", "-tuning-overrides", "<7b7d>", "-tuning-playground", "transcript", "-tuning-link", link], environment: [:])
    try await waitUntil(timeout: 8) { server.status["controlsOnMac"] as? Bool == true }
    assertNoDeck()
    XCTAssertFalse(panel.exists || pill.exists)

    try server.send(["type": "slowmo", "scale": 0.5])
    try await waitUntil(timeout: 5) { server.status["timeScale"] as? Double == 0.5 }
    try server.command("transcriptPreset", value: "streaming")
    try await waitUntil(timeout: 5) { server.status["transcriptPreset"] as? String == "streaming" }
    try await replay("stream", using: server)
    XCTAssertGreaterThan(server.status["frameCount"] as? Int ?? 0, 0)
    try server.send(["type": "slowmo", "scale": 1.0])
    for index in 0..<3 {
      try await replay("promote", using: server)
      XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(
        format: "label CONTAINS %@", "Steer #\(index + 2):"
      )).firstMatch.waitForExistence(timeout: 5))
      XCTAssertFalse(app.buttons["queued-messages"].exists)
      XCTAssertFalse(app.staticTexts["Steering"].exists)
    }
    try await Task.sleep(for: .milliseconds(600))
    capture("mac-driven-replays-no-deck")

    try server.command("syntheticJump", value: "promote")
    try await waitUntil(timeout: 5) {
      server.receivedMessages().contains { message in
        guard message["type"] as? String == "jumps", let jumps = message["jumps"] as? [[String: Any]] else { return false }
        return jumps.contains { $0["kind"] as? String == "snap" && ($0["magnitudePt"] as? NSNumber)?.doubleValue == 36 }
      }
    }

    try server.send(["type": "playground", "playground": "sessionList"])
    XCTAssertTrue(app.descendants(matching: .any)["playground-host-sessionList"].firstMatch.waitForExistence(timeout: 5))
    try server.command("drawerPreset", value: "minimal")
    try await waitUntil(timeout: 5) { (server.status["drawer"] as? [String: Any])?["preset"] as? String == "minimal" }
    assertNoDeck()
    try server.send(["type": "playground", "playground": "composer"])
    // As with the Session List: a command for the composer once it's showing.
    XCTAssertTrue(app.descendants(matching: .any)["playground-host-composer"].firstMatch.waitForExistence(timeout: 5))
    try server.command("composerState", value: "typingOneLine")
    try await waitUntil(timeout: 5) { server.status["composerState"] as? String == "typingOneLine" }
    assertNoDeck()
    try server.send(["type": "set", "key": "drawer.row.height", "value": 38])
    // One key's echo comes alone; a batch carries several.
    func echoed(_ message: [String: Any]) -> Bool {
      switch message["type"] as? String {
      case "value": message["key"] as? String == "drawer.row.height" && (message["value"] as? NSNumber)?.doubleValue == 38
      case "values": ((message["values"] as? [String: Any])?["drawer.row.height"] as? NSNumber)?.doubleValue == 38
      default: false
      }
    }
    try await waitUntil(timeout: 5) { server.receivedMessages().contains(where: echoed) }

    try server.send(["type": "panel", "shown": true])
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    tap(panel.buttons["Collapse"])
    XCTAssertTrue(pill.waitForExistence(timeout: 3))
    try server.send(["type": "playgroundCommand", "command": ["action": "controlsOnMac", "flag": true]])
    try await waitUntil(timeout: 5) { !self.panel.exists && !self.pill.exists }
    try await Task.sleep(for: .milliseconds(600))
    capture("mac-controls-hide-the-tuning-pill")
    assertNoDeck()
    summonTuning(on: "composer")
    XCTAssertTrue(pill.waitForExistence(timeout: 5))
    assertNoDeck()
    try server.send(["type": "playgroundCommand", "command": ["action": "controlsOnMac", "flag": true]])
    try await waitUntil(timeout: 5) { !self.pill.exists }
    server.stop()
    XCTAssertTrue(pill.waitForExistence(timeout: 5))
    assertNoDeck()
    try await exitThroughTuningMenu()
    try await waitUntil(timeout: 5) { !self.app.descendants(matching: .any)["playground-host-composer"].firstMatch.exists }
  }

  func testNamedFeelsApplyAndReplayThenRestoreNative() async throws {
    let server = try InProcessTuneSocketServer()
    defer { server.stop() }
    let port = try await server.start()
    let link = "opencode://tune?u=ws://127.0.0.1:\(port)/phone&c=\(server.code)"
    for appearance in ["dark", "light"] {
      proofAppearance = appearance
      let beforeLaunch = server.receivedMessages().count
      // The app's outer lab colour-scheme override is enabled by this environment;
      // otherwise it wins over the playground's preference with the system theme.
      launch(arguments: ["-tuning-enabled", "YES", "-tuning-playground", "transcript", "-tuning-link", link], environment: launchEnvironment)
      try await waitUntil(timeout: 10) {
        server.receivedMessages().dropFirst(beforeLaunch).contains { $0["type"] as? String == "hello" }
          && server.status["controlsOnMac"] as? Bool == true
      }
      try server.send(["type": "playgroundCommand", "command": ["action": "environment", "key": "appearance", "value": appearance]])
      try await waitUntil(timeout: 5) { server.status["appearance"] as? String == appearance }
      if appearance == "light" {
        XCTAssertLessThan(try app.darkFraction(in: CGRect(x: 0, y: app.frame.height * 0.4, width: 12, height: 100)), 0.5, "Light appearance must actually paint light pixels")
      }
      for index in [1, 2, 0] {
        let beforePreset = server.receivedMessages().count
        try server.send(["type": "preset", "key": "transcript.arrivals.presets", "index": index])
        try await waitUntil(timeout: 5) {
          server.receivedMessages().dropFirst(beforePreset).contains {
            guard $0["type"] as? String == "values", let values = $0["values"] as? [String: Any] else { return false }
            let value = values["transcript.textReveal.duration"]
            return index == 0 ? value is NSNull : (value as? Double) == (index == 1 ? 0.14 : 0.26)
          }
        }
        let echoes = server.receivedMessages().dropFirst(beforePreset).filter { ["value", "values"].contains($0["type"] as? String ?? "") }
        XCTAssertEqual(echoes.count, 1, "A card preset echoes as one committed batch")
        try await replay("stream", using: server)
        XCTAssertGreaterThan(server.status["frameCount"] as? Int ?? 0, 0)
        capture("\(appearance)-arrivals-feel-\(index)")
      }
      try server.send(["type": "playground", "playground": "composer"])
      try server.send(["type": "preset", "key": "composer.spacing.presets", "index": 2])
      try server.command("composerState", value: "keyboardUp")
      try await waitUntil(timeout: 8) { server.status["composerState"] as? String == "keyboardUp" }
      XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
      capture("\(appearance)-airy-composer-keyboard")
      try server.send(["type": "preset", "key": "composer.spacing.presets", "index": 0])
      app.terminate()
    }
  }
}
