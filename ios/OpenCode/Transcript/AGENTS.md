# `OpenCode/Transcript`: UIKit Transcript, Markdown, Math & Scroll Physics

Specs: [docs/transcript.md](../../docs/transcript.md), [docs/transcript-flicker.md](../../docs/transcript-flicker.md), [docs/motion-tooling.md](../../docs/motion-tooling.md).

## What lives here

- **Collection view & row hosting:** `TranscriptListViewController.swift`, `TranscriptListView.swift`, `TranscriptListRows.swift`, `TranscriptEntry.swift`, `TranscriptEntryView.swift`, `MarkLoadingView.swift`, `TranscriptMarkHandoff.swift` (delayed loading mark and crossfade to the first messages).
- **Scroll physics & anchors:** `TranscriptScrollBehavior.swift` (`TranscriptScrollGeometry`), `NewMessagesMark.swift`, `HorizontalOverflowFade.swift`.
- **Markdown, math & inline links:** `MarkdownBlockView.swift`, `MathRendering.swift`, `MathSyntax.swift`, `InlineLinkIcons.swift`, `LinkPreviewViews.swift`.
- **Reply text selection:** `TranscriptReplySelectionView.swift` (the reply's one `UITextInput`, handles, loupe, menu), `TranscriptSelectionAnchor.swift` (leaves reporting SwiftUI's `Text.Layout`), `TranscriptSelectionText.swift` (leaves and the reply document: copy and quote text), `TranscriptSelectionAutoscroller.swift`, `TranscriptListViewController+TextSelection.swift` (gestures, autoscroll, follow/browse).
- **Messages, tools & notices:** `TranscriptUserMessage.swift`, `UserMessageRun.swift`, `InlineRows.swift`, `TranscriptNoticeKind.swift`, `ModelSwitchRule.swift`, `TranscriptTimeStamps.swift`, `AgentMessageReveal.swift`, `RunError.swift`, `RunErrorRow.swift`, `RunErrorState.swift`.
- **Motion probes:** `MotionAudit.swift` (also compiled into `OpenCodeUITests`), `TranscriptMotionTrace.swift`, `TranscriptLayoutProbe.swift`.
- **Does not belong here:** Full-screen image/file viewers or Mermaid web renderer (`Media/`), session header/page stack (`Session/`), or composer input (`Composer/`).

## Canonical primitives (reuse, don't duplicate)

- **Scroll geometry:** `TranscriptScrollGeometry` in `TranscriptScrollBehavior.swift` owns distance-from-bottom, following thresholds, and browsing anchor math — never compute raw `contentSize.height - contentOffset.y` inline in view controllers or cells.
- **Cell disclosure & UI state:** `TranscriptDisclosureState` holds per-row expansion and disclosure state outside TCA stores.
- **Selectable reply text:** text in a reply row is a leaf of the reply's selection: apply `.selectableTranscriptText(part:)` (or `.selectableTranscriptImage()`), never `.textSelection(.enabled)`, and give the leaf a matching entry in `TranscriptSelectionDocument.make` (same presentation: `TranscriptSelectionText.presented`). Outside replies the same modifier falls back to `.textSelection(.enabled)`.
- **Motion audit detector:** `MotionAudit.swift` defines `MotionFrame` and jump detection shared by live `MotionWatch` (`Diagnostics/Traces/`) and `MotionAuditTests` (`OpenCodeUITests/`).

## Invariants & traps

- **No stores in cells:** Hosted collection-view cells receive `Equatable` value models and action closures only, never a TCA `Store`.
- **No `.layerEffect` over hosted UIKit views:** Never attach SwiftUI `.layerEffect` over `TranscriptListView` or hosted UIKit cells.
- **Stable row identities & streaming reconciliation:** Keep message, tool, and steering identities stable across SSE updates and REST snapshot reconciliations so steering promotion (`PromotionMorphTests`) and streamed text reveal (`AgentMessageReveal`) animate in one continuous motion without flicker.
- **Selection geometry is SwiftUI's own layout:** never re-typeset reply text to find glyphs (TextKit/Core Text drift); read the leaf's `Text.Layout` (`TranscriptSelectionAnchorView`). Images in the drawn text (Link Icon slots, typeset formulas) are atomic `TranscriptSelectionLeaf.Segment`s. The selection view never becomes first responder (the keyboard must not move) and takes touches only near its handles. Nothing selection-related runs while nothing is selected: leaves mount their anchors only in a turn `TranscriptSelectionArming` arms (the touched one and the selected one); code that needs a leaf's geometry arms its turn first (`armReplySelection`).
- **Growth frames reuse the row's measurement:** `RowGrowth` frames never reassign a cell's content configuration; every visible cell answers from its last SwiftUI measurement (`TranscriptHostingCell.reusesMeasurement`) while the batch update re-sizes the growing rows (without it, cells aren't re-asked their height). Content that changes size on its own must say so first (`imageContentRevised`), which also clears that measurement.
- **SwiftMath font stripping:** The app only typesets math in Latin Modern (`MathRendering.swift`); `Project.swift` strips other bundled SwiftMath fonts in a post-build script.

## Verification

- Unit: `TranscriptSelectionTests`, `TranscriptEntryTests`, `TranscriptScrollBehaviorTests`, `TranscriptLayoutTests`, `TranscriptBenchmarkTests`, `MarkdownBlockTests`, `MathAndMermaidTests`, `InlineRowsTests`, `InlineLinkIconsTests`, `UserMessageRunTests`, `PromotionMorphTests`, `AgentRevealAndOrbModelTests`, `RunErrorTests`, `ModelSwitchRuleTests`, `TranscriptTimeStampsTests`, `NewMessagesTests`, `NewMessagesListTests`.
- UI: `~/bin/mac-sim-lease -- scripts/test-tier.sh area transcript` (selection: `TranscriptSelectionLabTests`, and `DrawerTextSelectionLabTests` in the drawer tier).
