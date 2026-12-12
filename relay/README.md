# opencode-notify-relay

A stateless Cloudflare Worker that turns OpenCode "session finished" callbacks
(sent natively by OpenCode, `packages/core/src/push` in `anomalyco/opencode`) into APNs alerts for
the iOS app and FCM data messages for the Android app.

1. The app calls `POST /v2/register` with `{ token, environment, ref }` (`ref`
   is a random lowercase UUID) and gets `{ callbackURL, expiresAt }`. The
   environment is `development` or `production` for an APNs token (hex, stored
   lowercase), or `fcm` for an FCM registration token (100 to 512 characters of
   `A-Z a-z 0-9 _ : -`, kept exactly as sent). The URL is
   `/v2/notify/<sealed>`: the device token, environment, ref and a 30-day expiry,
   sealed with AES-256-GCM (version byte `0x03`, then the IV and ciphertext; AAD
   `opencode-notify-route-v2`, and `v: 2` inside the ciphertext). A v2 capability
   only opens on `/v2/notify`, and a v1 one (or its bytes with the version byte
   swapped) never opens there.
2. Over its existing HTTPS connection to the user's OpenCode server (not this
   relay), the app calls `mobile-notifications.pair` with the callback URL, `ref`,
   and a device P-256 ECDH public key. The plugin returns its own public key.
   Both keys on the wire are standard padded base64 of uncompressed X9.63 points;
   neither private key is transmitted. The device stores its keys in a device-only
   Keychain group accessible to the app and its notification extension. The plugin
   binds the callback to the derived key in its private storage. Only the callback
   URL is attached to the prompt as `metadata.notification.callbackURL`.

   Both endpoints derive a 32-byte key using HKDF-SHA256 on the ECDH secret,
   with UTF-8 `ref` as salt and `OpenCode mobile notifications v2` as info.
   The plugin seals UTF-8 JSON `{title, body, sessionID, status}` with AES-256-GCM,
   a fresh random 12-byte nonce, and UTF-8 `OpenCode mobile notifications v2:<ref>`
   as authenticated data. Automatic, Always Notify and tool-generated alerts use
   the same format.
3. When the session finishes, the plugin POSTs exactly one of:
   - `{ "box": "<base64>" }`: canonical, padded standard base64 of a 12-byte IV,
     ciphertext and 16-byte tag, 29 to 2700 bytes. It is encrypted on the
     server for the device; the relay holds no key and never opens it.
   - `{ "box": "<base64>", "silent": true }`: the same box, delivered without
     showing anything (see step 5).
   - `{}`: a generic alert with nothing in it.

   Any other field (plaintext `title`, `body`, `sessionID`, `status`, a `ref`,
   or those mixed with `box`) is rejected with `400`.
4. The relay sends APNs a fixed alert: title `OpenCode`, body `New activity`,
   `mutable-content: 1`, no `thread-id`. With a box it adds
   `opencode: { v: 2, ref, box }`, where `ref` comes from the sealed URL, never
   from the request. The app's notification service extension decrypts the box
   on the device and replaces the alert. The generic alert carries no ref,
   session or routing information.

   For `fcm` the relay sends an FCM HTTP v1 data-only message with Android
   `priority: HIGH` (so it reaches a dozing phone promptly) and a one-hour TTL.
   With a box, `data.opencode` is the JSON string `{"v":2,"ref":…,"box":…}`;
   the generic message has no data. The app builds the notification itself and
   falls back to "OpenCode: New activity" when there is no box or it can't open
   it. Android may deprioritize high-priority messages that don't lead to a
   visible notification, so the app always shows one.
5. A silent box wakes the app instead of alerting, so the app can act on what
   is inside, such as removing the notification for a permission request that
   was answered on the computer. `silent` sits outside the box because the
   relay cannot open the box, and it is only accepted with a box.

   APNs gets a background push: `aps` is only `content-available: 1`, with
   `apns-push-type: background` and priority 5. The app itself handles it, not
   the notification service extension, and delivery is best effort: iOS
   throttles background pushes to a few an hour, delays them in Low Power Mode
   and drops them for an app the user swiped away. FCM gets the same data
   message at `NORMAL` priority, which a dozing phone receives at its next
   maintenance window.

   Silent pushes count against the same per-device notify limit as alerts.

Responses from `/v2/notify/:sealed` and `/v1/notify/:sealed`: `202 sent`,
`410 gone` (token invalid or URL expired), `404` (tampered, or minted for the
other route), `400` (invalid payload), `413` (body over 8 KB), `429 rate_limited`
(over the device's limit), `502 failed` (any other APNs or FCM outcome, FCM
not configured, or a payload over APNs' 4096-byte limit). Both register routes
also answer `429 rate_limited`.

An FCM token is gone only when FCM says so in an `FcmError` detail:
`404 UNREGISTERED`, or `400 INVALID_ARGUMENT` (not a valid registration token
for this project). A `404` without it (a wrong `FCM_PROJECT_ID`), a `400` with
only `google.rpc.BadRequest`, `401`, `403` and everything else are `502`, so
a relay misconfiguration never makes the plugin forget working URLs.

## Migration from v1

- `POST /v1/register` still mints `/v1/notify` URLs for older apps, and v1 URLs
  minted earlier keep working until they expire (30 days at most).
- `/v1/notify` accepts `{}` from an upgraded plugin, or the old
  `{ title, body, sessionID, status }` from an old plugin. The old fields are
  validated and then discarded: an upgraded relay only ever sends the generic
  alert for a v1 URL, never their text.
- Older apps therefore get "OpenCode: New activity" with no session to open and
  no badge count. The upgraded phone does not reuse v1 callbacks. An old plugin
  only recognizes v1 URLs, so newly requested v2 notifications need the updated
  plugin. Roll out the relay first, then the plugin, then the app; no re-pairing
  or separate notification setting is needed. On an HTTP-only server the updated
  plugin can send generic alerts but not rich previews until secure enrollment.
- Remove the v1 routes once no supported app or plugin uses them and every v1
  URL has expired.

## Rate limits

Each device may register 10 times and be notified 20 times a minute, through
Workers Rate Limiting bindings in `wrangler.jsonc`. The limiter key is a SHA-256
of the limiter's name and the device token, never an IP, and its counters are
Cloudflare's own short-lived ones; the relay stores nothing. Without the
bindings (local dev) limiting is skipped.

## Secrets

The deployed stages get their secrets from AWS on every deploy (see Release).
The commands below set up a Worker of your own.

```sh
openssl rand -base64 32 | bunx wrangler secret put SEAL_KEY
bunx wrangler secret put APNS_KEY_ID        # 10-character key ID of the .p8 key
bunx wrangler secret put APNS_PRIVATE_KEY < AuthKey_XXXXXXXXXX.p8
```

`APNS_TOPIC` and `APNS_TEAM_ID` are plain vars in `wrangler.jsonc`.

FCM is optional, so the Worker deploys and serves iPhones without it. Until all
three of these are set, `fcm` registrations still succeed but their notifies
answer `502 failed`; the plugin keeps the URL, so they start working once FCM
is configured. Create a service account key for the Firebase project (Project
settings → Service accounts → Generate new private key) and take two fields
from its JSON:

```sh
bunx wrangler secret put FCM_CLIENT_EMAIL   # client_email
bunx wrangler secret put FCM_PRIVATE_KEY    # private_key, escaped \n newlines are fine
```

Add the Firebase project ID as `FCM_PROJECT_ID` under `vars` in
`wrangler.jsonc`. The relay signs a JWT with the key and trades it at
`oauth2.googleapis.com` for an access token with the `firebase.messaging`
scope, kept in isolate memory for 50 minutes.

To rotate `SEAL_KEY` without breaking outstanding callback URLs:

1. Put the current key in `SEAL_KEY_PREVIOUS`.
2. Put a new key in `SEAL_KEY`. New URLs are sealed with it; old ones still
   open with the previous key.
3. After 30 days every old URL has expired: delete `SEAL_KEY_PREVIOUS`.

```sh
bunx wrangler secret put SEAL_KEY_PREVIOUS  # the current SEAL_KEY
openssl rand -base64 32 | bunx wrangler secret put SEAL_KEY
bunx wrangler secret delete SEAL_KEY_PREVIOUS  # 30 days later
```

For local testing only, `APNS_ORIGIN` replaces the APNs host. Pass it on the
command line rather than in config:
`bunx wrangler dev --local --var APNS_ORIGIN:http://127.0.0.1:8790`.

`bun run dev` reads secrets from a gitignored `.dev.vars` file, with the same
names as above (FCM included).

## Privacy

- No storage of any kind: no KV, D1, Durable Objects, R2, Cache or Analytics;
  the only bindings are the rate limiters, keyed on a hash of the device token.
  Only the imported keys, the signed APNs JWT and the FCM access token are kept
  in isolate memory.
- No logging: the code never logs, and Workers observability is disabled.
- Anonymous: no accounts, IDs or IP addresses are recorded.
- The OpenCode server only ever sees an encrypted, authenticated URL; the APNs
  or FCM device token is never visible to it.
- v2: the session's title and body travel only inside the box, which the relay
  cannot decrypt. Cloudflare and Apple or Google see the fixed alert, the
  per-server ref, the box's size, whether the push is silent and its timing, but not its
  contents.
- v1: an old plugin still sends plaintext title, body, session ID and status
  to the relay, so Cloudflare (which runs it) sees them in transit. The relay
  drops them without logging and never forwards them to APNs.
- E2EE covers server → phone delivery, not the model used to compose an alert or
  the lock screen after decryption. The callback remains a 30-day bearer send
  capability: a leak can cause generic alerts (or replay a captured box), but it
  gives no preview key or access to the session. There is no delivery receipt.
- Neither the device token nor APNs or FCM response bodies appear in responses.

## Release

The stage follows the branch. A push to `dev` that changes `relay/` deploys the
dev relay (`notify.dev.opencode.ai`). `production` moves only by
`git push origin dev:production` and deploys the live relay
(`opencode-notify-relay.anomalyco.workers.dev`). **Relay deploy**
(`.github/workflows/relay-deploy.yml`) can also be run by hand on either
branch. It typechecks, tests and bundles the Worker without credentials,
deploys that bundle with the pinned config in
`.github/release/relay/targets/<stage>/`, then checks registration without
registering a phone or sending a notification.

Each deploy copies the stage's secrets from AWS Secrets Manager
(`opencode-mobile/<stage>/`) to the Worker: `SEAL_KEY`,
`FCM_CLIENT_EMAIL` and `FCM_PRIVATE_KEY` for dev, and the two FCM ones for
production. The live Worker's `SEAL_KEY`, `APNS_KEY_ID` and `APNS_PRIVATE_KEY`
exist only on the Worker, and a deploy keeps them. Replacing the live
`SEAL_KEY` breaks every outstanding callback URL; rotate it with
`SEAL_KEY_PREVIOUS` as described above.

## Development

```sh
bun install
bun run typecheck
bun test
```
