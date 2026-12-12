// Developer mode: the app uploads each finished voice call here, and the web
// replays it on the same four tracks as the in-app player.
//
//   PUT  /v1/logs/:owner/:id   upload one call (the app's VoiceCallLog JSON)
//   GET  /c/:owner             that device's calls, newest first
//   GET  /c/:owner/:id         replay one call
//   GET  /v1/logs/:owner/:id   the raw JSON
//   PUT  /v1/traces/:owner/:id upload one debugging trace (Developer Mode)
//   GET  /v1/traces/:owner/:id the raw trace JSON
//   GET  /c/:owner/t/:id       view one trace
//
// :owner is a random 64-hex-character key the app makes once; knowing it is
// what grants access, so the links are private but shareable. Calls and traces
// expire after 30 days.
import { listPage, replayPage, tracePage, type ListItem } from "./pages.ts"

interface Env {
  VOICE_LOGS: KVNamespace
}

const TTL = 30 * 24 * 60 * 60
const MAX_BYTES = 2_000_000
const MAX_TRACE_BYTES = 6_000_000
const owner = /^[0-9a-f]{64}$/
const callID = /^[0-9A-Fa-f-]{36}$/

type Meta = { title: string; startedAt: string; duration: number; engine: string }
type TraceMeta = { title: string; createdAt: string; trigger: string; screen: string }

const json = (status: number, value: unknown) =>
  new Response(JSON.stringify(value), { status, headers: { "content-type": "application/json" } })
const html = (body: string) =>
  new Response(body, {
    headers: {
      "content-type": "text/html; charset=utf-8",
      "x-robots-tag": "noindex",
      "referrer-policy": "no-referrer",
      "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; connect-src 'self'; base-uri 'none'; form-action 'none'",
    },
  })

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url)
    const parts = url.pathname.split("/").filter(Boolean)

    if (parts[0] === "v1" && parts[1] === "logs" && parts.length === 4) {
      const [, , who, id] = parts
      if (!owner.test(who) || !callID.test(id)) return json(404, { error: "not_found" })
      const key = `log:${who}:${id.toUpperCase()}`
      if (request.method === "PUT") {
        const length = Number(request.headers.get("content-length") ?? "0")
        if (length > MAX_BYTES) return json(413, { error: "too_large" })
        const text = await request.text()
        if (text.length > MAX_BYTES) return json(413, { error: "too_large" })
        let log: any
        try {
          log = JSON.parse(text)
        } catch {
          return json(400, { error: "invalid_json" })
        }
        if (typeof log !== "object" || !Array.isArray(log?.spans) || typeof log?.startedAt !== "string") {
          return json(400, { error: "invalid_log" })
        }
        const meta: Meta = {
          title: String(log.title ?? "Voice call").slice(0, 200),
          startedAt: log.startedAt,
          duration: duration(log),
          engine: String(log.engine ?? ""),
        }
        await env.VOICE_LOGS.put(key, text, { expirationTtl: TTL, metadata: meta })
        return json(201, { url: `${url.origin}/c/${who}/${id.toUpperCase()}` })
      }
      if (request.method === "GET") {
        const text = await env.VOICE_LOGS.get(key)
        return text ? new Response(text, { headers: { "content-type": "application/json" } }) : json(404, { error: "not_found" })
      }
      return json(405, { error: "method_not_allowed" })
    }

    if (parts[0] === "v1" && parts[1] === "traces" && parts.length === 4) {
      const [, , who, id] = parts
      if (!owner.test(who) || !callID.test(id)) return json(404, { error: "not_found" })
      const key = `trace:${who}:${id.toUpperCase()}`
      if (request.method === "PUT") {
        const length = Number(request.headers.get("content-length") ?? "0")
        if (length > MAX_TRACE_BYTES) return json(413, { error: "too_large" })
        const text = await request.text()
        if (text.length > MAX_TRACE_BYTES) return json(413, { error: "too_large" })
        let trace: any
        try {
          trace = JSON.parse(text)
        } catch {
          return json(400, { error: "invalid_json" })
        }
        if (!validTrace(trace, id)) return json(400, { error: "invalid_trace" })
        const meta: TraceMeta = {
          title: trace.title.slice(0, 200),
          createdAt: trace.createdAt,
          trigger: String(trace.trigger ?? "").slice(0, 40),
          screen: String(trace.context?.screen ?? "").slice(0, 120),
        }
        await env.VOICE_LOGS.put(key, text, { expirationTtl: TTL, metadata: meta })
        return json(201, { url: `${url.origin}/c/${who}/t/${id.toUpperCase()}` })
      }
      if (request.method === "GET") {
        const text = await env.VOICE_LOGS.get(key)
        return text ? new Response(text, { headers: { "content-type": "application/json" } }) : json(404, { error: "not_found" })
      }
      return json(405, { error: "method_not_allowed" })
    }

    if (request.method === "GET" && parts[0] === "c" && owner.test(parts[1] ?? "")) {
      const who = parts[1]
      if (parts.length === 2) {
        const items: ListItem[] = []
        for (const prefix of ["log", "trace"] as const) {
          let cursor: string | undefined
          do {
            const page = await env.VOICE_LOGS.list<Meta | TraceMeta>({ prefix: `${prefix}:${who}:`, cursor })
            for (const key of page.keys) {
              if (!key.metadata) continue
              const id = key.name.split(":")[2]
              if (prefix === "log") items.push({ type: "call", id, ...(key.metadata as Meta), at: (key.metadata as Meta).startedAt })
              else items.push({ type: "trace", id, ...(key.metadata as TraceMeta), at: (key.metadata as TraceMeta).createdAt })
            }
            cursor = page.list_complete ? undefined : page.cursor
          } while (cursor)
        }
        items.sort((a, b) => Date.parse(b.at) - Date.parse(a.at) || b.at.localeCompare(a.at))
        return html(listPage(who, items))
      }
      if (parts.length === 4 && parts[2] === "t" && callID.test(parts[3])) {
        const text = await env.VOICE_LOGS.get(`trace:${who}:${parts[3].toUpperCase()}`)
        return text ? html(tracePage(who, parts[3].toUpperCase(), text)) : new Response("Not found", { status: 404 })
      }
      if (parts.length === 3 && callID.test(parts[2])) {
        const text = await env.VOICE_LOGS.get(`log:${who}:${parts[2].toUpperCase()}`)
        return text ? html(replayPage(who, text)) : new Response("Not found", { status: 404 })
      }
    }

    if (request.method === "GET" && url.pathname === "/") return new Response("ok")
    return new Response("Not found", { status: 404 })
  },
}

function duration(log: any): number {
  const ends = [
    ...(log.spans ?? []).map((s: any) => Number(s.end ?? s.start) || 0),
    ...(log.notes ?? []).map((n: any) => Number(n.t) || 0),
  ]
  const ended = log.endedAt ? (Date.parse(log.endedAt) - Date.parse(log.startedAt)) / 1000 : 0
  return Math.max(0, ended || 0, ...ends)
}

function validTrace(trace: any, id: string): boolean {
  if (typeof trace !== "object" || trace === null || Array.isArray(trace)) return false
  if (trace.id !== undefined && (typeof trace.id !== "string" || trace.id.toUpperCase() !== id.toUpperCase())) return false
  if (typeof trace.createdAt !== "string" || Number.isNaN(Date.parse(trace.createdAt))) return false
  if (typeof trace.title !== "string" || (trace.trigger !== undefined && typeof trace.trigger !== "string")) return false
  if (trace.summary !== undefined && typeof trace.summary !== "string") return false
  for (const field of ["device", "context"]) {
    const value = trace[field]
    if (value === undefined) continue
    if (typeof value !== "object" || value === null || Array.isArray(value)) return false
    if (Object.values(value).some((v) => v !== null && typeof v !== "string")) return false
  }
  if (trace.highlights !== undefined && (!Array.isArray(trace.highlights) || trace.highlights.some((h: unknown) => typeof h !== "string"))) return false
  const files = trace.files
  if (typeof files !== "object" || files === null || Array.isArray(files)) return false
  if (Object.values(files).some((v) => typeof v !== "string")) return false
  return true
}
