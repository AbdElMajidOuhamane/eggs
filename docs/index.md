---
title: eggs Documentation
description: Documentation home for eggs, organized by user intent with Diátaxis.
type: index
---

<p align="center">
  <img src="../assets/eggs-mascot.jpg" alt="Eggs mascot" width="160" />
  <br />
  <img src="../assets/eggs-logo.png" alt="EGGS" width="180" />
</p>

# `eggs` Documentation

`eggs` is a single-binary Zig + `libxev` stateful actor daemon built for the **Fairyfly (`ff`)** JavaScript/TypeScript runtime. It turns a module (`export default { fetch(req, ctx) }`) into on-demand, OS-isolated, scale-to-zero stateful actors — by default one isolated `ff` process and private SQLite database per `(app, id)`, with optional standby zygotes (`--zygote-pool`) and multiplexed pool isolation (`--isolation=pool`).

```js
// app.js
export default {
  async fetch(req, ctx) {
    ctx.db.execNoArgs("CREATE TABLE IF NOT EXISTS hits (n INTEGER)");
    ctx.db.execNoArgs("INSERT INTO hits (n) VALUES (1)");
    const row = ctx.db.row("SELECT COUNT(*) AS total FROM hits");
    return Response.json({ id: ctx.id, hits: row.total });
  },
};
```

```sh
eggs --entry app.js --port 8787 --idle-ms 5000 --admin-token my-secret

curl -s http://127.0.0.1:8787/eggs/user-1/   # {"id":"user-1","hits":1}
curl -s http://127.0.0.1:8787/eggs/user-1/   # {"id":"user-1","hits":2}
curl -s http://127.0.0.1:8787/eggs/user-2/   # {"id":"user-2","hits":1}
```

## Start Here

New to `eggs`? Use these pages by what you need right now. Every page follows the [Diátaxis framework](https://diataxis.fr/) and is tagged in its front matter as a tutorial, how-to guide, reference, or explanation.

### Tutorials — "I want to learn"

| Document | What you'll do |
|---|---|
| [Getting Started](tutorials/getting-started.md) | Install `eggs`, run a counter Egg, inspect local state, and try multi-app mode with WebSockets and alarms |
| [Build Your First AI Agent](tutorials/build-your-first-ai-agent.md) | Write, run, chat with, and schedule wake-ups for a stateful agent |

### How-to Guides — "I need to do something"

| Document | Task |
|---|---|
| [Write an Egg](how-to/write-an-egg.md) | Handle HTTP, persist state with SQLite, serve WebSockets/SSE, stream responses, and add alarm/hibernation hooks |
| [Schedule and Handle Alarms](how-to/schedule-alarms.md) | Schedule, handle, and cancel durable alarms from JS and the control API |
| [Configure Permissions and Sandboxing](how-to/configure-permissions.md) | Scope outbound network access, secrets, resource caps, Linux sandboxing, zygote/pool scopes, control-API auth, `--max-stored-eggs` quotas, `--allow-peer` peer allowlisting, and built-in HTTP hardening |
| [Build Multi-Agent Apps](how-to/build-multi-agent-apps.md) | Register specialist agents, coordinate them, and run in production |
| [Deploy Behind a Reverse Proxy](how-to/deploy-behind-a-proxy.md) | Terminate TLS and forward HTTP/WebSocket/SSE traffic with Caddy or Nginx |
| [Deploy New Code](how-to/deploy-new-code.md) | Roll out a new entry path with `eggs deploy` |
| [Sync State with S3](how-to/sync-state-with-s3.md) | Enable S3/R2/MinIO snapshots, `snapshot.json`, WAL backups, remote alarms, TTL leases, region affinity, peer allowlisting, and migration |
| [Observe and Monitor](how-to/observe-and-monitor.md) | Configure logs, scrape metrics, and inspect stats and live Eggs |
| [Build, Test, and Benchmark](how-to/build-test-and-benchmark.md) | Build options, `Makefile` targets, unit/integration/security tests, fuzzers, kcov coverage, example verification, and benchmarks |
| [Troubleshooting](how-to/troubleshoot.md) | Diagnose startup, hatch, auth, S3, quota, peer-forwarding, alarm, hibernation, migration, and deploy failures |

### Reference — "I need specifics"

| Document | Contents |
|---|---|
| [API & CLI Reference](reference/api-and-cli.md) | Routing, `/_eggs/*` control/migration endpoints, status codes, and all CLI flags |
| [Egg Runtime API](reference/egg-runtime-api.md) | Module contract, `req`/`ctx`, SQLite, WebSocket/SSE, zygote/pool notes |
| [Bootstrapper Endpoints](reference/bootstrapper-endpoints.md) | Internal `/__eggs/*` token-authenticated routes, activation, and hibernation sequence |
| [Observability Reference](reference/observability.md) | Log event fields, Prometheus metrics, stats JSON, live Egg list |
| [Limits and Defaults](reference/limits-and-defaults.md) | On-disk and S3 layout, capacity constants, buffers, timeouts, lease TTL |

### Explanation — "I want to understand why"

| Document | Topic |
|---|---|
| [How `eggs` Works](explanation/how-eggs-works.md) | Actor model, process/pool isolation, lifecycle states, WS/SSE hibernation |
| [S3 Leases and Snapshots](explanation/s3-leases-and-snapshots.md) | Lease TTL/fencing, cross-node forwarding, snapshots, WAL shipping, remote alarms |
| [Alarm Lifecycle](explanation/alarm-lifecycle.md) | Sweep timer, dispatch rules, persistence, S3 discovery, delivery guarantees |
| [AI Agent Architecture](explanation/ai-agent-architecture.md) | Why the actor model fits agents, secrets isolation, scale model |
| [Architecture (internals)](../ARCHITECTURE.md) | Zig + `libxev` internals, `ConnState`, SoA tables, keep-alive pool, WS/SSE parking, security hardening, tests |

## Feature Map

| Feature | How to use it | Details / internals |
|---|---|---|
| HTTP routing (`/eggs/*`, `/apps/*/eggs/*`, `X-Egg-Id`) | [API & CLI Reference](reference/api-and-cli.md#egg-request-routing) | [How `eggs` Works](explanation/how-eggs-works.md) |
| Strict request validation & internal-path blocking | [API & CLI Reference](reference/api-and-cli.md#http-request-validation) | [Configure Permissions §10](how-to/configure-permissions.md#10-know-the-built-in-http-hardening) |
| Per-Egg SQLite (`ctx.db`, `ctx.dir`, backup/serialize) | [Write an Egg](how-to/write-an-egg.md#2-persist-state-with-ctxdb), [Egg Runtime API](reference/egg-runtime-api.md#sqlite-database) | [Architecture §2](../ARCHITECTURE.md) |
| HTTP streaming / request bodies / keep-alive / upstream pooling | [API & CLI Reference](reference/api-and-cli.md#routing-forwarding--http-behavior) | [Architecture §4](../ARCHITECTURE.md) |
| WebSockets & SSE (including `--ws-hibernate-ms` parking) | [Write an Egg](how-to/write-an-egg.md#3-handle-websockets) | [Egg Runtime API](reference/egg-runtime-api.md), [Architecture §4](../ARCHITECTURE.md) |
| Durable alarms (`ctx.setAlarm`, `onAlarm`, control API, S3 discovery) | [Schedule and Handle Alarms](how-to/schedule-alarms.md) | [Alarm Lifecycle](explanation/alarm-lifecycle.md), [Bootstrapper Endpoints](reference/bootstrapper-endpoints.md) |
| Process isolation, permissions & Linux sandbox | [Configure Permissions and Sandboxing](how-to/configure-permissions.md) | [Egg Runtime API](reference/egg-runtime-api.md), [Architecture §2](../ARCHITECTURE.md) |
| Standby zygotes (`--zygote-pool`) | [Configure Permissions §6](how-to/configure-permissions.md#6-understand-zygote-and-pool-isolation-scopes), [Limits](reference/limits-and-defaults.md) | [Architecture §5](../ARCHITECTURE.md) |
| Pool isolation (`--isolation=pool`) | [Configure Permissions §6](how-to/configure-permissions.md#6-understand-zygote-and-pool-isolation-scopes) | [Bootstrapper Endpoints](reference/bootstrapper-endpoints.md#pool-worker-routes-runtimeegg_pool_workerjs), [Architecture §2](../ARCHITECTURE.md) |
| LRU eviction (`--max-active-eggs`) | [API & CLI Reference](reference/api-and-cli.md#cli-flags-eggs) | [Architecture §5](../ARCHITECTURE.md) |
| Stored Egg quota (`--max-stored-eggs`, `507`) | [Configure Permissions §8](how-to/configure-permissions.md#8-bound-stored-eggs-per-app) | [API & CLI Reference](reference/api-and-cli.md#cli-flags-eggs) |
| Control-API auth & hardening (`--admin-token`, Origin rules) | [Configure Permissions §7](how-to/configure-permissions.md#7-protect-the-control-api), [Deploy Behind a Reverse Proxy](how-to/deploy-behind-a-proxy.md) | [API & CLI Reference](reference/api-and-cli.md#authentication) |
| Multi-app (`--app`) & rolling deploy (`eggs deploy`) | [Deploy New Code](how-to/deploy-new-code.md) | [API & CLI Reference](reference/api-and-cli.md#cli-flags-eggs-deploy) |
| S3/R2 snapshots, `snapshot.json`, WAL shipping & leases | [Sync State with S3](how-to/sync-state-with-s3.md) | [S3 Leases and Snapshots](explanation/s3-leases-and-snapshots.md), [Limits](reference/limits-and-defaults.md#remote-object-keys) |
| Peer forwarding, region affinity & `--allow-peer` allowlisting | [Sync State with S3](how-to/sync-state-with-s3.md), [Configure Permissions §9](how-to/configure-permissions.md#9-restrict-peer-forwarding) | [S3 Leases and Snapshots](explanation/s3-leases-and-snapshots.md#cross-node-forwarding--region-affinity) |
| Live migration (`/_eggs/migrate/*`) | [API & CLI Reference](reference/api-and-cli.md#daemon-control-api-_eggs) | [S3 Leases and Snapshots](explanation/s3-leases-and-snapshots.md#live-migration-endpoint) |
| Observability (logs, metrics, stats, `/_eggs/list`) | [Observe and Monitor](how-to/observe-and-monitor.md) | [Observability Reference](reference/observability.md) |
| Limits, timeouts, buffers & on-disk layout | — | [Limits and Defaults](reference/limits-and-defaults.md) |
| AI agent patterns | [Build Your First AI Agent](tutorials/build-your-first-ai-agent.md), [Build Multi-Agent Apps](how-to/build-multi-agent-apps.md) | [AI Agent Architecture](explanation/ai-agent-architecture.md) |
| Build, tests, fuzzers, kcov coverage & benchmarks | [Build, Test, and Benchmark](how-to/build-test-and-benchmark.md) | [Makefile](../Makefile), [ARCHITECTURE.md](../ARCHITECTURE.md) |
| Standalone install & self-upgrade (`install.sh`, `eggs upgrade`) | [Getting Started](tutorials/getting-started.md#installation) | [API & CLI Reference](reference/api-and-cli.md#cli-flags-eggs-upgrade) |
| 25 runnable examples | [Examples](../examples/README.md) | `sh examples/verify.sh` |

## More

- [Examples](../examples/README.md) — 25 runnable examples covering state, storage, WebSockets, alarms, RPC, and AI agents.
- [Writing documentation](README.md) — how these docs are organized and templates for new pages.
