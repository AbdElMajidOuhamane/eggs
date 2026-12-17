# `eggs`

A TigerStyle Zig + `libxev` stateful-cell daemon (`celld` architecture) built for the **Fairyfly (`ff`)** runtime.

Instead of V8 isolates, `eggs` isolates each stateful Egg in its own **Fairyfly OS process** with deny-by-default permissions, resource caps, Linux Landlock/seccomp (`--simple-sandbox`), `FF_WATCH_PARENT` orphan cleanup, per-egg SQLite persistence, zero-allocation HTTP streaming, WebSocket tunneling, durable alarms, multi-app routing, and optional S3/R2 snapshot sync.

## Documentation

| Guide | Description |
|---|---|
| [Documentation Index](docs/index.md) | Overview and how `eggs` works |
| [Getting Started](docs/getting-started.md) | Build, run examples, test HTTP/WebSockets/hibernation |
| [Writing Eggs](docs/writing-eggs.md) | `fetch`, `websocket`, `onAlarm`, `onHibernate`, `ctx.db` |
| [API & CLI Reference](docs/api-reference.md) | Routing, `/_eggs/*` endpoints, status codes, CLI flags |
| [Deployment & S3 Sync](docs/deployment-and-s3.md) | Caddy/Nginx, Linux sandbox, S3/R2 conditional leases |
| [Architecture](ARCHITECTURE.md) | Internal Zig + `libxev` + TigerStyle design |

## Prerequisites

- **Zig 0.17.1**
- **Fairyfly (`ff`)** on `PATH` (or pass `--ff-bin /path/to/ff`)

## Build & Test

```sh
zig build test
zig build
```

## Quickstart

Start `eggs` with both the default counter app and the WebSocket/alarm chat app:

```sh
./zig-out/bin/eggs \
  --entry examples/counter.js \
  --app chat=examples/chat.js \
  --port 8787 \
  --idle-ms 5000
```

Send requests to isolated Eggs:

```sh
# Default app: hatch & increment "alpha"
curl -s -X POST http://127.0.0.1:8787/eggs/alpha/inc   # {"id":"alpha","count":1}
curl -s -X POST http://127.0.0.1:8787/eggs/alpha/inc   # {"id":"alpha","count":2}

# Named app "chat": schedule a wake-up alarm on "room-1"
curl -s -X POST "http://127.0.0.1:8787/_eggs/apps/chat/alarm/room-1?in_ms=500"

# Inspect daemon stats & resident eggs
curl -s http://127.0.0.1:8787/_eggs/stats
curl -s http://127.0.0.1:8787/_eggs/list

# Manually hibernate "alpha" (or wait 5s for automatic idle hibernation)
curl -s -X POST http://127.0.0.1:8787/_eggs/hibernate/alpha

# Re-hatch "alpha" — SQLite state survives hibernation
curl -s http://127.0.0.1:8787/eggs/alpha/count         # {"id":"alpha","count":2}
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
