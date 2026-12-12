/**
 * Stateless, anonymous notification relay.
 *
 * POST /v2/register         seals an APNs or FCM device token into an opaque /v2/notify callback URL.
 * POST /v2/notify/:sealed   forwards a device-encrypted box (or nothing) to APNs under a fixed alert, or to FCM as a
 *                           data-only message. A silent box wakes the app without showing anything.
 * POST /v1/register         legacy: seals a /v1/notify callback URL for older apps.
 * POST /v1/notify/:sealed   legacy: accepts old plaintext input but discards it and sends only the generic alert.
 *
 * Nothing is stored or logged; the device token exists only inside the encrypted URL, and the relay holds no key
 * for the box. Rate limits count per hashed device token in Cloudflare's short-lived rate limiter counters, never
 * per IP.
 */
import { send, type APNSConfig, type Payload } from "./apns"
import { decoder, encoder, fromBase64 } from "./encoding"
import { send as sendFCM, type FCMConfig } from "./fcm"
import { isEnvironment, isRef, isToken, seal, TTL_SECONDS, unseal, type Route } from "./seal"

export type Env = APNSConfig & FCMConfig & {
  SEAL_KEY?: string
  /** The key being rotated out: still opens URLs it sealed, never seals new ones. */
  SEAL_KEY_PREVIOUS?: string
  /** Absent in local dev without the bindings; limiting is skipped then. */
  REGISTER_LIMITER?: RateLimit
  NOTIFY_LIMITER?: RateLimit
}

const MAX_NOTIFY_BYTES = 8 * 1024
const MAX_REGISTER_BYTES = 1024
// The box is 12-byte IV || ciphertext || 16-byte tag; 2700 bytes is 3600 base64 characters, inside APNs' and FCM's
// 4096-byte payload limits with the rest of the payload.
const MIN_BOX_BYTES = 29
const MAX_BOX_BYTES = 2700
const CANONICAL_BASE64 = /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/
const STATUSES = new Set(["succeeded", "failed", "interrupted"])
const SESSION_ID = /^ses[A-Za-z0-9_]{1,200}$/

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json", "cache-control": "no-store" },
  })
const notFound = () => json(404, { error: "not_found" })
const invalid = () => json(400, { error: "invalid_request" })
const tooLarge = () => json(413, { error: "too_large" })
const rateLimited = () => json(429, { error: "rate_limited" })
const unavailable = () => json(500, { error: "unavailable" })

class TooLarge extends Error {}

/** False when the device is over its limit. The key is a hash, so the limiter never sees the token itself. */
async function allowed(limiter: RateLimit | undefined, name: string, token: string): Promise<boolean> {
  if (!limiter) return true
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode(`${name}:${token.toLowerCase()}`)))
  const key = Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("")
  return (await limiter.limit({ key })).success
}

/** Reads at most `limit` bytes of the body, throwing TooLarge beyond that, and parses it as JSON. */
async function readJSON(request: Request, limit: number): Promise<Record<string, unknown> | undefined> {
  const declared = Number(request.headers.get("content-length"))
  if (Number.isFinite(declared) && declared > limit) throw new TooLarge()
  if (!request.body) return undefined
  const reader = request.body.getReader()
  const chunks: Uint8Array[] = []
  let size = 0
  for (;;) {
    const { done, value } = await reader.read()
    if (done) break
    size += value.byteLength
    if (size > limit) {
      await reader.cancel()
      throw new TooLarge()
    }
    chunks.push(value)
  }
  const bytes = new Uint8Array(size)
  let offset = 0
  for (const chunk of chunks) {
    bytes.set(chunk, offset)
    offset += chunk.byteLength
  }
  try {
    const parsed: unknown = JSON.parse(decoder.decode(bytes))
    return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as Record<string, unknown>) : undefined
  } catch {
    return undefined
  }
}

async function register(request: Request, env: Env, origin: string, route: Route): Promise<Response> {
  const body = await readJSON(request, MAX_REGISTER_BYTES)
  if (!body || !isEnvironment(body.environment) || !isToken(body.token, body.environment) || !isRef(body.ref)) {
    return invalid()
  }
  if (!(await allowed(env.REGISTER_LIMITER, "register", body.token))) return rateLimited()
  const expires = Math.floor(Date.now() / 1000) + TTL_SECONDS
  // APNs tokens are hex; FCM tokens are case-sensitive.
  const token = body.environment === "fcm" ? body.token : body.token.toLowerCase()
  const registration = { token, environment: body.environment, ref: body.ref }
  const sealed = await seal(env.SEAL_KEY, route, registration, expires)
  return json(200, { callbackURL: `${origin}/${route}/notify/${sealed}`, expiresAt: new Date(expires * 1000).toISOString() })
}

/** A box is canonical padded standard base64 (one encoding per byte string) of IV || ciphertext || tag. */
function isBox(value: unknown): value is string {
  if (typeof value !== "string" || value.length > Math.ceil(MAX_BOX_BYTES / 3) * 4 || !CANONICAL_BASE64.test(value)) {
    return false
  }
  const bytes = fromBase64(value)
  if (!bytes || bytes.length < MIN_BOX_BYTES || bytes.length > MAX_BOX_BYTES) return false
  let binary = ""
  for (const byte of bytes) binary += String.fromCharCode(byte)
  return btoa(binary) === value
}

/**
 * v2 takes exactly `{}` (generic alert), `{ box }` or `{ box, silent }`; any other field, plaintext included, is
 * rejected. `silent` is outside the box because the relay can't open the box, and it needs a box: a silent push
 * with nothing in it would do nothing.
 */
function v2Payload(body: Record<string, unknown>, ref: string): Payload | undefined {
  const keys = Object.keys(body)
  if (keys.length === 0) return { kind: "generic" }
  if (!isBox(body.box)) return undefined
  if (keys.length === 1) return { kind: "encrypted", ref, box: body.box, silent: false }
  if (keys.length === 2 && typeof body.silent === "boolean") {
    return { kind: "encrypted", ref, box: body.box, silent: body.silent }
  }
  return undefined
}

/** v1 takes `{}` from upgraded plugins or the old plaintext shape, which is validated and then discarded. */
function v1Payload(body: Record<string, unknown>): Payload | undefined {
  if (Object.keys(body).length === 0) return { kind: "generic" }
  const { title, body: text, sessionID, status } = body
  if (typeof title !== "string" || !title.trim() || typeof text !== "string" || !text.trim()) return undefined
  if (typeof sessionID !== "string" || !SESSION_ID.test(sessionID)) return undefined
  if (typeof status !== "string" || !STATUSES.has(status)) return undefined
  return { kind: "generic" }
}

async function notify(request: Request, env: Env, route: Route, sealed: string): Promise<Response> {
  const declared = Number(request.headers.get("content-length"))
  if (Number.isFinite(declared) && declared > MAX_NOTIFY_BYTES) return tooLarge()
  const unsealed = await unseal(env.SEAL_KEY, env.SEAL_KEY_PREVIOUS, route, sealed, Math.floor(Date.now() / 1000))
  if (!unsealed.ok) return unsealed.reason === "expired" ? json(410, { status: "expired" }) : notFound()
  const { token, environment, ref } = unsealed.registration
  if (!(await allowed(env.NOTIFY_LIMITER, "notify", token))) return rateLimited()
  const body = await readJSON(request, MAX_NOTIFY_BYTES)
  if (!body) return invalid()
  // The ref always comes from the sealed capability, never from the request body.
  const value = route === "v2" ? v2Payload(body, ref) : v1Payload(body)
  if (!value) return invalid()
  let outcome
  if (environment === "fcm") {
    outcome = await sendFCM(env, token, value)
  } else {
    outcome = await send(env, environment, token, value)
  }
  if (outcome === "sent") return json(202, { status: "sent" })
  if (outcome === "gone") return json(410, { status: "gone" })
  return json(502, { status: "failed" })
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url)
    try {
      if (url.pathname === "/" && (request.method === "GET" || request.method === "HEAD")) {
        return new Response("ok", { headers: { "content-type": "text/plain", "cache-control": "no-store" } })
      }
      if (request.method !== "POST") return notFound()
      const registerMatch = /^\/(v1|v2)\/register$/.exec(url.pathname)
      if (registerMatch) return await register(request, env, publicOrigin(url), registerMatch[1] as Route)
      const match = /^\/(v1|v2)\/notify\/([A-Za-z0-9_-]+)$/.exec(url.pathname)
      if (match) return await notify(request, env, match[1] as Route, match[2]!)
      return notFound()
    } catch (error) {
      if (error instanceof TooLarge) return tooLarge()
      // Configuration problems only; never log request data.
      return unavailable()
    }
  },
} satisfies ExportedHandler<Env>

/** Callback URLs are always HTTPS except on a local dev host, even behind a proxy that reports http. */
function publicOrigin(url: URL): string {
  const local = url.hostname === "localhost" || url.hostname === "127.0.0.1" || url.hostname === "[::1]"
  return local ? url.origin : `https://${url.host}`
}
