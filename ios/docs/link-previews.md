# Reply link previews

Finished replies show their links above Copy, in reading order, as one
compact line each (D-47 option 6, Compact List, Kit's pick from the
round 4 playground). Streaming replies keep their ordinary inline links;
previews arrive at settlement.

- **Every link**, alone in its reply or one of several, is the same compact
  line (`LinkPreviewEntry`, at least 44 pt): a 20 pt favicon in a fixed
  leading column (GitHub's state glyph in its colour, X's mark, or the
  site's icon), the title on one line, and one quiet fact at the trailing
  end (the state, a commit's diff, a repository's stars, the site). There
  are no thumbnails; hairlines between lines are inset to the text column.
- **Past three links** the rest wait behind “N more ⌄” at the right end of
  the Copy row (`LinkPreviewMoreButton`). It opens them in place on the
  transcript's disclosure motion (`linkLists`) and, open, turns up to close
  them. VoiceOver reads Show All Links or Show Fewer Links, with how many
  show as its value.
- GitHub state is a coloured word in the facts (Open green, Merged or
  Completed purple, Closed red, Draft grey) at the line's end, and the
  favicon's glyph. There
  are no avatars, branch rows, or label chips.
- **Without metadata** a link is named from its path (“Background
  transfers”), or its domain when the path is a hash or an ID; a post that
  couldn't load reads “Post unavailable” under its handle.
- Holding a row previews its full card (`LinkPreviewCard`: a poster or page
  image above the title, else the row with a two-line title) over the link
  menu (Open in Safari, Copy Link, Share). A tap opens the link, in the
  in-app browser when that's on. Each row is one accessible link, labelled
  as it reads.
- At accessibility text sizes titles wrap to three lines and favicons stop
  growing at 28 pt.

## Metadata

| Link | Source | Entry |
| --- | --- | --- |
| Public GitHub repository | GitHub REST repository endpoint | github.com · name · description, else stars and language |
| Public GitHub issue | GitHub REST issue endpoint | repository #n · title · state, comments, labels |
| Public GitHub pull request | GitHub REST pull endpoint | repository #n · title · state, +/− |
| Public GitHub commit | GitHub REST commit endpoint | repository SHA · subject · author, +/− |
| YouTube watch, share, short, live or embed URL | YouTube oEmbed, fixed first-party thumbnail path | YouTube · title · channel, poster thumbnail |
| X post | Official oEmbed endpoint | author @handle · two lines of text |
| Other public web URL | Domain-only site icon service | domain · path |

Private GitHub repositories have no automatic metadata: the phone does not
borrow the server's GitHub credentials. Rate limits, offline failures and
unsupported link shapes keep a usable plain link. A preview never guesses a
PR's status from its URL. Checks, file excerpts, X media and quoted posts
are not returned by the selected requests and are not invented. Avatars are
not fetched.

Generic Open Graph metadata still requires a server-supplied source; the
`LinkPreviewStore.supply` seam renders a title, description and picture,
but current V2 does not deliver that metadata. The app does not request
arbitrary pages or arbitrary image URLs just because an agent named them.
Image link previews are the one exception: they make bounded direct-image
reads, including HTTPS tailnet gallery links, as specified in
[media.md](media.md#image-links). They don't fetch page metadata or
relax `LinkPreviewPolicy.isPreviewable`.

## Loading

`RichLinkSource` accepts strict identifiers at known first-party hosts. It
constructs API and thumbnail URLs itself; query strings, fragments and
response-provided URLs never become requests. `LinkPreviewTransport`
refuses redirects, uses an ephemeral cookie-free session, sets
`allowsConstrainedNetworkAccess = false` on both the session and every
preview/icon request, caps JSON at 1 MB and artwork at 2 MB while receiving, and times
out. `LinkPreviewLoader` and `SiteIconLoader` also check
`NetworkPathMonitor.shared.isConstrained` before fetching (returning `.deferred`
while keeping any cached or stale metadata, never caching `.deferred` as a
permanent icon result) and skip poster artwork downloads when
`NetworkPathMonitor.shared.shouldDeferLargePrefetch` is true. `LinkPreviewStore`
observes `NetworkPathMonitor` and retries visible deferred previews and site
icons (bounded) when the path becomes unconstrained. ImageIO downsamples artwork before decoding full pixels.

The loader coalesces requests per normalised URL. GitHub and video metadata
expire after five minutes; X text retains its seven-day cache. Missing links
last a day, while transport and rate-limit failures preserve any previously
loaded rich metadata (stale-while-revalidate) and are not persisted as
failures; a failed refresh waits at least 30 s and is retried only by a
later appearance, never by polling. The memory cache retains at most 64
records (site icons 128), however they reached it, and a memory warning
empties both; the disk cache keeps at most 50 MB. Each record's file carries
its retention date in an extended attribute, so the sweep (when the loader
is made, then at most every ten minutes, off the loader's actor) reads no
record; one written before the attribute is read once and tagged. A card draws from memory only
(`LinkPreviewClient.stale` reads no file): a cold first draw shows the plain
link, and a record kept on disk reaches memory inside the loader's `load`,
reloading the row while it revalidates.

Before metadata arrives a link shows what its URL already says (its
repository and number, `@handle`, YouTube) and what it is (Pull request,
Issue, Commit, Post, Video) in tertiary grey; no blank lines are reserved. When the metadata lands, the
controller-owned store reloads the affected reply-end rows through the
transcript's idle repaint path (never during a drag or a reveal glide) and
`capturePositionAnchor(reloading:)` keeps a browsing reader's position: a
row that grows does so below what they're reading. A picture decodes only
when the card over a link's hold menu first draws it (the compact rows never
show it), and a memory warning drops decoded pictures and each reply's
remembered links, never what a row shows. No network or image work runs in reducers.

Metadata repaints mark the row revised at the actual reload, after any drag or
streaming delay, and use the image-preview `RowGrowth` spring. Each compact link
reports its signed height delta through `AgentImageRowGrowth`; later links and
Copy follow that same progress. Changes above the reading anchor land with offset
compensation. A failed preview keeps its plain link, with any height contraction
following the same path. Only replaced text crossfades with a short blur. Shared
titles, hosts and X marks stay sharp; a GitHub glyph changes colour in place, and
site icons crossfade in their fixed slot. At accessibility sizes the icon and
facts align to the first text baseline, so wrapping grows below them. Dividers
follow the same block growth as their link. Previous pixels survive cell reloads
and interrupted fades. First paints
of history do not animate. Reduce Motion keeps only the crossfade. Duration,
zero-bounce row spring and blur live under `transcript.links.*`.

## Native fixture

The session lab's `rich-link-previews` checkpoint plus `-lab-link-previews`
serves fictional GitHub, X and YouTube metadata, site icons and a generated
poster without contacting those services: a lone PR, a reply with six mixed
links (an issue, the repository, an X post, a deleted post, a video and a
docs page), and a PR with a commit. `-lab-link-preview-delay <ms>` delays the
answers. `LinkPreviewLabTests` checks that a lone link is the same compact line as the rest, every kind of lone link on the `rich-link-singles` checkpoint, the Copy row's chevron opening and closing, in light
and dark, their painted pixels, the hold menu, accessibility sizes with
Reduce Motion, and that late metadata never moves a browsing reader.
`testCompareRichLinkStack` drives identical navigation on both builds for
`scripts/lab-compare.sh`, including each build's own expand control.
