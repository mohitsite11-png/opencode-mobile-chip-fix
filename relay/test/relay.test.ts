import { afterEach, beforeAll, describe, expect, test } from "bun:test"
import worker, { type Env } from "../src/index"
import { unseal } from "../src/seal"

// Throwaway test key. The URLs below were sealed with it by the relay as imported from opencode-ios (commit
// ddcfa26 of this repo), so they prove that callback URLs already on iPhones still open.
const SEAL_KEY = "y9KHtJuwedg5+w02tTkLudiWDMfc0ZPQ1TIuvBqOmzc="
const OLD_TOKEN = "a1b2c3d4".repeat(8)
const OLD_V2 =
  "A00f6xWmcEhvO6DvofF569Wz2jP6LoQWegiHtCmCcP0wV_k1X25hmWXqdkvpouDpsIDJ0yYAHyXJhBu3_VHHNAQivHR6tzprUq2aJ7LjmMSEjLS2flXSZoiqruRgW3Ed0Ak1E3IEEbg8W7xjhZ9uEnTlEESmmbHPE1q0hi5NpgHBRY-HJ9b7f_U_TMkzI-7CMmnv1TlxBqlFGAvlDJCnsgo7DMKIoHH65oJCOEsyU5-LbjZ_6-Qe"
const OLD_V1 =
  "At19bpg9sbQLfvs0YzGS3DKMUo-6GYj6LwlM503xXY4d3gvaSQKK8McaCzfYLqht07hheJBJvhrcnkhtl-FP17WlAavAazmaqyoiQgU0Puq3jelnIRhv1fqBcNlzKAd6ENZdRFNTlB-Z5DNqRxqp1hSev5F-nVt6gNN0H6QBxbakwFdCklXP0kxQZBpXFpd4vcdBCuEnjf65uJsyxYVpQ_BOCpGyiXyug60np3K3KDk"

const ORIGIN = "https://relay.test"
const REF = "0f8fad5b-d9cb-469f-a165-70867728950e"
const FCM_TOKEN = "dGVzdC1pbnN0YW5jZQ:APA91bH" + "x_Y-z0".repeat(25)
const BOX = btoa("x".repeat(64))
const OAUTH_URL = "https://oauth2.googleapis.com/token"
const FCM_URL = "https://fcm.googleapis.com/v1/projects/test-project/messages:send"

let apnsKey = ""
let fcmKeys: CryptoKeyPair
let fcmKey = ""

function pem(der: ArrayBuffer): string {
  let binary = ""
  for (const byte of new Uint8Array(der)) binary += String.fromCharCode(byte)
  const lines = btoa(binary).match(/.{1,64}/g)!.join("\n")
  return `-----BEGIN PRIVATE KEY-----\n${lines}\n-----END PRIVATE KEY-----\n`
}

beforeAll(async () => {
  const apns = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"])
  apnsKey = pem(await crypto.subtle.exportKey("pkcs8", apns.privateKey))
  fcmKeys = await crypto.subtle.generateKey(
    { name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" },
    true,
    ["sign", "verify"],
  )
  // As pasted from the service account's JSON key: newlines escaped.
  fcmKey = pem(await crypto.subtle.exportKey("pkcs8", fcmKeys.privateKey)).replace(/\n/g, "\\n")
})

const apnsEnv = (): Env => ({
  APNS_TOPIC: "ai.opencode.mobilecode",
  APNS_TEAM_ID: "TEAM123456",
  APNS_KEY_ID: "KEY1234567",
  APNS_PRIVATE_KEY: apnsKey,
  SEAL_KEY,
})

// A fresh client email per env, so each test starts without a cached access token.
let accounts = 0
const fcmEnv = (): Env => ({
  ...apnsEnv(),
  FCM_PROJECT_ID: "test-project",
  FCM_CLIENT_EMAIL: `relay-${++accounts}@test-project.iam.gserviceaccount.com`,
  FCM_PRIVATE_KEY: fcmKey,
})

type Call = { url: string; init: RequestInit }
let calls: Call[] = []
const realFetch = globalThis.fetch

/** Every outgoing request is answered by `reply`; nothing reaches the network. */
function mockFetch(reply: (url: string) => Response) {
  calls = []
  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = String(input)
    calls.push({ url, init: init ?? {} })
    return reply(url)
  }) as typeof fetch
}

afterEach(() => {
  globalThis.fetch = realFetch
})

const json = (status: number, body: unknown) => Response.json(body, { status })
const oauthOK = () => json(200, { access_token: "ya29.test-access-token", expires_in: 3599, token_type: "Bearer" })

/** Google's documented error shape; FcmError details mark FCM-specific errors such as a bad token. */
const fcmError = (status: number, errorStatus: string, errorCode: string) =>
  json(status, {
    error: {
      code: status,
      message: "error",
      status: errorStatus,
      details: [{ "@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError", errorCode }],
    },
  })

function post(path: string, body: unknown, env: Env) {
  const request = new Request(`${ORIGIN}${path}`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  })
  return worker.fetch(request, env)
}

async function registerFCM(env: Env, token = FCM_TOKEN): Promise<string> {
  const response = await post("/v2/register", { token, environment: "fcm", ref: REF }, env)
  expect(response.status).toBe(200)
  const { callbackURL } = (await response.json()) as { callbackURL: string }
  return callbackURL.slice(ORIGIN.length)
}

function decodeJWTPart(part: string): Record<string, unknown> {
  return JSON.parse(atob(part.replace(/-/g, "+").replace(/_/g, "/")))
}

describe("callback URLs sealed before FCM", () => {
  test("a v2 URL still opens and sends to APNs", async () => {
    mockFetch(() => new Response(null, { status: 200 }))
    const response = await post(`/v2/notify/${OLD_V2}`, { box: BOX }, apnsEnv())
    expect(response.status).toBe(202)
    expect(calls.length).toBe(1)
    expect(calls[0]!.url).toBe(`https://api.sandbox.push.apple.com/3/device/${OLD_TOKEN}`)
    expect(JSON.parse(String(calls[0]!.init.body)).opencode).toEqual({ v: 2, ref: REF, box: BOX })
  })

  test("a v1 URL still opens and sends the generic alert", async () => {
    mockFetch(() => new Response(null, { status: 200 }))
    const response = await post(`/v1/notify/${OLD_V1}`, {}, apnsEnv())
    expect(response.status).toBe(202)
    expect(calls[0]!.url).toBe(`https://api.push.apple.com/3/device/${OLD_TOKEN}`)
  })

  test("the registration inside is unchanged", async () => {
    const unsealed = await unseal(SEAL_KEY, undefined, "v2", OLD_V2, Math.floor(Date.now() / 1000))
    expect(unsealed).toEqual({ ok: true, registration: { token: OLD_TOKEN, environment: "development", ref: REF } })
  })
})

describe("register", () => {
  test("accepts an FCM token and keeps its case", async () => {
    const path = await registerFCM(fcmEnv())
    const sealed = path.slice("/v2/notify/".length)
    const unsealed = await unseal(SEAL_KEY, undefined, "v2", sealed, Math.floor(Date.now() / 1000))
    expect(unsealed).toEqual({ ok: true, registration: { token: FCM_TOKEN, environment: "fcm", ref: REF } })
  })

  test("accepts FCM without FCM configured", async () => {
    await registerFCM(apnsEnv())
  })

  test("the longest FCM token and ref still fit a callback URL", async () => {
    const env = fcmEnv()
    const path = await post("/v2/register", { token: "A".repeat(512), environment: "fcm", ref: "r".repeat(64) }, env)
    const { callbackURL } = (await path.json()) as { callbackURL: string }
    mockFetch((url) => (url === OAUTH_URL ? oauthOK() : json(200, { name: "projects/test-project/messages/1" })))
    expect((await post(callbackURL.slice(ORIGIN.length), {}, env)).status).toBe(202)
  })

  test("rejects bad FCM tokens", async () => {
    const tokens = ["A".repeat(99), "A".repeat(513), FCM_TOKEN.replace(":", "."), FCM_TOKEN + "/", 12345]
    for (const token of tokens) {
      const response = await post("/v2/register", { token, environment: "fcm", ref: REF }, fcmEnv())
      expect(response.status).toBe(400)
      expect(await response.json()).toEqual({ error: "invalid_request" })
    }
  })

  test("APNs environments still take only hex tokens", async () => {
    for (const environment of ["development", "production"]) {
      const response = await post("/v2/register", { token: FCM_TOKEN, environment, ref: REF }, apnsEnv())
      expect(response.status).toBe(400)
    }
    const response = await post("/v2/register", { token: OLD_TOKEN.toUpperCase(), environment: "production", ref: REF }, apnsEnv())
    const { callbackURL } = (await response.json()) as { callbackURL: string }
    const sealed = callbackURL.slice(`${ORIGIN}/v2/notify/`.length)
    const unsealed = await unseal(SEAL_KEY, undefined, "v2", sealed, Math.floor(Date.now() / 1000))
    expect(unsealed.ok && unsealed.registration.token).toBe(OLD_TOKEN)
  })
})

describe("FCM notify", () => {
  test("sends a data-only message with the box as data.opencode", async () => {
    const env = fcmEnv()
    const path = await registerFCM(env)
    mockFetch((url) => (url === OAUTH_URL ? oauthOK() : json(200, { name: "projects/test-project/messages/1" })))
    const response = await post(path, { box: BOX }, env)
    expect(response.status).toBe(202)
    expect(await response.json()).toEqual({ status: "sent" })
    expect(calls.map((call) => call.url)).toEqual([OAUTH_URL, FCM_URL])

    const send = calls[1]!
    expect(send.init.method).toBe("POST")
    expect((send.init.headers as Record<string, string>).authorization).toBe("Bearer ya29.test-access-token")
    const body = JSON.parse(String(send.init.body))
    expect(body).toEqual({
      message: {
        token: FCM_TOKEN,
        android: { priority: "HIGH", ttl: "3600s" },
        data: { opencode: JSON.stringify({ v: 2, ref: REF, box: BOX }) },
      },
    })
  })

  test("sends the generic message with no data", async () => {
    const env = fcmEnv()
    const path = await registerFCM(env)
    mockFetch((url) => (url === OAUTH_URL ? oauthOK() : json(200, { name: "projects/test-project/messages/1" })))
    expect((await post(path, {}, env)).status).toBe(202)
    expect(JSON.parse(String(calls[1]!.init.body))).toEqual({
      message: { token: FCM_TOKEN, android: { priority: "HIGH", ttl: "3600s" } },
    })
  })

  test("gets the access token with a signed service account JWT", async () => {
    const env = fcmEnv()
    const path = await registerFCM(env)
    mockFetch((url) => (url === OAUTH_URL ? oauthOK() : json(200, { name: "projects/test-project/messages/1" })))
    await post(path, {}, env)
    const oauth = calls[0]!
    expect((oauth.init.headers as Record<string, string>)["content-type"]).toBe("application/x-www-form-urlencoded")
    const form = new URLSearchParams(String(oauth.init.body))
    expect(form.get("grant_type")).toBe("urn:ietf:params:oauth:grant-type:jwt-bearer")
    const [header, claims, signature] = form.get("assertion")!.split(".")
    expect(decodeJWTPart(header!)).toEqual({ alg: "RS256", typ: "JWT" })
    const decoded = decodeJWTPart(claims!)
    expect(decoded.iss).toBe(env.FCM_CLIENT_EMAIL!)
    expect(decoded.scope).toBe("https://www.googleapis.com/auth/firebase.messaging")
    expect(decoded.aud).toBe(OAUTH_URL)
    expect(Number(decoded.exp) - Number(decoded.iat)).toBe(3600)
    const signatureBytes = Uint8Array.from(atob(signature!.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0))
    const signed = new TextEncoder().encode(`${header}.${claims}`)
    expect(await crypto.subtle.verify("RSASSA-PKCS1-v1_5", fcmKeys.publicKey, signatureBytes, signed)).toBe(true)
  })

  test("reuses the access token", async () => {
    const env = fcmEnv()
    const path = await registerFCM(env)
    mockFetch((url) => (url === OAUTH_URL ? oauthOK() : json(200, { name: "projects/test-project/messages/1" })))
    await post(path, {}, env)
    await post(path, {}, env)
    expect(calls.map((call) => call.url)).toEqual([OAUTH_URL, FCM_URL, FCM_URL])
  })

  test("an unregistered token is gone", async () => {
    const env = fcmEnv()
    const path = await registerFCM(env)
    mockFetch((url) => (url === OAUTH_URL ? oauthOK() : fcmError(404, "NOT_FOUND", "UNREGISTERED")))
    const response = await post(path, {}, env)
    expect(response.status).toBe(410)
    expect(await response.json()).toEqual({ status: "gone" })
  })

  test("an invalid token is gone", async () => {
    const env = fcmEnv()
    const path = await registerFCM(env)
    mockFetch((url) => (url === OAUTH_URL ? oauthOK() : fcmError(400, "INVALID_ARGUMENT", "INVALID_ARGUMENT")))
    expect((await post(path, {}, env)).status).toBe(410)
  })

  test("a bad message or a wrong project is not a dead token", async () => {
    const env = fcmEnv()
    const path = await registerFCM(env)
    const badRequest = json(400, {
      error: {
        code: 400,
        status: "INVALID_ARGUMENT",
        details: [{ "@type": "type.googleapis.com/google.rpc.BadRequest", fieldViolations: [] }],
      },
    })
    const replies = [badRequest, json(404, { error: { code: 404, status: "NOT_FOUND" } }), json(503, {})]
    for (const reply of replies) {
      mockFetch((url) => (url === OAUTH_URL ? oauthOK() : reply.clone()))
      const response = await post(path, {}, env)
      expect(response.status).toBe(502)
      expect(await response.json()).toEqual({ status: "failed" })
    }
  })

  test("a rejected access token is fetched again next time", async () => {
    const env = fcmEnv()
    const path = await registerFCM(env)
    mockFetch((url) => (url === OAUTH_URL ? oauthOK() : json(401, { error: { code: 401, status: "UNAUTHENTICATED" } })))
    expect((await post(path, {}, env)).status).toBe(502)
    expect((await post(path, {}, env)).status).toBe(502)
    expect(calls.map((call) => call.url)).toEqual([OAUTH_URL, FCM_URL, OAUTH_URL, FCM_URL])
  })

  test("a refused OAuth request fails without sending", async () => {
    const env = fcmEnv()
    const path = await registerFCM(env)
    mockFetch(() => json(400, { error: "invalid_grant" }))
    expect((await post(path, {}, env)).status).toBe(502)
    expect(calls.map((call) => call.url)).toEqual([OAUTH_URL])
  })

  test("without FCM configured it fails and sends nothing", async () => {
    const path = await registerFCM(apnsEnv())
    const configs = [apnsEnv(), { ...fcmEnv(), FCM_PROJECT_ID: undefined }, { ...fcmEnv(), FCM_PRIVATE_KEY: undefined }]
    for (const env of configs) {
      mockFetch(() => oauthOK())
      const response = await post(path, { box: BOX }, env)
      expect(response.status).toBe(502)
      expect(await response.json()).toEqual({ status: "failed" })
      expect(calls.length).toBe(0)
    }
  })

  test("a v2 FCM payload must still be {} or { box }", async () => {
    const env = fcmEnv()
    const path = await registerFCM(env)
    mockFetch(() => oauthOK())
    expect((await post(path, { title: "hi" }, env)).status).toBe(400)
    expect(calls.length).toBe(0)
  })
})

describe("silent notify", () => {
  const fcmOK = (url: string) => (url === OAUTH_URL ? oauthOK() : json(200, { name: "projects/test-project/messages/1" }))

  test("APNs gets a background push with the box and no alert", async () => {
    mockFetch(() => new Response(null, { status: 200 }))
    const response = await post(`/v2/notify/${OLD_V2}`, { box: BOX, silent: true }, apnsEnv())
    expect(response.status).toBe(202)
    const headers = calls[0]!.init.headers as Record<string, string>
    expect(headers["apns-push-type"]).toBe("background")
    expect(headers["apns-priority"]).toBe("5")
    expect(JSON.parse(String(calls[0]!.init.body))).toEqual({
      aps: { "content-available": 1 },
      opencode: { v: 2, ref: REF, box: BOX },
    })
  })

  test("FCM gets the same data message at normal priority", async () => {
    const env = fcmEnv()
    const path = await registerFCM(env)
    mockFetch(fcmOK)
    expect((await post(path, { box: BOX, silent: true }, env)).status).toBe(202)
    expect(JSON.parse(String(calls[1]!.init.body))).toEqual({
      message: {
        token: FCM_TOKEN,
        android: { priority: "NORMAL", ttl: "3600s" },
        data: { opencode: JSON.stringify({ v: 2, ref: REF, box: BOX }) },
      },
    })
  })

  test("silent: false is an ordinary alert", async () => {
    mockFetch(() => new Response(null, { status: 200 }))
    expect((await post(`/v2/notify/${OLD_V2}`, { box: BOX, silent: false }, apnsEnv())).status).toBe(202)
    const headers = calls[0]!.init.headers as Record<string, string>
    expect(headers["apns-push-type"]).toBe("alert")
    expect(headers["apns-priority"]).toBe("10")
    expect(JSON.parse(String(calls[0]!.init.body)).aps.alert).toEqual({ title: "OpenCode", body: "New activity" })
  })

  test("silent needs a box and must be a boolean", async () => {
    const bodies = [{ silent: true }, { box: BOX, silent: "true" }, { box: BOX, silent: 1 }, { box: BOX, silent: true, title: "hi" }]
    for (const body of bodies) {
      mockFetch(() => new Response(null, { status: 200 }))
      const response = await post(`/v2/notify/${OLD_V2}`, body, apnsEnv())
      expect(response.status).toBe(400)
      expect(calls.length).toBe(0)
    }
  })

  test("the legacy route rejects it", async () => {
    mockFetch(() => new Response(null, { status: 200 }))
    expect((await post(`/v1/notify/${OLD_V1}`, { box: BOX, silent: true }, apnsEnv())).status).toBe(400)
    expect(calls.length).toBe(0)
  })
})
