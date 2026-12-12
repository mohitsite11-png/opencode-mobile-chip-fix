import ComposableArchitecture
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// OC-471: the request panel fits under the header as a pure function of the
/// room, laid out (`RequestPanelCap`), so nothing feeds back, winds up or
/// needs resetting.
@MainActor
struct RequestPanelFitTests {
  typealias Fit = RequestPanelFit

  /// Heights laid out by id.
  final class Heights {
    var values: [String: CGFloat] = [:]
  }

  private struct Part: View {
    let id: String
    let natural: CGFloat
    let floor: CGFloat
    let priority: Double
    let heights: Heights

    var body: some View {
      Color.blue
        .requestPanelPart(natural: natural, floor: floor, priority: priority)
        .background(GeometryReader { proxy in Color.clear.onAppear { heights.values[id] = proxy.size.height } })
    }
  }

  /// A permission (a fixed caption and buttons around a command) or a
  /// question page (a fixed header over its question and choices), capped.
  private func layOut(cap: CGFloat?, parts: [(id: String, natural: CGFloat, floor: CGFloat, priority: Double)]) -> [String: CGFloat] {
    let heights = Heights()
    let panel = RequestPanelCap(cap: cap) {
      RequestPanelFallback {
        VStack(spacing: 0) {
          Color.red.frame(height: 50)
          VStack(spacing: 0) {
            ForEach(parts, id: \.id) { part in
              Part(id: part.id, natural: part.natural, floor: part.floor, priority: part.priority, heights: heights)
            }
          }
          .layoutPriority(Fit.Priority.page)
        }
      } footer: {
        // The pinned actions.
        Color.gray.frame(height: 30)
          .background(GeometryReader { proxy in
            Color.clear.onAppear {
              heights.values["footerTop"] = proxy.frame(in: .named("panel")).minY
              heights.values["footerBottom"] = proxy.frame(in: .named("panel")).maxY
            }
          })
      }
      .background(GeometryReader { proxy in Color.clear.onAppear { heights.values["panel"] = proxy.size.height } })
    }
    .coordinateSpace(.named("panel"))
    let host = UIHostingController(rootView: panel.frame(width: 362).fixedSize())
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
    window.rootViewController = host
    window.makeKeyAndVisible()
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    window.isHidden = true
    return heights.values
  }

  private let command = (id: "command", natural: CGFloat(180), floor: RequestDockView.scrollFloor, priority: Fit.Priority.command)
  private let choices = (id: "choices", natural: CGFloat(150), floor: RequestDockView.scrollFloor, priority: Fit.Priority.choices)
  private let question = (id: "question", natural: CGFloat(110), floor: RequestDockView.questionFloor, priority: Fit.Priority.question)

  @Test func aPanelThatFitsKeepsItsNaturalHeights() {
    let heights = layOut(cap: 400, parts: [choices, question])
    #expect(heights["choices"] == 150)
    #expect(heights["question"] == 110)
    #expect(heights["panel"] == 340)
    #expect(layOut(cap: nil, parts: [command])["command"] == 180)
  }

  @Test func overflowComesOffTheCommandOrTheChoicesFirst() {
    let permission = layOut(cap: 182, parts: [command])
    #expect(permission["command"] == 102)
    #expect(permission["panel"] == 182)
    // Choices give up room before the question.
    let page = layOut(cap: 280, parts: [choices, question])
    #expect(page["choices"] == 90)
    #expect(page["question"] == 110)
    let tighter = layOut(cap: 200, parts: [choices, question])
    #expect(tighter["choices"] == 64)
    #expect(tighter["question"] == 56)
    #expect(tighter["panel"] == 200)
  }

  /// Past the floors the panel scrolls, capped at the room, its actions
  /// pinned below the scroll and fully on screen.
  @Test func pastTheFloorsThePanelScrollsWithItsActionsPinned() {
    let heights = layOut(cap: 120, parts: [choices, question])
    #expect(abs((heights["panel"] ?? 0) - 120) < 0.5, "\(heights)")
    #expect(abs((heights["footerBottom"] ?? 0) - 120) < 0.5, "\(heights)")
    #expect(abs((heights["footerTop"] ?? 0) - 90) < 0.5, "\(heights)")
    // Exactly at the floors it still squeezes, without scrolling.
    let atFloors = layOut(cap: 188, parts: [choices, question])
    #expect(atFloors["choices"] == 64)
    #expect(atFloors["question"] == 44)
    #expect(abs((atFloors["panel"] ?? 0) - 188) < 0.5, "\(atFloors)")
  }

  @Test func aNewPageFitsFromItsOwnHeightsAlone() {
    let first = layOut(cap: 240, parts: [(id: "choices", natural: 200, floor: 64, priority: Fit.Priority.choices), question])
    #expect(first["choices"] == 64)
    #expect(first["question"] == 96)
    // Nothing carries over from the squeezed page before it.
    let second = layOut(cap: 240, parts: [(id: "choices", natural: 70, floor: 64, priority: Fit.Priority.choices), (id: "question", natural: 50, floor: 44, priority: Fit.Priority.question)])
    #expect(second["choices"] == 70)
    #expect(second["question"] == 50)
  }

  @Test func theCapIsTheRoomLessTheHeaderAndTheComposersChrome() {
    // iPhone 17 Pro, keyboard up: 484 pt of room, a 52 pt header, 154 pt of pills, bar and margins.
    #expect(Fit.panelCap(room: 484, header: 52, chrome: 154) == 278)
    #expect(Fit.panelCap(room: 100, header: 52, chrome: 154) == 0)
    // Unmeasured: no cap.
    #expect(Fit.panelCap(room: 0, header: 52, chrome: 154) == nil)
    #expect(Fit.panelCap(room: 484, header: 52, chrome: 0) == nil)
  }

  /// The keyboard rising, an interactive dismissal dragging it back down and
  /// up, and settling: each frame's panel depends only on that frame's room,
  /// so the same room always gives the same panel and nothing oscillates.
  @Test func thePanelFollowsTheKeyboardWithoutHysteresis() {
    let header: CGFloat = 52, chrome: CGFloat = 254
    func commandHeight(room: CGFloat) -> CGFloat? {
      layOut(cap: Fit.panelCap(room: room, header: header, chrome: chrome), parts: [command])["command"]
    }
    let rising = stride(from: 700, through: 484, by: -24).map { CGFloat($0) }
    let dragged = Array(rising.reversed().prefix(5)) + Array(rising.suffix(5))
    var seen: [CGFloat: CGFloat] = [:]
    for room in rising + dragged + [484] {
      let height = commandHeight(room: room)
      if let earlier = seen[room] { #expect(height == earlier) }
      seen[room] = height ?? -1
    }
    #expect(commandHeight(room: 484) == 98)
    #expect(commandHeight(room: 700) == 180)
  }

  /// The composer's chrome is the composer area less the panel's room, the
  /// room read from the capsule with and without it in the same frame: as
  /// the room animates (or the panel changes height) the chrome holds still,
  /// so the cap one frame computes is the cap the next frame computes.
  @Test func theCapDoesNotDependOnThePanelsOwnHeight() {
    let bar: CGFloat = 60, pills: CGFloat = 94
    for room in stride(from: CGFloat(0), through: 356, by: 17.8) {
      let chrome = Fit.chrome(composer: pills + bar + room, capsule: bar + room, bar: bar)
      #expect(chrome == 154)
      #expect(Fit.panelCap(room: 484, header: 52, chrome: chrome) == 278)
    }
    // Unmeasured: no chrome, so no cap.
    #expect(Fit.chrome(composer: 0, capsule: 0, bar: 0) == 0)
  }

  /// The smallest iPhone (375 pt wide, an SE) at the largest accessibility
  /// size, keyboard up: a permission's caption, command and stacked buttons
  /// are far taller than the room. The panel stays within its cap and Allow
  /// Once and Always Allow stay wholly on screen inside it.
  @Test func atTheLargestTextOnTheSmallestPhoneAllowStaysOnScreen() async throws {
    let permission = OpenCodePermissionRequest(
      id: "per_ax5", sessionID: "ses_answer", action: "shell",
      resources: ["xcodebuild test -project OpenCode.xcodeproj -scheme OpenCode -destination 'platform=iOS Simulator' -only-testing:OpenCodeUITests"],
      save: ["xcodebuild test *"]
    )
    var initial = SessionFeature.State(
      server: .init(url: "http://127.0.0.1:4105", username: "", password: ""),
      session: OpenCodeSession(id: "ses_answer", title: "Answer", projectID: "proj", directory: "/tmp/answer", updatedAt: .now),
      cachedItems: []
    )
    initial.permissionRequests = [permission]
    initial.beginAnswering()
    // Inert: only the panel's layout is under test.
    let store = Store(initialState: initial) {
      Reduce<SessionFeature.State, SessionFeature.Action> { _, _ in .none }
    }
    let cap: CGFloat = 220
    let frames = Heights()
    let root = RequestPanelCap(cap: cap) {
      RequestDockView(store: store, isKeyboardUp: true)
    }
    .overlayPreferenceValue(RequestPanelFooterBounds.self) { anchor in
      GeometryReader { proxy in
        // Kept up to date: the panel rises into place after its first frame.
        Color.clear.onChange(of: anchor.map { proxy[$0] }, initial: true) { _, footer in
          frames.values["panel"] = proxy.size.height
          if let footer {
            frames.values["footerTop"] = footer.minY
            frames.values["footerBottom"] = footer.maxY
          }
        }
      }
    }
    .frame(width: 343)
    .environment(\.dynamicTypeSize, .accessibility5)
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 375, height: 667)
    let host = UIHostingController(rootView: root)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }
    host.view.layoutIfNeeded()
    // The content rises 28 pt on a spring after its first frame; on a loaded
    // simulator a fixed sleep caught it still a point or two low. Wait for
    // the rise to start and then come to rest.
    let docked = frames.values["footerBottom"]
    var last = frames.values
    var still = 0
    for _ in 0..<100 where still < 5 {
      try await Task.sleep(for: .milliseconds(50))
      host.view.layoutIfNeeded()
      let moved = frames.values["footerBottom"] != docked
      still = moved && frames.values == last ? still + 1 : 0
      last = frames.values
    }

    let panel = try #require(frames.values["panel"])
    #expect(panel <= cap + 0.5, "The panel stays within its room (\(panel) pt)")
    // Allow Once and Always Allow, stacked at this size, pinned at the bottom.
    let top = try #require(frames.values["footerTop"], "The actions are drawn: \(frames.values)")
    let bottom = try #require(frames.values["footerBottom"])
    #expect(top >= 0 && bottom <= panel + 0.5, "The actions \(top)–\(bottom) are inside the \(panel) pt panel")
    #expect(bottom - top >= 2 * 44, "Both actions are drawn whole (\(bottom - top) pt)")
  }

  @Observation.Observable
  final class Keyboard {
    var room: CGFloat = 700
    var measured: CGFloat = 0
    var easing = Fit.Easing()
  }

  /// A composer laid out as the session lays it: the header, the transcript,
  /// the pills, the panel's room (`RequestPanelFit.room`, from a measured
  /// height that lags the layout by a pass, as `requestPanelHeight` does)
  /// and the bar, overflowing centred when too tall; the panel drawn up from
  /// the bar's top under the cap.
  private struct Composer: View {
    let keyboard: Keyboard
    let frames: Heights
    static let header: CGFloat = 52, pills: CGFloat = 94, bar: CGFloat = 60

    var body: some View {
      let cap = Fit.panelCap(room: keyboard.room, header: Self.header, chrome: Self.pills + Self.bar)
      ZStack(alignment: .top) {
        // The composer area under the header, its overflow centred as
        // SwiftUI centres it, which carried it up over the header.
        VStack(spacing: 0) {
          Color.clear.frame(minHeight: 0)
          Color.clear.frame(height: Self.pills)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("screen")).minY } action: { frames.values["pills"] = $0 }
          Color.clear.frame(height: Fit.room(measured: keyboard.measured, cap: cap))
            .overlay(alignment: .bottom) {
              RequestPanelCap(cap: cap) {
                RequestPanelFallback {
                  VStack(spacing: 0) {
                    Color.red.frame(height: 50)
                    Color.blue.requestPanelPart(natural: 180, floor: 64, priority: Fit.Priority.command)
                  }
                } footer: {
                  Color.gray.frame(height: 30)
                }
              }
              .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("screen")) } action: { frame in
                frames.values["panel"] = frame.minY
                // As the session takes it: eased only for the panel's own
                // changes, never for one the cap made.
                let animates = keyboard.easing.eases(to: frame.height, cap: cap, keyboardUp: true)
                // A pass behind the layout, as a measurement is.
                let height = frame.height
                DispatchQueue.main.async {
                  withAnimation(animates ? .smooth(duration: 0.3) : nil) { keyboard.measured = height }
                }
              }
            }
          Color.clear.frame(height: Self.bar)
        }
        .frame(width: 362, height: keyboard.room - Self.header)
        .offset(y: Self.header)
        // The header, fixed at the top of the room.
        Color.clear.frame(height: Self.header)
      }
      .frame(width: 362, height: keyboard.room, alignment: .top)
      .coordinateSpace(.named("screen"))
    }
  }

  /// One measured height through `Easing`, outside `#expect` (it mutates).
  private func step(_ easing: inout Fit.Easing, to height: CGFloat, cap: CGFloat?, keyboardUp: Bool) -> Bool {
    easing.eases(to: height, cap: cap, keyboardUp: keyboardUp)
  }

  /// The keyboard changes the panel's height without ever reaching its cap:
  /// the command's own cap drops 300 → 180 as the bar takes the keyboard.
  /// That change, like one the cap made, lands with the room at once; only
  /// the panel's own content (arriving, a question expanding) eases.
  @Test func aKeyboardChangeBelowTheCapFollowsAtOnce() {
    var easing = Fit.Easing()
    // Arriving, then the panel's own content growing, keyboard down.
    #expect(step(&easing, to: 380, cap: 600, keyboardUp: false))
    #expect(step(&easing, to: 420, cap: 600, keyboardUp: false))
    // The keyboard rises: the command 300 → 180, the room 600 → 400, the
    // panel 420 → 300, nowhere near the cap.
    #expect(!step(&easing, to: 300, cap: 400, keyboardUp: true))
    // The room still settling as the keyboard finishes.
    #expect(!step(&easing, to: 300, cap: 384, keyboardUp: true))
    // A question expanding with the keyboard up and the room still.
    #expect(step(&easing, to: 340, cap: 384, keyboardUp: true))
    // The keyboard falls: the panel grows back, below the cap.
    #expect(!step(&easing, to: 460, cap: 600, keyboardUp: false))
    // Without a cap (unmeasured), the keyboard alone still counts.
    var uncapped = Fit.Easing()
    #expect(step(&uncapped, to: 420, cap: nil, keyboardUp: false))
    #expect(!step(&uncapped, to: 300, cap: nil, keyboardUp: true))
    #expect(step(&uncapped, to: 320, cap: nil, keyboardUp: true))
  }

  /// A height the cap set never eases, and nor does the next change after it.
  @Test func aCappedHeightFollowsAtOnce() {
    var easing = Fit.Easing()
    #expect(step(&easing, to: 200, cap: 400, keyboardUp: true))
    #expect(!step(&easing, to: 400, cap: 400, keyboardUp: true))
    #expect(!step(&easing, to: 380, cap: 400, keyboardUp: true))
    #expect(step(&easing, to: 360, cap: 400, keyboardUp: true))
  }

  /// The keyboard rising and falling in steps, and an interactive drag back
  /// and forth: after every layout pass, before the panel's measured height
  /// catches up, and on the frames that follow, neither the panel nor the
  /// pills reach into the header.
  @Test func asTheKeyboardMovesThePanelNeverReachesTheHeader() async throws {
    let keyboard = Keyboard()
    let frames = Heights()
    let host = UIHostingController(rootView: Composer(keyboard: keyboard, frames: frames).fixedSize())
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    host.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(100))
    host.view.layoutIfNeeded()

    let rising = stride(from: CGFloat(700), through: 330, by: -37).map { $0 }
    let steps = rising + rising.reversed() + [330, 700, 330] + stride(from: CGFloat(330), through: 520, by: 19) + stride(from: CGFloat(520), through: 330, by: -19)
    for room in steps {
      keyboard.room = room
      host.view.setNeedsLayout()
      host.view.layoutIfNeeded()
      let header = Composer.header
      let panelTop = try #require(frames.values["panel"])
      let pillsTop = try #require(frames.values["pills"])
      #expect(panelTop >= header - 0.5, "room \(room): the panel's top \(panelTop) stays under the header's bottom \(header)")
      #expect(pillsTop >= header - 0.5, "room \(room): the pills' top \(pillsTop) stay under the header's bottom \(header)")
      // And on the frames that follow, while anything eases.
      for _ in 0..<3 {
        try await Task.sleep(for: .milliseconds(16))
        host.view.layoutIfNeeded()
        let later = try #require(frames.values["pills"])
        #expect(later >= header - 0.5, "room \(room), a frame later: the pills' top \(later) stays under the header")
      }
    }
  }
}
