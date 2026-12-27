<div align="center">

<img src="assets/eggs-mascot.jpg" alt="Eggs mascot" width="200" />
<br />
<img src="assets/eggs-logo.png" alt="EGGS" width="220" />

<p><strong>Self-hosted Durable Objects in a &lt; 1 MB Zig binary — built for stateful apps &amp; AI agents on <a href="https://www.fairyfly.dev/">Fairyfly (<code>ff</code>)</a>.</strong></p>

<p>
  <a href="docs/index.md">Documentation</a> ·
  <a href="docs/tutorials/getting-started.md">Quickstart</a> ·
  <a href="docs/tutorials/build-your-first-ai-agent.md">AI Agents</a> ·
  <a href="bench/vs-workerd/README.md">Benchmarks</a> ·
  <a href="ARCHITECTURE.md">Architecture</a> ·
  <a href="LICENSE">License</a>
</p>

</div>

---

## What is `eggs`?

`eggs` is a single-binary Zig + `libxev` stateful actor daemon. You write a standard JavaScript/TypeScript handler (`export default { fetch(req, ctx) }`), and `eggs` turns every entity ID — a user, chat room, tenant, workflow, or AI agent — into an **isolated, persistent, scale-to-zero process**:

- **Process-level isolation**: By default each active Egg runs in its own `ff` (QuickJS-ng) OS process with deny-by-default `--allow-read/write/net/env`, heap/stack/CPU/log/connection/wall-timeout caps, `FF_WATCH_PARENT` orphan cleanup, and Linux Landlock + seccomp-bpf (`--simple-sandbox`). Optional `--zygote-pool` pre-warms standby processes per app, and `--isolation=pool --pool-workers N` multiplexes Eggs into shared workers with per-Egg SQLite/context isolation.
- **Private SQLite per Egg**: Every Egg gets its own `<egg_dir>/egg.db` (WAL + `synchronous=NORMAL`) that survives hibernation and syncs to S3/R2 when configured (snapshots, incremental WAL segments + manifests, and remote alarms).
- **Fast hatch & scale-to-zero**: Cold Eggs hatch on demand with a 1 ms readiness probe (`hatch_timer`) or a claimed zygote, then hibernate cleanly (`onHibernate` + `PRAGMA wal_checkpoint(TRUNCATE)`) to **0 MiB RAM** when idle. `--max-active-eggs` bounds warm Eggs with LRU eviction, and `--ws-hibernate-ms` parks idle WebSockets/SSE streams so Eggs can hibernate while clients stay connected.
- **HTTP, streaming, WebSockets & alarms**: Fixed-buffer HTTP/1.1 streaming, an upstream keep-alive socket pool for framed responses, bidirectional WebSocket tunneling, and durable wake-up alarms (`ctx.setAlarm` / `onAlarm`, plus S3 `alarm.json` replication and discovery).
- **Cluster-ready**: Optional S3/R2 conditional leases with 60 s TTL renewal/fencing, periodic WAL/snapshot backups, transparent peer forwarding and region affinity (`--region`, `--region-peer`, `X-Egg-Region`), live migration (`POST /_eggs/migrate/<id>`), rolling `eggs deploy`, Prometheus metrics (18 metrics), and TTY-aware pretty/JSONL logs.

---

## Benchmarks: `eggs` vs. Cloudflare `workerd`

Measured solo inside Linux Docker (`debian:bookworm-slim`, `aarch64`, `Seccomp: 2` via [seccomp-iouring.json](bench/vs-workerd/seccomp-iouring.json), `eggs` with `io_uring` + `--simple-sandbox`, `ff 0.5.0`, `workerd 2026-12-17`, `duration=5.0s`, `concurrency=8`, `cold_n=20`, `actors=8`) on identical SQLite-backed counters:

| Metric | `eggs` (`io_uring` + `--simple-sandbox`) | `workerd` |
| --- | --- | --- |
| **Binary size (MB)** | **6.52** (`0.9` eggs + `5.6` ff) | 147.75 |
| **Idle RSS (MiB)** | **10.7** | 64.5 |
| **Cold start p50 / p95 / p99 / p100 (ms)** | 4.90 / 7.58 / 8.70 / **8.98** | **2.28 / 3.99 / 8.64** / 9.80 |
| **1-actor req/s** | **3,884** | 3,522 |
| **1-actor p50 / p95 / p99 / p100 (ms)** | **1.67** / 3.71 / **5.05 / 11.32** | 2.10 / **3.18** / 5.54 / 15.83 |
| **1-actor RSS (MiB)** | **19.9** | 174.3 |
| **8-actor req/s** | **3,897** | 2,441 |
| **8-actor p50 / p95 / p99 / p100 (ms)** | **1.66 / 3.61 / 4.74** / 22.77 | 3.19 / 3.95 / 7.02 / **15.75** |
| **8-actor RSS (MiB)** | **82.9** | 158.3 |

See [bench/vs-workerd](bench/vs-workerd/README.md) to reproduce locally or in Docker.

---

## Quickstart

### Prerequisites

- **Zig 0.17.1**
- **Fairyfly (`ff` 0.6.0+)** — auto-detected on `PATH`, next to the `eggs` binary, or in `~/.local/bin/ff`; override with `--ff-bin /path/to/ff`

### Build & Test

```sh
zig build -Doptimize=ReleaseFast   # stripped < 1 MB binary -> zig-out/bin/eggs
zig build test                     # unit tests
make ci                            # fmt + ReleaseFast + unit + integration + fuzzers
make cov                           # kcov DWARF coverage report
```

### Run

```sh
./zig-out/bin/eggs \
  --entry examples/counter.js \
  --app wsecho=examples/wsecho/index.js \
  --port 8787 \
  --idle-ms 5000 \
  --admin-token my-secret-token
```

```text
eggs v0.1.0  (io_uring · sandbox on)
  listen   http://127.0.0.1:8787  (node-1)
  apps     default → examples/counter.js  (+1 more)
  state    .eggs-data  (idle 5000ms · backup off · s3 off)
  auth     admin token enabled
12:00:01.204  HATCH      default/alpha   port=19000 pid=4821 epoch=1
```

Interact with isolated Eggs:

```sh
# Hatch & increment Egg "alpha"
curl -s -X POST http://127.0.0.1:8787/eggs/alpha/inc   # {"id":"alpha","count":1}
curl -s -X POST http://127.0.0.1:8787/eggs/alpha/inc   # {"id":"alpha","count":2}

# Schedule an autonomous wake-up alarm on Egg "alpha"
curl -s -X POST -H "Authorization: Bearer my-secret-token" \
  "http://127.0.0.1:8787/_eggs/alarm/alpha?in_ms=500"

# Hibernate "alpha" (or wait 5s for idle hibernation) & wake with state intact
curl -s -X POST -H "Authorization: Bearer my-secret-token" \
  http://127.0.0.1:8787/_eggs/hibernate/alpha
sleep 0.15
curl -s http://127.0.0.1:8787/eggs/alpha/count         # {"id":"alpha","count":2}

# Rolling deploy
./zig-out/bin/eggs deploy --target http://127.0.0.1:8787 --app default --entry ./examples/counter.js --token my-secret-token
```

### Linux Docker (`io_uring` + `--simple-sandbox`)

Run with the included default-deny seccomp profile so `io_uring`, Landlock, and seccomp-bpf all work together (`Seccomp: 2`):

```sh
docker run --rm --security-opt seccomp=bench/vs-workerd/seccomp-iouring.json ...
```

---

## Built for Stateful AI Agents

`eggs` maps 1-to-1 to stateful AI agents: each agent ID gets its own isolated process, private SQLite conversation/tool memory (`ctx.db`), WebSocket streaming, and `ctx.setAlarm()` for autonomous background follow-ups — hibernating to 0 RAM between turns. Try the runnable stateful agent in [examples/pi](examples/pi/index.js), the [AI agent tutorial](docs/tutorials/build-your-first-ai-agent.md), or the [multi-agent how-to guide](docs/how-to/build-multi-agent-apps.md).

---

## Documentation

Docs follow the [Diátaxis framework](https://diataxis.fr/) and are grouped by what you need: [Documentation Index](docs/index.md).

### Tutorials — "I want to learn"
| Guide | Description |
|---|---|
| [Getting Started](docs/tutorials/getting-started.md) | Build, run examples, inspect local state, test HTTP/WebSockets/hibernation |
| [Build Your First AI Agent](docs/tutorials/build-your-first-ai-agent.md) | Write, run, chat with, and schedule wake-ups for a stateful agent |

### How-to Guides — "I need to do something"
| Guide | Description |
|---|---|
| [Write an Egg](docs/how-to/write-an-egg.md) | Module contract, SQLite, WebSockets, and `onHibernate` in practice |
| [Schedule and Handle Alarms](docs/how-to/schedule-alarms.md) | Durable alarms from JS and the control API |
| [Configure Permissions and Sandboxing](docs/how-to/configure-permissions.md) | `--allow-net`, secrets isolation, resource caps, Linux sandboxing, zygote/pool scopes |
| [Build Multi-Agent Apps](docs/how-to/build-multi-agent-apps.md) | Specialist agent apps, coordination, `--allow-net`, and production notes |
| [Deploy Behind a Reverse Proxy](docs/how-to/deploy-behind-a-proxy.md) | Caddy/Nginx TLS termination for HTTP, WebSockets, and SSE |
| [Deploy New Code](docs/how-to/deploy-new-code.md) | Rolling reloads with `eggs deploy` |
| [Sync State with S3](docs/how-to/sync-state-with-s3.md) | S3/R2 snapshots, WAL backups, remote alarms, leases, region affinity |
| [Observe and Monitor](docs/how-to/observe-and-monitor.md) | Pretty TTY & JSONL logs, Prometheus metrics, stats JSON |
| [Troubleshooting](docs/how-to/troubleshoot.md) | Failure modes, lease fencing, alarm caveats, deploy/S3 issues |

### Reference — "I need specifics"
| Guide | Description |
|---|---|
| [API & CLI Reference](docs/reference/api-and-cli.md) | Routing, `/_eggs/*` endpoints, status codes, and all CLI flags |
| [Egg Runtime API](docs/reference/egg-runtime-api.md) | Module contract, `req`/`ctx`, SQLite, WebSocket/SSE, zygote/pool notes |
| [Bootstrapper Endpoints](docs/reference/bootstrapper-endpoints.md) | Internal `/__eggs/*` routes, token auth, activation, hibernation sequence |
| [Observability Reference](docs/reference/observability.md) | Log event fields, Prometheus metrics, stats JSON, live Egg list |
| [Limits and Defaults](docs/reference/limits-and-defaults.md) | On-disk/S3 layout, capacity constants, buffers, timeouts, lease TTL |

### Explanation — "I want to understand why"
| Guide | Description |
|---|---|
| [How `eggs` Works](docs/explanation/how-eggs-works.md) | Actor model, process/pool isolation, lifecycle states |
| [S3 Leases and Snapshots](docs/explanation/s3-leases-and-snapshots.md) | Leases/TTL/fencing, cross-node forwarding, snapshots, WAL, alarms |
| [Alarm Lifecycle](docs/explanation/alarm-lifecycle.md) | Sweep timer, dispatch, persistence, S3 discovery, delivery guarantees |
| [AI Agent Architecture](docs/explanation/ai-agent-architecture.md) | Why the actor model fits agents, secrets isolation, scaling |
| [Architecture (internals)](ARCHITECTURE.md) | Zig + `libxev` internals, `ConnState` machine, SoA tables, fixed-capacity invariants |

### More
| Guide | Description |
|---|---|
| [Writing Documentation](docs/README.md) | How the docs follow Diátaxis and templates for new pages |
| [Examples](examples/README.md) | All 25 runnable examples and how to verify them |
| [Benchmarks (`eggs` vs `workerd`)](bench/vs-workerd/README.md) | Reproducible SQLite actor benchmark suite |

---

## License

`eggs` is open-source software licensed under the [Mozilla Public License 2.0](LICENSE) (MPL-2.0).
