// Voice lab server.
//
//   OPENAI_API_KEY=… bun --hot server.ts       (or: nexus run voice-lab -- bun run dev)
//
// Serves the web app and proxies everything that needs a secret, so the
// browser never holds the OpenAI key or the OpenCode password:
//   /oc/*               → the OpenCode server (+ Basic auth / custom headers)
//   /openai/responses   → api.openai.com/v1/responses (the delegator)
//   /openai/live        ⇄ wss://api.openai.com/v1/live/sessions (GPT-Live)
//   /openai/realtime    ⇄ wss://api.openai.com/v1/realtime?model=… (Realtime)
// and reads the voice spec straight from the Swift sources (/lab/spec).
import { existsSync, readFileSync, writeFileSync, chmodSync } from "node:fs"
import { join } from "node:path"
import index from "./src/web/index.html"
import { authHeaders, publicConfig, redeemPairing, saveConfig, serverConfig, useLocalService } from "./src/server/config.ts"
import { listSources, parseSource, readPolicy, readSpec, setBranchSource } from "./src/server/spec.ts"

const port = Number(process.env.PORT ?? 4311)
const hostname = process.env.HOST ?? "127.0.0.1"
const json = (value: unknown, status = 200) => Response.json(value, { status })
const apiKey = () => process.env.OPENAI_API_KEY ?? ""
const LOGS_BASE = process.env.VOICE_LOGS_URL ?? "https://opencode-voice-logs.anomalyco.workers.dev"
const OWNER_FILE = join(import.meta.dir, ".voice-lab.owner")

type Relay = { target: string; upstream?: WebSocket; queue: (string | Buffer)[]; closed: boolean }

/** Requests from another site's page never reach the proxies. */
function sameOrigin(request: Request) {
  const origin = request.headers.get("origin")
  if (!origin) return true
  return new URL(origin).host === request.headers.get("host")
}

async function proxyOpenCode(request: Request, url: URL) {
  const config = serverConfig()
  const path = url.pathname.slice("/oc".length)
  if (!path.startsWith("/api/") && path !== "/api") return json({ error: "Only /api routes are proxied" }, 404)
  const target = new URL(config.url + path + url.search)
  const headers = new Headers(authHeaders())
  const contentType = request.headers.get("content-type")
  if (contentType) headers.set("content-type", contentType)
  const accept = request.headers.get("accept")
  if (accept) headers.set("accept", accept)
  try {
    const upstream = await fetch(target, {
      method: request.method,
      headers,
      body: ["GET", "HEAD"].includes(request.method) ? undefined : await request.arrayBuffer(),
      signal: request.signal,
    })
    const out = new Headers()
    for (const key of ["content-type", "cache-control"]) {
      const value = upstream.headers.get(key)
      if (value) out.set(key, value)
    }
    return new Response(upstream.body, { status: upstream.status, headers: out })
  } catch (error) {
    return json({ message: `Couldn’t reach OpenCode at ${config.url}: ${String(error)}` }, 502)
  }
}

function ownerKey() {
  if (existsSync(OWNER_FILE)) return readFileSync(OWNER_FILE, "utf8").trim()
  const key = [...crypto.getRandomValues(new Uint8Array(32))].map((b) => b.toString(16).padStart(2, "0")).join("")
  writeFileSync(OWNER_FILE, key)
  chmodSync(OWNER_FILE, 0o600)
  return key
}

const server = Bun.serve<Relay>({
  port,
  hostname,
  // The /wait long poll and the event stream outlive Bun's 10 s default.
  idleTimeout: 255,
  development: process.env.NODE_ENV !== "production" && { hmr: true, console: true },
  routes: {},
  async fetch(request, server) {
    const url = new URL(request.url)
    if (!sameOrigin(request)) return json({ error: "cross-origin" }, 403)

    if (url.pathname === "/openai/live" || url.pathname === "/openai/realtime") {
      const target =
        url.pathname === "/openai/live"
          ? "wss://api.openai.com/v1/live/sessions"
          : `wss://api.openai.com/v1/realtime?model=${encodeURIComponent(url.searchParams.get("model") ?? "gpt-realtime-2.1")}`
      if (!apiKey()) return json({ error: "OPENAI_API_KEY is not set on the lab server" }, 503)
      return server.upgrade(request, { data: { target, queue: [], closed: false } }) ? undefined : json({ error: "upgrade failed" }, 400)
    }
    if (url.pathname.startsWith("/oc/")) return proxyOpenCode(request, url)
    if (url.pathname === "/" || url.pathname === "/index.html") {
      return new Response(`<!doctype html><html lang="en"><head><meta charset="utf-8" /><meta name="viewport" content="width=device-width, initial-scale=1" /><title>Voice Lab</title><link rel="stylesheet" href="/styles.css" /></head><body><div id="root"></div><script type="module" src="/app.js"></script></body></html>`, { headers: { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" } })
    }
    if (url.pathname === "/styles.css") {
      return new Response(readFileSync(join(import.meta.dir, "src/web/styles.css"), "utf8"), { headers: { "content-type": "text/css; charset=utf-8", "cache-control": "no-store" } })
    }
    if (url.pathname === "/app.js") {
      const built = await Bun.build({ entrypoints: [join(import.meta.dir, "src/web/main.tsx")] })
      if (!built.success) return new Response(built.logs.map(String).join("\n"), { status: 500 })
      return new Response(await built.outputs[0]!.text(), { headers: { "content-type": "application/javascript; charset=utf-8", "cache-control": "no-store" } })
    }

    try {
      switch (url.pathname) {
        case "/lab/status": {
          const config = publicConfig()
          let opencode: unknown
          try {
            const response = await fetch(`${serverConfig().url}/api/info`, { headers: authHeaders(), signal: AbortSignal.timeout(4000) })
            opencode = response.ok ? { ok: true, ...(await response.json()) } : { ok: false, status: response.status }
          } catch (error) {
            opencode = { ok: false, error: String(error) }
          }
          return json({ openai: !!apiKey(), server: config, opencode })
        }
        case "/lab/policies":
          if (request.method === "PUT") setBranchSource(String(((await request.json()) as any).branchSource ?? ""))
          return json({ main: readPolicy("main"), prefix: readPolicy("prefix"), branch: readPolicy("branch") })
        case "/lab/sources":
          return json(listSources())
        case "/lab/spec":
          return json(readSpec(parseSource(url.searchParams.get("source"))))
        case "/lab/server":
          if (request.method === "PUT") {
            saveConfig((await request.json()) as any)
            return json(publicConfig())
          }
          return json(publicConfig())
        case "/lab/server/local":
          useLocalService()
          return json(publicConfig())
        case "/lab/server/pair":
          return json(await redeemPairing(String(((await request.json()) as any).text ?? "")))
        case "/lab/upload-log": {
          const log = (await request.json()) as { id: string }
          const owner = ownerKey()
          const response = await fetch(`${LOGS_BASE}/v1/logs/${owner}/${log.id.toUpperCase()}`, {
            method: "PUT",
            headers: { "content-type": "application/json" },
            body: JSON.stringify(log),
          })
          return json(await response.json(), response.status)
        }
        case "/openai/responses": {
          if (!apiKey()) return json({ error: { message: "OPENAI_API_KEY is not set on the lab server" } }, 503)
          const response = await fetch("https://api.openai.com/v1/responses", {
            method: "POST",
            headers: { authorization: `Bearer ${apiKey()}`, "content-type": "application/json" },
            body: await request.text(),
            signal: AbortSignal.timeout(120_000),
          })
          return new Response(response.body, { status: response.status, headers: { "content-type": "application/json" } })
        }
      }
    } catch (error) {
      return json({ error: { message: error instanceof Error ? error.message : String(error) } }, 500)
    }
    return new Response("Not found", { status: 404 })
  },
  websocket: {
    // Audio frames are small but continuous; don't let a slow browser stall.
    maxPayloadLength: 16 * 1024 * 1024,
    open(ws) {
      const relay = ws.data
      const upstream = new WebSocket(relay.target, { headers: { Authorization: `Bearer ${apiKey()}` } } as any)
      relay.upstream = upstream
      upstream.binaryType = "arraybuffer"
      upstream.onopen = () => {
        for (const message of relay.queue) upstream.send(message as any)
        relay.queue = []
      }
      upstream.onmessage = (event) => {
        if (!relay.closed) ws.send(typeof event.data === "string" ? event.data : new Uint8Array(event.data as ArrayBuffer))
      }
      upstream.onclose = (event) => {
        if (relay.closed) return
        relay.closed = true
        ws.close(event.code === 1005 || event.code === 1006 ? 1011 : event.code, event.reason?.slice(0, 120) || "upstream closed")
      }
      upstream.onerror = () => {
        if (!relay.closed) ws.send(JSON.stringify({ type: "lab.relay_error", message: "The upstream voice connection failed" }))
      }
    },
    message(ws, message) {
      const relay = ws.data
      if (relay.upstream?.readyState === WebSocket.OPEN) relay.upstream.send(message as any)
      else relay.queue.push(message)
    },
    close(ws) {
      const relay = ws.data
      relay.closed = true
      if (relay.upstream && relay.upstream.readyState <= WebSocket.OPEN) relay.upstream.close()
    },
  },
})

console.log(`Voice lab on http://${hostname}:${server.port}`)
console.log(`  OpenCode ${publicConfig().url} (${publicConfig().source}); OpenAI key ${apiKey() ? "set" : "MISSING: calls and the delegator won't work"}`)
