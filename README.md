<div align="center">

<img src="assets/eggs-mascot.png" alt="Eggs mascot" width="160" />

<h1>eggs</h1>

<p><strong>A single-binary Zig + <code>libxev</code> stateful actor daemon built for the <a href="https://www.fairyfly.dev/">Fairyfly (<code>ff</code>)</a> runtime.</strong></p>

</div>

---

Instead of V8 isolates, `eggs` isolates each stateful Egg in its own **Fairyfly OS process** with deny-by-default permissions, resource caps, Linux Landlock/seccomp (`--simple-sandbox`), `FF_WATCH_PARENT` orphan cleanup, per-egg SQLite persistence, zero-allocation HTTP streaming, WebSocket tunneling, durable alarms, multi-app routing, and optional S3/R2 snapshot sync.

## What `eggs` Does

`eggs` turns any Fairyfly (`ff`) JavaScript/TypeScript handler into **on-demand, isolated, stateful micro-instances** — one per entity ID (such as a user, tenant, chat room, AI session, or workflow):

1. **Routes by ID**: Requests to `/eggs/<id>/...` (or `/apps/<app>/eggs/<id>/...`, or with `X-Egg-Id: <id>`) are routed to that specific Egg.
2. **Hatches on demand**: If the Egg is not running, `eggs` creates its private state directory, acquires a monotonic epoch lease (local or S3/R2 CAS), pulls any existing SQLite snapshot, and spawns a dedicated `ff` OS process locked strictly to that Egg's directory, loopback port, memory/CPU caps, and Linux Landlock/seccomp sandbox.
3. **Proxies HTTP, streaming & WebSockets**: While warm, `eggs` forwards HTTP/1.1 requests, streams large bodies (`<= 4 MB` requests, unbounded responses), and tunnels WebSockets bidirectionally over a single-threaded `libxev` event loop.
4. **Hibernates to 0 MB RAM when idle**: After `--idle-ms` of inactivity (or `POST /_eggs/hibernate/<id>`), `ff` checkpoints its SQLite WAL (`PRAGMA wal_checkpoint(TRUNCATE)`), closes the database, optionally pushes the snapshot to S3/R2, and exits cleanly.
5. **Wakes on traffic or scheduled alarms**: The next request — or a durable `ctx.setAlarm(delayMs)` timer — automatically re-hatches the Egg with its SQLite state intact.
6. **Operates across nodes**: Supports periodic WAL backups (`--backup-ms`), transparent cross-node request forwarding when another node owns the lease, zero-downtime rolling reloads (`eggs deploy`), structured JSONL logs, and Prometheus metrics (`/_eggs/metrics`).

## Documentation

| Guide | Description |
|---|---|
| [Documentation Index](docs/index.md) | Overview and how `eggs` works |
| [Getting Started](docs/getting-started.md) | Build, run examples, test HTTP/WebSockets/hibernation |
| [Writing Eggs](docs/writing-eggs.md) | `fetch`, `websocket`, `onAlarm`, `onHibernate`, `ctx.db` |
| [API & CLI Reference](docs/api-reference.md) | Routing, `/_eggs/*` endpoints, status codes, CLI flags |
| [Deployment & S3 Sync](docs/deployment-and-s3.md) | Caddy/Nginx, Linux sandbox, S3/R2 conditional leases |
| [Architecture](ARCHITECTURE.md) | Internal Zig + `libxev` design, SoA tables, and state machines |

## Prerequisites

- **Zig 0.17.1**
- **Fairyfly (`ff`)** on `PATH` (or pass `--ff-bin /path/to/ff`)

## Build & Test

```sh
zig build test
zig build
```

## Quickstart

Start `eggs` with both the default counter app and the WebSocket/alarm chat app (optionally protecting `/_eggs/*` with `--admin-token`):

```sh
./zig-out/bin/eggs \
  --entry examples/counter.js \
  --app chat=examples/chat.js \
  --port 8787 \
  --idle-ms 5000 \
  --admin-token my-secret-token
```

Send requests to isolated Eggs:

```sh
# Default app: hatch & increment "alpha"
curl -s -X POST http://127.0.0.1:8787/eggs/alpha/inc   # {"id":"alpha","count":1}
curl -s -X POST http://127.0.0.1:8787/eggs/alpha/inc   # {"id":"alpha","count":2}

# Named app "chat": schedule a wake-up alarm on "room-1"
curl -s -X POST -H "Authorization: Bearer my-secret-token" \
  "http://127.0.0.1:8787/_eggs/apps/chat/alarm/room-1?in_ms=500"

# Inspect daemon stats & resident eggs
curl -s -H "Authorization: Bearer my-secret-token" http://127.0.0.1:8787/_eggs/stats
curl -s -H "Authorization: Bearer my-secret-token" http://127.0.0.1:8787/_eggs/list

# Manually hibernate "alpha" (or wait 5s for automatic idle hibernation)
curl -s -X POST -H "Authorization: Bearer my-secret-token" \
  http://127.0.0.1:8787/_eggs/hibernate/alpha

# Re-hatch "alpha" — SQLite state survives hibernation
curl -s http://127.0.0.1:8787/eggs/alpha/count         # {"id":"alpha","count":2}

# Rolling deploy
./zig-out/bin/eggs deploy --target http://127.0.0.1:8787 --app default --entry ./examples/counter.js --token my-secret-token
```

### Optional S3/R2 Snapshot & Conditional Lease Sync

```sh
./zig-out/bin/eggs \
  --entry examples/counter.js \
  --s3-endpoint http://127.0.0.1:9000 \
  --s3-bucket eggs-state \
  --s3-access-key minioadmin \
  --s3-secret-key minioadmin \
  --node-id node-1
```
