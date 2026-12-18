<p align="center">
  <img src="../assets/eggs-mascot.png" alt="Eggs mascot" width="120" />
</p>

# `eggs` Documentation

`eggs` is a single-binary Zig + `libxev` stateful actor daemon built for the **Fairyfly (`ff`)** JavaScript/TypeScript runtime.

## What `eggs` Does

In a traditional stateless backend, every request hits a shared server and queries a shared database. `eggs` takes a different approach: you write a Fairyfly module (`export default { fetch(req, ctx) }`), and `eggs` turns every entity ID into its own **isolated, stateful, scale-to-zero process**:

```text
Client (HTTP / WebSocket)
   │
   ▼
eggs daemon (Zig + libxev)
   ├── /eggs/<id>/... or /apps/<app>/eggs/<id>/... or X-Egg-Id header
   ├── Checks local EggTable; if S3 endpoint + bucket are configured,
   │   also checks the remote lease.json
   │     ├── Active lease owned by peer? ──▶ Forwards request to peer
   │     ├── Cold? ────────────────────────▶ Optional snapshot pull,
   │     │                                    spawns isolated ff process
   │     └── Warm? ────────────────────────▶ Proxies HTTP / streams / tunnels WS
   │
   ▼
Isolated ff process (127.0.0.1:<port>)
   ├── runtime/egg_boot.js opens <data_dir>/.../eggs/<id>/egg.db
   ├── Permissions/caps: --allow-read/write/net/env, --max-heap, --max-stack,
   │   --cpu-budget, --max-log-bytes, --max-connections, Linux --simple-sandbox
   └── On idle/control hibernate: optional onHibernate,
       PRAGMA wal_checkpoint(TRUNCATE), db.close(), exit 0
       Then daemon optionally uploads egg.db and marks remote lease hibernated
```

Specifically, `eggs` provides:

- **Process-level isolation**: Each active Egg runs in its own `ff` OS process (QuickJS-ng) with deny-by-default permissions, memory/CPU/log/connection caps, `FF_WATCH_PARENT` orphan cleanup, and Linux Landlock/seccomp (`--simple-sandbox`, enabled by default on Linux only).
- **Per-Egg SQLite database**: Every Egg gets its own `egg.db` opened by `runtime/egg_boot.js`; state survives hibernation and, when S3 sync is enabled, is pulled/pushed as an `egg.db` snapshot.
- **HTTP, streaming & WebSockets**: Proxies HTTP/1.1 with `Content-Length` request bodies up to 4 MB, streams arbitrary-size responses through fixed 32 KB/64 KB buffers, rejects chunked request bodies, and tunnels WebSocket upgrades bidirectionally.
- **Alarms**: `ctx.setAlarm(delayMs)` writes `<egg_dir>/alarm.txt`; the daemon's 100 ms sweep syncs and fires due alarms (max 16 per sweep), hatching cold Eggs for due alarms.
- **Automatic hibernation**: Idle warm Eggs (`in_flight == 0` for `--idle-ms`, or manual hibernate) run the bootstrapper checkpoint/close and exit. The daemon sends `SIGKILL` if the process has not exited after 2 s.
- **Multi-app, multi-node & operations**: Up to 16 total apps including `default` (`--entry` plus at most 15 `--app` flags), path-style S3/R2 lease + snapshot sync with SigV4 (HTTP/HTTPS), periodic checkpoint + `egg.db` upload (`--backup-ms`, only with S3 enabled), peer forwarding via `X-Eggs-Forwarded`, zero-downtime rolling reloads (`eggs deploy`), JSONL logs, Prometheus metrics, and optional `--admin-token` protection for control routes.

## How to Use

### 1. Build `eggs`

```sh
zig build -Doptimize=ReleaseFast
```

Linux can select epoll instead of `io_uring` with `-Dio_uring=false`.

### 2. Write an Egg (`app.js`)

```js
export default {
  async fetch(req, ctx) {
    ctx.db.execNoArgs("CREATE TABLE IF NOT EXISTS hits (n INTEGER)");
    ctx.db.execNoArgs("INSERT INTO hits (n) VALUES (1)");
    const row = ctx.db.row("SELECT COUNT(*) AS total FROM hits");
    return Response.json({ id: ctx.id, hits: row.total });
  },
};
```

### 3. Start the Daemon

```sh
./zig-out/bin/eggs --entry app.js --port 8787 --idle-ms 5000 --admin-token my-secret
```

### 4. Send Requests by Egg ID

```sh
# Each ID gets its own isolated process and SQLite database
curl -s http://127.0.0.1:8787/eggs/user-1/   # {"id":"user-1","hits":1}
curl -s http://127.0.0.1:8787/eggs/user-1/   # {"id":"user-1","hits":2}
curl -s http://127.0.0.1:8787/eggs/user-2/   # {"id":"user-2","hits":1}

# Check resident Eggs, metrics, or manually hibernate (Bearer token required for protected routes)
curl -s -H "Authorization: Bearer my-secret" http://127.0.0.1:8787/_eggs/list
curl -s -H "Authorization: Bearer my-secret" http://127.0.0.1:8787/_eggs/metrics
curl -s -X POST -H "Authorization: Bearer my-secret" http://127.0.0.1:8787/_eggs/hibernate/user-1
# Wait briefly for process exit + 100ms reap sweep before requesting user-1 again
```

### 5. Deploy Updates Without Downtime

```sh
./zig-out/bin/eggs deploy --target http://127.0.0.1:8787 --app default --entry ./app_v2.js --token my-secret
```

The daemon resolves `--entry` relative to its own current working directory.

## Guides

| Document | What you'll learn |
|---|---|
| [Getting Started](getting-started.md) | Build `eggs`, run single/multi-app examples, test HTTP, WebSockets, alarms, and hibernation |
| [Writing Eggs](writing-eggs.md) | Module contract, `req`/`ctx`, SQLite, WebSockets, durable alarms, hooks, and permissions |
| [API & CLI Reference](api-reference.md) | Exact routing, `/_eggs/*` control endpoints, status codes, metrics, and all CLI flags |
| [Deployment & S3 Sync](deployment-and-s3.md) | Reverse proxies, Linux sandboxing, S3/R2 lease + snapshot flow, peer forwarding, rolling deploy, compile-time tuning |
| [Observability](observability.md) | JSONL log events, Prometheus metrics, stats fields, and live Egg listing |
| [Troubleshooting](troubleshooting.md) | Failure statuses, S3/lease recovery, alarm caveats, deploy path issues, and internal endpoint notes |
| [Architecture](../ARCHITECTURE.md) | Internal Zig + `libxev` design, state machines, buffers, and directory layout |
