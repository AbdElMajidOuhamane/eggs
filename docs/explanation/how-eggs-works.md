---
title: How eggs Works
description: Understand the actor model, process isolation, per-Egg state, and lifecycle behind eggs.
type: explanation
---

# How `eggs` Works

`eggs` is a single-binary Zig + `libxev` stateful actor daemon built for the **Fairyfly (`ff`)** JavaScript/TypeScript runtime.

## The Actor Model

In a traditional stateless backend, every request hits a shared server and contends on a shared database. `eggs` turns a Fairyfly module (`export default { fetch(req, ctx) }`) into **on-demand, OS-isolated, scale-to-zero stateful actors** — one per `(app, id)`:

```text
Client (HTTP / WebSocket)
   │
   ▼
eggs daemon (Zig + libxev, < 1 MB)
   ├── /eggs/<id>/... or /apps/<app>/eggs/<id>/... or X-Egg-Id header
   ├── Checks local EggTable (and remote S3 lease.json if configured)
   │     ├── Active lease owned by peer? ──▶ Forwards request to peer
   │     ├── Cold? ────────────────────────▶ Optional S3 pull, spawns ff,
   │     │                                    1 ms hatch_timer readiness probe
   │     └── Warm? ────────────────────────▶ Proxies HTTP / streams / tunnels WS
   │
   ▼
Isolated ff process (127.0.0.1:<port>)
   ├── runtime/egg_boot.js opens <data_dir>/.../eggs/<id>/egg.db (WAL + NORMAL)
   ├── Permissions/caps: --allow-read/write/net/env, --max-heap, --max-stack,
   │   --cpu-budget, --max-log-bytes, --max-connections, Linux --simple-sandbox
   └── On idle/control hibernate: optional onHibernate,
       PRAGMA wal_checkpoint(TRUNCATE), db.close(), exit 0
       Then daemon optionally uploads egg.db and marks remote lease hibernated
```

The key idea is that **identity is the unit of state and isolation**. An Egg ID — a user, chat room, tenant, workflow, or AI agent — maps to one dedicated `ff` process and one private SQLite file. Requests for different IDs never share process memory or database state, and Eggs that are not being used consume no RAM.

## Core Capabilities

- **Process-level isolation**: Each active Egg runs in its own `ff` OS process (QuickJS-ng) with deny-by-default permissions, resource caps, `FF_WATCH_PARENT` orphan cleanup, and Linux Landlock + seccomp-bpf (`--simple-sandbox`, enabled by default on Linux).
- **Per-Egg SQLite database**: Every Egg gets its own `egg.db` opened in `WAL` mode (`synchronous = NORMAL`); state survives hibernation and syncs to S3/R2 when configured.
- **HTTP, streaming & WebSockets**: Proxies HTTP/1.1 with `Content-Length` bodies up to 4 MB, streams arbitrary-size responses through fixed 32 KB/64 KB buffers, and tunnels WebSocket upgrades bidirectionally.
- **Alarms**: `ctx.setAlarm(delayMs)` writes `<egg_dir>/alarm.txt`; the 100 ms sweep syncs and fires due alarms (max 16 per sweep), hatching cold Eggs for due alarms.
- **Automatic hibernation**: Idle warm Eggs (`in_flight == 0` for `--idle-ms`, or manual hibernate) checkpoint, close SQLite, and exit `0` (saving 100% of RAM).
- **Multi-app, multi-node & operations**: Up to 16 apps (`--entry` + up to 15 `--app` flags), S3/R2 CAS leases + snapshots, peer forwarding, rolling `eggs deploy`, TTY-aware pretty or JSONL logs (`--log-format`), and Prometheus metrics.

## Lifecycle at a Glance

An Egg moves through three visible slot states:

- **`hatching`** — the daemon has allocated a slot and is spawning `ff`; requests wait for the loopback port (up to `HATCH_TIMEOUT_MS`).
- **`warm`** — the process is running and requests are proxied to it. Active requests and open WebSockets count as `in_flight`.
- **`hibernating`** — shutdown was requested; the Egg runs `onHibernate`, checkpoints SQLite, and exits. The slot is reaped by the 100 ms sweep, and the next request hatches a fresh process from the persisted database.

When S3 sync is configured, hatching also acquires a conditional remote lease and may forward to the node that owns the Egg; hibernation uploads the SQLite snapshot and releases the lease. Those mechanics are explained in [S3 Leases and Snapshots](s3-leases-and-snapshots.md). Alarm sweeping and delivery are explained in [Alarm Lifecycle](alarm-lifecycle.md).

For the daemon's internal data structures (`ConnState`, SoA tables, fixed-capacity invariants), see [ARCHITECTURE.md](../../ARCHITECTURE.md).

## Related

- [Getting Started](../tutorials/getting-started.md) — see the lifecycle in action.
- [Egg Runtime API](../reference/egg-runtime-api.md) — the module contract.
- [Limits and Defaults](../reference/limits-and-defaults.md) — pool sizes, buffers, and timeouts.
- [AI Agent Architecture](ai-agent-architecture.md) — how this model fits multi-agent systems.
