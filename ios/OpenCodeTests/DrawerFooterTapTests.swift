import ComposableArchitecture
import Foundation
import Sharing
import Testing
import UIKit
@testable import OpenCode

/// Rows scrolled beneath New Session, Call and Settings never steal their taps:
/// `DrawerListCollectionView` turns away touches across the full footer band
/// (`safeArea.bottom + footerReach`), both at rest and while scrolled, and
/// `DrawerFooterHitTarget` maps any turned-away tap inside a button's frame
/// back to that button while swallowing margins and gaps.
@MainActor
struct DrawerFooterTapTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  private func session(_ id: String, updated: TimeInterval) -> OpenCodeSession {
    OpenCodeSession(
      id: id,
      title: "Session \(id)",
      projectID: "p",
      directory: "/project",
      updatedAt: Date(timeIntervalSince1970: updated)
    )
  }

  private func makeList(
    sessionCount: Int = 25,
    search: DrawerSearchState = DrawerSearchState(),
    footerReach: CGFloat = 25,
    bottomGap: CGFloat = 37
  ) -> (controller: DrawerListController, container: UIView) {
    let state = withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      HomeFeature.State(
        server: server,
        snapshot: .init(
          projects: [],
          sessions: (0..<sessionCount).map { session("s\($0)", updated: TimeInterval($0)) },
          activeSessionIDs: []
        )
      )
    }
    let inputs = DrawerListInputs(
      selectedSessionID: nil,
      reducedMotion: false,
      increasedContrast: false,
      isDrawerVisible: true,
      customBottom: false,
      hardBottomEdge: false,
      topGap: 4,
      bottomGap: bottomGap,
      footerReach: footerReach,
      style: DrawerListStyle()
    )
    let controller = DrawerListController(
      store: Store(initialState: state) { HomeFeature() },
      pinDrag: DrawerPinDrag(),
      timeReveal: DrawerTimeReveal(),
      headerScroll: DrawerHeaderScrollState(),
      shortcutMotion: DrawerShortcutMotion(),
      serverSwap: ServerSwapMotion(),
      search: search,
      inputs: inputs,
      actions: DrawerListActions(
        select: { _ in },
        menu: { _, _ in UIMenu(children: []) },
        openCatchUp: {},
        openWhatsNew: {}
      )
    )
    controller.loadViewIfNeeded()
    let container = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 600))
    controller.view.frame = container.bounds
    container.addSubview(controller.view)
    controller.update(inputs: inputs, safeArea: UIEdgeInsets(top: 60, left: 0, bottom: 48, right: 0))
    controller.view.layoutIfNeeded()
    controller.collectionView.layoutIfNeeded()
    return (controller, container)
  }

  /// Both the bar's safe area (lower half) and `footerReach` (upper half) are
  /// outside the collection view's hit region, at rest and after scrolling, so
  /// a row scrolled behind New Session can never be hit-tested.
  @Test func rowsUnderFooterNeverReceiveHits() throws {
    let (controller, container) = makeList(footerReach: 25)
    _ = container
    let list = try #require(controller.collectionView as? DrawerListCollectionView)
    #expect(list.footerBand == 73, "48 pt safeArea.bottom + 25 pt footerReach")

    // Scroll so session rows sit directly behind the footer (y >= 527 in the 600 pt view).
    list.contentOffset.y = 180
    list.layoutIfNeeded()

    let upperHalfHit = controller.view.hitTest(CGPoint(x: 90, y: 530), with: nil)
    #expect(upperHalfHit === controller.view, "Upper half of New Session turns away list hits")

    let lowerHalfHit = controller.view.hitTest(CGPoint(x: 90, y: 560), with: nil)
    #expect(lowerHalfHit === controller.view, "Lower half of New Session turns away list hits")

    let marginHit = controller.view.hitTest(CGPoint(x: 8, y: 550), with: nil)
    #expect(marginHit === controller.view, "Leading margin beside New Session turns away list hits")

    let bottomHit = controller.view.hitTest(CGPoint(x: 150, y: 590), with: nil)
    #expect(bottomHit === controller.view, "Area below buttons turns away list hits")

    let aboveHit = controller.view.hitTest(CGPoint(x: 90, y: 515), with: nil)
    let aboveHitsList = aboveHit?.isDescendant(of: list) == true
    #expect(aboveHitsList, "Rows above the footer band still take touches")
  }

  /// While search owns the keyboard, the footer buttons fade out and the list
  /// takes touches across its full height again.
  @Test func focusedSearchReleasesFooterHitSuppression() throws {
    let search = DrawerSearchState()
    let (controller, container) = makeList(search: search, footerReach: 25)
    _ = container
    let list = try #require(controller.collectionView as? DrawerListCollectionView)

    let blocked = controller.view.hitTest(CGPoint(x: 90, y: 555), with: nil)
    #expect(blocked === controller.view)

    search.isFocused = true
    let allowed = controller.view.hitTest(CGPoint(x: 90, y: 555), with: nil)
    let allowedHitsList = allowed?.isDescendant(of: list) == true
    #expect(allowedHitsList, "Focused search lets list rows take touches")

    search.isFocused = false
    let blockedAgain = controller.view.hitTest(CGPoint(x: 90, y: 555), with: nil)
    #expect(blockedAgain === controller.view)
  }

  /// A horizontal drawer pan starting on the footer band closes the drawer
  /// instead of firing the fallback tap.
  @Test func footerTapYieldsToDrawerPan() throws {
    let (controller, container) = makeList()
    _ = container
    let tap = try #require(controller.footerTap)
    let pan = DirectionalPanGestureRecognizer(target: nil, action: nil)
    #expect(controller.gestureRecognizer(tap, shouldRequireFailureOf: pan))
    #expect(!controller.gestureRecognizer(tap, shouldRequireFailureOf: UITapGestureRecognizer(target: nil, action: nil)))
  }

  /// `DrawerFooterHitTarget` resolves New Session, Call and Settings across
  /// their full height and returns nil in margins, gaps and outside the row.
  @Test func footerHitTargetMapsButtonsAndSwallowsGaps() {
    func hit(_ x: CGFloat, _ y: CGFloat, showsCall: Bool = true, newSessionWidth: CGFloat = 152) -> DrawerFooterHitTarget? {
      DrawerFooterHitTarget.target(
        at: CGPoint(x: x, y: y),
        drawerWidth: 300,
        rowEdge: 16,
        rowBottom: 23,
        controlsHeight: 50,
        newSessionWidth: newSessionWidth,
        trailingSlotWidth: 50,
        showsCall: showsCall
      )
    }

    // New Session spans x: 16...168, y: 23...73.
    #expect(hit(16, 23) == .newSession)
    #expect(hit(90, 70) == .newSession)
    #expect(hit(168, 73) == .newSession)
    #expect(hit(90, 70, newSessionWidth: 0) == nil)

    // Call spans x: 184..<234 when shown; empty gap when hidden.
    #expect(hit(200, 50, showsCall: true) == .call)
    #expect(hit(200, 50, showsCall: false) == nil)

    // Settings spans x: 234...284.
    #expect(hit(234, 50) == .settings)
    #expect(hit(284, 70) == .settings)

    // Margins, gap between New Session and Call, below and above the row.
    #expect(hit(8, 50) == nil)
    #expect(hit(176, 50) == nil)
    #expect(hit(292, 50) == nil)
    #expect(hit(90, 12) == nil)
    #expect(hit(90, 80) == nil)
  }
}
