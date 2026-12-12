import { base64url, decoder, encoder, fromBase64, fromBase64url } from "./encoding"

export type APNsEnvironment = "development" | "production"
/** "fcm" tokens go to Firebase Cloud Messaging (the Android app); the others are APNs environments. */
export type Environment = APNsEnvironment | "fcm"
export type Registration = { token: string; environment: Environment; ref: string }
/** The notify route a capability was minted for; a capability opens only on its own route. */
export type Route = "v1" | "v2"

// Each route has its own version byte and AAD, and v2 also carries `v: 2` inside the ciphertext, so a v1 URL (or
// its bytes with the version byte swapped) never authenticates on /v2/notify, and a v2 one never on /v1/notify.
const FORMATS = {
  v1: { version: 0x02, aad: encoder.encode("opencode-notify-v2") },
  v2: { version: 0x03, aad: encoder.encode("opencode-notify-route-v2") },
} as const satisfies Record<Route, { version: number; aad: Uint8Array }>
const LEGACY_AAD = encoder.encode("opencode-notify-v1")
const IV_BYTES = 12
const TAG_BYTES = 16
const MAX_SEALED_CHARS = 1024
export const TTL_SECONDS = 30 * 24 * 60 * 60

const isAPNsToken = (value: unknown): value is string =>
  typeof value === "string" && value.length % 2 === 0 && /^[0-9a-fA-F]{64,200}$/.test(value)
// 512 characters still seals into a callback URL under MAX_SEALED_CHARS with the longest ref.
const isFCMToken = (value: unknown): value is string => typeof value === "string" && /^[A-Za-z0-9_:-]{100,512}$/.test(value)
export const isToken = (value: unknown, environment: Environment): value is string =>
  environment === "fcm" ? isFCMToken(value) : isAPNsToken(value)
export const isEnvironment = (value: unknown): value is Environment =>
  value === "development" || value === "production" || value === "fcm"
export const isRef = (value: unknown): value is string => typeof value === "string" && /^[A-Za-z0-9-]{1,64}$/.test(value)

// Isolate memory only: the imported keys, never any request data.
const cached = new Map<string, Promise<CryptoKey>>()

function sealKey(secret: string | undefined, name = "SEAL_KEY"): Promise<CryptoKey> {
  if (!secret) throw new Error(`${name} is not configured`)
  let key = cached.get(secret)
  if (!key) {
    const raw = fromBase64(secret.trim())
    if (!raw || raw.length !== 32) throw new Error(`${name} must be base64 of 32 bytes`)
    key = crypto.subtle.importKey("raw", raw, { name: "AES-GCM" }, false, ["encrypt", "decrypt"])
    // At most SEAL_KEY and SEAL_KEY_PREVIOUS are live; a rotation leaves stale entries otherwise.
    if (cached.size >= 2) cached.clear()
    cached.set(secret, key)
  }
  return key
}

/** Seals into the route's format: version byte || IV || ciphertext and tag, always with SEAL_KEY. */
export async function seal(
  secret: string | undefined,
  route: Route,
  registration: Registration,
  expires: number,
): Promise<string> {
  const key = await sealKey(secret)
  const { version, aad } = FORMATS[route]
  const iv = crypto.getRandomValues(new Uint8Array(IV_BYTES))
  const fields = { t: registration.token, e: registration.environment, r: registration.ref, x: expires }
  const plaintext = encoder.encode(JSON.stringify(route === "v2" ? { v: 2, ...fields } : fields))
  const ciphertext = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv, additionalData: aad }, key, plaintext))
  const sealed = new Uint8Array(1 + IV_BYTES + ciphertext.length)
  sealed[0] = version
  sealed.set(iv, 1)
  sealed.set(ciphertext, 1 + IV_BYTES)
  return base64url(sealed)
}

export type Unsealed = { ok: true; registration: Registration } | { ok: false; reason: "invalid" | "expired" }

/** Decrypts `IV || ciphertext` with one key, or undefined when it doesn't authenticate. */
async function open(key: CryptoKey, bytes: Uint8Array, aad: Uint8Array): Promise<Record<string, unknown> | undefined> {
  if (bytes.length <= IV_BYTES + TAG_BYTES) return undefined
  try {
    const plaintext = await crypto.subtle.decrypt(
      { name: "AES-GCM", iv: bytes.subarray(0, IV_BYTES), additionalData: aad },
      key,
      bytes.subarray(IV_BYTES),
    )
    const parsed: unknown = JSON.parse(decoder.decode(plaintext))
    return parsed && typeof parsed === "object" ? (parsed as Record<string, unknown>) : undefined
  } catch {
    return undefined
  }
}

/** The first key that opens the blob wins. */
async function openAny(keys: CryptoKey[], bytes: Uint8Array, aad: Uint8Array) {
  for (const key of keys) {
    const fields = await open(key, bytes, aad)
    if (fields) return fields
  }
  return undefined
}

/** Opens a capability minted for `route` with SEAL_KEY, then SEAL_KEY_PREVIOUS while a rotation is in progress. */
export async function unseal(
  secret: string | undefined,
  previous: string | undefined,
  route: Route,
  value: string,
  now: number,
): Promise<Unsealed> {
  const keys = [await sealKey(secret), ...(previous ? [await sealKey(previous, "SEAL_KEY_PREVIOUS")] : [])]
  if (value.length > MAX_SEALED_CHARS) return { ok: false, reason: "invalid" }
  const bytes = fromBase64url(value)
  if (!bytes) return { ok: false, reason: "invalid" }
  const { version, aad } = FORMATS[route]
  let fields = bytes[0] === version ? await openAny(keys, bytes.subarray(1), aad) : undefined
  // Legacy v1 (IV || ciphertext, AAD opencode-notify-v1), minted before the version byte: /v1/notify only. Remove
  // this 30 days after the version byte shipped, once every such URL has expired.
  if (route === "v1") fields ??= await openAny(keys, bytes, LEGACY_AAD)
  if (!fields) return { ok: false, reason: "invalid" }
  const { t, e, r, x, v } = fields
  if (route === "v2" ? v !== 2 : v !== undefined) return { ok: false, reason: "invalid" }
  if (!isEnvironment(e) || !isToken(t, e) || !isRef(r) || typeof x !== "number" || !Number.isSafeInteger(x)) {
    return { ok: false, reason: "invalid" }
  }
  if (x <= now) return { ok: false, reason: "expired" }
  return { ok: true, registration: { token: t, environment: e, ref: r } }
}
