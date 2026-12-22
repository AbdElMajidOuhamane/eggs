<p align="center">
  <img src="../assets/eggs-mascot.jpg" alt="Eggs mascot" width="160" />
  <br />
  <img src="../assets/eggs-logo.png" alt="EGGS" width="180" />
</p>

# `eggs` Documentation

`eggs` is a single-binary Zig + `libxev` stateful actor daemon (`celld` architecture) built for the **Fairyfly (`ff`)** JavaScript/TypeScript runtime.

## How `eggs` Works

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

Core capabilities:

- **Process-level isolation**: Each active Egg runs in its own `ff` OS process (QuickJS-ng) with deny-by-default permissions, resource caps, `FF_WATCH_PARENT` orphan cleanup, and Linux Landlock + seccomp-bpf (`--simple-sandbox`, enabled by default on Linux).
- **Per-Egg SQLite database**: Every Egg gets its own `egg.db` opened in `WAL` mode (`synchronous = NORMAL`); state survives hibernation and syncs to S3/R2 when configured.
- **HTTP, streaming & WebSockets**: Proxies HTTP/1.1 with `Content-Length` bodies up to 4 MB, streams arbitrary-size responses through fixed 32 KB/64 KB buffers, and tunnels WebSocket upgrades bidirectionally.
- **Alarms**: `ctx.setAlarm(delayMs)` writes `<egg_dir>/alarm.txt`; the 100 ms sweep syncs and fires due alarms (max 16 per sweep), hatching cold Eggs for due alarms.
- **Automatic hibernation**: Idle warm Eggs (`in_flight == 0` for `--idle-ms`, or manual hibernate) checkpoint, close SQLite, and exit `0` (saving 100% of RAM).
- **Multi-app, multi-node & operations**: Up to 16 apps (`--entry` + up to 15 `--app` flags), S3/R2 CAS leases + snapshots, peer forwarding, rolling `eggs deploy`, TTY-aware pretty or JSONL logs (`--log-format`), and Prometheus metrics.

---

## Quick Example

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
zig build -Doptimize=ReleaseFast
./zig-out/bin/eggs --entry app.js --port 8787 --idle-ms 5000 --admin-token my-secret

curl -s http://127.0.0.1:8787/eggs/user-1/   # {"id":"user-1","hits":1}
curl -s http://127.0.0.1:8787/eggs/user-1/   # {"id":"user-1","hits":2}
curl -s http://127.0.0.1:8787/eggs/user-2/   # {"id":"user-2","hits":1}
```

---

## Guides

### Start Here
| Document | What you'll learn |
|---|---|
| [Getting Started](getting-started.md) | Build `eggs`, run single/multi-app examples, test HTTP, WebSockets, alarms, and hibernation |
| [Writing Eggs](writing-eggs.md) | Module contract, `req`/`ctx`, SQLite, WebSockets, durable alarms, hooks, and permissions |
| [AI Agents Guide](ai-agents.md) | Multi-agent architecture, private SQLite memory, alarms, `--allow-net`, and Docker |

### Build, Operate & Reference
| Document | What you'll learn |
|---|---|
| [API & CLI Reference](api-reference.md) | Exact routing, `/_eggs/*` control endpoints, status codes, metrics, and all CLI flags |
| [Deployment & S3 Sync](deployment-and-s3.md) | Reverse proxies, Linux sandboxing, S3/R2 lease + snapshot flow, peer forwarding, rolling deploy |
| [Observability](observability.md) | Pretty TTY & JSONL log events, Prometheus metrics, stats fields, and live Egg listing |
| [Troubleshooting](troubleshooting.md) | Failure statuses, S3/lease recovery, alarm caveats, deploy path issues |

### Internals & Benchmarks
| Document | What you'll learn |
|---|---|
| [Architecture](../ARCHITECTURE.md) | Internal Zig + `libxev` design, state machines, buffers, TigerStyle invariants |
| [Benchmarks (`eggs` vs `workerd`)](../bench/vs-workerd/README.md) | Reproducible SQLite actor benchmark harness & results |
