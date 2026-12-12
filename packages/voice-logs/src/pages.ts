// The web viewer: a list of a device's calls and traces, the four-track
// replay matching the voice demo's timeline (user, voice, delegator, tools),
// and a debugging trace's details and filterable event timeline.

const esc = (text: string) =>
  text.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]!)

const fmt = (seconds: number) => {
  const total = Math.round(seconds)
  return total < 60 ? `${total}s` : `${Math.floor(total / 60)}m ${total % 60}s`
}

const style = `
:root { --bg:#f5f5f7; --panel:#fff; --ink:#1d1d1f; --muted:#6e6e73; --line:#e3e3e8; --user:#ff9f0a; --voice:#0a84ff; --delegator:#bf5af2; --tool:#30d158; --error:#ff453a;
  font:14px/1.4 -apple-system,BlinkMacSystemFont,"SF Pro Text",system-ui,sans-serif; color:var(--ink); background:var(--bg); }
@media (prefers-color-scheme: dark) { :root { --bg:#000; --panel:#1c1c1e; --ink:#f5f5f7; --muted:#98989f; --line:#2c2c2e; } }
* { box-sizing:border-box; } body { margin:0; } a { color:inherit; }
.bar { display:flex; align-items:center; gap:12px; padding:12px 16px; background:var(--panel); border-bottom:1px solid var(--line); position:sticky; top:0; z-index:2; }
.brand { font-weight:600; } .muted { color:var(--muted); } .spacer { flex:1; }
.btn { border:1px solid var(--line); background:var(--panel); color:inherit; border-radius:999px; padding:6px 14px; min-height:32px; font:inherit; cursor:pointer; }
.btn.primary { background:var(--ink); color:var(--panel); border-color:var(--ink); }
main { max-width:900px; margin:0 auto; padding:16px; }
.call { display:flex; justify-content:space-between; gap:12px; padding:12px 16px; background:var(--panel); border:1px solid var(--line); border-radius:12px; margin-bottom:8px; text-decoration:none; }
.call:hover { border-color:var(--muted); }
.timeline { display:flex; background:var(--panel); border-bottom:1px solid var(--line); }
.labels { flex:0 0 130px; border-right:1px solid var(--line); }
.ruler-label { height:22px; border-bottom:1px solid var(--line); }
.label { height:40px; display:flex; align-items:center; gap:8px; padding:0 12px; font-size:12px; color:var(--muted); border-bottom:1px solid var(--line); }
.dot { width:8px; height:8px; border-radius:50%; } .dot.user{background:var(--user)} .dot.voice{background:var(--voice)} .dot.delegator{background:var(--delegator)} .dot.tool{background:var(--tool)}
.scroll { flex:1; overflow-x:auto; scrollbar-width:none; } .scroll::-webkit-scrollbar { display:none; }
.canvas { position:relative; cursor:pointer; }
.ruler { position:relative; height:22px; border-bottom:1px solid var(--line); }
.tick { position:absolute; top:0; height:100%; border-left:1px solid var(--line); font-size:10px; color:var(--muted); padding:4px 0 0 3px; }
.track { position:relative; height:40px; border-bottom:1px solid var(--line); }
.span { position:absolute; top:7px; height:26px; border-radius:6px; overflow:hidden; }
.span .ghost { position:absolute; inset:0; opacity:.18; }
.span .fill { position:absolute; top:0; bottom:0; left:0; padding:0 6px; font-size:11px; line-height:26px; color:#fff; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.track[data-track=user] .ghost, .track[data-track=user] .fill { background:var(--user); }
.track[data-track=voice] .ghost, .track[data-track=voice] .fill { background:var(--voice); }
.track[data-track=delegator] .ghost, .track[data-track=delegator] .fill { background:var(--delegator); }
.track[data-track=tool] .ghost, .track[data-track=tool] .fill { background:var(--tool); color:#00290f; }
.span.failed .fill { background:var(--error) !important; color:#fff; }
.marker { position:absolute; top:22px; bottom:0; border-left:1px dashed var(--muted); opacity:.2; pointer-events:none; }
.marker.passed { opacity:.55; }
.playhead { position:absolute; top:0; bottom:0; width:2px; margin-left:-1px; background:var(--error); pointer-events:none; }
.controls { display:flex; align-items:center; gap:12px; padding:10px 16px; background:var(--panel); border-bottom:1px solid var(--line); }
.controls input[type=range] { flex:1; }
.time { font-variant-numeric:tabular-nums; color:var(--muted); min-width:56px; text-align:right; }
ol { list-style:none; margin:0; padding:0; display:flex; flex-direction:column; gap:6px; }
li { display:flex; gap:10px; font-size:13px; cursor:pointer; animation:in .25s ease-out; }
@keyframes in { from { opacity:0; transform:translateY(4px); } }
@media (prefers-reduced-motion: reduce) { li { animation:none; } }
li time { color:var(--muted); font-variant-numeric:tabular-nums; flex:0 0 52px; }
li .who { flex:0 0 88px; font-weight:600; }
.who.audio{color:#30b0c7} .who.audio.bad{color:var(--error)} .who.user{color:var(--user)} .who.voice{color:var(--voice)} .who.delegator{color:var(--delegator)} .who.tool{color:var(--tool)} .who.marker{color:var(--muted)}
li .text { flex:1; min-width:0; overflow-wrap:anywhere; }
li pre.text { margin:0; padding:8px 10px; white-space:pre-wrap; font:12px/1.45 ui-monospace,"SF Mono",monospace; background:var(--bg); border-left:3px solid var(--delegator); border-radius:0 6px 6px 0; }
li pre.text.voice { border-left-color:var(--voice); }
.tag { display:inline-block; font-size:11px; font-weight:600; padding:1px 7px; border-radius:999px; border:1px solid currentColor; margin-right:6px; vertical-align:1px; }
.tag.bad { color:var(--error); } .tag.warn { color:var(--user); } .tag.quiet { color:var(--muted); }
h2 { font-size:13px; text-transform:uppercase; letter-spacing:.04em; color:var(--muted); margin:24px 0 8px; }
.card { background:var(--panel); border:1px solid var(--line); border-radius:12px; padding:12px 16px; }
dl.details { display:grid; grid-template-columns:max-content 1fr; gap:4px 16px; margin:0; }
dl.details dt { color:var(--muted); } dl.details dd { margin:0; overflow-wrap:anywhere; }
.summary { white-space:pre-wrap; overflow-wrap:anywhere; }
pre.mono { margin:0; padding:12px 16px; white-space:pre-wrap; overflow-wrap:anywhere; font:12px/1.45 ui-monospace,"SF Mono",monospace; background:var(--panel); border:1px solid var(--line); border-radius:12px; }
.shot { display:block; max-width:min(100%,360px); max-height:70vh; border:1px solid var(--line); border-radius:12px; }
.filters { display:flex; flex-wrap:wrap; gap:6px; align-items:center; margin-bottom:8px; }
.chip { border:1px solid var(--line); background:var(--panel); color:var(--muted); border-radius:999px; padding:3px 10px; font:12px/1.4 inherit; cursor:pointer; }
.chip[aria-pressed=true] { color:var(--ink); border-color:var(--ink); }
.search { flex:1; min-width:160px; border:1px solid var(--line); background:var(--panel); color:inherit; border-radius:999px; padding:5px 12px; font:inherit; }
.table-wrap { background:var(--panel); border:1px solid var(--line); border-radius:12px; overflow:auto; max-height:75vh; }
table.events { width:100%; border-collapse:collapse; font:12px/1.4 ui-monospace,"SF Mono",monospace; }
table.events th { position:sticky; top:0; background:var(--panel); text-align:left; color:var(--muted); font-weight:600; padding:6px 10px; border-bottom:1px solid var(--line); }
table.events td { padding:4px 10px; border-bottom:1px solid var(--line); vertical-align:top; overflow-wrap:anywhere; }
table.events td.t { white-space:nowrap; color:var(--muted); font-variant-numeric:tabular-nums; }
table.events tr.err td { color:var(--error); }
.k { white-space:nowrap; font-weight:600; } .k.voice{color:var(--voice)} .k.stream{color:var(--delegator)} .k.requestStart,.k.requestEnd,.k.networkMetrics{color:#30b0c7} .k.mark{color:var(--user)} .k.lifecycle,.k.navigation{color:var(--muted)}
details summary { cursor:pointer; color:var(--muted); margin-bottom:8px; }
`

export type ListItem =
  | { type: "call"; id: string; at: string; title: string; startedAt: string; duration: number; engine: string }
  | { type: "trace"; id: string; at: string; title: string; createdAt: string; trigger: string; screen: string }

const triggers: Record<string, [string, string]> = {
  crash: ["crash", "bad"],
  streamStalled: ["stall", "bad"],
  callDropped: ["drop", "bad"],
  shake: ["shake", "warn"],
  snapshot: ["snapshot", "quiet"],
}
const tag = (trigger: string) => {
  if (!trigger) return ""
  const [label, tone] = triggers[trigger] ?? [trigger, "quiet"]
  return `<span class="tag ${tone}">${esc(label)}</span>`
}
const plural = (n: number, word: string) => `${n} ${word}${n === 1 ? "" : "s"}`

export function listPage(owner: string, items: ListItem[]) {
  const rows = items
    .map((c) =>
      c.type === "call"
        ? `<a class="call" href="/c/${owner}/${esc(c.id)}"><span>${esc(c.title)}</span>
      <span class="muted"><span class="when" data-at="${esc(c.startedAt)}"></span> · ${fmt(c.duration)}${c.engine ? ` · ${esc(c.engine)}` : ""}</span></a>`
        : `<a class="call" href="/c/${owner}/t/${esc(c.id)}"><span>${tag(c.trigger)}${esc(c.title)}</span>
      <span class="muted"><span class="when" data-at="${esc(c.createdAt)}"></span>${c.screen ? ` · ${esc(c.screen)}` : ""}</span></a>`,
    )
    .join("")
  const calls = items.filter((i) => i.type === "call").length
  return `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Voice Calls and Traces</title><style>${style}</style></head><body>
<div class="bar"><div class="brand">Voice calls and traces</div><div class="muted">${plural(calls, "call")} · ${plural(items.length - calls, "trace")} · kept 30 days</div></div>
<main>${rows || `<p class="muted">Nothing yet. Turn on Developer Mode in the app's Settings → Diagnostics.</p>`}</main>
<script>for (const el of document.querySelectorAll(".when")) el.textContent = new Date(el.dataset.at).toLocaleString([], { dateStyle: "medium", timeStyle: "short" })</script>
</body></html>`
}

export function replayPage(owner: string, logJSON: string) {
  // JSON inside <script type="application/json"> must not close the tag.
  const data = logJSON.replace(/</g, "\\u003c")
  return `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Voice Call</title><style>${style}</style></head><body>
<div class="bar"><a class="btn" href="/c/${owner}">All Calls</a><div class="brand" id="title"></div><div class="muted" id="sub"></div></div>
<section class="timeline">
  <div class="labels"><div class="ruler-label"></div>
    <div class="label"><i class="dot user"></i>User dictating</div><div class="label"><i class="dot voice"></i>Voice agent</div>
    <div class="label"><i class="dot delegator"></i>Delegator</div><div class="label"><i class="dot tool"></i>Tool calls</div></div>
  <div class="scroll" id="scroll"><div class="canvas" id="canvas">
    <div class="ruler" id="ruler"></div>
    <div class="track" data-track="user"></div><div class="track" data-track="voice"></div>
    <div class="track" data-track="delegator"></div><div class="track" data-track="tool"></div>
    <div id="markers"></div><div class="playhead" id="playhead"></div>
  </div></div>
</section>
<div class="controls">
  <button class="btn primary" id="play">Play</button>
  <input type="range" id="seek" min="0" step="0.05" aria-label="Position">
  <span class="time" id="time">0s</span>
  <select class="btn" id="speed" aria-label="Playback speed"><option value="0.5">0.5×</option><option value="1" selected>1×</option><option value="2">2×</option><option value="4">4×</option></select>
</div>
<main><ol id="log"></ol></main>
<script type="application/json" id="data">${data}</script>
<script>
const log = JSON.parse(document.getElementById("data").textContent)
const PX = 60, $ = (id) => document.getElementById(id)
const duration = Math.max(log.endedAt ? (Date.parse(log.endedAt) - Date.parse(log.startedAt)) / 1000 : 0,
  ...log.spans.map((s) => s.end ?? s.start), ...log.notes.map((n) => n.t), 0.1)
const fmt = (s) => { const t = Math.round(s); return t < 60 ? t + "s" : Math.floor(t / 60) + "m " + (t % 60) + "s" }
$("title").textContent = log.title
$("sub").textContent = new Date(log.startedAt).toLocaleString([], { dateStyle: "medium", timeStyle: "short" }) + " · " + fmt(duration) + (log.engine ? " · " + log.engine : "")
$("canvas").style.width = (duration * PX + 200) + "px"
for (let s = 0; s <= duration + 3; s += 5) {
  const tick = document.createElement("div"); tick.className = "tick"; tick.style.left = s * PX + "px"; tick.textContent = s + "s"; $("ruler").append(tick)
}
const spans = log.spans.map((span) => {
  const el = document.createElement("div"); el.className = "span" + (span.failed ? " failed" : "")
  const end = span.end ?? span.start
  el.style.left = span.start * PX + "px"; el.style.width = Math.max(4, (end - span.start) * PX) + "px"
  el.title = [span.label, span.detail].filter(Boolean).join("\\n")
  el.innerHTML = '<div class="ghost"></div><div class="fill"></div>'
  el.querySelector(".fill").textContent = span.label
  document.querySelector('.track[data-track="' + span.track + '"]').append(el)
  return { span, end, fill: el.querySelector(".fill") }
})
const markers = log.notes.filter((n) => n.kind === "marker" || (n.kind === "audio" && n.text.startsWith("⚠︎"))).map((n) => {
  const el = document.createElement("div"); el.className = "marker"; el.style.left = n.t * PX + "px"; el.title = n.text; $("markers").append(el); return { n, el }
})
const names = { user: "You", voice: "Voice", delegator: "Delegator", tool: "Tool" }
const events = [
  ...log.spans.map((s) => ({ t: s.start, who: names[s.track], cls: s.track, text: [s.label, s.detail].filter(Boolean).join(" — "), block: false })),
  ...log.notes.map((n) => ({ t: n.t, who: n.kind === "received" ? "→ Delegator" : n.kind === "injected" ? "→ Voice" : n.kind === "audio" ? "Audio" : "•",
    cls: n.kind === "received" ? "delegator" : n.kind === "injected" ? "voice" : n.kind === "audio" ? (n.text.startsWith("⚠︎") ? "audio bad" : "audio") : "marker",
    text: n.text, block: n.kind === "received" || n.kind === "injected" })),
].sort((a, b) => a.t - b.t)
let shown = 0
function renderEvents(t) {
  const want = events.filter((e) => e.t <= t).length
  if (want < shown) { $("log").replaceChildren(); shown = 0 }
  for (; shown < want; shown++) {
    const e = events[shown], li = document.createElement("li")
    li.innerHTML = '<time></time><span class="who ' + e.cls + '"></span>' + (e.block ? '<pre class="text ' + e.cls + '"></pre>' : '<span class="text"></span>')
    li.querySelector("time").textContent = e.t.toFixed(1) + "s"; li.querySelector(".who").textContent = e.who; li.querySelector(".text").textContent = e.text
    li.onclick = () => seek(e.t); $("log").append(li)
  }
}
let time = 0, playing = false, anchor = null, speed = 1
$("seek").max = duration
function render() {
  if (playing) { time = Math.min(duration, anchor.t + (performance.now() - anchor.at) / 1000 * speed); if (time >= duration) pause() }
  for (const { span, end, fill } of spans) fill.style.width = time <= span.start ? "0" : Math.max(4, Math.min(end, time) - span.start) * PX + "px"
  for (const { n, el } of markers) el.classList.toggle("passed", time >= n.t)
  $("playhead").style.left = time * PX + "px"; $("seek").value = time; $("time").textContent = fmt(time)
  renderEvents(time)
  if (playing) {
    const scroll = $("scroll"), x = time * PX
    if (x < scroll.scrollLeft + 40 || x > scroll.scrollLeft + scroll.clientWidth - 120) scroll.scrollLeft = x - 120
    if (shown) scrollTo({ top: document.body.scrollHeight, behavior: matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth" })
    requestAnimationFrame(render)
  }
}
function play() { if (time >= duration) time = 0; playing = true; anchor = { at: performance.now(), t: time }; $("play").textContent = "Pause"; requestAnimationFrame(render) }
function pause() { playing = false; $("play").textContent = "Play" }
function seek(t) { time = Math.max(0, Math.min(duration, t)); if (playing) anchor = { at: performance.now(), t: time }; render() }
$("play").onclick = () => (playing ? (pause(), render()) : play())
$("seek").oninput = (e) => seek(Number(e.target.value))
$("speed").onchange = (e) => { speed = Number(e.target.value); if (playing) anchor = { at: performance.now(), t: time } }
$("canvas").onclick = (e) => seek((e.clientX - $("canvas").getBoundingClientRect().left) / PX)
document.addEventListener("keydown", (e) => { if (e.code === "Space" && e.target === document.body) { e.preventDefault(); $("play").click() } })
render()
</script></body></html>`
}

// JSON inside <script type="application/json"> must not close the tag.
const embed = (value: unknown) => JSON.stringify(value).replace(/</g, "\\u003c")

export function tracePage(owner: string, id: string, traceJSON: string) {
  let trace: any = {}
  try {
    trace = JSON.parse(traceJSON) ?? {}
  } catch {}
  const str = (v: unknown) => (typeof v === "string" ? v : "")
  const device = trace.device ?? {}
  const context = trace.context ?? {}
  const files = trace.files ?? {}
  const app = [str(device.appVersion), str(device.build) && `(${str(device.build)})`, str(device.distribution)].filter(Boolean).join(" ")
  const screen = [str(context.screen), str(context.sessionTitle) && `“${str(context.sessionTitle)}”`, str(context.project) && `in ${str(context.project)}`]
    .filter(Boolean)
    .join(" ")
  const rows: [string, string][] = [
    ["App", app],
    ["Device", str(device.model)],
    ["iOS", str(device.system)],
    ["Server", str(context.serverID || context.server)],
    ["Screen", screen],
    ["Session", str(context.sessionID)],
    ["Connection", str(context.connection)],
    ["Call", str(context.call)],
  ]
  const details = rows
    .filter(([, v]) => v)
    .map(([k, v]) => `<dt>${esc(k)}</dt><dd>${esc(v)}</dd>`)
    .join("")
  const shot = str(files["screenshot.jpg"]).replace(/\s+/g, "")
  const image = shot && /^[A-Za-z0-9+/]+={0,2}$/.test(shot) ? `<h2>Screenshot</h2><img class="shot" alt="Screenshot when the trace was taken" src="data:image/jpeg;base64,${shot}">` : ""
  const highlights = Array.isArray(trace.highlights) ? trace.highlights.filter((h: unknown) => typeof h === "string") : []
  let events: unknown[] | null = null
  try {
    const parsed = JSON.parse(str(files["timeline.json"]))
    if (Array.isArray(parsed) && parsed.every((e) => typeof e === "object" && e !== null)) events = parsed
  } catch {}
  const previous = str(files["previous-run.txt"])
  const timeline = events
    ? `<div class="filters" id="kinds"></div>
<div class="filters"><input class="search" id="search" type="search" placeholder="Search events" aria-label="Search events"><span class="muted" id="count"></span></div>
<div class="table-wrap"><table class="events"><thead><tr><th>Time</th><th>Kind</th><th>Name / path</th><th>Detail</th></tr></thead><tbody id="rows"></tbody></table></div>
<script type="application/json" id="data">${embed(events)}</script>`
    : `<pre class="mono">${esc(str(files["timeline.txt"]) || "(no timeline)")}</pre>`
  return `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${esc(str(trace.title) || "Trace")}</title><style>${style}</style></head><body>
<div class="bar"><a class="btn" href="/c/${owner}">All</a><div class="brand">${tag(str(trace.trigger))}${esc(str(trace.title) || "Trace")}</div>
<div class="muted"><span class="when" data-at="${esc(str(trace.createdAt))}"></span></div><div class="spacer"></div>
<a class="btn" href="/v1/traces/${owner}/${esc(id)}" download="trace-${esc(id)}.json">Download JSON</a></div>
<main>
${details ? `<h2>Details</h2><div class="card"><dl class="details">${details}</dl></div>` : ""}
${str(trace.summary) ? `<h2>Summary</h2><div class="card summary">${esc(str(trace.summary))}</div>` : ""}
${image}
${highlights.length ? `<h2>Highlights</h2><pre class="mono">${esc(highlights.join("\n"))}</pre>` : ""}
<h2>Timeline</h2>
${timeline}
${previous ? `<h2>Previous run</h2><details><summary>Show the run before this one</summary><pre class="mono">${esc(previous)}</pre></details>` : ""}
</main>
<script>
for (const el of document.querySelectorAll(".when")) { const d = new Date(el.dataset.at); if (!isNaN(d)) el.textContent = d.toLocaleString([], { dateStyle: "medium", timeStyle: "medium" }) }
const data = document.getElementById("data")
if (data) {
  const events = JSON.parse(data.textContent)
  const num = (v) => typeof v === "number" && isFinite(v)
  let origin = events.map((e) => e.monotonicSeconds).find(num)
  let prev = origin
  const ms = (v) => (num(v) ? Math.round(v) + "ms" : null)
  const error = (v) => v == null ? null : typeof v === "string" ? v
    : typeof v === "object" ? Object.entries(v).map(([k, inner]) => { const vals = inner && typeof inner === "object" ? Object.values(inner) : []; return vals.length ? k + "(" + vals.join(",") + ")" : k }).join(" ") : String(v)
  const known = new Set(["id", "kind", "monotonicSeconds", "wallDate", "name", "sessionID", "navigationEpoch", "requestID", "method", "path", "reason", "statusCode", "errorCategory",
    "durationMilliseconds", "wireBytes", "decodedBytes", "contentEncoding", "protocolName", "connectionReused", "dnsMilliseconds", "connectMilliseconds", "tlsMilliseconds",
    "firstByteMilliseconds", "downloadMilliseconds", "excerpt"])
  const rows = events.map((e) => {
    const kind = String(e.kind ?? "")
    if (num(e.monotonicSeconds)) {
      if (!num(origin) || (num(prev) && e.monotonicSeconds < prev)) origin = e.monotonicSeconds
      prev = e.monotonicSeconds
    }
    const time = num(e.monotonicSeconds) && num(origin) ? "+" + Math.max(0, e.monotonicSeconds - origin).toFixed(3) + "s" : ""
    const wall = typeof e.wallDate === "string" ? e.wallDate : ""
    const what = [e.name, e.method, e.path].filter((v) => v != null && v !== "").join(" ")
    const err = error(e.errorCategory)
    const detail = [
      num(e.statusCode) ? "status=" + e.statusCode : null,
      ms(e.durationMilliseconds),
      err ? "error=" + err : null,
      e.reason ? String(e.reason) : null,
      e.excerpt ? "“" + e.excerpt + "”" : null,
      num(e.navigationEpoch) ? "epoch=" + e.navigationEpoch : null,
      num(e.wireBytes) ? "wire=" + e.wireBytes : null,
      num(e.decodedBytes) ? "decoded=" + e.decodedBytes : null,
      e.contentEncoding ? "encoding=" + e.contentEncoding : null,
      e.protocolName ? "protocol=" + e.protocolName : null,
      typeof e.connectionReused === "boolean" ? (e.connectionReused ? "reused" : "new connection") : null,
      num(e.dnsMilliseconds) ? "dns=" + ms(e.dnsMilliseconds) : null,
      num(e.connectMilliseconds) ? "connect=" + ms(e.connectMilliseconds) : null,
      num(e.tlsMilliseconds) ? "tls=" + ms(e.tlsMilliseconds) : null,
      num(e.firstByteMilliseconds) ? "ttfb=" + ms(e.firstByteMilliseconds) : null,
      num(e.downloadMilliseconds) ? "download=" + ms(e.downloadMilliseconds) : null,
      e.requestID ? "req=" + e.requestID : null,
      e.sessionID ? "session=" + e.sessionID : null,
      ...Object.entries(e).filter(([k, v]) => !known.has(k) && v != null).map(([k, v]) => k + "=" + (typeof v === "object" ? JSON.stringify(v) : v)),
    ].filter(Boolean).join(" · ")
    const tr = document.createElement("tr")
    if (err || (num(e.statusCode) && e.statusCode >= 400)) tr.className = "err"
    for (const [text, cls, title] of [[time, "t", wall], [kind, "k " + kind], [what], [detail]]) {
      const td = document.createElement("td"); td.textContent = text; if (cls) td.className = cls; if (title) td.title = title; tr.append(td)
    }
    return { tr, kind, haystack: (time + " " + wall + " " + kind + " " + what + " " + detail).toLowerCase() }
  })
  const counts = {}
  for (const r of rows) counts[r.kind] = (counts[r.kind] ?? 0) + 1
  const hidden = new Set()
  for (const kind of Object.keys(counts)) {
    const chip = document.createElement("button"); chip.type = "button"; chip.className = "chip"; chip.setAttribute("aria-pressed", "true")
    chip.textContent = (kind || "(none)") + " " + counts[kind]
    chip.onclick = () => { hidden.has(kind) ? hidden.delete(kind) : hidden.add(kind); chip.setAttribute("aria-pressed", String(!hidden.has(kind))); apply() }
    document.getElementById("kinds").append(chip)
  }
  document.getElementById("rows").append(...rows.map((r) => r.tr))
  const search = document.getElementById("search")
  function apply() {
    const q = search.value.trim().toLowerCase()
    let shown = 0
    for (const r of rows) { const ok = !hidden.has(r.kind) && (!q || r.haystack.includes(q)); r.tr.hidden = !ok; if (ok) shown++ }
    document.getElementById("count").textContent = shown + " of " + rows.length + " events"
  }
  search.oninput = apply
  apply()
}
</script></body></html>`
}
