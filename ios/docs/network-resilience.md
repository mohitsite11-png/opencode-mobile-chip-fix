# Network resilience

The phone reaches the Mac over Wi-Fi or cellular, usually through Tailscale. On
cellular the radio drops for a few seconds at a time (walking, in a car). A
voice call on 2026-10-09 showed what that cost: two `send_message` tool calls
failed in 0.1–0.2 s with “Couldn’t reach the OpenCode server” and reached the
user as hard failures, while the server ran without errors and Tailscale had a
direct 46 ms path. Every request was sent once.

This note records how the app now rides out those drops: one retry policy
(`OpenCode/Server/NetworkRetry.swift`), one classification of failures, one retry
layer per operation, and no duplicate sends.

## Research

- **Don't preflight; try, then retry on a schedule.** Apple's guidance is to
  send the request and handle failure, not to check reachability first.
  `URLSessionConfiguration.waitsForConnectivity` only delays *establishing* a
  connection, is bounded by the per-session `timeoutIntervalForResource`
  (default seven days), and does nothing for a connection lost mid-request,
  which is what a cellular fade produces. `NWPathMonitor` is a hint for *when*
  to retry (the path came back, or moved to another interface), never a
  verdict that a request will fail: behind a VPN the path can read satisfied
  while packets go nowhere. So retries use backoff, and the path only tells
  them to wait instead of spending attempts while the phone is plainly
  offline, and the event stream to reconnect at once when the route changes.
  ([waitsForConnectivity](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/waitsforconnectivity),
  [NWPathMonitor](https://developer.apple.com/documentation/network/nwpathmonitor),
  WWDC 2018 “Optimizing Your App for Today’s Internet”.)
- **Capped exponential backoff with jitter, bounded attempts, a deadline.**
  AWS's analysis compares full, equal, and decorrelated jitter; full jitter
  does the least work against a *contended* server. Here one phone talks to
  one Mac, so contention isn't the problem: outlasting a 2–6 s dropout is. We
  use **equal jitter** (uniform in [ceiling/2, ceiling]): every wait is at
  least half its ceiling, so five attempts are guaranteed to span 7.5 s and at
  most 15 s, whereas full jitter can bunch all of them into the first second
  of a dropout. Jitter still keeps loops from moving in lockstep.
  ([Exponential Backoff and Jitter](https://aws.amazon.com/blogs/architecture/exponential-backoff-and-jitter/),
  [Timeouts, retries, and backoff with jitter](https://aws.amazon.com/builders-library/timeouts-retries-and-backoff-with-jitter/).)
- **Retry at one layer, and only what's safe to repeat.** Retries nested at
  several layers multiply (5 × 5 × 30). Each operation here has exactly one
  retry loop; loops that own retries (the outbox, a long poll, a call's reply
  watch and its work wait) run their client calls with `.once`. One deliberate
  exception: Home's snapshot retry while the stream is live (see Streams).
  GET/PUT are idempotent by definition (RFC 9110 §9.2.2); PATCH isn't
  (RFC 5789), so like POST and DELETE it's repeated only when the V2 handler
  makes a repeat harmless (a client-made ID it dedupes, a value it sets, a
  no-op on a missing item), or when the request provably never reached the
  server. A mutation whose repeat would fail reads the server's state after
  an ambiguous failure instead of guessing.
- **Honour `Retry-After`** (RFC 9110 §10.2.3) on 429/503, but don't wait past
  the operation's window: a silent 2-minute wait is worse than an error.
- **Streams resume or resync.** EventSource reconnects with `Last-Event-ID`
  when events carry IDs. OpenCode's `/api/event` sends none (verified on the
  V2 branch), so after every reconnect the app treats REST as authoritative
  and rehydrates from snapshots; SSE is only invalidation and projection.
  ([HTML: server-sent events](https://html.spec.whatwg.org/multipage/server-sent-events.html).)

## The policy

### Passive request correlation

`NetworkRetry.run` gives one logical retry operation a full random UUID and a
positive attempt number. Each URLSession task sends `X-OpenCode-Op`,
`X-OpenCode-Req` (a fresh full UUID per task), and `X-OpenCode-Attempt`.
A nested `.once` call inherits the retry owner's operation and attempt; a
standalone poll or stream connection starts a fresh operation, not an invented
retry count. Leaving a retry scope clears this identity as well. These headers
are diagnostic correlation only, never credentials or idempotency keys.

The outbox's existing manual delivery loop carries a `ManualOperation` through
session creation, model application, POST and reconciliation. It advances only
after that loop elects a retry (including Retry on a held send), not on each
subrequest or a retry-window reset. A later send has a different operation;
client-made session/message IDs, ordering, Stop/Delete and backoff are unchanged.
A send stopped before any network attempt still starts at 1 on Retry; later
post-admission Delete/delivery-change intents get their own retry identity.
The event stream's existing reconnect loop similarly shares an operation across
its connection tasks, but omits `X-OpenCode-Attempt` and exported attempts:
a stream reconnect is not a `NetworkRetry.run` attempt. Each task still has a
fresh `X-OpenCode-Req`. Routine polling never inherits this stream scope.

### Connection failure evidence (OC-374)

Failed `/api/info` and pairing probes retain their URLError code and short name,
scheme, host and effective port. A best-effort system DNS lookup after failure
(at most one second of waiting, returning immediately on cancellation) supplies addresses, explicitly labelled as a later
lookup rather than proof of the socket’s destination. Unknown addresses stay unknown.
Every failed candidate is retained in the connection card and user-copied report.
For `*.ts.net`, addresses outside `100.64.0.0/10` and `fd7a:115c:a1e0::/48`
explain the DNS mismatch and point to Tailscale DNS settings, Private Relay and DNS
profiles. Scoped IPv6 and IPv4-mapped tailnet addresses count as tailnet answers.
Mixed answers do not trigger advice: the later lookup cannot prove which address
was tried, so the warning requires that no tailnet address was returned.
No automatic IP substitution occurs. Only explicit connection/pairing probes collect
this evidence, once after their retry loop finishes; ordinary info reads never resolve.
Credentials, paths, pairing codes, queries and fragments never enter this evidence.
AppLog receives only the code and a tailnet-address classification, never the endpoint
or DNS answers. The lookup neither changes retry classification nor sends a request.

### Connection diagnostics (`ConnectionDoctor`)

When pairing or connecting fails, `ConnectionDoctorClient`
(`OpenCode/Server/ConnectionDoctor.swift`) runs a **two-stage** diagnosis:

- **Stage 1 (automatic, zero packets):** `instantDiagnose` inspects local interfaces
  (`NWPathMonitor` + `getifaddrs()`) and already-captured `ConnectionFailureDetail`
  evidence to immediately identify offline state, cellular-vs-LAN, mismatched Wi-Fi
  subnets, inactive Tailscale tunnels, Tailscale DNS mismatches, expired pairing codes
  (401), outdated V1 servers (404), auth refusals, TLS errors, and ATS blocks without
  sending any extra network traffic.
- **Stage 2 (opt-in active test):** only when the person explicitly taps **Run
  Connection Test** (or **Test Connection** in Settings › Server), `runActiveTest`
  runs bounded on-device probes against up to four candidate addresses:

1. **Phone network:** `NetworkPathMonitor` snapshot plus local IPv4/subnet mask and
   Tailscale `utun` addresses via `getifaddrs()`.
2. **DNS:** `ConnectionFailureDetail.resolve` with Tailscale range validation for
   `*.ts.net` hosts.
3. **Raw TCP:** an `NWConnection` TCP handshake (2.5 s timeout, bypassing HTTP and ATS)
   that inspects `unsatisfiedReason == .localNetworkDenied` and POSIX errors
   (`ECONNREFUSED`, `EPERM`, `EHOSTUNREACH`, `ETIMEDOUT`).
4. **Non-destructive HTTP:** if TCP connects, a single `GET /api/info` with redirects
   disabled (never touches pairing codes) to identify V2 OpenCode version, V1 404,
   captive-portal/SSO 3xx redirects, 401/403 auth refusals, TLS certificate errors, or
   ATS plain-HTTP blocks.

The classifier turns those signals into a plain-English root cause, a 4-row check list,
numbered fix steps, and a primary action (`Open iOS Settings`, `Scan Fresh QR Code`,
`Retry Connection`, `Edit Server…`, or copying `opencode pair --remote`) rendered by
`ConnectionDiagnosisCard` (`OpenCode/Settings/ConnectionDiagnosisView.swift`). No
credentials, pairing codes, paths, or query parameters enter the probes or copied report.

`RetryPolicy`, `RetryBackoff` (the pure decision), `RetrySchedule` (with a clock
and the network path), and `NetworkRetry.run`:

| Policy | Attempts | Waits (ceilings) | Window | Used by |
| --- | --- | --- | --- | --- |
| `.request` | 5 | 1, 2, 4, 8 s, equal jitter (7.5–15 s in all) | 30 s from the first failure | every `OpenCodeClient` request, the voice delegator's planning request |
| `.send` | unbounded | 1, 2, 4, 8, 15 s…, equal jitter | 5 min of failures, starting over when the app leaves or returns to the foreground (the outbox) | the outbox's messages, composer uploads |
| `.once` | 1 | — | — | loops that own their retries; address probes; pairing |
| `.stream` | unbounded | 1, 2, 2 s… for 15 s, then 4, 8, 16 … s to 300 s, equal jitter; reset after a connection, a reroute, the server answering, a return to the app, or Try Again | — | the event stream |
| `.streamOverflow` | unbounded | 1, 2, 4, 8, 15 s…, equal jitter; retained across overflowing connections unless one kept up for 30 s | — | local event-buffer overflow |
| `.sessionWait` | 30 | 1, 2, 4, 8, 16 s… (about seven minutes) | — | waiting for a session's run to settle (`/wait`, a call's reply watch) |

- **Retried:** a connection that failed or timed out (`URLError`
  `.notConnectedToInternet`, `.cannotConnectToHost`, `.cannotFindHost`,
  `.dnsLookupFailed`, `.networkConnectionLost`, `.timedOut`, …, and the bare
  POSIX socket errors URL loading can hand back after the app was suspended
  mid-request: 53 “Software caused connection abort”, resets, refusals), and
  HTTP 408, 429, 502, 503, 504, and Cloudflare's origin errors 520–527 and 530
  (treated like 502/504).
- **Never retried:** other 4xx (validation, auth, not found, conflict), other
  5xx (a server bug answers the same way again), an unreadable response,
  cancellation, certificate failures, and constrained-network refusals
  (`URLError.networkUnavailableReason == .constrained`, when a non-essential
  request sets `allowsConstrainedNetworkAccess = false`).
- **Low Data Mode (`NWPathMonitor`):** `NetworkPathMonitor.Snapshot` preserves
  `isConstrained` (Low Data Mode) and `isExpensive` (cellular / Personal
  Hotspot). Core session traffic (transcripts, prompts, SSE, voice, explicit
  file/media opens) always runs normally; only non-essential background
  fetches (link previews, site icons, and multi-megabyte image preview
  prefetches in `AgentImagePreviews`) set `allowsConstrainedNetworkAccess =
  false` or defer when `shouldDeferLargePrefetch` (`isConstrained`, or
  `isExpensive` during Low Power Mode) is active until the person explicitly
  taps to load or open.
- **Intermittent ATS rejection:** `URLError -1022` retries only for an HTTP
  origin that already returned a successful response during this app run.
  Scheme, host and port must match; another saved address is not proof. A
  rejected redirect to a different origin stays permanent. This is treated
  as ambiguous (`.interrupted`), so unsafe mutations are never repeated.
  ATS still evaluates every attempt under the unchanged app policy.
- **Not idempotent** (interrupt, fork, compact, permission and form replies,
  inbox delivery PATCH, Auto Rename, session DELETE, move to background):
  retried only after `.notSent` failures (no connection was made) or
  408/429/503, which mean the server didn't act.
- **Reconciled, not repeated:** an inbox delivery change (Send Now, Move to
  Queue) that may have reached the server (the connection broke after it was
  sent, a 502/504, or a 409) reads the inbox: the item pending with the
  delivery asked for means it took; anything else, a promoted row included,
  stays a failure. A 409 is never taken as success on its own.
  A form reply or dismissal that may have reached the server, or got a 409,
  reads the form (`GET /api/session/{id}/form/{formID}`): settled with the
  same answer (a dismissal: the same reason, or none) is success, still
  pending sends it once more (it can't have acted; a late first send makes
  the repeat a 409, never a second answer), settled otherwise or gone (404)
  is a final failure (`requestSettled`: no Retry or resend; × clears it
  locally), and anything else stays
  the failure. A pooled connection the phone's sleep left dead
  fails the first POST with `networkConnectionLost` while the event stream,
  on its own connection, stays up: before this the answer failed outright.
- **Back at once:** after a connection failure, a waiting retry goes again as
  soon as the server answers anything (`ServerContact`: any successful request
  or upload, or the event stream connecting), instead of finishing a backoff
  that started during the drop. Requests, uploads, the outbox, and the event
  stream all wake this way; only a success signals it, and only a connection
  failure's wait listens, so it can't loop. A wait after an HTTP status (a 503, a `Retry-After`) runs its
  course: that server is reachable and asked for time.
- **Offline:** when `NWPathMonitor` reports no path, a failure doesn't count
  against the attempts; the loop waits for a path, still within its window.
  A wait that runs out ends the loop: no attempt, and no reconciling read,
  after the window (the outbox included).
- **Cancellation:** the loop checks `Task.isCancelled` and its sleep throws on
  cancellation, so a cancelled effect stops at once, mid-backoff included.
- **Final error:** the last attempt's `OpenCodeClientError`, with `attempts`
  set and `transport` saying how the connection failed. The message stays
  “Couldn’t reach the OpenCode server”; the voice delegator's tool output adds
  `"attempts": 5` so it can say it already retried.
- **Tests:** without an explicit `NetworkRetry.$policy`, requests made under
  XCTest or Swift Testing are sent once, so a test that reaches the network
  fails fast instead of waiting 15 s.

## Sends ride out outages

A message is what the person asked for, so the outbox doesn't stop after a
request's five attempts. TestFlight 298/299 showed why: a send failed, and
tapping Retry delivered it at once. Every way a send reached `.failed` with
the link merely down for a while:

- **The budget.** The outbox used `.request` (five attempts, 7.5–15 s of
  waits). A Mac waking, a server restarting, or a tunnel re-establishing
  takes longer. A route that blackholes packets cost a 30 s POST timeout
  plus two 10 s reconciling reads per attempt, so the 30 s window allowed
  two attempts in about 100 s.
- **Suspension.** The window ran on a clock that keeps counting while the app
  is suspended. A send made just before leaving the app came back to an
  expired window: the first failure after resuming (the tunnel not yet back)
  ended it, and an offline wait expired the moment the app woke.
- **Socket errors.** After a suspension, URL loading can report a torn-down
  connection as a bare `NSPOSIXErrorDomain` error (53, “Software caused
  connection abort”) instead of `URLError.networkConnectionLost`. Anything
  outside `NSURLErrorDomain` had no transport, so it was permanent: failed on
  the first attempt.
- **Gateways.** A server behind Cloudflare answers 52x/530 while its origin or
  tunnel is down; those were permanent too.
- **A missed reconnect.** A wait listened for the server only once it began,
  so a reconnect during the attempt or its reconciling reads (often the
  case: the event stream reconnects while a stale POST times out) was missed,
  and the send slept up to its full backoff.

Now the outbox runs on `.send`: five minutes of failures, waits at most 15 s,
the window starting over when the app leaves or returns to the foreground
(`RetrySignals` counts both; time suspended doesn't spend it).
Waits after a connection failure end when the server answers, the route
changes, or the app becomes active, and a reconnect seen while the attempt
was out sends it again at once (never twice in a row, so a server that
answers reads while dropping this request can't spin it). A connection that
never left skips the reconciling read. Validation, auth, and server errors
still fail on the first attempt, and Stop and Delete end the retries at any
time. While it retries, nothing on screen says so: the message
looks sent (optimistic, like any send in its first moments) until it's
delivered or the window runs out, when it becomes Couldn’t send with Retry. Composer uploads use `.send` as well, so a send waiting on its upload
doesn't lose it to a short outage. Each decision is logged (`AppLog.send`,
`AppLog.network`).

A model picked since the last send is applied just before the prompt and
rides the same schedule (a refused one fails the send). The steer's
background move is still sent once; its failure never fails the send.

### OC-306: ATS rejected an already-working HTTP origin

TestFlight 341 on an iPhone19,3 running iOS 27.0.1 recorded an immediate
failed send, then a successful manual Retry. Trace
`7B309CB0-447F-4B83-85B0-5180D91BA9DD` and the phone's retained unified log
agree on this sequence (UTC, 2026-10-14):

| Time | Evidence |
| --- | --- |
| 00:52:00.755 | The prompt POST failed in 0.242 ms. CFNetwork logged “Cannot start load … since it does not conform to ATS policy”; the app logged `URLError -1022 (kCFErrorDomainCFNetwork -1022) → not retryable`. |
| 00:52:00.948 | The reconciling message read returned 404. |
| 00:52:00.996 | The outbox logged `failed after 1 attempt in 260 ms: unclassified connection error (permanent)`. |
| 00:52:03.342 | Manual Retry's POST returned 200 in 72 ms, under the same message ID. |

The trace identifies an HTTP CGNAT/Tailscale address, covered by the app's
existing `100.64.0.0/10` exception. Other requests succeeded immediately
before and after the rejection. The evidence establishes the erroneous
permanent classification; it does not explain CFNetwork's intermittent ATS
decision. Its `cache_hit=true` summary also appears on successful network
requests, so it does not establish a response-cache bug.

`ServerContact` now remembers successful HTTP response origins in memory.
`OpenCodeClient.performOnce` uses that evidence when classifying -1022. The
outbox still owns the retry, uses `.once` client calls, and retains its
five-minute window and original message ID. First-time ATS failures and
HTTPS failures stay permanent. The regression test injects the phone's
actual NSError through the live URLSession client and the outbox, checking
that the bubble stays sent while retrying and the server admits it once.
This verifies recovery from the recorded error; a subsequent phone run is
needed to confirm recovery during another spontaneous CFNetwork rejection.

Apple documents that ATS blocks connections that fail its policy, and that
URLSession can follow a server's HTTP redirect after receiving the original
request's response. A -1022 for that follow-up does not prove the original
mutation never arrived. This is why the recovery remains `.interrupted`,
never `.notSent`, even on an already-working origin:
[ATS](https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity),
[HTTP redirects](https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/urlsession(_:task:willperformhttpredirection:newrequest:completionhandler:)).

## No duplicate sends

The V2 server already provides idempotency keys (verified on `origin/v2`,
`packages/core/src/session/session.ts` and `session/inbox.ts`):

- `POST /api/session/{id}/prompt` with a body `id` reconciles before admitting:
  if the inbox or the projected history already holds that message ID for the
  session, it returns the existing item (“first admission wins”). Admission
  runs uninterruptibly, so a client that disconnects mid-request can't leave
  half a message.
- `POST /api/session` with a body `id` returns the existing session.

The server's own tests pin this down (`packages/core/test/session-prompt.test.ts`:
“returns the original recorded message when the ID is retried”, “returns one
recorded message to concurrent exact retries”, “reconciles an exact retry from
the promoted message without admission history”). Reusing an ID across
sessions, or for a different kind of message, is a 409, which the app never
retries.

So every prompt the app sends carries a client-made `msg_` ID, every session it
creates a client-made `ses_` ID (`ServerID.newSessionID()`, now also for
voice, `create_session`, and Siri), and a retry re-sends the same body. Both
take the server's time-sortable shape (`ServerID`, `\.serverID`; ported from
`packages/schema/src/identifier.ts`): 12 hex digits of `ms × 4096 + counter`
then 14 base62 characters, ascending for messages and descending for sessions,
so clients that order by ID text place the phone's messages where they were sent. The
outbox additionally looks for the message by ID (`message`, then `inbox`)
before each retry and before offering Retry, so a send the server admitted
while its response was lost settles as delivered. `NetworkRetryWireTests`
proves it against a scripted server that drops the first response after
admitting: two POSTs with one ID, one message.

## Streams

Both the direct event stream and each shared-window subscriber have bounded
128-event buffers. Every yield checks for overflow: a dropped event ends that
subscriber with `EventStreamOverflow` and logs a count through `AppLog.stream`.
Other windows keep their stream. The existing reconnect loop resubscribes and
reads REST snapshots. Losing the stream abandons an in-flight session refresh
and its delta accumulators, so reconnect cannot join a pre-gap read or replay
old deltas over the authoritative snapshot. Rendered SSE-only rows stay protected
until REST echoes them or the run settles.

The batcher keeps the stream's work to what the app shows: it projects text to
Markdown only for sessions on screen, bounds live tool output, input and metadata as
REST windows do (`OpenCodeToolBounds`, 20,000 characters per string, 100 items per
collection) so a settled read matches the live row, and decodes reasoning frames
without their text, which nothing shows.

Before it overflows, the direct stream sheds load. `EventBatcher` reads the
buffer's free slots from each yield; while half or more of the buffer is waiting
(a reading at most a second old), batches for sessions off screen lose their
`textDelta`, `reasoningDelta` and `toolInputDelta` events, and a batch left empty
isn't sent. Home publishes the open session and every pushed subagent in every
window to `EventStreamFocusClient`, so pressure shedding skips those sessions.
Part ends with their full text, status, requests and settlements always pass through.

For parts tracked from `textStarted` on this connection, every delivered text delta
carries the complete prefix through that delta, including any deltas shed earlier.
This lets a detail open between flush and delivery. Only sessions on screen prepare
Markdown. Off screen, the batcher keeps up to 32 text accumulators and checks the
512 KiB UTF-8 limit on every append, even without pressure. If a part exceeds that
limit, loses its accumulator to eviction, or sheds a delta without a complete prefix,
its text resumes at the authoritative part end. The end releases its tracking entry;
the stream reconnects if a flush leaves more than 1,024 unfinished parts.

Under global delta load 54–68% of batches carry only deltas, so shedding
roughly halves what reaches the main thread. Shed counts log through `AppLog.stream`
when the pressure eases or the buffer still overflows. On iPad the shared-window
hub drains the direct stream at once, so its subscribers' buffers can still
overflow without shedding.

An overflow retries the same address after `RetryPolicy.streamOverflow`'s capped
exponential delay. Receiving `.connected` does not reset this overload backoff;
a connected stream ending without overflow does, and so does an overflow on a
connection that kept up for `HomeConnectionFeature.overflowQuietStretch` (30 s)
after the last overflow's reconnect: that is a new burst, not the old one still
draining. REST replies and network
availability cannot shorten the delay. This bounds reconnect-driven REST reloads
while the consumer remains slow and avoids treating local overload as a failed
server address. Transport failures keep the normal address fallback and wake cues.

`HomeFeature.eventStream` reconnects forever on `RetryPolicy.stream`, resetting
after each connection. For the first 15 s, waits cap at 2 s (1–2 s with equal
jitter after the first retry), which covers a Wi-Fi handoff or a VPN waking;
longer outages double through 4, 8, 16 … s to a five-minute ceiling. A host that
stays unreachable is no longer sent a packet every few seconds: some VPN clients
stall their whole tunnel while packets to a dead peer queue (Tailscale iOS
issue 21773), so a fast loop against one dead address could take every other
address down with it. The backoff starts over at once when a cue wakes the wait
(a reroute or a request reaching the server), when the network path comes back,
and when the app returns or the person taps Try Again (both restart the stream).
Backgrounding cancels a disconnected stream without taking a background hold;
a stream that drops during the background hold isn't retried there either;
becoming active restarts it.
The stream itself is the recovery probe: a server outage leaves
NWPathMonitor satisfied, and ConnectionMonitor probes only while Settings is
visible. The former 15 s cap left an idle open session waiting several seconds
after a six-second outage ended (OC-369; measurements in performance.md).
This keeps one serial retry loop, with no additional probe or snapshot fan-out.
Its wait ends early on a reroute (the path came back,
or traffic moved between Wi-Fi and cellular) or once a request reaches the
server, and it doesn't spin while offline. While connected, a reroute restarts
the stream (`networkRerouted`):
a socket bound to the old interface would otherwise hang until its 90 s idle
timeout. Becoming active restarts it after the background, without a live
stream, or after 20 s with no stream line (`.sceneBecameActive`); Control Center
and system alerts leave a healthy stream alone. A reroute while the app is in the
background stops the stream instead of reconnecting there. Every
connection replays `.connected`, which refreshes the Home snapshot and the open
session from REST, so missed events are recovered and nothing is applied
twice (REST replaces; SSE deltas are keyed by message and part IDs).

Each stream connection has two deadlines (`EventStreamWatchdog`), matching the
V2 server, which sends `server.connected` as soon as the stream opens and a
`: heartbeat` line every 15 s: 4.5 s to receive its first line, and 45 s of
silence (three missed heartbeats) after that. A tunnel or NAT binding that went
away without closing the socket used to leave the read waiting 60–90 s; now the
stream ends as a timeout, logs `sse_watchdog`, and its owner retries. Silence
counts from the last line's arrival, so it ends the stream 45 s after it whatever
came before. The deadlines run on `NetworkRetry.clock`, so tests drive them with a
test clock.

### Which address (`ServerLinkClient`)

A paired server lists several addresses (LAN, tailnet, a tunnel); which one
works depends on where the phone is. Before this, the stream tried them one
after another and the address that last worked became the saved primary, so a
phone paired at home saved its LAN address first. Away from home every REST
request (which only used the primary) and every stream attempt waited out a LAN
address that drops packets, 60–90 s at a time, and Try Again started over on it.
Toggling the VPN cleared it only by tearing down the sockets.

- **Saved order never changes at runtime.** `OpenCodeServer.remember()` keeps
  the address order of an entry already saved under the same addresses; only
  pairing, adding, editing and switching save, and a Home snapshot never does.
  Which address answered lives in memory (`ServerLinkStore`), keyed by
  `persistenceID`, so an entry already saved LAN-first works without pairing again.
- **Race, don't rank.** `probe` sends `GET /api/info` to every address at once
  (`.once`, 3.5 s) and the first verified answer wins; the others are cancelled.
  No route is preferred: at home the LAN answers in milliseconds, away from it the
  tailnet does. Concurrent callers for one server with the same credentials share
  one race, and each applies the winning address to its own copy of the server; a
  caller with other credentials gets a race of its own. A 401 is the error only when
  no address answered.
- **A known address is only a guess.** It's forgotten when a race finds nothing,
  when a request or upload fails to reach it, when the stream drops off it, and on
  a reroute, Try Again or a resyncing return to the app, so the next request races
  instead of following the old address into a dead network. One exception (`requestFailed`): a request that reached
  the address (not `.notSent`) and got no answer doesn't forget it when the event
  stream on that same address delivered a line after the request went. The address
  is up and only that socket wedged, so the retry goes straight back instead of
  waiting a race's round trip first. The second such failure in a row forgets it,
  and so does the stream ending (`noteStreamEnded`, before its owner hears it ended).
  An answer from that server (not an address probe), adopting an address or a race
  settling resets the count. The retry itself is still `NetworkRetry`'s; this only
  decides which address it uses.
- **Verified means this server.** The probe doesn't follow redirects (a captive
  portal) and must decode V2 `/api/info` (`version`, `pid`). With a password, the
  answer proves the responder holds it. Without one, and with several addresses, an
  answer on a local-network address must list one of our addresses off the local
  network (or, with none, another of ours) in its own `urls`
  (`OpenCodeServer.origin`), so another OpenCode server at the same `192.168.1.x`
  address and port on a café's network can't stand in, and a LAN answer that lists
  no addresses doesn't count. An answer on a tailnet or internet address is checked
  against all our addresses when it lists any.
- **Every attempt resolves.** `OpenCodeClient.perform` and uploads ask
  `route(server)` inside each retry attempt (waiting for a race in flight, or
  running one when nothing has answered yet), so an attempt in flight follows the
  server to the address a race found. Images, media, voice requests and the
  Settings probe resolve once (`resolve`). The stream races first on every fresh
  start (launch, reroute, return, Try Again, after a drop) and adopts the address
  it connected through. A probe (`isConnectionProbe`) tests only its own address.
- **Pairing and connecting.** `AppFeature.connect` uses the same race and
  remembers the server in the order it was entered or paired with.

### Starting connections over

URLSession keeps idle sockets for reuse and queues past six per host. After the
phone sleeps or a tunnel restarts, sockets the system didn't close can stay
wedged: every request to that host waits behind them until it times out, which
is why switching the VPN off and on (tearing the tunnel interface down) used to
fix it at once. `ServerLinkClient.resetConnections` does the same on purpose:

- **Fresh pools.** The live `OpenCodeTransport` uses its own sessions (never
  `URLSession.shared`; 12 connections per host) and swaps every pool for a new
  one. Retired pools get `finishTasksAndInvalidate` two seconds later, never
  `invalidateAndCancel`: a cancelled send or form reply reads as cancellation,
  which nothing retries or reconciles. Read a pool where a task is made; don't
  keep one.
- **Addresses raced again.** Whichever address answered before may be on the
  network just left.
- **Reads go again.** An idempotent GET in flight races the request against the
  link changing since before its address was chosen (`OpenCodeClient.untilLinkChanges`):
  fresh pools, or its server moving to another address. It's cancelled and fails as
  `.interrupted`, which its retry loop sends again on the new pool and address. Not
  cut off: POST, PATCH and DELETE (whether they acted would be unknown; their next
  attempt uses the new pool and address), a GET that spends something (pairing's
  `/auth/connect/{code}`), a long poll, and an address probe.
- **The stream goes too.** The event stream ends on a pool reset
  (`PoolResetWatch`) as `.interrupted` and reconnects, since the socket under it
  may be the wedged one. A server moving to another address doesn't end a stream
  that's delivering.
- **When.** A reroute, Try Again, and becoming active after 20 s or more in the
  background, each while Home reduces the action (`startConnectionsOver`), before the
  stream, its race, Home's snapshot or an open screen's resume reads start: their
  effects run after that turn, so none is sent on the old pool only to be interrupted
  into a retry wait. A reroute
  in the background resets too (a call's requests may be running) without
  reconnecting the stream. The store times trips to the background from
  `UIApplication` notifications observed where they're posted, and counts one still
  in progress, since the scene can become active first. Two request timeouts in a
  row on a network that's up reset as well, but only once something has answered on
  the pools in use: an unreachable host would otherwise replace them every two
  requests. Long polls and probes don't count (long polls end by timing out). Resets
  within a second of each other are one (every iPad window reroutes). Each logs
  `pool_reset` with its reason.

### The network path (`NetworkPathMonitor`)

The path snapshot records its status and every available interface. A reroute
is the path coming back, becoming satisfied, or a change in the interface
traffic leaves on by default or in any tunnel (`other`) interface: a
split-tunnel VPN adds `utun*` beside Wi-Fi or cellular without changing the
first interface, so the old first-interface check never saw it come up, go down
or restart on a new `utun`. A physical interface waiting in reserve (cellular
beside Wi-Fi) isn't a reroute. A burst of callbacks settles into one reroute
after 250 ms. `.requiresConnection` (VPN On Demand, a dormant radio) is tried,
not waited on: only `.unsatisfied` is offline. Changes log their kinds and
counts (`AppLog.network`, diagnostics `path_change`), never interface names or
addresses. A voice call's log notes the network from the same monitor
(`VoiceCallLogRecorder`), tunnel included, instead of a monitor of its own.

### What screens show

`HomeConnectionFeature` owns the grace windows (docs/drawer-and-settings.md,
Server Flow): quiet for 2 s (`serverFlow.pill.grace`), then Reconnecting, then Offline after 12 s with two
failed attempts or 4 s without a network path; a 401 at once. Settings ›
Developer › Troubleshooting summarises the last address race (route, time,
addresses tried), the last path change and how often the stream watchdog fired.

A failed initial model catalogue read is retried on reconnect too, independently
of an in-flight transcript refresh. Healthy request contact and foregrounding
also retry a failure that landed after SSE connected; an in-flight read is joined.
The chip keeps its persisted display name
while the read uses the normal `.request` policy; no second retry loop is added.

While the stream stays live, Home also retries a failed snapshot on its own
backoff (`HomeFeature.snapshotRetryDelays`, 1–30 s), since events keep the
drawer right meanwhile. Each try rides the client's `.request`, so this is the
one deliberate outer loop: long-horizon, and bounded per try. Without a live
stream a failed snapshot marks Home disconnected.

Opening an uncached session reads its transcript for the tap
(`CancelID.selectedTranscript`), riding out drops on `.request`. Any other
navigation (New Session, a voice draft, Catch Up, a deletion, another tap)
cancels that read and its retries, and an answer that still arrives belongs
only to the detail the tap opened (`selectedTranscriptFetch`, matched on
`detailGeneration`, which counts every move, since a live call keeps
`navigationID` across moves).

## Voice

- `send_message`, `send_call_log`, `create_session`, and the rest of the
  delegator's tools go through the same client, so a few seconds of dropout
  are ridden out silently inside the tool call; the delegator hears an error
  only once five attempts (or 30 s) are spent. A prompt keeps one message ID
  across attempts.
- A tool call has one latency budget (`RetryBudget`,
  `VoiceDelegatorWorkspace.Latency`), not a full window per step: required
  steps (creating a session, a model the user chose, sending) retry within
  what's left of 30 s; optional enrichment is sent once and given 1.5 s
  (remote search when the drawer already matched, the server's default model,
  a fresh read of a new session), and a call log's upload 4 s before it goes
  inline in the one prompt. A chosen model that can't be set is reported
  (`model_error`), never skipped silently, and nothing is sent to that
  session. The screen's waiting model pick is a required step of
  `send_message`, `send_call_log`, and a Realtime delegation, inside the
  same budget as the prompt it goes with. Moving the call to another session
  reads that session's recent messages for at most 0.6 s, as a call's start
  does, and a newer move cancels the older one's update.
- The delegator's own planning request (`/v1/responses`) is retried on the
  same policy: tools run on the phone after the response, so repeating it
  has no side effects. It now reads HTTP errors instead of parsing them as
  replies.
- Every tool call runs inside one `RetryBudget.scope`: each request made in
  it, required or not, retries within what's left, so a tool with two
  steps (finding a session, then cancelling a queued message) can't take a
  window apiece. The actions a tool sends (opening a session) leave that
  scope (`Send.leavingRetryScope`), so what they start isn't held to a
  budget that belongs to the tool.
- A prompt keeps its ID whatever happens (`sendPromptConfirming`, which
  Realtime's delegations and Siri use too). When its sending ends in doubt
  (on any attempt, the connection broke or timed out after it went out:
  `earlierAttemptMayHaveArrived` keeps that past later attempts that never
  left), it's read back by that ID before it's called a failure; seen, it
  was sent. Unseen, the result says `may_have_arrived` with the ID, so the
  delegator checks before sending it again instead of making a second copy.
  A session `create_session` made stays in its result when its first
  message fails, so it isn't created twice.
- A budget's window is what's left of it when a request's first attempt
  fails, so a slow first attempt counts. `wait_for_session` waits up to
  90 s, so the read after the wait gets a budget of its own.
- A steer's background move (`moveToBackgroundBeforeSteer`) is sent once.
- Waiting for a reply keeps its long horizon (`.sessionWait`): the call's
  `ReplyWatch` (and Realtime's work wait) retries up to 30 times, silently
  (log markers only), before telling the user, and is the only retry layer:
  inside it every read, probe, and `/wait` goes once (`VoiceFeature.ownsRetries`),
  and `/wait` hands a fast failure back after one probe instead of running its
  own 12 passes. A long poll that runs out while the run goes on still re-arms
  inside `/wait`, so work longer than a poll is waited for, not retried.

## Audit

Every network call site, before → after. “Idem.” is whether the server can
take the request twice without a second effect.

| Call site | Route | Idem. | Timeout | Before | After |
| --- | --- | --- | --- | --- | --- |
| Address probe (`health`) | GET `/api/info` | yes | 3.5 s | once, all addresses raced | once (`.once`), all addresses raced at once, first verified answer wins (`ServerLinkClient.probe`); no redirects |
| Pairing | GET `/auth/connect/{code}` | **no** (spends the code) | 15 s | once | once |
| Home snapshot, ancestry, attention, family, models, inbox, shells, session, transcript, message, history, context, export, plugin, session search | GET | yes | 10–60 s | once | `.request` (a failed snapshot with a live stream is tried again on Home's own 1–30 s backoff) |
| Send a prompt (outbox, composer) | POST `/prompt` with `id` | yes (server dedupes) | 30 s | outbox: 1, 2, 4, 8, 15 s, any 5xx and any status-less error | outbox owns retries on `.send`; client calls inside it `.once`; reconcile by ID before each retry unless no connection was made |
| Create a session | POST `/api/session` with `id` | yes | 10 s | outbox: as above; voice/Siri/`create_session`: once, no ID | client-made ID everywhere; `.request` |
| Voice `send_message`, `send_call_log`, Siri | POST `/prompt` with `id` | yes | 30 s | **once** | `.request`, same ID; a prompt that may have arrived (on any attempt) is read back by ID before it's called a failure, and otherwise reported as possibly arrived, with its ID (`sendPromptConfirming`, also Realtime's delegations); Siri's create and send share one 30 s budget |
| Wait for idle | POST `/experimental/session/{id}/wait` | yes (read-only) | 25 s long poll | own loop, fixed 1–16 s | own loop on `.sessionWait` delays; each poll and active probe `.once` (a failed probe ends the wait); under a caller's `.once`, fast failures go back to it after one probe; polls use their own connection pool (not the request session's six connections per host) |
| Reply after settling (voice) | GET `/message` | yes | 10 s | 150/400 ms re-reads for any error | `.request` for drops; quick re-reads only for projection lag |
| Read receipt | POST `/view` | yes (newest watermark) | 10 s | once | `.request` |
| Switch model | POST `/model` | yes (sets a value) | 10 s | once | `.request` |
| Enroll encrypted notification previews | POST `/api/rpc/mobile-notifications/pair` | yes (same callback and public key) | 3 s | once | `.once`, HTTPS only, no redirects; failure never blocks the prompt or sends a plaintext preview |
| Rename to a typed title, notification metadata | PATCH | yes (sets a value) | 10 s | once | `.request` |
| Auto Rename | PATCH `title: ""` | **no** (runs and bills the title model again) | 60 s | once | only if never sent or 408/429/503 |
| Inbox delivery (Send Now, Move to Queue) | PATCH `/inbox/{id}` | **no** (a repeat answers 409) | 10 s | once | only if never sent or 408/429/503; after an ambiguous failure or a 409, the inbox read decides |
| Stop (interrupt, `resume=true`) | POST | no | 10 s | own loop, 0.5–4 s | Stop's own loop on `.request`, client calls `.once`; after an ambiguous failure it reads the session (active, inbox) before trying again, and a failed read waits for the next retry |
| Compact, fork, move to background | POST | no | 10 s | once | `.request`, only if never sent or 408/429/503 |
| Permission reply | POST | no | 10 s | once | as above |
| Form reply | POST `/form/{id}/reply` | **no** (a repeat answers 409) | 10 s | once, plus one resend | only if never sent or 408/429/503; after an ambiguous failure or a 409, the form's state decides: answered with this answer is success, pending resends once, settled otherwise or 404 is final |
| Cancel an inbox item | DELETE `/inbox/{id}` | yes (V2 answers 204 for an item no longer pending) | 10 s | once | `.request` |
| Delete session, stop shell | DELETE | no (a repeat answers 404) | 10 s | once | as above |
| Inbox Sidebar Select: Archive, Delete several (experimental) | PATCH `{archived: true}`, DELETE | as their routes | 10 s | — | each on its route's rules, four at a time, one 30 s `RetryBudget` for the whole action (`InboxSidebarFeature.eachSession`); what failed comes back, counted in the error |
| Cancel form | DELETE `/form/{id}` | **no** (a repeat answers 409) | 10 s | once, plus one resend | as form reply: cancelled with the same reason is success |
| Server Details MCP connect, Retry (experimental) | POST `/api/experimental/mcp/{name}/connect` | **no** (stops then starts the server) | 30 s | — | `.request`, only if never sent or 408/429/503 |
| Server Details MCP disconnect (experimental) | POST `/api/experimental/mcp/{name}/disconnect` | yes (stops if running, sets Off) | 30 s | — | `.request` |
| Server Details sign-in (experimental) | GET `/api/integration/{id}`, POST `…/connect/oauth`, GET or POST `…/{attempt}[/complete]`, DELETE `…/{attempt}` | reads yes; start, complete, cancel **no** | 15–30 s | — | `.request` for reads and unsent writes; the attempt's 2 s polling runs under `.once` |
| Upload | GET `/api/info`, POST `/experimental/fs/write` to a fresh path | yes (same path) | 120 s idle | once | `/api/info` and the write on `.send`; same path each attempt; a success counts as hearing from the server and a connection failure's wait ends when it does |
| Share sheet send (`ShareSender`, the extension's own process) | POST `/api/session` with `id`, GET `/api/info`, POST `/experimental/fs/write`, POST `/prompt` with `id` | yes (client IDs, same upload path) | 20 s (uploads 120 s idle) | none: the extension only saved shares | its own loop (the extension can't link `NetworkRetry`): connection failures and 408/429/502–504/520–530 with 0.5–4 s backoff and `Retry-After`, one 20 s budget for the whole send, the server's other addresses tried once after a connection failure; then Try Again (same IDs) or Send Later, which hands the message to the app's outbox and `.send` under the tried ID |
| Event stream | GET `/api/event` (SSE) | yes | 4.5 s to open, 45 s silent | forever, 1–15 s, fixed per-server jitter | forever on `.stream` (1–2 s, then to 5 min); races the addresses first; reroute and answers wake it and reset the backoff; restart on reroute, return and Try Again; REST resync |
| Shell output polling, watchdog refresh | GET | yes | 10–20 s | next tick | `.request` per read, plus the next tick |
| Voice reply watch (`ReplyWatch`) | via `/wait` | yes | — | 30 attempts, 1–16 s | same, delays from `.sessionWait`; the only retry layer, its reads `.once` |
| Realtime voice's reply wait | via `/wait` | yes | — | 4 / 30 attempts | same, delays from `.request` / `.sessionWait`; the only retry layer, its reads `.once` |
| Voice tool steps | create, model, send, search, call-log upload | as their routes | — | each its own window | one 30 s budget per tool call (`RetryBudget.scope`), every request in it included; optional steps 1.5 s (upload 4 s), sent once |
| A voice steer's background move | POST `/background` | no | 10 s | once in name, but under `.request` (a move that never left was retried for 30 s ahead of the steer) | `.once` |
| Voice delegator planning | POST `api.openai.com/v1/responses` | yes (no side effects) | 60 s | once; HTTP errors parsed as replies | `.request`; HTTP status read |
| Voice call (Realtime WebSocket, GPT-Live WebRTC) | OpenAI | n/a | — | own reconnect: 0.5, 2.5, 6 s; WebRTC reconnects on a path change | unchanged (not the Mac; tuned for call continuity) |
| Agent files, transcript images | GET `/api/fs/read` | yes | default | once; the tap retries | unchanged (user-initiated, visible error) |
| Link previews, site icons, notification relay, trace uploads | third parties | yes | 3–30 s | once | unchanged (best-effort, cached) |

## Timed reads go quiet

Traffic to a tailnet host that isn't answering can stall the whole Tailscale
iOS tunnel for about 100 s, and every new packet renews the stall
(tailscale/tailscale#21773). So reads on a timer run only while they can be
answered and someone is looking:

- An open session's pending-work polls (`CancelID.requests`, `.inbox`) and its
  reconciliation watchdog run only while `SessionFeature.State.pollsServer`:
  Home has heard from the server (`requestsConnectionIsAvailable`), the app
  isn't in the background, and nothing covers the screen (`isPollingPaused`).
  Losing the connection or entering the background cancels them, a read in
  flight included, along with the one-off inbox and request reads and the
  request retry (`quietServerPolling`). Home's event-stream loop is then the
  only thing asking the server. The watchdog used to keep re-reading a running
  session every 3 s through an outage.
- Their cadence follows the session (`pendingWorkPollCadence`,
  `watchdogSeconds`). Polls run every 2 s on a stream not yet proven, 12 s while
  anything is going on (a run here or in the family, a queued message, a
  pending request), and every 60 s once settled on a healthy stream; the
  watchdog waits 20 s on a projecting stream, 3 s for a run it isn't
  projecting, 30 s otherwise, and 120 s once settled on a healthy stream.
  Settled, the stream carries every change these read (`.requestsChanged`,
  the inbox events, content and invalidations), so the slow timers are only a
  net for an event it drops (a `global` request, which `permission.asked` and
  `form.created` skip). A change of cadence (`timedReadCadence`) restarts a
  running poll, which reads at once, and re-arms the watchdog. What decides
  it reaches the session through its reducer, so the watch sees it: Home's
  list read hands each screen its running sessions (`activeSessionsRead`),
  which can be the first sign a subagent runs.
- Each poll loop waits for its own read before its next tick, so a slow
  server is never asked again over a read still out. Live inbox events
  (`inputQueueChanged`, `inputEnqueued`) and Send Now read through their own
  `CancelID.inboxFetch`, each superseding the last; the reducer takes inbox
  answers in any order.
- A covered screen (a subagent pushed over it, its in-app browser, Settings)
  stops its timers: Home sets `isPollingPaused` (`syncPollingPause`) and sends
  `pollingPauseChanged`. A live call on the screen, or an Ask still under way
  in its browser (queued, on its way, or its turn running;
  `browserAskIsLive`), keeps them. Uncovered, the polls start at once; the
  transcript is read once (`.watchdog`) only if the watchdog came due while it
  was covered (`pausedWatchdogDeadline`; what arrives meanwhile moves it, as
  it would the watchdog's), so a look at Settings reads no messages. A
  covered screen still takes live
  events, and reads once on a reconnect, as in the background.
- They start again at once: Home's first snapshot after a reconnect sends
  `requestsConnectionChanged(true)` to the open screen, a draft included (the
  polls, the watchdog, and the request read a failure was owed; a draft's
  session polls once it exists), the stream's `.connected` restarts a settled
  poll (what the stream missed while down is read now), and returning from the
  background restarts them (`resumeServerPolling`). The stream's `.connected`
  and the return's `.resume` read refresh the transcript as before.
- Control Center or a system alert (inactive, never background) changes
  nothing: the screen is hidden (`isHiddenForGlance`), but its reads carry on,
  the open session's first read included, and the return reads nothing again.
  A read accepted meanwhile owes its receipt for the watermark it showed
  (`glanceReceipt`), sent on the return; never a newer one Home's list
  brought, and a read still out sends its own when it lands. Going on into the
  background leaves then (`leaveAfterGlance`).
- In the background, a reconnect (a call keeps the app running) reads pending
  work once so the call hears of a request, and starts no timer.
- A session opened or swapped in while Home is offline or in the background
  starts that way too, inactive scene included (`finishDetailTransition`; a
  pushed subagent copies its parent). Catch Up's next-card preview never
  probes.
- The shell glyph's 1 s size probe (`ShellGlyph`) stops while
  `requestsConnectionIsAvailable` is false and sends each probe `.once`: the
  next tick is its retry. An open shell sheet's poll (`ShellOutputFeature`)
  backs off a failing server through 3, 6, 12 and 24 s to every 30 s, and
  returns to every second once it answers.
- The connection card (`ConnectionMonitor`) keeps one check out at a time; a
  beat due while the last is still unanswered sends nothing and drops, as it
  would have anyway.
- Settings › Voice asks only the connected server for its voice models; the
  other saved servers are asked when Voice Provider, which lists them, opens.

Still unbounded during an outage: Home's event-stream loop (by design, the one
prober) and a voice call's client-tools socket, which redials every 10 s
(`ClientToolsFeature.backoff`) for the whole call, background included.
`SessionFeatureTests+QuietPolling`, `VoiceServerPickerTests`.

## A loop's `.once` stays inside it

Task-locals pass to every task started inside them, and a TCA effect is a
task started inside whatever sent its action. So an action sent from a loop
that owns its retries (`NetworkRetry.policy == .once`) used to start effects
that were also `.once`: none of their requests were retried. Loops that own
their retries run as `Effect.runOwningRetries`, whose `send` leaves the
scope (`NetworkRetry.outsideScope`); so does the delegator's.

## Incident: two `send_message` calls on 2026-10-11 (OC-236)

The call log (`voice-call-b6dce3f8…`, GPT-Live, phone on cellular) has two
`send_message` calls to HOME that failed with “Couldn’t reach the OpenCode
server” in 0.24 s (419.8 s) and 0.26 s (441.5 s), with no `attempts` field,
so each was sent once. That evening Kit's phone was on TestFlight 298/299
(OC-231), both with this policy. What the evidence shows:

- The link to the Mac was dropping, not the Mac: the server ended the
  phone's event stream at 413.8 s (its log: `GET /api/event` 200, fiber
  interrupted, 02:52:40.8Z), WebRTC reported weak audio at 406 s and 444 s,
  and the next `send_message`, at 466 s, went through. Throughout, the
  server answered the call's `/wait` long polls on schedule (each ended by
  the phone's 25 s timeout), so load (average 275–305) made it slow, not
  absent. A slow server fails requests by timeout (10–30 s), never in a
  quarter of a second.
- Neither prompt reached the server: its history has no user message
  between 02:52:47Z and 02:54:17Z (the 466 s send).
- A request that fails without an HTTP status gets “Couldn’t reach the
  OpenCode server” either way. With a `URLError` the policy knows, it
  carries a transport and is retried (0.5–1 s before the second try, so a
  failure can't come back in 0.24 s). With anything else, an error outside
  `NSURLErrorDomain` or a code `TransportFailure` didn't list, it carried
  none, and `retryVerdict` made it permanent at the first attempt. iOS
  hands back a socket it tore down as `NSPOSIXErrorDomain` 53 (“Software
  caused connection abort”) or 54, which is what a cellular or VPN path
  change does to open connections. That's the only route through this
  code that fails a voice prompt once in 0.24 s, and the same signature
  shows in calls on 10-10 (0.12 s, 0.20 s, 0.0 s).
- The classification is fixed with the outbox's own case (OC-231,
  `ios-send-retry-logs`: POSIX, CFNetwork, and underlying errors map to a
  transport), which also logs each failure's domain and code, so the next
  one names itself.
- Ruled out: the server's 5 s keep-alive (`Keep-Alive: timeout=5`)
  closing a pooled connection under a POST. Through a relay that delays the
  server's close by 3 s, URL loading (macOS's, the same CFNetwork) never
  reused a connection the server had idled out, at any delay from 4.7 to
  5.9 s.

## Left for later

- Voice reply watches (`ReplyWatch`, Realtime's work wait) sleep fixed
  `.sessionWait` ceilings and don't wake when the server answers again; the
  event stream's settlement usually reaches them first.

- A global retry budget (token bucket) isn't needed for one client and one
  server with single-layer retries, but would be the next step if the app
  started fanning out reads.
- The server could send SSE `id:` fields and honour `Last-Event-ID`, which
  would let a reconnect resume instead of rehydrating.
- Agent file and image reads could use the policy once their error types move
  onto `OpenCodeClientError`.
