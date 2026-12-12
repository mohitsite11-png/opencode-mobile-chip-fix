# Transcript

How the session transcript renders and moves. Read this before touching
`OpenCode/Transcript/`, `TranscriptListViewController`, `TranscriptEntry`, or the
session-lab checkpoints. Each section states the intended behaviour, the rules a
change must keep, and the tests that pin them.

## Cells

- A stream gap abandons the in-flight REST refresh and its delta accumulators;
  reconnect reads a fresh window rather than accepting a pre-gap response.
  Rendered SSE-only rows remain protected until durable settlement.
- `/api/event` has no resume, so the deltas sent during a gap are gone. A text row
  that streamed before the gap has no accumulator after it: `.textDelta` leaves that
  row as it is (never restarting it from the first post-gap delta, which shrank it to
  its tail, nor appending past the hole) until `.textEnded` brings the whole text.
  A part with no row yet still starts from its first delta if the socket missed its start.
- Opening a session mid-reply shows the whole part on its next focused text batch
  when the socket has seen its start. The batch carries the raw text through the
  current delta, including bytes whose off-screen delivery was shed under load.
  The detail uses that text directly, so subsequent batches and REST reconciliation
  preserve each chunk exactly once.
- Home’s cache and the family switch cache keep an in-progress marker on each
  unfinished text row. While the run is active, a history read that omits that
  part preserves its rendered words, even before the reopened detail receives
  a delta. After a stream gap, the row waits for a complete prefix or durable
  text. A history echo or `text.ended` replaces it with a settled row.
- Rows are `UIHostingConfiguration` cells. Cells get values, never a store.
- A reconfigured cell can expose new content to accessibility while still painting
  its old surface. Reconfigure only for streamed deltas; the list reloads recently
  changed rows when updates go idle (`TranscriptListViewController`), only those on
  screen or within a screen of it: a row farther away gets a fresh cell with its new
  content when it comes back, and reloading it would only discard its measured
  height (`TranscriptRenderWorkTests`).
- Changes to Revert to Here availability reconfigure the menu without scheduling
  an idle repaint. A menu-only update has no stale painted surface; reloading those
  rows discards measured heights while a send glides to the end.
- View-local row state (tool, compaction, Show More, link-list disclosure) lives in
  the controller-owned `TranscriptDisclosureState`, never in cell `@State`.
- When a live tool gains images in an existing row, reload that row; don't just
  reconfigure it (the cell can stay blank while accessibility finds the image).
- Prove rendering with the pixel helpers (`inkFraction`), not accessibility alone.
  `DriveTableStreamTests` reproduces the stale-surface bug against a real V2 server.
- Keep table-rule placement and hairline snapping stateless: resolve anchors in the
  band's overlay, move only the painted hairline, never write measured geometry
  back into cell state. Layout callbacks must not issue nested scroll commands.
- Internal builds journal abnormal sizing as `transcript_layout_pressure` (row kind
  only, no content); `-lab-layout-trap` stops a debug replay before a layout storm.
- The catch-up landing deadline is finite even before the first layout. It must
  never inherit the opening hold's infinity and disable later image/link growth.

## Spacing and typography

- Rows meet at the sum of their halves (`TranscriptEntry.rowInsets`), measured
  between line boxes: 16 within a reply (paragraphs, Used N, notices, Working),
  20 around user messages, 24 around compaction. Markdown blocks (code, tables,
  images, dividers) are 20 apart; headings 24 above, 8 below.
- Rows carry no hidden padding. A quiet row lays out at its text's line box and takes
  its touch target from its halves (`rowHitTarget`), so gaps hold at every Dynamic
  Type size. Measure ink gaps with the `spacing*` lab checkpoints, not constants.
- Quiet row targets fill their own half-gaps, without changing row heights. Short
  rows can remain under 44 pt: cross-cell reach is deliberately dropped because
  routing a neighbour's touches risks controls, selection, links and long presses.
  Reply copy's target starts at its slot, clear of the screen edge.
- Surfaces use `TranscriptMetrics` radii (bubble 18, card 14, control 10) and fonts
  (`codeFont` for code and request commands, `toolFont` for tool rows, `metaFont` for
  Used N, answered questions, and Working at 17 pt body size).
- Session view typography follows D-52's Refined Standard (`MarkdownStyle`,
  `TranscriptTunables.typography` / `transcript.typography.*`): 17 pt body prose with
  4.5 pt leading at 92% primary (`100%` under Increase Contrast) so `**bold**` pops at
  100% primary; H1 at 22 pt bold, H2 at 20 pt semibold, H3 at 18 pt bold (scaled along
  `.headline` with Dynamic Type); 13 pt tabular list numbers on the first text baseline;
  3 pt leading on fenced code blocks; 16 pt paragraph gap; and Used N and Working kept
  at 17 pt body size.

## Markdown

- Image link previews add thumbnails under prose blocks with complete direct-image
  links. Plain links and streaming block identities stay intact; the three-image cap
  and deduplication apply across the message. The height cap is an equatable layout
  value, so changes redraw rows.
  Header arrivals and thumbnail height deltas use the agent-image block growth/lift
  path; thumbnails use the transcript viewport, shared cache and zoom viewer
  ([media.md](media.md#image-links)).

- Code blocks, tables, and `---` dividers are full-width bands, not cards: a faint
  fill between hairlines, content starting at the prose edge, scrolling to the screen
  edges with `horizontalOverflowFade`. `SyntaxHighlighter` renders lines over 1,000
  UTF-8 bytes (`maxHighlightedLineUTF8Bytes`) plain and caps each highlight pass at
  128 KB (`maxHighlightedUTF8Bytes`), shared with `AgentFileViewer`.
- `HairlineRule` snaps to one device pixel; an unsnapped hairline doubles or vanishes.
- Table columns size to content up to 220 pt; header and row rules span the band and
  stay put while columns scroll.
- Task items (`- [ ]`, `- [~]`, `- [x]`) render a box marker (`square`, accented `dot.square`, and `checkmark.square.fill`); done items read secondary.
- Session IDs link like desktop's (`SessionLink`, after `session-mention.ts`): a
  complete `ses_` + 26 alphanumerics (or `@session:ses_…`), as a whole inline code span or
  in plain text, never in fences, links, paths or longer identifiers. Parsing marks a
  private `opencode-session://` link; the row draws the session's title as a chip, or
  `ses_ea0c…KB2l` muted in code while resolving or when unknown. `SessionChipRenderer`
  draws the chip under the text's own layout, so taps and holds land where it shows: a
  neutral rounded rect with continuous corners (`transcript.sessionLink.radius`, pt at
  body size, scaled with the text) and a leading glyph, a session's bubble or a
  subagent's branch (OC-536, D-131); a press darkens it. Titles come
  from the family, then Home's list and lookups, then one cached `GET /api/session/:id`
  per unknown ID (at most `linkedSessionFetchLimit` in flight). A REST window resolves its
  IDs before its rows draw (an older page, only the rows it adds); a row reports the rest
  once, and only rows showing an answered ID reconfigure. Hot paths stay free without links
  (OC-486): `SessionLink.mark` checks the Markdown source before copying parsed text (an
  ID always shows `s_`, so it needs `&`, `\`, or `s` then `_` or the start of markup
  Markdown drops), a
  block with no linked ID skips the chip scans (`ArrivingText.hasSessionChips`), and the
  rows' `SessionLinkContext` is `Equatable` (targets and row), so a streamed delta
  re-renders only the growing block: `MarkdownBlockView` is `Equatable` on its inputs
  (callbacks aside), so finished blocks skip their bodies (`aTailDeltaRedrawsOnlyTheGrowingBlock`). A tap opens it on this server (a subagent pushes over the top screen);
  holding offers Copy ID; VoiceOver adds “Open session <title>”.
- Streaming text holds back a last line that is only a block's marker (`-`, `##`, `1.`,
  `>`) until its first word (`holdingPendingMarker`), so a block never draws as a
  paragraph and then reflows into a list item or heading.

### Streaming Markdown (`MarkdownStream`, `MarkdownStreamClient`)

- Live text parses incrementally, after the desktop app's `markdown-stream`: units end
  where `parseTextSegment`'s state is clean (a closed fence, a blank line before an
  unindented line that resets lists, a top-level list item, a heading), commit once the
  bytes after them prove the boundary, parse once, and are reused while later text
  shares their proof. Only the live tail re-parses each delta. Display math and fences
  never span a boundary.
- The tail's last block is healed while streaming (`MarkdownTailHeal`, a port of
  patchmark's `heal.ts` / remend): unclosed `**`, `` ` ``, `~~` and `_` close, an
  unfinished `[label](url` shows its label, and a dangling marker hides. Completed
  blocks parse as written.
- `EventBatcher` accumulates each part's text and, for sessions on screen
  (`EventStreamFocusClient`), projects every flushed text off the main thread before
  yielding the batch; the reducer's `upsertLiveText` asks `markdownStream` for the same
  text and gets a lookup. Sessions off screen only accumulate. A focused detail adopts
  the batcher's full raw text when available; it appends the delta locally only when
  the batch carries no complete prefix. Other text (for example, from a refresh)
  projects from the part's stream without rolling it back.
- The store keeps up to 64 parts' streams, so 40 subagents streaming at once each keep
  theirs, but only the 16 most recently used finished parts: the least recently used
  finished part goes first. A memory warning empties it, and `InlineCache` (512 entries
  and 128 KB of source per table) too; a part's next text then parses from the start.
- Guards (`MarkdownStreamTests`): the result equals `OpenCodeMarkdownBlock.blocks(from:)`
  at every boundary of a tricky corpus, every completed unit of a 4,000-word reply parses
  exactly once, and each delta parses no more than the text after the committed prefix.
  `scripts/perf-run.sh --parse` records the parse cost per delta nightly.

### Math (`MathSyntax`, `MathRendering.swift`)

- Inline `$…$`, `$$…$$`, `\(…\)`; display `$$…$$` / `\[…\]` on their own lines.
- Never math inside code, after an escape (`\$`), or currency: an opening `$` is
  followed by a non-space; a closing `$` follows a non-space and isn't followed by a
  digit.
- Inline math is lifted out before Markdown parses, kept as a code run marked
  `x-math-…`, so it survives the cache and reads as code where nothing typesets it.
- SwiftMath images take the text colour, sit on the baseline, follow Dynamic Type;
  display math sits on the code band. Unclosed display math streams as text;
  unparseable TeX shows as code; copy keeps the delimiters.
- The app ships only Latin Modern (`Keep only Latin Modern math` build phase deletes
  the rest). Never ask SwiftMath for another font: it crashes on a missing one.
- A formula is typeset once per size and cached; whether it typesets (the
  selection's text, `MathRenderer.typesets`) is read from that render, never a
  second one (`aFormulaIsTypesetOnce`).

### Mermaid (`MermaidRenderer`)

- Only a closed ```` ```mermaid ```` fence is a diagram; an open one streams as code.
- Sizes and generates SVG with the bundled `Vendor/Mermaid/pele.global.js` in
  `JavaScriptCore` on one serial background queue (`MermaidLayout`), never on the main
  actor or in a view body. The Markdown parse (`OpenCodeMarkdownBlock.blocks(from:)`,
  `MarkdownStream`, both off the main thread on the live paths) lays out each closed fence
  as it finds it, so the card's size is a cache lookup by the time its row is laid out.
  It then captures a vector PDF offline in one shared `WKWebView` kept in the window off
  screen (windowless views get suspended), one diagram at a time, strict CSP, no navigation
  or message handlers. Output is a vector PDF cached per source and theme, rasterised per
  width. The web view (and its web content process) goes 30 s after the last render, and
  the JS heap 30 s after the last layout; a memory warning drops both and the rasters,
  keeping the PDFs and sizes.
- The card lays out at its final aspect height on the first frame (up to 360 pt) with no
  placeholder jump. A parse that ran on the main thread only queues the layout; that card
  holds the 180 pt placeholder until its diagram renders (a revised row, below). Tap opens
  the media viewer; hold offers View Source.
- Cache only Pele's own syntax rejection (shows the code). Never cache an
  interrupted render (process exit, 15 s timeout, page load failure): retry once,
  then show code until it renders or is tapped. Async transitions between the diagram
  card and fallback code (or from an uncached placeholder) mark the row revised first
  (`AgentImageRowAnchor` → `imageContentRevised`), with SwiftUI animations disabled.

## Row types

- **Empty state** (`TranscriptEmptyView`, `EmptyStateMotion`, `EmptyStateTunables`,
  `SessionFeature.State.showsEmptyState`): Centered vertically in the viewport between
  the header and the composer (`fittedEmptyHeight` + `CenteredRow`), riding the
  keyboard's curve at half-travel so it stays centered when the keyboard shows or
  hides. Cached transcripts draw immediately and refresh quietly, without a loading row.
  Cold loads remain blank for 300 ms, then the 48 pt `bubble.left.and.bubble.right` glyph
  (Dynamic Type scaled, the settled empty state's glyph) fades in on `Motion.swap`. Once it appears,
  it stays for at least 400 ms from the start of the entrance. Content lays out immediately
  underneath; after any remaining hold, the transcript fades in on `Motion.swap` on the frame the
  glyph starts leaving on its quicker exit,
  without a wipe, glow, rocking, blur or layout movement (`MarkLoadingTiming`,
  `TranscriptMarkHandoff`, OC-516). While waiting the glyph pulses as OC-430's did: a cosine
  breath down to 0.45 opacity and 0.94 scale over one `AmbientClock` breath (`LoadingGlyphPulse`, Kit on build 538
  preferred it to the wireframe).
  Reduce Motion holds a steady 0.5 dim and uses the same fades. Loads ending within the delay skip the indicator
  and hand-off entirely. Empty results use the same hand-off to the settled empty state.
  The wait and hold use `mark.loading.*`; the pulse's depth uses `transcript.empty.breath*`
  Tunables and its period `Motion.breathPeriod`.
  The pulse's timeline pauses while the scene is in the background, the list is hidden
  (`viewDidDisappear`) or the row is off screen (`didEndDisplaying`), which the list passes
  in as `pulsePaused` because hosted cells read `scenePhase` as `.background`; running cell
  timelines (`InlineRowPulse`, `AgentActivityGlyph`, `WorkingLineRow`) share the same
  visibility gate through `TranscriptTimelineGate` (`pauses(listHidden:sceneInBackground:covered:drawn:)`).
  Covers that never reach `viewDidDisappear` pause it too: a pushed subagent or web page
  (`SessionPageStack` hides the page beneath once the push lands) and Catch Up (its live
  card at alpha 0) through `ViewVisibilityObserver`, KVO on the list's ancestor layers'
  hidden and opacity, re-attached whenever the list moves and reported on the main actor's
  next turn (inside the KVO callback, Core Animation's lock is held and a gate change
  deadlocks with SwiftUI's async renderer); Settings and What’s New through
  `ScreenCoveredTrait`, which `SessionDrawerViewController` sets from `SettingsCover`: the
  presentation's own state, not `isSettingsShown`, so covered only once a push or a
  cancelled back swipe's spring back lands fully open, and uncovered as soon as Settings
  starts to close or a back swipe moves. Uncovering resumes in the same transaction:
  the orb steps on from its held pose and pulses read the clock. The list's own motion
  follows the same gate (`landOffscreenMotion`, shared with `viewDidDisappear`): pausing
  lands every growth, glide, send flight, held space and divider motion where it was
  going, stops the display link, and rests a following reader on the end (unless a
  New mark waits to be decided, which uncovering does, as appearing does); while
  paused, rows take their heights at once and the follower pins instead of springing,
  so a reply streaming behind a subagent, the browser, Settings, Catch Up or the
  background runs no 120 Hz frames. The phone's open drawer leaves the card in view,
  so it keeps its motion (`aCoveredListLandsItsMotionAndStartsNone`,
  `theOpenDrawerLeavesTheListMoving`). The cell keeps
  its own `TranscriptEmptyRow`, so it pauses after leaving the snapshot, and appearance
  re-reads the scene's activation state in case a notification was missed; under
  Reduce Motion it also stops once fully in;
  its leaving host continues the original timestamp, including an unfinished entrance.
  The invisible transcript takes neither taps nor VoiceOver focus during the hold.
  During cold launch the launch cover (below) hides the transcript, which skips its
  leaving-mark copy so no loading glyph shows as the cover leaves.
  A session change, disappearance or scene background/foreground cancels the hand-off
  and restores interaction and VoiceOver immediately. A continuous-clock deadline at
   the maximum supported hold + fade, converted through `AnimationTimeScale` to
   wall time plus 100 ms, also finishes it if Core Animation never calls completion;
  cancellation retires that deadline before a replacement hand-off takes ownership.
  Past that, the touch safety net (`TouchRecovery`) re-enables a list left disabled for
  over a second once its hand-off has finished, and every owner that can cover the list
  (drawer, Catch Up, call orb, sheets, zoom, browser, keyboard composer, Plus menu)
  releases its own stuck blocker the same way; see
  [transcript-touch-audit.md](transcript-touch-audit.md#november-5-safety-net-touchrecovery).
  **Launch cover** (`LaunchBloomController`, OC-525): iOS's launch screen is plain
  `LaunchBackground` (black in dark, white in light, no image). A cold launch still waiting
  for content keeps exactly that colour over the window, with nothing drawn on it, so the
  system splash hands off invisibly; when content is ready (or on a touch) it cuts straight
  to it. If content isn't ready after `launch.timeout` (1.5 s, e.g. an unreachable server
  with no cached home) it cuts anyway, to the app's own loading or offline state. `launch.fade.duration` allows a crossfade of up to 120 ms (default 0, a hard cut);
  Reduce Motion always cuts. Cached sessions and home skip the cover; there's no snapshot.
  `-lab-mark-handoff-trace` reports the hold and fade durations. `MarkLoadingTests`
  uses a test clock for fast loads, the minimum hold, and cached refreshes.
  Retries keep only the pulsing glyph; final failure shows Couldn’t Load Session. Settled empty sessions
  (`!isLoading && showsEmptyState`) keep the `bubble.left.and.bubble.right` glyph above
  “No messages yet”. When the load settles empty (`showsEmptyState`), the glyph eases back to
  full in place while “No messages yet” and its subtitle (one stagger step behind) reveal
  beneath it on `Motion.layout` via `PresenceGate` + `MotionBlurReveal` (an opacity-only
  `Motion.reduced` fade under Reduce Motion); when messages arrive instead, the glyph fades
  out in place on `Motion.swap`'s exit as the transcript fades in on its entrance.
  “No messages yet” appears only when the transcript is fresh (`initialTranscriptIsFresh`, or
  a draft becoming its session via `.sessionCreated`, which stays true across
  `abandonRefresh` and reconnects), empty, and nothing is queued, running, or loading
  earlier history (`!isLoadingEarlier && !hasEarlierItems`). `isTranscriptLoading`
  reflects an in-flight transcript request or an unattempted first load; when not
  loading, not fresh, empty, and nothing is pending, `errorMessage` surfaces `loadError`
  (“Couldn’t Load Session” / “Try Again”) and never a spinner or “No messages yet”.
  `emptyStateWaitsForFreshSnapshotAndHistoryLoad`,
  `slowLoadAndFailedLoadNeverShowEmptyState`,
  `draftBecomingSessionMarksTranscriptFreshAndShowsEmptyStateWhenCleared`,
  `failedRefreshPreservesEmptyOrActiveSessionAndSendOrContentClearsError`,
  `draftCreatedSessionHiddenAndShownAgainKeepsEmptyState`,
  `failedSendDeletedAfterClearingLoadErrorRestoresErrorWithoutSpinner`,
  `cancellingQueuedInputAfterFailedLoadShowsErrorWithoutSpinner`,
  `failedInitialLoadWhileRunningOrQueuedFiresFirstContentFrameRendered`,
  `failedSendDeletedDuringInitialLoadSettlesWithoutPermanentSpinner`,
  `emptyStateMotionBreathesContinuouslyAndRevealsWithoutJumping`.
- **Assistant text** fades in as it lands (`TranscriptTextReveal`, 0.2 s, opacity
  only, kept under Reduce Motion). Only characters added since the last render fade;
  a reused or reloaded cell or a session opening never fades again. Text is laid out
  once; never redraw text per frame (no per-frame `TextRenderer`). Blocks without
  characters fade in whole inside a wrapper whose identity never changes.
  - The growing reply's last block keeps its lines while it streams: a clear run of
    zero-width characters after it (`ArrivingText.lineHold`) stops SwiftUI pulling a
    line's last word down and back as words arrive. Only a drawn copy carries it:
    selection, Copy and VoiceOver read the text alone (the layered stack is
    `accessibilityRepresentation`-ed, since `accessibilityHidden` doesn't keep layers
    out of hosted cells' tree). While a prose block is the growing tail or its tail
    chunk is still fading across a paragraph boundary (`holdsLinesWhileFading`), its
    layered `ZStack` and `lineHold` stay active; each chunk's `ArrivalFade` is gated by
    an $O(1)$ `ChunkKey` and builds its word-bounded held slice lazily inside the fade
    so arriving chunks never re-evaluate or snap earlier fades. When the run ends and
    fades settle (`TranscriptTextReveal.settleAll`), the block collapses back to plain
    `Text`, as settled text always renders.
    `testStreamedTextReadsWithoutTheLineHold` and `LineHoldTests` pin it.
  - Hidden characters are drawn with a clear foreground and **no** background
    (`ArrivingText.hide`): a clear background is still filled by Core Text, rect by
    rect on the CPU, across every hidden line of every layer on each delta (about 5% of
    the main thread while streaming); none hides an inline-code pill just the same.
    `ArrivingTextBackgroundTests` counts the hidden runs that would be filled.
  - Where the reader can't see the list (`TranscriptTimelineGate` paused, above), no
    fade runs: text with a fade under way stands whole, and one still under way when
    uncovered carries on from its own clock. Only text with a fade to run reads the gate.
  - **Selecting reply text** works like text selection elsewhere in iOS, across the whole reply: one selection
    runs through paragraphs, headings, quotes, list items, code, table cells and formulas,
    and across every reply row of the turn (prose split by a Used N group included; the
    group's own text never joins). A hold (0.4 s) selects the word under the finger and,
    if the finger moves on, sweeps from it; a double tap selects a word; the system
    handles then drag either end anywhere in the reply. Code and formulas select the same
    way; a hold on one that's already selected lifts its block to drag
    (`TranscriptDragSource`; on a selection short enough that its handles cover it, the
    handles take the touch), and a hold on a link opens its menu. A code or formula drag
    source asks the selection first (`TranscriptCollectionView.selectionOwnsHold`), and no
    drag lifts under a moving handle or sweep. A tap elsewhere in the list lets the
    selection go, as do a send, a session change and the list leaving. Selecting never raises or hides the keyboard.
    - How (`TranscriptReplySelectionView`, `+TextSelection`): the list owns one
      `UITextInput` laid over its content (in content coordinates, so highlights scroll
      with the text). It never becomes first responder. The system draws the
      highlight and handles (`UITextSelectionDisplayInteraction`), the loupe
      (`UITextLoupeSession`, on a handle's first move, so a tap on a handle shows none) and
      the menu (`UIEditMenuInteraction`: **Copy**, **Quote**, **Select All**, above the
      selection when it fits); it takes touches only within 24 pt of a handle's caret
      (`BackSwipeRules.selectionHandleReach`), so scrolling, code and table bands,
      links, drags and VoiceOver are untouched. SwiftUI's own `.textSelection` is off
      in reply rows (`transcriptSelectionBlock` in the environment). The highlight draws
      in a view just under the rows (glyphs keep their colours) and the handles in one
      just over them, both under UIKit's scroll-edge blur and indicators, so a selection
      scrolled under the header blurs with its text (`orderReplySelection`). A touch that
      catches the list coasting (a fling, a jump, a reveal) only stops it
      (`isListCoasting`). A reader at the end browses while text is selected, so arriving
      text never moves it from under the menu, and follows the end again when it lets go
      (`selectionHoldsFollowing`); Jump to latest lets the selection go.
    - Not yet: hardware ⌘C and ⌘A (the selection never becomes first responder, so key
      commands don't reach it), and Look Up and Translate, which SwiftUI's per-block menu
      offered. Follow-ups.
    - Geometry is SwiftUI's own: each leaf reads the `Text.Layout` it was drawn with
      (`Text.LayoutKey`) into a non-interactive `TranscriptSelectionAnchorView`, so
      highlights and handles sit on the drawn glyphs at every size
      (`TranscriptSelectionTests.glyphBoxesSitOnTheDrawnInk`). Only leaves of an armed
      turn mount one (`TranscriptSelectionArming`): the turn a finger lands on (armed
      at touch-down, long before a hold's 0.4 s or a double tap's second tap asks for
      its words) and the turn text is selected in. A scroll coming to rest (never
      its first frames), the list leaving, a session change, or 2 s with nothing
      selected disarms it; every other leaf mounts no view or geometry reader
      (`leavesMountAnchorsOnlyInTheTouchedTurn`). Images in the text are
      selected whole: a Link Icon reads as nothing, a typeset formula as its `$…$`
      source (`TranscriptSelectionLeaf.segments`). Highlights in a code or table band
      clip to it and follow it sideways.
    - The text (`TranscriptSelectionDocument`) is built from the rows' blocks with the
      views' own presentation (session chips' titles, Link Icons' addresses) only while
      selecting, and rebuilt as the reply streams, keeping the selection on its words.
      Nothing runs while nothing is selected; an idle repaint waits for the selection.
    - **Copy** plays `.tap` and copies the text as read: blocks a blank line apart, list
      items one line each with their Markdown prefix when the selection spans blocks,
      table cells by tab and row, code bare, inline math as `$…$`, chips as their
      titles. **Quote** plays `.tap`, lets the selection go, and appends it to
      `SessionFeature.State.draft` as a Markdown blockquote (`MarkdownQuote`, code in its
      fence inside the quote) followed by a blank line, focusing the composer with the
      caret at the end. VoiceOver keeps a Quote action on each quotable block
      (`quoteSelectionSource`).
    - **Edge autoscroll** (`TranscriptSelectionAutoscroller`): while a handle or a sweep
      is dragged within 56 pt of the visible list's top (below the header) or bottom
      (above the composer and keyboard), the list scrolls every frame (60 pt/s easing in
      to 960 pt/s, full speed past the edge), the finger still or not, and the selection
      follows what passes under it. It stays within the selected reply (24 pt past its
      ends). The drag is treated as a pan: the follower lets go at its start
      and the reader settles at its end (browsing unless at the bottom). The menu steps
      aside while the list moves and comes back at rest.
    `TranscriptSelectionTests`, `TranscriptSelectionLabTests`, `DrawerTextSelectionLabTests`,
    `SessionLabTests/testQuotingAssistantReplyInsertsBlockquoteIntoComposer`.
- **Tool images**: V2 `state.content` file blocks with `data:image/*;base64` URIs are
  projected into stable attachments outside the reducer and shown whole beneath the
  collapsed Used N row in `JustifiedImageRows` (shared row height, nothing cropped or
  hidden behind “+N”; a lone image fills the width up to 520 pt). They open as an
  ordered gallery. The “Image read successfully” text is not the image. The server
  sends no dimensions for a tool's `media:` image, so its tile lays out square until it
  loads, then the mosaic takes its shape once, without a SwiftUI animation: it marks the
  row revised first (`imageContentRevised`), so the row eases on `RowGrowth`, or lands
  with the offset compensated above the reader. The mosaic keeps each shape it has
  shown, and a tile whose image a memory warning purged loads it again on its next
  repaint. Standalone `MarkdownImage` blocks read cached images synchronously on first
  layout and mark `imageContentRevised` before async load, failure, or retry height changes.
- **Tool groups** (`InlineToolGroupHeader`, `InlineToolRow`): “Used 12 tools”, a red
  “· 1 failed” when a call failed, flush with the prose edge, no caret. Opened, rows
  sit on the code band (`TranscriptBand`, 28 pt pitch): regular names, muted details,
  mono only for commands, failed rows red, running names pulse calmly, Denied in
  secondary. Settled reads merge; Execute names the tools it called; Skill its skill.
  Tool rows never show raw JSON: a display name, the command or file as detail, and
  an expanded console block with readable arguments over wrapped output.
- The band grows with the row's edge on the same spring (`BandClock`, `BandMotion`),
  and a closing band is drawn outside the layout while the edge closes over it.
  `testBandGrowsAndShrinksWithItsRow`; `inline-rows*` checkpoints, `InlineRowsLabTests`.
- **Answered questions** (`InlineQuestion`): “Reply to Maya · Send it”. Opened: the
  quoted draft muted, every option, yours primary with ✓, others tertiary, a typed
  answer quoted, or Dismissed. The answer leaves the header when opened.
  Colour rule: what you decided is primary, agent counts tertiary, red only for
  failures. A pending question's tool row is hidden.
- **Notices** (a subagent or shell finishing) live inside the adjacent Used N group,
  never as their own row, and don't count as tools. A subagent notice names its agent
  (“Explore finished”, else “Subagent finished”). A notice-only group names a lone
  notice, counts one kind (“2 subagents finished”), else says Updates
  (`toolGroupLabel`, `TranscriptNoticeKind`). A failed background shell or subagent
  adds a grey cue (“· Shell failed”). Inbox `synthetic.payload.text` is model-facing:
  render a human notice from its description, never the payload. Foreground resume (once)
  and visible watchdog reconciliation when active or background work is present re-read
  the open session's subagent family (`refreshFamily`) and running shells (`refreshShells`)
  alongside the transcript so external active runs, subagents, or shells that finished
  while away or across a server restart clear without polling idle or off-screen locations.
- Notice identity: an inbox notice joins the turn it arrives in
  (`admitPendingNotices`) and stays until history has it under the same ID. A notice
  between a message's parts stays put when that message alone is re-read
  (`applyAuthoritativeMessage`). Disclosure is keyed by row identity
  (`TranscriptRowIdentityPlan`); the row on screen keeps its identity across regroups
  (reconfigure, never delete and re-grow), and stable IDs are never reused (`#2`).
  `testATurnsArrivalsGrowInFromTheBottom` fails if a notice row ever appears alone.
- **Compaction** mirrors the TUI: queued, running, completed (usage or provider
  compaction), cancelled (`aborted`), failed with its error; a summary expands in place.
- **Model switch** (V2 `model-switched`, written by `POST …/model`): a centred rule
  with the provider mark, “Switched to <model> · <level>” (level only when not the
  default; “Default” for a return to the default level; filled `sparkles` without a
  mark). It lands above the already-visible message and settles in on an even fade
  across `Motion.layout`'s rise (`RowEntrance.Style.settling`). The catalog name comes in via `TranscriptEntry.build`
  (`models:`); never read the catalog inside the cell. It ends the reply above only
  once its send is in history or the run is over (`liveInsertionIndex`). A switch from
  no model before the first message (`sessionStartModelIDs`) stays hidden.
  `ModelSwitchLabTests`.
- **Time stamps** (`TranscriptTimeStamps`, D-45): a centred caption over the user
  message that opens a day (“Wednesday 8:24 AM”) and the time alone over one sent an
  hour or more after the session last moved. Days read Today, Yesterday, weekday
  within a week, else “Mon, Oct 5”, locale-formatted. Times come from OpenCode IDs
  (12 hex digits of `ms × 4096 + counter`); an ID up to a day ahead of the phone reads
  as now. Older `msg_<UUID>` prompts take the first timed item of their turn; only the last
  untimed prompt counts as now; an earlier untimed prompt gets no stamp. Compute from
  all loaded items, again only when an ID changes or the minute turns (the second while
  the last prompt has no time), never as a reply streams; pending rows get none until
  delivered; replies never bring one. A
  stamp a send brings stays hidden with its bubble and settles in with the flight; one
  joining a message already on screen settles in like a model switch.
  `days*` checkpoints, `DayStampsLabTests`.
- **Run errors** (`RunErrorRow`, D-41): one quiet line in the Working line's place,
  the orb settled on Failed and plain words by type (`OpenCodeRunError.line`), never
  the raw type; a stop reads “Interrupted” with a small `hand.raised.fill` (D-112, also `ShellOutputView`) in place of the orb. One line per turn. The
  newest turn's line, while idle, trails one action (`actionableRunErrorID`): Edit
  for a refused prompt (V2 `POST …/revert/stage`, words back to the composer, a
  “Reverted from here · Undo” line; only a text-only message of yours), Compact for
  overflow, Switch Model for key/quota/missing model, else Try Again (sends
  “Continue”). Hold shows the raw error (Copy Error) and every action. Prompting again
  commits a staged undo. A step the server will retry counts down on the Working line
  (“Rate limit reached · retrying in 4 s”). While Working plays Failed, the error line
  waits and arrives as Working fades (no handoff to Copy).
  `run-error-*`/`run-retry` checkpoints, `RunErrorLabTests`.
- **Copy button**: a finished reply ends with one (`TranscriptEntry.replyEnd`) that
  copies the turn's text as Markdown (playing `.tap`); a running reply gets it when the
  session stops.
- **Agent-sent messages** glow on arrival (`AgentMessageReveal`, K4 Inner glow): Voice
  messages, prompts forwarded from another session (`OpenCodePromptSource`), and a
  subagent's first prompt. `TranscriptUserMessage.isFromAgent` is the one test; typed
  or dictated messages never glow. Recorded once per arrival
  (`TranscriptAgentMessageReveal`); never replays. Reduce Motion: fade only.
  `AgentRevealAndOrbTests`.
- **User bubbles** (`TranscriptUserBubble`, `UserBubbleFold`, `UserBubbleSelectableText`):
  holding a user bubble lifts the bubble shape and offers Copy (`.tap`) and Select
  (`selection.pin.in.out`; plus Send Now, Move to Queue, and Delete while waiting as a
  steering message), rather than single-word text selection on touch-and-hold. Select
  places the bubble into native range selection (`UITextView`, non-editable so the
  software keyboard stays down) with the full text selected, system grabber handles
  (excluded from the drawer pan), and the system edit menu (Copy, Look Up, Translate,
  Share) until the reader taps elsewhere or scrolls the bubble off screen (choosing
  Select on a folded bubble opens its fold through `TranscriptDisclosureState.userMessages`
  first). Past 12 lines a bubble shows 8, fading into Show More inside the bubble; fold
  state is `TranscriptDisclosureState.userMessages` keyed by message. One measurement
  decides the fold, so the first layout is final. `PasteCardLabTests`,
  `testSentUserMessageMenuCopiesItsText`, `testSentUserMessageMenuSelectsText`.
- **Subagent cards** show the status orb and open their child session; they carry no
  Working/Completed text.

## Working line

- Working (inline, at the Used N rows' size) always means the main session's own run.
  The text stays still, centred with the orb, and VoiceOver reads only the text. It leads with the activity orb
  (`WorkingIndicator`): Starting Up for 1.4 s from a run this screen saw start,
  Thinking, Waiting for Input on a pending request, then a 0.55 s Done or Failed
  flash when a run the server answered ends. A run that answers after an earlier
  run's error in the same turn ends Done, and that error row stays put.
- It then hands off to the reply's copy button in the same row (D-25,
  `WorkingHandoffPose`); `WorkingLineRow` lays out like the reply end, so nothing
  moves. A turn without text only fades it out; Reduce Motion cross-fades.
- A run ending with nothing new holds the line up to 1.5 s for its settlement read.
  No flash for a failed send, a cancel before the server took it, an interrupt, or a
  switch. A batch belonging to the just-ended run doesn't restart it; anything else
  that starts a run is a new run.
- Run state is recorded in `workingRun` in the same action that flips `isRunning`
  (never from a SwiftUI `onChange`, which runs after `body`). Clocks live in the view
  (`SessionScrollEdgeBridge.workingRunTime`, keyed by `navigationID` and run number) so a remount never
  replays. The orb's cache key survives a draft becoming its session.
- Stop shows **Stopping…** at once with a still orb (`WorkingActivity.Phase.stopping`).
- `testWorkingLeavesWithTheReplyEndInOneUpdate` (`-lab-working-trace`).

## Following and browsing

- The reader either follows the bottom or browses. Following, new content is
  followed. Browsing, nothing but the reader's hand moves the view.
- A drag more than 120 pt from the bottom (or from where it began) browses. Coming to
  rest anywhere but the bottom (within 1 pt) browses, unless content arrived mid-drag.
  Only resting at the bottom or Jump to latest follows again.
- A composer send returns a browsing reader to the end; voice and other clients'
  messages don't. Never anchor a sent message at the top or reserve space for a reply.
- Assistive scrolls (VoiceOver, Switch Control, keyboard focus, status-bar tap) are the
  reader's scrolls; keyboard moves are not.
- The reader's hold on the list (`isUserGestureActive`, set by a drag or a selection's
  drag) always lets go once nothing holds it, since a stranded hold stops following until
  the next drag. A selection let go mid-drag lets go of the list with it, even under a
  still finger. A drag the screen or the app took lets go when the list appears or the
  app returns. A status-bar scroll to the top that a finger catches never reports that
  it arrived, so the next drag, a scroll's settle, leaving the screen or a session change
  forgets it. Each release logs `transcript_gesture_released` or
  `transcript_scroll_to_top_released` with its owner and reason. A follower's end that
  shrank settles only once no drag holds the list (`settleShrunkEnd`).
  `TranscriptGestureReleaseTests`.
- The status-bar tap goes to the transcript: the composer's text view never takes it, and
  on a phone the open drawer takes it from the card (the card hands it back on close);
  Settings over Home takes it from both (`ScrollsToTopSuspension`, `ScrollsToTopTests`).
- Content scrolled under the header (or a Catch Up card's title) gives up the
  accessibility hit test there, as touches already do (`TranscriptCollectionView.coveredTop`:
  the device safe area plus `TranscriptTop.header`), so a link beneath the title never
  takes VoiceOver's touch from it.
- **Jump to latest** (`JumpToLatestPill`) shows exactly while browsing at rest
  (`TranscriptScrollBehavior.showsJumpButton`), leaves the moment the hand reaches the
  end, returns only 120 pt away. It scales and fades on an interruptible spring and
  leaves the view tree only after its outro. `-lab-jump-trace`.
- Jump always glides 0.5 s however far (`JumpGlide`): it sizes the rows first, glides
  all the way within 2.5 screens, otherwise cuts to 1.5 screens above the end. It only
  moves toward the end and lands exactly there; a growing end lengthens it by at most
  0.2 s. A second tap continues; a drag stops it; Reduce Motion lands at once.

## Motion engine

- One display link (`motionLink`) drives every transcript motion. The follower is a
  critically damped spring retargeted to the live bottom each frame.
- Arrivals glide (about 0.2 s, ≤ 18 pt/frame, within 2.5 screens) and only move
  content up. New rows fade in on `Motion.swap` and rise a few points on `Motion.layout`
  as presentation-only animations; a row leaving without a motion of its own fades out
  on `Motion.swap`'s exit where it was, and under Reduce Motion the list cross-fades.
- The bottom inset is the composer's obstruction only: no reserved or held space. When
  the end shrinks under a following reader, glide down onto it once growing rows have
  filled. Apply the composer inset with the snapshot it belongs to.
- **Keyboard**: the keyboard is the list's content inset, never its height. The list
  ignores SwiftUI's keyboard safe area; its inset is `composerHeight` plus the docked
  keyboard beyond the safe area. Content moves in the keyboard's own animation
  (`KeyboardMove`, `KeyboardCurve` additive `bounds.origin.y`), and the composer on the
  matching spring (`DockedKeyboard.animation`). Never animate `contentOffset` in a view
  animation for this (rows vanish mid-move). Keyboard moves are never the reader's
  travel. `KeyboardInsetLabTests`. Use system safe-area layout, never timed scroll hacks.
  A composer measurement that arrives only as the keyboard lands has not animated:
  land the completed keyboard distance, then take up that remaining height with
  the existing retargetable bottom spring rather than snapping to the new end.
  When a keyboard-replacing surface (`OnePickerSurface`) opens over an active keyboard,
  `holdKeyboardPlace()` freezes `bottomObstruction` in place while the picker covers the
  keyboard region so neither the keyboard dropping nor search raising it moves the
  transcript; `releaseKeyboardPlace` releases quietly when the keyboard returns to the
  same space, settles once on `KeyboardCurve` when closing without the keyboard returning,
  and clears immediately on rotation, backgrounding, disappearance, or session switch.
- **Bottom chrome moves as one.** Whatever follows the composer's height or the
  keyboard (the list's inset and a following reader's offset, the background work
  capsule, Jump to latest, the queued and steering rows) moves in the same frame and
  the same animation as its driver, with no async hop, debounce, own spring, or wait
  for the composer to land. The composer's drawn top (`ComposerTopEdge`) is the one
  source of truth: with no keyboard move, each frame of its own animation (attachments
  in or out, the dictation fold and unfold, Transcribe, cancel, focus) is the inset in
  the frame it's drawn (`BottomChrome.ride`, `rideComposer`), and a reader at the end
  stays on it. The pills live in the composer's `safeAreaInset`, so they share its
  transaction; the pill row comes and goes on `Motion.layout` and `Motion.collapse` (a
  fade under Reduce Motion), so the composer and Working move with it instead of stepping. Nothing
  scrolls the list once the chrome rests, and a swipe on the composer never pans it.
  When the composer collapses while the follower already glides to the end (a send's
  new row), the offset rides the collapse down in the same frame, so the glide never
  passes the shrunken end and turns back. `KeyboardInsetLabTests/testBottomChromeMovesAsOne*`
  trace the per-frame gap between the last row and the composer's top (≤ 2 pt);
  `BottomChromeRideTests/aComposerCollapsingUnderAGlideRidesItDown`.
- **Drags on floating controls scroll the transcript.** A vertical drag that starts on
  the pill row (the background work capsule, the queued pill) or Jump to latest (`PassesDragsToTranscript`)
  is handed to the list (`TranscriptListViewController+BorrowedDrag`): it pans, browses
  and flings as if it began on the transcript; a tap still acts on the control
  (`TranscriptBorrowedDragTests`, `TimelineMotionLabTests/testSwipeOnThePillRow*`).
  A control that hides under the finger keeps the drag to release. A move the list
  makes itself mid-drag (the keyboard leaving) re-bases the drag rather than being
  undone. A finger on the list stops the coast as it stops UIKit's own; lifted past
  an end, the list springs back. A session
  change, scroll to top, the app leaving, or a page over the list ends it
  (`TranscriptBorrowedDragListTests`).
- **Row growth** (`RowGrowth`): while following at rest, rows ease to their height (a
  new row from nothing, a changed row from its last height, a removed row's height
  passed on). The cell stays laid out at full height, top-anchored (`TopAnchoredRow`)
  behind a 28 pt soft edge. 0.22–0.55 s, no frame's movement changes by more than
  1.5 pt; rows growing together ride no faster than arrivals (`GrowthRide`). A target
  behind the motion (content that settled shorter) starts from rest: a row never grows
  past its content and back. A row whose image previews changed grows on a critically
  damped spring instead ([media.md](media.md#image-previews)). Reply-link arrivals
  and metadata repaints use that same path, including while browsing: links report
  their block height deltas, and Copy follows their shared row progress. Both open on
  `Motion.layout`'s duration.
- A growth's frames change only the height a row is given, never its content, so
  they never measure SwiftUI again or give a row a new content configuration: every
  row on screen answers from its last measurement (`TranscriptHostingCell.reusesMeasurement`)
  while the frame's batch update re-sizes the growing rows. The list configuring a
  row, reuse, a new width, a text-size change, or content changing size by itself
  (`imageContentRevised`) measures again, and so does a growth's last frame, so the
  row lands on its real height. The frames between two flushes measure none
  (`TranscriptRenderWorkTests`). Sizing only the growing rows (a layout invalidation
  without the batch update) doesn't re-ask the cells their height: the rows stall.
- Growth also runs while a spring carries the follower (a viewport move, the keyboard,
  an arrival glide): each frame rides the growth on top of the spring (`resizeGrowingRows`),
  so the spring's lag never adds the rows' and Working never sinks before rising. The
  keyboard moving, or the composer growing under it, doesn't make streaming rows land
  at once (`growsUnderKeyboard`); nor does the composer growing while a spring carries
  the follower: it's the reader's own, so the pinned geometry follows it. A row that
  joins above rows already on screen (a tool settling above streaming text) grows in
  like a tail row (`joinOnScreen`, `TranscriptTailInsertTests`).
- The soft edge only ever brightens what it covers: it widens no faster than the row
  grows (a new line mid-growth never dims the one easing in), and one still showing
  when the growth ends, or when a promotion takes the row over, eases away on `Motion.swap`
  (at once under Reduce Motion, where the height lands at once too).
  The motion audit flags either as `mask-jump` (`MotionAuditTests/testALongReplyStreamsAtTheBottom`);
  `-lab-motion-trace` notes each mask drop's reason and each growth that lands at once
  (`land` with `unsettled`, `above`, `still`, `cut`, `run` or `revised-above`).
- A browsing reader's row revised on screen below the reading row (new Markdown, code
  or a tool's state in a snapshot) grows on the same `RowGrowth` while the reading row
  holds (`browsingRevisedRows`); revised rows above it land under the apply's anchor,
  and rows off screen just lay out (`aBrowsingReadersRevisedRowGrowsWhileTheReadingRowHolds`).
- Otherwise take the new height at once for: a disclosure, a browsing reader, Jump to latest, a
  new width, a catch-up (more than four rows, a row taller than the screen, or more
  than a screen of growth), the keyboard, and Reduce Motion.
- UIKit's own offset corrections during updates are undone for a following reader, and
  the viewport lays out at the held offset before checking whether the end shrank so
  prepends above a self-sizing tail never clamp onto 44 pt estimates. While browsing or
  under the reader's hand (`isUserScrolling`), every snapshot update and layout pass
  anchors on `readingStableID()`'s screen position (`minY - contentOffset.y`, preferring
  the visible row beneath any header-peeking row and capturing the anchor on landing at
  the `New` divider), converges self-sizing rows above it in the same transaction, lands
  revised rows above it at once, pins `browsingWindowStartID` when earlier history
  expands so tail arrivals never evict paged rows, and retains the rendered window (or
  starts `JumpGlide` from the surviving window's top if the prefix is evicted) when
  returning to the end.
- The window of loaded rows (`State.windowStart`) never starts partway through an
  entry: it moves back to the first row of a tool group or a send's rows
  (`TranscriptEntry.entryStart`). Once drawn, `retainRenderedWindowStart` keeps the
  window's first row through updates; a row removed below it shrinks the window rather
  than pulling an earlier row (and its reply's end) into view (`TranscriptWindowTests`).
  The window only grows while the reader pages back. Once a browsing reader is back at
  the end (Jump to latest, scrolling down, a send) for `windowResetDelay` (2 s, past any
  glide, scaled with animation slow motion and the lab's jump slow motion),
  `renderedWindowSettled` lets go of the paged rows above: the last
  `settledWindowEntries` (45, more than a 13" iPad screen) entries, at least
  `baseVisibleLimit` (20) rows, counted from Revert to Here's boundary when there is
  one so the undone turns stay folded; back to the start of the turn it would cut (a
  reply's Copy and link previews are built from the whole turn), within
  `settledWindowCap` (120) rows; and the New divider with the row above it. Paging back
  in, a family switch or a new screen cancels the wait. Rows leave only above a following reader, so
  nothing on screen moves; scrolling back up pages them in again from memory
  (`SessionWindowTests`).
- A row removed with no motion of its own fades out in place while neighbours close
  up; room above a short transcript closes on the disclosure spring (`closeTopGap`).
- A session's opening lands at once (`settleAtEnd` iterates until both offset and
  upper bound hold still), covering only its first frame's rows; earlier history is
  paged only while browsing or under the reader's hand (asked for within a screen of
  the top, or 2.5 screens while the reader scrolls up, `upwardPagingLookahead`), never from a following
  reader's pre-scroll Frame-0 layout, and never starts a network cursor chain while
  an initial refresh (`refresh != nil && !initialTranscriptIsFresh`) is still in
  flight. Wire-decoded initial windows capture `cursor.next` alongside context usage
  (`TranscriptContextCapture`) and transition `earlierHistory` directly to
  `.exhausted` or `.paging(cursor:)` without an overlap re-fetch; `authoritativeRefresh`
  reads `getSession` and `transcriptWithContextUsageAndCursor` in parallel. Later
  updates arrive like any content, and a disjoint window replacement lands on the new
  end.

### Disclosures

- Every open/close (Used N, a tool, compaction, Show All, Show More) goes through
  `TranscriptDisclosureState.toggle` and runs as one motion (`toggleDisclosure`): the
  tapped row never moves; its edge grows on `Motion.layout` or shrinks on
  `Motion.collapse` (`DisclosureMotion`); rows below travel with it; added content only
  fades, on `Motion.swap` (`.disclosedTransition()`). Reduce Motion lands the height and
  cross-fades on `Motion.reduced`. `-lab-scroll-trace` reports anchor drift and overshoot.
- SwiftUI lays out the new height at once, top-pinned. Never let self-sizing and a
  SwiftUI height animation both move a row.
- A disclosure is the reader's change: the follower never chases it, and a reader
  whose end is now off screen is browsing. Reduce Motion lands at once.

### Proof

- `-lab-motion-trace` posts every drawn frame; `MotionAuditDetector` fails pop-ins,
  pop-outs, snaps, jumps, duplicates, reorders, overlaps, and blank rows.
  `MotionAuditTests` (`scripts/motion-audit.sh`, Motion tier only).
- `TimelineMotionLabTests` (Transcript tier) plays the playground through streaming
  cadences, content kinds, the pill row, the keyboard and a steering send, a request,
  fling, Stop, background and back, Reduce Motion, 120 Hz and large text, and asserts
  the detector plus Working never turning back more than 2 pt and the composer
  stepping at most 16 pt per display frame (the snap it
  guards against was 54 pt).
- `-lab-scroll-trace` publishes worst-case motion as the list's accessibility value
  (`arrive`, `chase`, `lag`, `jump`, `tail`, band metrics). `/lab/turn` scripts every
  kind of arrival. See `docs/motion-tooling.md`.

## Coming back to a session

- REST reconciliation reuses the loaded buffer when the fetched trailing window
  is unchanged. Older rows still get ID checks so a rewritten history cannot
  duplicate a row from the new window. Equal targeted message-and-notice spans
  do not mutate `items`; prompt echoes and live projection still settle.
- A read works on the rows it touches, never every row of a long session
  (`SessionReconciliationScanTests` counts them through `TranscriptScan`): the
  durable-row check stops at the first row older than the window, rows held for the
  stream are linked only across the window they overlap, a settlement indexes just
  its raced parts and its message's rows (`MessageRows` matches them without
  building a string per row), the New divider looks back only to the last seen
  row, and leaving a session (or the app, `noteLeaving`) keeps its newest 120 seen
  rows (`SwitchSnapshot.seenTailLimit`). An older page that lands above Home's cached
  newest rows and leaves the divider where it was doesn't publish
  `acceptedTranscriptUpdated`; one that puts seen rows above a divider at the top of
  the window does, so Home's seen watermark follows.
- Decoding reuses the rows of messages already read whose content hasn't changed
  (`ParsedMessageCache`, keyed by message ID and the decoded message's hash; 256
  messages, emptied by a memory warning, never one holding inline image bytes or a pasted file over 64 KB), so a refresh parses Markdown and
  highlights code only for the messages that changed (`ParsedMessageCacheTests`).
- Older pages are 80 messages (`historyPageLimit`, 20 s timeout), two of the reader's 40-row steps at
  the top, so every other step pages from memory. `requestHistoryPage` marks
  `history_page_request`, `_response`, `_bytes(n)` and `_decode_start`/`_end`, as the
  newest-window read does.
- Older cursor pages index loaded and fetched IDs once, splice through integer
  links, and build the result once. They never overwrite newer loaded values or
  append unknown rows past the last known anchor. Disjoint pages keep seeking
  overlap until the cursor chain has reached loaded history.
- The watchdog keeps one pending sleep per session/cadence. Content moves its
  monotonic inactivity deadline; a waking timer waits the remaining quiet time
  instead of refreshing during continuous content. Cadence changes cancel the
  old sleep, and generation-tagged wakes cannot act after a session change.
  `SyncReconciliationTests` guards unchanged-storage/observation, linear page
  work, ordering equivalence, timer starts, and the exact inactivity deadline.

- The **New Messages Divider** is always on (it has no switch). It puts a centred
  **New** rule above the first unseen row, only when what arrived doesn't fit on
  screen.
- What's new is only what arrived while the reader wasn't watching. Watching
  (`watchesTranscript`) requires the transcript to be on screen in an active foreground
  scene with nothing over it (`isVisible && isSceneActive && !isBackgrounded && !isTranscriptCovered`):
  the app in the background or an inactive scene, the session off screen, or covered
  (a subagent pushed over it, its in-app browser, Settings: `isTranscriptCovered`,
  synced by Home) freezes the watermark so returning shows **New** for what arrived
  meanwhile.
- One read watermark per session, shared with the drawer's unread dot:
  `newMessagesBaseline` is seeded from what was on screen when leaving (`noteLeaving`,
  `SwitchSnapshot.seenItemIDs`, `noteOpening`, a family switch's snapshot,
  `unopenedSeen`, or persisted `@Shared(.sessionSeenWatermarks)` capped with LRU
  eviction), falling back on first
  open or cold launch to the session's pre-open `viewedMilliseconds`
  (`TranscriptTimeStamps.isAtOrBefore`, `newMessagesBaselineTimestamp`,
  `newMessagesUnread`), with the newer of the server's `viewedMilliseconds` and the
  local watermark winning on relaunch; `updateNewMessagesMark` places it. When >80
  unseen items overflow the initial tail window (`earlierHistory != .exhausted`),
  `newMessagesEarlierBaseline` retains the baseline so `earlierHistoryResponse`
  recomputes and moves the divider to the true unseen boundary
  (`recomputeNewMessagesAfterEarlierHistory`). Leaving or switching away while an
  unread `newMessages` divider is still up keeps only items before `newMessages.itemID`
  as seen. Reading on another client
  (`session.viewed`, including on the open session), in Catch Up, or with Mark as Read /
  Mark All as Read clears the unseen baseline (`clearUnseenBaseline`). The event stream
  drops only this phone's own `POST /view` echo (`SelfViewReceipts`, a `@Dependency`):
  the echo carries just session and idle, so a receipt that can't echo any more (its
  POST failed, or it was answered before the stream reconnected) goes at once and never
  swallows a desktop read at the same idle. Mark as Unread
  resets it, and Catch Up's Keep Unread keeps the pre-card baseline (`catchUpOpeningSeen`).
  Rows that stream in while the reader watches, before the read after their return
  settles, are seen (`newMessagesWatched`, tracked in `O(batch)` per streamed delta):
  the read never marks them, and only the page read settles (a message's settlement
  read never replaces a page read waiting to follow).
- Your own messages never count: sending, a prompt spoken on a call
  (`voicePromptAdmitted`), or your message from another client arriving under the
  divider reads everything above it (`noteOwnSend`, `clearNewMessagesAfterOwnPrompt`).
- Everything new joining a group already on screen (more tools in an activity group)
  has no row to mark: no mark at all, rather than one that wakes on the next row.
- The divider shows only when what's new is off the page. The list decides once, as
  the reader arrives in front of it (`decideNewMessages`, `newMessagesDecision`):
  measuring the rows under the divider at their real height before drawing it
  (`newMessagesFit`, `hideFittingDivider`), a screen at a time and only until they run
  past the screen plus the overflow (`newMessagesOverflowIsProven`, reusing heights
  measured before), so a long tail costs a screen or two of rows, not all of them. It fits when, without the divider's own height, the reader at
  the end sees it all, give or take `transcript.reveal.newOverflow` (120 pt): a reply
  a line or two taller than the screen reads from the end and is absorbed into the
  seen baseline (`absorbFittingNewMessages`) so later arrivals never put **New** back
  above already-read replies. A browsing reader is
  measured where they are, without moving; only one whose hand holds the list gets the
  divider undecided-by-measure. Never decided away from the reader (the app in the
  background or inactive, the list off screen or hidden under another page:
  `decidesNewMessagesWhenShown`): a following reader waits at the end and it's decided
  on the way back (`landOnNewMessagesIfBack`), on the screen they read it on.
- Not fitting: land at the divider under the header, browsing, once per mark
  (`landedNewMessages`). A browsing reader is never moved. Reaching the end clears it
  (`newMessagesPassed`): scrolled away above, or at rest at the end with it still on
  screen (the keyboard down, rows that shrank), where it leaves with motion (below).
- **On screen, the divider never jumps** (`NewDividerMotion`,
  `TranscriptListViewController+DividerMotion.swift`). Whatever takes it away while the
  reader sees it (being read at the end, `session.viewed` from the desktop, Mark as Read,
  the experiment turned off, a seen divider whose rows turn out to fit), its row is held
  (`holdingDivider`) and it fades on `Motion.swap` while its height closes on
  `Motion.collapse` (opening on `Motion.layout`); the rows ride along on the same curve. A
  reader following at the end keeps the end, so the rows above slide down into its place;
  a scrolled-up reader keeps the row they read, so the rows below ride up. One coming onto
  the screen for a mark already landed opens from a pixel the same way, and either motion
  turns round mid-flight keeping its springs' velocity (the mark coming back, or the reader
  taking the list while it leaves on being read). Off screen, away from the reader, or
  before it was ever drawn the change lands at once; Reduce Motion cross-fades. The row
  moves are exempt from the audit's snap rule while the `divider` motion runs.
- Colour stays neutral (`.secondary` line and label). The first time a mark's divider is on
  the reader's screen it starts slightly brighter (the label towards `.primary`) and dims to
  neutral (`transcript.divider.glowLift` 0.45, `transcript.divider.glowDuration` 1 s), once
  per mark (`dividerSighting`): not on relayout, cell reuse or scrolling back, never with
  Reduce Motion.
- Audited over time by `MotionAuditTests.testNewDivider<Change>_<bottom|up>` (desktop
  viewed, Mark as Read, Catch Up, earlier history, reconnect, setting off), with lab hooks
  `/lab/viewed`, `/lab/reconnect` and the `deep` catch-up shape in `scripts/session-lab.py`.
- In both modes, read early: likely sessions as the drawer arrives
  (`sessionDrawerArrived`), a pressed row on touch-down (`drawerRowPressed`), a cached
  session 2 s after live events, and keep the stream 30 s in the background
  (`BackgroundTimeClient`). A read wanted now joins one already on the wire for the
  same session instead of restarting it (`fetchingTranscripts`), so opening the drawer
  then pressing a row reads it once; a delayed read (live events, a dirty drain) still
  replaces one in flight. A message invalidated or reverted off screen marks a cached
  copy dirty, to be read again. None of these read while Home isn't connected; losing the connection
  cancels them and marks them dirty for the reconnect's snapshot. Starting foreground transcript work cancels in-flight
  background reads (prefetch, cached refreshes, active ancestry), natural triggers skip
  starting new background reads while an initial transcript request for the selected
  session is in flight (`isInitialTranscriptInFlight`), and when foreground loading ends
  `HomeFeature` re-triggers `resolveActiveAncestry` once for unresolved active sessions
  and refreshes up to 16 cancelled/skipped cached sessions (`dirtyCachedTranscriptIDs`)
  once before clearing the set.
- `MotionAuditTests.testReturnTo…` (each shape, place, and mode is its own test).

## Sends and pending messages

- A send from the bottom flies the composer's text into its bubble on the motion link,
  so flight and scroll are one motion. A browsing (or mid-glide) send fades in place
  while the list glides to the end. Preserve the text view's identity and focus when
  clearing the draft. Reduce Motion skips flights. Retry doesn't fly.
  A bubble that starts below the words (a time stamp above it) never pulls them toward
  the composer: `SendLift` raises the aim of the whole flight (words, attachments,
  label, photos and their masks) by a softened `max(0, gap)`
  (`transcript.send.liftSoftness`, 24 pt), so the words take up the list's speed
  without a corner as it carries the bubble past them. It arms only for a bubble that
  starts below (never under Reduce Motion), never follows one back down, and lets go
  over 0.15 s after `transcript.send.bubbleWaitMax` (0.3 s), a keyboard move or a drag.
  The flight's spring runs from its first frame all the same, and the flight stays open
  past its spring only while the words are visibly lifted.
  `SessionLabTests/testSendFliesIntoItsBubbleInOneMotion` traces it per frame
  (`SEND_MOTION_CASES=up-short,up-long,down-long,up-reply,down-reply`).
- Every composer send flies: steering into its dim bubble (`lastSentItemID`), queued
  into the pill (`ComposerSendTransition.flyIntoPill`), unsnapshotted sends (dictation's
  ↑, deferred sends) from the composer's frame. Flights overlap and own their own
  snapshots; a flight lands at once if its row leaves or changes kind.
- Sent images keep independent window-space copies
  from each composer thumbnail into its matching transcript image index. Like text,
  each copy interpolates from its captured origin to its live slot using the
  bubble's single spring progress, with no independent spring, lift or stagger.
  Photos, text and corner morphs arrive together. Animated ancestors use presentation geometry;
  dragging or dismissing the keyboard keeps that flight alive to its landing.
  synchronous scroll-follow uses current model geometry. Probes resolve through
  the grouped user message ID, including image-only `-images` transport items.
  Hold one fully landed display frame before revealing the real image, then fade
  the copy over those live pixels so a pending-to-delivered brightness change
  cannot leave a stale snapshot at the handoff.
  `transcript.send.imageDuration` (0.55 s) controls the
  shared send clock. Mixed text/files/location content keeps the existing send
  presentation with flown image slots cut out; an image-only row preserves its
  non-image content in a separate snapshot. Horizontal-strip clipping converges
  with the copy on the same progress.
  Reduce Motion fades copies at their destinations without travel;
  cancellation, reuse and a manual scroll restore the row and remove them.
  `SentImageFlightTests` guards ownership and live landings for 1/2/4 images,
  late slot sizing, keyboard retargeting, missing targets and stale cancellation tokens.
  `SentImageFlightLabTests/testSentPhotosLand` records presentation geometry and
  the final handoff (`SENT_FLIGHT_CASE=single|pair|four|text|keyboard|scrolled|reduced`).
- **Steering** messages are dim bubbles below Working, labelled Steering. **Queued**
  messages wait in a pill above the composer whose sheet (`QueuedMessagesSheet`, D-59
  option 3, Fitted Sheet · Rows) zooms out of it and is only as tall as the queue: a
  `.height` detent from its measured rows, growing with them and scrolling past just
  short of the large detent. Each message is a numbered row of two lines (a tap reads
  the rest) under its file or Pasted Text chips and image thumbnails, with quiet
  trailing icons at 44 pt: trash for Cancel Message (`DELETE …/inbox/{id}`) and ↑ on a
  small grey disc for Send Now (`PATCH …/inbox/{id}`). A swipe left cancels (a full
  swipe acts), a swipe right only reveals Send Now (a full swipe never sends), and a
  hold offers Send Now, Copy and Cancel Message, with the same VoiceOver actions.
  Nothing in it is red; it closes with a glass × (`Button(role: .close)`).
- Holding a waiting steering message offers Copy, Select, Send Now (only when nothing
  runs), Move to Queue, Delete (no confirmation), with matching VoiceOver actions. The
  menu sits on the bubble (or an overlay when textless) so the bubble's identity never
  changes.
- **Runs** (`UserMessageRun`, D-44 Grouped Corners): adjacent user messages form a
  run (pending and delivered never join; any other row or a caption ends it). One
  Steering label per waiting run; surfaces stack 4 pt apart; meeting trailing corners
  tighten to 6 pt; attachments keep 14 pt. The gap belongs to the upper row, so
  nothing moves inside its row as runs form. Plan runs in the controller
  (`userRunsByStableID`).
- **Promotion**: an accepted steering message keeps its row (reconfigure, never
  delete/insert), moves up past Working, undims, and drops its label as one motion on
  `Motion.layout` (`PromotionMotion`): change in place, then move. A label arriving on a
  message already on screen fades in on `Motion.swap`. Reduce Motion cross-fades the list
  on `Motion.reduced`. Row
  content morphs in Core Animation (`prepareMorphs`/`installMorphs`), so a main-thread
  stall can't snap it. A morph lands before anything else touches its row. Rows
  still growing in when a promotion starts (a queued message just delivered) hand
  their drawn height to the promotion's spring (`handGrowthsToPromotion`) instead of
  snapping to full height. Sent images carry server IDs from the start
  (`SessionFeature.localImages`).
- A message shows once: the inbox never lists one the transcript has, and the planner
  hides a pending row a transcript row echoes.
- A successful voice send (direct or through the delegator) restores its outbox
  admission into the matching mounted session immediately, including a pushed
  subagent. Inbox and transcript
  reads reconcile it; a stale page cannot remove it, an early delivery stays
  delivered, and a later SSE or REST echo cannot duplicate it. See
  [the delegator flow](voice-gpt-live.md#delegator-gpt-live-default).
- Tests: `testSteeringPromotionIsOneMotion`, `testGroupedSteeringRunPromotesInOneMotion`,
  `testGroupedSteeringRunBackToBack` (`-lab-promotion-trace`). `testSteeringIsSmooth`
  records steering cases (steer, keyboard down and moving, a run, queued, delete,
  move to queue, the New divider, a reply mid-promotion) and fails on flashes, rows
  drawn before their flight, and one-frame leaps (`STEERING_MOTION_CASES` picks cases,
  `STEERING_MOTION_OUT` keeps frames). In the lab the long return lands without New,
  so the divider case marks that check a non-strict expected failure.

## Drag from Transcript (OC-407)

- Shipped for everyone (graduated from the `transcriptDrag` experiment).
  `.transcriptDragSource(...)` adds non-interactive
  `TranscriptDragAnchorView` markers (`isUserInteractionEnabled = false`) register
  their bounds and `TranscriptDragPayload` with one per-cell
  `TranscriptCellDragCoordinator` installed on the cell's hosting views (including
  nested horizontal scroll hosts for `MarkdownBand` and `AgentFileCards`).
  Hit-testing, vertical and horizontal scrolling, reply text selection, Copy and
  steering context menus, disclosure taps, media/file taps, and drawer/back edge pans
  stay untouched.
- When anchors overlap (such as an inline `opencode-file://` link inside a paragraph),
  `TranscriptCellDragCoordinator` picks the smallest matching anchor (preferring inline
  `opencode-file://` links first). In a reply, a hold on code or a formula selects it like
  any text, and a hold on one already selected lifts the block (`selectionOwnsHold`); dragging
  the reply's Copy button (`ReplyActions`) carries the whole reply's Markdown
  text (`TranscriptDragPayload.markdownBlocks`, serialized lazily inside the item provider).
- Payloads (`TranscriptDragPayload`, `OpenCode/Transcript/TranscriptDragSource.swift`)
  encode or fetch data lazily off the main thread when the drop destination asks:
  - **Code blocks, math, and Mermaid source**: `UTType` for the fence language
    (`.swiftSource`, `.pythonScript`, `.javaScript`, `.shellScript`, `.json`, `.yaml`,
    etc., falling back to `.sourceCode`) plus plain text (`NSString`), with
    `suggestedName` (`snippet.<ext>`).
  - **Images**: tool image tiles (`ToolImageMosaic`), user attached images, named image
    bento tiles (`AgentImageGallery`), inline Markdown images, and rendered Mermaid
    cards register image bytes (`UTType.png` / `.jpeg` / `.gif` / `.webP` sniffed from
    magic bytes or downloaded via `AgentFileLoader`).
  - **Agent-written files and file links**: tool file rows, `AgentFileCards`, user file
    chips (`TranscriptFileChips`), and inline `opencode-file://` links (`LinkHitLayout.fileLink`)
    register a lazy file representation (`registerFileRepresentation`) that downloads
    to `AgentFileLoader.cacheURL` on demand, plus UTF-8 plain text for text files and an
    in-process file-URL representation for composer drops.
  - **Web links, link preview cards, and pull request cards**: `NSURL` plus plain text
    (`LinkMenuView` and `.transcriptDragSource(.url(...))`).
  - **User bubbles, Pasted Text cards, and replies (`ReplyActions`)**: plain text
    (`message.txt` / card title).
- **Lift previews**: cards, bands, and bubbles snapshot their surface onto a rounded
  clip path matching `TranscriptMetrics` radii (`UIColor.secondarySystemBackground` for
  cards, `UIColor.systemBackground` for bands and bubbles); inline file and web links
  use `UIPreviewParameters(textLineRects:)`.
- **Composer drop**: the composer and `ImagePasteTextView` accept dropped code, text, URLs, and non-image files alongside images (non-image files
  and `.agentFile` drags stage through `ComposerFileImporter` / `startFileImport` with
  its size prompt when `store.takesPasteAttachments` is true; short text appends to the
  draft; long text past `PastedText` limits attaches as a Pasted Text card when
  `store.takesPasteAttachments` is true).
- Tests: `TranscriptDragTests`, `TranscriptDragLabTests` (`-lab-drag-trace`).

## Revert to Here (OC-438)

- Shipped for everyone (graduated from the Edit Messages experiment, `editMessages`).
  Holding one of your own delivered messages in an idle session adds **Revert to Here**
  (`arrow.uturn.backward`) to its bubble context menu and VoiceOver actions
  (`TranscriptUserMessage.swift`, `TranscriptListViewController.swift`).
- Not offered while the agent is Working (`isRunning`), or on a message still pending
  (steering, queued, or waiting behind a failed send), failed, from an agent
  (`TranscriptUserMessage.isFromAgent`), or carrying an inline binary file whose bytes
  aren't retained (`TranscriptUserMessage.canRestoreToComposer`).
- **Revert to Here** (`revertToHereTapped`): plays `.confirm`, stages a revert at that
  message via `POST /api/session/{sessionID}/revert/stage` (`openCodeClient.stageRevert`),
  and once confirmed (`messageReverted`) sets `session.revertMessageID`, snapshots any
  pre-existing composer draft and shared location (`undoSnapshot`), restores the message's
  text (appended after a blank line when the composer already holds a draft), shared
  location, images, pasted text cards, and uploaded file references into the composer
  (`restoredPrompt(for:uuid:)`, `fillComposerDraft`), and focuses the composer
  (`composerFocusRequest`).
- Shows `UndoneRow` (`"Reverted from here · Undo"`, after an Edit undo too, with
  VoiceOver hints noting that sending a new message makes the revert permanent). Tapping
  **Undo** (`redoTapped`) calls `DELETE /api/session/{sessionID}/revert`
  (`openCodeClient.clearRevert`), restores the hidden turns and agent file changes, and
  restores the composer from `undoSnapshot` when the reverted draft is still untouched.
  Editing the draft, switching family sessions, or an external revert clear drops
  `undoSnapshot`; sending a new message commits the staged revert (`dropUndone()`) and
  starts the new branch.
- A failed revert plays `.error`, appends `"Couldn’t revert: …"`, and never leaves the
  transcript half-removed because `stageRevert` completes before mutating
  `session.revertMessageID` or the composer.
- Tests: `RunErrorTests`, `RunErrorLabTests`.
