# `OpenCode/Drawer`: Home Coordinator, Session Drawer, Catch Up & Notices

Spec: [docs/drawer-and-settings.md](../../docs/drawer-and-settings.md).

## What lives here

- **Home coordinator & drawer list:** `HomeFeature.swift`, `HomeView.swift` (stored properties, layout, lifecycle, Catch Up), `HomeView+Drawer.swift` (the drawer's chrome, the list's inputs and row menus), `SessionRowMenu.swift` (a session row's hold menu, one definition for the drawer and the Inbox Sidebar).
- **Drawer pieces split out of `HomeView`:** `CatchUpChrome.swift`, `DrawerStyle.swift` (metrics, text styles, section headers, `DrawerTunables`), `DrawerPinDrag.swift` + `DrawerPinDrag+Geometry.swift` (drag to pin), `DrawerDragDiagnostics.swift` (internal builds' hold and drag trail for the Troubleshooting export), `DrawerRowInteraction.swift`, `DrawerBackdrops.swift`.
- **Session list (a `UICollectionView`):** `DrawerListController.swift` (the collection view, observation flush, reveal spring, pin-drag wiring, Catch Up VoiceOver focus, `DrawerListView`), `DrawerListModel.swift` (rows from Home's state), `DrawerListSessionCell.swift` (row layout, card-edge fade), `DrawerListCellParts.swift` (ring, tile, fading title), `DrawerListSupportCells.swift` (headers, hosted Catch Up / What's New / empty rows), `DrawerListPerfProbe.swift`. Cells reuse `DrawerRowInteraction`'s row view and `DrawerSectionHeaderTag.MarkerView`, which `DrawerPinDrag` finds rows and headers by. A new row element goes in the cell, never a hosted SwiftUI row.
- **Inbox Sidebar (experimental):** `InboxSidebarFeature.swift` (Archive), `InboxSidebarFeature+Archived.swift` (the Archived page's list, search, paging, Unarchive), `InboxSidebarFeature+Selection.swift` (Select: the selection and its bulk actions, a few requests at a time), `InboxSidebarList.swift`, `InboxSidebarSelectionBar.swift` (Select, the selection's header and action bar), `ArchivedSessionsPage.swift` (the Archived row, the drawer's navigation stack `DrawerNavigation` and the page, which the default drawer's Archived row opens too).
- **Project icons:** `ProjectIcon.swift` (project metadata and icon loading).
- **Frame-locked drawer & Catch Up container:** `SessionDrawerContainer.swift`, `SessionDrawerContainer+Reveal.swift` (which pan is a time reveal, and its always-sent end), `DirectionalPanGestureRecognizer.swift` (the drawer's pan and what it yields to), `DrawerMotion.swift`, `DrawerPeek.swift`, `DrawerButton.swift`, `DrawerSearchPill.swift`, `DrawerKeyboardHold.swift`, `CatchUpStack.swift`, `CatchUpDriftField.swift` (the stack's Metal backdrop), `CatchUpFinish.swift` (the last card closing Catch Up and the drawer row's All Caught Up moment).
- **Server switcher & in-app notices:** `ServerSwitcher.swift` (`DrawerTitle.Presentation`, `switchableServers`), `InAppNotices.swift`.
- **Does not belong here:** Settings pages (`Settings/`), push notification extension models (`System/Notifications/`), or Developer Mode trace uploads (`Diagnostics/Traces/HomeFeature+Traces.swift`).

## Canonical primitives (reuse, don't duplicate)

- **UIKit card transform:** `SessionDrawerContainer` owns per-frame drawer drag and Catch Up card transforms in UIKit outside SwiftUI so dragging never invalidates `HomeView` or rebuilds `SessionView`, notifying the reducer only when a gesture settles.
- **Back-swipe & pan arbitration:** Reuse `BackSwipeRules` and `DirectionalPanGestureRecognizer` from `Core/BackSwipe.swift`.
- **Hot attention set:** `HomeFeature.attentionDirectories` bounds which project directories may be polled for pending requests.

## Invariants & traps

- **Never fan out `location[directory]` reads:** A `location[directory]`-scoped read boots that directory's server service graph and MCP processes. Only query directories in `HomeFeature.attentionDirectories`.
- **1 MB device stack limit:** `HomeView.Body` must stay type-erased (`SWIFT_ENABLE_OPAQUE_TYPE_ERASURE: true`, guarded by `SessionHeaderStyleTests`). Keep `HomeView` sections in small helper structs.
- **Drawer title privacy:** `DrawerTitle` (`ServerSwitcher.swift`) always shows the server's friendly name, never its raw URL or address.
- **Haptics:** Committing the drawer open/shut plays `.snap`; crossing a drag act point plays `.threshold`.

## Verification

- Unit: `HomeFeatureTests`, `CatchUpTests`, `DrawerActivityTests`, `DrawerKeyboardTests`, `DrawerDragDiagnosticsTests`, `DrawerSpinnerTests`, `WorkingOrderTests`, `ServerSwitchingTests`, `InAppNoticeTests`, `InboxSidebarTests`, `InboxSidebarArchivedTests`, `SessionRowMenuTests`, `InboxSidebarSelectionTests`.
- UI: `~/bin/mac-sim-lease -- scripts/test-tier.sh area drawer`.
