// The OpenCode server the lab talks to, with the iOS app's auth model: a base
// URL, a username (opencode) and password sent as Basic auth, and custom
// headers (a proxy such as Cloudflare Access). Credentials stay here; the
// browser only ever sees the URL, username, header names, and whether a
// password is set.
import { chmodSync, existsSync, readFileSync, writeFileSync } from "node:fs"
import { homedir } from "node:os"
import { join } from "node:path"

export type ServerConfig = { url: string; username: string; password: string; headers: Record<string, string>; source: string }

const LOCAL = join(import.meta.dir, "../../.voice-lab.local.json")

function fromEnv(): ServerConfig | undefined {
  if (!process.env.OPENCODE_URL) return undefined
  return {
    url: process.env.OPENCODE_URL.replace(/\/$/, ""),
    username: process.env.OPENCODE_USERNAME ?? "opencode",
    password: process.env.OPENCODE_PASSWORD ?? "",
    headers: process.env.OPENCODE_HEADERS ? JSON.parse(process.env.OPENCODE_HEADERS) : {},
    source: "environment",
  }
}

function fromFile(): ServerConfig | undefined {
  if (!existsSync(LOCAL)) return undefined
  const saved = JSON.parse(readFileSync(LOCAL, "utf8"))
  return { url: saved.url, username: saved.username ?? "opencode", password: saved.password ?? "", headers: saved.headers ?? {}, source: "saved" }
}

/** The local background service (`opencode` V2 registers itself here). */
function fromService(): ServerConfig | undefined {
  const path = `${homedir()}/.local/state/opencode/service.json`
  if (!existsSync(path)) return undefined
  const service = JSON.parse(readFileSync(path, "utf8"))
  return {
    url: String(service.url).replace("0.0.0.0", "127.0.0.1").replace(/\/$/, ""),
    username: "opencode",
    password: service.password ?? "",
    headers: {},
    source: "local service",
  }
}

let current: ServerConfig = fromEnv() ?? fromFile() ?? fromService() ?? { url: "http://127.0.0.1:4096", username: "opencode", password: "", headers: {}, source: "default" }

export const serverConfig = () => current

export function authHeaders(config = current): Record<string, string> {
  const headers: Record<string, string> = { ...config.headers }
  // The password, when set, always supplies Authorization (OpenCodeServer.authorize).
  if (config.password) headers.authorization = `Basic ${btoa(`${config.username}:${config.password}`)}`
  return headers
}

export function publicConfig() {
  return { url: current.url, username: current.username, hasPassword: !!current.password, headerNames: Object.keys(current.headers), source: current.source }
}

export function saveConfig(next: { url: string; username?: string; password?: string; headers?: Record<string, string> }) {
  current = {
    url: next.url.replace(/\/$/, ""),
    username: next.username || "opencode",
    // An omitted password keeps the saved one (the form never shows it).
    password: next.password ?? current.password,
    headers: next.headers ?? current.headers,
    source: "saved",
  }
  writeFileSync(LOCAL, JSON.stringify({ url: current.url, username: current.username, password: current.password, headers: current.headers }, null, 2))
  chmodSync(LOCAL, 0o600)
}

export function useLocalService() {
  const service = fromService()
  if (!service) throw new Error("No local OpenCode service registration found")
  current = service
}

/** `opencode pair`: a `{"code","urls"}` payload or an `…/auth/connect/<code>` link; spends the code. */
export async function redeemPairing(text: string) {
  let code: string | undefined
  let origins: string[] = []
  const trimmed = text.trim()
  if (trimmed.startsWith("{")) {
    const payload = JSON.parse(trimmed)
    code = payload.code
    origins = (payload.urls ?? []).map((u: string) => new URL(u).origin)
  } else {
    const url = new URL(trimmed)
    const match = /^\/auth\/connect\/([A-Za-z0-9_-]+)$/.exec(url.pathname)
    code = match?.[1]
    origins = [url.origin]
  }
  if (!code || !origins.length) throw new Error("That isn't a pairing code or link")
  // The Mac can reach loopback; prefer it, then the rest in order.
  origins.sort((a, b) => Number(!/127\.0\.0\.1|localhost/.test(a)) - Number(!/127\.0\.0\.1|localhost/.test(b)))
  const failures: string[] = []
  for (const origin of origins) {
    try {
      const response = await fetch(`${origin}/auth/connect/${code}`, { signal: AbortSignal.timeout(15_000) })
      if (!response.ok) {
        failures.push(`${origin}: ${response.status}`)
        if (response.status === 401) break
        continue
      }
      const { token } = (await response.json()) as { token: string }
      saveConfig({ url: origin, username: "opencode", password: token, headers: {} })
      return publicConfig()
    } catch (error) {
      failures.push(`${origin}: ${String(error)}`)
    }
  }
  throw new Error(`Couldn’t redeem the pairing code (${failures.join("; ")})`)
}
