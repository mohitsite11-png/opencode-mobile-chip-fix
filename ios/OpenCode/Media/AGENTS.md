# `OpenCode/Media`: Media Viewer, Agent Files, Link Previews & Mermaid

Specs: [docs/media.md](../../docs/media.md), [docs/link-previews.md](../../docs/link-previews.md).

## What lives here

- **Full-screen image viewer:** `MediaPresentation.swift`, `TranscriptImageViewer.swift`, `ZoomableImagePage.swift`, `MediaTransitionTrace.swift`.
- **Syntax highlighting:** `SyntaxHighlighter.swift`.
- **Agent files & inline image galleries (`AgentFiles/`):** `AgentFileLoader.swift`, `AgentFileReference.swift`, `AgentFileCheck.swift` (whether a named file is there, for Session Media), `FullscreenFile.swift` (file I/O and playback), `FileContent.swift` (rendering leaves), `AgentTextDocument.swift` (the code viewer's document), `AgentImageBento.swift`, `AgentImageGallery.swift`, `AgentImagePreviews.swift` (the store), `AgentImageReads.swift` (shapes, downloads, probes), `AgentImageSizeCache.swift`, `AgentImageVisibility.swift`.
- **Link previews (`LinkPreviews/`):** `LinkPreview.swift`, `LinkPreviewClient.swift`, `LinkPreviewStore.swift`, `LinkPreviewTransport.swift`, `RichLinkPreview.swift`, `SiteIcon.swift`.
- **Session Media (`SessionMedia/`):** `SessionMediaIndex.swift` (what a session shared, from its rows, without hidden ones), `SessionMediaFeature.swift` (the sheet's reducer: filters, Media's Tiles / List layout, bounded older-history reads), `SessionMediaView.swift` (the sheet, its collection view of hosted cards), `SessionMediaTiles.swift` (the Media tab's grid: month grouping, tiles, the serial tile preview loader), `SessionMediaGallery.swift` (the session's media as `FullscreenViewer` pages: held images and image, video and audio files). Opened by `SessionFeature+Media.swift` (`ActivePicker.media`).
- **Mermaid diagrams (`Mermaid/`):** `MermaidDiagramView.swift`, `MermaidLayout.swift` (Pele layout off the main actor, warmed by the Markdown parse), `MermaidRenderer.swift`, `MermaidSyntax.swift`.
- **Does not belong here:** Interactive in-app web browsing (`Browser/`) or transcript cell hosting (`Transcript/`).

## Canonical primitives (reuse, don't duplicate)

- **Per-key async deduplication & expiring disk cache:** `CoalescedLoaderActor` (`LinkPreviews/LinkPreviewClient.swift`) is the one-in-flight-per-key primitive (`MediaReferenceLoader`, `LinkPreviewLoader`, `SiteIconLoader`, `ProjectIconLoader`); `CoalescedReadQueue` in the same file is its serial variant (`ImageLinkLoader`); `LinkPreviewLoader` + `SiteIconLoader` share `CoalescedDiskCache` for memory + SHA-256 disk caching — never write another bespoke in-flight task/disk cache actor.
- **Single offscreen Mermaid renderer:** `MermaidRenderer.swift` renders diagrams using one shared offline `WKWebView` backed by `Vendor/Mermaid` (torn down 30 s after the last render) — never spin up one `WKWebView` per diagram row, and never run Pele's JavaScript on the main actor (`MermaidLayout`).
- **Gesture arbitration:** Dismiss drags in `FullscreenViewer` / `ZoomableImagePage` coordinate with zoom scale (`MediaZoomGeometryTests`, `MediaDismissDragTests`) and `DirectionalPanGestureRecognizer` (`Core/BackSwipe.swift`).

## Invariants & traps

- **No glass on media or code:** Never apply Liquid Glass to image cards, bento cells, file viewers, or code blocks (`docs/media.md`).
- **Link preview stability:** Arriving site icons (`SiteIcon.swift`) and rich link previews must never shift surrounding transcript text (`LinkIconsLabTests/testAnArrivingIconMovesNoText`) or move existing bento images when a later image resolves (`ImagePreviewLabTests`).
- **Side effects via dependencies:** Saving images/files to Photos or Files and copying links must go through reducer actions and dependencies, never directly inside views.
- **Rows show thumbnails, the viewer and export originals:** inline attachment images come from `MediaReferenceResolver.thumbnail` (same point size, fewer pixels, `thumb:` cache key); `CachedImage.decoded` is the original, for the viewer, Save and Share only. Never compare images by pixels (`pngData()`) in `==`.
- **No disk reads while drawing:** `LinkPreviewLoader.stale(_:)` and `AgentImageSizeCache.size(for:)` answer from memory only (a cold miss is nil). A link record kept on disk reaches memory inside the loader's async `load`, and image shapes are read off the main thread once, when the cache is made at launch.

## Verification

- Unit: `SessionMediaTests`, `MediaDecodeTests`, `MediaZoomGeometryTests`, `MediaDismissDragTests`, `AgentFileTests`, `AgentImagePreviewTests`, `LinkPreviewTests`, `RichLinkPreviewTests`, `SiteIconTests`, `MathAndMermaidTests`.
- UI: `~/bin/mac-sim-lease -- scripts/test-tier.sh area media`.
