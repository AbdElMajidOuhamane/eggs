---
title: Limits and Defaults
description: On-disk state layout, remote S3 object keys, capacity constants, and buffer/timeout limits.
type: reference
---

# Limits and Defaults

This reference lists where `eggs` stores state, how remote objects are keyed, and the fixed capacity and buffer limits compiled into the daemon.

## Local State Layout

Default app Eggs live under `<data_dir>/eggs/<id>/`; named app Eggs live under `<data_dir>/apps/<app>/eggs/<id>/`. With the default `--data-dir .eggs-data`:

```text
.eggs-data/
├── .runtime/
│   ├── egg_boot.js        # embedded process/zygote bootstrapper
│   ├── egg_pool_worker.js # embedded pool worker
│   └── ff-<hash16>        # optional fallback copy of embedded ff (standalone builds, when HOME is unset/unwritable)
├── eggs/
│   ├── alpha/
│   │   ├── egg.db        # alpha's private SQLite database
│   │   ├── egg.db-wal    # SQLite WAL sidecar (checkpointed/truncated on hibernate)
│   │   ├── egg.db-shm    # SQLite shared-memory sidecar
│   │   ├── lease.txt     # local monotonic epoch lease
│   │   └── alarm.txt     # only if an alarm is pending
│   └── beta/
│       ├── egg.db
│       └── lease.txt
└── apps/
    └── wsecho/
        └── eggs/
            └── room-1/
                ├── egg.db
                └── lease.txt
```

`<data_dir>/.runtime/` is created when either `--boot-js` or `--pool-boot-js` is not explicitly set. Startup atomically writes (temp file + rename) the embedded `egg_boot.js` and `egg_pool_worker.js` there on every launch, overwriting previous copies; an explicit `--boot-js` or `--pool-boot-js` override uses the custom path instead.

On standalone builds compiled with `-Dembed-ff`, if no valid host `ff >= 0.6.0` is found (and `--ff-bin` is not explicit), the embedded `ff` binary is named `ff-<hash16>` (first 8 bytes of its SHA-256 digest in hex) and written atomically with mode `0755` into `$HOME/.cache/eggs/ff-<hash16>`, falling back to `<data_dir>/.runtime/ff-<hash16>` when `HOME` is unset or unwritable. Existing executable files with matching byte size are reused without rewriting.

When `--max-stored-eggs <n>` is set, `eggs` counts directories directly under the app's `eggs/` directory before hatching a new Egg ID; existing Egg IDs and non-directory entries are exempt. The count includes stale directories and is only checked for new IDs (per process, zygote, and pool hatches).

`lease.txt` is written atomically via temp file + rename:

```text
epoch=1
pid=12345
acquired_ms=123456789
state=active
```

After the process exits and is reaped, the local lease is marked released:

```text
epoch=1
pid=0
released_ms=123456999
state=hibernated
```

Pool mode (`--isolation=pool`) and zygote mode (`--zygote-pool`) use the same per-Egg directories and leases. In pool mode, a single worker process may host several Eggs, each with its own directory, SQLite database, and lease.

## Remote Object Keys

Keys always include the app name, including `default`:

| Object | Key |
|---|---|
| Remote lease | `/<bucket>/eggs/<app>/<id>/lease.json` |
| SQLite snapshot | `/<bucket>/eggs/<app>/<id>/egg.db` |
| Snapshot epoch marker | `/<bucket>/eggs/<app>/<id>/snapshot.json` |
| WAL manifest | `/<bucket>/eggs/<app>/<id>/manifest.json` |
| WAL segment | `/<bucket>/eggs/<app>/<id>/wal/<base_epoch>/<seq>.wal` |
| Remote alarm | `/<bucket>/eggs/<app>/<id>/alarm.json` |

Payload shapes:

```json
{"epoch":2,"node":"node-1","region":"default","addr":"10.0.0.11:8787","pid":1234,"acquired_ms":123456789,"expires_ms":123456789,"state":"active"}
```

```json
{"epoch":2}
```

```json
{"base_epoch":2,"wal_seq":3,"frame_count":12,"page_size":4096}
```

```json
{"app":"default","id":"alpha","fire_at_ms":1700000000000,"region":"default"}
```

Only `egg.db` is uploaded as a snapshot; SQLite `-wal` and `-shm` sidecar files are never uploaded as files. Whenever a snapshot is pushed with a non-zero epoch, `snapshot.json` (`{"epoch":N}`) is written and `manifest.json` is reset to `wal_seq: 0` so older WAL segments cannot be replayed on top of the new snapshot. During periodic backups, incremental WAL frames are extracted from `egg.db-wal` and uploaded as `wal/<base_epoch>/<seq>.wal` segments alongside `manifest.json`. On pull, `manifest.json` is ignored when its `base_epoch` is older than `snapshot.json`'s epoch or when `base_epoch >= current lease epoch`; at most `MAX_WAL_SEGMENTS` (128) segments are fetched and their combined size must stay within `MAX_SNAPSHOT_BYTES` (32 MB).

## Capacity Limits

`eggs` uses static preallocated pools and fixed-size buffers for predictable memory and latency:

| Constant | Default | Effect |
|---|---|---|
| `MAX_EGGS` | `128` | Maximum non-free Egg slots (`hatching`/`warm`/`hibernating`) and Egg entries tracked per node |
| `MAX_CONNS` | `128` | Maximum concurrent client connections in the slot pool (`Conn` array) |
| `MAX_APPS` | `16` | Maximum total apps including `default` (so at most 15 extra `--app` registrations) |
| `MAX_REGION_PEERS` | `16` | Maximum `--region-peer` entries (also implicitly allowed as peer forward targets) |
| `MAX_ALLOWED_PEERS` | `16` | Maximum `--allow-peer` entries |
| `MAX_ALARMS` | `256` | Maximum active entries in the in-memory alarm table |
| `MAX_EGG_ID_LEN` | `64` | Maximum Egg ID length |
| `MAX_APP_NAME_LEN` | `32` | Maximum app name length |
| `READ_BUF_SIZE` | `32768` (32 KB) | Client read buffer / request streaming chunk / header limit buffer |
| `WRITE_BUF_SIZE` | `65536` (64 KB) | Response streaming buffer and rewritten forward-request buffer |
| `MAX_REQ_BODY_BYTES` | `4 * 1024 * 1024` (4 MB) | Maximum request `Content-Length` |
| `MAX_SNAPSHOT_BYTES` | `32 * 1024 * 1024` (32 MB) | Maximum S3 snapshot upload size, WAL inspection size, and accumulated WAL-tail download size (download response cap is this plus 8 KB) |
| `MAX_WAL_SEGMENTS` | `128` | Maximum WAL segments fetched from S3 per manifest replay |
| `--max-stored-eggs` (`max_stored_eggs`) | `0` | Per-app stored Egg directory cap; `0` means unlimited. Counts directories directly under the app's `eggs/` directory; existing Egg IDs are exempt |
| `MAX_ADMIN_TOKEN_LEN` | `256` | Maximum `--admin-token` / deploy `--token` length |
| `MAX_KEEP_ALIVE_REQS` | `4096` | Maximum reuse count for HTTP keep-alive connections (direct and eligible proxied responses) |
| `MAX_PATH_BYTES` | `1024` | Fixed buffer size for Egg directory, DB, boot/entry paths, and deploy entry length limit |
| `MAX_ENV_VAL_BYTES` | `1024` | Reserved constant in `config.zig` (currently not referenced elsewhere) |
| `MAX_ALARM_DELAY_MS` | `365 * 24 * 3600 * 1000` | Maximum delay accepted by `/_eggs/.../alarm?in_ms=` (365 days) |
| `MAX_ZYGOTES` | `64` | Maximum standby zygote slots (`--zygote-pool` target is per app, max 32) |
| `MAX_POOL_WORKERS` | `16` | Maximum pool-mode worker process slots (`--pool-workers` max 16) |
| `MAX_MIGRATIONS` | `32` | Maximum in-flight entries in the migration table |
| `MAX_WAKE_QUEUE_BYTES` | `16384` (16 KB) | Per-connection buffered wake queue for a parked WebSocket |
| `MAX_WAKE_QUEUE_FRAMES` | `16` | Per-connection buffered frame count for a parked WebSocket (overflow closes with code 1013) |
| `MAX_POOL_SOCKETS` | `MAX_CONNS` (`128`) | Maximum idle keep-alive TCP sockets in each pool (`UpstreamPool` and `PeerPool`) |
| `MAX_S3_JOBS` (`s3_worker.zig`) | `64` | Maximum queued/in-flight async S3 jobs before backpressure rejects submissions |
| `MAX_S3_DONE` (`s3_worker.zig`) | `128` | Completion ring buffer capacity (`MAX_S3_JOBS * 2`) preventing overflow |
| `S3_WORKER_THREADS` (`s3_worker.zig`) | `4` | Background worker threads executing blocking S3/R2 HTTP/TLS operations |
| `MAX_SCANNED_ALARMS` (`s3_worker.zig`) | `32` | Maximum remote `alarm.json` entries returned per periodic `ListObjectsV2` scan |
| `MAX_DNS_HOST_LEN` (`s3.zig`) | `253` | Maximum hostname length accepted by `resolveHostPort` |
| `MAX_DNS_RESULTS` (`s3.zig`) | `32` | Maximum `addrinfo` entries inspected per DNS lookup |
| `MAX_S3_HEADERS` (`s3.zig`) | `128` | Maximum HTTP response headers accepted from S3/R2 |
| `MAX_CHUNKS` (`s3.zig`) | `65536` | Maximum chunks accepted when decoding `Transfer-Encoding: chunked` S3/R2 responses |
| `MAX_WAL_FRAMES` | `4096` | Maximum SQLite WAL frames inspected per WAL parse/delta |
| `MAX_ETAG_LEN` | `128` | Maximum stored S3 ETag length; ETag values must be non-empty non-space printable ASCII (`0x21`–`0x7e`) or they are ignored/rejected as invalid conditional headers |
| Path segment cap (`http.zig`) | `256` | Maximum `/`-separated path segments accepted in a request target (request validation) |
| `MAX_PATH_ENTRIES` (`runtime_assets.zig`) | `256` | Maximum `PATH` entries inspected when auto-detecting `ff` |
| `PROBE_TIMEOUT_MS` (`runtime_assets.zig`) | `1000` | Timeout for the `ff --version` probe (and its stdout/stderr read) |
| `MIN_FF_VERSION` (`runtime_assets.zig`) | `0.6.0` | Minimum Fairyfly version accepted by the startup `ff --version` check |
| `MAX_CONTEXTS` (runtime pool worker) | `64` | LRU Egg context cap inside `runtime/egg_pool_worker.js` |

### Timeouts and Intervals

| Constant | Default | Effect |
|---|---|---|
| `SWEEP_INTERVAL_MS` | `100` | Lifecycle/reap/alarm/backup/WS-hibernation/lease/scan sweep timer interval |
| `HATCH_PROBE_INTERVAL_MS` | `1` | Dedicated `hatch_timer` probe interval while an Egg is hatching |
| `HATCH_TIMEOUT_MS` | `5000` | Time to wait for an Egg's loopback port before `SIGKILL` + `504` (also zygote/worker readiness timeout) |
| `HIBERNATE_GRACE_MS` | `2000` | Grace period after hibernate request before `SIGKILL` |
| `HEADER_READ_TIMEOUT_MS` | `10000` | Stalled client request-head timeout (both idle gap and total time from the first byte) |
| `BODY_IO_TIMEOUT_MS` | `30000` | Stalled request-body/upstream/response/parking/waking/reconnecting I/O timeout |
| `KEEP_ALIVE_IDLE_TIMEOUT_MS` | `15000` | Idle timeout for a reused client keep-alive connection |
| `UPSTREAM_POOL_IDLE_MS` | `10000` | Idle expiry for pooled upstream Egg keep-alive sockets |
| `S3_IO_TIMEOUT_SEC` | `10` | Connect, send, and receive timeout for S3 requests |
| `INTERNAL_IO_TIMEOUT_SEC` | `2` | Socket timeout for daemon↔Egg internal control requests |
| `LEASE_TTL_MS` | `60000` | Remote S3 lease expiration TTL written to `expires_ms` |
| `LEASE_RENEW_MS` | `20000` | Interval between remote lease renewals for warm Eggs |
| `SHUTDOWN_DRAIN_MAX_POLLS` (`server.zig`) | `80` | Max `25 ms` shutdown drain polls (up to `2000 ms`) for hibernating actors and async S3 pushes/lease releases on `SIGTERM` |
| `WS_HIBERNATE_KEEPALIVE_MS` | `15000` | SSE comment keepalive interval for parked SSE connections |

Each preallocated `Conn` contains a 32 KB read buffer, a 64 KB write buffer, a 16 KB hibernated-connection wake queue, and a 132-byte parked-pong buffer (about 112 KB of buffers plus struct/completions and parked-connection metadata), so a full pool of 128 connections preallocates roughly 14 MB of buffers.

## Related

- [API & CLI Reference](api-and-cli.md) — flags, routes, status codes, and startup checks.
- [Bootstrapper Endpoints](bootstrapper-endpoints.md) — internal `/__eggs/*` routes.
- [Sync State with S3](../how-to/sync-state-with-s3.md) — S3 configuration.
- [How `eggs` Works](../explanation/how-eggs-works.md) — architecture context.
