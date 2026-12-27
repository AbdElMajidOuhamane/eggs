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
| [Write an Egg](how-to/write-an-egg.md) | Handle HTTP, persist state with SQLite, serve WebSockets, and add a hibernation hook |
| [Schedule and Handle Alarms](how-to/schedule-alarms.md) | Schedule, handle, and cancel durable alarms from JS and the control API |
| [Configure Permissions and Sandboxing](how-to/configure-permissions.md) | Scope outbound network access, secrets, resource caps, Linux sandboxing, zygote/pool scopes |
| [Build Multi-Agent Apps](how-to/build-multi-agent-apps.md) | Register specialist agents, coordinate them, and run in production |
| [Deploy Behind a Reverse Proxy](how-to/deploy-behind-a-proxy.md) | Terminate TLS and forward HTTP/WebSocket/SSE traffic with Caddy or Nginx |
| [Deploy New Code](how-to/deploy-new-code.md) | Roll out a new entry path with `eggs deploy` |
| [Sync State with S3](how-to/sync-state-with-s3.md) | Enable S3/R2/MinIO snapshots, WAL backups, remote alarms, TTL leases, region affinity, and migration |
| [Observe and Monitor](how-to/observe-and-monitor.md) | Configure logs, scrape metrics, and inspect stats and live Eggs |
| [Troubleshooting](how-to/troubleshoot.md) | Diagnose startup, hatch, auth, S3, alarm, hibernation, migration, and deploy failures |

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
| [Architecture (internals)](../ARCHITECTURE.md) | Zig + `libxev` internals, `ConnState`, SoA tables, keep-alive pool, WS/SSE parking |

## More

- [Examples](../examples/README.md) — 25 runnable examples covering state, storage, WebSockets, alarms, RPC, and AI agents.
- [Benchmarks (`eggs` vs `workerd`)](../bench/vs-workerd/README.md) — reproducible SQLite actor benchmark suite.
- [Writing documentation](README.md) — how these docs are organized and templates for new pages.
