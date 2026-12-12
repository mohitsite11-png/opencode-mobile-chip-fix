import Foundation
import XCTest

/// OC-360 (a tester's pick ran on another model): the model the composer
/// shows is the one each prompt's turn starts on, against `scripts/session-lab.py`,
/// which records the session's model at each prompt and at a queued one's
/// delivery. Covers a switch from another client while open and while away,
/// a pick, a pick kept across leaving, a pick mid-run then Steer, and a pick
/// mid-run then Queue (by design that turn starts on the run's model). Each
/// step prints an `OC360:` line.
@MainActor
final class ModelPickAppliesLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_CACHED_HOME_SNAPSHOT"] = #"{"serverID":"lab","snapshot":{"projects":[],"sessions":[],"activeSessionIDs":[]}}"#
    return environment
  }

  private let root = "ses_approval_root"
  private var title: XCUIElement { app.buttons["session-title"] }
  private var chip: XCUIElement { app.buttons["composer-model"] }
  private var message: XCUIElement { answerField(named: "Message") }
  private var log: [String] = []

  private func note(_ line: String) {
    log.append(line)
    print("OC360: \(line)")
  }

  private func chipValue() -> String {
    if !chip.exists, message.exists { tap(message) }
    return chip.waitForExistence(timeout: 3) ? (chip.value as? String) ?? "?" : "?"
  }

  private func labState() async throws -> [String: Any] {
    let data = try await fixture(path: "/lab/state")
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  private func post(_ text: String) async throws -> [String: Any]? {
    let posts = try await labState()["promptPosts"] as? [[String: Any]] ?? []
    return posts.last { $0["text"] as? String == text && $0["outcome"] as? String == "admitted" }
  }

  private func modelID(_ value: Any?) -> String {
    guard let ref = value as? [String: Any] else { return "nil" }
    return "\(ref["providerID"] ?? "?")/\(ref["id"] ?? "?")" + ((ref["variant"] as? String).map { "#\($0)" } ?? "")
  }

  /// Another client (the Mac) switches the session's model.
  private func outsideSwitch(_ id: String, provider: String) async throws {
    var request = URLRequest(url: try XCTUnwrap(URL(string: serverURL + "/api/session/\(root)/model")))
    request.httpMethod = "POST"
    request.httpBody = try JSONSerialization.data(withJSONObject: ["model": ["id": id, "providerID": provider]])
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let (_, response) = try await URLSession.shared.data(for: request)
    note("outside switch to \(provider)/\(id): HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
  }

  private func expand() async throws {
    if !chip.exists { tap(message) }
    XCTAssertTrue(chip.waitForExistence(timeout: 10))
  }

  private func pick(_ rowID: String, named name: String) async throws {
    try await expand()
    try await waitUntilStill([chip])
    tap(chip)
    let list = app.descendants(matching: .any)["model-list"]
    try await waitUntil(timeout: 5) { list.exists }
    try await Task.sleep(for: .milliseconds(600))
    let row = app.buttons["model-row-\(rowID)"]
    let target = row.exists ? row : app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
    if !target.isHittable { app.swipeUp() }
    XCTAssertTrue(target.waitForExistence(timeout: 5), "row \(rowID)")
    tap(target)
    try await waitUntil(timeout: 5) { !list.exists }
    try await Task.sleep(for: .milliseconds(500))
    let posts = (try await labState()["promptPosts"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
    note("picked \(rowID); chip now \(chipValue()); field “\((message.value as? String) ?? "")”; lab posts \(posts)")
  }

  private func send(_ text: String, queue: Bool = false, typed: Bool = false) async throws -> String {
    try await expand()
    if !typed { try await type(text) }
    let shown = chipValue()
    let send = button("Send message")
    XCTAssertTrue(send.waitForExistence(timeout: 3))
    if queue {
      note("before queue: send label \(send.label)")
      send.press(forDuration: 0.8)
      if !button("Queue").waitForExistence(timeout: 2) { send.press(forDuration: 1.0) }
      XCTAssertTrue(button("Queue").waitForExistence(timeout: 3))
      try await Task.sleep(for: .milliseconds(600))
      tap(button("Queue"))
    } else {
      // A pick in the model list once left Send's accessibility frame over
      // the whole composer, so taps aimed by it (VoiceOver's, XCTest's) missed.
      XCTAssertLessThanOrEqual(send.frame.width, 60, "Send keeps its own frame: \(send.frame)")
      tap(send)
    }
    return shown
  }

  private func type(_ text: String) async throws {
    try await expand()
    if !app.keyboards.firstMatch.exists { tap(message) }
    try await Task.sleep(for: .milliseconds(800))
    message.typeText(text)
    if (message.value as? String)?.contains(text) != true {
      tap(message)
      try await Task.sleep(for: .milliseconds(800))
      message.typeText(text)
    }
    note("typed “\(text)”: field \((message.value as? String) ?? "?")")
  }

  /// `runsOn`: the model the prompt's turn should start on, by the chip's name.
  private func check(_ text: String, shown: String, runsOn expected: String, delivered: Bool = false) async throws {
    try await waitForLab("prompt \(text)", timeout: 20) { state in
      let posts = state["promptPosts"] as? [[String: Any]] ?? []
      return posts.contains { $0["text"] as? String == text && (!delivered || $0["deliveredModel"] != nil) }
    }
    let record = try await post(text)
    let state = try await labState()
    note("\(text): chip at send “\(shown)”; session model at prompt \(modelID(record?["model"])); delivered on \(modelID(record?["deliveredModel"])); delivery \(record?["delivery"] ?? "?"); lab now \(modelID(state["sessionModel"]))")
    let ran = modelID(record?[delivered ? "deliveredModel" : "model"])
    XCTAssertTrue(ran.hasPrefix(expected), "\(text) ran on \(ran), expected \(expected)")
  }

  private func leaveAndReturn(_ between: () async throws -> Void = {}) async throws {
    if app.keyboards.firstMatch.exists { transcriptList.swipeDown(velocity: .slow) }
    try await openDrawer()
    tap(drawerRow("ses_lab_other_upload"))
    try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Upload tests") }
    try await Task.sleep(for: .milliseconds(800))
    try await between()
    try await openDrawer()
    tap(drawerRow(root))
    try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Session rendering lab") }
  }

  private func waitForIdle() async throws {
    try await waitForLab("idle", timeout: 40) { $0["running"] as? Bool == false && $0["promptRunning"] as? Bool != true }
    try await Task.sleep(for: .seconds(1.5))
  }

  func testComposerModelMatchesTheModelEachPromptRunsOn() async throws {
    continueAfterFailure = true
    app.terminate()
    try await reset(mode: "markdown")
    _ = try await fixture(path: "/lab/models", body: ["catalog": "picker"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    launch(arguments: interfaceStyleArguments("dark") + ["-lab-reset-model-preferences"])
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    if !(title.waitForExistence(timeout: 3) && title.label.hasPrefix("Session rendering lab")) {
      try await openDrawer()
      tap(drawerRow(root))
    }
    try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Session rendering lab") }
    try await expand()
    try await waitUntil(timeout: 10) { self.chipValue().hasPrefix("Cirrus 4") }
    note("start: chip \(chipValue())")

    // 1. Another client switches the open session's model.
    try await outsideSwitch("basalt-pro", provider: "opencode")
    try? await waitUntil(timeout: 8) { self.chipValue().hasPrefix("Basalt Pro") }
    note("1: chip after outside switch \(chipValue())")
    var shown = try await send("p1 after outside switch")
    try await check("p1 after outside switch", shown: shown, runsOn: "opencode/basalt-pro")
    try await waitForIdle()

    // 2. An explicit pick, then send.
    try await pick("opencode/ember-3", named: "Ember 3")
    shown = try await send("p2 after pick")
    try await check("p2 after pick", shown: shown, runsOn: "opencode/ember-3")
    try await waitForIdle()

    // 3. Pick, leave for another session, come back, send.
    try await pick("halcyon/wren-2", named: "Wren 2")
    try await leaveAndReturn()
    try await expand()
    note("3: chip on return \(chipValue())")
    shown = try await send("p3 pick then leave")
    try await check("p3 pick then leave", shown: shown, runsOn: "halcyon/wren-2")
    try await waitForIdle()

    // 4. Another client switches while the phone is on another session; send right away on return.
    try await leaveAndReturn { try await self.outsideSwitch("basalt-pro", provider: "opencode") }
    try await expand()
    note("4: chip on return \(chipValue())")
    shown = try await send("p4 outside switch while away")
    try await check("p4 outside switch while away", shown: shown, runsOn: "opencode/basalt-pro")
    try await Task.sleep(for: .seconds(2))
    note("4: chip 2 s later \(chipValue())")
    try await waitForIdle()

    // 5. Pick mid-run and steer.
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 6000])
    shown = try await send("p5a start a run")
    try await check("p5a start a run", shown: shown, runsOn: "opencode/basalt-pro")
    try await Task.sleep(for: .seconds(1))
    if app.keyboards.firstMatch.exists { transcriptList.swipeDown(velocity: .slow) }
    try await pick("halcyon/lumen-r1", named: "Lumen R1")
    shown = try await send("p5b steer after pick")
    try await check("p5b steer after pick", shown: shown, runsOn: "halcyon/lumen-r1")
    try await waitForIdle()

    // 6. Pick mid-run, Queue it, and leave before it starts.
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 5000])
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 30000])
    shown = try await send("p6a start a run")
    try await check("p6a start a run", shown: shown, runsOn: "halcyon/lumen-r1")
    try await Task.sleep(for: .seconds(1))
    try await type("p6b queued after pick")
    try await pick("opencode/ember-3", named: "Ember 3")
    let kept = (message.value as? String)?.contains("p6b") == true
    shown = try await send("p6b queued after pick", queue: true, typed: kept)
    try await Task.sleep(for: .seconds(1))
    try await leaveAndReturn { try await Task.sleep(for: .seconds(7)) }
    // By design (docs/composer.md, Applying picks), a queued send never switches the
    // run it waits behind; its turn starts on the session's model, and its pick
    // applies once the phone sees the message start (here, on return).
    try await check("p6b queued after pick", shown: shown, runsOn: "halcyon/lumen-r1", delivered: true)
    try await Task.sleep(for: .seconds(2))
    let state = try await labState()
    note("6: chip on return \(chipValue()); lab now \(modelID(state["sessionModel"]))")
    let switches = (state["modelSwitches"] as? [[String: Any]] ?? []).map { modelID($0["model"]) }
    note("switches: \(switches)")

    let attachment = XCTAttachment(string: log.joined(separator: "\n"))
    attachment.name = "oc360-log"
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
