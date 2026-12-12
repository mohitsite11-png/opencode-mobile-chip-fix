import ComposableArchitecture
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// New Session keeps its words at accessibility sizes, beside the drawer's
/// call button and Settings, wherever they fit at their smallest scale
/// (0.7): on a phone about 414 pt wide or wider. Narrower, they can't, and it's a circle
/// like its neighbours rather than “New S…”.
@MainActor
@Suite(.serialized)
struct DrawerNewSessionFitTests {
  @Test(arguments: [(393, false), (402, false), (420, true), (440, true)] as [(CGFloat, Bool)])
  func newSessionKeepsItsWordsWhereverTheyFitBesideTheCallButton(screen: CGFloat, fits: Bool) async throws {
    let width = LockIsolated<CGFloat>(0)
    let height = DrawerTunables.footerHeight.value
    let root = HStack(spacing: 0) {
      DrawerNewSessionLabel()
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width.setValue($0) }
      Spacer(minLength: 12)
      // The call button and Settings: two `footerHeight` squares.
      Color.clear.frame(width: 2 * height, height: height)
    }
    .padding(.horizontal, DrawerMetrics.rowEdge)
    .frame(width: min(screen * 0.75, 400))
    .environment(\.dynamicTypeSize, .accessibility5)

    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: screen, height: 300)
    let host = UIHostingController(rootView: root)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    for _ in 0..<4 {
      host.view.layoutIfNeeded()
      try await Task.sleep(for: .milliseconds(40))
    }
    if fits {
      #expect(width.value >= 130, "\(screen) pt: New Session is \(width.value) pt wide")
    } else {
      #expect(width.value == height, "\(screen) pt: New Session is \(width.value) pt wide")
    }
  }
}
