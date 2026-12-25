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
├── eggs/
│   ├── alpha/
│   │   ├── egg.db        # alpha's private SQLite database
│   │   ├── lease.txt     # local monotonic epoch lease
│   │   └── alarm.txt     # only if an alarm is pending
│   └── beta/
│       ├── egg.db
│       └── lease.txt
└── apps/
    └── chat/
        └── eggs/
            └── room-1/
                ├── egg.db
                ├── lease.txt
                └── alarm.txt
```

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

## Remote Object Keys

Keys always include the app name, including `default`:

| Object | Key |
|---|---|
| Remote lease | `/<bucket>/eggs/<app>/<id>/lease.json` |
| SQLite snapshot | `/<bucket>/eggs/<app>/<id>/egg.db` |

Only `egg.db` is uploaded; SQLite `-wal` and `-shm` sidecar files are never uploaded.

## Capacity Limits

`eggs` uses static preallocated pools and fixed-size buffers for predictable memory and latency:

| Constant | Default | Effect |
|---|---|---|
| `MAX_EGGS` | `128` | Maximum non-free Egg slots (`hatching`/`warm`/`hibernating`) and `ff` processes tracked per node |
| `MAX_CONNS` | `128` | Maximum concurrent client connections in the slot pool |
| `MAX_APPS` | `16` | Maximum total apps including `default` (so at most 15 extra `--app` registrations) |
| `MAX_ALARMS` | `256` | Maximum active entries in the in-memory alarm table |
| `MAX_EGG_ID_LEN` | `64` | Maximum Egg ID length |
| `MAX_APP_NAME_LEN` | `32` | Maximum app name length |
| `READ_BUF_SIZE` | `32768` (32 KB) | Client read buffer / request streaming chunk / header limit buffer |
| `WRITE_BUF_SIZE` | `65536` (64 KB) | Response streaming buffer and rewritten forward-request buffer |
| `MAX_REQ_BODY_BYTES` | `4 * 1024 * 1024` (4 MB) | Maximum request `Content-Length` |
| `MAX_SNAPSHOT_BYTES` | `32 * 1024 * 1024` (32 MB) | Maximum S3 snapshot upload size (download response cap is this plus 8 KB) |
| `MAX_ADMIN_TOKEN_LEN` | `256` | Maximum `--admin-token` / deploy `--token` length |
| `MAX_KEEP_ALIVE_REQS` | `128` | Maximum reuse count for HTTP keep-alive on direct control/error responses |
| `HATCH_TIMEOUT_MS` | `5000` | Time to wait for an Egg's loopback port before `SIGKILL` + `504` |
| `HIBERNATE_GRACE_MS` | `2000` | Grace period after hibernate request before `SIGKILL` |
| `SWEEP_INTERVAL_MS` | `100` | Lifecycle/reap/alarm/backup sweep timer interval |
| `MAX_PATH_BYTES` | `1024` | Fixed buffer size for Egg directory, DB, boot/entry paths, and deploy entry length limit |
| `MAX_ENV_VAL_BYTES` | `1024` | Reserved constant in `config.zig` (currently not referenced elsewhere) |

Each preallocated `Conn` contains a 32 KB read buffer and 64 KB write buffer (96 KB of I/O buffers plus struct/completions), so a full pool of 128 connections preallocates roughly 12 MB of buffers.

## Related

- [API & CLI Reference](api-and-cli.md) — flags, routes, and status codes.
- [Sync State with S3](../how-to/sync-state-with-s3.md) — S3 configuration.
- [How `eggs` Works](../explanation/how-eggs-works.md) — architecture context.
