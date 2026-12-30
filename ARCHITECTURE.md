# `eggs` Architecture

`eggs` is a single-binary Zig + `libxev` stateful actor daemon built for the **Fairyfly (`ff`)** JavaScript/TypeScript runtime. It uses Fairyfly's process-level isolation model without modifying the runtime; `runtime/egg_boot.js` runs inside each `ff` process and adapts `http.serve`, `Database`, `fs`, and WebSockets to the daemon's protocol. An opt-in multiplexed mode (`--isolation=pool`) uses `runtime/egg_pool_worker.js` to share `ff` workers across multiple Eggs. Both bootstrappers are embedded into the binary at build time (`src/lifecycle/runtime_assets.zig`) and materialized into `<data_dir>/.runtime/` at startup unless overridden with `--boot-js` / `--pool-boot-js`. Standalone release builds can also embed the `ff` binary via `-Dembed-ff=<path|auto>`.

---

## 1. Core Capabilities

| Layer | `eggs` Implementation |
|---|---|
| **Language / Event Loop** | **Zig 0.17.1 + `libxev`**: Linux `io_uring` by default (or `epoll` with `-Dio_uring=false`), non-Linux native `libxev` backend (kqueue on macOS) |
| **Unit of Compute** | **Egg** keyed by `(app_name, egg_id)` |
| **Isolation Boundary** | Default **dedicated `ff` OS process** per active Egg slot, running `runtime/egg_boot.js`. Optional `--isolation=pool` multiplexes Eggs across bounded `ff` worker processes (`runtime/egg_pool_worker.js`) with per-Egg `ctx`/SQLite contexts. Optional `--zygote-pool` keeps pre-imported standby `ff` processes per app for fast activation |
| **Runtime Assets & Startup** | Bootstrapper scripts are embedded via `@embedFile` and materialized atomically to `<data_dir>/.runtime/{egg_boot.js,egg_pool_worker.js}` (`--boot-js`/`--pool-boot-js` override). Startup auto-detects `ff` on `PATH`, next to the `eggs` binary, or `~/.local/bin/ff`, validates `ff --version` ≥ `0.6.0` (`MIN_FF_VERSION`), and on standalone builds (`-Dembed-ff`) falls back to atomically extracting the embedded `ff` binary (`0755`, SHA-256 content-hashed) to `$HOME/.cache/eggs/ff-<hash16>` (or `<data_dir>/.runtime/ff-<hash16>` if `HOME` is unset/unwritable). Exits with hints on not-found/invalid/too-old runtimes. `eggs version` / `-v` / `-V` / `--version` print `eggs <version> (<os>-<arch>)` (plus ` +embedded-ff` on standalone builds) from `build.zig.zon`. `eggs upgrade [--check] [--require-sig] [--pubkey <64-hex>]` self-updates from GitHub Releases with constant-time SHA-256 and optional Ed25519 manifest signature verification (`src/core/upgrade.zig`) |
| **Capability Security** | Fairyfly deny-by-default `--allow-read/write/net/env` + resource caps + Linux `--simple-sandbox` (Landlock + seccomp, default on Linux, disabled by `--no-sandbox`). Standby zygotes/pool workers are scoped to the app's eggs directory. Client forwards strip `X-Eggs-Internal-Token`; each process gets a random internal token (constant-time compared). Protected control routes require `--admin-token`, or else a loopback bind host with no `Origin`/cross-site fetch. Strict HTTP request validation (methods/targets/headers, `..` traversal and malformed percent escapes) rejects malformed requests with `400`; internal `/__eggs` paths are blocked after percent-decoding, leading-slash collapsing, and case-folding (`404`). Peer forwarding enforces `--allow-peer` allowlisting and forbidden-IP filtering (`0.0.0.0/8`, `169.254.0.0/16`, `224.0.0.0/3`, `::`, `fe80::/10`, `ff00::/8`, IPv4-mapped). `--max-stored-eggs` bounds stored Egg directories per app (`507` when exceeded) |
| **Orphan Prevention** | `FF_WATCH_PARENT=<eggs_pid>` passed in the child environment |
| **Per-Egg Storage** | Private SQLite database `<egg_dir>/egg.db`, opened with `Database.open` + `PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;`; bootstrapper runs `PRAGMA wal_checkpoint(PASSIVE)` on checkpoint/`ctx.backup()`/`ctx.serialize()` and `PRAGMA wal_checkpoint(TRUNCATE)` + `db.close()` on hibernate |
| **Coordination / Fencing** | Local monotonic epoch `<egg_dir>/lease.txt`; optional remote S3/R2 `lease.json` with `If-None-Match` / `If-Match` CAS, `expires_ms` TTL (60 s, renewed every 20 s), region/address metadata, peer discovery, and lease fencing on TTL expiry or CAS loss |
| **Snapshot & WAL Sync** | S3/R2 path-style HTTP/1.1 & HTTPS with optional AWS SigV4, 10 s connect/send/receive timeouts, ETag validation, bounded `Transfer-Encoding: chunked` decoding (`65,536` max chunks / 32 MB cap), and `128`-header response cap (`MAX_S3_HEADERS`). Objects: `lease.json`, `egg.db` snapshot (32 MB cap), `snapshot.json` (`{"epoch":N}`), `manifest.json`, incremental `wal/<base_epoch>/<seq>.wal` segments with checksum validation, and `alarm.json`. Snapshots write `snapshot.json` and reset the manifest; pulls validate WAL tail (max 128 segments / 32 MB total, manifest epoch must be older than the current lease and not older than `snapshot.json`) |
| **Streaming & WebSockets** | Fixed-buffer HTTP/1.1 streaming (request `Content-Length` ≤ 4 MB, arbitrary response size), upstream keep-alive socket pool (`UpstreamPool`, framed responses), bidirectional raw WebSocket tunnel, and idle WS/SSE hibernation proxy (`--ws-hibernate-ms`) with local WS ping/pong, SSE keepalive comments, and a bounded wake queue |
| **Scheduled Wake-Ups** | SoA `AlarmTable` + `<egg_dir>/alarm.txt`, `ctx.setAlarm(ms)` / `onAlarm(ctx)`, 100 ms sweep, S3 `alarm.json` replication and periodic `ListObjectsV2` discovery |
| **Multi-App & Routing** | `--entry` default app + up to 15 `--app <name>=<path>` flags (`MAX_APPS = 16` total including `default`); region affinity via `X-Egg-Region`/`region=` and `--region-peer`; `--allow-peer` peer destination allowlisting (max 16, region peers implicit); live-migration release endpoint |
| **Scale / Eviction** | `--max-active-eggs` caps warm/hatching Eggs and evicts the least-recently-active idle warm Egg before hatching a new one; `--max-stored-eggs` caps stored Egg directories per app (existing Egg IDs exempt, `507` when full); `--zygote-pool` warms standby processes |

---

## 2. Fairyfly Isolation Model

### Default Process Mode

Each active Egg runs in its own `ff` process. The daemon spawns `ff` with this argv shape (`src/lifecycle/egg_table.zig`):

```text
ff
  --allow-read=<resolved_egg_dir>,<resolved_entry_dir>,<resolved_boot_dir>
  --allow-write=<resolved_egg_dir>
  --allow-net=127.0.0.1:<port>[,<extra --allow-net value>]
  --allow-env=EGG_ID,EGG_PORT,EGG_DB,EGG_ENTRY,EGG_DIR,EGG_INTERNAL_TOKEN
  --max-heap=<cfg.max_heap>
  --max-stack=<cfg.max_stack>
  --cpu-budget=<cfg.cpu_budget_ms>
  --max-log-bytes=<cfg.max_log_bytes>
  --max-connections=<cfg.max_connections>
  [--worker-heap=<cfg.worker_heap>]
  [--wall-timeout=<cfg.wall_timeout_ms>]
  [--deny-net=<cfg.deny_net>]
  [--deny-private-net]
  [--simple-sandbox]   # only if Linux and not --no-sandbox
  <resolved_boot_js>
```

| Mechanism | Behavior |
|---|---|
| `--allow-read` | Only the canonicalized Egg directory, resolved app module directory, and bootstrapper directory |
| `--allow-write` | Only the canonicalized Egg directory (`egg.db`, sidecars, `alarm.txt`, temp files) |
| `--allow-net` | Only the assigned `127.0.0.1:<port>` plus optional `--allow-net` scopes |
| `--deny-net` | Optional `--deny-net=<hosts>` forwarded before `<resolved_boot_js>` |
| `--allow-env` | Only `EGG_ID`, `EGG_PORT`, `EGG_DB`, `EGG_ENTRY`, `EGG_DIR`, `EGG_INTERNAL_TOKEN` are readable via `--allow-env`; the child environment map contains those plus `FF_WATCH_PARENT` and `PATH` (if set on daemon). A random 16-byte hex internal token is generated per Egg process |
| Caps | `--max-heap` (default `32MB`), `--max-stack` (`1MB`), `--cpu-budget` (`500` ms), `--max-log-bytes` (`1MB`), `--max-connections` (`64`), plus optional `--worker-heap` and `--wall-timeout` (only when > 0) |
| `--simple-sandbox` | Passed by default on Linux only; `--no-sandbox` disables it. Never passed on non-Linux |
| `FF_WATCH_PARENT` | Set to daemon PID so Fairyfly's parent watch can terminate the child if `eggs` disappears |
| I/O | `stdin` ignored; `stdout`/`stderr` inherited from daemon |

Path resolution: the entry path and any explicit `--boot-js`/`--pool-boot-js` override use `resolvePath` (`realPathFile` if they exist, otherwise the original relative string). By default `boot_js_path` is the materialized `<data_dir>/.runtime/egg_boot.js` written at startup from the embedded asset; its directory is included in `--allow-read` as `<resolved_boot_dir>`. The Egg directory is kept as `<data_dir>`-prefixed text (potentially relative to the daemon CWD) for direct spawns; zygotes/pool workers use `resolvePathStrict` and canonicalize the app eggs directory.

### Standby Zygotes (`--zygote-pool`)

`ZygotePool` (`src/lifecycle/zygote.zig`) pre-spawns standby `ff` processes per app, up to `--zygote-pool <n>` per app (`0..32`; `MAX_ZYGOTES = 64` static slots total). Slots use ports `base_egg_port + MAX_EGGS + slot_idx` (`base + 128 + idx`).

- Spawn argv/env: `--allow-env=EGG_STANDBY,EGG_PORT,EGG_ENTRY,EGG_INTERNAL_TOKEN,FF_READY_FD,FF_WATCH_PARENT`; env contains those plus `PATH` if set. `--allow-read`/`--allow-write` cover the **app's eggs directory** (`<data_dir>/eggs` for `default`, `<data_dir>/apps/<app>/eggs` otherwise), not a single Egg directory, because the standby process can be activated for any Egg in that app.
- A pipe write end is passed as `FF_READY_FD`; `runtime/egg_boot.js` writes `ready\n` to `/dev/fd/<FF_READY_FD>` after importing the module and configuring `http.serve`. `pollReady` accepts the pipe signal or falls back to a token-authenticated `/__eggs/health` probe; startup exceeding `HATCH_TIMEOUT_MS` kills/clears the slot.
- On hatch, `claimReady(app_i)` hands the process to `EggTable.activateFromZygote`: it prepares the Egg dir, performs S3 lease/pull, throws away the old port assignment, sends `POST /__eggs/activate` with `{"id","db","dir"}` and the internal token, writes the local lease, increments `zygote_claims_total`, logs `egg_zygote_claim`, and marks the Egg warm. The bootstrapper validates the activation paths and opens the Egg DB.
- Deploy invalidates all standby zygotes for that app (`invalidateApp`). Claiming is used in default `process` isolation; in `pool` isolation `hatchInPool` is used instead (standby zygote maintenance still runs if both flags are set).

### Pool Isolation Mode (`--isolation=pool`)

`WorkerPool` (`src/lifecycle/worker_pool.zig`) maps Eggs deterministically to shared `ff` workers running `egg_pool_worker.js` (`--pool-boot-js`, default: the embedded script materialized to `<data_dir>/.runtime/egg_pool_worker.js`).

- `selectWorker(app_i, egg_id, pool_workers)` uses FNV-1a over `app_i` and the Egg ID modulo `--pool-workers` (`1..16`). `MAX_POOL_WORKERS = 16` process slots exist process-wide; each records `(app_idx, worker_slot)`.
- Worker ports are `base_egg_port + MAX_EGGS + 64 + idx` (`base + 192 + worker_index`).
- Worker argv uses `--allow-read=<app_eggs_abs>,<entry_dir>,<boot_dir>`, `--allow-write=<app_eggs_abs>`, `--allow-net=127.0.0.1:<worker_port>[,<extra>]`, `--allow-env=EGG_PORT,EGG_ENTRY,EGG_DIR,EGG_INTERNAL_TOKEN,FF_WATCH_PARENT`, common caps/sandbox flags, and `<pool_boot_js>`; env adds `PATH` if set.
- Eggs keep their own EggTable slot, local lease, S3 lease/snapshot, alarms, `in_flight`, and eviction behavior. Forwarded requests add `X-Egg-Dir: <abs_egg_dir>` alongside `X-Egg-Id`.
- The worker imports the app module once and keeps a `Map` of up to `MAX_CONTEXTS = 64` Egg contexts in LRU order. Contexts own a `Database` and `ctx`; evicting the oldest closes its DB with `PRAGMA wal_checkpoint(TRUNCATE)` (without calling `onHibernate`). Module-level state is shared between Eggs in the same worker, and WebSocket handler wiring is not configured by the pool worker.
- Hibernation in pool mode: `hibernateEggSlot` sends `/__eggs/hibernate?id=<id>` with `X-Egg-Dir` and releases the local lease. When S3 is enabled with `S3WorkerPool` active, it transitions the slot to `hibernating` and submits an async `.hibernate_push` job (uploading `egg.db` and releasing `lease.json`), clearing the slot once the worker completes; without S3 (or if submission falls back synchronously), it increments `hibernations_total` and clears the slot immediately. The worker process stays alive for other Eggs. Worker death is reaped and fails affected connections with `502 "pool worker exited"`, increments crashes, and clears slots.

### Deploy Invalidation

`POST /_eggs/deploy` invalidates the target app's standby zygotes and pool workers before rolling existing Egg slots, so subsequent requests use the new entry path.

---

## 3. Data-Oriented Design & Memory Discipline

1. **Fixed-Capacity Slot/Pools (`src/core/pool.zig`, `src/net/upstream_pool.zig`)**
   - `StaticSlotPool(N)` uses a `[N]u16` free stack (`free_len`) and an `[N / 64]u64` ownership bitset (`in_use_count`).
   - `acquire`/`release` are O(1); `release` is LIFO. Assertions enforce `free_len + in_use_count == N`, no double-free, and in-bounds access. Compile-time asserts require `N > 0`, `N % 64 == 0`, and `N < maxInt(u16)`.
   - Used for Egg slots (`MAX_EGGS = 128`), connection slots (`MAX_CONNS = 128`), and zygote slots (`MAX_ZYGOTES = 64`).
   - `UpstreamPool` is a fixed `[MAX_CONNS]` SoA array of idle keep-alive sockets keyed by `(port, epoch)` with idle timestamps and hit/miss counters; `PeerPool` (`src/net/upstream_pool.zig`) is a fixed `[MAX_CONNS]` SoA pool keyed by exact `IpAddress` for keep-alive cross-node HTTP forwarding (`buildPeerForwardRequestMode`). All listen, client, upstream, peer-forward, reconnect, and S3 TCP sockets set `TCP_NODELAY`.
   - `S3WorkerPool` (`src/storage/s3_worker.zig`) uses fixed power-of-two `RingQueue` buffers (`MAX_S3_JOBS = 64`, `MAX_S3_DONE = 128`, `S3_WORKER_THREADS = 4`, `in_flight` backpressure rejecting submits when `in_flight >= MAX_S3_JOBS`) with self-contained fixed-size job/result structs and `xev.Async` wakeup (`onS3Wake`).
   - `HibernatedConnQueue` is a fixed 16 KB ring buffer holding up to 16 WS frames per parked connection.
2. **Compile-Time Caps (`src/core/config.zig`)**
   - `MAX_EGGS = 128`, `MAX_CONNS = 128`, `MAX_APPS = 16`, `MAX_REGION_PEERS = 16`, `MAX_ALLOWED_PEERS = 16`, `MAX_WAL_SEGMENTS = 128`, `MAX_ALARMS = 256`, `MAX_EGG_ID_LEN = 64`, `MAX_APP_NAME_LEN = 32`.
   - `READ_BUF_SIZE = 32768`, `WRITE_BUF_SIZE = 65536`, `MAX_REQ_BODY_BYTES = 4 * 1024 * 1024`, `MAX_SNAPSHOT_BYTES = 32 * 1024 * 1024`, `MAX_PATH_BYTES = 1024`, `MAX_ADMIN_TOKEN_LEN = 256`, `MAX_KEEP_ALIVE_REQS = 4096`, `MAX_ALARM_DELAY_MS = 365 d`.
   - Other modules define `MAX_ZYGOTES = 64` (`zygote.zig`), `MAX_POOL_WORKERS = 16` (`worker_pool.zig`), `MAX_MIGRATIONS = 32` (`migration.zig`), `MAX_WAKE_QUEUE_BYTES = 16384` / `MAX_WAKE_QUEUE_FRAMES = 16` (`ws_sse.zig`), `MAX_WAL_FRAMES = 4096` (`wal.zig`), and `MAX_ETAG_LEN = 128` (`s3.zig`). Request validation in `http.zig` caps paths at 256 segments.
   - Timers/timeouts: `SWEEP_INTERVAL_MS = 100` (idle hibernation, backups, alarms, remote alarm scan, WS/SSE hibernation, lease renew, stalled-conn checks), `HATCH_PROBE_INTERVAL_MS = 1` (dedicated `hatch_timer`, active only while an Egg is hatching), `HATCH_TIMEOUT_MS = 5000`, `HIBERNATE_GRACE_MS = 2000`, `HEADER_READ_TIMEOUT_MS = 10000`, `BODY_IO_TIMEOUT_MS = 30000`, `KEEP_ALIVE_IDLE_TIMEOUT_MS = 15000`, `UPSTREAM_POOL_IDLE_MS = 10000`, `S3_IO_TIMEOUT_SEC = 10`, `INTERNAL_IO_TIMEOUT_SEC = 2`, `LEASE_TTL_MS = 60000`, `LEASE_RENEW_MS = 20000`, `WS_HIBERNATE_KEEPALIVE_MS = 15000`.
3. **Struct-of-Arrays (SoA) Tables**
   - `src/lifecycle/egg_table.zig`: hot columns `states`, `app_idx`, `ports`, `in_flight`, `pids`, `last_active_ms`, `hatch_started_ms`, `hibernate_started_ms`, `last_backup_ms`, `last_lease_renew_ms`, `lease_expires_wall_ms`, `snapshot_base_epoch`, `wal_seq`, `wal_offset`, `reload_pending`, `epochs`, `slot_gen`, `s3_synced`; cold columns `ids`, `egg_dirs`, `etags`, `internal_tokens`; plus `StaticSlotPool(MAX_EGGS)` and counters. `slot_gen` increments on every slot allocation so stale connections, keep-alive sockets, and async S3 completions cannot reference a reused slot.
   - `src/lifecycle/alarm.zig`: hot columns `active`, `app_idx`, `fire_at_ms`; cold columns `ids`; `active_count`, `fired_total`.
   - `src/net/upstream_pool.zig`: `UpstreamPool` (`in_use`, `ports`, `epochs`, `fds`, `idle_since_ms`) and `PeerPool` (`in_use`, `addrs`, `fds`, `idle_since_ms`); counters.
   - `src/storage/s3.zig`: `resolveHostPort` provides IP-literal fast-path parsing plus bounded `getaddrinfo` DNS resolution (`MAX_DNS_HOST_LEN = 253`, `MAX_DNS_RESULTS = 32`) shared by S3 requests, peer forwarding, and `eggs deploy`.
   - `src/storage/s3_worker.zig`: `submit_q` (`RingQueue(S3Job, MAX_S3_JOBS)`), `done_q` (`RingQueue(S3Result, MAX_S3_DONE)`), `in_flight`, `alarm_scan_items[MAX_SCANNED_ALARMS]`, and 4 worker threads.
   - `src/lifecycle/zygote.zig`: `states`, `app_idx`, `ports`, `pids`, `ready_fds`, `started_ms`, `tokens`; counters.
   - `src/lifecycle/worker_pool.zig`: `states`, `app_idx`, `worker_slot`, `ports`, `pids`, `started_ms`, `tokens`.
   - `src/net/migration.zig`: `states`, `app_idx`, `ids`, `id_lens`, `started_ms`; counters.
4. **Buffers & Allocation**
   - `Server` owns a `[MAX_CONNS]Conn` array plus `conn_pool`, `conn_states`, `conn_last_io_ms`; each `Conn` preallocates a 32 KB `read_buf`, 64 KB `write_buf`, a 16 KB `wake_queue` ring buffer, and `xev.Completion` fields (`comp`, `up_comp`, `close_client_comp`, `close_upstream_comp`).
   - HTTP parsing/rewriting, body streaming, response framing/streaming, WebSocket tunneling/parking, and WS frame parsing use those fixed buffers with no heap allocation on the proxy hot path. Allocations still occur for `Server` itself, per-hatch `Environ.Map`, S3 request/response/TLS buffers, remote snapshot/WAL bodies, and fixed storage for dynamic deploy names/entries lives in the `Server`.

---

## 4. `libxev` Event Loop, HTTP Streaming, Keep-Alive & WS/SSE Hibernation

All networking and lifecycle orchestration run on a single-threaded `xev.Loop` (`src/net/server.zig`).

### Backend Selection (`src/core/xev.zig`)

- Build option `-Dio_uring=<bool>` (default `true`) is injected as module `eggcfg.io_uring`.
- Linux + `io_uring=true` → `libxev.IO_Uring`; Linux + `io_uring=false` → `libxev.Epoll`; non-Linux → the `libxev` module's native backend.
- `Server.create` fails with `IoBackendUnavailable` if `io_uring` is selected and `xev.available()` is false (no automatic epoll fallback).

### Connection State Machine (`ConnState`)

`ConnState` has 16 byte-sized states: `free`, `reading_client`, `waiting_hatch`, `connecting_upstream`, `writing_upstream`, `streaming_req_body`, `writing_req_body`, `reading_upstream`, `writing_client`, `tunneling`, `closing`, `parked_ws_sse`, `waking_ws_sse`, `reconnecting_ws_sse`, `draining_ws_sse_wake`, `parking_ws_sse`. `Conn` also tracks `egg_gen` (slot generation), `has_parsed`, `direct_keep_alive`, `header_start_ms`, `park_closing_upstream`, `park_wake_pending`, `pong_in_flight`, dedicated `pong_comp`/`pong_buf` (132 bytes) for serialized parked pong/keepalive writes, and the existing read/write/wake buffers.

```text
free ──▶ reading_client
            ├──(control / error direct response)──▶ writing_client
            │       ├──(keep-alive and count < 4096)──▶ reading_client
            │       └─────────────────────────────────▶ closing ──▶ free
            └──(/eggs or /apps egg route)
                  ├──(hatching)──▶ waiting_hatch ──(warm)──▶ connecting_upstream
                  ├──(warm)────────────────────────────────▶ connecting_upstream
                  └──(hibernating)──▶ direct 503 ──▶ writing_client
connecting_upstream ──▶ writing_upstream
                           ├──(is_websocket)──▶ tunneling (raw bidirectional) ──▶ closing
                           ├──(req_body_remaining > 0)──▶ streaming_req_body ⇄ writing_req_body ──▶ reading_upstream
                           └──(no remaining body)──────────────────────────────────────────────▶ reading_upstream
reading_upstream ──▶ writing_client ──(framed Content-Length complete)──▶ upstream into pool,
                                       │                                    client keep-alive reuse or close
                                       └──(upstream EOF)──▶ closing ──▶ free

tunneling / reading_upstream(SSE) ──(ws_hibernate_idle_ms idle)──▶ parking_ws_sse
parking_ws_sse ──(upstream closed, active comps drained)──▶ parked_ws_sse
parked_ws_sse ──(WS data frame / SSE egg wake)──▶ waking_ws_sse ──▶ reconnecting_ws_sse
reconnecting_ws_sse ──(101 / 200)──▶ draining_ws_sse_wake ──▶ tunneling / reading_upstream
```

### Forwarding, Routing & Rewriting (`src/net/http.zig`)

- `parseRequest` validates the request line strictly: method must be 1..32 RFC 7230 token chars; target must be origin-form starting `/` with bytes `0x21`–`0x7e`, at most 256 path segments, no raw/percent-encoded `..` segments, no malformed `%` escapes, and no percent-decoded NUL/control bytes; version must start with `HTTP/1.`. It scans headers case-insensitively (valid token names, no control values except tab), extracts `Content-Length`, `Connection`, `Upgrade`, `Accept` (`wants_sse`), `Origin`, `Sec-Fetch-Site`, `Authorization`, `X-Egg-Id`, `X-Egg-App`, `X-Eggs-Forwarded`, `X-Egg-Region`, and rejects malformed request lines/headers, duplicate `Content-Length`, and any `Transfer-Encoding` (`400`); rejects `Content-Length > 4 MB` (`413`), and decides `keep_alive` (default true only for exact `HTTP/1.1`; `Connection: close`/`keep-alive` overrides).
- `matchRoute` checks `/_eggs/*` control routes, then `/apps/<app>/eggs/<id>`, then `/eggs/<id>`, then the `X-Egg-Id` header route. Path routes strip everything up to and including `<id>` as the forwarded target; if nothing remains the target is `/`, and a query-only target gets a leading `/` prepended in the rewritten request line. `isInternalPath` percent-decodes the path (malformed escapes count as internal), collapses repeated leading slashes, compares `/__eggs` case-insensitively, and matches `/__eggs` or `/__eggs/*`; any matching Egg route returns `not_found` (404).
- `buildRewriteRequest` writes the rewritten request head into `write_buf`, copies original headers (skipping `Connection` for non-WebSockets, always skipping `X-Eggs-Forwarded` and `X-Eggs-Internal-Token`, and skipping `X-Egg-Id`/`X-Egg-Dir` for path routes), adds `X-Egg-Id` (and `X-Egg-Dir` in pool mode) for path routes, adds `X-Eggs-Forwarded: 1` for peer forwards, adds `Connection: keep-alive` or `Connection: close` for non-WebSockets, and appends any body bytes already in the read buffer.
- Request body bytes still unread are streamed in ≤32 KB chunks (`streaming_req_body` ↔ `writing_req_body`) using `read_buf`. Unexpected EOF returns `400`.
- Region affinity: when a cold Egg route is not forwarded and carries a valid `X-Egg-Region` (or `region=` query) that differs from `cfg.region` and maps to `--region-peer`, the daemon forwards to the S3 lease owner (if allowed by `--allow-peer`) or the configured region peer instead of allocating locally.
- Internal control auth: `routeRequiresAuth` covers stats, metrics, list, deploy, hibernate, alarm, and migrate. With `--admin-token`, those routes require the bearer token (`401` on failure). Without `--admin-token`, **all** of those routes (including read-only stats/metrics/list) reject non-loopback binds and any non-empty `Origin` / `Sec-Fetch-Site: cross-site` request with `403`. `/__eggs/health`, Egg routes, and unmatched routes remain public.
- Quota: `handleEggRoute` maps hatch error `StorageQuotaExceeded` (from `lease.checkStorageQuota` during process/zygote/pool hatch) to `507 {"error":"max stored eggs quota exceeded"}`; existing Egg directories bypass the quota check.

### Response Framing, Upstream Keep-Alive Pool

- `parseResponseHead` (`src/net/http.zig`) parses HTTP/1.x status, `Content-Length`, `Transfer-Encoding` (chunked), `Connection` close/keep-alive, and SSE (`Content-Type` contains `text/event-stream`); duplicate `Content-Length` or malformed heads are invalid (`502`).
- Upstream responses are read into `write_buf` (≤64 KB chunks) and streamed to the client. If the response is not chunked, not SSE, not `101`, and has `Content-Length`, `eggs` tracks exact remaining body bytes (`resp_framed`); once complete, it releases the upstream socket into the pool only if `upstream_keep_alive`, the connection's `egg_gen` still matches the live slot generation, and the slot is still `warm`. Client keep-alive reuse on framed responses also requires `parsed.keep_alive`, response not `Connection: close`, `keep_alive_count < MAX_KEEP_ALIVE_REQS = 4096`, no remaining request body, and no buffered bytes beyond `header_end + body_in_head`. Otherwise `http.injectConnectionClose` rewrites/inserts `Connection: close` and the connection closes after upstream EOF. Total response size is unbounded; only the chunk buffer is fixed. Invalid or empty upstream responses return `502` unless a stale pooled socket can be retried.
- Direct responses (`sendText`) only keep the connection alive when `canReuseAfterDirectResponse` holds: request parsed, no upstream, request keep-alive, reuse count below limit, no unread body (`req_body_remaining == 0`), and `read_len == header_end + content_length` (no trailing/pipelined bytes); early parse errors (`400`/`413`/`431`) have `has_parsed == false` and therefore always close with `Connection: close`.
- Upstream keep-alive requests (`!is_websocket && !wants_sse`) first try `UpstreamPool.acquire(port, epoch)`; hits/misses are counted. If a reused socket fails before any response bytes are sent and there is no remaining request body (`retryStalePooledUpstream`), `eggs` discards it, opens a fresh connection to the same Egg port, and re-sends the request head. `release` stores the socket keyed by `(port, epoch)`; `closeForPort` purges sockets on hibernation, fencing, migration, worker death, and teardown; `sweepExpired` closes sockets idle ≥ 10 s (`UPSTREAM_POOL_IDLE_MS`).
- `sweepStalledConns` enforces read/IO timeouts: `reading_client` uses `KEEP_ALIVE_IDLE_TIMEOUT_MS` (15 s) for reused idle sockets or `HEADER_READ_TIMEOUT_MS` (10 s idle or total from `header_start_ms`), forwarding/body/response plus `parking_ws_sse`/`waking_ws_sse`/`reconnecting_ws_sse`/`draining_ws_sse_wake` states use `BODY_IO_TIMEOUT_MS` (30 s); expired sockets are shut down. Fully parked and tunneling states are excluded. Sockets also shut down when `closing`.

### WebSocket Tunneling & WS/SSE Hibernation

- WebSocket forwarding enters `tunneling` immediately after the upstream request head is written. Two concurrent read completions (`conn.comp` client→upstream, `conn.up_comp` upstream→client) copy raw bytes through `read_buf`/`write_buf`; each direction updates `conn_last_io_ms` and the Egg's `last_active_ms`. Either side closing/erroring closes both sockets.
- With `--ws-hibernate-ms > 0`, the sweep parks:
  - `tunneling` connections idle ≥ threshold, and
  - `reading_upstream` connections where `is_sse` and a response has been sent, idle ≥ threshold.
- `parkWsSseConn` first enters `parking_ws_sse` (`park_closing_upstream = true`), records parked app/id/path, shuts down/closes the upstream socket, releases the Egg reference (`in_flight` drops, enabling idle hibernation), and keeps the client socket open. `tryFinishParking` waits for the upstream close completion and any active read/write completions to drain before transitioning to `parked_ws_sse`; a data frame arriving during parking sets `park_wake_pending` and wakes after parking finishes.
  - **Parked WebSocket**: daemon parses client frames with `ws_sse.parseFrameHeader`. `ping` gets a locally built unmasked `pong` with the same payload (does not wake the Egg); `pong` is ignored; `close` closes the connection; any data frame is enqueued in the bounded `HibernatedConnQueue` (16 KB / 16 frames) and triggers wake. Queue overflow sends a close frame with code `1013` and closes. Pong/keepalive/close-frame writes use a dedicated `pong_comp`/`pong_buf` and `pong_in_flight` flag so only one write is in flight per parked connection (no shared `write_buf` corruption). `ws_sse.zig` also provides frame encode/unmask/close helpers (`computeAcceptKey` is tested but reconnect uses a fixed key).
  - **Parked SSE**: daemon writes `": keepalive\n\n"` comments every `WS_HIBERNATE_KEEPALIVE_MS` (15 s), serialized through the same pong completion path, and reads client input to notice disconnects; incoming bytes do not wake the Egg.
- `wakeParkedWsSse`: if the Egg is warm it reconnects immediately; if hatching it sets `waking_ws_sse` and waits; if hibernating it sets `egg_idx = NO_EGG` and the sweep retries once reaped (the next sweep hatches it); if cold it runs `evictLruIfFull` + `allocateSlot` + `hatchOrClaimEgg`. Parked SSE connections for the same Egg reconnect via `wakeParkedSseForEgg` whenever the Egg becomes warm.
- `reconnectParkedUpstream` sends a synthetic request: for WS `GET <parked_path>` with `Upgrade: websocket`, a fixed `Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==`, and `X-Egg-Id` (plus `X-Egg-Dir` in pool mode); for SSE `GET <parked_path>` with `Accept: text/event-stream` and `Connection: close`. It requires `HTTP/1.1 101` (WS) or `HTTP/1.1 200` (SSE); WS drains queued wake frames through `draining_ws_sse_wake` into the new upstream before entering `tunneling`; SSE discards the new response head and forwards the new body stream to the client. Failures close the client connection.

---

## 5. Egg Lifecycle, Eviction, Zygotes, Deploy & Alarms

`EggState` values: `free`, `hatching`, `warm`, `hibernating`.

```mermaid
stateDiagram-v2
    [*] --> free
    free --> hatching: "Request/alarm\nLRU evict if max_active_eggs\nallocate slot"
    hatching --> warm: "probe/worker ready/zygote activated\nmarkWarm + wake waiters + parked SSE"
    hatching --> free: "spawn error (500/409)\ncrash during hatch (502)\nor hatch timeout > 5s (SIGKILL + 504)"
    warm --> hibernating: "in_flight == 0 and\n(idle >= idle_ms or reload_pending)\nLRU eviction, manual hibernate, migration"
    hibernating --> free: "reap/pool clear: exit 0 -> hibernations_total++\n(S3 push/reset manifest + release remote lease)"
    hibernating --> free: "reap: non-clean exit or grace SIGKILL\n-> crashes_total++"
    warm --> free: "unexpected exit / lease fence / migration flush\n-> crashes_total++ or hibernations_total++"
```

### Hatch Sequence (`Server.handleEggRoute`, `EggTable.spawnProcess`, `hatchOrClaimEgg`)

1. `allocateSlot` claims a `MAX_EGGS` slot (`hatching`), assigns `port = base_egg_port + slot_idx`, resets fields, increments `slot_gen` (skipping 0), records `hatch_started_ms = monotonic now`. Before allocation, `evictLruIfFull` checks `warmOrHatchingCount() >= --max-active-eggs`; if so it finds the least-recently-active `warm` Egg with `in_flight == 0` and calls `hibernateEggSlot` + increments `evictions_total` (one eviction attempt per new hatch). If no slot is free, `503`. Hatch paths run `lease.checkStorageQuota`: existing Egg directories always pass; otherwise the app's `eggs/` directory is iterated counting directories and `StorageQuotaExceeded` maps to `507`.
2. `hatchOrClaimEgg`:
   - **Pool mode**: `hatchInPool` runs `checkStorageQuota`, prepares the Egg dir (strict canonical path), runs S3 lease/pull if enabled, gets/spawns the deterministic worker (`WorkerPool.getOrSpawnWorker`), sets slot port/pid/internal token from the worker, writes local lease, records remote epoch, and marks warm immediately if the worker is already `ready` (otherwise remains hatching until the worker health probe succeeds).
   - **Process mode with ready zygote**: `activateFromZygote` runs quota check, prepares dir, runs S3 lease/pull, sends `/__eggs/activate` with internal token, records local lease/remote epoch, increments `zygote_claims_total`, logs `egg_zygote_claim`, and returns spawned (marked warm immediately). Activation failure kills the claimed zygote process and returns error.
   - **Direct process spawn**: `spawnProcess`:
     - Runs `checkStorageQuota`, then `lease.prepareEggDir`: creates `<data_dir>/eggs/<id>` for `default` or `<data_dir>/apps/<app>/eggs/<id>`, computes `<egg_dir>/egg.db`.
     - If S3 enabled: `acquireRemoteLease` (GET/conditional PUT, peer detection, CAS race handling); if acquired, `pullSnapshot` writes `egg.db.tmp`, renames to `egg.db`, validates magic, removes old WAL sidecars, reads `snapshot.json`, replays/validates WAL tail from `manifest.json` + segments (max 128 segments, 32 MB accumulated, epoch checks), and returns base epoch/WAL state; `s3_pulls_total` increments if snapshot found. `.owned_by_peer` returns before spawning.
     - Resolves entry/boot paths, builds permission/cap args, builds child environment, generates a random 16-byte hex `EGG_INTERNAL_TOKEN`, spawns `ff`, stores PID, increments `spawns_total`.
     - Writes local `<egg_dir>/lease.txt` with previous local epoch + 1 (`acquireLease`). With S3 enabled, the reported epoch remains the remote lease epoch; without S3 it is the local epoch.
     - Emits `egg_hatch` JSONL.
     - Any error is caught by `Server`: log `egg_hatch_error`, `clearSlot`, return `409` if `LeaseConflict`, `507` if `StorageQuotaExceeded`, else `500`.
3. `.owned_by_peer` outcome: clears the slot; if request already carries `X-Eggs-Forwarded: 1` returns `508`, otherwise forwards to the peer owner.
4. The request connection is parked in `waiting_hatch`; requests for a hatching Egg also join `waiting_hatch`.

### Hatch Probe (`hatch_timer`) & 100 ms Sweep (`onSweepTimer`)

While any slot is `hatching`, a dedicated 1 ms `hatch_timer` invokes `pollHatchingEggs` (disarmed when no slots are hatching). The 100 ms sweep also calls it first.

`pollHatchingEggs` does:

1. **Reap processes/workers**:
   - Pool mode: `workers.pollReady`, then loop `workers.reapExited`; for each dead worker PID, every non-free Egg using that PID closes pooled upstream sockets, fails waiting/active connections (`502 "pool worker exited"`), increments `crashes_total`, and clears the slot.
   - Process mode: `EggTable.reapNextExited`/`finishReapedSlot` loop `waitpid(-1, WNOHANG)` up to `MAX_EGGS` times; before finishing, pooled upstream sockets for the port are closed and connections attached to a non-clean exit or an exiting Egg with `in_flight > 0` get `502 {"error":"egg process exited"}`. For each tracked PID: reads `<egg_dir>/alarm.txt` and upserts into `AlarmTable` (when S3 is enabled, replicates `alarm.json` and deletes local `alarm.txt` so stale files cannot double-fire later); releases local lease (`state=hibernated`, `pid=0`, `released_ms`); if slot state was `hibernating` and clean exit `0`, increments `hibernations_total`, logs `egg_hibernate`, and with S3 pushes `egg.db` (incrementing `s3_pushes_total` for every attempt reaching upload; logs `s3_push_error` on failure) and releases `lease.json` with `If-Match` stored ETag (same epoch, `pid: 0`, `released_ms`, `state: "hibernated"`). Otherwise increments `crashes_total` and logs `egg_crash`. Clears the slot.
2. **Fail crashed waiters**: any `waiting_hatch` connection whose Egg slot is no longer `hatching` gets `502 {"error":"egg crashed during hatch"}`; `waking_ws_sse` connections for non-hatching slots are closed.
3. **Probe hatching slots**:
   - Pool mode: readiness is the selected worker's state == `.ready`.
   - Process mode: `probeEggHealth` connects to `127.0.0.1:<port>`, sends `GET /__eggs/health` with `X-Eggs-Internal-Token`, and expects `HTTP/1.1 200` containing `ok:<token>`.
   - Success → `markWarm`, wake `waiting_hatch` and `waking_ws_sse` connections, reconnect parked SSE for that Egg. If `pending_alarm`, clear it, delete local and remote alarm, and send `POST /__eggs/alarm` (pool mode appends `?id=` and `X-Egg-Dir`); otherwise with S3 enabled `pullRemoteAlarm` and upsert into `AlarmTable`.
   - Failure past `HATCH_TIMEOUT_MS` (5000) → clear pending alarm, `SIGKILL`, wake waiters with `504`, clear slot.

After `pollHatchingEggs`, each 100 ms `onSweepTimer` tick does:

1. `sweepActiveEggs`:
   - `warm`: if `alarm.txt` exists upsert into `AlarmTable` (and when S3 is enabled, submit `alarm.json` push and delete local `alarm.txt`). If `in_flight == 0` and (`reload_pending` or idle ≥ `idle_timeout_ms`): hibernate via `hibernateEggSlot`. Else renew S3 lease if due (`renewEggLeaseIfNeeded`) and, if S3 + `backup_interval_ms > 0` + interval elapsed, update `last_backup_ms` and call `backupEgg`.
   - `hibernating`: if `now - hibernate_started_ms > 2000` (`HIBERNATE_GRACE_MS`), send `SIGKILL` (next reap counts as crash).
   - `hibernateEggSlot` in pool mode synchronously sends internal hibernate, releases local lease, pushes S3 snapshot/releases remote lease, increments `hibernations_total`, and clears the slot. In process mode it calls `beginHibernate`, closes `upstream_pool` for that port, sends `/__eggs/hibernate`, falling back to `SIGTERM`.
   - S3 lease renew/fence: if S3 enabled, first check `lease_expires_wall_ms`; if wall clock ≥ expiry, fence with reason `ttl_expired`. Otherwise only every `LEASE_RENEW_MS` (20 s), PUT `lease.json` with `If-Match` stored ETag and refreshed `expires_ms = now + 60 s`. `.ok` extends expiry; `.lost_lease` (412/409) fences with reason `cas_conflict`; `.transient_error` is ignored until next interval. `fenceEgg` logs `egg_lease_fenced`, fails/closes connections for that Egg (waiting connections get `503 "egg lease fenced"`), closes pooled upstream sockets, kills the process (`SIGKILL`) or asks the pool worker to hibernate, clears the slot, and increments `lease_fences_total`.
2. `upstream_pool.sweepExpired(now, UPSTREAM_POOL_IDLE_MS)`, `peer_pool.sweepExpired(now, UPSTREAM_POOL_IDLE_MS)`, and `drainS3Completions()` (also triggered immediately via `xev.Async` callback `onS3Wake`). Async S3 jobs offload `hatch_sync`, `lease_renew`, `backup`, `hibernate_push`, `alarm_scan`, `push_alarm`, and `delete_alarm` off the main event loop, guarded per slot by in-flight flags and `slot_gen`. On `SIGINT`/`SIGTERM`, `Server.destroy` calls `hibernateWarmEggsForShutdown()` and `drainHibernatingOnShutdown()` (polling up to `SHUTDOWN_DRAIN_MAX_POLLS = 80` × `25 ms` = `2 s` for child exits and async S3 snapshot/lease releases) before calling `s3_worker.stop()`.
3. `sweepZygotes`: reaps exited zygotes, polls ready pipes/health, and maintains up to `--zygote-pool` slots per registered app (`MAX_ZYGOTES = 64` total).
4. `sweepWsSseHibernation`: parks idle WS/SSE connections into `parking_ws_sse` (draining upstream close), sends serialized parked SSE keepalive comments, and retries `waking_ws_sse` connections waiting for reaped/hibernating Eggs.
5. `sweepRemoteAlarms`: when S3 enabled and `alarm_scan_interval_ms > 0`, every interval calls `storage.listRemoteAlarmKeys` (`GET /<bucket>?list-type=2&prefix=eggs%2F`), parses up to 32 keys (`eggs/<app>/<id>/alarm.json`, exact two path segments, valid names), skips unknown apps, skips Eggs already resident or already in `AlarmTable`, and pulls `fire_at_ms` via `pullRemoteAlarm` into the table.
6. `sweepDueAlarms` (see below).
7. `sweepStalledConns` and finish any `closing` connections whose completions have drained.

### Due Alarms & Persistence

`AlarmTable.popDue(nowWallMs())` runs up to 16 times per sweep; `fired_total`/`alarms_fired_total` increments on pop regardless of dispatch outcome (no retry):

- **Warm**: delete `alarm.txt` and remote `alarm.json` (if S3), update `last_active_ms`, send internal `POST /__eggs/alarm`.
- **Hatching**: set `pending_alarm`.
- **Hibernating/free**: popped alarm discarded.
- **Not resident**: `evictLruIfFull`, allocate + `hatchOrClaimEgg`. If immediately warm (pool/zygote), delete local/remote alarm, send alarm, and wake parked SSE; if spawned hatching, set `pending_alarm` and schedule probe; if `owned_by_peer` or error, clear/drop.

Control API alarm set updates `AlarmTable`; without S3 it writes local `alarm.txt` (if resident), and with S3 enabled it skips writing local `alarm.txt` and pushes `alarm.json`. `ctx.setAlarm` writes local `alarm.txt`; without S3 it persists on disk, while with S3 enabled the warm sweep, hibernation reap, and migration replicate it to S3 `alarm.json` and delete the local file (and S3 cold hatch / `.owned_by_peer` remove any stale local `alarm.txt`). Migration and `.owned_by_peer` also cancel stale local `AlarmTable` entries. `in_ms` is clamped to `MAX_ALARM_DELAY_MS` (365 days), invalid/negative/missing → 0. Delivery is at-most-once.

### LRU Eviction & Storage Quota

`--max-active-eggs` (`1..128`) bounds warm/hatching Eggs. On hatch/reconnect/due-alarm wake, if `warmOrHatchingCount >= max_active_eggs`, `findLruIdleSlot` picks the warm Egg with `in_flight == 0` and lowest `last_active_ms`; `hibernateEggSlot` starts its hibernation and `evictions_total` increments. Busy Eggs are skipped and hatching slots are not chosen; if no idle slot exists the new slot still allocates provided `MAX_EGGS` capacity remains.

`--max-stored-eggs` (`u32`, default `0` = unlimited) bounds persisted Egg directories per app. `lease.checkStorageQuota` returns early for `0` and for an Egg ID whose directory already exists; otherwise it opens `<data_dir>/eggs` (or `<data_dir>/apps/<app>/eggs`) and iterates directory entries counting directories up to the cap; hitting the cap returns `error.StorageQuotaExceeded`, which `handleEggRoute` maps to `507 {"error":"max stored eggs quota exceeded"}`. Leftover directories count, non-directory entries do not, and the scan is not atomic.

### Rolling Reload (`POST /_eggs/deploy`)

`handleDeploy` validates/registers the app and stores the entry path, invalidates the app's zygotes (`zygotes.invalidateApp`) and pool workers if pool mode (`workers.invalidateApp`), then scans all slots for that app:

- `warm` + `in_flight == 0`: `hibernateEggSlot` counted in `reloading`.
- `warm` + `in_flight > 0`: set `reload_pending = true`, counted in `reloading`; it hibernates when the last in-flight request closes (or on a later sweep when `in_flight == 0`).
- `hatching`: set `reload_pending = true`, counted in `reloading`; once warm and idle/drained it hibernates.
- `free`/`hibernating`: untouched, not counted.
- Increments `deploys_total`, logs `app_deploy`, returns `reloading`. The next request hatches/claims with the new entry path.

### Live Migration (`POST .../migrate/<id>`)

`handleMigrate` requires a warm Egg with `in_flight == 0` and records a `MigrationTable` entry (`MAX_MIGRATIONS = 32`). Query `region` (valid name) selects `to_region` echoed in the response; `to` is parsed but not used for outbound transfer. `flushAndReleaseForMigration` closes pooled upstream sockets, requests hibernation, waits up to ~1 s for the process (process mode), and with S3 pushes the snapshot (with `snapshot.json` + manifest reset) and releases the remote lease. Pool mode routes through `hibernateEggSlot`. The slot is cleared and `hibernations_total` increments; the next request (optionally directed by region hint) can hatch elsewhere from S3 state.

---

## 6. S3/R2 Leases, Snapshots, WAL Shipping & Remote Alarms (`src/storage/s3.zig`, `src/storage/wal.zig`)

S3 features activate only when both `cfg.s3_endpoint` and `cfg.s3_bucket` are set. When S3 is enabled and `--node-id` was not explicitly provided, `Server.create` generates a random `node-<8 hex chars>` ID. `parseEndpoint` accepts `http://` or `https://` and parses only `host[:port]` (defaults 80/443; URL paths are ignored). Object keys are path-style:

- Lease: `/<bucket>/eggs/<app>/<id>/lease.json`
- Snapshot: `/<bucket>/eggs/<app>/<id>/egg.db`
- Snapshot epoch marker: `/<bucket>/eggs/<app>/<id>/snapshot.json` (`{"epoch":N}`)
- WAL manifest: `/<bucket>/eggs/<app>/<id>/manifest.json`
- WAL segment: `/<bucket>/eggs/<app>/<id>/wal/<base_epoch>/<seq>.wal`
- Remote alarm: `/<bucket>/eggs/<app>/<id>/alarm.json`

### Remote Lease, TTL Renewal & Fencing

1. **Acquire remote lease**:
   - `GET lease.json`. On `200`, `checkPeerOwner` treats it as a peer owner only when `state=="active"`, `node != self`, `addr` parses as `host:port`, and `expires_ms` is either absent/0 or `> wall_now`. Expired active leases are ignored. If another node owns it, return `.owned_by_peer` (no PUT). Otherwise read `"epoch":N` and response `ETag`. `404` → epoch 0 / no ETag. Other statuses → `HttpError`.
   - `PUT` payload `{"epoch":next,"node":...,"region":...,"addr":...,"pid":...,"acquired_ms":...,"expires_ms":...,"state":"active"}` with `expires_ms = wall_now + LEASE_TTL_MS` (60 s), using `If-Match: <etag>` if the previous GET returned an ETag, otherwise `If-None-Match: *`.
   - On `412`/`409`: re-`GET`; if a peer owns it now → `.owned_by_peer`; otherwise `LeaseConflict` (409).
2. **Pre-hatch pull**:
   - `GET egg.db`; `404` → no snapshot; `2xx` → require body length ≥ 100 and `"SQLite format 3\0"` magic, remove local `-wal`/`-shm`, write `<local_db>.tmp`, rename to `egg.db`, return `pulled`. Other statuses → `HttpError`.
   - Read `snapshot.json` (`pullSnapshotEpoch`; `{"epoch":N}`, ignore missing/invalid/errors). Then `pullWalTail(current_lease_epoch, snap_epoch)`: `GET manifest.json`; parse `{base_epoch, wal_seq, frame_count, page_size}`. Stop without WAL if `base_epoch == 0`, if `snap_epoch > 0 && manifest.base_epoch < snap_epoch` (manifest older than installed snapshot), if `current_lease_epoch > 0 && manifest.base_epoch >= current_lease_epoch` (segment epoch not older than lease epoch), or if `wal_seq == 0`. Otherwise fetch `wal/<base_epoch>/<seq>.wal` for `seq = 1..min(wal_seq, MAX_WAL_SEGMENTS = 128)` in order, writing first segment with truncate and appending later ones, rejecting if accumulated bytes exceed `MAX_SNAPSHOT_BYTES`. Any missing/failed/oversized/invalid segment removes local WAL/SHM and keeps the base snapshot. Finally `validateLocalWal` parses the assembled WAL and requires valid header/frame checksums and `valid_bytes == total`; success returns `base_epoch`, `wal_seq`, `wal_bytes`, otherwise local WAL/SHM are removed.
3. **Local lease**: `acquireLease` writes `<egg_dir>/lease.txt` with local monotonic epoch/pid. With S3 enabled the reported epoch is the remote lease epoch; without S3 it is the local epoch.
4. **Renewal**: while warm and S3 enabled, `renewRemoteLease` runs at most every `LEASE_RENEW_MS` (20 s) using `PUT` with `If-Match` stored ETag and the same epoch/pid/region/`expires_ms = now + TTL`. `ok` updates expiry; `412`/`409` → `.lost_lease` → `fenceEgg("cas_conflict")`; transport/other errors are transient. If wall clock reaches stored expiry, `fenceEgg("ttl_expired")` (logs `egg_lease_fenced`, metric `eggs_lease_fences_total`, clears slot). Legacy lease JSON without `expires_ms` has no expiry check and remains active until released/overwritten.
5. **Release**: `releaseRemoteLease` PUTs `{"epoch":same,"node":self,"addr":...,"pid":0,"released_ms":...,"state":"hibernated"}` with `If-Match` when an ETag exists; errors are swallowed.

### Snapshot Push & WAL Delta Shipping

`pushSnapshot(io, allocator, cfg, app, id, local_db_path, snapshot_epoch)` opens local `egg.db` (returns silently if missing), rejects size > `MAX_SNAPSHOT_BYTES` with `SnapshotTooLarge`, reads into an allocator buffer, and PUTs it. On success, if `snapshot_epoch > 0`, it writes `snapshot.json` `{"epoch":snapshot_epoch}` and resets `manifest.json` to `{"base_epoch":snapshot_epoch,"wal_seq":0,"frame_count":0,"page_size":0}` (both marker/manifest errors ignored). Called from reap after clean hibernation, pool-mode hibernation, migration flush, and periodic full backups.

`wal.zig` parses SQLite WAL files (`WAL_HEADER_SIZE = 32`, `WAL_FRAME_HEADER_SIZE = 24`, magic `0x377f0682`/`0x377f0683`, format `3007000`, power-of-two page sizes 512..65536), validates header/frame checksums and salts up to `MAX_WAL_FRAMES = 4096`, extracts bytes from a previous `valid_bytes` offset (starting at 0 when offset < header), and reads/writes/validates local WAL files.

Periodic backup (`Server.backupEgg`): only for `warm` slots when S3 enabled and `backup_interval_ms > 0`:

1. If `snapshot_base_epoch != 0`, try `shipWalDelta`: read local `<egg.db>-wal` (size > 0 and ≤ 32 MB), `inspectWal` to validate frames, `extractWalDelta` from stored `wal_offset`, `pushWalSegment` (`PUT wal/<base_epoch>/<next_seq>.wal` with `If-None-Match: *`), then `pushManifest` with updated `base_epoch`, `wal_seq`, `frame_count`, `page_size`. On success update `wal_seq`/`wal_offset`, increment `s3_backups_total`, and log `s3_wal_backup` with `seq`; return.
2. Otherwise (no base epoch, no new WAL frames, or WAL ship failure), fall back to full snapshot: send fire-and-forget `POST /__eggs/checkpoint` (`PRAGMA wal_checkpoint(PASSIVE)` in bootstrapper), `pushSnapshot` with the current Egg epoch, record `snapshot_base_epoch = epoch`, reset `wal_seq`/`wal_offset` to 0, increment `s3_backups_total`, and log `s3_backup` with `epoch`. On failure log `s3_backup_error` and do not increment.

Only `egg.db` is uploaded as a snapshot; SQLite `-wal`/`-shm` files are never uploaded directly. Incremental WAL frames are uploaded only as separate `wal/<base_epoch>/<seq>.wal` segments with a manifest.

### Remote Alarms

- Control API `POST .../alarm` and S3-mode `alarm.txt` handoff (warm sweep, hibernation reap, migration) `PUT` `alarm.json` (`{"app","id","fire_at_ms","region"}`); `DELETE` and warm/pending dispatch delete it. Errors are swallowed.
- On S3 cold hatch (both sync and async paths), any stale local `alarm.txt` is deleted so `alarm.json` is the single durable source of truth. On `.owned_by_peer`, stale local `AlarmTable` entries and `alarm.txt` are cleared.
- On hatch completion with no pending local alarm, `pullRemoteAlarm` reads `alarm.json` and inserts its `fire_at_ms` into `AlarmTable`.
- `sweepRemoteAlarms` periodically (default 5000 ms) calls `GET /<bucket>?list-type=2&prefix=eggs%2F` (ListObjectsV2), parses `<Key>` entries ending `/alarm.json` with exactly two middle segments and valid names (up to 32 keys per scan), skips apps not registered locally, and pulls alarms for non-resident, unknown Eggs. This lets another node discover a crashed node's pending alarm and hatch the Egg to deliver it.

### Signing, TLS & Peer Forwarding

All requests send `Host`, `x-amz-date`, `x-amz-content-sha256` (SHA-256 hex of body), and omit `Content-Length: 0` on empty non-`PUT` requests. When **both** access key and secret key are set, `signSigV4` adds `Authorization: AWS4-HMAC-SHA256 ...` with `SignedHeaders=host;x-amz-content-sha256;x-amz-date`. Conditional headers `If-Match`/`If-None-Match` are validated (`isValidEtag`: 1..128 printable non-space ASCII) and sent but not included in the signed header list; response ETags are accepted only if valid. Response parsing caps headers at `MAX_S3_HEADERS = 128`, rejects conflicting `Content-Length` + `Transfer-Encoding`, and decodes `Transfer-Encoding: chunked` (capped at `65,536` chunks and `MAX_SNAPSHOT_BYTES`). Connections use non-blocking `connect` with a `S3_IO_TIMEOUT_SEC` (10 s) poll timeout plus `SO_RCVTIMEO`/`SO_SNDTIMEO` (10 s). TLS uses Zig `std.crypto.tls.Client`; CA bundle rescan + explicit hostname verification unless `--s3-insecure-tls`, which uses `.no_verification`. Response buffering is capped at `MAX_SNAPSHOT_BYTES + 8192`.

Peer forwarding (`Server.startPeerForward`) first validates the target `host:port`: `Config.isPeerAllowed` requires an exact match against `--allow-peer` entries (or implicit `--region-peer` targets) when any `--allow-peer` is configured; lease `addr` parsing (`parseHostPort`) validates host characters (no controls/spaces/non-ASCII/`/`/`@`/`?`/`#`/`\`). After `IpAddress.resolve`, `storage.isForbiddenPeerIp` blocks IPv4 `0.0.0.0/8`, `169.254.0.0/16`, `224.0.0.0/3`, IPv6 `::`, `fe80::/10`, `ff00::/8`, and IPv4-mapped equivalents; errors return `502 peer not allowed` / `peer address forbidden`. It then connects, rewrites the request target back to the original `req.target`, adds `X-Eggs-Forwarded: 1`, strips `X-Eggs-Internal-Token`, and streams through the same connection state machine. `peer_forwards_total` increments after resolve + socket init, and `peer_forward` is logged. Cold-route region hints can select a peer via active lease owner lookup (only if allowed, otherwise falling back to the configured region peer) or `--region-peer` mapping.

---

## 7. Internal Runtime Protocol (`runtime/egg_boot.js`, `runtime/egg_pool_worker.js`)

Both scripts live in `runtime/` as source, are embedded into the `eggs` binary at build time (`@embedFile` in `src/lifecycle/runtime_assets.zig`), and are materialized into `<data_dir>/.runtime/` at startup when their CLI override is not set. Both authenticate internal requests with `X-Eggs-Internal-Token` (random per-process 32-hex-char token generated by daemon; compared with a constant-time length+XOR check; clients cannot spoof because the daemon strips that header and rejects normalized `/__eggs/*` targets on Egg routes).

### Process Bootstrapper (`runtime/egg_boot.js`)

| Endpoint | Method | Behavior |
|---|---|---|
| `/__eggs/health` | `GET` | Requires token; `200 "ok:<token>"` or `403 "forbidden"` |
| `/__eggs/activate` | `POST` | Requires token. Standby zygote activation: validates JSON `{id, dir, db}` (`id` `^[A-Za-z0-9_-]{1,64}$`, non-empty no-`..` `dir`/`db`, `db == dir + "/egg.db"`), opens DB, `200 "activated"`; `409 "already_active"` if DB already open; `400 "bad_activate"`; `500 "activate_error"` |
| `/__eggs/checkpoint` | `POST` | Requires token; `PRAGMA wal_checkpoint(PASSIVE)` if DB open; `200 "checkpoint_ok"` or `500 "checkpoint_error"` (logs error) |
| `/__eggs/alarm` | `POST` | Requires token; `await mod.onAlarm(ctx)` if exported; `200 "alarm_ok"` or `500 "alarm_error"` (logs error) |
| `/__eggs/hibernate` | `POST` | Requires token; once: optional `onHibernate(ctx)`, `PRAGMA wal_checkpoint(TRUNCATE)`, `db.close()`, `setTimeout(process.exit(0), 5)`; returns `200 "hibernating"`; errors caught/logged so exit still happens |

Other methods/paths fall through to `mod.fetch(req, ctx)`. An unactivated standby process (`!db`, non-internal path) returns `503 "not_activated"`. The bootstrapper wraps `http.serve(url, method, body, headers)` into `{url, method, body, headers, text(), json()}` and exposes `{id, db, dir, setAlarm(), cancelAlarm(), backup(), serialize()}` as `ctx`, where `dir` is a getter returning the current Egg directory (from `EGG_DIR`; `""` in an unactivated standby, updated on `/__eggs/activate`). On standby startup it writes `ready\n` to `/dev/fd/<FF_READY_FD>` when provided. `ctx.backup()` runs a PASSIVE checkpoint; `ctx.serialize()` checkpoints and returns the DB file bytes.

### Pool Worker (`runtime/egg_pool_worker.js`)

| Endpoint | Method | Behavior |
|---|---|---|
| `/__eggs/health` | `GET` | Requires token; `200 "ok:<token>"` |
| `/__eggs/hibernate` | `POST` | Requires token; id from `?id=` or `X-Egg-Id`; calls optional `onHibernate(entry.ctx)`, TRUNCATE checkpoint, closes DB, deletes context; `200 "hibernating"` (process stays alive) |
| `/__eggs/checkpoint` | `POST` | Requires token; id from `?id=`/`X-Egg-Id`; PASSIVE checkpoint for that context; `200 "checkpoint_ok"` |
| `/__eggs/alarm` | `POST` | Requires token; id + `X-Egg-Dir`; requires id and (existing context or dir) else `400 "missing_id"`; opens context and `await mod.onAlarm(entry.ctx)`; `200 "alarm_ok"` |
| Other | — | Requires `X-Egg-Id` and (existing context or `X-Egg-Dir`) else `400 "missing X-Egg-Id or X-Egg-Dir"`; calls `mod.fetch(req, entry.ctx)` |

The worker imports the app module once, keeps contexts in an LRU `Map` capped at `MAX_CONTEXTS = 64`, and closes the oldest context on overflow (TRUNCATE checkpoint + close, no `onHibernate`). Each context has its own `ctx` with `id`, `db`, `dir` (from `X-Egg-Dir`), `setAlarm`/`cancelAlarm`/`backup`/`serialize`, and `Database`. It does not configure `mod.websocket` on `http.serve`.

---

## 8. Directory Layout

```text
eggs/
├── ARCHITECTURE.md           # This document
├── LICENSE                   # Mozilla Public License 2.0 (MPL-2.0)
├── Makefile                  # build, build-standalone(-local), install(-standalone), fmt, test, ci, fuzz, cov, bench, doctor
├── README.md                 # Overview & quickstart
├── Dockerfile                # Multi-stage Debian-to-Alpine Linux io_uring image (optional IO_URING=false)
├── .dockerignore             # Docker build context exclusions
├── build.zig                 # Zig 0.17.1 build (eggs, fuzz, tests, -Dio_uring, -Dstrip, -Dembed-ff)
├── build.zig.zon             # Package manifest (fetches libxev via git URL)
├── install.sh                # Standalone installer with SHA-256 verification
├── seccomp-iouring.json      # Docker seccomp profile enabling io_uring + Landlock/seccomp-bpf
├── assets/
│   ├── eggs-logo.png
│   ├── eggs-mascot.jpg
│   └── eggs-mascot.png
├── docs/                     # Diátaxis-organized documentation
│   ├── index.md              # Documentation home (links by user intent + feature map)
│   ├── README.md             # Doc types, front matter, and templates
│   ├── tutorials/            # Learning-oriented: getting-started, first AI agent
│   ├── how-to/               # Task-oriented: write, alarms, permissions, deploy, S3, observe, build/test/bench, troubleshoot
│   ├── reference/            # Lookup-oriented: API/CLI, runtime API, bootstrapper, observability, limits
│   └── explanation/          # Understanding-oriented: model, S3 leases, alarms, AI agent architecture
├── examples/
│   ├── README.md             # Catalog of all 25 runnable examples
│   ├── counter.js            # Compatibility entry re-exporting counter/index.js
│   ├── verify.sh             # End-to-end verification suite for all 25 examples
│   ├── hello/, webapi/, static-assets/, counter/, vectordb/, d1/, r2/, kv/, queues/, async/, body/
│   ├── router/, wsecho/, wsclient/, alarm/, cron/, workflow/, rpc/, pi/
│   └── auth-jwt/, ratelimit/, schema-api/, sse/, collab-doc/, webhooks/
├── runtime/
│   ├── egg_boot.js           # Process-mode/zygote bootstrapper source (embedded; materialized to <data_dir>/.runtime/)
│   └── egg_pool_worker.js    # Pool-mode multiplexed worker source (embedded; materialized to <data_dir>/.runtime/)
├── scripts/
│   └── fetch-ff.sh           # Fetches SHA-256-verified latest ff >= 0.6.0 release for standalone builds
├── src/
│   ├── main.zig              # Daemon entrypoint, signal handlers, `eggs deploy`, `eggs upgrade`, `eggs version` CLI
│   ├── unit_tests.zig        # Unit test root importing source files
│   ├── fuzz_tests.zig        # Deterministic seed-driven fuzzer runner (11 targets + smoke/canary)
│   ├── safety_tests.zig      # Zero-alloc hot-path/conservation/boundary safety tests
│   ├── bench_native.zig      # Native Zig micro-benchmark harness
│   ├── testing/
│   │   └── fuzz.zig          # Fuzzing helpers / PRNG harness
│   ├── core/
│   │   ├── config.zig        # Caps, CLI/deploy arg parsing
│   │   ├── config_fuzz.zig   # Config parser fuzzer
│   │   ├── counting_allocator.zig # Allocation-counting test allocator
│   │   ├── log.zig           # Stack-buffered JSONL / pretty TTY event logger (stderr)
│   │   ├── pool.zig          # StaticSlotPool(N)
│   │   ├── pool_fuzz.zig     # StaticSlotPool + PeerPool stateful fuzzer
│   │   ├── ui.zig            # Banner, pretty logs, usage text, arg/deploy formatting
│   │   ├── upgrade.zig       # Self-upgrade semver, SHA-256, Ed25519 manifest check, atomic swap
│   │   └── xev.zig           # libxev backend selection shim
│   ├── net/
│   │   ├── http.zig          # HTTP parser, router, response head parser, WebSocket/SSE detector, forwarding/rewrite, injectConnectionClose
│   │   ├── http_fuzz.zig     # HTTP parser/router fuzzer
│   │   ├── migration.zig     # Migration state table, region-hint/query parser, remote alarm JSON codec
│   │   ├── migration_fuzz.zig # Migration/alarm codec fuzzer
│   │   ├── upstream_pool.zig # Fixed-capacity UpstreamPool & PeerPool idle keep-alive socket pools
│   │   ├── ws_sse.zig        # WS frame parser/encoder, SSE helpers, hibernated wake queue
│   │   ├── ws_sse_fuzz.zig   # WS/SSE frame/queue fuzzer
│   │   └── server.zig        # Event loop, connection state machine, streaming, WS tunnel/hibernation, timers, deploy, alarms, migration, WAL backup, async S3 wakeup
│   ├── lifecycle/
│   │   ├── egg_table.zig     # SoA EggTable, ff spawn, lease/pull, activate, reap/crash/hibernate, LRU selection
│   │   ├── egg_table_fuzz.zig # EggTable lifecycle fuzzer
│   │   ├── alarm.zig         # SoA AlarmTable + alarm.txt read/write/delete
│   │   ├── alarm_fuzz.zig    # AlarmTable fuzzer
│   │   ├── runtime_assets.zig # Embedded bootstrapper/optional ff assets, ff auto-detection and version validation
│   │   ├── zygote.zig        # Standby zygote pool (FF_READY_FD/health, activation)
│   │   ├── zygote_fuzz.zig   # Zygote pool fuzzer
│   │   ├── worker_pool.zig   # Pool-mode worker map/spawn/ready/reap
│   │   └── worker_pool_fuzz.zig # Worker pool fuzzer
│   └── storage/
│       ├── lease.zig         # Egg directory layout & local epoch lease
│       ├── s3.zig            # S3/R2 endpoint parse, DNS resolveHostPort, TCP_NODELAY, SigV4, CAS lease/renew, peer check, snapshot pull/push, WAL segments/manifest, remote alarms
│       ├── s3_worker.zig     # Fixed-capacity async S3 worker pool (RingQueue + 4 threads + in_flight backpressure)
│       ├── s3_fuzz.zig       # S3 parser/lease + worker RingQueue fuzzer
│       ├── wal.zig           # SQLite WAL header/frame parser, checksum/delta, manifest codec, tail validation
│       └── wal_fuzz.zig      # WAL/manifest fuzzer
└── test/
    ├── daemon.test.sh        # Daemon integration tests
    ├── migration.test.sh     # Region routing, WS forward, live migration, remote alarm discovery
    ├── pool_mode.test.sh     # Pool isolation mode integration
    ├── run.sh                # Integration test runner (all test/*.test.sh)
    ├── s3_wal_lease.test.sh  # S3 WAL shipping, manifest reset, lease fencing
    ├── security.test.sh      # Keep-alive/smuggling guards, strict request validation, internal-path blocking, 403 auth, 507 quota
    ├── ws_hibernate.test.sh  # WS/SSE hibernation/wake integration
    └── zygote_lru.test.sh    # Zygote claims + LRU eviction integration
```

Unit tests are embedded in source files and imported by `src/unit_tests.zig` (`core/counting_allocator.zig`, `core/pool.zig`, `core/config.zig`, `core/ui.zig`, `core/upgrade.zig`, `net/http.zig`, `net/upstream_pool.zig`, `net/ws_sse.zig`, `net/migration.zig`, `storage/lease.zig`, `storage/s3.zig`, `storage/s3_worker.zig`, `storage/wal.zig`, `lifecycle/alarm.zig`, `lifecycle/egg_table.zig`, `lifecycle/runtime_assets.zig`, `lifecycle/zygote.zig`, `lifecycle/worker_pool.zig`, and `safety_tests.zig`).
