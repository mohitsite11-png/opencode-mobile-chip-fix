# `OpenCode/Server`: V2 Server Client, Server Identity & Network Retries

Specs: [docs/network-resilience.md](../../docs/network-resilience.md), [docs/architecture.md](../../docs/architecture.md).

## What lives here

- `OpenCodeClient.swift` (`@Dependency(\.openCodeClient)`, V2 REST & SSE transport, wire models, `EventBatcher`, session family discovery).
- `OpenCodeServer.swift` (`OpenCodeServer` model, `persistenceID`, Basic Auth encoding, custom header resolution, `URLSessionConfiguration` builder — compiled into `OpenCode` and `OpenCodeShare`).
- `NetworkRetry.swift` (`NetworkRetry`, `RetryPolicy`, `RetryBudget`, `TransportFailure`).
- `NetworkPath.swift` (`NetworkPathMonitor` and its split-tunnel-aware `Snapshot`, `NetworkPathClient`, `ServerContact`, `RetrySignals`).
- `ServerLink.swift` (`@Dependency(\.serverLink)`: which of a server's addresses to use now, the single-flight `/api/info` address race, stream activity).
- `OpenCodeTransport.swift` (the rotating `URLSession` pools behind the live client, `RotatingPools`; tests get fixed URLProtocol-backed sessions). Read a pool where the task is made, never keep one: `ServerLinkClient.resetConnections` swaps them.
- `ConnectionDoctor.swift` (`@Dependency(\.connectionDoctor)`: live on-device network, DNS, raw `NWConnection` TCP, and non-destructive `GET /api/info` diagnostics and root-cause classification for pairing and connection failures).
- **Does not belong here:** TCA reducers, SwiftUI views, or Share Extension UI (`System/Share/` and `OpenCodeShare/`).

## Canonical primitives (reuse, don't duplicate)

- **Auth, headers, IDs & reachability:** `OpenCodeServer` owns `authorize(_:)` / `basicAuthorization`, `endpoint(path:query:)`, `candidateURLs`, `machineName(_:)`, and host reachability classification (`HostAddress`, `reachabilityRank` / `ConnectionRoute`). Both `OpenCodeClient`, `ConnectionHealth` (`Settings/`), and `ShareSender` (`System/Share/`) must call these on `OpenCodeServer` — never duplicate header setup, `newSessionID`/`newMessageID` minting, or RFC1918/Tailscale/IPv6 host classification.
- **Retry policy:** Every network call goes through `NetworkRetry.swift` at a single layer. A loop that manages its own retries must wrap inner calls in `NetworkRetry.$policy.withValue(.once)`.
- **Which address:** Resolve a server through `ServerLinkClient` (`route` per attempt for requests, `resolve` for one-shot requests) instead of `server.url`. Never persist the address that answered: saved servers keep the order pairing or the person gave them (`OpenCodeServer.remember` preserves it), and only explicit pairing, adding, editing or switching saves.
- **Byte/event batching:** `EventBatcher` coalesces high-frequency SSE deltas off the reducer's critical path before delivering bounded batches, and under buffer pressure sheds deltas for sessions off screen (`EventStreamFocusClient`, published by Home).

## Invariants & traps

- **Current V2 contract only:** No fallbacks for V1 or legacy routes. Supported endpoints: `/api/info`, `/api/form` (questions are forms), session `/inbox`, experimental `/wait`, `DELETE` to cancel a form, and `opencode pair` codes (`{"code","urls","name"?}` JSON or a single `https` link).
- **REST is authoritative; SSE invalidates and projects:** Keep SSE-only rows that a REST window omits until durable settlement. Never re-append text deltas when reconciling a snapshot, and never turn a failed request snapshot into empty attention state.
- **`location[directory]` fan-out hazard:** Any `location[directory]`-scoped read (including session `permission`/`form` routes) boots that directory's full server service graph and MCP processes. Never fan these reads out across session history; restrict them to `HomeFeature.attentionDirectories`.
- **Idempotency & retry safety:** GET/PUT and V2-idempotent mutations retry after connection failures and 408/429/502/503/504 (plus Cloudflare 520–527/530); non-idempotent requests retry only on `TransportFailure.notSent` or 408/429/503. Always mint client-side IDs for new sessions and prompts before sending. An ambiguous inbox `PATCH` failure must read the inbox; HTTP 409 is never treated as success.
- **Network path:** Only `.unsatisfied` is offline (`.requiresConnection` is tried). A reroute includes a tunnel (`other`) interface appearing, disappearing or moving; don't add VPN-specific checks.
- **Cross-target compilation:** `OpenCodeServer.swift` is compiled into `OpenCodeShare` (`Project.swift`). Keep it `Foundation`-only.
- **`packages/voice-lab` sync:** `packages/voice-lab/src/server/spec.ts` diffs `OpenCodeClient.swift` for voice policy changes.

## Verification

- Unit: `ConnectionDoctorTests`, `ServerLinkTests`, `ServerLinkConnectionTests`, `OpenCodeClientDecodingTests`, `OpenCodeEventDecodingTests`, `OpenCodeClientFamilyTests`, `FamilyDiscoveryBenchmarkTests`, `NetworkRetryTests`, `WireRequestTests`, `LiveServerProbeTests` (`liveServerReadContract()`).
- UI: `NetworkResilienceTests`, `~/bin/mac-sim-lease -- scripts/test-tier.sh smoke`.
