---
title: How eggs Works
description: Understand the actor model, process/pool isolation, per-Egg state, hibernation, and lifecycle behind eggs.
type: explanation
---

# How `eggs` Works

`eggs` is a single-binary Zig + `libxev` stateful actor daemon built for the **Fairyfly (`ff`)** JavaScript/TypeScript runtime.

## The Actor Model

In a traditional stateless backend, every request hits a shared server and contends on a shared database. `eggs` turns a Fairyfly module (`export default { fetch(req, ctx) }`) into **on-demand, OS-isolated, scale-to-zero stateful actors** — one per `(app, id)` in the default process mode:

```text
Client (HTTP / WebSocket / SSE)
   │
   ▼
eggs daemon (Zig + libxev)
   ├── /eggs/<id>/... or /apps/<app>/eggs/<id>/... or X-Egg-Id header
   ├── Blocks /__eggs/* on Egg routes; strips client internal-token headers
   ├── Checks local EggTable (and remote S3 lease.json if configured)
   │     ├── Active lease owned by peer? ──▶ Forwards request to peer
   │     ├── Cold? ────────────────────────▶ Optional S3 snapshot/WAL pull,
   │     │                                    evict LRU if max-active-eggs,
   │     │                                    claim zygote/pool worker or spawn ff,
   │     │                                    1 ms hatch_timer readiness probe
   │     ├── Warm? ────────────────────────▶ Proxies HTTP (upstream keep-alive pool)
   │     │                                    / streams / tunnels WS (or parks idle WS/SSE)
   │     └── Cold with region hint? ───────▶ Forwards to region peer / lease owner
   │
   ▼
Isolated ff process (127.0.0.1:<port>) — or shared worker with --isolation=pool
   ├── bootstrapper (embedded; materialized to <data_dir>/.runtime/egg_boot.js)
   │   opens <data_dir>/.../eggs/<id>/egg.db (WAL + NORMAL)
   ├── Permissions/caps: --allow-read/write/net/env, --max-heap, --max-stack,
   │   --cpu-budget, --max-log-bytes, --max-connections, optional --worker-heap,
   │   --wall-timeout, --deny-net, Linux --simple-sandbox
   └── On idle/control hibernate: optional onHibernate,
       PRAGMA wal_checkpoint(TRUNCATE), db.close(), exit 0
       Then daemon optionally snapshots to S3, resets WAL manifest, releases lease
```

The key idea is that **identity is the unit of state and isolation**. An Egg ID — a user, chat room, tenant, workflow, or AI agent — maps to one dedicated `ff` process (default) and one private SQLite file. Requests for different IDs never share process memory or database state, and Eggs that are not being used consume no RAM. With opt-in `--isolation=pool`, multiple Eggs share bounded `ff` worker processes with per-Egg `ctx`/SQLite contexts, trading process isolation for multiplexing.

## Core Capabilities

- **Process-level isolation**: By default each active Egg runs in its own `ff` OS process (QuickJS-ng) with deny-by-default permissions, resource caps, `FF_WATCH_PARENT` orphan cleanup, a random per-process internal token, and Linux Landlock + seccomp-bpf (`--simple-sandbox`, enabled by default on Linux). Optional `--zygote-pool` pre-warms standby `ff` processes per app for fast activation; optional `--isolation=pool --pool-workers N` multiplexes Eggs across shared workers. The bootstrappers are embedded in the binary and materialized to `<data_dir>/.runtime/` at startup; standalone builds (`-Dembed-ff`) also embed `ff` and extract it automatically if no compatible host `ff >= 0.6.0` is found.
- **Per-Egg SQLite database**: Every Egg gets its own `egg.db` opened in `WAL` mode (`synchronous = NORMAL`); state survives hibernation and syncs to S3/R2 when configured (snapshots, incremental WAL segments/manifests, and remote alarms).
- **HTTP, streaming, WebSockets & SSE**: Proxies HTTP/1.1 with `TCP_NODELAY` across all TCP sockets, strict request validation (methods, origin-form targets, headers, traversal/percent-escape rejection, normalized internal-path blocking) and `Content-Length` bodies up to 4 MB, streams arbitrary-size responses through fixed buffers, reuses keep-alive sockets via `UpstreamPool` (local Eggs) and `PeerPool` (cross-node forwarding) for framed responses, and tunnels WebSocket upgrades bidirectionally. `--ws-hibernate-ms` parks idle WS/SSE connections locally (serialized WS pong, SSE keepalive comments) so Eggs can hibernate and reconnect on wake. Early/error responses with unread or extra request bytes force `Connection: close` to prevent smuggling.
- **Alarms**: `ctx.setAlarm(delayMs)` writes `<egg_dir>/alarm.txt`; the 100 ms sweep syncs and fires due alarms (max 16 per sweep), hatching cold Eggs for due alarms. With S3 enabled, control-API alarms can be replicated to `alarm.json` and discovered via a periodic `ListObjectsV2` scan.
- **Automatic hibernation & eviction**: Idle warm Eggs (`in_flight == 0` for `--idle-ms`, manual hibernate, LRU eviction above `--max-active-eggs`, deploy reload, or migration) checkpoint, close SQLite, and exit `0` (saving 100% of RAM). `--max-stored-eggs` optionally bounds stored Egg directories per app (new IDs above the cap get `507`).
- **Multi-app, multi-node & operations**: Up to 16 apps (`--entry` + up to 15 `--app` flags), S3/R2 CAS leases with TTL renewal/fencing + snapshots/WAL offloaded to an async 4-thread `S3WorkerPool` (`xev.Async` wakeup) so cold hatches and backups never stall warm traffic, DNS hostname resolution (`resolveHostPort`) for S3/peers/`eggs deploy`, peer forwarding with `--allow-peer` allowlisting/forbidden-IP filtering and region affinity (`--region`, `--region-peer`), live migration endpoint, rolling `eggs deploy`, control-API auth/hardening (`--admin-token` or loopback + no-Origin/cross-site restrictions), TTY-aware pretty or JSONL logs (`--log-format`), and Prometheus metrics (18 metrics).

## Lifecycle at a Glance

An Egg moves through three visible non-free slot states:

- **`hatching`** — the daemon has allocated a slot and is spawning/activating `ff` (or waiting for its pool worker); requests wait for the readiness probe (up to `HATCH_TIMEOUT_MS`).
- **`warm`** — the process/context is running and requests are proxied to it. Active requests, WebSockets, and SSE streams count as `in_flight`; idle WS/SSE connections can be parked by `--ws-hibernate-ms`.
- **`hibernating`** — shutdown was requested; the Egg runs `onHibernate`, checkpoints SQLite, and exits. The slot is reaped by the 100 ms sweep (or released synchronously in pool mode), and the next request hatches a fresh process/context from the persisted database.

When `--max-active-eggs` is reached, a new hatch first evicts the least-recently-active idle warm Egg to keep memory bounded. When `--max-stored-eggs` is set, hatching a new Egg ID whose directory does not already exist is refused with `507` once the app already stores that many Egg directories; existing Eggs keep working. When S3 sync is configured, hatching also acquires a conditional lease with a TTL, renews it while warm, and may forward to the node that owns the Egg (subject to `--allow-peer` and forbidden-IP filtering); hibernation uploads the SQLite snapshot, writes `snapshot.json`, resets the WAL manifest, and releases the lease. Those mechanics are explained in [S3 Leases and Snapshots](s3-leases-and-snapshots.md). Alarm sweeping, remote discovery, and delivery are explained in [Alarm Lifecycle](alarm-lifecycle.md).

On `SIGINT` or `SIGTERM`, the event loop stops cleanly: pretty mode prints `eggs stopped  hatches=<N> crashes=<N>` (JSONL mode emits `daemon_stop`), standby zygotes are terminated, warm Eggs are hibernated and drained for up to `2 s` (`80 × 25 ms`) so SQLite checkpoints, uploads snapshots to S3, and releases remote leases via `S3WorkerPool` before workers/remaining children are terminated and worker threads are joined.

For the daemon's internal data structures (`ConnState`, SoA tables, upstream keep-alive pool, WS/SSE parking, fixed-capacity invariants), see [ARCHITECTURE.md](../../ARCHITECTURE.md).

## Related

- [Getting Started](../tutorials/getting-started.md) — see the lifecycle in action.
- [Egg Runtime API](../reference/egg-runtime-api.md) — the module contract.
- [Limits and Defaults](../reference/limits-and-defaults.md) — pool sizes, buffers, and timeouts.
- [AI Agent Architecture](ai-agent-architecture.md) — how this model fits multi-agent systems.
