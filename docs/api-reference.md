# API & CLI Reference

## Egg Request Routing

| Request Pattern | Target App | Egg ID | Forwarded Path |
|---|---|---|---|
| `/eggs/<id>` | `default` | `<id>` | `/` |
| `/eggs/<id>/foo?a=1` | `default` | `<id>` | `/foo?a=1` |
| `/apps/<app>/eggs/<id>` | `<app>` | `<id>` | `/` |
| `/apps/<app>/eggs/<id>/foo?a=1` | `<app>` | `<id>` | `/foo?a=1` |
| Any path + `X-Egg-Id: <id>` | `default` (or `X-Egg-App`) | `<id>` | Original target |

- **Valid `<id>`**: 1..64 characters matching `[a-zA-Z0-9_-]`.
- **Valid `<app>`**: 1..32 characters matching `[a-zA-Z0-9_-]`.
- **WebSockets**: Any Egg route with `Upgrade: websocket` is upgraded and tunneled bidirectionally.

---

## Daemon Control API (`/_eggs/*`)

| Method & Path | Description |
|---|---|
| `GET /_eggs/health` | Returns `200 {"ok":true}` |
| `GET /_eggs/stats` | Returns JSON counters including `s3_backups_total`, `peer_forwards_total`, `deploys_total` |
| `GET /_eggs/metrics` | Prometheus text exposition format (`text/plain; version=0.0.4`) |
| `GET /_eggs/list` | Returns `{"eggs":[{app, id, state, port, pid, epoch, in_flight}, ...]}` |
| `POST /_eggs/deploy?app=<name>&entry=<path>` | Registers/updates an app bundle and triggers zero-downtime rolling reload |
| `POST /_eggs/hibernate/<id>` | Gracefully hibernates `<id>` in the `default` app (`409` if busy/transitioning, `404` if not resident) |
| `POST /_eggs/apps/<app>/hibernate/<id>` | Gracefully hibernates `<id>` in `<app>` |
| `POST /_eggs/alarm/<id>?in_ms=<N>` | Schedules an alarm on `<id>` in `default` app after `<N>` ms (default `0`) |
| `POST /_eggs/apps/<app>/alarm/<id>?in_ms=<N>` | Schedules an alarm on `<id>` in `<app>` |
| `DELETE /_eggs/alarm/<id>` | Cancels a pending alarm on `<id>` in `default` app |
| `DELETE /_eggs/apps/<app>/alarm/<id>` | Cancels a pending alarm on `<id>` in `<app>` |

---

## Proxy Status Codes

| Status | Meaning |
|---|---|
| `400 Bad Request` | Malformed HTTP/1.1 head or unexpected EOF in streamed request body |
| `401 Unauthorized` | Missing or invalid `Authorization: Bearer <secret>` when `--admin-token` is set |
| `404 Not Found` | Unknown route, invalid Egg ID, unknown app, or Egg not resident for hibernate |
| `409 Conflict` | Egg is already hatching/hibernating, has in-flight requests, or remote S3 lease conflict (`412`) |
| `413 Payload Too Large` | Request `Content-Length` exceeds `MAX_REQ_BODY_BYTES` (4 MB) or headers exceed forward buffer |
| `431 Request Header Fields Too Large` | Request head exceeds `READ_BUF_SIZE` (32 KB) |
| `502 Bad Gateway` | Upstream `ff` process failed to accept, write, or returned an empty response |
| `503 Service Unavailable` | Egg is currently hibernating (retry shortly), `MAX_EGGS` reached, or `MAX_ALARMS` full |
| `504 Gateway Timeout` | Egg failed to bind its loopback port within `HATCH_TIMEOUT_MS` (5000 ms) |

---

## CLI Flags

| Flag | Default | Description |
|---|---|---|
| `--host <ip>` | `127.0.0.1` | Bind IP address |
| `--port <n>` | `8787` | Listen port |
| `--base-port <n>` | `19000` | Starting loopback port for Egg processes (`base + slot_idx`) |
| `--data-dir <path>` | `.eggs-data` | Root directory for per-egg SQLite databases, leases, and alarms |
| `--entry <path>` | `examples/counter.js` | Entry JS/TS module for the `default` app |
| `--app <name>=<path>` | *(none)* | Register an additional named app (repeatable, up to 16 apps) |
| `--boot-js <path>` | `runtime/egg_boot.js` | Fairyfly bootstrapper script |
| `--ff-bin <path>` | `ff` | Path to the Fairyfly binary |
| `--idle-ms <ms>` | `30000` | Idle hibernation timeout in milliseconds (minimum `100`) |
| `--backup-ms <ms>` | `0` | Periodic S3 WAL checkpoint + snapshot interval in ms (`0` = hibernate-only) |
| `--max-heap <size>` | `32MB` | Per-egg QuickJS heap limit (`--max-heap`) |
| `--max-stack <size>` | `1MB` | Per-egg JS call stack limit (`--max-stack`) |
| `--cpu-budget <ms>` | `500` | Per-egg synchronous JS CPU interrupt budget (`--cpu-budget`) |
| `--max-log-bytes <size>` | `1MB` | Per-egg `console.*` byte cap (`--max-log-bytes`) |
| `--max-connections <n>` | `64` | Per-egg HTTP/WS connection cap (`--max-connections`) |
| `--allow-net <scopes>` | *(none)* | Extra outbound `--allow-net` scopes forwarded to every Egg |
| `--deny-private-net` | `false` | Pass `--deny-private-net` to every Egg (SSRF protection) |
| `--no-sandbox` | `false` | Disable Linux `--simple-sandbox` (Landlock + seccomp-bpf) |
| `--s3-endpoint <url>` | *(none)* | S3/R2 endpoint URL (`http://` or `https://`) |
| `--s3-bucket <name>` | *(none)* | S3/R2 bucket name for snapshots and conditional leases |
| `--s3-region <region>` | `us-east-1` | AWS SigV4 region |
| `--s3-access-key <key>` | *(none)* | S3/R2 access key ID |
| `--s3-secret-key <secret>` | *(none)* | S3/R2 secret access key |
| `--s3-insecure-tls` | `false` | Skip TLS certificate verification for self-signed S3 endpoints |
| `--node-id <id>` | `node-1` | Node identifier recorded in remote leases |
| `--advertise-addr <host:port>` | `<host>:<port>` | Peer-reachable address for cross-node forwarding |
| `--admin-token <secret>` | *(none)* | Require `Authorization: Bearer <secret>` on `/_eggs/*` routes (`/_eggs/health` stays public; max 256 bytes) |
| `-h, --help` | — | Print usage summary |
