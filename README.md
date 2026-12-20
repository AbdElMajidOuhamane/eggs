<div align="center">

<img src="assets/eggs-mascot.png" alt="Eggs mascot" width="160" />

<h1>eggs</h1>

<p><strong>A single-binary Zig + <code>libxev</code> stateful actor daemon built for the <a href="https://www.fairyfly.dev/">Fairyfly (<code>ff</code>)</a> runtime.</strong></p>

</div>

---

Instead of V8 isolates, `eggs` isolates each stateful Egg in its own **Fairyfly OS process** with deny-by-default permissions, resource caps, Linux Landlock/seccomp (`--simple-sandbox`), `FF_WATCH_PARENT` orphan cleanup, per-egg SQLite persistence, fixed-buffer HTTP streaming, WebSocket tunneling, durable alarms, multi-app routing, optional S3/R2 lease + snapshot sync, periodic checkpoint backups, cross-node forwarding, rolling deploys, JSONL logs, and Prometheus metrics.

## What `eggs` Does

`eggs` turns a Fairyfly (`ff`) JavaScript/TypeScript handler into **on-demand, isolated, stateful micro-instances** — one per app + entity ID (such as a user, tenant, chat room, AI session, or workflow):

1. **Routes by ID**: Requests to `/eggs/<id>/...`, `/apps/<app>/eggs/<id>/...`, or any path with `X-Egg-Id: <id>` (optional `X-Egg-App`) are routed to that specific Egg. Path routes rewrite the forwarded target to the suffix after `<id>` and add `X-Egg-Id`; header routes keep the original target.
2. **Hatches on demand**: If the Egg is not running, `eggs` creates its private state directory (`<data_dir>/eggs/<id>/` or `<data_dir>/apps/<app>/eggs/<id>/`), optionally acquires a remote CAS lease and pulls `egg.db`, spawns a dedicated `ff` process with `runtime/egg_boot.js` and deny-by-default read/write/net/env permissions, caps, and Linux sandboxing, then writes a local monotonic `lease.txt`. It probes the loopback port every 100 ms and times out after 5 s (`504`).
3. **Proxies HTTP, streaming & WebSockets**: Forwards HTTP/1.1 requests (`Content-Length` bodies up to 4 MB; chunked request bodies are rejected), streams responses of arbitrary size through a fixed 64 KB buffer, and tunnels WebSocket upgrades bidirectionally.
4. **Hibernates when idle**: After `--idle-ms` with `in_flight == 0` (open WebSockets count as in-flight), or on `POST /_eggs/hibernate/<id>`, `eggs` sends `POST /__eggs/hibernate` to the Egg. The bootstrapper runs optional `onHibernate(ctx)`, `PRAGMA wal_checkpoint(TRUNCATE)`, `db.close()`, and exits `0` after 5 ms. If the process is still alive after 2 s, the daemon sends `SIGKILL` and counts a crash.
5. **Wakes on traffic or scheduled alarms**: The next request re-hatches an exited Egg with its `egg.db` state intact (requests during the brief exit/reap window receive `503` retry-shortly). `ctx.setAlarm(delayMs)` writes `<egg_dir>/alarm.txt`; the 100 ms sweep syncs/fires due alarms (max 16 per sweep) and hatches cold Eggs for due alarms. See [Writing Eggs](docs/writing-eggs.md#durable-alarms) for exact alarm semantics.
6. **Operates across nodes**: With both `--s3-endpoint` and `--s3-bucket` configured, supports path-style S3/R2 leases and `egg.db` snapshots with optional SigV4 signing, pre-hatch lease/pull, post-hibernate push + lease release, periodic checkpoint + upload (`--backup-ms`), and transparent peer forwarding when another node owns the active lease. Also supports rolling reloads (`eggs deploy`), structured JSONL logs, and Prometheus metrics (`/_eggs/metrics`).

## Documentation

| Guide | Description |
|---|---|
| [Documentation Index](docs/index.md) | Overview and how `eggs` works |
| [Getting Started](docs/getting-started.md) | Build, run examples, inspect local state, test HTTP/WebSockets/hibernation |
| [Writing Eggs](docs/writing-eggs.md) | Module contract, `req`/`ctx`, SQLite, WebSockets, `onAlarm`, `onHibernate`, permissions |
| [API & CLI Reference](docs/api-reference.md) | Exact routing, `/_eggs/*` endpoints, response shapes, status codes, CLI flags |
| [Deployment & S3 Sync](docs/deployment-and-s3.md) | Caddy/Nginx, Linux sandbox, S3/R2 leases + snapshots, peer forwarding, deploy, tuning |
| [Observability](docs/observability.md) | JSONL log events, Prometheus metrics, stats JSON, live Egg list |
| [Troubleshooting](docs/troubleshooting.md) | Error statuses, stale leases, alarm caveats, deploy/S3 issues |
| [Architecture](ARCHITECTURE.md) | Internal Zig + `libxev` design, state machines, buffers, and directory layout |

## Prerequisites

- **Zig 0.17.1**
- **Fairyfly (`ff`)** on `PATH` (or pass `--ff-bin /path/to/ff`)

Default `--entry` (`examples/counter.js`) and `--boot-js` (`runtime/egg_boot.js`) paths are relative to the daemon's current working directory, so run from the repository root or pass explicit paths.

## Build & Test

```sh
zig build test
zig build
# Linux epoll build if io_uring is unavailable:
# zig build -Doptimize=ReleaseFast -Dio_uring=false
```

## Quickstart

Start `eggs` with both the default counter app and a named WebSocket/alarm chat app (protecting control routes with `--admin-token` here):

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

# Inspect daemon stats, metrics & non-free eggs
curl -s -H "Authorization: Bearer my-secret-token" http://127.0.0.1:8787/_eggs/stats
curl -s -H "Authorization: Bearer my-secret-token" http://127.0.0.1:8787/_eggs/metrics
curl -s -H "Authorization: Bearer my-secret-token" http://127.0.0.1:8787/_eggs/list

# Manually hibernate "alpha" (or wait 5s for automatic idle hibernation)
curl -s -X POST -H "Authorization: Bearer my-secret-token" \
  http://127.0.0.1:8787/_eggs/hibernate/alpha

# Wait for process exit + 100ms reap sweep (otherwise a request may get 503),
# then re-hatch "alpha" — SQLite state survives hibernation
sleep 0.2
curl -s http://127.0.0.1:8787/eggs/alpha/count         # {"id":"alpha","count":2}

# Rolling deploy (entry path is resolved on the daemon's CWD)
./zig-out/bin/eggs deploy --target http://127.0.0.1:8787 --app default --entry ./examples/counter.js --token my-secret-token
```

Note: `--admin-token` protects control routes (`/_eggs/stats`, `/_eggs/metrics`, `/_eggs/list`, `/_eggs/deploy`, hibernate, and alarm endpoints); `/_eggs/health` and Egg proxy routes remain public.

### Optional S3/R2 Snapshot & Conditional Lease Sync

S3 features require both `--s3-endpoint` and `--s3-bucket`:

```sh
./zig-out/bin/eggs \
  --entry examples/counter.js \
  --s3-endpoint http://127.0.0.1:9000 \
  --s3-bucket eggs-state \
  --s3-access-key minioadmin \
  --s3-secret-key minioadmin \
  --node-id node-1 \
  --advertise-addr 127.0.0.1:8787
```

Objects are stored path-style at `/<bucket>/eggs/<app>/<id>/lease.json` and `/<bucket>/eggs/<app>/<id>/egg.db` (the app segment is `default` for the default app). See [Deployment & S3 Sync](docs/deployment-and-s3.md) for lease conflict, peer forwarding, backup, and snapshot details.

## License

Proprietary — All Rights Reserved. Reverse engineering, decompilation, disassembly, modification, and redistribution are prohibited without prior written permission. See [LICENSE](LICENSE) for full terms.
