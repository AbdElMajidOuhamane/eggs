# `eggs` Architecture

`eggs` is a single-binary Zig + `libxev` stateful actor daemon built for the **Fairyfly (`ff`)** JavaScript/TypeScript runtime. It uses Fairyfly's process-level isolation model without modifying the runtime; `runtime/egg_boot.js` runs inside each `ff` process and adapts `http.serve`, `Database`, `fs`, and WebSockets to the daemon's protocol.

---

## 1. Core Capabilities

| Layer | `eggs` Implementation |
|---|---|
| **Language / Event Loop** | **Zig 0.17.1 + `libxev`**: Linux `io_uring` by default (or `epoll` with `-Dio_uring=false`), non-Linux native `libxev` backend (kqueue on macOS) |
| **Unit of Compute** | **Egg** keyed by `(app_name, egg_id)` |
| **Isolation Boundary** | **Dedicated `ff` OS process** per active Egg slot, running `runtime/egg_boot.js` |
| **Capability Security** | Fairyfly deny-by-default `--allow-read/write/net/env` + resource caps + Linux `--simple-sandbox` (Landlock + seccomp, default on Linux, disabled by `--no-sandbox`) |
| **Orphan Prevention** | `FF_WATCH_PARENT=<eggs_pid>` passed in the child environment |
| **Per-Egg Storage** | Private SQLite database `<egg_dir>/egg.db`, opened with `Database.open` + `PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;`; bootstrapper runs `PRAGMA wal_checkpoint(PASSIVE)` on periodic checkpoint and `PRAGMA wal_checkpoint(TRUNCATE)` + `db.close()` on hibernate |
| **Coordination / Fencing** | Local monotonic epoch `<egg_dir>/lease.txt`; optional remote S3/R2 `lease.json` with `If-None-Match` / `If-Match` CAS and peer owner discovery |
| **Snapshot Sync** | S3/R2 path-style HTTP/1.1 & HTTPS with optional AWS SigV4 (`lease.json` + `egg.db`; 32 MB snapshot cap) |
| **Streaming & WebSockets** | Fixed-buffer chunked streaming (request `Content-Length` ≤ 4 MB, arbitrary response size) + bidirectional raw WebSocket tunnel |
| **Scheduled Wake-Ups** | SoA `AlarmTable` + `<egg_dir>/alarm.txt`, `ctx.setAlarm(ms)` / `onAlarm(ctx)`, 100 ms sweep |
| **Multi-App** | `--entry` default app + up to 15 `--app <name>=<path>` flags (`MAX_APPS = 16` total including `default`) |

---

## 2. Fairyfly Isolation Model

There are no V8 isolates. Each active Egg runs in its own `ff` process. The daemon spawns `ff` with this argv shape (`src/lifecycle/egg_table.zig`):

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
| `--allow-env` | Only `EGG_ID`, `EGG_PORT`, `EGG_DB`, `EGG_ENTRY`, `EGG_DIR`, `EGG_INTERNAL_TOKEN` are readable via `--allow-env`; the child environment map contains those plus `FF_WATCH_PARENT` and `PATH` (if set on daemon) |
| Caps | `--max-heap` (default `32MB`), `--max-stack` (`1MB`), `--cpu-budget` (`500` ms), `--max-log-bytes` (`1MB`), `--max-connections` (`64`), plus optional `--worker-heap` and `--wall-timeout` |
| `--simple-sandbox` | Passed by default on Linux only; `--no-sandbox` disables it. Never passed on non-Linux |
| `FF_WATCH_PARENT` | Set to daemon PID so Fairyfly's parent watch can terminate the child if `eggs` disappears |
| I/O | `stdin` ignored; `stdout`/`stderr` inherited from daemon |

Path resolution: the boot and entry paths are resolved with `realPathFile` if they exist (otherwise the original relative string is used). The egg directory is kept as `<data_dir>`-prefixed text (potentially relative to the daemon CWD).

---

## 3. Data-Oriented Design & Memory Discipline

1. **Fixed-Capacity Slot Pool (`src/core/pool.zig`)**
   - `StaticSlotPool(N)` uses a `[N]u16` free stack (`free_len`) and an `[N / 64]u64` ownership bitset (`in_use_count`).
   - `acquire`/`release` are O(1); `release` is LIFO. Assertions enforce `free_len + in_use_count == N`, no double-free, and in-bounds access. Compile-time asserts require `N > 0`, `N % 64 == 0`, and `N < maxInt(u16)`.
   - Used for Egg slots (`MAX_EGGS = 128`) and connection slots (`MAX_CONNS = 128`).
2. **Compile-Time Caps (`src/core/config.zig`)**
   - `MAX_EGGS = 128`, `MAX_CONNS = 128`, `MAX_APPS = 16`, `MAX_ALARMS = 256`, `MAX_EGG_ID_LEN = 64`, `MAX_APP_NAME_LEN = 32`.
   - `READ_BUF_SIZE = 32768`, `WRITE_BUF_SIZE = 65536`, `MAX_REQ_BODY_BYTES = 4 * 1024 * 1024`, `MAX_SNAPSHOT_BYTES = 32 * 1024 * 1024`, `MAX_PATH_BYTES = 1024`, `MAX_ADMIN_TOKEN_LEN = 256`, `MAX_KEEP_ALIVE_REQS = 128`.
   - Timers: `SWEEP_INTERVAL_MS = 100` (idle hibernation, backups, alarms), `HATCH_PROBE_INTERVAL_MS = 1` (dedicated `hatch_timer`, active only while an Egg is hatching), `HATCH_TIMEOUT_MS = 5000`, `HIBERNATE_GRACE_MS = 2000`.
3. **Struct-of-Arrays (SoA) Tables**
   - `src/lifecycle/egg_table.zig`: hot columns `states`, `app_idx`, `ports`, `in_flight`, `pids`, `last_active_ms`, `hatch_started_ms`, `hibernate_started_ms`, `last_backup_ms`, `reload_pending`, `epochs`; cold columns `ids`, `egg_dirs`, `etags`; plus `StaticSlotPool(MAX_EGGS)` and counters.
   - `src/lifecycle/alarm.zig`: hot columns `active`, `app_idx`, `fire_at_ms`; cold columns `ids`; `active_count`, `fired_total`.
4. **Buffers & Allocation**
   - `Server` owns a `[MAX_CONNS]Conn` array plus `conn_pool`, `conn_states`; each `Conn` preallocates a 32 KB `read_buf`, 64 KB `write_buf`, and `xev.Completion` fields (`comp`, `up_comp`, `close_client_comp`, `close_upstream_comp`).
   - HTTP parsing/rewriting, body streaming, response streaming, and WebSocket tunneling use those fixed buffers with no heap allocation on the proxy hot path. Allocations still occur for `Server` itself, per-hatch `Environ.Map`, S3 request/response/TLS buffers, and remote snapshot pull/push bodies.

---

## 4. `libxev` Event Loop, HTTP Streaming & WebSocket Tunneling

All networking and lifecycle orchestration run on a single-threaded `xev.Loop` (`src/net/server.zig`).

### Backend Selection (`src/core/xev.zig`)

- Build option `-Dio_uring=<bool>` (default `true`) is injected as module `eggcfg.io_uring`.
- Linux + `io_uring=true` → `libxev.IO_Uring`; Linux + `io_uring=false` → `libxev.Epoll`; non-Linux → the `libxev` module's native backend.
- `Server.create` fails with `IoBackendUnavailable` if `io_uring` is selected and `xev.available()` is false (no automatic epoll fallback).

### Connection State Machine (`ConnState`)

`ConnState` has 11 byte-sized states: `free`, `reading_client`, `waiting_hatch`, `connecting_upstream`, `writing_upstream`, `streaming_req_body`, `writing_req_body`, `reading_upstream`, `writing_client`, `tunneling`, `closing`.

```text
free ──▶ reading_client
            ├──(control / error direct response)──▶ writing_client
            │       ├──(keep-alive < 128 and direct)──▶ reading_client
            │       └─────────────────────────────────▶ closing ──▶ free
            └──(/eggs or /apps egg route)
                  ├──(hatching)──▶ waiting_hatch ──(port ready)──▶ connecting_upstream
                  ├──(warm)─────────────────────────────────────▶ connecting_upstream
                  └──(hibernating)──▶ direct 503 ──▶ writing_client
connecting_upstream ──▶ writing_upstream
                           ├──(is_websocket)──▶ tunneling (raw bidirectional) ──▶ closing
                           ├──(req_body_remaining > 0)──▶ streaming_req_body ⇄ writing_req_body ──▶ reading_upstream
                           └──(no remaining body)──────────────────────────────────────────────▶ reading_upstream
reading_upstream ──▶ writing_client ──(upstream EOF)──▶ closing ──▶ free
                                       └──(more upstream data)──▶ reading_upstream
```

### Forwarding & Rewriting (`src/net/http.zig`)

- `parseRequest` scans headers case-insensitively, extracts `Content-Length`, `Connection`, `Upgrade`, `Authorization`, `X-Egg-Id`, `X-Egg-App`, `X-Eggs-Forwarded`, and `Transfer-Encoding`. It requires `\r\n\r\n`, rejects malformed request lines/headers and chunked transfer encoding (`400`), rejects `Content-Length > 4 MB` (`413`), and decides `keep_alive` (default true only for exact `HTTP/1.1`; `Connection: close`/`keep-alive` overrides).
- `matchRoute` checks `/_eggs/*` control routes, then `/apps/<app>/eggs/<id>`, then `/eggs/<id>`, then the `X-Egg-Id` header route. Path routes strip everything up to and including `<id>` as the forwarded target; if nothing remains the target is `/`.
- `buildRewriteRequest` writes the rewritten request head into `write_buf`, copies original headers (skipping `Connection` for non-WebSockets), adds `X-Egg-Id` for path routes if absent, adds `X-Eggs-Forwarded: 1` for peer forwards, adds `Connection: close` for non-WebSockets, and appends any body bytes already in the read buffer.
- Request body bytes still unread are streamed in ≤32 KB chunks (`streaming_req_body` ↔ `writing_req_body`) using `read_buf`. Unexpected EOF returns `400`.
- Upstream responses are read into `write_buf` (≤64 KB chunks) and written to the client in `reading_upstream` ↔ `writing_client` until upstream EOF. On the first upstream read (`!conn.sent_any_resp`), `armUpstreamRead` reserves `http.CONNECTION_CLOSE_HDR.len` bytes of headroom in `write_buf` and `onUpstreamRead` calls `http.injectConnectionClose` so forwarded responses always advertise `Connection: close` when missing (preventing HTTP/1.1 keep-alive clients from pooling a closed socket). Total response size is unbounded; only the chunk buffer is fixed. An empty upstream response returns `502`.
- Keep-alive is only used for direct control/error responses (`is_direct_response`), capped at `MAX_KEEP_ALIVE_REQS = 128` reuses; proxied Egg responses force upstream `Connection: close` and the client connection is closed once the response completes.
- WebSocket forwarding enters `tunneling` immediately after the upstream request head is written. Two concurrent read completions (`conn.comp` for client→upstream, `conn.up_comp` for upstream→client) copy raw bytes through `read_buf`/`write_buf`; each direction updates the Egg's `last_active_ms`. Either side closing/erroring closes both sockets.

---

## 5. Egg Lifecycle, Deploy Reload & Durable Alarms

`EggState` values: `free`, `hatching`, `warm`, `hibernating`.

```mermaid
stateDiagram-v2
    [*] --> free
    free --> hatching: "Request or due alarm\nallocate slot + spawnProcess"
    hatching --> warm: "pollHatchingEggs probe succeeds\nmarkWarm + wake waiters + pending alarm"
    hatching --> free: "spawnProcess error (500/409)\ncrash during hatch (502)\nor hatch timeout > 5s (SIGKILL + 504)"
    warm --> hibernating: "in_flight == 0 and\n(idle >= idle_ms or reload_pending)\nor manual POST hibernate"
    hibernating --> free: "reap: exit 0 -> hibernations_total++\n(S3 push + release remote lease)"
    hibernating --> free: "reap: non-clean exit or grace SIGKILL\n-> crashes_total++"
    warm --> free: "unexpected exit\n-> crashes_total++"
```

### Hatch Sequence (`Server.handleEggRoute`, `EggTable.spawnProcess`)

1. `allocateSlot` claims a `MAX_EGGS` slot (`hatching`), assigns `port = base_egg_port + slot_idx`, resets fields, records `hatch_started_ms = monotonic now`.
2. `spawnProcess`:
   - `lease.prepareEggDir`: creates `<data_dir>/eggs/<id>` for `default` or `<data_dir>/apps/<app>/eggs/<id>`, computes `<egg_dir>/egg.db`.
   - If S3 enabled: `acquireRemoteLease` (GET/conditional PUT, peer detection, CAS race handling) and, if acquired, `pullSnapshot` (writes `egg.db.tmp`, renames to `egg.db`, increments `s3_pulls_total` if found). A peer-owned result returns `.owned_by_peer` before spawning; `Server` clears the slot and either forwards (`X-Eggs-Forwarded` guard → `508`) or returns `409` on lease conflict.
   - Resolves entry/boot paths, builds permission/cap args, builds the child environment, spawns `ff`, stores PID, increments `spawns_total`.
   - Writes local `<egg_dir>/lease.txt` with previous local epoch + 1 (`acquireLease`). With S3 enabled, the reported epoch remains the remote lease epoch; without S3 it is the local epoch.
   - Emits `egg_hatch` JSONL.
   - Any error from this step is caught by `Server`: log `egg_hatch_error`, `clearSlot`, return `409` if `LeaseConflict`, else `500`.
3. The request connection is parked in `waiting_hatch`; requests for a hatching Egg also join `waiting_hatch`.

### Hatch Probe (`hatch_timer`) & 100 ms Sweep (`onSweepTimer`)

While any slot is `hatching`, a dedicated 1 ms `hatch_timer` invokes `Server.pollHatchingEggs` (it disarms automatically when no slots are hatching). The 100 ms `onSweepTimer` also calls `pollHatchingEggs` before its periodic work.

`pollHatchingEggs` does:

1. **Reap exited children** (`EggTable.reapExited`): loops `waitpid(-1, WNOHANG)` up to `MAX_EGGS` times. For each tracked PID:
   - Reads `<egg_dir>/alarm.txt` and upserts into `AlarmTable` (if alarms table pointer is provided).
   - Releases the local lease (`lease.releaseLease` writes `state=hibernated`, `pid=0`, `released_ms`).
   - If slot state was `hibernating` and `WIFEXITED && WEXITSTATUS == 0`: `hibernations_total++`, log `egg_hibernate`; if S3 enabled, push `egg.db` (incrementing `s3_pushes_total` for every attempt reaching upload; logs `s3_push_error` on failure) and update remote `lease.json` with `If-Match` stored ETag (same epoch, `pid: 0`, `released_ms`, `state: "hibernated"`).
   - Otherwise: `crashes_total++`, log `egg_crash`.
   - Clears the slot (back to pool).
2. **Fail crashed waiters**: any `waiting_hatch` connection whose Egg slot is no longer `hatching` gets `502 {"error":"egg crashed during hatch"}`.
3. **Probe hatching slots**: `probeLoopbackPort` connects to `127.0.0.1:<port>`. Success → `markWarm` (sets `last_active_ms = last_backup_ms = now`), wake all `waiting_hatch` connections (start forwarding), and if `pending_alarm` was set, clear flag, delete `alarm.txt`, send `POST /__eggs/alarm`. Failure and `now - hatch_started_ms > 5000` → clear pending alarm flag, send `SIGKILL`, wake waiters with `504`, clear slot.

After `pollHatchingEggs`, each 100 ms `onSweepTimer` tick does:

1. **Per-slot maintenance**:
   - `warm`: if `alarm.txt` exists, upsert into `AlarmTable`. If `in_flight == 0` and (`reload_pending` or `now - last_active_ms >= idle_timeout_ms`): transition to `hibernating`, send internal `POST /__eggs/hibernate` (if TCP send fails, `SIGTERM`). Else if S3 enabled and `backup_interval_ms > 0` and `now - last_backup_ms >= backup_interval_ms`: set `last_backup_ms = now` and run periodic backup (`POST /__eggs/checkpoint`, upload `egg.db`).
   - `hibernating`: if `now - hibernate_started_ms > 2000` (`HIBERNATE_GRACE_MS`), send `SIGKILL`; that non-clean exit is counted as a crash on the next reap.
2. **Fire due alarms**: loop up to 16 pops from `AlarmTable.popDue(nowWallMs())`:
   - Warm → delete `alarm.txt`, update `last_active_ms`, internal `POST /__eggs/alarm`.
   - Hatching → set `pending_alarm`.
   - Hibernating → popped alarm is discarded.
   - Not in table (free) → allocate + spawn; on success set `pending_alarm`; on capacity/spawn error or `owned_by_peer`, clear/drop.
   - `fired_total`/`alarms_fired_total` increments on pop regardless of dispatch outcome; there is no retry.

### Idle Accounting & In-Flight

`in_flight` increments in `startEggForward` for proxied HTTP/WS connections and decrements in `releaseEggRef` when the connection closes. Alarm dispatch and internal control requests do not increment it. `last_active_ms` updates on forward start, release, WebSocket traffic in either direction, and warm alarm dispatch.

### Rolling Reload (`POST /_eggs/deploy`)

`handleDeploy` validates/registers the app and stores the entry path, then scans all slots for that app:

- `warm` + `in_flight == 0`: `beginHibernate` + send `/__eggs/hibernate` (fallback `SIGTERM`), counted in `reloading`.
- `warm` + `in_flight > 0`: set `reload_pending = true`, counted in `reloading`; it hibernates when the last in-flight request closes (or on a later sweep when `in_flight == 0`).
- `hatching`: set `reload_pending = true`, counted in `reloading`; once warm and idle/drained it hibernates.
- `free`/`hibernating`: untouched, not counted.
- Increments `deploys_total`, logs `app_deploy`, and returns the `reloading` count. The next request hatches with the new entry path.

---

## 6. S3/R2 Conditional Leasing & Snapshot Sync (`src/storage/s3.zig`)

S3 features activate only when both `cfg.s3_endpoint` and `cfg.s3_bucket` are set. `parseEndpoint` accepts `http://` or `https://` and parses only `host[:port]` (defaults 80/443; URL paths are ignored). Object keys are path-style:

- Lease: `/<bucket>/eggs/<app>/<id>/lease.json`
- Snapshot: `/<bucket>/eggs/<app>/<id>/egg.db`

Flow:

1. **Acquire remote lease**:
   - `GET lease.json`. On `200`, parse `"state":"active"` + different `"node"` + `"addr"` via `checkPeerOwner`; if another node owns it, return `.owned_by_peer` (no PUT). Otherwise read `"epoch":N` and response `ETag` (if any). `404` → epoch 0 / no ETag. Other statuses → `HttpError`.
   - `PUT` compact JSON `{"epoch":next,"node":...,"addr":...,"pid":...,"acquired_ms":...,"state":"active"}` with `If-Match: <etag>` if the previous `GET` returned an ETag, otherwise `If-None-Match: *`.
   - On `412`/`409`: re-`GET`; if a peer owns it now → `.owned_by_peer`; otherwise `LeaseConflict`.
2. **Pre-hatch pull**: `GET egg.db`; `404` → no snapshot; `2xx` → write `<local_db>.tmp`, rename to `egg.db`, return `true`; other statuses → `HttpError`.
3. **Post-hibernate push**: `pushSnapshot` opens local `egg.db` (returning silently if missing), rejects `stat.size > 32 MB` with `SnapshotTooLarge`, reads it into an allocator buffer, and `PUT`s it; non-2xx → `HttpError`. Called from reap after clean hibernation and from the periodic backup path.
4. **Release remote lease**: `releaseRemoteLease` PUTs `{"epoch":same,"node":self,"addr":...,"pid":0,"released_ms":...,"state":"hibernated"}` with `If-Match: <stored etag>` when etag length > 0. Errors are swallowed.

Signing: all requests send `Host`, `x-amz-date`, `x-amz-content-sha256` (SHA-256 hex of body). When **both** access key and secret key are set, `signSigV4` adds `Authorization: AWS4-HMAC-SHA256 ...` with `SignedHeaders=host;x-amz-content-sha256;x-amz-date`. Conditional headers `If-Match`/`If-None-Match` are sent but not included in the signed header list. TLS uses Zig `std.crypto.tls.Client`; CA bundle rescan + explicit hostname verification unless `--s3-insecure-tls`, which uses `.no_verification`. Response buffering is capped at `MAX_SNAPSHOT_BYTES + 8192`.

Peer forwarding (`Server.startPeerForward`) connects to the peer's advertised `host:port`, rewrites the request target back to the original `req.target`, adds `X-Eggs-Forwarded: 1`, and then uses the same connection state machine for streaming/WebSockets. `peer_forwards_total` increments after resolve + socket init, and `peer_forward` is logged.

Periodic backup (`Server.backupEgg`): only for `warm` slots when S3 is enabled and `backup_interval_ms > 0`; sends fire-and-forget `POST /__eggs/checkpoint` (`PRAGMA wal_checkpoint(PASSIVE)` in the bootstrapper), immediately uploads only `egg.db`, increments `s3_backups_total` only on success, logs `s3_backup` / `s3_backup_error`. `-wal`/`-shm` are never uploaded.

---

## 7. Internal Bootstrapper Protocol (`runtime/egg_boot.js`)

| Endpoint | Method | Bootstrapper Behavior |
|---|---|---|
| `/__eggs/health` | `GET` | `200 "ok"` |
| `/__eggs/checkpoint` | `POST` | `db.execNoArgs("PRAGMA wal_checkpoint(PASSIVE)")`; `200 "checkpoint_ok"` or `500 "checkpoint_error"` (logs error) |
| `/__eggs/alarm` | `POST` | `await mod.onAlarm(ctx)` if exported; `200 "alarm_ok"` or `500 "alarm_error"` (logs error) |
| `/__eggs/hibernate` | `POST` | Once: optional `onHibernate(ctx)`, `PRAGMA wal_checkpoint(TRUNCATE)`, `db.close()`, `setTimeout(process.exit(0), 5)`; returns `200 "hibernating"` |

Other methods/paths fall through to `mod.fetch(req, ctx)`. The bootstrapper wraps `http.serve(url, method, body, headers)` into `{url, method, body, headers, text(), json()}` and exposes `{id, db, setAlarm(), cancelAlarm()}` as `ctx`.

---

## 8. Directory Layout

```text
eggs/
├── ARCHITECTURE.md           # This document
├── LICENSE                   # Mozilla Public License 2.0 (MPL-2.0)
├── Makefile                  # build, install, fmt, test, ci, fuzz, cov, doctor
├── README.md                 # Overview, benchmarks & quickstart
├── build.zig                 # Zig 0.17.1 build (eggs, fuzz, tests, -Dio_uring, -Dstrip)
├── build.zig.zon             # Package manifest (fetches libxev via git URL)
├── assets/
│   ├── eggs-logo.png
│   ├── eggs-mascot.jpg
│   └── eggs-mascot.png
├── bench/
│   └── vs-workerd/           # Reproducible SQLite actor benchmark vs Cloudflare workerd
├── docs/                     # Diátaxis-organized documentation
│   ├── index.md              # Documentation home (links by user intent)
│   ├── README.md             # Doc types, front matter, and templates
│   ├── tutorials/            # Learning-oriented: getting-started, first AI agent
│   ├── how-to/               # Task-oriented: write, alarms, permissions, deploy, S3, observe, troubleshoot
│   ├── reference/            # Lookup-oriented: API/CLI, runtime API, bootstrapper, observability, limits
│   └── explanation/          # Understanding-oriented: model, S3 leases, alarms, AI agent architecture
├── examples/
│   ├── counter.js            # Stateful SQLite counter Egg
│   ├── chat.js               # WebSocket + SQLite + alarm + streaming endpoints Egg
│   ├── kanban/               # Real-time multi-tenant Kanban workspace example
│   └── multi-agent/          # 3-agent (coordinator, researcher, writer) pipeline + verify.sh
├── runtime/
│   └── egg_boot.js           # Fairyfly bootstrapper (SQLite WAL + WS + alarms + hibernate)
├── src/
│   ├── main.zig              # Daemon entrypoint, signal handlers, `eggs deploy` CLI
│   ├── unit_tests.zig        # Unit test root importing source files
│   ├── fuzz_tests.zig        # Deterministic seed-driven fuzzer runner
│   ├── testing/
│   │   └── fuzz.zig          # Fuzzing helpers / PRNG harness
│   ├── core/
│   │   ├── config.zig        # Caps, CLI/deploy arg parsing
│   │   ├── config_fuzz.zig   # Config parser fuzzer
│   │   ├── counting_allocator.zig # Allocation-counting test allocator
│   │   ├── log.zig           # Stack-buffered JSONL / pretty TTY event logger (stderr)
│   │   ├── pool.zig          # StaticSlotPool(N)
│   │   ├── pool_fuzz.zig     # Slot pool fuzzer
│   │   ├── ui.zig            # Banner, pretty logs, usage text, arg/deploy formatting
│   │   └── xev.zig           # libxev backend selection shim
│   ├── net/
│   │   ├── http.zig          # HTTP parser, router, WebSocket detector, request rewriting
│   │   ├── http_fuzz.zig     # HTTP parser/router fuzzer
│   │   └── server.zig        # Event loop, connection state machine, streaming, WS tunnel, hatch/sweep timers, deploy, alarms, backups
│   ├── lifecycle/
│   │   ├── egg_table.zig     # SoA EggTable, ff spawn, leases, reap/crash/hibernate handling
│   │   ├── egg_table_fuzz.zig # EggTable lifecycle fuzzer
│   │   ├── alarm.zig         # SoA AlarmTable + alarm.txt read/write/delete
│   │   └── alarm_fuzz.zig    # AlarmTable fuzzer
│   └── storage/
│       ├── lease.zig         # Egg directory layout & local epoch lease
│       ├── s3.zig            # S3/R2 endpoint parse, SigV4, CAS lease, peer check, snapshot pull/push
│       └── s3_fuzz.zig       # S3 parser/lease fuzzer
└── test/
    ├── daemon.test.sh        # Daemon integration tests
    └── run.sh                # Integration test runner
```

Unit tests are embedded in source files and imported by `src/unit_tests.zig` (`core/counting_allocator.zig`, `core/pool.zig`, `core/config.zig`, `core/ui.zig`, `net/http.zig`, `storage/lease.zig`, `storage/s3.zig`, `lifecycle/alarm.zig`, `lifecycle/egg_table.zig`).
