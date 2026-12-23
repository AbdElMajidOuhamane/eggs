# API & CLI Reference

This reference describes what the current `eggs` implementation actually does: exact routes, query handling, auth scope, status codes, response shapes, and CLI parsing rules.

## Egg Request Routing

| Request Pattern | Target App | Egg ID | Forwarded Request Target |
|---|---|---|---|
| `/eggs/<id>` | `default` | `<id>` | `/` |
| `/eggs/<id>/foo?a=1` | `default` | `<id>` | `/foo?a=1` |
| `/eggs/<id>?a=1` | `default` | `<id>` | `?a=1` *(no slash is inserted)* |
| `/apps/<app>/eggs/<id>` | `<app>` | `<id>` | `/` |
| `/apps/<app>/eggs/<id>/foo?a=1` | `<app>` | `<id>` | `/foo?a=1` |
| `/apps/<app>/eggs/<id>?a=1` | `<app>` | `<id>` | `?a=1` |
| Any path + `X-Egg-Id: <id>` | `default` or `X-Egg-App` | `<id>` | Original request target (including query) |

Routing & HTTP rules:

- **Valid `<id>`**: 1..64 characters matching `[a-zA-Z0-9_-]`.
- **Valid `<app>`**: 1..32 characters matching `[a-zA-Z0-9_-]`. Path routing does not check that `<app>` is registered until dispatch; unknown apps return `404`.
- **Header routing** (`X-Egg-Id` / optional `X-Egg-App`) is checked only after path routes. If no path route matched, an invalid `X-Egg-Id` value returns `404`; valid path routes ignore the header route.
- **Forwarded headers**:
  - Path routes add `X-Egg-Id: <id>` if the original request did not already contain that header.
  - Non-WebSocket forwards strip `Connection` headers and add `Connection: close`.
  - WebSocket forwards preserve `Connection` and `Upgrade`.
  - Peer forwards keep the original request target and add `X-Eggs-Forwarded: 1`.
- **WebSockets**: detected from `Upgrade: websocket` (case-insensitive value match). `Connection` is not inspected for WebSocket detection.
- **Request bodies**: only `Content-Length` is supported. `Transfer-Encoding: chunked` is rejected with `400`. Bodies are capped at `MAX_REQ_BODY_BYTES` (4 MB); larger `Content-Length` values return `413`.
- **Keep-alive**: direct control/error responses honor HTTP/1.1 keep-alive (or HTTP/1.0 `Connection: keep-alive`) for up to `MAX_KEEP_ALIVE_REQS = 128` requests per socket. Proxied Egg requests are forced to `Connection: close` upstream, `eggs` injects `Connection: close` into the proxied response head if missing, and the client connection closes after upstream EOF; WebSocket tunnels stay open.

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

`GET /_eggs/health`, Egg routes, and unmatched/unknown routes do not require the token. Missing or wrong credentials return `401` with `{"error":"unauthorized"}`. The bearer scheme prefix is case-insensitive; after checking length, token bytes are compared with a constant-time XOR loop.

### Endpoints

| Method & Path | Behavior |
|---|---|
| `GET /_eggs/health` | Returns `200 {"ok":true}`. Route matching ignores the method, so other methods hit the same handler. |
| `GET /_eggs/stats` | Returns JSON counters (any method). |
| `GET /_eggs/metrics` | Returns Prometheus text exposition (`Content-Type: text/plain; version=0.0.4; charset=utf-8`). |
| `GET /_eggs/list` | Returns every non-`free` Egg slot (hatching, warm, or hibernating) as `{"eggs":[...]}`. Response is assembled in a fixed 8 KB buffer. |
| `POST /_eggs/deploy?app=<name>&entry=<path>` | Registers/updates an app and performs a rolling reload. |
| `POST /_eggs/hibernate/<id>` | Requests graceful hibernation of `<id>` in `default`. |
| `POST /_eggs/apps/<app>/hibernate/<id>` | Requests graceful hibernation of `<id>` in `<app>`. |
| `POST /_eggs/alarm/<id>?in_ms=<N>` | Schedules/updates an alarm on `<id>` in `default`. |
| `POST /_eggs/apps/<app>/alarm/<id>?in_ms=<N>` | Schedules/updates an alarm on `<id>` in `<app>`. |
| `DELETE /_eggs/alarm/<id>` | Cancels an alarm for `<id>` in `default`. |
| `DELETE /_eggs/apps/<app>/alarm/<id>` | Cancels an alarm for `<id>` in `<app>`. |

The health, stats, metrics, and list routes do **not** check the HTTP method. Deploy and hibernate require `POST`; alarm routes accept `POST` (set) and `DELETE` (cancel), and other methods fall through to `404`.

#### `GET /_eggs/stats`

Returns all of these fields:

```json
{
  "active_eggs": 0,
  "max_eggs": 128,
  "active_conns": 0,
  "active_alarms": 0,
  "requests_total": 0,
  "spawns_total": 0,
  "hibernations_total": 0,
  "crashes_total": 0,
  "alarms_fired_total": 0,
  "s3_pulls_total": 0,
  "s3_pushes_total": 0,
  "s3_backups_total": 0,
  "peer_forwards_total": 0,
  "deploys_total": 0
}
```

- `requests_total` increments after a request head parses successfully (including auth failures, `404`s, and control requests; parse errors do not increment it).
- `s3_pulls_total` increments when a remote snapshot was found and written locally.
- `s3_pushes_total` increments for each post-hibernate push attempt that reaches the upload call, including failed pushes (and when `egg.db` does not exist locally, since `pushSnapshot` returns silently).
- `s3_backups_total` increments whenever `backupEgg`'s `pushSnapshot` call returns without error (including a silent no-op if `egg.db` does not exist locally).

#### `GET /_eggs/metrics`

Returns these 13 Prometheus metrics:

- Gauges: `eggs_active_eggs`, `eggs_active_conns`, `eggs_active_alarms`
- Counters: `eggs_requests_total`, `eggs_spawns_total`, `eggs_hibernations_total`, `eggs_crashes_total`, `eggs_alarms_fired_total`, `eggs_s3_pulls_total`, `eggs_s3_pushes_total`, `eggs_s3_backups_total`, `eggs_peer_forwards_total`, `eggs_deploys_total`

#### `GET /_eggs/list`

Returns one entry per non-`free` slot:

```json
{
  "eggs": [
    {
      "app": "default",
      "id": "alpha",
      "state": "warm",
      "port": 19000,
      "pid": 12345,
      "epoch": 1,
      "in_flight": 0
    }
  ]
}
```

`state` is one of `hatching`, `warm`, or `hibernating`. `pid`/`port`/`epoch` may be `0` while a hatch is still in progress, and `hibernating` entries remain visible until the process exits and the slot is reaped.

#### `POST /_eggs/deploy`

Query parameters are parsed literally (`app=...&entry=...`) and are **not** URL-decoded.

- `app` defaults to `default`.
- `entry` is required and must be non-empty, shorter than `MAX_PATH_BYTES` (1024), and must exist as seen from the daemon's current working directory.
- `app` must be a valid app name (1..32 chars, `[a-zA-Z0-9_-]`).
- If `app` is unknown, it is registered dynamically until `MAX_APPS` (16 total apps including `default`) is reached.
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

The daemon sends `POST /__eggs/hibernate` to the Egg process; if that TCP request cannot be sent, it sends `SIGTERM` to the process.

#### `POST .../alarm/<id>?in_ms=<N>`

- `in_ms` is optional. Missing, non-numeric, or negative values are treated as `0` (fire immediately).
- Schedules or updates the `(app, id)` entry in the in-memory `AlarmTable` (max 256 active alarms).
- If that Egg currently has a slot with a known egg directory, the daemon also writes `<egg_dir>/alarm.txt`.
- Success: `200 {"ok":true,"app":"<app>","id":"<id>","fire_at_ms":<epoch-ms>}`.
- Errors: `404 {"error":"unknown app"}`, `503 {"error":"alarm table full"}`.

#### `DELETE .../alarm/<id>`

- Cancels the in-memory alarm entry and deletes the resident Egg's `alarm.txt` if it has a known Egg directory.
- Always returns `200` on a known app: `{"ok":true,"canceled":true|false}`. `canceled` reports whether an in-memory table entry existed.
- Unknown app: `404 {"error":"unknown app"}`.

---

## Proxy & Control Status Codes

All error responses are JSON of the form `{"error":"<message>"}`.

| Status | When `eggs` Returns It |
|---|---|
| `400 Bad Request` | Malformed HTTP/1.1 head, chunked `Transfer-Encoding`, unexpected EOF while streaming a request body, or malformed deploy query params |
| `401 Unauthorized` | Missing/invalid `Authorization: Bearer <secret>` on an admin-protected control route when `--admin-token` is set |
| `404 Not Found` | Unknown route, invalid Egg ID/app name, unknown app, Egg not resident for manual hibernate, deploy entry file not found |
| `409 Conflict` | Manual hibernate requested while Egg is hatching/hibernating or has in-flight requests; remote S3 lease conflict or CAS race lost without a reachable peer owner |
| `413 Payload Too Large` | Request `Content-Length` exceeds 4 MB; rewritten request head/body exceeds the 64 KB forward buffer |
| `431 Request Header Fields Too Large` | Request head is still incomplete when the 32 KB read buffer fills |
| `500 Internal Server Error` | Egg hatch failed for a non-lease reason (directory/process/lease/S3 error), invalid loopback address, or fixed response/metrics buffer overflow |
| `502 Bad Gateway` | Peer resolve/socket init failed; upstream connect/socket/init/write/body-write/read failed; Egg crashed during hatch (`egg crashed during hatch`); or upstream returned an empty response |
| `503 Service Unavailable` | Targeted Egg is currently `hibernating` (retry shortly), `MAX_EGGS` capacity reached, alarm table full, or deploy reached `MAX_APPS` |
| `504 Gateway Timeout` | Egg did not bind its loopback port within `HATCH_TIMEOUT_MS` (5000 ms); waiting connections receive `504` |
| `508 Loop Detected` | A request already carrying `X-Eggs-Forwarded: 1` discovers that another node owns the remote lease |

Note: a request to an Egg in `hatching` state waits (up to the hatch timeout) rather than failing immediately. A brief `503` can occur after hibernation is requested while the old process exits and the 100 ms sweep reaps its slot.

---

## CLI Flags (`eggs`)

Value flags accept both `--flag value` and `--flag=value`. Boolean flags must be written exactly as shown (without a value). Unknown flags or missing values print a short `error:` line with a `hint: run 'eggs --help' ...` message, then exit `1`.

| Flag | Default | Parsing / Behavior |
|---|---|---|
| `--host <ip>` | `127.0.0.1` | Bind IP (parsed as an IP address literal) |
| `--port <n>` | `8787` | Listen port, `1..65535` |
| `--base-port <n>` | `19000` | First loopback port for Egg slots (`base + slot_index`); must be non-zero and `base + 128 <= 65535` (max `65407`) |
| `--data-dir <path>` | `.eggs-data` | Root for per-Egg SQLite DBs, leases, and alarm files |
| `--entry <path>` | `examples/counter.js` | Entry module for the `default` app |
| `--app <name>=<path>` | *(none)* | Adds a named app. Repeatable, validates name (1..32 `[a-zA-Z0-9_-]`) and non-empty path, rejects duplicates (including `default`), total apps limited to `MAX_APPS = 16` including `default` — so at most 15 `--app` flags |
| `--boot-js <path>` | `runtime/egg_boot.js` | Bootstrapper script passed to `ff` |
| `--ff-bin <path>` | `ff` | Fairyfly executable |
| `--idle-ms <ms>` | `30000` | Idle hibernation timeout; must be `>= 100` |
| `--backup-ms <ms>` | `0` | Periodic backup interval; must be `>= 0`. Only has effect when S3 is enabled |
| `--max-heap <size>` | `32MB` | Passed through as `--max-heap=<size>` to `ff` |
| `--max-stack <size>` | `1MB` | Passed through as `--max-stack=<size>` to `ff` |
| `--cpu-budget <ms>` | `500` | Passed through as `--cpu-budget=<ms>` to `ff` (0 allowed; no minimum check in `eggs`) |
| `--max-log-bytes <size>` | `1MB` | Passed through as `--max-log-bytes=<size>` to `ff` |
| `--max-connections <n>` | `64` | Passed through as `--max-connections=<n>` to `ff`; must be non-zero |
| `--allow-net <scopes>` | *(none)* | Appended to each Egg's loopback scope as `--allow-net=127.0.0.1:<port>,<scopes>` |
| `--deny-private-net` | `false` | Passes `--deny-private-net` to every Egg process |
| `--no-sandbox` | `false` | Disables passing Linux `--simple-sandbox` (which is enabled by default only on Linux) |
| `--s3-endpoint <url>` | *(none)* | S3/R2 endpoint, must start with `http://` or `https://`; bucket name is always path-style |
| `--s3-bucket <name>` | *(none)* | S3/R2 bucket; both endpoint and bucket are required to enable S3 features |
| `--s3-region <region>` | `us-east-1` | AWS SigV4 region |
| `--s3-access-key <key>` | *(none)* | S3/R2 access key ID (signing requires both access and secret key) |
| `--s3-secret-key <secret>` | *(none)* | S3/R2 secret access key |
| `--s3-insecure-tls` | `false` | Skips CA bundle loading and TLS certificate verification for HTTPS S3 endpoints |
| `--node-id <id>` | `node-1` | Node identifier; valid name, 1..64 chars `[a-zA-Z0-9_-]` |
| `--advertise-addr <host:port>` | `<host>:<port>` | Peer-reachable address stored in remote leases; must be non-empty |
| `--admin-token <secret>` | *(none)* | Requires `Authorization: Bearer <secret>` on protected control routes; length 1..256 |
| `--log-format <mode>` | `auto` | Output format on `stderr`: `auto` (pretty on TTY, JSONL when piped), `pretty`, or `json` |
| `-h, --help` | — | Prints usage and exits immediately (remaining args are ignored) |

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
