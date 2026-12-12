# Phone diagnostics network findings

Measured 2026-09-21 against a 30-message page from the diagnostics implementation session. Credentials were supplied from the service at runtime and are absent from all artifacts.

| Path | Client | HTTP | Encoding | Wire/downloaded | Decoded | Result |
| --- | --- | --- | --- | ---: | ---: | --- |
| `http://127.0.0.1:4096` | `curl --compressed` | 1.1 | gzip | 96,508 B | 324,529 B | compression preserved |
| `http://127.0.0.1:4096` | URLSession, iOS 26.5 simulator | reported by task metrics | gzip | less than decoded (contract assertion) | >300 KB | automatic negotiation and decompression verified |
| `https://<tailnet-host>:4096` | `curl --compressed` | 2 | gzip | 96,508 B | 324,529 B | compression and HTTP/2 preserved through Tailscale Serve |

No explicit `Accept-Encoding` was added: URLSession already negotiated gzip. No connection-cap, connectivity-waiting, or timeout settings changed; measurements did not justify changing the existing shared pool or purposeful endpoint-specific timeouts.

The opt-in live tests require `OPENCODE_LIVE_SERVER`, `OPENCODE_LIVE_PASSWORD`, `OPENCODE_LIVE_SESSION_ID`, and `OPENCODE_LIVE_DIRECTORY`. `liveServerTransferDiagnostics` additionally requires `OPENCODE_LIVE_TRANSFER_TEST=1`.
