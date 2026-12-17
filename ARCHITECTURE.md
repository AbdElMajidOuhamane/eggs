# `eggs` Architecture — Fairyfly `celld` Edition

`eggs` is a single-binary, TigerStyle Zig + `libxev` stateful-cell daemon built specifically for the **Fairyfly (`ff`)** JavaScript/TypeScript runtime. It implements the `celld` (bucket-backed / SQLite-backed Durable Object) architecture while replacing V8 isolates with **Fairyfly's native process-level isolation model**, requiring **zero changes** to the Fairyfly runtime.

---

## 1. `celld` vs. `eggs`

| Dimension | `celld` (Deno / Cloudflare) | `eggs` (Fairyfly) |
|---|---|---|
| **Language / Event Loop** | Rust + Tokio | **Zig 0.17.1 + `libxev`** (`io_uring` / `epoll` on Linux, `kqueue` on macOS) |
| **Unit of Compute** | Cell (Durable Object) | **Egg** (Stateful Actor) |
| **Isolation Boundary** | V8 Isolate (~4 MB RAM) | **Isolated `ff` OS Process** (QuickJS-ng, ~5 MB RSS, ~10 ms cold start) |
| **Capability Security** | V8 isolate sandbox | **Fairyfly deny-by-default CLI permissions** + resource budgets + Linux Landlock/seccomp (`--simple-sandbox`) |
| **Orphan Prevention** | In-process handle | **`FF_WATCH_PARENT=<eggs_pid>`** (500 ms kernel watchdog inside `ff`) |
| **Per-Cell Storage** | Private SQLite database | **Private SQLite database** (`egg.db`, WAL mode) |
| **Coordination / Fencing** | S3 conditional writes + epoch | **Monotonic Epoch Lease** (local `lease.txt` or S3/R2 `If-None-Match` / `If-Match` CAS) |
| **Snapshot Sync** | S3 + LTX replication | **S3/R2 HTTP/1.1 + AWS SigV4** (`pullSnapshot` pre-hatch, `pushSnapshot` post-hibernate) |
| **Streaming & WebSockets** | Hyper + Tokio | **Zero-alloc chunked streaming** (up to 4 MB req / unbounded resp) + **bidirectional WebSocket tunnel** |
| **Scheduled Wake-Ups** | Durable Object Alarms | **SoA `AlarmTable`** + `ctx.setAlarm(ms)` / `onAlarm(ctx)` |
| **Multi-App** | Bundle router | **`--app <name>=<path>`** (up to `MAX_APPS = 16`) + `/apps/<app>/eggs/<id>/...` |

---

## 2. Fairyfly Isolation Model (No V8 Isolates)

Instead of embedding V8 and multiplexing isolates in one heap, `eggs` spawns one dedicated `ff` OS process per active Egg. Every Egg process is launched with **deny-by-default** permissions:

| Flag | Enforcement |
|---|---|
| `--allow-read=<egg_dir>,<entry_dir>,<boot_dir>` | Egg can only read its own state directory, the app module directory, and `runtime/` |
| `--allow-write=<egg_dir>` | Egg can **only** write to its own state directory (`egg.db`, `-wal`, `-shm`, `alarm.txt`) |
| `--allow-net=127.0.0.1:<port>` | Egg can **only** bind its assigned loopback port (plus optional `--allow-net` / `--deny-private-net`) |
| `--allow-env=EGG_ID,EGG_PORT,EGG_DB,EGG_ENTRY,EGG_DIR` | Host environment is hidden from JS `process.env` |
| `--max-heap`, `--max-stack` | Caps QuickJS heap (default `32MB`) and JS stack (default `1MB`) |
| `--cpu-budget` | Interrupts runaway synchronous JS loops (default `500` ms) |
| `--max-log-bytes`, `--max-connections` | Caps `console.*` output and per-Egg HTTP connections |
| `--simple-sandbox` | On Linux: `PR_SET_NO_NEW_PRIVS` + Landlock LSM + seccomp-bpf (allows `io_uring_enter`, blocks `execve`, `ptrace`, `mount`, `bpf`, etc.) |
| `FF_WATCH_PARENT=<eggs_pid>` | If `eggs` dies unexpectedly (even `SIGKILL`), `ff` exits within 500 ms |

---

## 3. TigerStyle + Data-Oriented Design

1. **Fixed-Capacity Preallocated Pools (`src/pool.zig`)**
   - `StaticSlotPool(N)` maintains an `O(1)` free-index stack and a `[N / 64]u64` bitset with paired invariants (`free_len + in_use_count == N`, no double-free, no OOB).
   - Compile-time caps (`src/config.zig`): `MAX_EGGS = 128`, `MAX_CONNS = 128`, `MAX_APPS = 16`, `MAX_ALARMS = 256`, `READ_BUF_SIZE = 32768`, `WRITE_BUF_SIZE = 65536`, `MAX_REQ_BODY_BYTES = 4 MB`.
2. **Struct-of-Arrays (SoA) Tables (`src/egg_table.zig`, `src/alarm.zig`)**
   - Hot columns (`states`, `app_idx`, `ports`, `in_flight`, `pids`, `last_active_ms`, `epochs`, `fire_at_ms`) are contiguous arrays scanned by the router and 100 ms sweep timer.
   - Cold columns (`ids`, `egg_dirs`, `etags`) are only touched during hatch, reap, and `/_eggs/list`.
3. **Zero Steady-State Hot-Path Allocations (`src/server.zig`)**
   - `Server` preallocates all `MAX_CONNS` `Conn` structs (with `read_buf`, `write_buf`, and `xev.Completion` structs) once at startup.
   - HTTP parsing (`src/http.zig`), large request/response body streaming, and WebSocket tunneling operate strictly on those preallocated buffers.

---

## 4. `libxev` Event Loop, Streaming & WebSocket Tunneling

All networking and lifecycle orchestration run on a **single-threaded `xev.Loop`** (`io_uring` or `epoll` on Linux, `kqueue` on macOS).

### Connection State Machine (`ConnState`)

```text
free ──▶ reading_client
            ├──(/_eggs/* control)──────────────────────▶ writing_client ──▶ closing ──▶ free
            └──(/eggs/<id> or /apps/<app>/eggs/<id>)
                  ├──(hatching)──▶ waiting_hatch ──(ready)──▶ connecting_upstream
                  └──(warm)─────────────────────────────────▶ connecting_upstream
                                                                     │
                                                              writing_upstream
                                                                ├──(is_websocket)──▶ tunneling (bidirectional) ──▶ closing
                                                                ├──(body > head)───▶ streaming_req_body ──▶ reading_upstream
                                                                └──(body <= head)──▶ reading_upstream ◀──▶ writing_client ──▶ closing
```

- **Streaming Bodies**: Request bodies up to `4 MB` stream in `32 KB` chunks (`streaming_req_body` <-> `writing_req_body`); upstream responses of arbitrary size stream in `64 KB` chunks (`reading_upstream` <-> `writing_client`) with zero heap allocations.
- **WebSocket Tunneling**: When `Upgrade: websocket` is detected, `buildForwardRequest` preserves `Connection` and `Upgrade` headers, and `enterTunnel` arms concurrent `client_tcp.read` (`comp`) and `upstream_tcp.read` (`up_comp`) loops forwarding raw frames in both directions.

---

## 5. Egg Lifecycle & Durable Alarms

```mermaid
stateDiagram-v2
    [*] --> free
    free --> hatching: "Request or due Alarm\n(acquire lease + pull S3 + spawn ff)"
    hatching --> warm: "Loopback port ready\n(flush waiters + pending alarm)"
    hatching --> free: "Hatch timeout (>5s)\n(SIGKILL + 504)"
    warm --> hibernating: "Idle >= idle_timeout_ms\nor POST /_eggs/hibernate"
    hibernating --> free: "WAL checkpoint + exit 0\n(push S3 + release lease)"
```

- **Durable Alarms (`src/alarm.zig`)**:
  - JS calls `ctx.setAlarm(delayMs)` (writes `<egg_dir>/alarm.txt`) or clients call `POST /_eggs/alarm/<id>?in_ms=<N>`.
  - The 100 ms sweep timer syncs `alarm.txt` into `AlarmTable` and pops due alarms (`fire_at_ms <= nowWallMs()`).
  - If the Egg is hibernated (`free`), `eggs` hatches it and dispatches `POST /__eggs/alarm`, invoking `mod.onAlarm(ctx)`.

---

## 6. S3/R2 Conditional Leasing & Snapshot Sync (`src/storage.zig`)

When `--s3-endpoint` and `--s3-bucket` are set:
1. **Acquire CAS Lease**: `GET /<bucket>/eggs/<app>/<id>/lease.json` -> `PUT` incremented `epoch` with `If-None-Match: *` (new) or `If-Match: <etag>` (existing). A `412 Precondition Failed` aborts hatch with `409 Conflict` to prevent split-brain.
2. **Pre-Hatch Pull**: `GET /<bucket>/eggs/<app>/<id>/egg.db` -> atomically written to local `egg.db` before spawning `ff`.
3. **Post-Hibernate Push**: After `ff` checkpoints WAL and exits `0`, `eggs` uploads `egg.db` via `PUT` and releases the remote lease (`state: "hibernated"`).

All S3 requests are signed with pure-Zig **AWS SigV4** (`Sha256` + `HmacSha256`) when `--s3-access-key` and `--s3-secret-key` are provided.

---

## 7. Directory Layout

```text
eggs/
├── build.zig             # Zig 0.17.1 build (eggs binary + unit tests + -Dio_uring)
├── build.zig.zon         # Package manifest (local vendored libxev)
├── ARCHITECTURE.md       # This document
├── README.md             # Quickstart & CLI usage
├── runtime/
│   └── egg_boot.js       # Unmodified-ff bootstrapper (SQLite + WS + alarms + hibernate)
├── examples/
│   ├── counter.js        # Minimal stateful SQLite counter Egg
│   └── chat.js           # WebSocket + SQLite + Alarm + Streaming Egg
└── src/
    ├── main.zig              # CLI entrypoint, signal handlers, clean shutdown
    ├── unit_tests.zig        # Unit test root
    ├── core/
    │   ├── config.zig        # Compile-time caps, multi-app & S3 CLI parser
    │   ├── log.zig           # Zero-alloc structured JSONL event logger
    │   ├── pool.zig          # TigerStyle StaticSlotPool(N)
    │   └── xev.zig           # libxev backend selector (io_uring/epoll/kqueue)
    ├── net/
    │   ├── http.zig          # Zero-alloc HTTP/1.1 parser, multi-app router, WS detector
    │   └── server.zig        # libxev event loop, streaming, WS tunnel, 100ms sweep
    ├── lifecycle/
    │   ├── egg_table.zig     # SoA EggTable & ff process lifecycle
    │   └── alarm.zig         # SoA AlarmTable & alarm.txt persistence
    └── storage/
        ├── lease.zig         # Per-egg directory & local monotonic epoch lease
        └── s3.zig            # S3/R2 SigV4 client, CAS leases, snapshot pull/push
```
