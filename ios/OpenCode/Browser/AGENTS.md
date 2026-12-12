# `OpenCode/Browser`: Experimental In-App Browser

Spec: [docs/experiments.md](../../docs/experiments.md).

## What lives here

- `BrowserFeature.swift` (TCA reducer for in-app web navigation, page context extraction, and actions).
- `BrowserView.swift` & `BrowserWebViews.swift` (UIKit `WKWebView` wrapper and toolbar chrome).
- `BrowserLinkPolicy.swift` (URL routing rules: in-app browser vs native app handoff vs external Safari).
- `BrowserPageContext.swift` (active page metadata/selection attachment back into the session composer).
- `LinkMenu.swift` (context menu actions for links).
- **Does not belong here:** Static link preview unfurling (`Media/LinkPreviews/`) or agent file viewing (`Media/AgentFiles/`).

## Canonical primitives (reuse, don't duplicate)

- **Stack page hosting & back swipe:** Browser pages push onto `SessionPageStack` (`Session/SessionPageStack.swift`) with `yieldsBackSwipe` set while the `WKWebView` has back history (`canGoBack`), so edge swipes step back through web history before popping the browser page.

## Invariants & traps

- **Experimental gating:** In-app browser features are governed by `ExperimentalFeature` (`Settings/Experimental/`) and `docs/experiments.md`.
- **Untrusted web content:** Page titles, URLs, and extracted text come from arbitrary web pages; never log page contents or URLs to `AppLog`.
- **No `.layerEffect` over `WKWebView`:** `BrowserWebViews.swift` hosts a UIKit `WKWebView`; never apply SwiftUI `.layerEffect` over it.

## Verification

- Unit: `BrowserTests`.
- UI: `BrowserLabTests`, `OpenLinksInAppsLabTests` (`~/bin/mac-sim-lease -- scripts/test-tier.sh area media`).
