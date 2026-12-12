import { base64url, encoder, fromBase64 } from "./encoding"
import type { APNsEnvironment } from "./seal"

export type APNSConfig = {
  APNS_TOPIC: string
  APNS_TEAM_ID: string
  APNS_KEY_ID?: string
  APNS_PRIVATE_KEY?: string
  /** Local testing only: replaces the APNs origin, e.g. http://127.0.0.1:8788. */
  APNS_ORIGIN?: string
}

export type Outcome = "sent" | "gone" | "failed"
/**
 * The only payloads the relay ever sends: a fixed alert, plus an opaque box on the encrypted path. A silent box
 * shows nothing by itself: it wakes the app, which opens the box and acts on it (such as removing a notification).
 */
export type Payload = { kind: "generic" } | { kind: "encrypted"; ref: string; box: string; silent: boolean }

/** APNs rejects alert payloads over 4096 bytes. */
export const MAX_PAYLOAD_BYTES = 4096

/**
 * Fixed title and body, no thread-id: APNs and Cloudflare see no session text or metadata. mutable-content lets
 * the app's notification service extension open the box on the device and show the real alert. The generic
 * payload carries no ref, session or routing information at all.
 *
 * A silent box is a background push instead: content-available wakes the app itself, and APNs rejects one that
 * carries an alert, sound or badge.
 */
export function payload(value: Payload): string {
  const aps = { alert: { title: "OpenCode", body: "New activity" }, sound: "default", "mutable-content": 1 }
  if (value.kind === "generic") return JSON.stringify({ aps })
  const opencode = { v: 2, ref: value.ref, box: value.box }
  if (value.silent) return JSON.stringify({ aps: { "content-available": 1 }, opencode })
  return JSON.stringify({ aps, opencode })
}

const JWT_LIFETIME_MS = 50 * 60_000

// Isolate memory only; refreshed well before APNs' one-hour limit.
let jwt: { identity: string; value: string; refreshAt: number } | undefined

async function providerToken(config: APNSConfig, now: number): Promise<string> {
  const { APNS_KEY_ID: keyID, APNS_PRIVATE_KEY: pem, APNS_TEAM_ID: teamID } = config
  if (!keyID || !pem || !teamID) throw new Error("APNs is not configured")
  const identity = `${teamID}:${keyID}:${pem}`
  if (jwt && jwt.identity === identity && jwt.refreshAt > now) return jwt.value
  const der = fromBase64(pem.replace(/\\n/g, "\n").replace(/-----(BEGIN|END) PRIVATE KEY-----|\s/g, ""))
  if (!der) throw new Error("APNS_PRIVATE_KEY is not a PEM key")
  const key = await crypto.subtle.importKey("pkcs8", der, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"])
  const part = (value: object) => base64url(encoder.encode(JSON.stringify(value)))
  const unsigned = `${part({ alg: "ES256", kid: keyID })}.${part({ iss: teamID, iat: Math.floor(now / 1000) })}`
  const signature = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, encoder.encode(unsigned))
  const value = `${unsigned}.${base64url(new Uint8Array(signature))}`
  jwt = { identity, value, refreshAt: now + JWT_LIFETIME_MS }
  return value
}

export function apnsURL(config: Pick<APNSConfig, "APNS_ORIGIN">, environment: APNsEnvironment, token: string): string {
  const origin =
    config.APNS_ORIGIN?.replace(/\/+$/, "") ||
    (environment === "production" ? "https://api.push.apple.com" : "https://api.sandbox.push.apple.com")
  return `${origin}/3/device/${token}`
}

export async function send(
  config: APNSConfig,
  environment: APNsEnvironment,
  token: string,
  value: Payload,
): Promise<Outcome> {
  const now = Date.now()
  const silent = value.kind === "encrypted" && value.silent
  const body = payload(value)
  if (encoder.encode(body).byteLength > MAX_PAYLOAD_BYTES) return "failed"
  try {
    const authorization = await providerToken(config, now)
    const response = await fetch(apnsURL(config, environment, token), {
      method: "POST",
      // Workers rejects redirect: "error"; never follow a redirect, treat it as a failure below.
      redirect: "manual",
      signal: AbortSignal.timeout(10_000),
      headers: {
        authorization: `bearer ${authorization}`,
        "apns-topic": config.APNS_TOPIC,
        // APNs requires priority 5 for a background push.
        "apns-push-type": silent ? "background" : "alert",
        "apns-priority": silent ? "5" : "10",
        "apns-expiration": String(Math.floor(now / 1000) + 3600),
        "content-type": "application/json",
      },
      body,
    })
    if (response.status === 200) {
      await response.body?.cancel()
      return "sent"
    }
    if (response.status === 410) {
      await response.body?.cancel()
      return "gone"
    }
    const reason = await response
      .json<{ reason?: unknown }>()
      .then((body) => body?.reason)
      .catch(() => undefined)
    if (response.status === 400 && (reason === "BadDeviceToken" || reason === "DeviceTokenNotForTopic")) return "gone"
    if (response.status === 403 && (reason === "ExpiredProviderToken" || reason === "InvalidProviderToken")) jwt = undefined
    return "failed"
  } catch {
    // Never log: transport errors can contain the device-token URL.
    return "failed"
  }
}
