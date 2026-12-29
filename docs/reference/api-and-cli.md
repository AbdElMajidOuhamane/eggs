---
title: API & CLI Reference
description: Exact routing, control API endpoints, status codes, and all eggs CLI flags.
type: reference
---

# API & CLI Reference

This reference describes what the current `eggs` implementation actually does: exact routes, request validation, query handling, auth scope, status codes, response shapes, and CLI parsing rules.

## Egg Request Routing

### HTTP Request Validation

Requests are rejected with `400 {"error":"invalid http request"}` before routing when any of these checks fail:

- **Method**: 1..32 characters, all RFC 7230 token characters (`A-Z`, `a-z`, `0-9`, and `!#$%&'*+-.^_`|~`). Control characters and invalid methods are rejected.
- **Request target**: must be origin-form starting with `/`, containing only printable ASCII `0x21`–`0x7e` (no spaces, control characters, or non-ASCII bytes). Absolute-form targets such as `http://127.0.0.1:8787/_eggs/health` are rejected.
- **Path traversal**: raw or percent-encoded `..` path segments (`..`, `%2e%2e`, `%2E%2e`, etc.), malformed percent escapes (`%zz`, trailing `%`), percent-encoded NUL/control bytes, and paths with more than 256 segments are rejected. The query string is not part of this path-segment check.
- **Version**: must start with `HTTP/1.`.
- **Headers**: names must be valid token characters; values reject control bytes below `0x20` (tab is allowed) and `0x7f`. Duplicate `Content-Length` headers and any `Transfer-Encoding` header are rejected.
- **Request head size**: the complete head must fit in the 32 KB read buffer (`READ_BUF_SIZE`); otherwise `eggs` returns `431 {"error":"headers too large"}`.
- **Request body**: only `Content-Length`-delimited bodies are supported. `Content-Length` above 4 MB (`MAX_REQ_BODY_BYTES`) returns `413 {"error":"request body exceeds max limit"}`.

### Route Table

| Request Pattern | Target App | Egg ID | Forwarded Request Target |
|---|---|---|---|
| `/eggs/<id>` | `default` | `<id>` | `/` |
| `/eggs/<id>/foo?a=1` | `default` | `<id>` | `/foo?a=1` |
| `/eggs/<id>?a=1` | `default` | `<id>` | `/?a=1` *(a `/` is prepended before a query-only target)* |
| `/apps/<app>/eggs/<id>` | `<app>` | `<id>` | `/` |
| `/apps/<app>/eggs/<id>/foo?a=1` | `<app>` | `<id>` | `/foo?a=1` |
| `/apps/<app>/eggs/<id>?a=1` | `<app>` | `<id>` | `/?a=1` |
| Any path + `X-Egg-Id: <id>` | `default` or `X-Egg-App` | `<id>` | Original request target (including query) |

### Routing, Forwarding & HTTP Behavior

- **Valid `<id>`**: 1..64 characters matching `[a-zA-Z0-9_-]`.
- **Valid `<app>`**: 1..32 characters matching `[a-zA-Z0-9_-]`. Path routing does not check that `<app>` is registered until dispatch; unknown apps return `404`.
- **Header routing** (`X-Egg-Id` / optional `X-Egg-App`) is checked only after path routes. If no path route matched, an invalid `X-Egg-Id` value returns `404`; valid path routes ignore the header route.
- **Internal paths are blocked**: any Egg route whose forwarded target normalizes to `/__eggs` or `/__eggs/*` returns `404`. The check runs on the path portion (before `?`), percent-decodes it, collapses repeated leading slashes, and compares `/__eggs` case-insensitively. This blocks `//__eggs/health`, `%5f%5feggs/...`, `%2f__eggs/...`, and `__EGGS/...` variants; malformed percent escapes on an Egg target are also treated as blocked. Clients cannot reach the bootstrapper's internal endpoints through `/eggs/*`, `/apps/*`, or `X-Egg-Id` routing.
- **Forwarded headers**:
  - Path routes strip any client `X-Egg-Id`/`X-Egg-Dir` and set `X-Egg-Id: <id>` (pool isolation mode also sets `X-Egg-Dir: <abs_egg_dir>`).
  - `X-Eggs-Internal-Token` is always stripped from client forwards (both Egg and peer forwards); the daemon uses its own per-process token only for internal calls.
  - `X-Eggs-Forwarded` is stripped from client forwards; peer forwards add `X-Eggs-Forwarded: 1`.
  - Non-WebSocket forwards strip client `Connection` headers and add `Connection: keep-alive` for proxied non-SSE requests, or `Connection: close` for SSE requests.
  - WebSocket forwards preserve `Connection` and `Upgrade`.
  - Peer forwards keep the original request target unchanged.
- **Region affinity**: for a cold Egg (not resident on this node), a valid `X-Egg-Region: <region>` header takes precedence over a `region=<region>` query parameter. If the hint differs from `--region` and matches a `--region-peer` entry, the daemon forwards the request to the Egg's active S3 lease owner first when S3 is enabled and that owner is allowed, otherwise to the configured region peer. Warm local Eggs always serve locally.
- **Peer forwarding safeguards**: before connecting, the target host/port must satisfy `--allow-peer` (if any allowlist is configured, the exact host and port must match an `--allow-peer` entry or a `--region-peer` target). Lease host parsing also rejects control characters, spaces, non-ASCII bytes, `/`, `@`, `?`, `#`, and `\`. After DNS resolution, the peer IP is rejected if it is forbidden: IPv4 `0.0.0.0/8`, `169.254.0.0/16`, `224.0.0.0/3` (224.0.0.0–255.255.255.255); IPv6 `::`, `fe80::/10`, `ff00::/8`, or an IPv4-mapped address whose embedded IPv4 is forbidden. Rejections return `502 {"error":"peer not allowed"}` or `502 {"error":"peer address forbidden"}`.
- **WebSockets**: detected from `Upgrade: websocket` (case-insensitive value match). `Connection` is not inspected for WebSocket detection.
- **SSE**: requests with `Accept` containing `text/event-stream` are marked as SSE candidates; responses with `Content-Type` containing `text/event-stream` are marked as SSE. SSE responses are streamed until close and are never placed in the upstream keep-alive pool.
- **Response framing**: `HEAD` responses, `1xx`, `204`, and `304` responses are treated as having no body (content length forced to `0`). Duplicate `Content-Length` headers or malformed response heads return `502 {"error":"invalid response from egg"}`. A response head that does not fit in the 64 KB write buffer is forwarded with `Connection: close` instead of pooled.
- **Request bodies**: only `Content-Length` is supported. Any `Transfer-Encoding` header is rejected with `400`. Bodies are capped at `MAX_REQ_BODY_BYTES` (4 MB); larger `Content-Length` values return `413`.
- **Keep-alive**: HTTP/1.1 requests (or HTTP/1.0 with `Connection: keep-alive`) may reuse a client socket for up to `MAX_KEEP_ALIVE_REQS = 4096` requests.
  - Direct control/error responses keep the connection alive only when the request parsed successfully, the request body was fully consumed with no unread body bytes, no extra bytes beyond the declared `Content-Length` were buffered (prevents request smuggling), and the reuse count is below the limit. Otherwise (including early `400`/`413`/`431` parse errors) the response carries `Connection: close` and the socket closes.
  - For proxied non-WebSocket/non-SSE requests, `eggs` can pool upstream Egg connections keyed by `(port, epoch)` (up to `MAX_CONNS = 128` idle sockets, 10 s idle expiry) and only reuses upstream sockets when the upstream response is framed by `Content-Length` (not chunked, not SSE, not `101`), is not `Connection: close`, and the Egg slot generation has not changed while the response was in flight. Framed responses keep the client connection alive only when the client request was keep-alive, had no unread body/trailing bytes, and the reuse count is below the limit; when the response head shows the client cannot reuse the connection, `eggs` forces/injects `Connection: close` (and closes at completion if extra trailing bytes show up later). Chunked/SSE/EOF-delimited responses are passed through raw with `Connection: close`; WebSocket tunnels stay open. A stale pooled upstream socket is retried once on a fresh connection when it fails before response bytes are sent and no request body remains.
- **Stalled connections**: the 100 ms sweep shuts down client reads after `HEADER_READ_TIMEOUT_MS` (10 s, both idle and total time from the first request byte; 15 s `KEEP_ALIVE_IDLE_TIMEOUT_MS` for an idle reused keep-alive socket) and shuts down in-progress/upstream/parking/waking/reconnecting operations after `BODY_IO_TIMEOUT_MS` (30 s). Tunnels and fully parked WS/SSE connections are excluded.

---

## Daemon Control API (`/_eggs/*`)

### Authentication

When `--admin-token <secret>` is set, these routes require `Authorization: Bearer <secret>`:

- `/_eggs/stats`
- `/_eggs/metrics`
- `/_eggs/list`
- `/_eggs/deploy`
- `/_eggs/hibernate/*`
- `/_eggs/apps/*/hibernate/*`
- `/_eggs/alarm/*`
- `/_eggs/apps/*/alarm/*`
- `/_eggs/migrate/*`
- `/_eggs/apps/*/migrate/*`

`GET /_eggs/health`, Egg routes, and unmatched/unknown routes do not require the token. Missing or wrong credentials return `401` with `{"error":"unauthorized"}`. The bearer scheme prefix is case-insensitive; after checking length, token bytes are compared with a constant-time XOR loop.

When `--admin-token` is **not** set, **every** protected route above — including read-only `stats`, `metrics`, and `list` — enforces:

- The daemon must be bound to a loopback host (`127.0.0.1`, `localhost`, or `::1`); otherwise the route returns `403 {"error":"admin token required on non-loopback host"}`.
- The request must not contain a non-empty `Origin` header or `Sec-Fetch-Site: cross-site`; otherwise it returns `403 {"error":"cross-origin control request blocked"}`. Any non-empty `Origin` is rejected, not only cross-origin values.

With `--admin-token` set, the token check applies to all protected routes and the `Origin`/`Sec-Fetch-Site` checks are skipped. `GET /_eggs/health`, Egg routes (`/eggs/...`, `/apps/...`, header routing), and unmatched/unknown routes are never protected by `--admin-token`. Internal `/__eggs/*` routes use a separate per-process token and are not reachable through Egg routes.

### Endpoints

| Method & Path | Behavior |
|---|---|
| `GET /_eggs/health` | Returns `200 {"ok":true}`. Route matching ignores the method, so other methods hit the same handler. |
| `GET /_eggs/stats` | Returns JSON counters (any method). See [Stats JSON](observability.md#stats-json-get-_eggsstats). |
| `GET /_eggs/metrics` | Returns Prometheus text exposition (`Content-Type: text/plain; version=0.0.4; charset=utf-8`). See [Prometheus Metrics](observability.md#prometheus-metrics-get-_eggsmetrics). |
| `GET /_eggs/list` | Returns every non-`free` Egg slot (hatching, warm, or hibernating) as `{"eggs":[...]}`. See [Inspecting Live Eggs](observability.md#inspecting-live-eggs-get-_eggslist). |
| `POST /_eggs/deploy?app=<name>&entry=<path>` | Registers/updates an app and performs a rolling reload. |
| `POST /_eggs/hibernate/<id>` | Requests graceful hibernation of `<id>` in `default`. |
| `POST /_eggs/apps/<app>/hibernate/<id>` | Requests graceful hibernation of `<id>` in `<app>`. |
| `POST /_eggs/alarm/<id>?in_ms=<N>` | Schedules/updates an alarm on `<id>` in `default`. |
| `POST /_eggs/apps/<app>/alarm/<id>?in_ms=<N>` | Schedules/updates an alarm on `<id>` in `<app>`. |
| `DELETE /_eggs/alarm/<id>` | Cancels an alarm for `<id>` in `default`. |
| `DELETE /_eggs/apps/<app>/alarm/<id>` | Cancels an alarm for `<id>` in `<app>`. |
| `POST /_eggs/migrate/<id>?to=<addr>&region=<region>` | Flushes and releases `<id>` in `default` for migration to another node/region. |
| `POST /_eggs/apps/<app>/migrate/<id>?to=<addr>&region=<region>` | Same for `<id>` in `<app>`. |

The health, stats, metrics, and list routes do **not** check the HTTP method. Deploy, hibernate, and migrate require `POST`; alarm routes accept `POST` (set) and `DELETE` (cancel), and other methods fall through to `404`.

#### `POST /_eggs/deploy`

Query parameters are parsed literally (`app=...&entry=...`) and are **not** URL-decoded.

- `app` defaults to `default`.
- `entry` is required and must be non-empty, shorter than `MAX_PATH_BYTES` (1024), must consist of printable non-space ASCII bytes (the request line rejects spaces/control/non-ASCII bytes), and must exist as seen from the daemon's current working directory. Query values are not URL-decoded or normalized.
- `app` must be a valid app name (1..32 chars, `[a-zA-Z0-9_-]`).
- If `app` is unknown, it is registered dynamically until `MAX_APPS` (16 total apps including `default`) is reached.
- Standby zygotes and pool-mode workers for that app are invalidated immediately.
- Idle warm Eggs in that app are hibernated immediately; busy warm Eggs get `reload_pending` and hibernate after in-flight requests drain; hatching Eggs get `reload_pending` and hibernate once warm and idle. `free`/`hibernating` slots are left alone.
- Success: `200 {"ok":true,"app":"<app>","entry":"<path>","reloading":<count>}`.
- Errors: `400 {"error":"missing entry query param"}`, `400 {"error":"invalid app name or entry path"}`, `404 {"error":"entry file not found"}`, `503 {"error":"max apps reached"}`.

#### `POST .../hibernate/<id>`

Success responses:

```json
{"ok":true,"app":"default","id":"alpha","state":"hibernating"}
```

Errors:

- `404 {"error":"unknown app"}` if the app is not registered.
- `404 {"error":"egg not found"}` if the Egg is not resident in a non-free slot.
- `409 {"error":"egg is transitioning"}` if its state is `hatching` or `hibernating`.
- `409 {"error":"egg has in-flight requests"}` if its state is `warm` and `in_flight > 0`.

In default process isolation, the daemon sends `POST /__eggs/hibernate` to the Egg process; if that TCP request cannot be sent, it sends `SIGTERM` to the process. In `--isolation=pool`, the worker is asked to hibernate/evict that Egg context and the daemon releases/pushes the Egg's lease and snapshot synchronously.

#### `POST .../alarm/<id>?in_ms=<N>`

- `in_ms` is optional. Missing, non-numeric, or negative values are treated as `0` (fire immediately); values are capped at `MAX_ALARM_DELAY_MS` (365 days).
- Schedules or updates the `(app, id)` entry in the in-memory `AlarmTable` (max 256 active alarms).
- If that Egg currently has a slot with a known egg directory, the daemon also writes `<egg_dir>/alarm.txt`.
- When S3 is enabled, the daemon also writes `PUT /<bucket>/eggs/<app>/<id>/alarm.json` (errors ignored).
- Success: `200 {"ok":true,"app":"<app>","id":"<id>","fire_at_ms":<epoch-ms>}`.
- Errors: `404 {"error":"unknown app"}`, `503 {"error":"alarm table full"}`.

#### `DELETE .../alarm/<id>`

- Cancels the in-memory alarm entry and deletes the resident Egg's `alarm.txt` if it has a known Egg directory.
- When S3 is enabled, deletes `/<bucket>/eggs/<app>/<id>/alarm.json` (errors ignored).
- Always returns `200` on a known app: `{"ok":true,"canceled":true|false}`. `canceled` reports whether an in-memory table entry existed.
- Unknown app: `404 {"error":"unknown app"}`.

#### `POST .../migrate/<id>`

Query parameters are parsed literally: `to=<addr>` (up to 128 characters, currently accepted but not used to initiate an outbound transfer) and `region=<name>` (valid 1..32 char name).

- Requires a known app and a resident Egg in `warm` state with `in_flight == 0`.
- Uses the bounded `MigrationTable` (`MAX_MIGRATIONS = 32`); exhaustion returns `503 {"error":"migration table full"}`.
- Flushes and releases the Egg: closes pooled upstream sockets, requests hibernation (pool mode hibernates the worker context; process mode waits up to ~1 s for exit), then when S3 is enabled pushes the SQLite snapshot and releases the remote lease. The slot is cleared and `hibernations_total` increments. The next request (optionally with `X-Egg-Region`/`region=` matching the target peer) hatches on the target node from shared S3 state.
- Success: `200 {"ok":true,"migrated":true,"app":"<app>","id":"<id>","from_region":"<cfg.region>","to_region":"<region or cfg.region>"}`.
- Errors: `404 {"error":"unknown app"}`, `404 {"error":"egg not found"}`, `409 {"error":"egg is not warm"}`, `409 {"error":"egg has in-flight requests"}`.

---

## Proxy & Control Status Codes

All error responses are JSON of the form `{"error":"<message>"}`.

| Status | When `eggs` Returns It |
|---|---|
| `400 Bad Request` | Malformed HTTP/1.1 head, invalid method/target/header characters, absolute-form target, raw or percent-encoded `..` traversal or malformed percent escape, duplicate `Content-Length`, any `Transfer-Encoding` header, unexpected EOF while streaming a request body, or malformed deploy query params |
| `401 Unauthorized` | Missing/invalid `Authorization: Bearer <secret>` on an admin-protected control route when `--admin-token` is set |
| `403 Forbidden` | Any protected control route (stats, metrics, list, deploy, hibernate, alarm, migrate) without `--admin-token` on a non-loopback bind host, or with any non-empty `Origin` / `Sec-Fetch-Site: cross-site` request |
| `404 Not Found` | Unknown route, invalid Egg ID/app name, unknown app, Egg not resident for manual hibernate/migrate, internal `/__eggs` path (including percent-encoded, case-folded, or repeated-leading-slash variants) via an Egg route, deploy entry file not found |
| `409 Conflict` | Manual hibernate requested while Egg is hatching/hibernating or has in-flight requests; migrate when Egg is not warm or has in-flight requests; remote S3 lease conflict or CAS race lost without a reachable peer owner |
| `413 Payload Too Large` | Request `Content-Length` exceeds 4 MB; rewritten request head/body exceeds the 64 KB forward buffer |
| `431 Request Header Fields Too Large` | Request head is still incomplete when the 32 KB read buffer fills |
| `500 Internal Server Error` | Egg hatch failed for a non-lease/non-quota reason (directory/process/lease/S3 error), invalid loopback address, or fixed response/metrics buffer overflow |
| `502 Bad Gateway` | Peer destination not allowlisted (`peer not allowed`), resolved to a forbidden IP (`peer address forbidden`), or peer resolve/socket init failed; upstream connect/socket/init/write/body-write/read failed; Egg returned an invalid response head; Egg crashed during hatch (`egg crashed during hatch`); an attached process exited (`egg process exited`); empty response from upstream; or a pool worker exited (`pool worker exited`) |
| `503 Service Unavailable` | Targeted Egg is currently `hibernating` (retry shortly), `MAX_EGGS` capacity reached, alarm table full, deploy reached `MAX_APPS`, migration table full, or an Egg was fenced because its S3 lease expired/CAS failed (`egg lease fenced`) |
| `504 Gateway Timeout` | Egg did not become ready within `HATCH_TIMEOUT_MS` (5000 ms); waiting connections receive `504` |
| `507 Insufficient Storage` | Hatching a new Egg in an app would exceed `--max-stored-eggs` (`{"error":"max stored eggs quota exceeded"}`) |
| `508 Loop Detected` | A request already carrying `X-Eggs-Forwarded: 1` discovers that another node owns the remote lease |

Note: a request to an Egg in `hatching` state waits (up to the hatch timeout) rather than failing immediately, unless the slot was freed by a crash/lease fence. A brief `503` can occur after hibernation is requested while the old process exits and the 100 ms sweep reaps its slot.

---

## CLI Flags (`eggs`)

Value flags accept both `--flag value` and `--flag=value`. Boolean flags must be written exactly as shown (without a value). Unknown flags or missing values print a short `error:` line with a `hint: run 'eggs --help' ...` message, then exit `1`.

| Flag | Default | Parsing / Behavior |
|---|---|---|
| `--host <ip>` | `127.0.0.1` | Bind IP (parsed as an IP address literal) |
| `--port <n>` | `8787` | Listen port, `1..65535` |
| `--base-port <n>` | `19000` | First loopback port for Egg slots (`base + slot_index`); must be non-zero and `base + 128 <= 65535` (validation allows up to `65407`). Zygote slots use `base + 128 + slot` (up to 64 slots) and pool worker slots `base + 192 + worker_index` (up to 16 workers); pick a lower base (for example `65300` or less) when using zygote/pool modes so those port ranges also stay ≤ 65535 |
| `--data-dir <path>` | `.eggs-data` | Root for per-Egg SQLite DBs, leases, alarm files, and materialized embedded bootstrappers (`<data_dir>/.runtime/`) |
| `--entry <path>` | `examples/counter.js` | Entry module for the `default` app |
| `--app <name>=<path>` | *(none)* | Adds a named app. Repeatable, validates name (1..32 `[a-zA-Z0-9_-]`) and non-empty path, rejects duplicates (including `default`), total apps limited to `MAX_APPS = 16` including `default` — so at most 15 `--app` flags |
| `--boot-js <path>` | *(embedded)* | Overrides the process/zygote bootstrapper. When omitted, the embedded script is materialized to `<data_dir>/.runtime/egg_boot.js` at startup |
| `--ff-bin <path>` | *(auto-detect `ff`)* | Fairyfly executable. Default resolution tries `PATH`, then the directory of the `eggs` executable, then `~/.local/bin/ff`, and (on standalone `-Dembed-ff` builds) falls back to extracting the embedded `ff` binary into `$HOME/.cache/eggs/ff-<hash16>` (or `<data_dir>/.runtime/ff-<hash16>` when `HOME` is unset/unwritable). Each candidate is checked with `ff --version` (must report `ff <major>.<minor>.<patch>` ≥ `0.6.0`). An explicit `--ff-bin` disables fallback search (including embedded `ff`): a bare name searches only `PATH`, and a value containing `/` is verified directly |
| `--idle-ms <ms>` | `30000` | Idle hibernation timeout; must be `>= 100` |
| `--ws-hibernate-ms <ms>` | `0` | Idle WebSocket/SSE connection hibernation timeout; `>= 0`, `0` disables. Parking waits for the upstream close/completions to drain before entering parked state. Parked SSE streams get `: keepalive` comments every 15 s; parked WebSocket pings are answered locally (pong/keepalive writes are serialized, with one write in flight per connection) |
| `--zygote-pool <n>` | `0` | Pre-warmed standby `ff` zygotes per app (`0..32`; pool holds up to `MAX_ZYGOTES = 64` slots total). Used by default process isolation; standby processes are scoped to the app's eggs directory |
| `--max-active-eggs <n>` | `128` | Maximum warm/hatching Eggs before LRU eviction (`1..128`). When at the limit, a new hatch evicts the least-recently-active warm idle Egg (`in_flight == 0`) |
| `--max-stored-eggs <n>` | `0` | Per-app cap on stored Egg directories (`u32`, `0` = unlimited). Before hatching, the daemon checks whether the Egg directory already exists (existing IDs always allowed) and otherwise counts directories under that app's `eggs/` directory; at/above the cap, new IDs fail the hatch with `507 {"error":"max stored eggs quota exceeded"}`. Applies to process, zygote, and pool hatches; counts leftover directories too and is checked non-atomically |
| `--isolation <mode>` | `process` | `process` (one `ff` per Egg) or `pool` (multiplex eggs across shared worker processes via `runtime/egg_pool_worker.js`) |
| `--pool-workers <n>` | `4` | Worker slots per app target in pool mode (`1..16`; the process-wide pool holds `MAX_POOL_WORKERS = 16` workers) |
| `--pool-boot-js <path>` | *(embedded)* | Overrides the pool-mode worker script. When omitted, the embedded script is materialized to `<data_dir>/.runtime/egg_pool_worker.js` at startup |
| `--backup-ms <ms>` | `0` | Periodic S3 backup interval; must be `>= 0`. Only has effect when S3 is enabled. Ships WAL deltas when a base snapshot epoch is available, otherwise checkpoints and uploads a full `egg.db` snapshot |
| `--max-heap <size>` | `32MB` | Passed through as `--max-heap=<size>` to `ff` |
| `--worker-heap <size>` | *(none)* | Optional `--worker-heap=<size>` passed to `ff` |
| `--max-stack <size>` | `1MB` | Passed through as `--max-stack=<size>` to `ff` |
| `--cpu-budget <ms>` | `500` | Passed through as `--cpu-budget=<ms>` to `ff` (0 allowed; no minimum check in `eggs`) |
| `--wall-timeout <ms>` | `0` | Per-request wall-clock timeout passed as `--wall-timeout=<ms>` only when `> 0`; maximum `3600000` |
| `--max-log-bytes <size>` | `1MB` | Passed through as `--max-log-bytes=<size>` to `ff` |
| `--max-connections <n>` | `64` | Passed through as `--max-connections=<n>` to `ff`; must be non-zero |
| `--allow-net <scopes>` | *(none)* | Appended to each Egg's loopback scope as `--allow-net=127.0.0.1:<port>,<scopes>` |
| `--deny-net <hosts>` | *(none)* | Optional `--deny-net=<hosts>` passed to every Egg/worker process (must be non-empty) |
| `--deny-private-net` | `false` | Passes `--deny-private-net` to every Egg/worker process |
| `--no-sandbox` | `false` | Disables passing Linux `--simple-sandbox` (which is enabled by default only on Linux) |
| `--s3-endpoint <url>` | *(none)* | S3/R2 endpoint, must start with `http://` or `https://`; bucket name is always path-style; connect/send/receive operations time out after `S3_IO_TIMEOUT_SEC` (10 s) |
| `--s3-bucket <name>` | *(none)* | S3/R2 bucket; both endpoint and bucket are required to enable S3 features |
| `--s3-region <region>` | `us-east-1` | AWS SigV4 region |
| `--s3-access-key <key>` | *(none)* | S3/R2 access key ID (signing requires both access and secret key) |
| `--s3-secret-key <secret>` | *(none)* | S3/R2 secret access key |
| `--s3-insecure-tls` | `false` | Skips CA bundle loading and TLS certificate verification for HTTPS S3 endpoints (for self-signed/test endpoints only) |
| `--node-id <id>` | `node-1` | Node identifier; valid name, 1..64 chars `[a-zA-Z0-9_-]`. When S3 is enabled and `--node-id` was not passed explicitly, a random `node-<8 hex chars>` ID is generated at startup for leases and server-emitted events (the startup banner and `daemon_start`/`daemon_stop` use the parsed config value; pass `--node-id` explicitly for them to match) |
| `--region <name>` | `default` | Region label stored in remote leases/alarm objects and used for affinity/migration; valid name 1..32 chars |
| `--region-peer <region>=<host:port>` | *(none)* | Repeatable (max `MAX_REGION_PEERS = 16`), unique valid region names, non-empty host (≤128 chars) and non-zero port. Used for `X-Egg-Region`/`region=` cold-route affinity; these targets are also implicitly allowed by `--allow-peer` |
| `--allow-peer <host:port>` | *(none)* | Repeatable (max `MAX_ALLOWED_PEERS = 16`), exact `host:port` allowlist for peer forwarding (`host` 1..128 chars, `port` non-zero). When set, peer forwards (S3 lease owners or region peers) must match an allowlisted host/port or a `--region-peer` target. Forbidden IP ranges are always rejected regardless |
| `--alarm-scan-ms <ms>` | `5000` | Interval for S3 `ListObjectsV2` remote alarm discovery scan; must be `>= 0`, `0` disables. Only active when S3 is enabled |
| `--advertise-addr <host:port>` | `<host>:<port>` | Peer-reachable address stored in remote leases; must be non-empty |
| `--admin-token <secret>` | *(none)* | Requires `Authorization: Bearer <secret>` on protected control routes (stats, metrics, list, deploy, hibernate, alarm, migrate); length 1..256. `/_eggs/health` stays public. When omitted, all protected routes require a loopback bind host and reject `Origin`/`Sec-Fetch-Site: cross-site` requests |
| `--log-format <mode>` | `auto` | Output format on `stderr`: `auto` (pretty on TTY, JSONL when piped), `pretty`, or `json` |
| `-v, -V, --version` | — | Prints `eggs <version> (<os>-<arch>)` (plus ` +embedded-ff` on standalone builds) and exits immediately (remaining args are ignored) |
| `-h, --help` | — | Prints usage and exits immediately (remaining args are ignored) |

## Version and Startup Checks

- `eggs version` (recognized only as the first argument) and `-v` / `-V` / `--version` print one line to stdout:

  ```text
  eggs 0.1.0 (macos-aarch64)
  ```

  Standalone builds compiled with `-Dembed-ff` append ` +embedded-ff` (for example `eggs 0.1.0 (macos-aarch64) +embedded-ff`). The version comes from `build.zig.zon`; the suffix is `<os>-<arch>` from the Zig build target (for example `linux-x86_64`, `linux-aarch64`, `macos-aarch64`). Trailing arguments are ignored.

- Before the server starts, `eggs` resolves the Fairyfly binary and validates `ff --version`. Without `--ff-bin`, candidates are `ff` on `PATH` (first 256 path entries), next to the `eggs` executable, then `~/.local/bin/ff`. If none of those satisfy `>= 0.6.0` and `eggs` was built with `-Dembed-ff`, it atomically extracts the embedded `ff` binary (`0755`, SHA-256 content-hashed) to `$HOME/.cache/eggs/ff-<hash16>` (falling back to `<data_dir>/.runtime/ff-<hash16>` if `HOME` is unset or unwritable) and probes that. Directories, non-executable files, binaries whose `--version` output (stdout or stderr) does not start with `ff <x.y.z>` (an optional `-suffix`/`+suffix` is allowed), and versions older than `0.6.0` are skipped. Each probe has a 1 s timeout (`PROBE_TIMEOUT_MS`). If a valid candidate is not found, `eggs` prints an `error:` / `hint:` message and exits `1` (`FfNotFound`, `FfNotFairyfly`, or `FfVersionTooOld`). An explicit `--ff-bin` disables fallback search (including embedded `ff`): a bare name searches only `PATH`, and a value containing `/` is verified directly.

- Embedded runtime bootstrappers: if `--boot-js` or `--pool-boot-js` is not explicitly set, `eggs` creates `<data_dir>/.runtime/` and atomically writes the embedded `egg_boot.js` and `egg_pool_worker.js` there on every startup. Any explicit override path is used instead of the materialized script and is resolved relative to the daemon's CWD (or as an absolute path); standby zygotes and pool workers require the file to exist, otherwise they fail closed.

## CLI Flags (`eggs deploy`)

`eggs deploy` is recognized only when the first argument is `deploy`.

| Flag | Default | Parsing / Behavior |
|---|---|---|
| `--target <url>` | `http://127.0.0.1:8787` | Must parse as `http://` or `https://`; `https://` targets are rejected (`use http:// target (or local tunnel)`) |
| `--app <name>` | `default` | App name to deploy (1..32 valid name chars) |
| `--entry <path>` | *(required)* | Entry path sent to the daemon; daemon resolves this path relative to its own CWD |
| `--token <secret>` | *(none)* | Optional Bearer token; length 1..256 |
| `-h, --help` | — | Prints usage and exits |

The deploy CLI sends `POST /_eggs/deploy?app=<app>&entry=<entry> HTTP/1.1` without URL-encoding and parses the HTTP status code numerically. On `200`, it prints `✓ deployed '<app>' → <target>` (not the response body) and exits `0`. On `401`, it prints `✗ deploy failed (401): unauthorized — pass --token <secret>`. On other errors, it prints the status (if any) and trimmed response body, then exits `1`. It only accepts plain `http://` targets.

## CLI Flags (`eggs upgrade`)

`eggs upgrade` is recognized only when the first argument is `upgrade`. It checks GitHub Releases for `AbdElMajidOuhamane/eggs` (override with `EGGS_REPO`), selects the matching asset (`eggs-macos-<arch>`, `eggs-linux-<arch>`, or `eggs-linux-<arch>-epoll` based on the build's `io_uring` setting), verifies `sha256sums.txt` (in constant time), optionally verifies an Ed25519 signature (`sha256sums.txt.sig`), sets mode `0755`, and atomically replaces the executable.

| Flag | Default | Behavior |
|---|---|---|
| `--check` | `false` | Report whether a newer version is available without downloading or replacing |
| `--require-sig` | `false` | Require Ed25519 manifest signature verification (`--pubkey` or `EGGS_RELEASE_PUBKEY`) |
| `--pubkey <64-hex>` | `EGGS_RELEASE_PUBKEY` | 32-byte hex Ed25519 public key used to verify `sha256sums.txt.sig` |
| `-h, --help` | — | Prints usage and exits |

## Related

- [Egg Runtime API](egg-runtime-api.md) — module contract and `req`/`ctx`.
- [Observability Reference](observability.md) — logs, metrics, stats, and live Egg listing.
- [Limits and Defaults](limits-and-defaults.md) — capacity constants and storage layout.
