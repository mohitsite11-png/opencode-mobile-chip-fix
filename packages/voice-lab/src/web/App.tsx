import { useEffect, useMemo, useRef, useState } from "react"
import { buildInstructions } from "../core/instructions.ts"
import { folder, type Session, type TranscriptItem } from "../core/opencode.ts"
import { parseHandoff } from "../core/text.ts"
import type { CallState, Caption, Settings } from "./call.ts"
import { defaultSettings, type Lab } from "./lab.ts"
import { useStore } from "./store.ts"

export function App({ lab }: { lab: Lab }) {
  const state = useStore(lab.store)
  const call = useStore(lab.call.store)
  return (
    <div className="app">
      <Drawer lab={lab} />
      <main className="session">
        <SessionHeader lab={lab} />
        <Transcript items={state.transcript} loading={state.loadingTranscript} viewing={!!state.viewing.session} inbox={state.inbox} />
        <CallBar lab={lab} call={call} />
        <Composer lab={lab} />
      </main>
      <aside className="panel">
        <Panel lab={lab} call={call} />
      </aside>
    </div>
  )
}

// MARK: Drawer

function Drawer({ lab }: { lab: Lab }) {
  const s = useStore(lab.store)
  const [query, setQuery] = useState("")
  const q = query.trim().toLowerCase()
  const filtered = s.sessions.filter((x) => !q || `${x.title} ${folder(x.directory)}`.toLowerCase().includes(q))
  const pinned = s.pins.map((id) => filtered.find((x) => x.id === id)).filter((x): x is Session => !!x)
  const recents = filtered.filter((x) => !s.pins.includes(x.id))
  const row = (session: Session) => (
    <button
      key={session.id}
      className={`row ${s.viewing.session?.id === session.id ? "selected" : ""}`}
      onClick={() => lab.open(session)}
      onContextMenu={(e) => {
        e.preventDefault()
        lab.setPinned(session.id, !s.pins.includes(session.id))
      }}
      title={`${session.title}\n${session.directory}\nRight-click to ${s.pins.includes(session.id) ? "unpin" : "pin"}`}
    >
      <span className="row-title">{session.title || "Untitled"}</span>
      <span className="row-project">{folder(session.directory)}</span>
      {s.active.has(session.id) && <span className="dot running" aria-label="Running" />}
    </button>
  )
  return (
    <nav className="drawer">
      <div className="drawer-head">
        <ServerName lab={lab} />
        <input className="search" placeholder="Search" value={query} onChange={(e) => setQuery(e.target.value)} />
      </div>
      <div className="drawer-list">
        {pinned.length > 0 && <div className="section">Pinned</div>}
        {pinned.map(row)}
        <div className="section">Recents</div>
        {recents.map(row)}
      </div>
      <button className="new-session" onClick={() => lab.openDraft()}>
        New Session
      </button>
    </nav>
  )
}

function ServerName({ lab }: { lab: Lab }) {
  const s = useStore(lab.store)
  const status = s.status
  const ok = status?.opencode.ok
  return (
    <div className="server" title={status?.server.url}>
      <span className={`dot ${ok ? (s.live ? "ok" : "warn") : "bad"}`} />
      {status ? `${new URL(status.server.url).host}${status.opencode.version ? ` · ${status.opencode.version}` : ""}` : "Connecting…"}
      {status && !status.openai && <span className="badge bad">No OpenAI key</span>}
    </div>
  )
}

// MARK: Session

function SessionHeader({ lab }: { lab: Lab }) {
  const s = useStore(lab.store)
  const session = s.viewing.session
  const running = session && s.active.has(session.id)
  if (!session) {
    return (
      <header className="session-head">
        <div className="title">New Session</div>
        <select value={s.viewing.draftDirectory} onChange={(e) => lab.setDraftDirectory(e.target.value)}>
          {s.projects.filter((p, i, all) => all.findIndex((x) => x.directory === p.directory) === i).map((p) => (
            <option key={p.directory} value={p.directory}>
              {p.name}
            </option>
          ))}
        </select>
      </header>
    )
  }
  return (
    <header className="session-head">
      <div className="title">{session.title || "Untitled"}</div>
      <div className="project">
        {folder(session.directory)}
        {running ? " · Working" : ""}
      </div>
      {running && (
        <button className="quiet" onClick={() => void lab.interrupt()}>
          Stop
        </button>
      )}
    </header>
  )
}

type Row = { kind: "item"; item: TranscriptItem } | { kind: "tools"; id: string; items: Extract<TranscriptItem, { kind: "tool" }>[] }

function Transcript({ items, loading, viewing, inbox }: { items: TranscriptItem[]; loading: boolean; viewing: boolean; inbox: Lab["state"]["inbox"] }) {
  const ref = useRef<HTMLDivElement>(null)
  const rows = useMemo(() => {
    const out: Row[] = []
    for (const item of items) {
      const last = out.at(-1)
      if (item.kind === "tool") {
        if (last?.kind === "tools") last.items.push(item)
        else out.push({ kind: "tools", id: item.id, items: [item] })
      } else out.push({ kind: "item", item })
    }
    return out
  }, [items])
  useEffect(() => {
    const el = ref.current
    if (el && el.scrollHeight - el.scrollTop - el.clientHeight < 200) el.scrollTop = el.scrollHeight
  }, [rows])
  useEffect(() => {
    if (ref.current) ref.current.scrollTop = ref.current.scrollHeight
  }, [viewing, loading])
  return (
    <div className="transcript" ref={ref}>
      {!viewing && <div className="empty">A new session starts with the first message, typed or spoken.</div>}
      {loading && <div className="empty">Loading…</div>}
      {rows.map((row) => (row.kind === "tools" ? <ToolGroup key={row.id} items={row.items} /> : <Item key={row.item.id} item={row.item} />))}
      {inbox.filter((i) => !i.isCompaction && !i.notice).map((i) => (
        <div key={i.id} className="bubble user pending">
          <div className="label">{i.delivery === "queue" ? "Queued" : "Steering"}</div>
          <UserText raw={i.text} />
        </div>
      ))}
    </div>
  )
}

function UserText({ raw }: { raw: string }) {
  const voice = parseHandoff(raw)
  if (!voice) return <div className="text">{raw}</div>
  return (
    <div className="text">
      <span className="voice-badge" title="Voice message">
        〰
      </span>
      {voice.framing ?? voice.instruction}
      {voice.callLogAttached && <div className="caption">📎 Call log attached</div>}
      <details>
        <summary>Full prompt</summary>
        <pre>{raw}</pre>
      </details>
    </div>
  )
}

function Item({ item }: { item: TranscriptItem }) {
  if (item.kind === "user")
    return (
      <div className="bubble user">
        <UserText raw={item.raw} />
      </div>
    )
  if (item.kind === "error") return <div className="run-error">{item.text}</div>
  if (item.kind === "text") return <Markdownish text={item.text} />
  return null
}

function Markdownish({ text }: { text: string }) {
  const parts = text.split(/(```[\s\S]*?```)/g)
  return (
    <div className="reply">
      {parts.map((part, i) =>
        part.startsWith("```") ? (
          <pre key={i}>{part.replace(/^```\w*\n?/, "").replace(/```$/, "")}</pre>
        ) : (
          <p key={i}>{part.trim()}</p>
        ),
      )}
    </div>
  )
}

function ToolGroup({ items }: { items: Extract<TranscriptItem, { kind: "tool" }>[] }) {
  const failed = items.filter((t) => t.call.status === "error" || t.call.error).length
  return (
    <details className="tools">
      <summary>
        Used {items.length} {items.length === 1 ? "tool" : "tools"}
        {failed ? ` · ${failed} failed` : ""}
      </summary>
      {items.map((t) => (
        <div key={t.id} className={`tool ${t.call.error ? "failed" : ""}`}>
          <span className="tool-name">{t.call.name}</span> <span className="tool-detail">{toolDetail(t.call.input)}</span>
        </div>
      ))}
    </details>
  )
}

function toolDetail(input: any): string {
  if (!input || typeof input !== "object") return ""
  return String(input.command ?? input.description ?? input.path ?? input.filePath ?? input.pattern ?? input.query ?? JSON.stringify(input)).split("\n")[0]!.slice(0, 160)
}

function Composer({ lab }: { lab: Lab }) {
  const s = useStore(lab.store)
  const [text, setText] = useState("")
  const [error, setError] = useState<string>()
  const running = s.viewing.session && s.active.has(s.viewing.session.id)
  const send = async (delivery: "steer" | "queue") => {
    const value = text.trim()
    if (!value) return
    setText("")
    setError(undefined)
    try {
      await lab.send(value, delivery)
    } catch (e) {
      setText(value)
      setError(e instanceof Error ? e.message : String(e))
    }
  }
  return (
    <div className="composer">
      {error && <div className="error-line">Couldn’t send message: {error}</div>}
      <textarea
        placeholder="Message"
        value={text}
        rows={2}
        onChange={(e) => setText(e.target.value)}
        onKeyDown={(e) => {
          if (e.key === "Enter" && !e.shiftKey) {
            e.preventDefault()
            void send("steer")
          }
        }}
      />
      <div className="composer-actions">
        {running && (
          <button className="quiet" onClick={() => void send("queue")} disabled={!text.trim()}>
            Queue
          </button>
        )}
        <button className="primary" onClick={() => void send("steer")} disabled={!text.trim()}>
          {running ? "Steer" : "Send"}
        </button>
      </div>
    </div>
  )
}

// MARK: Call

function CallBar({ lab, call }: { lab: Lab; call: CallState }) {
  const s = useStore(lab.store)
  const active = call.phase === "connecting" || call.phase === "live"
  const elapsed = useElapsed(active ? call.startedAt : undefined)
  return (
    <div className={`callbar ${active ? "active" : ""}`}>
      <Captions captions={call.captions} />
      <div className="callbar-row">
        {active ? (
          <>
            <button className={call.muted ? "danger-quiet" : "quiet"} onClick={() => lab.call.setMuted(!call.muted)}>
              {call.muted ? "Unmute" : "Mute"}
            </button>
            <Meter label="You" level={call.muted ? 0 : call.stats.micLevel} />
            <Meter label="Agent" level={call.stats.outLevel} />
            <span className="call-status">{call.phase === "connecting" ? "Connecting…" : elapsed}</span>
            <button className="danger" onClick={() => lab.call.end()}>
              End
            </button>
          </>
        ) : (
          <>
            <span className="call-status">
              {call.phase === "ended" ? (call.error ? `Call ended · ${call.error}` : "Call ended") : `${s.settings.engine === "gpt-live" ? "GPT-Live" : "Realtime"} · ${s.settings.voice} · ${s.settings.policy}${s.settings.silentContext ? " + silent context" : ""}`}
            </span>
            <button className="primary" disabled={!s.spec || !s.status?.openai} onClick={() => void lab.call.start()}>
              Start Call
            </button>
          </>
        )}
        <button className="quiet" title="Silence the agent's voice only" onClick={() => lab.call.setSpeakerMuted(!call.speakerMuted)}>
          {call.speakerMuted ? "Speaker Off" : "Speaker On"}
        </button>
      </div>
      <Simulate lab={lab} call={call} />
    </div>
  )
}

function Simulate({ lab, call }: { lab: Lab; call: CallState }) {
  const [text, setText] = useState("")
  const realtime = call.phase === "live" && call.engine === "realtime"
  return (
    <form
      className="simulate"
      onSubmit={(e) => {
        e.preventDefault()
        if (!text.trim()) return
        void lab.call.simulate(text.trim())
        setText("")
      }}
    >
      <input
        value={text}
        onChange={(e) => setText(e.target.value)}
        placeholder={realtime ? "Type to the voice agent" : "Type a spoken request (goes straight to delegation)"}
      />
      <button className="quiet" type="submit" disabled={!text.trim()}>
        {realtime ? "Say" : "Delegate"}
      </button>
    </form>
  )
}

function useElapsed(since?: number) {
  const [, tick] = useState(0)
  useEffect(() => {
    if (since === undefined) return
    const id = setInterval(() => tick((x) => x + 1), 500)
    return () => clearInterval(id)
  }, [since])
  if (since === undefined) return ""
  const s = Math.floor((performance.now() - since) / 1000)
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`
}

function Meter({ label, level }: { label: string; level: number }) {
  return (
    <span className="meter" title={label}>
      <span className="meter-label">{label}</span>
      <span className="meter-track">
        <span className="meter-fill" style={{ width: `${Math.round(level * 100)}%` }} />
      </span>
    </span>
  )
}

function Captions({ captions }: { captions: Caption[] }) {
  const ref = useRef<HTMLDivElement>(null)
  useEffect(() => {
    if (ref.current) ref.current.scrollTop = ref.current.scrollHeight
  }, [captions])
  if (!captions.length) return null
  return (
    <div className="captions" ref={ref}>
      {captions.slice(-40).map((c) => (
        <div key={c.id} className={`caption-line ${c.role} ${c.live ? "live" : ""}`}>
          {c.text}
        </div>
      ))}
    </div>
  )
}

// MARK: Panel

const TABS = ["Timeline", "Delegator", "Appends", "Log", "Wire", "Prompts", "Settings"] as const

function Panel({ lab, call }: { lab: Lab; call: CallState }) {
  const [tab, setTab] = useState<(typeof TABS)[number]>(() => (localStorage.getItem("voice-lab.tab") as any) ?? "Timeline")
  useEffect(() => localStorage.setItem("voice-lab.tab", tab), [tab])
  const s = useStore(lab.store)
  return (
    <>
      <div className="tabs">
        {TABS.map((t) => (
          <button key={t} className={t === tab ? "tab selected" : "tab"} onClick={() => setTab(t)}>
            {t}
            {t === "Prompts" && s.spec?.problems.length ? <span className="badge bad">{s.spec.problems.length}</span> : null}
          </button>
        ))}
        <div className="spacer" />
        <ExportButtons lab={lab} />
      </div>
      <div className="tab-body">
        {tab === "Timeline" && <Timeline call={call} />}
        {tab === "Delegator" && <DelegatorTab call={call} />}
        {tab === "Appends" && <AppendsTab call={call} />}
        {tab === "Log" && <LogTab call={call} />}
        {tab === "Wire" && <WireTab call={call} />}
        {tab === "Prompts" && <PromptsTab lab={lab} call={call} />}
        {tab === "Settings" && <SettingsTab lab={lab} />}
      </div>
    </>
  )
}

function ExportButtons({ lab }: { lab: Lab }) {
  const [uploaded, setUploaded] = useState<string>()
  return (
    <>
      <button
        className="quiet small"
        onClick={() => {
          const log = lab.call.callLog()
          const blob = new Blob([JSON.stringify(log, null, 2)], { type: "application/json" })
          const a = document.createElement("a")
          a.href = URL.createObjectURL(blob)
          a.download = `voice-call-${log.id.toLowerCase()}.json`
          a.click()
        }}
      >
        Export Log
      </button>
      <button
        className="quiet small"
        title={uploaded ?? "Upload to the team's voice-logs replay server"}
        onClick={async () => {
          if (!confirm("Upload this call log to the team's voice-logs server? Anyone with the link can read it for 30 days.")) return
          const response = await fetch("/lab/upload-log", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(lab.call.callLog()) })
          const result = await response.json()
          if (result.url) {
            setUploaded(result.url)
            window.open(result.url, "_blank")
          } else alert(`Upload failed: ${JSON.stringify(result)}`)
        }}
      >
        Upload
      </button>
    </>
  )
}

const TRACKS = [
  ["user", "You"],
  ["voice", "Voice agent"],
  ["delegator", "Delegator"],
  ["tool", "Tools"],
] as const

function Timeline({ call }: { call: CallState }) {
  const [zoom, setZoom] = useState(40)
  const [selected, setSelected] = useState<string>()
  const ref = useRef<HTMLDivElement>(null)
  const [, tick] = useState(0)
  const active = call.phase === "live" || call.phase === "connecting"
  useEffect(() => {
    if (!active) return
    const id = setInterval(() => tick((x) => x + 1), 250)
    return () => clearInterval(id)
  }, [active])
  const now = active ? (performance.now() - call.startedAt) / 1000 : Math.max(0, ...call.spans.map((x) => x.end ?? x.start), ...call.notes.map((n) => n.t))
  const width = Math.max(600, (now + 2) * zoom)
  useEffect(() => {
    const el = ref.current
    if (el && active && el.scrollWidth - el.scrollLeft - el.clientWidth < 120) el.scrollLeft = el.scrollWidth
  })
  const markers = call.notes.filter((n) => n.kind === "marker")
  const detail = call.spans.find((x) => `${x.track}:${x.id}` === selected) ?? undefined
  return (
    <div className="timeline">
      <div className="timeline-tools">
        <label>
          Zoom <input type="range" min={8} max={200} value={zoom} onChange={(e) => setZoom(Number(e.target.value))} />
        </label>
        <span className="muted">{now.toFixed(1)} s</span>
      </div>
      <div className="timeline-body">
        <div className="track-labels">
          <div className="ruler-label" />
          {TRACKS.map(([t, label]) => (
            <div key={t} className="track-label">
              <i className={`swatch ${t}`} />
              {label}
            </div>
          ))}
        </div>
        <div className="track-scroll" ref={ref}>
          <div className="track-canvas" style={{ width }}>
            <div className="ruler">
              {Array.from({ length: Math.ceil(now) + 3 }, (_, i) => (i % Math.max(1, Math.round(60 / zoom)) === 0 ? (
                <span key={i} style={{ left: i * zoom }}>
                  {i}s
                </span>
              ) : null))}
            </div>
            {TRACKS.map(([t]) => (
              <div key={t} className="track">
                {call.spans
                  .filter((x) => x.track === t)
                  .map((x) => (
                    <div
                      key={x.id}
                      className={`span ${t} ${x.end === undefined ? "open" : ""} ${x.failed ? "failed" : ""} ${selected === `${t}:${x.id}` ? "selected" : ""}`}
                      style={{ left: x.start * zoom, width: Math.max(3, ((x.end ?? now) - x.start) * zoom) }}
                      title={`${x.label}\n${(x.start).toFixed(2)}–${(x.end ?? now).toFixed(2)} s`}
                      onClick={() => setSelected(`${t}:${x.id}`)}
                    >
                      {x.label}
                    </div>
                  ))}
              </div>
            ))}
            {markers.map((m) => (
              <div key={m.id} className="marker" style={{ left: m.t * zoom }} title={`${m.t.toFixed(2)} s · ${m.text}`} />
            ))}
            {active && <div className="playhead" style={{ left: now * zoom }} />}
          </div>
        </div>
      </div>
      {detail && (
        <div className="span-detail">
          <b>
            {detail.track} · {detail.start.toFixed(2)}–{detail.end?.toFixed(2) ?? "…"} s ({((detail.end ?? now) - detail.start).toFixed(2)} s)
          </b>
          <div>{detail.label}</div>
          {detail.detail && <pre>{pretty(detail.detail)}</pre>}
        </div>
      )}
    </div>
  )
}

function pretty(text: string) {
  try {
    return JSON.stringify(JSON.parse(text), null, 2)
  } catch {
    return text
  }
}

function DelegatorTab({ call }: { call: CallState }) {
  if (!call.requests.length) return <div className="empty">No delegator requests yet.</div>
  return (
    <div className="list">
      {[...call.requests].reverse().map((r) => (
        <details key={r.callID} className="card" open={r === call.requests.at(-1)}>
          <summary>
            <b>{r.request}</b> <span className="muted">· {r.t.toFixed(1)} s · {r.ms ? `${(r.ms / 1000).toFixed(1)} s` : "running…"}</span>
          </summary>
          <details>
            <summary className="muted">What the delegator received</summary>
            <pre>{r.received}</pre>
          </details>
          {r.rounds.map((round) => (
            <div key={round.round} className={`round ${round.failed ? "failed" : ""}`}>
              <div>
                Round {round.round}: <b>{round.label ?? "Thinking…"}</b> {round.ms !== undefined && <span className="muted">{Math.round(round.ms)} ms</span>}
                {round.usage && <span className="muted"> · {round.usage.input_tokens ?? "?"} in / {round.usage.output_tokens ?? "?"} out</span>}
              </div>
              {round.detail && <div className="muted">“{round.detail}”</div>}
              {r.tools
                .filter((t) => t.t >= round.t && (r.rounds[round.round + 1] ? t.t < r.rounds[round.round + 1]!.t : true))
                .map((t) => (
                  <details key={t.id} className="toolcall">
                    <summary>
                      {t.name} <span className="muted">{t.arguments}</span> {t.ms !== undefined ? <span className="muted">· {Math.round(t.ms)} ms</span> : "…"}
                    </summary>
                    <pre>{t.result ? pretty(t.result) : "…"}</pre>
                  </details>
                ))}
            </div>
          ))}
          {r.reply && (
            <div className="spoken">
              Spoken: <b>{r.reply}</b>
            </div>
          )}
          {r.error && <div className="error-line">{r.error}</div>}
        </details>
      ))}
      {call.watches.length > 0 && (
        <div className="card">
          <b>Watched replies</b>
          {call.watches.map((w) => (
            <div key={w.promptID} className="muted">
              {w.state} · “{w.title}”{w.topic ? ` · ${w.topic}` : ""} {w.detail ? `· ${w.detail}` : ""}
            </div>
          ))}
        </div>
      )}
    </div>
  )
}

function AppendsTab({ call }: { call: CallState }) {
  if (!call.appends.length) return <div className="empty">Nothing appended to GPT-Live yet. Every append (instructions, thinking, commentary) waits here for a quiet moment.</div>
  return (
    <table className="appends">
      <thead>
        <tr>
          <th>Queued</th>
          <th>Kind</th>
          <th>Status</th>
          <th>Held</th>
          <th>Content</th>
        </tr>
      </thead>
      <tbody>
        {[...call.appends].reverse().map((a) => (
          <tr key={a.id} className={a.status}>
            <td>{((a.queuedAt - call.startedAt) / 1000).toFixed(1)} s</td>
            <td>
              {a.kind}
              {a.role ? <div className="muted">{a.role}</div> : null}
              {a.delegationID ? <div className="muted">{a.delegationID.slice(0, 12)}</div> : null}
            </td>
            <td>
              {a.status}
              {a.reason && <div className="muted">{a.reason}</div>}
            </td>
            <td>{a.sentAt ? `${((a.sentAt - a.queuedAt) / 1000).toFixed(1)} s` : "…"}</td>
            <td>
              <div className="clip">{a.content}</div>
              {a.note && <div className="muted">{a.note}</div>}
            </td>
          </tr>
        ))}
      </tbody>
    </table>
  )
}

function LogTab({ call }: { call: CallState }) {
  const [filter, setFilter] = useState("")
  const notes = call.notes.filter((n) => !filter || `${n.kind} ${n.text}`.toLowerCase().includes(filter.toLowerCase()))
  return (
    <div className="list">
      <input className="search" placeholder="Filter" value={filter} onChange={(e) => setFilter(e.target.value)} />
      {[...notes].reverse().map((n) => (
        <div key={n.id} className={`note ${n.kind}`}>
          <span className="muted">{n.t.toFixed(2)}</span> <span className="kind">{n.kind === "received" ? "→ Delegator" : n.kind === "injected" ? "→ Voice" : n.kind}</span>{" "}
          {n.text.length > 200 ? (
            <details>
              <summary>{n.text.slice(0, 160)}…</summary>
              <pre>{n.text}</pre>
            </details>
          ) : (
            n.text
          )}
        </div>
      ))}
    </div>
  )
}

function WireTab({ call }: { call: CallState }) {
  const [filter, setFilter] = useState("")
  const [hideAudio, setHideAudio] = useState(true)
  const entries = call.wire.filter((w) => (!hideAudio || !/audio\.delta|audio_transcript\.delta|transcript\.delta/.test(w.type)) && (!filter || w.type.includes(filter)))
  return (
    <div className="list">
      <div className="row-tools">
        <input className="search" placeholder="Filter by type" value={filter} onChange={(e) => setFilter(e.target.value)} />
        <label>
          <input type="checkbox" checked={hideAudio} onChange={(e) => setHideAudio(e.target.checked)} /> Hide deltas
        </label>
        <span className="muted">{call.wire.length} events</span>
      </div>
      {[...entries].reverse().slice(0, 400).map((w) => (
        <details key={w.id} className={`wire ${w.direction}`}>
          <summary>
            <span className="muted">{w.t.toFixed(2)}</span> {w.direction === "out" ? "→" : "←"} {w.type}
          </summary>
          <pre>{JSON.stringify(w.event, null, 2)}</pre>
        </details>
      ))}
    </div>
  )
}

function PromptsTab({ lab, call }: { lab: Lab; call: CallState }) {
  const s = useStore(lab.store)
  const spec = s.spec
  const settings = s.settings
  const preview = useMemo(() => {
    if (!spec) return ""
    try {
      const v = s.viewing
      return buildInstructions(
        spec,
        {
          sessionTitle: v.session?.title || "New Session",
          directoryName: folder(v.session?.directory ?? v.draftDirectory),
          recentMessages: ["(the session's last 12 messages are added at call start)"],
          previousTail: [],
          isNewSession: !v.session,
          managesSessions: settings.engine === "gpt-live" && settings.useDelegator,
        },
        settings.engine,
      )
    } catch (error) {
      return `Couldn’t render the instructions: ${String(error)}`
    }
  }, [spec, s.viewing, settings.engine, settings.useDelegator])
  if (!spec) return <div className="empty">{s.specError ?? "Reading the Swift sources…"}</div>
  return (
    <div className="list">
      <div className="card">
        <label>
          Swift source{" "}
          <select value={s.sourceID} onChange={(e) => void lab.loadSpec(e.target.value)}>
            <option value="policy">The speech policy's own ({s.settings.policy})</option>
            {s.sources.map((x) => (
              <option key={x.id} value={x.id}>
                {x.label}
              </option>
            ))}
          </select>
        </label>{" "}
        <button className="quiet small" onClick={() => void lab.loadSpec()}>
          Reload
        </button>
        <div className="muted">
          {spec.source.root} @ {spec.source.commit} · read {new Date(spec.source.readAt).toLocaleTimeString()}
        </div>
        {spec.problems.length > 0 && (
          <div className="error-line">
            Couldn’t read from Swift:
            <ul>
              {spec.problems.map((p) => (
                <li key={p}>{p}</li>
              ))}
            </ul>
          </div>
        )}
      </div>
      <details className="card" open>
        <summary>
          <b>Voice instructions</b> <span className="muted">{call.instructions ? "(this call)" : "(preview for the screen)"}</span>
        </summary>
        <pre className="prompt">{call.instructions || preview}</pre>
        <OverrideBox label="Override for the next call (empty uses Swift)" value={settings.voiceInstructions} seed={preview} onChange={(voiceInstructions) => lab.setSettings({ voiceInstructions })} />
        {call.phase === "live" && <InjectBox lab={lab} engine={call.engine} />}
      </details>
      <details className="card">
        <summary>
          <b>Delegator instructions</b> <span className="muted">{spec.delegator.model}</span>
        </summary>
        <pre className="prompt">{settings.delegatorInstructions || spec.delegator.instructions}</pre>
        <OverrideBox label="Override (empty uses Swift)" value={settings.delegatorInstructions} seed={spec.delegator.instructions} onChange={(delegatorInstructions) => lab.setSettings({ delegatorInstructions })} />
      </details>
      <details className="card">
        <summary>
          <b>Delegator tools</b> <span className="muted">{spec.delegator.tools.length}</span>
        </summary>
        {spec.delegator.tools.map((t) => (
          <details key={t.name} className="toolcall">
            <summary>
              {t.name} <span className="muted">{t.description}</span>
            </summary>
            <pre>{JSON.stringify(t.parameters, null, 2)}</pre>
          </details>
        ))}
      </details>
      <details className="card">
        <summary>
          <b>Handoff and timing</b>
        </summary>
        <pre>{JSON.stringify({ handoff: { ...spec.handoff, genericWords: `${spec.handoff.genericWords.length} words` }, timing: spec.timing, tail: spec.tail, work: spec.work }, null, 2)}</pre>
      </details>
    </div>
  )
}

function InjectBox({ lab, engine }: { lab: Lab; engine: CallState["engine"] }) {
  const [text, setText] = useState("")
  return (
    <div className="override">
      <div className="muted">{engine === "gpt-live" ? "Append to this call (session.instructions.append, held for a quiet moment)" : "Replace this call's instructions (session.update)"}</div>
      <textarea rows={3} value={text} onChange={(e) => setText(e.target.value)} />
      <button className="quiet small" disabled={!text.trim()} onClick={() => (lab.call.inject(text), setText(""))}>
        Send Now
      </button>
    </div>
  )
}

function OverrideBox({ label, value, seed, onChange }: { label: string; value: string; seed: string; onChange: (v: string) => void }) {
  const [draft, setDraft] = useState(value)
  useEffect(() => setDraft(value), [value])
  return (
    <div className="override">
      <div className="muted">{label}</div>
      <textarea rows={6} value={draft} onChange={(e) => setDraft(e.target.value)} placeholder="Empty: use the text read from Swift" />
      <div className="row-tools">
        <button className="quiet small" onClick={() => onChange(draft)}>
          Apply
        </button>
        <button className="quiet small" onClick={() => setDraft(seed)}>
          Start from Swift
        </button>
        <button className="quiet small" onClick={() => (setDraft(""), onChange(""))}>
          Clear
        </button>
      </div>
    </div>
  )
}

function SettingsTab({ lab }: { lab: Lab }) {
  const s = useStore(lab.store)
  const spec = s.spec
  const st = s.settings
  const set = (patch: Partial<Settings>) => lab.setSettings(patch)
  const voices = st.engine === "gpt-live" ? spec?.live.voices ?? [] : spec?.realtime.voices ?? []
  const [timing, setTiming] = useState(JSON.stringify(st.timing))
  return (
    <div className="list settings">
      <div className="card grid">
        <label>Voice engine</label>
        <select value={st.engine} onChange={(e) => set({ engine: e.target.value as Settings["engine"] })}>
          <option value="gpt-live">GPT-Live</option>
          <option value="realtime">Realtime</option>
        </select>
        <label>Voice</label>
        <select value={st.voice} onChange={(e) => set({ voice: e.target.value })}>
          {voices.map((v) => (
            <option key={v}>{v}</option>
          ))}
        </select>
        <label>GPT-Live model</label>
        <input value={st.liveModel} onChange={(e) => set({ liveModel: e.target.value })} />
        <label>Realtime model</label>
        <input value={st.realtimeModel} onChange={(e) => set({ realtimeModel: e.target.value })} />
        <label>Delegator</label>
        <label className="inline">
          <input type="checkbox" checked={st.useDelegator} onChange={(e) => set({ useDelegator: e.target.checked })} /> GPT-Live delegates to the delegator (the app's default)
        </label>
        <label>Delegator model</label>
        <input value={st.delegatorModel} onChange={(e) => set({ delegatorModel: e.target.value })} />
        <label>Reasoning effort</label>
        <select value={st.delegatorEffort} onChange={(e) => set({ delegatorEffort: e.target.value })}>
          {["none", "minimal", "low", "medium", "high"].map((x) => (
            <option key={x}>{x}</option>
          ))}
        </select>
        <label>Speech policy</label>
        <div>
          <select value={st.policy} onChange={(e) => set({ policy: e.target.value as Settings["policy"] })}>
            <option value="main">main: the shipped rules (anomaly/main)</option>
            <option value="prefix">pre-fix (6830db79): results wait for an idle conversation</option>
            <option value="branch">branch: a work-in-progress branch or worktree</option>
          </select>
          <PolicyLine lab={lab} />
        </div>
        <label>Silent context</label>
        <label className="inline">
          <input type="checkbox" checked={st.silentContext} onChange={(e) => set({ silentContext: e.target.checked })} /> Experimental: send each result as session.thinking.append the moment it lands, before it's spoken
        </label>
        <label>Writes</label>
        <select value={st.writes} onChange={(e) => set({ writes: e.target.value as Settings["writes"] })}>
          <option value="all">Any session (like the app)</option>
          <option value="lab">Only sessions the lab created</option>
          <option value="readonly">Read-only</option>
        </select>
        <label>Timing overrides</label>
        <div>
          <textarea rows={3} value={timing} onChange={(e) => setTiming(e.target.value)} placeholder='{"liveAppendQuiet": 900}' />
          <div className="muted">Milliseconds, merged over VoiceCallTiming.live from Swift; applies to the next call.</div>
          <button
            className="quiet small"
            onClick={() => {
              try {
                set({ timing: JSON.parse(timing || "{}") })
              } catch {
                alert("Not valid JSON")
              }
            }}
          >
            Apply
          </button>
        </div>
      </div>
      <button className="quiet small" onClick={() => lab.setSettings(defaultSettings(spec))}>
        Reset Lab Settings
      </button>
      <ServerSettings lab={lab} />
    </div>
  )
}

function PolicyLine({ lab }: { lab: Lab }) {
  const s = useStore(lab.store)
  const info = s.policies?.[s.settings.policy]
  const [branch, setBranch] = useState(s.policies?.branch.source ?? "")
  useEffect(() => setBranch(s.policies?.branch.source ?? ""), [s.policies?.branch.source])
  if (!info) return null
  const last = (stat?: string) => stat?.split("\n").pop()?.trim()
  return (
    <div className="muted">
      {info.error ? (
        <div className="error-line">Unreadable: {info.error}</div>
      ) : (
        <>
          {info.source} @ {info.head}
          {info.branch && info.branch !== info.source.replace(/^ref:/, "") ? ` (${info.branch})` : ""} · claimed ≤{(info.replyWatch.claimedResultLimit ?? 0) / 1000} s, grace{" "}
          {(info.replyWatch.unclaimedResultGrace ?? 0) / 1000} s{info.timing.liveResultMaxHold ? ` · speech cap ${info.timing.liveResultMaxHold / 1000} s` : ""}
        </>
      )}
      {info.changedSincePort && (
        <div className="error-line">
          {s.settings.policy === "branch" ? "The branch's" : "The shipped"} voice logic changed since the lab's port ({info.ported}): re-sync src/core/live.ts, replyWatch.ts and text.ts ({last(info.changedSincePort)})
        </div>
      )}
      {s.settings.policy === "branch" && (
        <div>
          <input value={branch} onChange={(e) => setBranch(e.target.value)} placeholder="worktree:/path or ref:branch" style={{ width: "100%" }} />
          <div>
            {info.commitsAhead ?? 0} commit(s) past anomaly/main
            {info.voiceChanges ? ` · voice logic vs main: ${last(info.voiceChanges)}${info.ported ? `; ported through ${info.ported}` : `; not ported: runs main's logic`}` : " · no voice logic changes yet: runs main's logic"}
            {info.uncommittedVoiceChanges ? ` · uncommitted: ${last(info.uncommittedVoiceChanges)}` : ""}
            {info.rebasedSincePort ? ` · rebased since the port, same voice logic` : ""}
          </div>
        </div>
      )}{" "}
      <button className="quiet small" onClick={() => void lab.loadPolicies(s.settings.policy === "branch" && branch !== info.source ? branch : undefined).then(() => lab.loadSpec())}>
        Check
      </button>
    </div>
  )
}

function ServerSettings({ lab }: { lab: Lab }) {
  const s = useStore(lab.store)
  const server = s.status?.server
  const [url, setURL] = useState(server?.url ?? "")
  const [username, setUsername] = useState(server?.username ?? "opencode")
  const [password, setPassword] = useState("")
  const [headers, setHeaders] = useState("")
  const [pairing, setPairing] = useState("")
  const [message, setMessage] = useState<string>()
  useEffect(() => {
    if (server) {
      setURL(server.url)
      setUsername(server.username)
    }
  }, [server?.url])
  return (
    <div className="card grid">
      <b>Server</b>
      <span className="muted">
        {server?.source} · {s.status?.opencode.ok ? `OpenCode ${s.status.opencode.version}` : `unreachable ${s.status?.opencode.status ?? s.status?.opencode.error ?? ""}`}
        {server?.headerNames.length ? ` · headers: ${server.headerNames.join(", ")}` : ""}
      </span>
      <label>Address</label>
      <input value={url} onChange={(e) => setURL(e.target.value)} />
      <label>Username</label>
      <input value={username} onChange={(e) => setUsername(e.target.value)} />
      <label>Password</label>
      <input type="password" value={password} placeholder={server?.hasPassword ? "Unchanged" : ""} onChange={(e) => setPassword(e.target.value)} />
      <label>Headers</label>
      <textarea rows={2} value={headers} placeholder='{"CF-Access-Client-Id": "…"} (empty keeps the saved ones)' onChange={(e) => setHeaders(e.target.value)} />
      <span />
      <div className="row-tools">
        <button
          className="quiet small"
          onClick={async () => {
            try {
              await lab.saveServer({ url, username, password: password || undefined, headers: headers.trim() ? JSON.parse(headers) : undefined })
              setMessage("Saved")
            } catch (e) {
              setMessage(String(e))
            }
          }}
        >
          Save Server
        </button>
        <button className="quiet small" onClick={() => void lab.useLocalService().then(() => setMessage("Using the local service"))}>
          Use Local Service
        </button>
      </div>
      <label>Pairing code</label>
      <div>
        <textarea rows={2} value={pairing} placeholder='Paste `opencode pair` JSON {"code","urls"} or its …/auth/connect/<code> link' onChange={(e) => setPairing(e.target.value)} />
        <button
          className="quiet small"
          onClick={async () => {
            try {
              await lab.pair(pairing)
              setPairing("")
              setMessage("Paired")
            } catch (e) {
              setMessage(e instanceof Error ? e.message : String(e))
            }
          }}
        >
          Pair
        </button>
      </div>
      {message && <span className="muted">{message}</span>}
    </div>
  )
}
