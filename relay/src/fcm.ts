import type { Outcome, Payload } from "./apns"
import { base64url, encoder, fromBase64 } from "./encoding"

/** All optional: the relay still serves iPhones before FCM is set up, and FCM notifies fail until it is. */
export type FCMConfig = {
  FCM_PROJECT_ID?: string
  /** client_email from the Firebase service account's JSON key. */
  FCM_CLIENT_EMAIL?: string
  /** private_key from the same JSON key: a PKCS#8 PEM, with real or escaped newlines. */
  FCM_PRIVATE_KEY?: string
}

const TOKEN_URL = "https://oauth2.googleapis.com/token"
const SCOPE = "https://www.googleapis.com/auth/firebase.messaging"
const FCM_ERROR = "type.googleapis.com/google.firebase.fcm.v1.FcmError"
const ACCESS_TOKEN_LIFETIME_MS = 50 * 60_000

/**
 * Data-only, so the app's messaging service always runs and builds the notification itself, like the iOS
 * notification service extension. HIGH priority is what wakes a dozing phone, and the TTL matches APNs' one hour.
 * The generic message carries no data at all: the app shows "OpenCode: New activity" for it.
 *
 * A silent box goes at NORMAL priority, because Android deprioritizes an app whose high-priority messages show
 * no notification. It can wait for a dozing phone's next maintenance window.
 */
export function message(token: string, value: Payload): object {
  const silent = value.kind === "encrypted" && value.silent
  const android = { priority: silent ? "NORMAL" : "HIGH", ttl: "3600s" }
  if (value.kind === "generic") return { message: { token, android } }
  const opencode = JSON.stringify({ v: 2, ref: value.ref, box: value.box })
  return { message: { token, android, data: { opencode } } }
}

// Isolate memory only; refreshed well before Google's one-hour access token expiry.
let access: { identity: string; value: string; refreshAt: number } | undefined

/** Signs a service account JWT and trades it for an OAuth access token (Google's server-to-server flow). */
async function accessToken(config: FCMConfig, now: number): Promise<string> {
  const { FCM_CLIENT_EMAIL: email, FCM_PRIVATE_KEY: pem } = config
  if (!email || !pem) throw new Error("FCM is not configured")
  const identity = `${email}:${pem}`
  if (access && access.identity === identity && access.refreshAt > now) return access.value
  const der = fromBase64(pem.replace(/\\n/g, "\n").replace(/-----(BEGIN|END) PRIVATE KEY-----|\s/g, ""))
  if (!der) throw new Error("FCM_PRIVATE_KEY is not a PEM key")
  const key = await crypto.subtle.importKey("pkcs8", der, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["sign"])
  const part = (value: object) => base64url(encoder.encode(JSON.stringify(value)))
  const iat = Math.floor(now / 1000)
  const claims = { iss: email, scope: SCOPE, aud: TOKEN_URL, iat, exp: iat + 3600 }
  const unsigned = `${part({ alg: "RS256", typ: "JWT" })}.${part(claims)}`
  const signature = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key, encoder.encode(unsigned))
  const response = await fetch(TOKEN_URL, {
    method: "POST",
    redirect: "manual",
    signal: AbortSignal.timeout(10_000),
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion: `${unsigned}.${base64url(new Uint8Array(signature))}`,
    }),
  })
  if (response.status !== 200) {
    await response.body?.cancel()
    throw new Error("Google refused the FCM access token request")
  }
  const body = await response.json<{ access_token?: unknown }>()
  if (typeof body.access_token !== "string") throw new Error("Google sent no FCM access token")
  access = { identity, value: body.access_token, refreshAt: now + ACCESS_TOKEN_LIFETIME_MS }
  return body.access_token
}

/** The errorCode of the FcmError detail, which only FCM-specific errors (such as a bad token) carry. */
async function fcmErrorCode(response: Response): Promise<unknown> {
  const body = await response.json<{ error?: { details?: unknown } }>().catch(() => undefined)
  const details = body?.error?.details
  if (!Array.isArray(details)) return undefined
  for (const detail of details) {
    if (detail && detail["@type"] === FCM_ERROR) return detail.errorCode
  }
  return undefined
}

export async function send(config: FCMConfig, token: string, value: Payload): Promise<Outcome> {
  try {
    if (!config.FCM_PROJECT_ID) throw new Error("FCM is not configured")
    const authorization = await accessToken(config, Date.now())
    const project = encodeURIComponent(config.FCM_PROJECT_ID)
    const response = await fetch(`https://fcm.googleapis.com/v1/projects/${project}/messages:send`, {
      method: "POST",
      redirect: "manual",
      signal: AbortSignal.timeout(10_000),
      headers: { authorization: `Bearer ${authorization}`, "content-type": "application/json" },
      body: JSON.stringify(message(token, value)),
    })
    if (response.status === 200) {
      await response.body?.cancel()
      return "sent"
    }
    if (response.status === 401) {
      await response.body?.cancel()
      access = undefined
      return "failed"
    }
    // Only the FcmError detail marks the token as dead. A 404 without it is a wrong FCM_PROJECT_ID, and a 400
    // with only google.rpc.BadRequest is a bad message; neither may make the plugin forget a working URL.
    const code = await fcmErrorCode(response)
    if (response.status === 404 && code === "UNREGISTERED") return "gone"
    if (response.status === 400 && code === "INVALID_ARGUMENT") return "gone"
    return "failed"
  } catch {
    // Never log: errors can carry the token or the message.
    return "failed"
  }
}
